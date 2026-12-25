import CoreMediaIO
import Foundation
import IOKit.audio

// The host app feeds the sink; capture clients see only the source.
// All lifecycle callbacks and frame delivery are serialized on the main queue.
@main
final class CameraProvider: NSObject, CMIOExtensionProviderSource {
    private lazy var provider = CMIOExtensionProvider(source: self, clientQueue: .main)
    private let camera = CameraDeviceSource()

    static func main() throws {
        let service = CameraProvider()
        try service.camera.register(with: service.provider)
        CMIOExtensionProvider.startService(provider: service.provider)
        withExtendedLifetime(service) { CFRunLoopRun() }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.providerManufacturer]
    }
    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let result = CMIOExtensionProviderProperties(dictionary: [:])
        result.manufacturer = "WildSoft"
        return result
    }
    func setProviderProperties(_ properties: CMIOExtensionProviderProperties) throws {}
    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {
        camera.disconnect(client)
    }

}

private final class CameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private lazy var device = CMIOExtensionDevice(localizedName: "WildWebCam",
        deviceID: UUID(uuidString: "FD904591-5E03-4FC4-9FB3-C497E0BE6E33")!, legacyDeviceID: nil, source: self)
    private lazy var source = CameraStream(self, .source, "69147BD4-B03F-457C-8333-D15F41DCD856")
    private lazy var sink = CameraStream(self, .sink, "2132974D-18E8-4B26-B0CC-3A9A73EC95DD")
    private var readers = 0
    private var producer: CMIOExtensionClient?
    private var timer: DispatchSourceTimer?
    private var generation = 0
    private var pending = false
    private var lastSent = CMTime.invalid

    func register(with provider: CMIOExtensionProvider) throws {
        try device.addStream(source.stream)
        try device.addStream(sink.stream)
        try provider.addDevice(device)
    }
    func disconnect(_ client: CMIOExtensionClient) {
        if producer == client { stop(.sink) }
    }
    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }
    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let result = CMIOExtensionDeviceProperties(dictionary: [:])
        result.transportType = kIOAudioDeviceTransportTypeVirtual
        result.model = "WildWebCam"
        return result
    }
    func setDeviceProperties(_ properties: CMIOExtensionDeviceProperties) throws {}

    func start(_ direction: CMIOExtensionStream.Direction, client: CMIOExtensionClient?) throws {
        if direction == .source {
            readers += 1
        } else {
            guard let client, producer == nil else { throw CocoaError(.fileWriteNoPermission) }
            producer = client
        }
        schedule()
    }

    func stop(_ direction: CMIOExtensionStream.Direction) {
        if direction == .source {
            readers = max(0, readers - 1)
        } else {
            generation += 1
            pending = false
            producer = nil
            lastSent = .invalid
        }
        schedule()
    }

    private func schedule() {
        timer?.cancel()
        timer = nil
        guard producer != nil || readers > 0 else { return }
        let clock = DispatchSource.makeTimerSource(queue: .main)
        clock.schedule(deadline: .now(), repeating: producer == nil ? .seconds(1) : .nanoseconds(1_000_000_000 / 120))
        clock.setEventHandler { [weak self] in self?.tick() }
        timer = clock
        clock.resume()
    }

    private func tick() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if readers > 0, !lastSent.isValid || (now - lastSent).seconds >= 1 {
            // Replace a disconnected camera's last frame rather than freezing it in OBS.
            if let blank = blankFrame(now) { send(blank, time: now) }
        }
        guard !pending, let producer else { return }
        pending = true
        let token = generation
        sink.stream.consumeSampleBuffer(from: producer) { [weak self] sample, sequence, _, _, _ in
            DispatchQueue.main.async {
                guard let self, token == self.generation else { return }
                self.pending = false
                guard let sample else { return }
                let time = CMClockGetTime(CMClockGetHostTimeClock())
                defer {
                    self.sink.stream.notifyScheduledOutputChanged(CMIOExtensionScheduledOutput(
                        sequenceNumber: sequence, hostTimeInNanoseconds: Self.nanoseconds(time)))
                }
                guard self.readers > 0, let frame = sample.imageBuffer,
                      CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA else { return }
                let w = CVPixelBufferGetWidth(frame), h = CVPixelBufferGetHeight(frame)
                guard min(w, h) == 1080, max(w, h) == 1920 else { return }
                self.send(sample, time: time)
            }
        }
    }

    private static func nanoseconds(_ time: CMTime) -> UInt64 {
        UInt64(time.convertScale(1_000_000_000, method: .default).value)
    }
    private func send(_ sample: CMSampleBuffer, time: CMTime) {
        lastSent = time
        source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: Self.nanoseconds(time))
    }

    private lazy var black: CVPixelBuffer? = {
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_32BGRA, attrs, &buffer) == noErr,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == noErr else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        address.initializeMemory(as: UInt32.self, repeating: 0xff000000, count: CVPixelBufferGetDataSize(buffer) / 4)
        return buffer
    }()
    private func blankFrame(_ time: CMTime) -> CMSampleBuffer? {
        guard let black, let format = try? CMVideoFormatDescription(imageBuffer: black) else { return nil }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        return try? CMSampleBuffer(imageBuffer: black, formatDescription: format, sampleTiming: timing)
    }
}

private final class CameraStream: NSObject, CMIOExtensionStreamSource {
    private unowned let owner: CameraDeviceSource
    private let direction: CMIOExtensionStream.Direction
    private var writer: CMIOExtensionClient?
    private(set) var stream: CMIOExtensionStream!
    let formats: [CMIOExtensionStreamFormat]

    init(_ owner: CameraDeviceSource, _ direction: CMIOExtensionStream.Direction, _ id: String) {
        self.owner = owner
        self.direction = direction
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCVPixelFormatType_32BGRA,
            width: 1920, height: 1080, extensions: nil, formatDescriptionOut: &format)
        formats = [CMIOExtensionStreamFormat(formatDescription: format!,
            maxFrameDuration: CMTime(value: 1, timescale: 15), minFrameDuration: CMTime(value: 1, timescale: 60),
            validFrameDurations: nil)]
        super.init()
        stream = CMIOExtensionStream(localizedName: direction == .source ? "WildWebCam" : "WildWebCam Input",
            streamID: UUID(uuidString: id)!, direction: direction, clockType: .hostTime, source: self)
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        var keys: Set<CMIOExtensionProperty> = [.streamActiveFormatIndex, .streamFrameDuration]
        if direction == .sink { keys.formUnion([.streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup]) }
        return keys
    }
    private var duration = CMTime(value: 1, timescale: 30)
    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = CMIOExtensionStreamProperties(dictionary: [:])
        result.activeFormatIndex = 0
        result.frameDuration = duration
        if direction == .sink {
            result.sinkBufferQueueSize = 2
            result.sinkBuffersRequiredForStartup = 1
        }
        return result
    }
    func setStreamProperties(_ properties: CMIOExtensionStreamProperties) throws {
        if let value = properties.frameDuration, value.isNumeric,
           value >= formats[0].minFrameDuration, value <= formats[0].maxFrameDuration { duration = value }
    }
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        if direction == .source { return true }
        guard stream.streamingClients.isEmpty else { return false }
        writer = client
        return true
    }
    func startStream() throws { try owner.start(direction, client: writer) }
    func stopStream() throws { writer = nil; owner.stop(direction) }
}
