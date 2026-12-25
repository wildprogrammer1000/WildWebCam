#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc Shared/Pairing.swift iOS/WildWebCam/H264Encoder.swift Mac/Sources/WildWebCam/Video.swift Tools/PipelineTest.swift -o .build/pipeline-test
.build/pipeline-test
swiftc Shared/Pairing.swift iOS/WildWebCam/{StreamServer,H264Encoder}.swift Mac/Sources/WildWebCam/{Transport,USBDiscovery,Video}.swift Tools/LoopbackTest.swift -o .build/loopback-test
.build/loopback-test
swiftc iOS/WildWebCam/CameraOrientation.swift Tools/OrientationTest.swift -o .build/orientation-test
.build/orientation-test
