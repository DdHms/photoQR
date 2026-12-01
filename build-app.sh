#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p .build/clang-cache
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
swift build --disable-sandbox -c release --triple arm64-apple-macosx --product PhotoQR
arm_dir=$(swift build --disable-sandbox -c release --triple arm64-apple-macosx --show-bin-path)
swift build --disable-sandbox -c release --triple x86_64-apple-macosx --product PhotoQR
intel_dir=$(swift build --disable-sandbox -c release --triple x86_64-apple-macosx --show-bin-path)
app="$PWD/.build/PhotoQR.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Sources/Quirc/LICENSE "$app/Contents/Resources/quirc-LICENSE.txt"
/usr/bin/lipo -create "$arm_dir/PhotoQR" "$intel_dir/PhotoQR" -output "$app/Contents/MacOS/PhotoQR"
resources="$app/Contents/Resources"
if [ -f Assets/PhotoQR.png ]; then
    icon_work=$(mktemp -d "$PWD/.build/icon.XXXXXX")
    trap 'rm -rf "$icon_work"' EXIT
    logo=Assets/PhotoQR.png
    side=$(sips -g pixelWidth -g pixelHeight "$logo" | awk '/pixel(Width|Height):/ { if (!min || $2 < min) min = $2 } END { print min }')
    square="$resources/PhotoQRLogo.png"
    sips --cropToHeightWidth "$side" "$side" "$logo" --out "$square" >/dev/null
    for size in 16 32 64 128 256 512 1024; do
        sips -z "$size" "$size" "$square" --out "$icon_work/$size.png" >/dev/null
    done
    python3 - "$icon_work" "$resources/PhotoQR.icns" <<'PYTHON'
from pathlib import Path
from struct import pack
from sys import argv

source, destination = map(Path, argv[1:])
types = {16: b"icp4", 32: b"icp5", 64: b"icp6", 128: b"ic07",
         256: b"ic08", 512: b"ic09", 1024: b"ic10"}
chunks = []
for size, kind in types.items():
    png = (source / f"{size}.png").read_bytes()
    chunks.append(pack(">4sI", kind, len(png) + 8) + png)
payload = b"".join(chunks)
destination.write_bytes(pack(">4sI", b"icns", len(payload) + 8) + payload)
PYTHON
elif [ -f Assets/PhotoQR.icns ]; then
    cp Assets/PhotoQR.icns "$app/Contents/Resources/PhotoQR.icns"
fi
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>PhotoQR</string>
    <key>CFBundleIdentifier</key><string>app.photoqr.desktop</string>
    <key>CFBundleName</key><string>PhotoQR</string>
    <key>CFBundleDisplayName</key><string>PhotoQR</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
if [ -f "$resources/PhotoQR.icns" ]; then
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string PhotoQR.icns' "$app/Contents/Info.plist"
fi
if [ -n "${PHOTOQR_SIGN_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp --sign "$PHOTOQR_SIGN_IDENTITY" "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --strict "$app"
printf '%s\n' "$app"
