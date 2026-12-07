#!/bin/sh
# Builds build.noindex/XliteMouseControl.app: a universal (arm64 + x86_64) binary from Sources/, the translations
# (Resources/<lang>.lproj, checked against the code by scripts/check-strings.py first), Info.plist, icon,
# ad-hoc signature. Used by install.sh locally and by the release workflow in CI.
#   VERSION=1.2.0 ./build.sh   (default: the latest git tag without "v", else 0.0.0)
set -eu
cd "$(dirname "$0")"
LABEL=org.anybyte.xlite-mouse-control
MIN_MACOS=12.0
VERSION="${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
APP=build.noindex/XliteMouseControl.app

python3 -I scripts/check-strings.py
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build.noindex/obj
for arch in arm64 x86_64; do
    swiftc -O -whole-module-optimization -target "$arch-apple-macos$MIN_MACOS" -o "build.noindex/obj/XliteMouseControl-$arch" Sources/*.swift Sources/UI/*.swift
done
lipo -create -output "$APP/Contents/MacOS/XliteMouseControl" build.noindex/obj/XliteMouseControl-arm64 build.noindex/obj/XliteMouseControl-x86_64
ICON=$(cat icon/compiled/name)
cp "icon/compiled/$ICON.icns" icon/compiled/Assets.car "$APP/Contents/Resources/"
cp -R Resources/*.lproj "$APP/Contents/Resources/"
LOCS=$(for d in Resources/*.lproj; do printf '<string>%s</string>' "$(basename "$d" .lproj)"; done)

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>XliteMouseControl</string>
  <key>CFBundleExecutable</key><string>XliteMouseControl</string>
  <key>CFBundleIconFile</key><string>$ICON</string>
  <key>CFBundleIconName</key><string>$ICON</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <key>LSUIElement</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>$LOCS</array>
</dict></plist>
EOF
# Designated requirement by identifier, not cdhash: the Input Monitoring grant survives rebuilds.
codesign --force --sign - --identifier "$LABEL" -r="designated => identifier \"$LABEL\"" "$APP"
echo "built $APP ($VERSION)"
