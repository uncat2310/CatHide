#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

# Installing is opt-in outside an existing ROG setup. A disconnected
# external disk must never redirect an upgrade into /Applications.
if [[ -z "${TARGET_APP_DIR:-}" ]]; then
    if [[ -d /Volumes/ROG/Applications && -w /Volumes/ROG/Applications ]]; then
        TARGET_APP_DIR="/Volumes/ROG/Applications"
    else
        CATHIDE_PACKAGE_ONLY=1
        TARGET_APP_DIR="$PROJECT_DIR"
    fi
fi
APP_NAME="CatHide.app"
BIN_NAME="CatHide"
BUILD_ROOT="${CATHIDE_BUILD_ROOT:-$PROJECT_DIR/.build}"
BUILD_BUNDLE="$BUILD_ROOT/package/$APP_NAME"
if [[ "$BUILD_ROOT" == /Volumes/ROG/* && ! -w /Volumes/ROG/Applications ]]; then
    echo "Error: ROG is not mounted or writable." >&2
    exit 1
fi
mkdir -p "$BUILD_ROOT/package"
INSTALL_BUNDLE="$TARGET_APP_DIR/$APP_NAME"

if [[ "${CATHIDE_PACKAGE_ONLY:-0}" != 1 && ( ! -d "$TARGET_APP_DIR" || ! -w "$TARGET_APP_DIR" ) ]]; then
    echo "Error: $TARGET_APP_DIR is not mounted or not writable." >&2
    exit 1
fi

# CATHIDE_UNIVERSAL=1 builds one binary for both Apple Silicon and Intel (for releases).
ARCH_FLAGS=()
if [[ "${CATHIDE_UNIVERSAL:-0}" == "1" ]]; then
    ARCH_FLAGS=(--arch arm64 --arch x86_64)
fi

echo "==> Running release build..."
swift build --scratch-path "$BUILD_ROOT" -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}

BIN_PATH="$(swift build --scratch-path "$BUILD_ROOT" -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)/$BIN_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: compiled binary not found at $BIN_PATH" >&2
    exit 1
fi

ICONSET_DIR="$BUILD_ROOT/AppIcon.iconset"
ICNS_PATH="$BUILD_ROOT/AppIcon.icns"
if [[ ! -s "$ICNS_PATH" || "$PROJECT_DIR/Scripts/generate_icon.swift" -nt "$ICNS_PATH" || "$PROJECT_DIR/Resources/AppIconSource.png" -nt "$ICNS_PATH" ]]; then
    echo "==> Generating cat + mosaic app icon..."
    swift "$PROJECT_DIR/Scripts/generate_icon.swift" "$ICONSET_DIR"
    iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"
fi

echo "==> Assembling $APP_NAME bundle..."
rm -rf "$BUILD_BUNDLE"
mkdir -p "$BUILD_BUNDLE/Contents/MacOS"
mkdir -p "$BUILD_BUNDLE/Contents/Resources/zh-Hans.lproj"
mkdir -p "$BUILD_BUNDLE/Contents/Resources/en.lproj"

cp "$ICNS_PATH" "$BUILD_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$PROJECT_DIR/LICENSE" "$BUILD_BUNDLE/Contents/Resources/CatHide-LICENSE.txt"
cp "$PROJECT_DIR/Resources/KeyboardShortcuts-LICENSE.txt" "$BUILD_BUNDLE/Contents/Resources/"

# SwiftPM resource bundles of dependencies (KeyboardShortcuts' localisations) go in Resources,
# where Bundle.module looks for them inside an app.
for RES_BUNDLE in "$(dirname "$BIN_PATH")"/*.bundle; do
    [[ -d "$RES_BUNDLE" ]] && ditto "$RES_BUNDLE" "$BUILD_BUNDLE/Contents/Resources/$(basename "$RES_BUNDLE")"
done

# Keep unstripped SwiftPM products and dSYMs for symbolication. Strip only
# the copies being distributed, before setting the SDK version and signing.
SDK_VER="$(xcrun --sdk macosx --show-sdk-version)"
echo "==> Preparing executables for macOS SDK $SDK_VER..."
for EXECUTABLE in "$BIN_NAME" CatHideOCR CatHideUpdate; do
    DEST="$BUILD_BUNDLE/Contents/MacOS/$EXECUTABLE"
    cp "$(dirname "$BIN_PATH")/$EXECUTABLE" "$DEST"
    # Text recognition must use the bundled CPU models. Even a short Vision
    # text request can trigger substantial system model compilation.
    IMPORTS="$(xcrun nm -arch all -u "$DEST")"
    if grep -Eq 'VNRecognizeTextRequest|Recognize(Text|Documents)Request|VisionKit[0-9]+ImageAnalyzer' <<<"$IMPORTS"; then
        echo "Error: unexpected system text recognizer in $EXECUTABLE" >&2
        exit 1
    fi
    xcrun strip -S -x "$DEST"
    xcrun vtool -set-build-version macos 14.0 "$SDK_VER" -replace -output "$DEST" "$DEST"
done

cat > "$BUILD_BUNDLE/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" << 'STRINGS'
"CFBundleDisplayName" = "猫猫藏藏";
"CFBundleName" = "猫猫藏藏";
STRINGS

cat > "$BUILD_BUNDLE/Contents/Resources/en.lproj/InfoPlist.strings" << 'STRINGS'
"CFBundleDisplayName" = "CatHide";
"CFBundleName" = "CatHide";
STRINGS

cat > "$BUILD_BUNDLE/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh-Hans</string>
    <key>CFBundleDisplayName</key>
    <string>猫猫藏藏</string>
    <key>CFBundleExecutable</key>
    <string>CatHide</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.cathide</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh-Hans</string>
        <string>en</string>
    </array>
    <key>CFBundleName</key>
    <string>猫猫藏藏</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.0.10</string>
    <key>CFBundleVersion</key>
    <string>20</string>
    <key>CatHideGitHubRepo</key>
    <string>uncat2310/CatHide</string>
    <key>LSHasLocalizedDisplayName</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>选择录制麦克风时，将声音加入本地视频。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>截图和录屏需要读取屏幕画面。启用第三方翻译或 AI 识图时，文字或图片将发送给所选服务。</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Image</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.image</string>
                <string>com.adobe.pdf</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

# A fixed local certificate keeps the signature's identity the same on every build, so macOS
# keeps the Screen Recording permission. Without it the build falls back to ad-hoc signing,
# and the permission has to be granted again after each rebuild.
SIGN_NAME="${CATHIDE_SIGN_IDENTITY:-CatHide Local Signing}"
SIGN_ID="$(security find-identity -p codesigning 2>/dev/null | awk -v n="\"$SIGN_NAME\"" 'index($0, n) {print $2; exit}')"
if [[ -n "$SIGN_ID" ]]; then
    echo "==> Codesigning bundle with \"$SIGN_NAME\"..."
    codesign --force --deep --sign "$SIGN_ID" "$BUILD_BUNDLE"
else
    echo "==> Codesigning bundle (ad-hoc; Screen Recording permission resets after each rebuild)..."
    codesign --force --deep --sign - "$BUILD_BUNDLE"
fi

if [[ "${CATHIDE_PACKAGE_ONLY:-0}" == "1" ]]; then
    codesign --verify --deep --strict "$BUILD_BUNDLE"
    echo "==> Packaged: $BUILD_BUNDLE"
    exit 0
fi
echo "==> Installing to $INSTALL_BUNDLE..."
if [[ -L "$INSTALL_BUNDLE" || "$BUILD_BUNDLE" -ef "$INSTALL_BUNDLE" ]]; then
    echo "Error: choose a separate installation directory." >&2
    exit 1
fi
if [[ -e "$INSTALL_BUNDLE" ]]; then
    installed_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALL_BUNDLE/Contents/Info.plist")"
    if [[ "$installed_id" != "com.local.cathide" ]] || pgrep -x CatHide > /dev/null; then
        echo "Error: quit CatHide and check the installation path." >&2
        exit 1
    fi
fi
stage="$(mktemp -d "$TARGET_APP_DIR/.cathide-install.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$BUILD_BUNDLE" "$stage/$APP_NAME"
codesign --verify --deep --strict "$stage/$APP_NAME"
if [[ -e "$INSTALL_BUNDLE" ]]; then
    swift - "$stage/$APP_NAME" "$INSTALL_BUNDLE" <<'SWIFT'
import Darwin
guard renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) == 0
else { perror("swap"); exit(1) }
SWIFT
else
    mv "$stage/$APP_NAME" "$INSTALL_BUNDLE"
fi

echo "==> Installed successfully: $INSTALL_BUNDLE"
