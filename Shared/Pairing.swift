import CryptoKit
import Foundation

public enum WireError: LocalizedError {
    case incompatible, size, wrongDirection, identity, settings
    public var errorDescription: String? {
        switch self {
        case .settings: return "지원하지 않는 영상 설정입니다."
        case .incompatible: return "휴대폰과 Mac 모두 최신 WildWebCam으로 업데이트하세요."
        case .size: return "올바르지 않은 영상 패킷 크기입니다."
        case .wrongDirection: return "잘못된 전송 방향입니다."
        case .identity: return "연결한 Mac의 신원을 확인할 수 없습니다."
        }
    }
}

/// The key agreement key is fresh on every connection, including retries.
public struct Pairing {
    private static let magic = Data("RC03".utf8)
    private let key = P256.KeyAgreement.PrivateKey()
    public init() {}
    public var hello: Data { Self.magic + key.publicKey.x963Representation }

    public func establish(peerHello: Data, isClient: Bool) throws -> Channel {
        guard peerHello.count == 69, peerHello.starts(with: Self.magic) else { throw WireError.incompatible }
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: peerHello.dropFirst(4))
        let secret = try key.sharedSecretFromKeyAgreement(with: peer)
        let transcript = isClient ? hello + peerHello : peerHello + hello
        return Channel(secret: secret, transcript: transcript, receiver: isClient)
    }
}

/// After pairing, each direction has its own nonce space and serial owner.
/// Tear down on any authentication or I/O failure; never skip sealed records.
public final class Channel {
    public static let maxPacket = 4_194_304
    public private(set) var code = ""
    private var secret: SharedSecret?
    private let transcript: Data
    private var key: SymmetricKey?
    private let receiver: Bool
    private var counter: UInt64 = 0
    private var commandCounter: UInt64 = 0

    fileprivate init(secret: SharedSecret, transcript: Data, receiver: Bool) {
        self.secret = secret
        self.transcript = transcript
        self.receiver = receiver
    }

    private func challenge(_ identity: Data) -> Data {
        Data("WildWebCam/client/v2".utf8) + transcript + identity
    }

    public func clientProof(using signingKey: P256.Signing.PrivateKey) throws -> Data {
        guard receiver, secret != nil else { throw WireError.identity }
        let identity = signingKey.publicKey.x963Representation
        let signature = try signingKey.signature(for: challenge(identity)).derRepresentation
        try derive(identity)
        return identity + Data([UInt8(signature.count)]) + signature
    }

    /// The phone must still check the returned identity against its remembered
    /// public key or ask the user. Never infer trust from an address or name.
    public func verifyClient(_ proof: Data) throws -> Data {
        let bytes = Data(proof)
        guard !receiver, secret != nil, (74...138).contains(bytes.count),
              bytes.count == 66 + Int(bytes[65]) else { throw WireError.identity }
        let identity = Data(bytes.prefix(65))
        let signer = try P256.Signing.PublicKey(x963Representation: identity)
        let signature = try P256.Signing.ECDSASignature(derRepresentation: bytes.dropFirst(66))
        guard signer.isValidSignature(signature, for: challenge(identity)) else { throw WireError.identity }
        try derive(identity)
        return identity
    }

    private func derive(_ identity: Data) throws {
        guard let secret else { throw WireError.identity }
        let material = secret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: transcript, sharedInfo: Data("WildWebCam/v2".utf8) + identity, outputByteCount: 36)
        self.secret = nil
        let bytes = material.withUnsafeBytes { Data($0) }
        let value = bytes.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        key = SymmetricKey(data: bytes.prefix(32))
        code = String(format: "%06u", value % 1_000_000)
    }

    private static func nonce(counter: inout UInt64, command: Bool) throws -> AES.GCM.Nonce {
        guard counter < UInt64.max else { throw WireError.size }
        defer { counter += 1 }
        return try AES.GCM.Nonce(data: Data([0, 0, 0, command ? 1 : 0]) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
    }

    public func seal(_ plaintext: Data) throws -> Data {
        guard !receiver else { throw WireError.wrongDirection }
        guard !plaintext.isEmpty, plaintext.count <= Self.maxPacket - 16 else { throw WireError.size }
        return try seal(plaintext, nonce: Self.nonce(counter: &counter, command: false))
    }

    public func open(_ record: Data) throws -> Data {
        guard receiver else { throw WireError.wrongDirection }
        guard record.count > 16, record.count <= Self.maxPacket else { throw WireError.size }
        return try open(record, nonce: Self.nonce(counter: &counter, command: false))
    }

    public func sealCommand(_ plaintext: Data) throws -> Data {
        guard receiver else { throw WireError.wrongDirection }
        guard plaintext.count == 7 else { throw WireError.size }
        return try seal(plaintext, nonce: Self.nonce(counter: &commandCounter, command: true))
    }

    public func openCommand(_ record: Data) throws -> Data {
        guard !receiver else { throw WireError.wrongDirection }
        guard record.count == 23 else { throw WireError.size }
        return try open(record, nonce: Self.nonce(counter: &commandCounter, command: true))
    }

    private func seal(_ plaintext: Data, nonce: AES.GCM.Nonce) throws -> Data {
        guard let key else { throw WireError.identity }
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        var packet = withUnsafeBytes(of: UInt32(plaintext.count + 16).bigEndian) { Data($0) }
        packet.append(box.ciphertext)
        packet.append(box.tag)
        return packet
    }

    private func open(_ record: Data, nonce: AES.GCM.Nonce) throws -> Data {
        guard let key else { throw WireError.identity }
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: record.dropLast(16), tag: record.suffix(16))
        return try AES.GCM.open(box, using: key)
    }
}

public struct VideoProfile: Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let fps: Int
    public var resolution: String { "\(width) × \(height)" }
    public var title: String { "\(resolution) · \(fps) fps" }

    public init(width: Int, height: Int, fps: Int) {
        self.width = width
        self.height = height
        self.fps = fps
    }

    fileprivate func validate() throws {
        guard (1...3840).contains(width), (1...2160).contains(height), width >= height,
              (1...60).contains(fps) else { throw WireError.settings }
    }

    fileprivate func append(to data: inout Data) throws {
        try validate()
        data.append(contentsOf: [UInt8(width >> 8), UInt8(width & 255),
                                 UInt8(height >> 8), UInt8(height & 255), UInt8(fps)])
    }

    fileprivate init(bytes: [UInt8], at offset: Int) throws {
        self.init(width: Int(bytes[offset]) * 256 + Int(bytes[offset + 1]),
                  height: Int(bytes[offset + 2]) * 256 + Int(bytes[offset + 3]),
                  fps: Int(bytes[offset + 4]))
        try validate()
    }
}

public struct VideoSettings: Equatable, Sendable {
    public let front: Bool
    public let profiles: [VideoProfile]
    public let selected: VideoProfile
    public let failed: Bool

    public init(front: Bool, profiles: [VideoProfile], selected: VideoProfile, failed: Bool = false) {
        self.front = front
        self.profiles = profiles
        self.selected = selected
        self.failed = failed
    }

    public func encode() throws -> Data {
        guard (1...128).contains(profiles.count), Set(profiles).count == profiles.count,
              let index = profiles.firstIndex(of: selected) else { throw WireError.settings }
        var data = Data([0x80, front ? 1 : 0, failed ? 1 : 0, UInt8(profiles.count), UInt8(index)])
        for profile in profiles { try profile.append(to: &data) }
        return data
    }

    public init(data: Data) throws {
        guard (10...645).contains(data.count) else { throw WireError.settings }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x80, bytes[1] <= 1, bytes[2] <= 1,
              bytes[4] < bytes[3], 5 + Int(bytes[3]) * 5 == bytes.count else { throw WireError.settings }
        let modes = try stride(from: 5, to: bytes.count, by: 5).map { try VideoProfile(bytes: bytes, at: $0) }
        guard Set(modes).count == modes.count else { throw WireError.settings }
        self.init(front: bytes[1] == 1, profiles: modes, selected: modes[Int(bytes[4])], failed: bytes[2] == 1)
    }

    /// Keep the current FPS when changing resolution. Otherwise select the
    /// nearest supported rate, preferring the lower rate at equal distance.
    public func choices(for resolution: String) -> [VideoProfile] {
        profiles.filter { $0.resolution == resolution }.sorted { $0.fps < $1.fps }
    }

    public func closest(to profile: VideoProfile, resolution: String) -> VideoProfile {
        choices(for: resolution).min { abs($0.fps - profile.fps) < abs($1.fps - profile.fps) } ?? selected
    }
}

public struct VideoRequest: Equatable, Sendable {
    public let front: Bool
    public let profile: VideoProfile

    public init(front: Bool, profile: VideoProfile) {
        self.front = front
        self.profile = profile
    }

    public func encode() throws -> Data {
        var data = Data([0x81, front ? 1 : 0])
        try profile.append(to: &data)
        return data
    }

    public init(data: Data) throws {
        guard data.count == 7 else { throw WireError.settings }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x81, bytes[1] <= 1 else { throw WireError.settings }
        self.init(front: bytes[1] == 1, profile: try VideoProfile(bytes: bytes, at: 2))
    }
}
