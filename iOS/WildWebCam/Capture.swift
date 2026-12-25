import AVFoundation
import SwiftUI

// Initialize callbacks before starting; mutate camera and server state only on queue.
final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "com.wildsoft.wildwebcam.capture", qos: .userInitiated)
    lazy var server: StreamServer = {
        let server = StreamServer(queue: queue)
        server.applyProfile = { [weak self] profile in
            guard let self else { throw CaptureError.unavailable }
            try self.changeProfile(profile)
        }
        return server
    }()
    var cameraChanged: ((AVCaptureDevice?) -> Void)?
    var zoomChanged: ((CGFloat, ClosedRange<CGFloat>) -> Void)?
    private var mirrorFlag: UInt8 = 0
    var failure: ((String) -> Void)?
    private var running = false
    // Deliberate pause survives foreground transitions in this app session.
    // Temporary system dialogs and camera changes never toggle this flag.
    private var paused = false
    private var input: AVCaptureDeviceInput?
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private let output = AVCaptureVideoDataOutput()
    private var formats: [VideoProfile: AVCaptureDevice.Format] = [:]
    private var firstValidTime: CMTime?

    #if targetEnvironment(simulator)
    var testImage: ((CGImage) -> Void)?
    private var testCamera: TestCamera?
    private var simulatedZoom: CGFloat = 1
    private let simulatedRange: ClosedRange<CGFloat> = 1...8
    #endif

    func start() {
        guard !running else { return }
        running = true
        #if targetEnvironment(simulator)
        let test = TestCamera(queue: queue)
        testCamera = test
        test.start { [weak self] buffer, time, image in
            guard let self else { return }
            if let image { self.testImage?(image) }
            self.server.submit(buffer, timestamp: time, rotation: self.mirrorFlag)
        }
        zoomChanged?(simulatedZoom, simulatedRange)
        cameraChanged?(nil)
        server.onSettingsChange?(server.settings)
        #else
        do {
            if input == nil { try configure(position: .back) }
            session.startRunning()
            guard session.isRunning else { throw CaptureError.unavailable }
            firstValidTime = nil
            reportCamera()
        } catch {
            stop()
            failure?(error.localizedDescription)
            return
        }
        #endif
        if !paused { server.start() }
    }

    func stop() {
        server.stop()
        running = false
        #if targetEnvironment(simulator)
        testCamera = nil
        #else
        if session.isRunning { session.stopRunning() }
        #endif
    }

    func setSharing(_ enabled: Bool) {
        paused = !enabled
        if !enabled { server.stop() }
        else if running { server.start() }
    }

    func flip() {
        guard running, let device = input?.device else { return }
        do {
            try configure(position: device.position == .front ? .back : .front)
            reportCamera()
        } catch {
            failure?(error.localizedDescription)
        }
    }

    func setMirrored(_ value: Bool) {
        // The receiver applies horizontal mirroring after rotating upright.
        // Never reflect the raw sensor image or the compressed bitstream.
        mirrorFlag = value ? 0x04 : 0
    }

    private func zoomRange(for device: AVCaptureDevice) -> ClosedRange<CGFloat> {
        let lower = max(1, device.minAvailableVideoZoomFactor)
        let upper = min(device.activeFormat.videoMaxZoomFactor, device.maxAvailableVideoZoomFactor)
        return lower...max(lower, upper)
    }

    private func reportCamera() {
        guard let device = input?.device else { return }
        zoomChanged?(device.videoZoomFactor, zoomRange(for: device))
        cameraChanged?(device)
    }

    func setZoom(_ value: CGFloat, cameraID: String?) {
        guard running, value.isFinite else { return }
        #if targetEnvironment(simulator)
        simulatedZoom = min(simulatedRange.upperBound, max(simulatedRange.lowerBound, value))
        zoomChanged?(simulatedZoom, simulatedRange)
        #else
        // A queued gesture from the previous lens must not zoom a newly flipped camera.
        guard let device = input?.device, device.uniqueID == cameraID else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let range = zoomRange(for: device)
            device.videoZoomFactor = min(range.upperBound, max(range.lowerBound, value))
            zoomChanged?(device.videoZoomFactor, range)
        } catch {
            failure?("카메라 확대 배율을 변경하지 못했습니다.")
        }
        #endif
    }

    private func configure(position: AVCaptureDevice.Position) throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
        else { throw CaptureError.unavailable }
        let next = try AVCaptureDeviceInput(device: device)
        let candidates = Self.videoModes(for: device)
        let profiles = candidates.keys.sorted { ($0.width, $0.height, $0.fps) < ($1.width, $1.height, $1.fps) }
        guard let preferred = profiles.min(by: { Self.distance($0) < Self.distance($1) }) else {
            throw CaptureError.unavailable
        }
        let front = position == .front
        let stored = UserDefaults.standard.data(forKey: Self.preferenceKey(front: front))
            .flatMap { try? VideoRequest(data: $0) }
        var choices = [preferred]
        if let stored, stored.front == front, stored.profile != preferred, candidates[stored.profile] != nil {
            choices.insert(stored.profile, at: 0)
        }
        for profile in choices {
            guard let format = candidates[profile] else { continue }
            let settings = VideoSettings(front: front, profiles: profiles, selected: profile)
            if server.updateSettings(settings, applying: {
                try self.install(next, format: format, fps: profile.fps)
            }) {
                formats = candidates
                return
            }
        }
        throw CaptureError.unavailable
    }

    private static func preferenceKey(front: Bool) -> String {
        front ? "videoProfile.front" : "videoProfile.back"
    }

    private static func distance(_ mode: VideoProfile) -> Int {
        abs(mode.width - 1280) + abs(mode.height - 720) + 4 * abs(mode.fps - 30)
    }

    // Use only native 8-bit, full-size camera modes that VideoToolbox can encode.
    // Prefer 420v and ordinary video formats over high-speed sensor variants.
    private static func videoModes(for device: AVCaptureDevice) -> [VideoProfile: AVCaptureDevice.Format] {
        typealias Format = AVCaptureDevice.Format
        let videoRange = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var available: [VideoProfile: Format] = [:]
        var supportedSizes: [Int: Bool] = [:]
        func rank(_ format: Format) -> (Int, Double, Float) {
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let maxRate = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return (subtype == videoRange ? 0 : 1, maxRate, -format.videoFieldOfView)
        }
        for format in device.formats {
            let description = format.formatDescription
            let pixel = CMFormatDescriptionGetMediaSubType(description)
            let dimensions = CMVideoFormatDescriptionGetDimensions(description)
            let width = Int(dimensions.width), height = Int(dimensions.height)
            guard pixel == videoRange || pixel == fullRange, width >= height,
                  (1...3840).contains(width), (1...2160).contains(height),
                  !format.unsupportedCaptureOutputClasses.contains(where: { $0 == AVCaptureVideoDataOutput.self })
            else { continue }
            let size = (width << 16) | height
            if supportedSizes[size] == nil {
                supportedSizes[size] = H264Encoder.supports(width: width, height: height)
            }
            guard supportedSizes[size] == true else { continue }
            for range in format.videoSupportedFrameRateRanges {
                var rates = [15, 24, 25, 30, 50, 60].filter { fps in
                    let duration = CMTime(value: 1, timescale: Int32(fps))
                    return range.minFrameDuration <= duration && duration <= range.maxFrameDuration
                }
                if rates.isEmpty {
                    let upper = Int(min(60, range.maxFrameRate).rounded(.down))
                    if upper > 0, Double(upper) >= range.minFrameRate { rates.append(upper) }
                }
                for fps in rates {
                    let profile = VideoProfile(width: width, height: height, fps: fps)
                    if let current = available[profile], rank(current) <= rank(format) { continue }
                    available[profile] = format
                }
            }
        }
        let wide = available.filter { $0.key.width * 9 == $0.key.height * 16 }
        let modes = wide.isEmpty ? available : wide
        guard modes.count > 128 else { return modes }
        return Dictionary(uniqueKeysWithValues: modes.sorted { distance($0.key) < distance($1.key) }
            .prefix(128).map { ($0.key, $0.value) })
    }

    private func changeProfile(_ profile: VideoProfile) throws {
        guard running, let input, let format = formats[profile] else { throw CaptureError.unavailable }
        try install(input, format: format, fps: profile.fps)
        let front = input.device.position == .front
        let request = VideoRequest(front: front, profile: profile)
        if let data = try? request.encode() {
            UserDefaults.standard.set(data, forKey: Self.preferenceKey(front: front))
        }
        reportCamera()
    }

    private func install(_ next: AVCaptureDeviceInput, format: AVCaptureDevice.Format, fps: Int) throws {
        let device = next.device
        let previous = input
        let flipped = previous !== next
        let oldZoom = flipped ? 1 : device.videoZoomFactor
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
            // A queued callback from the old lens can have identical dimensions.
            firstValidTime = session.synchronizationClock.map { CMClockGetTime($0) }
        }
        if flipped {
            if let previous { session.removeInput(previous) }
            guard session.canAddInput(next) else {
                if let previous { session.addInput(previous) }
                throw CaptureError.unavailable
            }
            session.addInput(next)
        }
        do {
            if !session.outputs.contains(output) {
                guard session.canAddOutput(output) else { throw CaptureError.unavailable }
                output.alwaysDiscardsLateVideoFrames = true
                output.automaticallyConfiguresOutputBufferDimensions = false
                output.deliversPreviewSizedOutputBuffers = false
                output.setSampleBufferDelegate(self, queue: queue)
                session.addOutput(output)
            }
            guard let connection = output.connection(with: .video) else { throw CaptureError.unavailable }
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
            device.activeFormat = format
            if #available(iOS 18.0, *), format.isAutoVideoFrameRateSupported {
                device.isAutoVideoFrameRateEnabled = false
            }
            let interval = CMTime(value: 1, timescale: Int32(fps))
            device.activeVideoMinFrameDuration = interval
            device.activeVideoMaxFrameDuration = interval
            // Empty settings request the native pixel format at full sensor resolution.
            output.videoSettings = [:]
            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            let range = zoomRange(for: device)
            device.videoZoomFactor = min(range.upperBound, max(range.lowerBound, oldZoom))
            input = next
            if flipped { coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil) }
        } catch {
            if flipped {
                session.removeInput(next)
                if let previous { session.addInput(previous) }
            }
            throw error
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard running, let frame = sampleBuffer.imageBuffer else { return }
        if let firstValidTime, sampleBuffer.presentationTimeStamp < firstValidTime { return }
        firstValidTime = nil
        let angle = coordinator?.videoRotationAngleForHorizonLevelCapture ?? 0
        let quarterTurns = UInt8(Int((angle / 90).rounded()) & 3)
        server.submit(frame, timestamp: sampleBuffer.presentationTimeStamp, rotation: quarterTurns | mirrorFlag)
    }

    private enum CaptureError: LocalizedError {
        case unavailable
        var errorDescription: String? { "카메라를 사용할 수 없습니다. 다른 앱에서 사용 중인지 확인하세요." }
    }
}

@MainActor
final class CameraModel: ObservableObject {
    @Published var state: SharingState = .stopped
    @Published var device: AVCaptureDevice?
    @Published var address: String?
    @Published var ready = false
    @Published var denied = false
    @Published var hasTrustedMac = false
    @Published private(set) var paused = false
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var minZoom: CGFloat = 1
    @Published private(set) var maxZoom: CGFloat = 1
    @Published private(set) var mirrored = false
    @Published private(set) var connectionMode: String?
    @Published private(set) var videoSettings: VideoSettings?
    @Published var error: String?
    #if targetEnvironment(simulator)
    @Published var image: CGImage?
    #endif

    let capture = Capture()
    private var foreground = false
    private var refresh: Timer?

    init() {
        capture.server.onChange = { [weak self] state, error in
            DispatchQueue.main.async {
                self?.state = state
                self?.error = error
                UIApplication.shared.isIdleTimerDisabled = state.active
            }
        }
        capture.server.onTrustChange = { [weak self] trusted in
            DispatchQueue.main.async { self?.hasTrustedMac = trusted }
        }
        capture.server.onConnectionModeChange = { [weak self] mode in
            DispatchQueue.main.async { self?.connectionMode = mode }
        }
        capture.server.onSettingsChange = { [weak self] settings in
            DispatchQueue.main.async { self?.videoSettings = settings }
        }
        capture.zoomChanged = { [weak self] zoom, range in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.minZoom != range.lowerBound { self.minZoom = range.lowerBound }
                if self.maxZoom != range.upperBound { self.maxZoom = range.upperBound }
                self.zoom = zoom
            }
        }
        capture.cameraChanged = { [weak self] device in
            DispatchQueue.main.async {
                self?.ready = true
                self?.device = device
                self?.error = nil
            }
        }
        capture.failure = { [weak self] message in
            DispatchQueue.main.async { self?.error = message }
        }
        #if targetEnvironment(simulator)
        capture.testImage = { [weak self] image in
            DispatchQueue.main.async { self?.image = image }
        }
        #endif
    }

    func activate() async {
        guard !(foreground && ready) else { return }
        foreground = true
        address = localWiFiAddress()
        refresh?.invalidate()
        refresh = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.address = localWiFiAddress() }
        }
        #if !targetEnvironment(simulator)
        let access = await AVCaptureDevice.requestAccess(for: .video)
        guard foreground, !Task.isCancelled else { return }
        denied = !access
        guard access else { return }
        #endif
        capture.queue.async { [capture] in capture.start() }
    }

    func deactivate() {
        foreground = false
        refresh?.invalidate()
        ready = false
        UIApplication.shared.isIdleTimerDisabled = false
        capture.queue.async { [capture] in capture.stop() }
    }

    func setSharing(_ enabled: Bool) {
        paused = !enabled
        capture.queue.async { [capture] in capture.setSharing(enabled) }
    }

    func setVideoProfile(_ profile: VideoProfile) {
        guard ready, let settings = videoSettings else { return }
        let request = VideoRequest(front: settings.front, profile: profile)
        capture.queue.async { [capture] in
            if !capture.server.requestProfile(request) {
                capture.failure?("이 카메라에서는 선택한 해상도와 프레임 속도를 사용할 수 없습니다.")
            }
        }
    }

    func setZoom(_ value: CGFloat) {
        guard ready, value.isFinite else { return }
        let cameraID = device?.uniqueID
        capture.queue.async { [capture] in capture.setZoom(value, cameraID: cameraID) }
    }

    func toggleMirror() {
        mirrored.toggle()
        capture.queue.async { [capture, mirrored] in capture.setMirrored(mirrored) }
    }

    func forgetMac() { capture.queue.async { [capture] in capture.server.forgetMac() } }
    func flip() { capture.queue.async { [capture] in capture.flip() } }
    func decide(_ id: UUID, allow: Bool) {
        capture.queue.async { [capture] in capture.server.decide(id, allow: allow) }
    }
}
