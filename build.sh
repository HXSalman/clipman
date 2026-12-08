#!/bin/bash
# Builds ClipMan.app from main.swift (needs Xcode Command Line Tools)
set -e
cd "$(dirname "$0")"

APP="ClipMan.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling…"
swiftc -O -o "$APP/Contents/MacOS/ClipMan" main.swift

# --- App icon ---
if [ -f AppIcon.icns ]; then
    cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
elif [ -f AppIcon.png ] && command -v iconutil >/dev/null 2>&1; then
    echo "Building icon…"
    SET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$SET"
    for s in 16 32 128 256 512; do
        sips -z $s $s AppIcon.png --out "$SET/icon_${s}x${s}.png" >/dev/null
        d=$((s*2))
        sips -z $d $d AppIcon.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$SET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>ClipMan</string>
    <key>CFBundleIdentifier</key><string>com.salman.clipman</string>
    <key>CFBundleName</key><string>ClipMan</string>
    <key>CFBundleDisplayName</key><string>ClipMan</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>© 2026 Salman. All rights reserved.</string>
</dict>
</plist>
PLIST

# Ad-hoc sign so macOS lets it run and remember the Accessibility permission
codesign --force --deep --sign - "$APP"

echo ""
echo "Done: $(pwd)/$APP"
echo "Run it with:  open $APP"
