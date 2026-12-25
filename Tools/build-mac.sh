#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
swift build -j 3 -c "$config" --product WildWebCam
bin="$(swift build -c "$config" --show-bin-path)/WildWebCam"
app="$PWD/dist/WildWebCam.app"
icons=".build/AppIcon.iconset"
mkdir -p "$app/Contents/"{MacOS,Resources} "$icons"
cp "$bin" "$app/Contents/MacOS/WildWebCam"
cp Mac/Info.plist "$app/Contents/"
sourceIcon=iOS/WildWebCam/Assets.xcassets/AppIcon.appiconset/WildWebCam.png
for size in 16 32 128 256 512; do
    sips -Z "$size" "$sourceIcon" --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -Z "$((size*2))" "$sourceIcon" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "$app"
