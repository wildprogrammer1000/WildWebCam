import Foundation

struct USBDevice: Hashable {
    let name: String
    let route: Route
}

struct AppleUSBRecord: Equatable {
    let id: Int
    let udid: String?

    static func parse(_ reply: [String: Any]) -> [Self] {
        let list = reply["DeviceList"] as? [[String: Any]] ?? []
        var seen = Set<Int>()
        return list.compactMap { item in
            guard let fields = item["Properties"] as? [String: Any],
                  fields["ConnectionType"] as? String == "USB",
                  let id = item["DeviceID"] as? Int, id > 0, seen.insert(id).inserted else { return nil }
            let serial = fields["SerialNumber"] as? String ?? fields["USBSerialNumber"] as? String
            return Self(id: id, udid: serial.flatMap(normalize))
        }.sorted { $0.id < $1.id }
    }

    static func normalize(_ id: String) -> String? {
        let value = id.replacingOccurrences(of: "-", with: "").uppercased()
        return value.isEmpty ? nil : value
    }
}

/// Retain one instance on the serial discovery queue. Neither discovery protocol
/// opens a camera connection. Only currently attached Apple names are cached.
final class USBDiscovery {
    private struct CachedName {
        let value: String?
        let expiry: ContinuousClock.Instant
    }
    private var names: [String: CachedName] = [:]
    private var nextADBStart = ContinuousClock.now

    func scan() -> [USBDevice] {
        let apple = (try? Transport(discoveryTimeout: .milliseconds(400)).listIPhones()) ?? []
        let startADB = ContinuousClock.now >= nextADBStart
        let adb = Transport(discoveryTimeout: startADB ? .seconds(1) : .milliseconds(400))
        let android = try? adb.listAndroidDevices(startServer: startADB)
        if startADB && android == nil { nextADBStart = .now + .seconds(30) }

        let attached = Set(apple.compactMap(\.udid))
        names = names.filter { attached.contains($0.key) && $0.value.expiry > .now }
        let missing = attached.subtracting(names.keys)
        if !missing.isEmpty {
            let resolved = Self.lookupNames()
            for id in missing {
                let name = resolved[id]
                names[id] = CachedName(value: name, expiry: .now + .seconds(name == nil ? 20 : 120))
            }
        }
        let phones = apple.map { item in
            let name = item.udid.flatMap { names[$0]?.value } ?? "iPhone"
            return USBDevice(name: name, route: .iphone(item.id))
        }
        return Self.distinguish(phones + (android ?? []))
    }

    static func distinguish(_ devices: [USBDevice]) -> [USBDevice] {
        let counts = Dictionary(grouping: devices, by: \.name)
        var positions = [String: Int]()
        return devices.map { device in
            guard (counts[device.name]?.count ?? 0) > 1 else { return device }
            positions[device.name, default: 0] += 1
            return USBDevice(name: "\(device.name) (\(positions[device.name, default: 0]))", route: device.route)
        }
    }

    static func parseADB(_ listing: String) -> [USBDevice] {
        var bySerial = [String: USBDevice]()
        var ambiguous = Set<String>()
        for line in listing.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, fields[1] == "device" else { continue }
            let serial = String(fields[0])
            // Platform Tools on macOS can report either "usb:2-1" or a bare
            // "2-1". Wireless transports and emulators must never be selected.
            guard !serial.hasPrefix("emulator-"), !serial.contains(":"),
                  !serial.contains("._adb-"), serial.utf8.count <= 256,
                  serial.utf8.allSatisfy({ (33...126).contains($0) }),
                  fields.dropFirst(2).contains(where: { field in
                      if field.hasPrefix("usb:") { return field.count > 4 }
                      return field.wholeMatch(of: #/[0-9]+-[0-9]+(\.[0-9]+)*/#) != nil
                  }) else { continue }
            let model = fields.first { $0.hasPrefix("model:") }?.dropFirst(6)
                .replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
            let name = model.flatMap { $0.isEmpty ? nil : $0 } ?? "Android"
            if bySerial[serial] != nil { ambiguous.insert(serial) }
            bySerial[serial] = USBDevice(name: name, route: .android(serial))
        }
        return bySerial.keys.sorted().compactMap { ambiguous.contains($0) ? nil : bySerial[$0] }
    }

    static func parseNames(_ data: Data) -> [String: String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let devices = result["devices"] as? [[String: Any]] else { return [:] }
        var names = [String: String]()
        for device in devices {
            // Xcode 27 uses properties.hardware/state. Older versions use
            // hardwareProperties and deviceProperties.
            let properties = device["properties"] as? [String: Any]
            let hardware = properties?["hardware"] as? [String: Any] ?? device["hardwareProperties"] as? [String: Any]
            let state = properties?["state"] as? [String: Any] ?? device["deviceProperties"] as? [String: Any]
            let kind = hardware?["fidelity"] as? String ?? hardware?["reality"] as? String
            guard kind == nil || kind == "physical",
                  let serial = hardware?["udid"] as? String, let id = AppleUSBRecord.normalize(serial),
                  let name = (state?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            names[id] = name
        }
        return names
    }

    private static func lookupNames() -> [String: String] {
        let fm = FileManager.default
        let candidates = [ProcessInfo.processInfo.environment["DEVELOPER_DIR"],
                          "/var/db/xcode_select_link", "/Applications/Xcode.app/Contents/Developer"]
        guard let developer = candidates.compactMap({ $0 }).first(where: {
            fm.isExecutableFile(atPath: $0 + "/usr/bin/devicectl")
        }) else { return [:] } // Don't trigger a developer tools installation prompt.

        // Older devicectl versions require a path for JSON. Restrict access,
        // discard command logs and remove the private result on every exit.
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { return [:] }
        defer { try? fm.removeItem(at: folder) }
        let output = folder.appendingPathComponent("devices.json")
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        command.environment = ProcessInfo.processInfo.environment.merging(["DEVELOPER_DIR": URL(fileURLWithPath: developer).resolvingSymlinksInPath().path]) { _, new in new }
        command.arguments = ["devicectl", "list", "devices", "--quiet", "--timeout", "5", "--json-output", output.path]
        command.standardOutput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        do { try command.run() } catch { return [:] }
        let deadline = ContinuousClock.now + .milliseconds(1200)
        while command.isRunning {
            guard ContinuousClock.now < deadline else { command.terminate(); return [:] }
            Thread.sleep(forTimeInterval: 0.025)
        }
        guard command.terminationStatus == 0, let data = try? Data(contentsOf: output) else { return [:] }
        return parseNames(data)
    }
}
