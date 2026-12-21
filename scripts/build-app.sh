#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SayIt"
BUILD_DIR="$ROOT_DIR/.build-xcode"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
APP_VERSION="${SAYIT_VERSION:-}"
INSTALL_TO_APPS=false

for arg in "$@"; do
    case "$arg" in
        --install) INSTALL_TO_APPS=true ;;
    esac
done

if ! xcrun metal -v >/dev/null 2>&1; then
    echo "Error: Xcode Metal Toolchain is not installed." >&2
    echo "Run: xcodebuild -downloadComponent MetalToolchain" >&2
    exit 1
fi

echo "==> Building $APP_NAME (Release, arm64) with xcodebuild (includes MLX Metal shaders)..."
xcodebuild \
    -scheme "$APP_NAME" \
    -configuration Release \
    -destination "platform=macOS,arch=arm64" \
    -derivedDataPath "$BUILD_DIR" \
    -clonedSourcePackagesDirPath "$ROOT_DIR/.build/checkouts-xcode" \
    build | tail -n 30

PRODUCTS_DIR="$BUILD_DIR/Build/Products/Release"
BIN_PATH="$PRODUCTS_DIR/$APP_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: compiled binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$APP_BUNDLE/Contents/Frameworks"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

if [[ -n "$APP_VERSION" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$APP_BUNDLE/Contents/Info.plist"
fi

# Copy MLX Metal shader bundles and any SPM resource bundles so MLX finds default.metallib at runtime
for bundle in "$PRODUCTS_DIR"/*.bundle; do
    if [[ -d "$bundle" ]]; then
        cp -R "$bundle" "$APP_BUNDLE/Contents/Resources/"
        cp -R "$bundle" "$APP_BUNDLE/Contents/MacOS/"
    fi
done

# Copy any embedded frameworks if present
for fw in "$PRODUCTS_DIR"/*.framework; do
    if [[ -d "$fw" ]]; then
        cp -R "$fw" "$APP_BUNDLE/Contents/Frameworks/"
    fi
done

SIGN_IDENTITY="${SAYIT_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -q '"SayIt Dev"'; then
        SIGN_IDENTITY="SayIt Dev"
    elif security find-identity -v -p codesigning 2>/dev/null | grep -q '"SayType Dev"'; then
        SIGN_IDENTITY="SayType Dev"
    else
        SIGN_IDENTITY="-"
    fi
fi

echo "==> Signing $APP_BUNDLE with identity: $SIGN_IDENTITY..."
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Done! App bundle created at:"
echo "    $APP_BUNDLE"
echo ""

if [[ "$INSTALL_TO_APPS" == "true" ]]; then
    TARGET_APP="/Applications/$APP_NAME.app"
    echo "==> Updating $TARGET_APP in-place (preserving macOS TCC permissions via '$SIGN_IDENTITY')..."
    pkill -x "$APP_NAME" 2>/dev/null || true
    sleep 0.3
    mkdir -p "$TARGET_APP"
    rsync -a --delete "$APP_BUNDLE/" "$TARGET_APP/"
    codesign --verify --deep --strict "$TARGET_APP"
    echo "==> Installed to $TARGET_APP. Launching..."
    open "$TARGET_APP"
else
    echo "Run directly:   open \"$APP_BUNDLE\""
    echo "Install to Mac: ./scripts/build-app.sh --install"
fi
