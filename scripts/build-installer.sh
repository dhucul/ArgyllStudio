#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
bash scripts/build.sh

APP="$PROJECT_DIR/dist/Argyll Studio.app"
PACKAGE_WORK="$(mktemp -d "$PROJECT_DIR/.build/installer.XXXXXX")"
trap 'rm -rf "$PACKAGE_WORK"' EXIT
PAYLOAD="$PACKAGE_WORK/root"
mkdir -p "$PAYLOAD/Applications"
/usr/bin/ditto "$APP" "$PAYLOAD/Applications/Argyll Studio.app"
/usr/bin/codesign --verify --deep --strict "$PAYLOAD/Applications/Argyll Studio.app"
ARCHITECTURES="$(/usr/bin/lipo -archs "$APP/Contents/MacOS/ArgyllStudio" | /usr/bin/tr ' ' ',')"
VERSION="$(python3 scripts/prepare-installer.py --project "$PROJECT_DIR" --output "$PACKAGE_WORK" --architectures "$ARCHITECTURES")"

/usr/bin/pkgbuild --root "$PAYLOAD" --install-location / \
    --identifier local.argyllstudio.pkg --version "$VERSION" \
    --component-plist "$PACKAGE_WORK/components.plist" \
    --scripts "$PACKAGE_WORK/scripts" --ownership recommended \
    "$PACKAGE_WORK/ArgyllStudio-component.pkg"
PACKAGE="$PROJECT_DIR/installer/ArgyllStudio-$VERSION-$ARCHITECTURES.pkg"
/usr/bin/productbuild --distribution "$PACKAGE_WORK/Distribution.xml" \
    --package-path "$PACKAGE_WORK" --resources "$PROJECT_DIR/installer/resources" \
    "$PACKAGE"
(
    cd "$PROJECT_DIR/installer"
    /usr/bin/shasum -a 256 "$(basename "$PACKAGE")" > "$(basename "$PACKAGE").sha256"
)
echo "Installer: $PACKAGE"
