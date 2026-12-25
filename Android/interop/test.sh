#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build/interop
javac -d build/interop app/src/main/java/com/wildsoft/wildwebcam/Pairing.java app/src/main/java/com/wildsoft/wildwebcam/VideoProfile.java interop/Interop.java
swiftc ../Shared/Pairing.swift interop/main.swift -o build/interop/check
build/interop/check
