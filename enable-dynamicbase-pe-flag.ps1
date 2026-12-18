# enable-dynamicbase-pe-flag.ps1 - Let MSYS2 programs and DLLs be relocated
# consistently, as Cygwin's fork() needs inside AppContainers.
#
# Reads a file list (paths relative to the SDK root, one per line) from
# stdin. For every MSYS2 executable or DLL in that list (i.e. one that
# imports msys-2.0.dll) that lacks the DYNAMIC_BASE flag or has the
# HIGH_ENTROPY_VA flag, writes a copy with DYNAMIC_BASE set and
# HIGH_ENTROPY_VA cleared into the overlay directory, at the same relative
# path, and prints that path. The original files are left untouched.
#
# Changing these flags invalidates any Authenticode signature, as its hash
# covers them; such signatures are therefore removed from the copies. The
# PE checksum is recomputed, as `peflags` does.
#
# Set SKIP_ENABLE_DYNAMICBASE_PE_FLAG to a non-empty value to skip all of
# this; nothing is copied or printed then.
#
# PE format reference:
# https://learn.microsoft.com/en-us/windows/win32/debug/pe-format
#
# Usage: pwsh.exe -NoProfile -ExecutionPolicy Bypass \
#	-File enable-dynamicbase-pe-flag.ps1 -Root <sdk-root> -Overlay <dir>

param(
    [Parameter(Mandatory = $true)][string]$Root,
    [Parameter(Mandatory = $true)][string]$Overlay
)

Add-Type -TypeDefinition @'
public static class PEChecksum {
    // Same algorithm as CheckSumMappedFile(); the CheckSum field must be 0
    public static uint Compute(byte[] b) {
        ulong sum = 0;
        for (int i = 0; i < b.Length; i += 2) {
            sum += (uint)(b[i] | (i + 1 < b.Length ? b[i + 1] << 8 : 0));
            sum = (sum & 0xffff) + (sum >> 16);
        }
        sum = (sum & 0xffff) + (sum >> 16);
        return (uint)sum + (uint)b.Length;
    }
}
'@

$IMAGE_FILE_RELOCS_STRIPPED = 0x0001
$IMAGE_DLLCHARACTERISTICS_HIGH_ENTROPY_VA = 0x0020
$IMAGE_DLLCHARACTERISTICS_DYNAMIC_BASE = 0x0040

$paths = [Console]::In.ReadToEnd() -split "`r?`n" |
    Where-Object { $_ -match '^usr/.*\.(exe|dll)$' }
if (-not $paths -or $env:SKIP_ENABLE_DYNAMICBASE_PE_FLAG) { exit 0 }

# Find the MSYS2 binaries, skipping native ones such as winpty
$msys = @{}
$current = $null
$full = @($paths | ForEach-Object { Join-Path $Root $_ })
& "$PSScriptRoot\pe-imports.ps1" @full |
ForEach-Object {
    if ($_ -match '^\tDLL Name: (.*)$') {
        if ($Matches[1] -eq 'msys-2.0.dll') { $msys[$current] = $true }
    } else {
        $current = $_ -replace ':$', ''
    }
}

# pe-imports.ps1 merely reports unparseable files; from here on, any error
# must fail the build, lest a missing or truncated copy gets shipped
$ErrorActionPreference = 'Stop'

foreach ($path in $paths) {
    $source = Join-Path $Root $path
    if (-not $msys[$source]) { continue }

    $bytes = [System.IO.File]::ReadAllBytes($source)
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C) + 4
    $optHdrOff = $peOffset + 20
    $dataDirBase = switch ([BitConverter]::ToUInt16($bytes, $optHdrOff)) {
        0x10B { $optHdrOff + 96 }  # PE32
        0x20B { $optHdrOff + 112 } # PE32+
        default { throw "${path}: unknown optional header magic" }
    }
    $dllCharOff = $optHdrOff + 70
    $dllChar = [BitConverter]::ToUInt16($bytes, $dllCharOff)
    $newDllChar = ($dllChar -bor $IMAGE_DLLCHARACTERISTICS_DYNAMIC_BASE) -band
        (-bnot $IMAGE_DLLCHARACTERISTICS_HIGH_ENTROPY_VA) -band 0xFFFF
    if ($newDllChar -eq $dllChar) { continue }

    # DYNAMIC_BASE is only valid when the image can be relocated
    $relocSize = [BitConverter]::ToUInt32($bytes, $dataDirBase + 5 * 8 + 4)
    if (([BitConverter]::ToUInt16($bytes, $peOffset + 18) -band $IMAGE_FILE_RELOCS_STRIPPED) -or
        $relocSize -eq 0) {
        # Not Write-Warning: pwsh.exe -File would print that to stdout
        [Console]::Error.WriteLine("warning: ${path}: no relocations, leaving it alone")
        continue
    }

    [BitConverter]::GetBytes([uint16]$newDllChar).CopyTo($bytes, $dllCharOff)

    # Remove the Authenticode signature, if any (data directory 4, whose
    # "RVA" is a file offset)
    $certDirOff = $dataDirBase + 4 * 8
    $certOff = [BitConverter]::ToUInt32($bytes, $certDirOff)
    $certSize = [BitConverter]::ToUInt32($bytes, $certDirOff + 4)
    if ($certOff -ne 0 -and $certSize -ne 0) {
        [Array]::Clear($bytes, $certDirOff, 8)
        if ($certOff + $certSize -eq $bytes.Length) {
            [Array]::Resize([ref]$bytes, $certOff)
        }
    }

    $checkSumOff = $optHdrOff + 64
    [Array]::Clear($bytes, $checkSumOff, 4)
    [BitConverter]::GetBytes([PEChecksum]::Compute($bytes)).CopyTo($bytes, $checkSumOff)

    $target = Join-Path $Overlay $path
    New-Item -ItemType Directory -Force -Path (Split-Path $target) | Out-Null
    [System.IO.File]::WriteAllBytes($target, $bytes)

    Write-Output $path
}
