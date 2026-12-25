import Foundation
import XCTest
@testable import WildWebCam

final class USBDiscoveryTests: XCTestCase {
    func testMuxListsOnlyUSBAndKeepsSelectedID() {
        let records: [[String: Any]] = [
            ["DeviceID": 2, "Properties": ["ConnectionType": "Network", "SerialNumber": "DEAD-BEEF"]],
            ["DeviceID": 9, "Properties": ["ConnectionType": "USB", "SerialNumber": "dead-beef"]],
            ["DeviceID": 4, "Properties": ["ConnectionType": "USB"]],
            ["DeviceID": 9, "Properties": ["ConnectionType": "USB"]],
            ["Properties": ["ConnectionType": "USB"]]
        ]
        XCTAssertEqual(AppleUSBRecord.parse(["DeviceList": records]), [
            AppleUSBRecord(id: 4, udid: nil),
            AppleUSBRecord(id: 9, udid: "DEADBEEF")
        ])
    }

    func testCoreDeviceNamesSupportBothSchemasAndIgnoreSimulators() {
        let json = Data("""
        {"result":{"devices":[
          {"properties":{"hardware":{"udid":"AAAA-BB","fidelity":"physical"},"state":{"name":"작업용 iPhone"}}},
          {"hardwareProperties":{"udid":"ccdd","reality":"physical"},"deviceProperties":{"name":" iPad "}},
          {"properties":{"hardware":{"udid":"AAAA-BB","fidelity":"simulated"},"state":{"name":"Sim"}}},
          {"properties":{"hardware":{"udid":"FFFF","fidelity":"physical"},"state":{"name":""}}}
        ]}}
        """.utf8)
        XCTAssertEqual(USBDiscovery.parseNames(json), ["AAAABB": "작업용 iPhone", "CCDD": "iPad"])
        XCTAssertTrue(USBDiscovery.parseNames(Data()).isEmpty)
    }

    func testADBOnlyAuthorizedPhysicalUSB() {
        let listing = """
        B device 2-1.3 product:a20 model:SM_A205S device:a20 transport_id:9
        A device usb:1-2 model:Pixel_9 transport_id:4
        C device usb:6-1 transport_id:1
        unauthorized1 unauthorized usb:1-2 model:Not_Available
        offline1 offline usb:1-2 model:Not_Available
        emulator-5554 device usb:3-1 model:Sim
        192.168.0.2:5555 device model:Network
        adb-A12-foo._adb-tls-connect._tcp device model:Wireless
        extra device model:No_USB transport_id:88
        """
        XCTAssertEqual(USBDiscovery.parseADB(listing), [
            USBDevice(name: "Pixel 9", route: .android("A")),
            USBDevice(name: "SM A205S", route: .android("B")),
            USBDevice(name: "Android", route: .android("C"))
        ])
    }

    func testAmbiguousSerialIsNotSelectableAndDuplicateNamesHaveUniqueLabels() {
        let listing = """
        same device usb:1-1 model:Pixel
        same device usb:1-2 model:Pixel
        """
        XCTAssertTrue(USBDiscovery.parseADB(listing).isEmpty)
        let phones = [USBDevice(name: "iPhone", route: .iphone(20)), USBDevice(name: "iPhone", route: .iphone(25))]
        let devices = USBDiscovery.distinguish(phones)
        XCTAssertEqual(devices.map(\.name), ["iPhone (1)", "iPhone (2)"])
        XCTAssertEqual(devices.map(\.route), phones.map(\.route))
    }
}
