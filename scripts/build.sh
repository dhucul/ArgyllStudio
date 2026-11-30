#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
export CLANG_MODULE_CACHE_PATH="$PROJECT_DIR/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PROJECT_DIR/.build/module-cache"
swift build -c release --disable-sandbox --cache-path .build-cache --config-path .build-config --security-path .build-security
BIN_DIR="$(swift build -c release --show-bin-path --disable-sandbox --cache-path .build-cache --config-path .build-config --security-path .build-security)"
APP="$PROJECT_DIR/dist/Argyll Studio.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/ArgyllStudio" "$APP/Contents/MacOS/ArgyllStudio"
ditto "$BIN_DIR/ArgyllStudio_ArgyllCore.bundle" "$APP/Contents/Resources/ArgyllStudio_ArgyllCore.bundle"
cp Resources/Info.plist "$APP/Contents/Info.plist"
python3 scripts/render-control-reference.py docs/Controls-and-commands.md "$APP/Contents/Resources/ControlReference.html"
if [[ ! -f .build/AppIcon.icns ]]; then
    swift scripts/make-icon.swift "$PROJECT_DIR/.build"
fi
cp .build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"
/usr/bin/codesign --force --sign - "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"
echo "Built: $APP"
