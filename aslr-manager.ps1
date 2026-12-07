param(
    [Parameter(Mandatory = $true, HelpMessage="Enable or disable mandatory ASLR for the target executables.")][ValidateSet('Enable', 'Disable', 'Remove')][string]$Action,
    [Parameter(mandatory=$true, ValueFromRemainingArguments=$true, HelpMessage="The paths of the target executables.")][string[]]$paths
)

# Define a string array that will hold the target executable paths.
$targets = @()

# Parse the target executable paths.
$paths | ForEach-Object {
    if (Test-Path -Path "$_" -PathType Container) {
        Get-ChildItem -Path "$_" -Filter *.exe -File | ForEach-Object { $targets += $_.FullName }
    }
    elseif (Test-Path -Path "$_" -PathType File -Filter *.exe) {
        $targets += (Get-ChildItem -Path "$_" -File).FullName
    }
    else {
        throw New-Object ArgumentException("The path `"$_`" provided is not valid!")
    }
}

if ($Action -eq 'Remove') {
    # Undo `-Disable`: `Set-ProcessMitigation` cannot revert a per-program
    # setting to the system default, so edit the registry entry that it
    # created directly. Only the "force relocate images: always off" bits
    # (MitigationOptions bits 8-9 set to 2) are cleared, and the entry is
    # deleted only if nothing else is left in it.
    $ifeo = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
    foreach ($target in $targets) {
        $parent = Join-Path $ifeo (Split-Path -Leaf $target)
        if (-not (Test-Path $parent)) { continue }
        foreach ($key in Get-ChildItem $parent) {
            if ($key.GetValue('FilterFullPath') -ne $target) { continue }
            $options = $key.GetValue('MitigationOptions')
            if (-not $options -or ($options[1] -band 0x03) -ne 0x02) { continue }
            $options[1] = $options[1] -band 0xFC
            $audit = $key.GetValue('MitigationAuditOptions')
            if (($options | Where-Object { $_ }) -or ($audit | Where-Object { $_ }) -or $key.GetValue('EAFModules')) {
                Set-ItemProperty $key.PSPath MitigationOptions ([byte[]]$options)
            } else {
                Remove-Item $key.PSPath
            }
        }
        if (-not (Get-ChildItem $parent) -and
            ((Get-Item $parent).Property | Where-Object { $_ -ne 'UseFilter' }).Count -eq 0) {
            Remove-Item $parent
        }
    }
    exit
}

# Configure the security settings for each executable in the targets array.
$targets | ForEach-Object { Invoke-Expression "Set-ProcessMitigation -Name `"$_`" -$Action ForceRelocateImages" }
