#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM to your Apple Developer Team ID}"
xcodebuild -project Mac/Camera/WildCamera.xcodeproj -scheme 'WildWebCam Camera' \
    -configuration Release -destination 'platform=macOS' -derivedDataPath "$PWD/.build/Camera" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" CODE_SIGN_IDENTITY="Apple Development" build
app="$PWD/.build/Camera/Build/Products/Release/WildWebCam Camera.app"
codesign --verify --strict --deep "$app"
echo "$app"
