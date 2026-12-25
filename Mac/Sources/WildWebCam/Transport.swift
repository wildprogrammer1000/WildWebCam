import Darwin
import Foundation

enum Route: Hashable {
    case wifi(String)
    case iphone(Int)
    case android(String)
}

/// Single owner during setup, then one reader and one writer may run concurrently.
/// The descriptor stays fixed after connect. Cancellation only shuts it down.
final class Transport {
    private static let port: UInt16 = 49172
    private static let handshakeTimeout = 5
    private let wifiPort: UInt16
    private let discoveryDeadline: ContinuousClock.Instant?
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var cancelled = false
    private var attempted = false

    private struct Failure: LocalizedError {
        let errorDescription: String?
        let code: Int32?

        init(_ description: String, _ code: Int32? = nil) {
            errorDescription = description + (code.map { " (오류 \($0))" } ?? "")
            self.code = code
        }
    }

    init(wifiPort: UInt16 = 49172, discoveryTimeout: Duration? = nil) {
        self.wifiPort = wifiPort
        discoveryDeadline = discoveryTimeout.map { .now + $0 }
    }

    private struct SharingNotStarted: LocalizedError {
        var errorDescription: String? { "휴대폰에서 WildWebCam을 열고 카메라 권한을 확인한 후 기기를 다시 선택하세요." }
    }

    func connect(_ route: Route, onWaiting: (() -> Void)? = nil) throws {
        try checkCancellation()
        guard !attempted else { throw Failure("새 연결을 만들어 다시 시도하세요.") }
        attempted = true
        do {
            // Only retry a refused USB camera port, never EOF, a rejected code or a stale ID.
            let deadline = ContinuousClock.now + .seconds(60)
            var notified = false
            while true {
                do {
                    switch route {
                    case .wifi(let host): try openTCP(host, port: wifiPort)
                    case .iphone(let id): try connectIPhone(id)
                    case .android(let serial): try connectAndroid(serial)
                    }
                    break
                } catch is SharingNotStarted {
                    closeSocket()
                    guard let onWaiting, ContinuousClock.now < deadline else { throw SharingNotStarted() }
                    if !notified { onWaiting(); notified = true }
                    for _ in 0..<15 {
                        try checkCancellation()
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                }
            }
            try checkCancellation()
        } catch {
            closeSocket()
            try checkCancellation()
            throw error
        }
    }

    func cancel() {
        lock.withLock {
            guard !cancelled else { return }
            cancelled = true
            if descriptor >= 0 { Darwin.shutdown(descriptor, SHUT_RDWR) }
        }
    }

    private func closeSocket() {
        lock.withLock {
            if descriptor >= 0 {
                Darwin.close(descriptor)
                descriptor = -1
            }
        }
    }

    deinit { closeSocket() }

    private func checkCancellation() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }

    // MARK: - Socket I/O

    private func openTCP(_ host: String, port: UInt16) throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        let ip = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.utf8.contains(0), inet_pton(AF_INET, ip, &address.sin_addr) == 1 else {
            throw Failure("휴대폰에 표시된 IPv4 주소를 입력하세요.")
        }
        try openSocket(&address, family: AF_INET, hint: port == 5037
                       ? "ADB 서버에 연결할 수 없습니다."
                       : "휴대폰의 IP 주소, 같은 Wi-Fi 연결 및 앱 실행 상태를 확인하세요.")
    }

    private func openSocket<Address>(_ address: inout Address, family: Int32, hint: String) throws {
        let fd = Darwin.socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("네트워크 소켓을 만들 수 없습니다.", errno) }
        lock.withLock { descriptor = fd }
        try checkCancellation()
        let flags = fcntl(fd, F_GETFL)
        var one: Int32 = 1
        let optionSize = socklen_t(MemoryLayout.size(ofValue: one))
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, optionSize) == 0 else {
            throw Failure("소켓을 설정할 수 없습니다.", errno)
        }
        if family == AF_INET {
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, optionSize)
        }
        let length = socklen_t(MemoryLayout<Address>.size)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard result != 0 else { return }
        let code = errno
        guard code == EINPROGRESS || code == EINTR else { throw Failure(hint, code) }
        try waitFor(Int16(POLLOUT), until: .now + .seconds(Self.handshakeTimeout))
        var socketError: Int32 = 0
        var size = optionSize
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &size) == 0 else {
            throw Failure(hint, errno)
        }
        guard socketError == 0 else { throw Failure(hint, socketError) }
    }

    private func waitFor(_ event: Int16, until deadline: ContinuousClock.Instant) throws {
        // Discovery has a single budget across connect and all protocol reads.
        let deadline = min(deadline, discoveryDeadline ?? deadline)
        var item = pollfd(fd: descriptor, events: event, revents: 0)
        while true {
            try checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw Failure("휴대폰의 응답 시간이 초과되었습니다.") }
            // shutdown() wakes connected sockets. Also bound polling while a
            // connection is still pending, where shutdown may return ENOTCONN.
            let ms = remaining.components
            let timeout: Int32 = ms.seconds > 0 ? 100 : Int32(max(1, min(100, ms.attoseconds / 1_000_000_000_000_000)))
            let result = Darwin.poll(&item, 1, timeout)
            if result > 0 {
                try checkCancellation()
                // For HUP/ERR the caller still needs recv() or SO_ERROR:
                // a final segment may be readable before EOF.
                return
            }
            if result < 0 && errno != EINTR { throw Failure("연결 상태를 확인할 수 없습니다.", errno) }
        }
    }

    func read(_ count: Int, timeout: Int) throws -> Data {
        try checkCancellation()
        guard descriptor >= 0, count >= 0 else { throw Failure("연결에서 데이터를 읽을 수 없습니다.") }
        let deadline = ContinuousClock.now + .seconds(timeout)
        var bytes = Data(count: count)
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < count {
                try waitFor(Int16(POLLIN), until: deadline)
                let n = Darwin.recv(descriptor, base + offset, count - offset, 0)
                if n > 0 { offset += n; continue }
                let code = errno
                try checkCancellation()
                if n == 0 { throw Failure("휴대폰과 연결이 끊어졌습니다.") }
                if code != EINTR && code != EAGAIN { throw Failure("영상 수신에 실패했습니다.", code) }
            }
        }
        return bytes
    }

    func write(_ bytes: Data) throws {
        try checkCancellation()
        guard descriptor >= 0 else { throw Failure("휴대폰이 연결되지 않았습니다.") }
        let deadline = ContinuousClock.now + .seconds(Self.handshakeTimeout)
        try bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                try waitFor(Int16(POLLOUT), until: deadline)
                let n = Darwin.send(descriptor, base + offset, buffer.count - offset, 0)
                if n > 0 { offset += n; continue }
                let code = errno
                try checkCancellation()
                if n == 0 || (code != EINTR && code != EAGAIN) { throw Failure("데이터 전송에 실패했습니다.", code) }
            }
        }
    }

    // MARK: - iPhone / usbmuxd

    func listIPhones() throws -> [AppleUSBRecord] {
        defer { closeSocket() }
        return AppleUSBRecord.parse(try muxRequest(["MessageType": "ListDevices"]))
    }

    private func connectIPhone(_ id: Int) throws {
        // Revalidate the selection; a cable may have been removed or replaced
        // since the last scan. Never fall back to whichever phone is first.
        guard try listIPhones().contains(where: { $0.id == id }) else {
            throw Failure("선택한 iPhone이 분리되었습니다. USB로 다시 연결한 후 기기를 선택하세요.")
        }
        let result = try muxRequest(["MessageType": "Connect", "DeviceID": id,
                                     "PortNumber": Int(Self.port.bigEndian)])
        if result["MessageType"] as? String == "Result", result["Number"] as? Int == 3 {
            throw SharingNotStarted() // usbmuxd: connection refused
        }
        guard result["MessageType"] as? String == "Result", result["Number"] as? Int == 0 else {
            throw Failure("iPhone의 잠금을 해제하고 WildWebCam을 여세요.")
        }
    }

    private func muxRequest(_ payload: [String: Any]) throws -> [String: Any] {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: "/var/run/usbmuxd".utf8) }
        try openSocket(&address, family: AF_UNIX, hint: "Mac의 iPhone USB 서비스에 연결할 수 없습니다.")
        var request = payload
        request["ProgName"] = "WildWebCam"
        request["ClientVersionString"] = "WildWebCam 1.0"
        request["kLibUSBMuxVersion"] = 3
        let xml = try PropertyListSerialization.data(fromPropertyList: request, format: .xml, options: 0)
        // usbmuxd header: little-endian length, version, plist type, request tag.
        var packet = Data()
        for field: UInt32 in [UInt32(xml.count + 16), 1, 8, 1] {
            withUnsafeBytes(of: field.littleEndian) { packet.append(contentsOf: $0) }
        }
        packet.append(xml)
        try write(packet)
        let header = try read(16, timeout: Self.handshakeTimeout)
        func word(_ offset: Int) -> UInt32 {
            header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        let size = Int(word(0))
        guard (17...1_048_576).contains(size), word(4) == 1, word(8) == 8, word(12) == 1 else {
            throw Failure("iPhone USB 서비스의 응답 헤더가 잘못되었습니다.")
        }
        let data = try read(size - 16, timeout: Self.handshakeTimeout)
        guard let reply = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Failure("iPhone USB 서비스의 응답을 해석할 수 없습니다.")
        }
        return reply
    }

    // MARK: - Android / ADB smart socket

    private func openADB(startServer: Bool) throws {
        do {
            try openTCP("127.0.0.1", port: 5037)
        } catch let error as Failure where startServer && error.code == ECONNREFUSED {
            closeSocket()
            try startADB()
            try openTCP("127.0.0.1", port: 5037)
        }
    }

    func listAndroidDevices(startServer: Bool) throws -> [USBDevice] {
        defer { closeSocket() }
        try openADB(startServer: startServer)
        let hint = "ADB에서 USB 기기 목록을 가져올 수 없습니다."
        try adbRequest("host:devices-l", hint: hint)
        let prefix = try read(4, timeout: Self.handshakeTimeout)
        guard let size = Int(String(decoding: prefix, as: UTF8.self), radix: 16),
              (0...65535).contains(size) else { throw Failure(hint) }
        let body = try read(size, timeout: Self.handshakeTimeout)
        return USBDiscovery.parseADB(String(decoding: body, as: UTF8.self))
    }

    private func connectAndroid(_ serial: String) throws {
        let hint = "선택한 Android 기기의 USB 연결과 디버깅 허용 상태를 확인하세요."
        guard try listAndroidDevices(startServer: true).contains(where: { $0.route == .android(serial) }) else {
            throw Failure(hint)
        }
        // Select the exact serial on a new smart socket. No persistent
        // adb forward or device-wide routing state is created.
        try openADB(startServer: false)
        try adbRequest("host:transport:\(serial)", hint: hint)
        try adbRequest("tcp:\(Self.port)", hint: "Android에서 WildWebCam을 열고 카메라 접근을 허용하세요.")
    }

    private func adbRequest(_ command: String, hint: String) throws {
        let length = String(format: "%04x", command.utf8.count)
        try write(Data((length + command).utf8))
        let status = try read(4, timeout: Self.handshakeTimeout)
        if status == Data("OKAY".utf8) { return }
        if status == Data("FAIL".utf8) {
            let prefix = try read(4, timeout: Self.handshakeTimeout)
            if let size = Int(String(decoding: prefix, as: UTF8.self), radix: 16), (1...4096).contains(size) {
                let reason = String(decoding: try read(size, timeout: Self.handshakeTimeout), as: UTF8.self)
                if command.hasPrefix("tcp:"), reason.localizedCaseInsensitiveContains("refused") {
                    throw SharingNotStarted()
                }
                throw Failure("\(hint) (ADB: \(reason))")
            }
        }
        throw Failure(hint)
    }

    private func startADB() throws {
        try checkCancellation()
        let paths = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                     NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw Failure("Android USB 연결에 필요한 Android SDK Platform-Tools(adb)를 설치하세요.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["start-server"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let failure = Failure("ADB 서버를 시작할 수 없습니다. Android SDK 설치를 확인하세요.")
        do { try process.run() } catch { throw failure }
        let deadline = discoveryDeadline ?? (.now + .seconds(Self.handshakeTimeout))
        defer { if process.isRunning { process.terminate() } }
        while process.isRunning {
            try checkCancellation()
            guard ContinuousClock.now < deadline else { throw failure }
            usleep(50_000)
        }
        guard process.terminationStatus == 0 else { throw failure }
    }
}
