import AVFoundation
import Combine
import RelayWire
import SwiftUI

/// Transport, authenticated frame reader and decoder have a single owner.
/// Only one render task can be outstanding; never drop compressed reference frames.
final class Receiver {
    enum Event {
        case waiting
        case verification(String)
        case settings(VideoSettings)
        case image(CVPixelBuffer, Int, Int)
        case output(Bool, String?)
        case failed(String)
    }
    private let socket = Transport()
    private let renderQueue = DispatchQueue(label: "cam.render", qos: .userInitiated)
    private let slot = DispatchSemaphore(value: 1)
    private let camera = CameraOutput()
    private lazy var compositor = Compositor()
    private var commandChannel: Channel?
    private var output = false
    private var framing = Framing()
    private var stopped = false
    var onEvent: ((Event) -> Void)?

    func start(_ route: Route) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do { try receive(route) }
            catch {
                stop()
                onEvent?(.failed(error.localizedDescription))
            }
        }
    }

    private func receive(_ route: Route) throws {
        let identity = try MacIdentity.load()
        try socket.connect(route) { self.onEvent?(.waiting) }
        let pairing = Pairing()
        try socket.write(pairing.hello)
        let channel = try pairing.establish(peerHello: socket.read(69, timeout: 5), isClient: true)
        try socket.write(channel.clientProof(using: identity))
        onEvent?(.verification(channel.code))
        let decoder = Decoder()
        var receivedSettings = false
        var first = true
        while true {
            try autoreleasepool {
                let header = try socket.read(4, timeout: receivedSettings ? 8 : 62)
                let count = header.reduce(0) { ($0 << 8) | Int($1) }
                guard (17...Channel.maxPacket).contains(count) else { throw WireError.size }
                let record = try socket.read(count, timeout: 5)
                let plaintext = try channel.open(record)
                if plaintext.first == 0x80 {
                    let snapshot = try VideoSettings(data: plaintext)
                    if !receivedSettings {
                        renderQueue.async { self.commandChannel = channel }
                        receivedSettings = true
                    }
                    onEvent?(.settings(snapshot))
                    return
                }
                guard receivedSettings else { throw WireError.incompatible }
                let unit = try AccessUnit(plaintext)
                guard !first || unit.idr else { throw VideoError.malformed }
                first = false
                if let buffer = try decoder.decode(unit) {
                    render(buffer, rotation: unit.rotation, phoneMirrored: unit.mirrored)
                }
            }
        }
    }

    private func render(_ buffer: CVPixelBuffer, rotation: Int, phoneMirrored: Bool) {
        guard slot.wait(timeout: .now()) == .success else { return }
        renderQueue.async { [self] in
            defer { slot.signal() }
            guard !stopped else { return }
            do {
                guard let image = try compositor.render(buffer, rotation: rotation,
                                                        phoneMirrored: phoneMirrored, framing: framing) else { return }
                if output {
                    do { try camera.send(image) }
                    catch {
                        camera.stop()
                        output = false
                        onEvent?(.output(false, error.localizedDescription))
                    }
                }
                onEvent?(.image(image, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)))
            } catch {
                onEvent?(.failed(error.localizedDescription))
                stop()
            }
        }
    }

    // Only the render queue writes after the handshake. The socket remains
    // full-duplex so a blocked read cannot delay the user's selection.
    func request(_ request: VideoRequest) {
        renderQueue.async { [self] in
            guard !stopped, let commandChannel else { return }
            do {
                let command = try commandChannel.sealCommand(request.encode())
                try socket.write(command)
            } catch {
                onEvent?(.failed(error.localizedDescription))
                stop()
            }
        }
    }

    func update(_ framing: Framing) {
        renderQueue.async { self.framing = framing }
    }

    func setOutput(_ enabled: Bool) {
        renderQueue.async { [self] in
            guard !stopped else { return }
            do {
                if enabled { try camera.start() } else { camera.stop() }
                output = enabled
                onEvent?(.output(enabled, nil))
            } catch { onEvent?(.output(false, error.localizedDescription)) }
        }
    }

    func stop() {
        socket.cancel()
        renderQueue.async { [self] in
            stopped = true
            commandChannel = nil
            camera.stop()
            output = false
        }
    }
}

/// Describes the rendered pixels, not the camera sensor or the CMIO placeholder.
struct OutputFormat: Equatable {
    let width: Int
    let height: Int
    var label: String { width < height ? "세로 9:16" : "가로 16:9" }
    var resolution: String { "\(width) × \(height)" }

    init(_ buffer: CVPixelBuffer) {
        width = CVPixelBufferGetWidth(buffer)
        height = CVPixelBufferGetHeight(buffer)
    }

    func fitted(in size: CGSize) -> CGSize {
        let scale = min(size.width / CGFloat(width), size.height / CGFloat(height))
        return CGSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale)
    }
}

@MainActor
final class Studio: ObservableObject {
    enum Phase: String {
        case idle = "연결 안 됨", connecting = "연결 중", waiting = "앱 실행 대기", verifying = "승인 대기", live = "수신 중"
    }
    @Published var phase = Phase.idle
    @Published private(set) var selected: CameraDevice?
    @Published var code = ""
    @Published var message: String?
    @Published var outputError: String?
    @Published var output = false
    @Published var switching = false
    @Published var framing = Framing() { didSet { receiver?.update(framing) } }
    @Published private(set) var videoSettings: VideoSettings?
    @Published private(set) var changingProfile = false
    private var profileTimeout: Task<Void, Never>?
    @Published private(set) var outputFormat: OutputFormat?
    @Published private(set) var stats = "영상 없음"
    private(set) var inputResolution = ""
    let layer = AVSampleBufferDisplayLayer()
    private var receiver: Receiver?
    private var fpsStart = CACurrentMediaTime()
    private var frames = 0
    private var activity: NSObjectProtocol?

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func connect(_ device: CameraDevice) {
        guard selected?.route != device.route else { return }
        // Drop the previous preview and stop the camera sink before opening another camera.
        // Queued events from the old receiver are ignored by the identity check below.
        if receiver != nil { disconnect() }
        selected = device
        let next = Receiver()
        receiver = next
        phase = .connecting
        message = nil
        outputError = nil
        next.update(framing)
        next.onEvent = { [weak self, weak next] event in
            DispatchQueue.main.async { [weak self, weak next] in
                guard let self, let next, self.receiver === next else { return }
                self.process(event)
            }
        }
        next.start(device.route)
    }

    private func process(_ event: Receiver.Event) {
        switch event {
        case .waiting:
            phase = .waiting
        case .verification(let code):
            // A remembered Mac goes straight to video. Only show the code
            // when a first-time approval is actually taking time.
            phase = .connecting
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self, weak receiver] in
                guard let self, let receiver, self.receiver === receiver, self.phase == .connecting, self.videoSettings == nil else { return }
                self.code = code
                self.phase = .verifying
                self.log("awaiting phone approval")
            }
        case .settings(let settings):
            profileTimeout?.cancel()
            changingProfile = false
            videoSettings = settings
            if phase == .verifying { phase = .connecting; code = "" }
            message = settings.failed ? "영상 설정을 변경하지 못했습니다. 기존 설정으로 계속합니다." : nil
            log("camera: " + (settings.front ? "front " : "back ") + settings.selected.title +
                "; available: " + settings.profiles.map(\.title).joined(separator: ", "))
        case .image(let buffer, let width, let height):
            if phase != .live {
                phase = .live
                code = ""
                activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "WildWebCam video")
            }
            let format = OutputFormat(buffer)
            let source = "\(width) × \(height)"
            if format != outputFormat || source != inputResolution {
                if format != outputFormat { layer.sampleBufferRenderer.flush() }
                inputResolution = source
                outputFormat = format
                stats = "출력 " + format.resolution
                frames = 0
                fpsStart = CACurrentMediaTime()
                log("received \(width)x\(height) H.264; rendered \(format.width)x\(format.height) BGRA")
            }
            frames += 1
            let elapsed = CACurrentMediaTime() - fpsStart
            if elapsed >= 1 {
                stats = "출력 \(format.resolution)  ·  \(Int((Double(frames)/elapsed).rounded())) fps"
                log(stats)
                fpsStart = CACurrentMediaTime()
                frames = 0
            }
            preview(buffer)
        case .output(let active, let error):
            output = active
            outputError = error
            switching = false
        case .failed(let reason):
            log(reason)
            let awaiting = phase == .verifying
            disconnect()
            message = awaiting ? "휴대폰에서 승인을 완료하지 못했어요. 다시 연결하세요." : reason
        }
    }

    private func log(_ text: String) {
        if CommandLine.arguments.contains("--diagnostics") {
            FileHandle.standardError.write(Data("[WildWebCam] \(text)\n".utf8))
        }
    }

    private func preview(_ image: CVPixelBuffer) {
        let renderer = layer.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        do {
            let format = try CMVideoFormatDescription(imageBuffer: image)
            let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
            let sample = try CMSampleBuffer(imageBuffer: image, formatDescription: format, sampleTiming: timing)
            if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
                let attachment = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(attachment, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            renderer.enqueue(sample)
        } catch { message = "미리보기를 표시할 수 없습니다." }
    }

    func changeProfile(_ profile: VideoProfile) {
        guard phase == .live, let receiver, let settings = videoSettings,
              !changingProfile, profile != settings.selected, settings.profiles.contains(profile) else { return }
        changingProfile = true
        message = nil
        receiver.request(VideoRequest(front: settings.front, profile: profile))
        profileTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(7)) } catch { return }
            self?.changingProfile = false
            self?.message = "설정 확인 응답이 없습니다. 다시 시도하세요."
        }
    }

    func toggleOutput() {
        guard phase == .live, !switching else { return }
        switching = true
        outputError = nil
        receiver?.setOutput(!output)
    }

    func disconnect() {
        profileTimeout?.cancel()
        profileTimeout = nil
        changingProfile = false
        videoSettings = nil
        receiver?.stop()
        receiver = nil
        selected = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        phase = .idle
        code = ""
        stats = "영상 없음"
        outputFormat = nil
        inputResolution = ""
        output = false
        switching = false
        outputError = nil
        message = nil
    }
}
