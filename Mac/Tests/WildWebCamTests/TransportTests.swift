import Darwin
import Foundation
import XCTest
@testable import WildWebCam

final class TransportTests: XCTestCase {
    // Real loopback sockets, no fixed port, USB device, or running ADB required.
    private func withPeer(_ body: (Transport, Int32) throws -> Void) throws {
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(listener) }
        var address = sockaddr_in()
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        try withUnsafeMutablePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                var length = size
                guard Darwin.bind(listener, ptr, size) == 0, Darwin.listen(listener, 1) == 0,
                      getsockname(listener, ptr, &length) == 0 else { throw POSIXError(.EIO) }
            }
        }
        let stream = Transport(wifiPort: UInt16(bigEndian: address.sin_port))
        try stream.connect(.wifi(" 127.0.0.1 "))
        let peer = Darwin.accept(listener, nil, nil)
        guard peer >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(peer) }
        try body(stream, peer)
    }

    func testExactReadsWriteAndTruncatedEOF() throws {
        try withPeer { stream, peer in
            try stream.write(Data([7, 8, 9]))
            var received = [UInt8](repeating: 0, count: 3)
            XCTAssertEqual(Darwin.recv(peer, &received, 3, MSG_WAITALL), 3)
            XCTAssertEqual(received, [7, 8, 9])
            let outbound: [UInt8] = [1, 2, 3, 4, 5, 6]
            XCTAssertEqual(Darwin.send(peer, outbound, outbound.count, 0), 6)
            Darwin.shutdown(peer, SHUT_WR)
            XCTAssertEqual(try stream.read(2, timeout: 1), Data([1, 2]))
            XCTAssertEqual(try stream.read(3, timeout: 1), Data([3, 4, 5]))
            XCTAssertThrowsError(try stream.read(2, timeout: 1))
            XCTAssertThrowsError(try stream.connect(.wifi("127.0.0.1")))
        }
    }

    func testReadDeadline() throws {
        try withPeer { stream, _ in
            let start = ContinuousClock.now
            XCTAssertThrowsError(try stream.read(1, timeout: 1)) { error in
                XCTAssertTrue(error.localizedDescription.contains("초과"))
            }
            XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .seconds(1))
        }
    }

    func testCancelInterruptsAndIsPermanent() throws {
        try withPeer { stream, _ in
            let start = ContinuousClock.now
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { stream.cancel() }
            XCTAssertThrowsError(try stream.read(2, timeout: 5)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
            stream.cancel()
            XCTAssertThrowsError(try stream.write(Data([1]))) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try stream.read(0, timeout: 1)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try stream.connect(.iphone(42))) { XCTAssertTrue($0 is CancellationError) }
        }
    }

    func testInvalidAndPreCancelledConnections() {
        XCTAssertThrowsError(try Transport().connect(.wifi("127.0.0.1:49172")))
        let transport = Transport()
        transport.cancel()
        XCTAssertThrowsError(try transport.connect(.android("test"))) { XCTAssertTrue($0 is CancellationError) }
    }
}
