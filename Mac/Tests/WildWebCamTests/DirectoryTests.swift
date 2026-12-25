import Foundation
import XCTest
@testable import WildWebCam

final class DirectoryTests: XCTestCase {
    func testSamePhoneBothRoutesAndMultipleNetworkRecords() {
        let usb = CameraDevice(name: "Phone", route: .iphone(3))
        let wifi = CameraDevice(name: "Phone", route: .wifi("192.168.1.8"))
        let entries = CameraDevice.menu([wifi, usb, wifi])
        XCTAssertEqual(entries, [usb, wifi])
        XCTAssertEqual(entries.map(\.method), ["USB", "Wi-Fi"])
    }

    func testEqualNamesAreDistinctAndStable() {
        let a = CameraDevice(name: "Phone", route: .wifi("192.168.1.10"))
        let b = CameraDevice(name: "Phone", route: .wifi("192.168.1.11"))
        XCTAssertEqual(CameraDevice.menu([a,b]), CameraDevice.menu([b,a]))
        XCTAssertEqual(CameraDevice.menu([a,b]).map(\.name), ["Phone", "Phone (2)"])
    }

    func testResolveOnlyIPv4() {
        var socket = sockaddr_in()
        socket.sin_family = sa_family_t(AF_INET)
        socket.sin_addr.s_addr = inet_addr("192.168.0.200")
        let ipv4 = withUnsafeBytes(of: socket) { Data($0) }
        XCTAssertEqual(DeviceDirectory.ipv4(ipv4), "192.168.0.200")
        XCTAssertNil(DeviceDirectory.ipv4(ipv4.prefix(3)))
        XCTAssertNil(DeviceDirectory.ipv4(Data(count: 32)))
    }
}
