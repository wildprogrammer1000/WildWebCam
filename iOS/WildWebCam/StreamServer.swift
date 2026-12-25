import Foundation
import Network
import CoreMedia
#if os(iOS)
import dnssd
#endif

enum SharingState: Equatable {
    case stopped, starting, waiting, verifying(UUID, String), streaming
    var active: Bool { self != .stopped }
}

// All state, including encoder admission, is isolated to the capture queue.
final class StreamServer {
    let queue: DispatchQueue
    var onChange: ((SharingState, String?) -> Void)?
    private var listener: NWListener?
    private var peer: NWConnection?
    private var channel: Channel?
    private var timeout: DispatchWorkItem?
    private var pending: (id: UUID, key: Data)?
    private var trustedKey: Data?
    var hasTrustedMac: Bool { trustedKey != nil }
    var onTrustChange: ((Bool) -> Void)?
    var onConnectionModeChange: ((String?) -> Void)?
    private var encoder: H264Encoder?
    private var inFlight = 0
    private(set) var settings: VideoSettings
    var applyProfile: ((VideoProfile) throws -> Void)?
    var onSettingsChange: ((VideoSettings) -> Void)?
    #if os(iOS)
    private var advertisement: WiFiAdvertisement?
    #endif

    init(queue: DispatchQueue) {
        self.queue = queue
        var profiles = [H264Encoder.standard]
        #if os(macOS)
        // Synthetic formats for the loopback harness. The simulator's
        // generated test pattern, in contrast, is fixed at 720p30.
        profiles += [VideoProfile(width: 1280, height: 720, fps: 60),
                     VideoProfile(width: 1920, height: 1080, fps: 30)]
        #endif
        settings = VideoSettings(front: false, profiles: profiles, selected: H264Encoder.standard)
    }

    func start() {
        guard listener == nil else { return }
        #if os(iOS)
        // The developer-installed key, if present, has the same representation
        // and requires exactly the same session proof as an in-app approval.
        trustedKey = try? TrustedMac.read()
        #endif
        onTrustChange?(hasTrustedMac)
        onChange?(.starting, nil)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.prohibitedInterfaceTypes = [.cellular]
        do {
            #if os(macOS)
            // The integration harness runs only on loopback; never publish its synthetic source.
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 49172)
            let next = try NWListener(using: params)
            #else
            let next = try NWListener(using: params, on: 49172)
            #endif
            listener = next
            next.stateUpdateHandler = { [weak self, weak next] state in
                guard let self, let next, self.listener === next else { return }
                switch state {
                case .ready:
                    #if os(iOS)
                    if self.advertisement == nil, let port = next.port {
                        self.advertisement = WiFiAdvertisement(port: port.rawValue, queue: self.queue)
                    }
                    #endif
                    if self.peer == nil { self.onChange?(.waiting, nil) }
                case .failed, .waiting:
                    self.stop("연결을 열지 못했습니다. 로컬 네트워크 권한과 연결 상태를 확인하세요.")
                default: break
                }
            }
            next.newConnectionHandler = { [weak self, weak next] connection in
                guard let self, let next, self.listener === next, self.peer == nil else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            next.start(queue: queue)
        } catch {
            stop("연결 포트를 열 수 없습니다. 잠시 후 다시 시도하세요.")
        }
    }

    func stop(_ message: String? = nil) {
        #if os(iOS)
        advertisement = nil
        #endif
        listener?.cancel()
        listener = nil
        disconnect(message)
    }

    private func accept(_ connection: NWConnection) {
        peer = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.peer === connection else { return }
            switch state {
            case .failed, .cancelled, .waiting: self.disconnect()
            default: break
            }
        }
        connection.start(queue: queue)
        armTimeout(seconds: 5)
        read(69, from: connection) { [weak self, weak connection] hello in
            guard let self, let connection else { return }
            let pairing = Pairing()
            guard let channel = try? pairing.establish(peerHello: hello, isClient: false) else {
                return self.disconnect()
            }
            self.channel = channel
            connection.send(content: pairing.hello, completion: .contentProcessed { [weak self, weak connection] error in
                guard let self, let connection, self.peer === connection else { return }
                guard error == nil else { return self.disconnect() }
                self.readProof(from: connection, channel: channel)
            })
        }
    }

    private func read(_ count: Int, from connection: NWConnection, then: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self, weak connection] data, _, end, error in
            guard let self, let connection, self.peer === connection else { return }
            guard error == nil, !end, let data, data.count == count else { return self.disconnect() }
            then(data)
        }
    }

    private func readProof(from connection: NWConnection, channel: Channel) {
        // No address, interface or device name grants trust. Both transports
        // must prove possession of the signing key for this fresh handshake.
        read(66, from: connection) { [weak self, weak connection] header in
            guard let self, let connection else { return }
            guard let size = header.last, (8...72).contains(size) else { return self.disconnect() }
            self.read(Int(size), from: connection) { [weak self, weak connection] signature in
                guard let self, let connection else { return }
                guard let key = try? channel.verifyClient(header + signature), key.count == 65 else {
                    return self.disconnect()
                }
                self.onConnectionModeChange?(Self.displayMode(for: connection))
                self.readCommand(from: connection, channel: channel)
                if self.trustedKey == key {
                    self.beginStream()
                } else {
                    let id = UUID()
                    self.pending = (id, key)
                    self.armTimeout(seconds: 60)
                    self.onChange?(.verifying(id, channel.code), nil)
                }
            }
        }
    }

    private func readCommand(from connection: NWConnection, channel: Channel) {
        // Keep a read pending during approval to catch EOF. A command cannot
        // begin until the user has authorized this connection.
        read(1, from: connection) { [weak self, weak connection] first in
            guard let self, let connection else { return }
            guard self.encoder != nil, first.first == 0 else { return self.disconnect() }
            self.read(3, from: connection) { [weak self, weak connection] length in
                guard let self, let connection else { return }
                guard length == Data([0, 0, 23]) else { return self.disconnect() }
                self.read(23, from: connection) { [weak self, weak connection] record in
                    guard let self, let connection else { return }
                    guard let plain = try? channel.openCommand(record) else { return self.disconnect() }
                    if let request = try? VideoRequest(data: plain) {
                        self.requestProfile(request)
                    } else {
                        self.publishSettings(failed: true)
                    }
                    if self.peer === connection { self.readCommand(from: connection, channel: channel) }
                }
            }
        }
    }

    @discardableResult
    func requestProfile(_ request: VideoRequest) -> Bool {
        guard request.front == settings.front, settings.profiles.contains(request.profile) else {
            publishSettings(failed: true)
            return false
        }
        guard request.profile != settings.selected else {
            publishSettings()
            return true
        }
        let next = VideoSettings(front: settings.front, profiles: settings.profiles, selected: request.profile)
        return updateSettings(next) { try self.applyProfile?(request.profile) }
    }

    // Validate the new encoder before changing the sensor. A failed selection
    // leaves the old camera, encoder, and authenticated counter sequence intact.
    @discardableResult
    func updateSettings(_ next: VideoSettings, applying change: () throws -> Void = {}) -> Bool {
        guard (try? next.encode()) != nil, let replacement = H264Encoder(profile: next.selected) else {
            publishSettings(failed: true)
            return false
        }
        do { try change() } catch {
            publishSettings(failed: true)
            return false
        }
        if encoder != nil {
            timeout?.cancel()
            encoder = replacement
            inFlight = 0
        }
        settings = next
        onSettingsChange?(settings)
        publishSettings()
        return true
    }

    // All calls to seal and send, including frame completions, run in order
    // on queue. Never drop a sealed packet on a live connection.
    private func publishSettings(failed: Bool = false) {
        guard encoder != nil, let peer, let channel else { return }
        let report = VideoSettings(front: settings.front, profiles: settings.profiles,
                                   selected: settings.selected, failed: failed)
        guard let packet = try? channel.seal(report.encode()) else { return disconnect() }
        peer.send(content: packet, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer, self.peer === peer, error != nil else { return }
            self.disconnect()
        })
    }

    // usbmuxd forwards to the phone's loopback socket. This label is only
    // for display and never enters the authorization decision.
    private static func displayMode(for connection: NWConnection) -> String {
        if connection.currentPath?.usesInterfaceType(.loopback) == true { return "USB" }
        if case let .hostPort(host, _) = connection.endpoint {
            switch host {
            case .ipv4(let ip) where ip.isLoopback: return "USB"
            case .ipv6(let ip) where ip.isLoopback || ip.asIPv4?.isLoopback == true: return "USB"
            default: break
            }
        }
        return "WIFI"
    }

    func decide(_ id: UUID, allow: Bool) {
        guard let request = pending, request.id == id else { return }
        pending = nil
        guard allow else { return disconnect() }
        #if os(iOS)
        do { try TrustedMac.save(request.key) }
        catch { return disconnect("Mac을 기억하지 못했습니다. 저장 공간을 확인하고 다시 연결하세요.") }
        #endif
        trustedKey = request.key
        onTrustChange?(true)
        beginStream()
    }

    func forgetMac() {
        // End any live, pending or partially negotiated connection immediately.
        trustedKey = nil
        #if os(iOS)
        do { try TrustedMac.remove() }
        catch {
            onTrustChange?(true)
            return disconnect("저장된 Mac을 삭제하지 못했습니다. 다시 시도하세요.")
        }
        #endif
        onTrustChange?(false)
        disconnect()
    }

    private func beginStream() {
        timeout?.cancel()
        encoder = H264Encoder(profile: settings.selected)
        if encoder == nil, settings.selected != H264Encoder.standard,
           settings.profiles.contains(H264Encoder.standard),
           requestProfile(VideoRequest(front: settings.front, profile: H264Encoder.standard)) {
            encoder = H264Encoder(profile: settings.selected)
        }
        guard encoder != nil else { return disconnect("동영상 인코더를 시작할 수 없습니다.") }
        publishSettings()
        if encoder != nil { onChange?(.streaming, nil) }
    }

    private func armTimeout(seconds: Int) {
        timeout?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.disconnect() }
        timeout = task
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: task)
    }

    private func disconnect(_ message: String? = nil) {
        timeout?.cancel()
        timeout = nil
        pending = nil
        encoder = nil
        channel = nil
        peer?.cancel()
        peer = nil
        onConnectionModeChange?(nil)
        inFlight = 0
        onChange?(listener == nil ? .stopped : .waiting, message)
    }

    func submit(_ buffer: CVPixelBuffer, timestamp: CMTime, rotation: UInt8) {
        guard let encoder, let peer, let channel,
              CVPixelBufferGetWidth(buffer) == encoder.profile.width,
              CVPixelBufferGetHeight(buffer) == encoder.profile.height else { return }
        // Let capture, hardware compression and TCP overlap. At high rates a
        // single 17 ms encode would otherwise lose every other 60 fps sample.
        // Bound end-to-end backlog and only drop *before* H.264 encoding.
        let window = encoder.profile.fps > 30 ? 3 : 2
        guard inFlight < window else { return }
        if inFlight == 0 { armTimeout(seconds: 5) }
        inFlight += 1
        // Drop late old-format completions before sealing, even on an FPS-only
        // change where the old and new pixel dimensions are identical.
        encoder.encode(buffer, timestamp: timestamp, rotation: rotation) { [weak self, weak peer, weak encoder] plaintext in
            self?.queue.async { [weak self, weak peer, weak encoder] in
                guard let self, let peer, self.peer === peer, let encoder, self.encoder === encoder else { return }
                guard let plaintext, let packet = try? channel.seal(plaintext) else {
                    return self.disconnect("영상을 변환하지 못했습니다. 다시 연결하세요.")
                }
                peer.send(content: packet, completion: .contentProcessed { [weak self, weak peer, weak encoder] error in
                    guard let self, let peer, self.peer === peer else { return }
                    guard error == nil else { return self.disconnect() }
                    guard let encoder, self.encoder === encoder else { return }
                    self.inFlight -= 1
                    if self.inFlight == 0 { self.timeout?.cancel() }
                    else { self.armTimeout(seconds: 5) }
                })
            }
        }
    }
}

func localWiFiAddress() -> String? {
    #if targetEnvironment(simulator)
    return "127.0.0.1"
    #else
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return nil }
    defer { freeifaddrs(first) }
    for node in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let interface = node.pointee
        guard String(cString: interface.ifa_name) == "en0", let addr = interface.ifa_addr,
              addr.pointee.sa_family == AF_INET else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            return String(cString: host)
        }
    }
    return nil
    #endif
}

#if os(iOS)
/// The one allowed Mac is local to this installation. Never sync trust or
/// restore it onto another device. No Mac private key is stored on the phone.
private enum TrustedMac {
    private static let directory = URL.applicationSupportDirectory.appending(path: "WildWebCam", directoryHint: .isDirectory)
    private static let file = directory.appending(path: "trusted-mac.pub")

    private static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    static func read() throws -> Data? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        try excludeFromBackup(directory)
        try excludeFromBackup(file)
        let key = try Data(contentsOf: file)
        return key.count == 65 && key.first == 0x04 ? key : nil
    }

    static func save(_ key: Data) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try excludeFromBackup(directory)
        try key.write(to: file, options: [.atomic, .completeFileProtection])
        try excludeFromBackup(file)
    }

    static func remove() throws {
        do { try FileManager.default.removeItem(at: file) }
        catch CocoaError.fileNoSuchFile { return }
    }
}

/// Keep DNS-SD separate from the TCP listener: denying Local Network access
/// must not cancel the listener or interrupt an existing USB connection.
private final class WiFiAdvertisement {
    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var registration: DNSServiceRef?
    private var publishedInterface: UInt32?

    init(port: UInt16, queue: DispatchQueue) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let wifi = path.availableInterfaces.first { $0.type == .wifi }
            let index = path.status == .satisfied ? wifi.map { UInt32($0.index) } : nil
            guard index != self.publishedInterface else { return }
            self.withdraw()
            guard let index else { return }
            // The system resolves name collisions. No callback is required for
            // a registration whose lifetime is managed by the returned handle.
            var ref: DNSServiceRef?
            let status = DNSServiceRegister(&ref, 0, index, Self.instanceName, "_wildwebcam._tcp",
                                            "local.", nil, port.bigEndian, 0, nil, nil, nil)
            if status == kDNSServiceErr_NoError {
                self.registration = ref
                self.publishedInterface = index
            }
        }
        monitor.start(queue: queue)
    }

    private func withdraw() {
        if let registration { DNSServiceRefDeallocate(registration) }
        registration = nil
        publishedInterface = nil
    }

    deinit {
        monitor.cancel()
        withdraw()
    }

    // Prefer a model label, not a person's name or a persistent identifier.
    // For unlisted devices, nil lets Bonjour select the default host name.
    private static var instanceName: String? {
        var info = utsname()
        guard uname(&info) == 0 else { return nil }
        let model = withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return [
            "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max",
            "iPhone11,8": "iPhone XR", "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro",
            "iPhone12,5": "iPhone 11 Pro Max", "iPhone12,8": "iPhone SE (2nd gen)",
            "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12",
            "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
            "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
            "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,6": "iPhone SE (3rd gen)", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
            "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
            "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
            "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
            "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
            "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,5": "iPhone 16e",
            "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
            "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air", "iPhone18,5": "iPhone 17e"
        ][model]
    }
}
#endif
