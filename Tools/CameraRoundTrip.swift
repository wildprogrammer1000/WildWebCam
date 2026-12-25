import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

/// Opt-in, off-air test. Uses only the OBS extension's CMIO sink and source.
/// swiftc Mac/Sources/WildWebCam/OBSCamera.swift Tools/CameraRoundTrip.swift -o .build/roundtrip
/// .build/roundtrip --test-pattern
@main
struct CameraRoundTrip {
    private static let obsUID = "7626645E-4425-469E-9D8B-97E0FA59AC75"
    private struct Pattern {
        let width: Int
        let height: Int
        let colors: [UInt32]
    }
    // BGRA in memory on little-endian Macs.
    private static let bars: [UInt32] = [
        0xFFFFFFFF, 0xFFFFFF00, 0xFF00FFFF, 0xFF00FF00,
        0xFFFF00FF, 0xFFFF0000, 0xFF0000FF, 0xFF000000
    ]

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func main() {
        guard CommandLine.arguments.dropFirst() == ["--test-pattern"] else {
            print("방송·녹화 중에는 실행하지 마세요. 약 3초간 OBS Virtual Camera에 색상 막대를 보냅니다.")
            print("사용법: .build/roundtrip --test-pattern")
            exit(2)
        }
        do { try run() }
        catch {
            print("실패: \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func run() throws {
        let device = try findOBS()
        let sources = try ids(device, kCMIODevicePropertyStreams, scope: kCMIODevicePropertyScopeInput)
        guard sources.count == 1, let source = sources.first else {
            throw Failure("OBS Virtual Camera의 입력 스트림을 하나로 확인할 수 없습니다.")
        }
        let patterns = [
            Pattern(width: 1920, height: 1080, colors: bars),
            Pattern(width: 1080, height: 1920, colors: bars),
            Pattern(width: 1920, height: 1080, colors: Array(bars.reversed()))
        ]
        let frames = try patterns.map(makeFrame)
        try requireIdle(device)
        var rawQueue: Unmanaged<CMSimpleQueue>?
        let copy = CMIOStreamCopyBufferQueue(source, { _, _, _ in }, nil, &rawQueue)
        guard copy == noErr, let queue = rawQueue?.takeRetainedValue() else {
            throw Failure("OBS 입력 큐를 열 수 없습니다. (\(copy))")
        }

        let start = CMIODeviceStartStream(device, source)
        guard start == noErr else { throw Failure("OBS 입력을 시작할 수 없습니다. (\(start))") }
        defer {
            CMIODeviceStopStream(device, source)
            // CMIO transfers one retained CMSampleBuffer per dequeued element.
            while let element = CMSimpleQueueDequeue(queue) {
                Unmanaged<CMSampleBuffer>.fromOpaque(element).release()
            }
        }
        let camera = OBSCamera()
        try camera.start()
        defer { camera.stop() }

        print("OBS Virtual Camera → 1920×1080 → 1080×1920 → 1920×1080 전환 검사 중…")
        var counts = [0, 0, 0], received = 0
        let begin = ContinuousClock.now
        var nextSend = begin
        let finish = begin + .seconds(3)
        while ContinuousClock.now < finish {
            let now = ContinuousClock.now
            if now >= nextSend {
                let phase = min(2, Int(begin.duration(to: now).components.seconds))
                try camera.send(frames[phase])
                nextSend = now + .milliseconds(33)
            }
            while let element = CMSimpleQueueDequeue(queue) {
                let sample = Unmanaged<CMSampleBuffer>.fromOpaque(element).takeRetainedValue()
                received += 1
                guard let image = CMSampleBufferGetImageBuffer(sample),
                      let format = sample.formatDescription else { continue }
                let size = CMVideoFormatDescriptionGetDimensions(format)
                guard Int(size.width) == CVPixelBufferGetWidth(image),
                      Int(size.height) == CVPixelBufferGetHeight(image) else { continue }
                if let index = patterns.firstIndex(where: { matches(image, $0) }) { counts[index] += 1 }
            }
            // Service CMIO callbacks while waiting for the next frame.
            if !RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005)) {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        print("수신 \(received)프레임 · 가로 \(counts[0]) · 세로 \(counts[1]) · 다시 가로 \(counts[2])")
        guard counts.allSatisfy({ $0 >= 3 }) else {
            throw Failure("일부 방향의 영상이 돌아오지 않았습니다. OBS 카메라 확장과 macOS 카메라 접근 권한을 확인하세요.")
        }
        print("통과: OBS 가상 카메라에서 가로·세로·가로 전환을 확인했습니다.")
    }

    private static func makeFrame(_ pattern: Pattern) throws -> CVPixelBuffer {
        let width = pattern.width, height = pattern.height, colors = pattern.colors
        var result: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &result) == kCVReturnSuccess,
              let image = result, CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else {
            throw Failure("테스트 영상을 만들 수 없습니다.")
        }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { throw Failure("프레임 메모리가 없습니다.") }
        let stride = CVPixelBufferGetBytesPerRow(image), barWidth = width / colors.count
        for y in 0..<height {
            let row = (base + y * stride).assumingMemoryBound(to: UInt32.self)
            for (x, color) in colors.enumerated() {
                (row + x * barWidth).initialize(repeating: color.littleEndian, count: barWidth)
            }
        }
        return image
    }

    private static func matches(_ image: CVPixelBuffer, _ pattern: Pattern) -> Bool {
        let width = pattern.width, height = pattern.height, colors = pattern.colors
        guard CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { return false }
        let row = (base + (height / 2) * CVPixelBufferGetBytesPerRow(image)).assumingMemoryBound(to: UInt32.self)
        for (x, color) in colors.enumerated() {
            let pixel = UInt32(littleEndian: row[(2 * x + 1) * width / (2 * colors.count)])
            for shift in [0, 8, 16] {
                let delta = Int((pixel >> shift) & 255) - Int((color >> shift) & 255)
                if abs(delta) > 12 { return false }
            }
        }
        return true
    }

    // Match only the known virtual camera. There is deliberately no default
    // device fallback and no AVCaptureSession that could open a physical camera.
    private static func findOBS() throws -> CMIODeviceID {
        for id in try ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices) {
            var property = address(kCMIODevicePropertyDeviceUID)
            var value: Unmanaged<CFString>?
            var used: UInt32 = 0
            let size = UInt32(MemoryLayout.size(ofValue: value))
            guard CMIOObjectGetPropertyData(id, &property, 0, nil, size, &used, &value) == noErr,
                  let uid = value?.takeRetainedValue() else { continue }
            if (uid as String).uppercased() == obsUID { return id }
        }
        throw Failure("OBS Virtual Camera를 찾지 못했습니다.")
    }

    private static func requireIdle(_ device: CMIODeviceID) throws {
        var property = address(kCMIODevicePropertyDeviceIsRunningSomewhere)
        var busy: UInt32 = 1, used: UInt32 = 0
        let size = UInt32(MemoryLayout.size(ofValue: busy))
        guard CMIOObjectGetPropertyData(device, &property, 0, nil, size, &used, &busy) == noErr,
              used == size, busy == 0 else {
            throw Failure("OBS Virtual Camera가 사용 중이거나 상태를 확인할 수 없어 검사를 중단했습니다.")
        }
    }

    private static func address(_ selector: Int, scope: Int = kCMIOObjectPropertyScopeGlobal) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: UInt32(selector), mScope: UInt32(scope),
                                  mElement: UInt32(kCMIOObjectPropertyElementMain))
    }

    private static func ids(_ object: CMIOObjectID, _ selector: Int,
                            scope: Int = kCMIOObjectPropertyScopeGlobal) throws -> [CMIOObjectID] {
        var property = address(selector, scope: scope)
        var size: UInt32 = 0, used: UInt32 = 0
        let stride = UInt32(MemoryLayout<CMIOObjectID>.stride)
        let error = Failure("카메라 장치 또는 스트림을 조회할 수 없습니다.")
        guard CMIOObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr,
              size > 0, size.isMultiple(of: stride) else { throw error }
        var result = [CMIOObjectID](repeating: 0, count: Int(size / stride))
        guard CMIOObjectGetPropertyData(object, &property, 0, nil, size, &used, &result) == noErr,
              used == size else { throw error }
        return result
    }
}
