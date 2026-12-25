import CoreMedia
import CoreVideo
import CryptoKit
import Foundation

/// macOS StreamServer binds only 127.0.0.1 and keeps its trusted key in memory.
/// Use synthetic pixels and throwaway identities; no cameras, keychain or USB.
@main
struct LoopbackTest {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private enum Proof { case valid, malformed, invalidSignature }

    static func main() {
        do { try run() }
        catch {
            print("FAIL: loopback – \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func run() throws {
        let queue = DispatchQueue(label: "test.phone")
        let server = StreamServer(queue: queue)
        let signal = DispatchSemaphore(value: 0)
        var events: [(SharingState, String?)] = []
        var latest = SharingState.stopped
        server.onChange = { state, error in
            dispatchPrecondition(condition: .onQueue(queue))
            latest = state
            guard state != .starting else { return }
            events.append((state, error))
            signal.signal()
        }
        queue.sync { server.start() }
        defer { queue.sync { server.stop() } }

        // Consume transitions in order. A prompt followed by streaming must not
        // pass as a trusted reconnect, even if both arrive before the next wait.
        func next() throws -> SharingState {
            guard signal.wait(timeout: .now() + 4) == .success else {
                throw Failure("Timed out waiting for a server state")
            }
            let (state, error) = queue.sync { events.removeFirst() }
            if let error, state != .waiting { throw Failure(error) }
            return state
        }

        func expect(_ state: SharingState) throws {
            guard try next() == state else { throw Failure("Expected \(state) as the next transition") }
        }

        func open(_ identity: P256.Signing.PrivateKey, proofMode: Proof = .valid) throws -> (Transport, Channel) {
            let socket = Transport()
            try socket.connect(.wifi("127.0.0.1"))
            let pairing = Pairing()
            guard pairing.hello.starts(with: Data("RC03".utf8)) else { throw Failure("Expected RC03") }
            try socket.write(pairing.hello)
            let rx = try pairing.establish(peerHello: socket.read(69, timeout: 3), isClient: true)
            var proof = try rx.clientProof(using: identity)
            switch proofMode {
            case .valid: break
            case .malformed: proof = Data(repeating: 0, count: proof.count)
            case .invalidSignature: proof[proof.index(before: proof.endIndex)] ^= 1
            }
            try socket.write(proof)
            return (socket, rx)
        }

        func prompt(_ rx: Channel) throws -> UUID {
            guard case let .verifying(id, code) = try next(), code == rx.code else {
                throw Failure("Missing prompt or mismatched verification code")
            }
            return id
        }

        func expectClosed(_ socket: Transport) throws {
            do { _ = try socket.read(1, timeout: 2) }
            catch {
                guard !error.localizedDescription.contains("초과") else { throw Failure("Peer did not close") }
                return
            }
            throw Failure("Unexpected video after rejection or revocation")
        }

        let pixel = try makePixel()
        func expectNoVideo(_ socket: Transport) throws {
            queue.sync { server.submit(pixel, timestamp: .zero, rotation: 1) }
            do { _ = try socket.read(1, timeout: 1) }
            catch {
                guard error.localizedDescription.contains("초과") else { throw error }
                return
            }
            throw Failure("Received video without approval")
        }

        func readRecord(_ socket: Transport, _ rx: Channel) throws -> Data {
            let size = try socket.read(4, timeout: 3).reduce(0) { $0 * 256 + Int($1) }
            guard (17...Channel.maxPacket).contains(size) else { throw WireError.size }
            return try rx.open(socket.read(size, timeout: 3))
        }

        func checkStream(_ socket: Transport, _ rx: Channel, exerciseSettings: Bool = false) throws {
            try expect(.streaming)
            let hd = VideoProfile(width: 1280, height: 720, fps: 30)
            let fast = VideoProfile(width: 1280, height: 720, fps: 60)
            let full = VideoProfile(width: 1920, height: 1080, fps: 30)
            let initial = try VideoSettings(data: readRecord(socket, rx))
            guard !initial.failed, !initial.front, initial.selected == hd,
                  initial.profiles.contains(fast), initial.profiles.contains(full) else {
                throw Failure("Missing initial settings after approval")
            }

            // Preserve the same decoder, identity, socket and counters through
            // every command, rejection, settings snapshot and video record.
            let decoder = Decoder()
            var tick: Int64 = 0
            func frames(_ profile: VideoProfile, requireIDR: Bool = true) throws {
                let buffer = try makePixel(width: profile.width, height: profile.height)
                // Decode two consecutive records: a restart must produce a
                // usable IDR and keep the new encoder/connection alive.
                for index in 0..<2 {
                    tick += Int64(60 / profile.fps)
                    queue.sync { server.submit(buffer, timestamp: CMTime(value: tick, timescale: 60), rotation: 5) }
                    let unit = try AccessUnit(readRecord(socket, rx))
                    guard !requireIDR || index > 0 || unit.idr, unit.rotation == 1, unit.mirrored,
                          let decoded = try decoder.decode(unit),
                          CVPixelBufferGetWidth(decoded) == profile.width,
                          CVPixelBufferGetHeight(decoded) == profile.height else {
                        throw Failure("Missing or invalid frame \(index) for \(profile.title)")
                    }
                }
            }

            try frames(hd)
            guard exerciseSettings else { return }

            func request(_ profile: VideoProfile, front: Bool = false, expecting expected: VideoSettings) throws {
                let command = try VideoRequest(front: front, profile: profile).encode()
                let packet = try rx.sealCommand(command)
                guard packet.count == 27 else { throw Failure("Invalid command wire length") }
                try socket.write(packet)
                let reply = try VideoSettings(data: readRecord(socket, rx))
                guard reply == expected else { throw Failure("Unexpected reply for \(profile.title): \(reply)") }
            }

            let rear = initial.profiles
            try request(hd, expecting: initial) // Idempotent commands still get a reply.
            try frames(hd, requireIDR: false)
            try request(fast, expecting: VideoSettings(front: false, profiles: rear, selected: fast))
            try frames(fast)
            try request(full, expecting: VideoSettings(front: false, profiles: rear, selected: full))
            // A capture callback for the old profile must not enter the new encoder.
            queue.sync { server.submit(pixel, timestamp: CMTime(value: tick + 1, timescale: 60), rotation: 0) }
            try frames(full)
            let unsupported = VideoProfile(width: 1280, height: 720, fps: 24)
            let fallback = VideoSettings(front: false, profiles: rear, selected: full, failed: true)
            try request(unsupported, expecting: fallback)
            try frames(full, requireIDR: false)
            // The lens reports support but applying the hardware change fails.
            queue.sync { server.applyProfile = { _ in throw Failure("Synthetic capture failure") } }
            try request(hd, expecting: fallback)
            queue.sync { server.applyProfile = nil }
            try frames(full, requireIDR: false)
            print("PASS: RC03 720p30 → 720p60 → 1080p30, unsupported and failed changes keep live video")

            let front = VideoSettings(front: true, profiles: [hd, fast], selected: hd)
            guard queue.sync(execute: { server.updateSettings(front) }),
                  try VideoSettings(data: readRecord(socket, rx)) == front else {
                throw Failure("Lens change did not publish front settings")
            }
            try frames(hd)
            try request(fast, front: false, expecting: VideoSettings(front: true, profiles: front.profiles,
                                                                     selected: hd, failed: true))
            try frames(hd, requireIDR: false)
            try request(fast, front: true, expecting: VideoSettings(front: true, profiles: front.profiles, selected: fast))
            try frames(fast)
            // Leave a same-size old-encoder callback pending across the lens
            // and FPS change. It must be discarded *before* sealing the record.
            let restored = queue.sync {
                server.submit(pixel, timestamp: CMTime(value: tick + 1, timescale: 60), rotation: 0)
                return server.updateSettings(initial)
            }
            guard restored, try VideoSettings(data: readRecord(socket, rx)) == initial else {
                throw Failure("Lens change did not restore rear settings")
            }
            try frames(hd)
            print("PASS: RC03 front/rear snapshots, stale-lens command rejected, stream and mirror preserved")
        }

        let identity = P256.Signing.PrivateKey()
        let other = P256.Signing.PrivateKey()
        try expect(.waiting)
        let change = try VideoRequest(front: false, profile: VideoProfile(width: 1280, height: 720, fps: 60)).encode()
        do {
            let (socket, rx) = try open(identity)
            defer { socket.cancel() }
            _ = try prompt(rx)
            try socket.write(rx.sealCommand(change))
            try expect(.waiting)
            try expectClosed(socket)
            print("PASS: loopback command before approval rejected without settings or video")
        }
        let rejected: UUID
        do {
            let (socket, rx) = try open(identity)
            defer { socket.cancel() }
            rejected = try prompt(rx)
            try expectNoVideo(socket)
            queue.sync { server.decide(rejected, allow: false) }
            try expect(.waiting)
            try expectClosed(socket)
            print("PASS: loopback reject, no video before approval")
        }

        let abandoned: UUID
        do {
            let (socket, rx) = try open(identity)
            abandoned = try prompt(rx)
            queue.sync { server.decide(rejected, allow: true) }
            try expectNoVideo(socket)
            socket.cancel()
            try expect(.waiting)
            print("PASS: loopback close during approval and ignore stale decision")
        }

        do {
            let (socket, rx) = try open(identity)
            let id = try prompt(rx)
            queue.sync { server.decide(abandoned, allow: false); server.decide(id, allow: true) }
            try checkStream(socket, rx, exerciseSettings: true)
            socket.cancel()
            try expect(.waiting)
            print("PASS: loopback first approval, encrypted H.264 decode")
        }

        do {
            let (socket, rx) = try open(identity)
            try checkStream(socket, rx)
            socket.cancel()
            try expect(.waiting)
            print("PASS: loopback trusted reconnect without prompt")
        }

        do {
            let (socket, rx) = try open(other)
            defer { socket.cancel() }
            let id = try prompt(rx)
            try expectNoVideo(socket)
            queue.sync { server.decide(id, allow: false) }
            try expect(.waiting)
            try expectClosed(socket)
            print("PASS: loopback different identity requires approval")
        }

        do {
            let (socket, rx) = try open(identity)
            defer { socket.cancel() }
            try checkStream(socket, rx)
            var invalid = try rx.sealCommand(change)
            invalid[invalid.index(before: invalid.endIndex)] ^= 1
            try socket.write(invalid)
            try expect(.waiting)
            try expectClosed(socket)
            print("PASS: loopback invalid command authentication closes only that connection")
        }

        for mode in [Proof.malformed, .invalidSignature] {
            let (socket, _) = try open(identity, proofMode: mode)
            defer { socket.cancel() }
            queue.sync { server.submit(pixel, timestamp: .zero, rotation: 1) }
            try expect(.waiting)
            try expectClosed(socket)
            print("PASS: loopback \(mode) rejected without prompt or video")
        }

        do {
            let (socket, rx) = try open(identity)
            defer { socket.cancel() }
            try checkStream(socket, rx)
            queue.sync { server.forgetMac() }
            try expect(.waiting)
            try expectClosed(socket)
            print("PASS: loopback forget Mac disconnects the active stream")
        }

        do {
            let (socket, rx) = try open(identity)
            let id = try prompt(rx)
            try expectNoVideo(socket)
            queue.sync { server.decide(id, allow: true) }
            try checkStream(socket, rx)
            socket.cancel()
            try expect(.waiting)
            print("PASS: loopback revoked Mac needs fresh approval")
        }
        queue.sync { server.stop(); server.forgetMac() }
        guard queue.sync(execute: { latest == .stopped }) else { throw Failure("Forget resumed a paused listener") }
        print("PASS: loopback forget while stopped stays stopped")
    }

    private static func makePixel(width: Int = 1280, height: Int = 720) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &pixel) == kCVReturnSuccess,
              let pixel, CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else { throw VideoError.render }
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        for idx in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(pixel, idx), 128,
                   CVPixelBufferGetHeightOfPlane(pixel, idx) * CVPixelBufferGetBytesPerRowOfPlane(pixel, idx))
        }
        return pixel
    }
}
