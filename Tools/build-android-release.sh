#!/bin/bash
# Reuse the registered Play upload key; never generate a replacement automatically.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
keys="${WILDWEBCAM_SIGNING_DIR:-$HOME/.android/wildwebcam}"
if [[ ! -r "$keys/upload.p12" || ! -r "$keys/password" ]]; then
    echo "Set WILDWEBCAM_SIGNING_DIR to the private upload key directory." >&2
    exit 1
fi
if [[ -n "${JAVA_HOME:-}" ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi
(cd Android && ./gradlew testDebugUnitTest bundleRelease)
mkdir -p dist
bundle=Android/app/build/outputs/bundle/release/app-release.aab
version=$(awk '$1 == "versionCode" { print $2 }' Android/app/build.gradle)
[[ "$version" =~ ^[0-9]+$ ]]
output="dist/WildWebCam-$version.aab"
if [[ -e "$output" ]]; then
    echo "$output already exists. Increment versionCode for a new Play upload." >&2
    exit 1
fi
work=$(mktemp -d "$PWD/dist/.android.XXXXXX")
trap 'rm -rf "$work"' EXIT
jarsigner -keystore "$keys/upload.p12" -storepass:file "$keys/password" \
    -signedjar "$work/build.aab" "$bundle" upload
jarsigner -verify -strict -keystore "$keys/upload.p12" -storepass:file "$keys/password" "$work/build.aab" upload
mv "$work/build.aab" "$output"
echo "$output"
