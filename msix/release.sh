#!/bin/sh

# Build the MSIX package for Git for Windows.

. "$(dirname "$0")/../release-common.sh"

case "$MSYSTEM" in
MINGW64)  ARTIFACT_SUFFIX="x64";;
UCRT64)  ARTIFACT_SUFFIX="x64";;
CLANGARM64) ARTIFACT_SUFFIX=arm64;;
*) die "MSIX packages are not built for $MSYSTEM";;
esac

# MSIX ProcessorArchitecture matches the artifact suffix (x64/arm64).
# The arm64 package bundles x64 binaries that require POSIX emulation (e.g.
# bash.exe), so it needs the Windows 11 floor that supports x64-on-arm64
# emulation; the x64 package works on the older Windows 10 baseline.
case "$ARTIFACT_SUFFIX" in
arm64) MIN_VERSION="10.0.22000.0";;
*) MIN_VERSION="10.0.19041.0";;
esac

# Ship each release channel as its own MSIX package family so that stable, RC,
# and snapshot builds install side-by-side as independent apps. The channel is
# derived from the version string (snapshots use a "prerelease-" prefix, release
# candidates carry an "rc" marker); test the snapshot prefix first so a snapshot
# that also contains "rc" still maps to the snapshot family.
case "$VERSION" in
prerelease-*)
	IDENTITY_NAME="Git.GitforWindows.Snapshot"
	DISPLAY_NAME="Git for Windows (Snapshot)"
	;;
*rc*)
	IDENTITY_NAME="Git.GitforWindows.Prerelease"
	DISPLAY_NAME="Git for Windows (Prerelease)"
	;;
*)
	IDENTITY_NAME="Git.GitforWindows"
	DISPLAY_NAME="Git for Windows"
	;;
esac

# MSIX requires version in X.X.X.X format (numeric only)
# Convert Git for Windows versions like "2.47.1.windows.1" to "2.47.1.1"
# and test versions like "0-test" to "0.0.0.0"
MSIX_VERSION="$(echo "$VERSION" | sed -e 's/\.windows\./\./' -e 's/[^0-9.]//g')"
# Ensure we have exactly 4 numeric segments
while test "$(echo "$MSIX_VERSION" | tr -cd '.' | wc -c)" -lt 3
do
	MSIX_VERSION="$MSIX_VERSION.0"
done
# MSIX versions are exactly major.minor.build.revision; keep the first four
# segments so snapshot versions with extra components remain valid.
MSIX_VERSION="$(echo "$MSIX_VERSION" | cut -d. -f1-4)"

TARGET="$output_directory"/Git.GitforWindows_"$VERSION"_"$ARTIFACT_SUFFIX".msix

# Generate MSIX asset images from SVG
ASSETS_DIR="$SCRIPT_PATH/Assets"
mkdir -p "$ASSETS_DIR" ||
die "Could not create Assets directory"

type rsvg-convert ||
case "$ARCH" in
mingw64) pacman -Sy --noconfirm mingw-w64-x86_64-librsvg;;
x86_64) pacman -Sy --noconfirm mingw-w64-ucrt-x86_64-librsvg;;
aarch64) pacman -Sy --noconfirm mingw-w64-clang-aarch64-librsvg;;
esac ||
die "Could not install librsvg"

# The MSIX tile logos are all square, so render them from the square icon-only
# mark rather than the wide git-for-windows.svg wordmark, which would be
# distorted when squeezed into a square.
SVG_SOURCE="$SCRIPT_PATH/git-icon.svg"
for spec in \
	LockScreenLogo.png:24 \
	LockScreenLogo.scale-200.png:48 \
	Square150x150Logo.png:150 \
	Square150x150Logo.scale-200.png:300 \
	Square44x44Logo.png:44 \
	Square44x44Logo.scale-200.png:88 \
	Square44x44Logo.targetsize-24_altform-unplated.png:24 \
	StoreLogo.png:50
do
	name="${spec%%:*}"
	size="${spec##*:}"
	rsvg-convert -w "$size" -h "$size" "$SVG_SOURCE" \
		-o "$ASSETS_DIR/$name" ||
	die "Could not generate $name"
done

rm -rf "$SCRIPT_PATH/root" &&
prepare_root

init_etc_gitconfig
generate_file_list "$@"
enable_dynamicbase

# A packaged Git installs under WindowsApps, so its prefix-relative system
# config never coincides with C:\Program Files\Git\etc\gitconfig, the canonical
# location that unpackaged Git for Windows (and the MinGit bundled by Visual
# Studio, GitHub Desktop, etc.) read. Include that file, when present, after the
# package's own defaults so an MSIX installed alongside a regular Git honors the
# same machine-wide settings; a missing include target is silently ignored.
git config -f "$SCRIPT_PATH/root/$etc_gitconfig" \
	--add include.path "C:/Program Files/Git/etc/gitconfig" ||
die "Could not add machine-wide gitconfig include"

copy_dlls_to_libexec
unpack_pdbs

# Find makeappx.exe from the Windows SDK
MAKEAPPX=
for sdk_dir in "/c/Program Files (x86)/Windows Kits/10/bin"/*/
do
	case "$ARCH" in
	mingw64|x86_64) sdk_arch=x64;;
	aarch64) sdk_arch=arm64;;
	esac
	if test -f "$sdk_dir$sdk_arch/makeappx.exe"
	then
		MAKEAPPX="$sdk_dir$sdk_arch/makeappx.exe"
	fi
done
test -n "$MAKEAPPX" ||
die "Could not find makeappx.exe in the Windows SDK"

# Create MSIX

MAPFILE=$SCRIPT_PATH/root/files.map
MANIFESTIN=$SCRIPT_PATH/appxmanifest.xml.in
MANIFESTOUT=$SCRIPT_PATH/root/appxmanifest.xml

echo "Create MSIX"

sed -e "s/@@VERSION@@/$MSIX_VERSION/g" \
	-e "s/@@ARCHITECTURE@@/$ARTIFACT_SUFFIX/g" \
	-e "s/@@MINVERSION@@/$MIN_VERSION/g" \
	-e "s|@@IDENTITY_NAME@@|$IDENTITY_NAME|g" \
	-e "s|@@DISPLAY_NAME@@|$DISPLAY_NAME|g" \
	<"$MANIFESTIN" >"$MANIFESTOUT"

echo "[Files]" >"$MAPFILE" &&
echo "\"$(cygpath -aw "$MANIFESTOUT")\" \"AppxManifest.xml\"" >>"$MAPFILE" &&
echo "\"$(cygpath -aw "$SCRIPT_PATH")/Assets/LockScreenLogo.png\" \"Assets/LockScreenLogo.png\"" >>"$MAPFILE" &&
echo "\"$(cygpath -aw "$SCRIPT_PATH")/Assets/LockScreenLogo.scale-200.png\" \"Assets/LockScreenLogo.scale-200.png\"" >>"$MAPFILE" &&
echo "\"$(cygpath -aw "$SCRIPT_PATH")/Assets/Square150x150Logo.png\" \"Assets/Square150x150Logo.png\"" >>"$MAPFILE" &&
echo "\"$(cygpath -aw "$SCRIPT_PATH")/Assets/Square150x150Logo.scale-200.png\" \"Assets/Square150x150Logo.scale-200.png\"" >>"$MAPFILE" &&
echo "\"$(cygpath -aw "$SCRIPT_PATH")/Assets/Square44x44Logo.png\" \"Assets/Square44x44Logo.png\"" >>"$MAPFILE" &&
echo "\"$(cygpath -aw "$SCRIPT_PATH")/Assets/Square44x44Logo.scale-200.png\" \"Assets/Square44x44Logo.scale-200.png\"" >>"$MAPFILE" &&
echo "\"$(cygpath -aw "$SCRIPT_PATH")/Assets/Square44x44Logo.targetsize-24_altform-unplated.png\" \"Assets/Square44x44Logo.targetsize-24_altform-unplated.png\"" >>"$MAPFILE" &&
echo "\"$(cygpath -aw "$SCRIPT_PATH")/Assets/StoreLogo.png\" \"Assets/StoreLogo.png\"" >>"$MAPFILE" &&
ROOT_DIR="$(cygpath -aw "$SCRIPT_PATH/root")" &&
ROOT_FILES_LIST="$SCRIPT_PATH/root/.root-files.list" &&
(cd "$SCRIPT_PATH/root" &&
	find . -type f ! -path './appxmanifest.xml' ! -path './files.map' ! -path './.root-files.list' |
	sed 's|^\./||') >"$ROOT_FILES_LIST" &&
while IFS= read -r entry; do
	test -n "$entry" || continue
	winpath="${entry//\//\\}"
	echo "\"$ROOT_DIR\\$winpath\" \"$winpath\""
done <"$ROOT_FILES_LIST" >>"$MAPFILE" &&
MSYS_ROOT="$(cygpath -aw /)" &&
echo "$LIST" | grep -vxFf "$ROOT_FILES_LIST" | while IFS= read -r entry; do
	test -n "$entry" || continue
	winpath="${entry//\//\\}"
	echo "\"$MSYS_ROOT\\$winpath\" \"$winpath\""
done >>"$MAPFILE" &&
rm -f "$ROOT_FILES_LIST" ||
die "Could not generate file map"

MSYS_NO_PATHCONV=1 "$MAKEAPPX" pack /v /o /f "$(cygpath -aw "$MAPFILE")" /p "$(cygpath -aw "$TARGET")" &&
echo "Package created at $TARGET"