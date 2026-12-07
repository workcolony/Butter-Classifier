#!/bin/bash
# Builds ButterClassifier.app: compiles the Swift app in release mode and
# assembles the bundle with the analyzer script + relocatable Python runtime
# inside Resources, so the app is fully self-contained.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_DIR"

APP_NAME="ButterClassifier"
APP_DIR="$PROJECT_DIR/build/$APP_NAME.app"
APP_VERSION="$(tr -d '[:space:]' < "$PROJECT_DIR/VERSION" 2>/dev/null || echo "1.0.0")"
APP_VERSION="${APP_VERSION:-1.0.0}"
BUILD_NUMBER="$(git -C "$PROJECT_DIR" rev-list --count HEAD 2>/dev/null || echo "1")"

if [ ! -x "$PROJECT_DIR/Runtime/python/bin/python3" ]; then
    echo "Runtime not built yet; running python/build_runtime.sh first..."
    "$PROJECT_DIR/python/build_runtime.sh"
fi

if [ -d "/Applications/Xcode.app" ]; then
    export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
fi

echo "==> Building app icon..."
chmod +x scripts/build_icon.sh
./scripts/build_icon.sh

echo "==> Building Swift app (release)..."
swift build -c release

echo "==> Assembling $APP_NAME.app (v$APP_VERSION build $BUILD_NUMBER)..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources/analyzer"

cp ".build/release/$APP_NAME" "$APP_DIR/Contents/MacOS/$APP_NAME"
cp "Sources/ButterClassifier/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

RESOURCE_BUNDLE=".build/release/${APP_NAME}_${APP_NAME}.bundle"
if [ -d "$RESOURCE_BUNDLE/Contents/Resources" ]; then
    cp "$RESOURCE_BUNDLE/Contents/Resources"/*.json "$APP_DIR/Contents/Resources/" 2>/dev/null || true
elif [ -d "$RESOURCE_BUNDLE" ]; then
    cp "$RESOURCE_BUNDLE"/*.json "$APP_DIR/Contents/Resources/" 2>/dev/null || true
else
    cp Sources/ButterClassifier/Resources/*.json "$APP_DIR/Contents/Resources/" 2>/dev/null || true
fi

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>com.butterclassifier.app</string>
    <key>CFBundleName</key>
    <string>Butter Classifier</string>
    <key>CFBundleDisplayName</key>
    <string>Butter Classifier</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string></string>
</dict>
</plist>
PLIST

echo "==> Copying analyzer script + Python runtime (this is the big part)..."
cp python/analyzer/*.py "$APP_DIR/Contents/Resources/analyzer/"
cp -R Runtime/python "$APP_DIR/Contents/Resources/analyzer/python"

echo "==> Cleaning bytecode caches before signing..."
find "$APP_DIR" -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true
find "$APP_DIR" -name "*.pyc" -delete 2>/dev/null || true
xattr -cr "$APP_DIR" 2>/dev/null || true

echo "==> Ad-hoc signing..."
codesign --force --sign - "$APP_DIR/Contents/MacOS/$APP_NAME"
codesign --force --sign - "$APP_DIR"

echo "==> Done: $APP_DIR"
du -sh "$APP_DIR"
