import Foundation
import Combine

struct CameraDevice: Identifiable, Equatable {
    let name: String
    let route: Route
    var id: Route { route }
    var wireless: Bool { if case .wifi = route { return true }; return false }
    var method: String { wireless ? "Wi-Fi" : "USB" }
    var icon: String {
        switch route {
        case .iphone: return "iphone"
        case .android: return "smartphone"
        case .wifi: return "wifi"
        }
    }

    /// A phone can be reachable by USB and Wi-Fi at the same time.
    /// Only coalesce records that lead to the same transport endpoint.
    static func menu(_ devices: [Self]) -> [Self] {
        var routes = Set<Route>()
        var seen: [String: Int] = [:]
        return devices.sorted { a, b in
            if a.wireless != b.wireless { return !a.wireless }
            let order = a.name.localizedStandardCompare(b.name)
            if order != .orderedSame { return order == .orderedAscending }
            return String(describing: a.route) < String(describing: b.route)
        }.compactMap { device in
            guard routes.insert(device.route).inserted else { return nil }
            let key = device.method + ":" + device.name
            seen[key, default: 0] += 1
            let n = seen[key]!
            return n == 1 ? device : Self(name: "\(device.name) (\(n))", route: device.route)
        }
    }
}

/// Browsing only resolves local service records. No TCP camera session is
/// created, and no verification request appears on a phone, until selection.
@MainActor
final class DeviceDirectory: NSObject, ObservableObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    @Published private(set) var devices: [CameraDevice] = []
    @Published private(set) var wifiError = false
    private let usb = USBDiscovery()
    private let queue = DispatchQueue(label: "camera.usb.scan", qos: .utility)
    private var usbDevices: [CameraDevice] = []
    private var timer: DispatchSourceTimer?
    private var browser: NetServiceBrowser?
    private var services: [String: NetService] = [:]
    private var wireless: [String: CameraDevice] = [:]
    private var generation = 0

    func start() {
        guard timer == nil else { return }
        generation += 1
        let token = generation
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self, usb] in
            let found = usb.scan().map { CameraDevice(name: $0.name, route: $0.route) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.usbDevices = found
                self.refresh()
            }
        }
        timer.schedule(deadline: .now(), repeating: .seconds(3), leeway: .milliseconds(300))
        self.timer = timer
        timer.resume()
        browse()
    }

    private func browse() {
        let next = NetServiceBrowser()
        next.delegate = self
        browser = next
        next.searchForServices(ofType: "_wildwebcam._tcp.", inDomain: "local.")
    }

    func stop() {
        generation += 1
        timer?.cancel()
        timer = nil
        usbDevices.removeAll()
        stopBrowsing()
        wifiError = false
    }

    private func stopBrowsing() {
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        for service in services.values {
            service.delegate = nil
            service.stop()
        }
        services.removeAll()
        wireless.removeAll()
        refresh()
    }

    private func refresh() {
        let updated = CameraDevice.menu(usbDevices + Array(wireless.values))
        if devices != updated { devices = updated }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard browser === self.browser else { return }
        wifiError = true
        stopBrowsing()
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.generation == token else { return }
            self.browse()
        }
    }

    func netServiceBrowserWillSearch(_ browser: NetServiceBrowser) {
        if browser === self.browser { wifiError = false }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browser === self.browser else { return }
        services[service.name]?.stop()
        services[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard browser === self.browser else { return }
        let old = services.removeValue(forKey: service.name)
        old?.delegate = nil
        old?.stop()
        wireless.removeValue(forKey: service.name)
        refresh()
    }

    func netService(_ service: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // A service may appear before its address record or local permission.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak service] in
            guard let self, let service, self.services[service.name] === service else { return }
            service.resolve(withTimeout: 5)
        }
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard services[service.name] === service, service.port == 49172,
              let ip = service.addresses?.compactMap(Self.ipv4).first else { return }
        let name = service.name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        wireless[service.name] = CameraDevice(name: name.isEmpty ? ip : name, route: .wifi(ip))
        refresh()
    }

    nonisolated static func ipv4(_ data: Data) -> String? {
        guard data.count >= MemoryLayout<sockaddr_in>.size else { return nil }
        var socket = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
        guard socket.sin_family == AF_INET else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &socket.sin_addr, &text, socklen_t(text.count)) != nil else { return nil }
        return String(cString: text)
    }
}
