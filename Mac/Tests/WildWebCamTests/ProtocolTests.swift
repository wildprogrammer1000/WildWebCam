import CryptoKit
import XCTest
import RelayWire
@testable import WildWebCam

final class ProtocolTests: XCTestCase {
    private func pair() throws -> (Channel, Channel) {
        let mac = Pairing(), phone = Pairing()
        let tx = try phone.establish(peerHello: mac.hello, isClient: false)
        let rx = try mac.establish(peerHello: phone.hello, isClient: true)
        let identity = P256.Signing.PrivateKey()
        let proof = try rx.clientProof(using: identity)
        XCTAssertEqual(try tx.verifyClient(proof), identity.publicKey.x963Representation)
        XCTAssertEqual(tx.code, rx.code)
        XCTAssertEqual(tx.code.count, 6)
        return (tx, rx)
    }

    func testIdentityIsRequiredForEverySession() throws {
        let identity = P256.Signing.PrivateKey()
        let mac = Pairing(), phone = Pairing()
        let tx = try phone.establish(peerHello: mac.hello, isClient: false)
        let rx = try mac.establish(peerHello: phone.hello, isClient: true)
        XCTAssertTrue(tx.code.isEmpty)
        XCTAssertThrowsError(try tx.seal(Data([1])))
        let proof = try rx.clientProof(using: identity)
        XCTAssertThrowsError(try rx.clientProof(using: identity))
        let nextPhone = Pairing()
        let other = try nextPhone.establish(peerHello: mac.hello, isClient: false)
        XCTAssertThrowsError(try other.verifyClient(proof))
        for n in [0, 65, 66, proof.count - 1] {
            XCTAssertThrowsError(try tx.verifyClient(Data(proof.prefix(n))))
        }
        XCTAssertEqual(try tx.verifyClient(proof), identity.publicKey.x963Representation)
        XCTAssertThrowsError(try tx.verifyClient(proof))
    }

    func testOrderedRecords() throws {
        let (tx, rx) = try pair()
        for size in [20, 8000, 120000] {
            let payload = Data(repeating: 0xA0, count: size)
            let record = try tx.seal(payload)
            XCTAssertEqual(record.prefix(4).reduce(0) { $0 * 256 + Int($1) }, size + 16)
            XCTAssertEqual(try rx.open(record.dropFirst(4)), payload)
        }
        XCTAssertThrowsError(try rx.seal(Data([1])))
        XCTAssertThrowsError(try tx.seal(Data(count: Channel.maxPacket)))
    }

    func testRejectInvalidHelloAndChangedPackets() throws {
        XCTAssertThrowsError(try Pairing().establish(peerHello: Data(repeating: 0, count: 69), isClient: true))
        let (tx, rx) = try pair()
        var record = try tx.seal(Data([1,2,3]))
        record[6] ^= 1
        XCTAssertThrowsError(try rx.open(record.dropFirst(4)))
    }

    func testAuthenticatedFrameFlags() throws {
        let (tx, rx) = try pair()
        for flags in UInt8.min...UInt8.max {
            let packet = try tx.seal(Data([flags, 0, 0, 0, 1, 1]))
            let plaintext = try rx.open(packet.dropFirst(4))
            if flags < 8 {
                let unit = try AccessUnit(plaintext)
                XCTAssertEqual(unit.rotation, Int(flags % 4))
                XCTAssertEqual(unit.mirrored, flags >= 4)
                XCTAssertEqual(unit.video, Data([0, 0, 0, 1, 1]))
            } else {
                XCTAssertThrowsError(try AccessUnit(plaintext), "Reserved flags: \(flags)")
            }
        }
    }

    func testPacketLayout() throws {
        let valid = Data([1, 0,0,0,2,0x67,1, 0,0,0,2,0x68,2, 0,0,0,2,0x65,3])
        let part = try AccessUnit(valid)
        XCTAssertTrue(part.idr)
        XCTAssertEqual(part.rotation, 1)
        XCTAssertFalse(part.mirrored)
        XCTAssertEqual(part.sps, Data([0x67,1]))
        XCTAssertEqual(part.pps, Data([0x68,2]))
        XCTAssertEqual(part.video, Data([0,0,0,2,0x65,3]))
        for n in 0..<valid.count { XCTAssertThrowsError(try AccessUnit(valid.prefix(n))) }
        for bad in [[8,0,0,0,1,1], [0,0,0,0,0,1], [0,0,0,0,1,5], [0,255,255,255,255,1]] as [[UInt8]] {
            XCTAssertThrowsError(try AccessUnit(Data(bad)))
        }
    }
}
