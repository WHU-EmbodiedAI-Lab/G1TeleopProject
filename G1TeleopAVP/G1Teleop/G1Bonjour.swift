import Foundation
import Observation
import Darwin

/// 只解析本地 G1 服务公告，设备身份和运行状态由连接层另行确认。
@MainActor @Observable
final class G1Bonjour: NSObject {
    private(set) var candidates: [String] = []

    #if targetEnvironment(simulator)
    func start() {}
    func stop() {}
    #else
    @ObservationIgnored private var browser: NetServiceBrowser?
    @ObservationIgnored private var services: [String: NetService] = [:]

    func start() {
        guard browser == nil else { return }
        let search = NetServiceBrowser()
        browser = search
        search.delegate = self
        search.searchForServices(ofType: "_g1teleop._tcp.", inDomain: "local.")
    }

    func stop() {
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        for service in services.values {
            service.delegate = nil
            service.stop()
        }
        services.removeAll()
        candidates.removeAll()
    }

    private func update() {
        var ips: Set<UInt32> = []
        for service in services.values where service.port == 8099 {
            for data in service.addresses ?? [] {
                guard data.count >= MemoryLayout<sockaddr_in>.size else { continue }
                let address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
                guard address.sin_family == AF_INET, UInt16(bigEndian: address.sin_port) == 8099 else { continue }
                let ip = UInt32(bigEndian: address.sin_addr.s_addr)
                // 只接纳 RFC 1918 私网地址。
                if ip >> 24 == 10 || ip >> 20 == 0xAC1 || ip >> 16 == 0xC0A8 {
                    ips.insert(ip)
                }
            }
        }
        let sorted = ips.sorted().map { ip in
            [24, 16, 8, 0].map { String((ip >> $0) & 255) }.joined(separator: ".")
        }
        if candidates != sorted { candidates = sorted }
    }
    #endif
}

#if !targetEnvironment(simulator)
// 两个 Foundation 对象均在主线程的默认 RunLoop 里创建和启动。
extension G1Bonjour: @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browser === self.browser, services[service.name] == nil else { return }
        services[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard browser === self.browser, let old = services.removeValue(forKey: service.name) else { return }
        old.delegate = nil
        old.stop()
        update()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard services[sender.name] === sender else { return }
        update()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        if browser === self.browser { stop() }
    }
}
#endif
