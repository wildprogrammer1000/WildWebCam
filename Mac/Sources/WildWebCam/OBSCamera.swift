import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

/// Single producer, called on the renderer's serial queue. This is the output
/// (sink) side of the installed OBS camera extension, not a capture session.
final class OBSCamera {
    // OBSCameraDeviceUUID in OBS's mac-camera-extension Info.plist. Never fall
    // back to a similarly named device: the feed may contain private video.
    private static let deviceUID = "7626645E-4425-469E-9D8B-97E0FA59AC75"

    private struct Output {
        let device: CMIODeviceID
        let stream: CMIOStreamID
    }

    private struct CameraError: LocalizedError {
        let message: String
        var errorDescription: String? { message }

        init(_ message: String, status: OSStatus? = nil) {
            self.message = message + (status.map { " (오류 \($0))" } ?? "")
        }
    }

    private var active: (output: Output, queue: CMSimpleQueue)?
    private var fullSince: ContinuousClock.Instant?

    static func isAvailable() -> Bool {
        (try? findOutput()) != nil
    }

    func start() throws {
        guard active == nil else { return }
        let output = try Self.findOutput()
        var pointer: Unmanaged<CMSimpleQueue>?
        let queueStatus = CMIOStreamCopyBufferQueue(output.stream, { _, _, _ in }, nil, &pointer)
        guard queueStatus == noErr, let queue = pointer?.takeRetainedValue() else {
            throw CameraError("OBS 가상 카메라의 영상 큐를 열 수 없습니다.", status: queueStatus)
        }
        let status = CMIODeviceStartStream(output.device, output.stream)
        guard status == noErr else {
            throw CameraError("OBS의 ‘가상 카메라 시작’ 기능을 끄고 다시 시도하세요.", status: status)
        }
        active = (output, queue)
    }

    func send(_ buffer: CVPixelBuffer) throws {
        guard let (_, queue) = active else {
            throw CameraError("OBS 가상 카메라가 시작되지 않았습니다.")
        }

        // The extension has a one-frame queue. Never block decoding or build
        // up latency when the consumer is late; a sustained stall is an error.
        if CMSimpleQueueGetCount(queue) >= CMSimpleQueueGetCapacity(queue) {
            let now = ContinuousClock.now
            if let fullSince, now - fullSince > .seconds(3) {
                throw CameraError("OBS 가상 카메라가 응답하지 않습니다. 출력을 다시 시작하세요.")
            }
            fullSince = fullSince ?? now
            return
        }
        fullSince = nil

        let sample = try Self.makeSample(buffer)

        // CMSimpleQueue stores raw pointers. A successful enqueue transfers one
        // retained sample to CMIO; on failure it remains our responsibility.
        let owned = Unmanaged.passRetained(sample)
        let status = CMSimpleQueueEnqueue(queue, element: owned.toOpaque())
        if status != noErr {
            owned.release()
            if status != kCMSimpleQueueError_QueueIsFull {
                throw CameraError("OBS 가상 카메라에 영상을 전달할 수 없습니다.", status: status)
            }
        }
    }

    // The advertised OBS stream format describes its idle placeholder.
    // Like the OBS producer, tag every live sample with its actual dimensions.
    // Keep the same stream open across portrait/landscape transitions.
    static func makeSample(_ buffer: CVPixelBuffer) throws -> CMSampleBuffer {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard max(width, height) == 1920, min(width, height) == 1080,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
            throw CameraError("OBS 출력에는 1920×1080 또는 1080×1920 BGRA 영상이 필요합니다.")
        }
        let timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        do {
            let format = try CMVideoFormatDescription(imageBuffer: buffer)
            return try CMSampleBuffer(imageBuffer: buffer, formatDescription: format, sampleTiming: timing)
        } catch {
            throw CameraError("OBS용 \(width)×\(height) 영상 프레임을 생성할 수 없습니다.")
        }
    }

    func stop() {
        guard let (output, _) = active else { return }
        CMIODeviceStopStream(output.device, output.stream)
        active = nil
        fullSince = nil
    }

    deinit { stop() }

    private static func findOutput() throws -> Output {
        let devices = try objectIDs(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices)
        guard let device = devices.first(where: { id in
            let uid: CFString? = copyProperty(id, kCMIODevicePropertyDeviceUID)
            return (uid as String?)?.uppercased() == deviceUID
        }) else {
            throw CameraError("OBS Virtual Camera를 찾지 못했습니다. OBS에서 가상 카메라를 한 번 시작한 뒤 중지하고, 시스템 설정에서 카메라 확장을 허용하세요.")
        }

        // Scope to outputs instead of relying on the ordering of source/sink.
        let streams = try objectIDs(device, kCMIODevicePropertyStreams, scope: kCMIODevicePropertyScopeOutput)
        for stream in streams {
            guard let format: CMVideoFormatDescription = copyProperty(stream, kCMIOStreamPropertyFormatDescription),
                  CMFormatDescriptionGetMediaSubType(format) == kCVPixelFormatType_32BGRA else { continue }
            let size = CMVideoFormatDescriptionGetDimensions(format)
            if max(size.width, size.height) == 1920 && min(size.width, size.height) == 1080 {
                return Output(device: device, stream: stream)
            }
        }
        throw CameraError("호환되는 OBS 가상 카메라 출력이 없습니다. OBS를 최신 버전으로 업데이트하세요.")
    }

    private static func address(_ selector: Int, scope: Int = kCMIOObjectPropertyScopeGlobal) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: UInt32(selector), mScope: UInt32(scope),
                                  mElement: UInt32(kCMIOObjectPropertyElementMain))
    }

    // Both DeviceUID and FormatDescription return a caller-owned CF object.
    private static func copyProperty<T: AnyObject>(_ id: CMIOObjectID, _ selector: Int) -> T? {
        var property = address(selector)
        var value: Unmanaged<T>?
        let size = UInt32(MemoryLayout.size(ofValue: value))
        var used: UInt32 = 0
        let result = CMIOObjectGetPropertyData(id, &property, 0, nil, size, &used, &value)
        guard result == noErr, used == size else { return nil }
        return value?.takeRetainedValue()
    }

    private static func objectIDs(_ id: CMIOObjectID, _ selector: Int,
                                  scope: Int = kCMIOObjectPropertyScopeGlobal) throws -> [CMIOObjectID] {
        var property = address(selector, scope: scope)
        var size: UInt32 = 0
        let sizeStatus = CMIOObjectGetPropertyDataSize(id, &property, 0, nil, &size)
        guard sizeStatus == noErr else {
            throw CameraError("카메라 목록을 조회할 수 없습니다.", status: sizeStatus)
        }
        guard size > 0 else { return [] }
        let stride = UInt32(MemoryLayout<CMIOObjectID>.stride)
        guard size.isMultiple(of: stride) else { throw CameraError("카메라 목록 형식이 잘못되었습니다.") }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size / stride))
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(id, &property, 0, nil, size, &used, &ids)
        guard status == noErr else { throw CameraError("카메라 목록을 읽을 수 없습니다.", status: status) }
        return Array(ids.prefix(Int(used / stride)))
    }
}
