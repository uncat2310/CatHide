#!/usr/bin/env bash
# Run on macOS. Keep the signed app identical in the disk image and updater ZIP.
set -euo pipefail
cd "$(dirname "$0")/.."
export CATHIDE_BUILD_ROOT="${CATHIDE_BUILD_ROOT:-$PWD/.build}"
CATHIDE_PACKAGE_ONLY=1 CATHIDE_UNIVERSAL=1 bash Scripts/build_app.sh
APP="$CATHIDE_BUILD_ROOT/package/CatHide.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
NAME="CatHide-v$VERSION-macOS-universal"
OUT="$CATHIDE_BUILD_ROOT/release-assets"
mkdir -p "$OUT"
for bin in CatHide CatHideOCR CatHideUpdate; do
    architectures=" $(lipo -archs "$APP/Contents/MacOS/$bin") "
    if [[ "$architectures" != *" x86_64 "* || "$architectures" != *" arm64 "* ]]; then
        echo "Error: $bin is not a universal binary" >&2
        exit 1
    fi
done
codesign --verify --all-architectures --deep --strict "$APP"
job="$(mktemp -d "$CATHIDE_BUILD_ROOT/cathide-release.XXXXXX")"
trap 'rm -rf "$job"' EXIT
mkdir "$job/image"
ditto --norsrc "$APP" "$job/image/CatHide.app"
ln -s /Applications "$job/image/Applications"
ditto -c -k --norsrc --keepParent "$APP" "$job/$NAME.zip"
unzip -tq "$job/$NAME.zip"
hdiutil create -quiet -format UDZO -fs HFS+ -volname "CatHide $VERSION" -srcfolder "$job/image" "$job/$NAME.dmg"
hdiutil verify -quiet "$job/$NAME.dmg"
(
    cd "$job"
    shasum -a 256 "$NAME.dmg" "$NAME.zip" > SHA256SUMS.txt
)
mv "$job/$NAME.zip" "$job/$NAME.dmg" "$job/SHA256SUMS.txt" "$OUT/"
echo "==> Release files in $OUT"
