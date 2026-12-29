import Darwin
import Foundation
import Network

/// Finds DLNA renderers (most Samsung, LG, Sony and Hisense TVs) with unicast SSDP: one M-SEARCH datagram to each host of
/// the local /24. Multicast needs an entitlement a sideloaded app cannot have; unicast does not. Unverified on hardware.
enum CastDLNADiscovery {
    static let ssdpPort: UInt16 = 1900
    static let searchTargets = ["urn:schemas-upnp-org:device:MediaRenderer:1", "urn:schemas-upnp-org:service:AVTransport:1"]
    static let probeConcurrency = 48

    static func searchMessage(host: String, target: String) -> String {
        "M-SEARCH * HTTP/1.1\r\nHOST: \(host):\(ssdpPort)\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(target)\r\n\r\n"
    }

    /// The `LOCATION` header of an SSDP reply, only when it points back at the device that sent the reply.
    static func location(in reply: String, from sender: String) -> String? {
        for line in reply.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "location" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard let url = URL(string: value), url.scheme?.lowercased() == "http", url.host == sender else { return nil }
            return value
        }
        return nil
    }

    /// The description URLs that answered the search.
    static func search(hosts: [String]) async -> [String] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[String], Never>) in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: blockingSearch(hosts: hosts)) }
        }
    }

    /// Where renderers answered before. They are asked there directly too, because a search datagram or its reply can be lost.
    private static let rememberedKey = "harbor.cast.renderers"
    static let rememberedLimit = 8

    /// Every renderer that answered SSDP or was found before, plus Samsung TVs that only keep their description on port 9197.
    static func discover(transport: CastTransport) async -> [CastTarget] {
        guard let local = CastDiscovery.localIPv4() else { return [] }
        let hosts = CastDiscovery.subnetHosts(localIPv4: local)
        let remembered = UserDefaults.standard.stringArray(forKey: rememberedKey) ?? []
        let nearby = remembered.filter { url in URL(string: url)?.host.map { hosts.contains($0) } ?? false }
        let answered = await search(hosts: hosts)
        var found = await describe(Set(answered).union(nearby).sorted(), transport: transport)
        if found.isEmpty { found = await describe(hosts.map { "http://\($0):9197/dmr" }, transport: transport) }
        if !found.isEmpty {
            let urls = found.map { $0.url }
            let kept = urls + remembered.filter { !urls.contains($0) }
            UserDefaults.standard.set(Array(kept.prefix(rememberedLimit)), forKey: rememberedKey)
        }
        return found.map { $0.target }
    }

    private static func describe(_ urls: [String], transport: CastTransport) async -> [(url: String, target: CastTarget)] {
        var found: [(url: String, target: CastTarget)] = []
        for start in stride(from: 0, to: urls.count, by: probeConcurrency) {
            let chunk = Array(urls[start..<min(start + probeConcurrency, urls.count)])
            let targets = await withTaskGroup(of: (String, CastTarget?).self, returning: [(url: String, target: CastTarget)].self) { group in
                for url in chunk {
                    group.addTask { (url, await CastDLNA.probeDescription(url: url, transport: transport)) }
                }
                var results: [(url: String, target: CastTarget)] = []
                for await (url, target) in group {
                    if let target { results.append((url: url, target: target)) }
                }
                return results
            }
            found.append(contentsOf: targets)
        }
        return found.sorted { $0.target.host < $1.target.host }
    }

    /// Three rounds, because the first datagram to a host is often lost while its address is still being resolved.
    private static func blockingSearch(hosts: [String]) -> [String] {
        let socketHandle = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socketHandle >= 0 else { return [] }
        defer { close(socketHandle) }
        var locations = Set<String>()
        for round in 0..<3 {
            let target = searchTargets[round % searchTargets.count]
            for host in hosts {
                send(searchMessage(host: host, target: target), to: host, socket: socketHandle)
                usleep(1_000)
            }
            receive(socket: socketHandle, seconds: round == 2 ? 2 : 0.8, into: &locations)
        }
        return locations.sorted()
    }

    private static func send(_ message: String, to host: String, socket socketHandle: Int32) {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = ssdpPort.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return }
        let bytes = Array(message.utf8)
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                _ = sendto(socketHandle, bytes, bytes.count, 0, generic, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func receive(socket socketHandle: Int32, seconds: Double, into locations: inout Set<String>) {
        let deadline = Date().addingTimeInterval(seconds)
        var buffer = [UInt8](repeating: 0, count: 2048)
        let capacity = buffer.count
        while Date() < deadline {
            var descriptor = pollfd(fd: socketHandle, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 100) > 0 else { continue }
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                    recvfrom(socketHandle, &buffer, capacity, 0, generic, &length)
                }
            }
            guard count > 0 else { continue }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &from.sin_addr, &text, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let reply = String(decoding: buffer[0..<count], as: UTF8.self)
            if let found = location(in: reply, from: String(cString: text)) { locations.insert(found) }
        }
    }
}

/// Whether iOS is blocking the local network for Harbor (Settings › Privacy › Local Network). Without it nothing is found.
enum CastLocalNetwork {
    /// `kDNSServiceErr_PolicyDenied`.
    private static let policyDenied: Int32 = -65570

    static func isDenied() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            CastPermissionCheck { continuation.resume(returning: $0) }.start()
        }
    }

    /// All state is touched only on `queue`, which is why the class is marked unchecked.
    private final class CastPermissionCheck: @unchecked Sendable {
        private let finish: @Sendable (Bool) -> Void
        private let queue = DispatchQueue(label: "site.harbor.cast.permission")
        private var denied = false

        init(finish: @escaping @Sendable (Bool) -> Void) { self.finish = finish }

        func start() {
            queue.async {
                let browser = NWBrowser(for: .bonjour(type: CastChromecastDiscovery.serviceType, domain: nil), using: .tcp)
                browser.stateUpdateHandler = { [self] state in
                    switch state {
                    case .waiting(let error), .failed(let error):
                        if case .dns(let code) = error, code == CastLocalNetwork.policyDenied { denied = true }
                    case .ready:
                        denied = false
                    default:
                        break
                    }
                }
                browser.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 1.5) {
                    browser.stateUpdateHandler = nil
                    browser.cancel()
                    self.finish(self.denied)
                }
            }
        }
    }
}
