import CryptoKit
import RelayWire
import XCTest

final class SettingsTests: XCTestCase {
    let hd = VideoProfile(width: 1280, height: 720, fps: 30)
    let fhd = VideoProfile(width: 1920, height: 1080, fps: 60)

    func testLensAndModesRoundTrip() throws {
        let settings = VideoSettings(front: true, profiles: [hd, fhd], selected: fhd)
        let data = try settings.encode()
        XCTAssertEqual(Array(data), [0x80, 1, 0, 2, 1, 5, 0, 2, 208, 30, 7, 128, 4, 56, 60])
        XCTAssertEqual(try VideoSettings(data: data), settings)
        let request = VideoRequest(front: true, profile: hd)
        XCTAssertEqual(try VideoRequest(data: request.encode()), request)
        XCTAssertEqual(try request.encode(), Data([0x81,1,5,0,2,208,30]))
        for count in 0..<data.count { XCTAssertThrowsError(try VideoSettings(data: data.prefix(count))) }
    }

    func testResolutionLimitsRatesAndSelectsNearest() {
        let slow = VideoProfile(width: 1920, height: 1080, fps: 24)
        let settings = VideoSettings(front: false, profiles: [fhd, hd, slow], selected: hd)
        XCTAssertEqual(settings.choices(for: fhd.resolution), [slow, fhd])
        XCTAssertEqual(settings.closest(to: hd, resolution: fhd.resolution), slow)
        XCTAssertEqual(settings.closest(to: fhd, resolution: hd.resolution), hd)
    }

    func testMenuGroupsSizesAndKeepsSupportedRate() {
        let hd60 = VideoProfile(width: 1280, height: 720, fps: 60)
        let uhd = VideoProfile(width: 3840, height: 2160, fps: 30)
        let settings = VideoSettings(front: true, profiles: [hd, fhd, hd60, uhd], selected: fhd)
        XCTAssertEqual(settings.resolutions.map(\.resolution), [uhd.resolution, fhd.resolution, hd.resolution])
        XCTAssertEqual(settings.closest(to: fhd, resolution: hd.resolution), hd60)
        XCTAssertEqual(settings.closest(to: fhd, resolution: uhd.resolution), uhd)
        XCTAssertEqual(settings.choices(for: hd.resolution), [hd, hd60])
    }

    func testInvalidOrAmbiguousProfilesRejected() throws {
        let invalid = VideoProfile(width: 3840, height: 2160, fps: 61)
        for list in [[], [hd, hd], [hd, invalid], [fhd]] as [[VideoProfile]] {
            XCTAssertThrowsError(try VideoSettings(front: false, profiles: list, selected: hd).encode())
        }
        let packet = try VideoSettings(front: false, profiles: [hd], selected: hd).encode()
        for index in [0, 1, 2, 3, 4, 5, 7, 9] {
            var mutated = packet
            mutated[index] = 255
            XCTAssertThrowsError(try VideoSettings(data: mutated))
        }
    }

    func testIndependentCommandAndFrameCounters() throws {
        let mac = Pairing(), phone = Pairing()
        let rx = try mac.establish(peerHello: phone.hello, isClient: true)
        let tx = try phone.establish(peerHello: mac.hello, isClient: false)
        _ = try tx.verifyClient(rx.clientProof(using: P256.Signing.PrivateKey()))
        let data = try VideoRequest(front: false, profile: fhd).encode()
        for _ in 0..<3 {
            let frame = try tx.seal(data)
            let request = try rx.sealCommand(data)
            XCTAssertNotEqual(frame, request)
            XCTAssertEqual(try tx.openCommand(request.dropFirst(4)), data)
            XCTAssertEqual(try rx.open(frame.dropFirst(4)), data)
        }
        XCTAssertThrowsError(try tx.sealCommand(data))
        XCTAssertThrowsError(try rx.openCommand(Data(count: 23)))
    }
}
