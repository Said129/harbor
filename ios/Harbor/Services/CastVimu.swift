import Darwin
import Foundation

/// Vimu Media Player on an Android TV, driven over ADB. Finding the TV and reading what it plays is shared with Just Player. It is launched with the link, then follows the media keys.
/// It is found by the TV's open debugging port, so network debugging has to be on in the TV's developer options.
enum CastVimu {
    static let appID = "net.gtvbox.videoplayer"
    static let adbPort: UInt16 = 5555

    enum Key {
        static let play = "input keyevent 126"
        static let pause = "input keyevent 127"
    }

    /// The uptime line dates the position that the media session reports.
    static let statusCommand = "cat /proc/uptime; dumpsys media_session"

    struct Status: Equatable, Sendable {
        let state: String
        let positionSec: Double
    }

    static func target(host: String, port: UInt16 = adbPort) -> CastTarget {
        var target = CastTarget(id: "vimu-\(host)", kind: .vimu, name: "Android TV", model: nil, host: host, endpoint: "")
        target.port = port
        return target
    }

    /// One argument of the TV's shell, quoted so that nothing in a link or a title is read as a command.
    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `restart` stops Vimu first, which is how it takes a new start position.
    static func launchCommand(url: String, title: String?, startSeconds: Double, restart: Bool = false) -> String {
        var words = ["am", "start"]
        if restart { words.append("-S") }
        words += ["-n", "\(appID)/.PlayerActivity", "-a", "android.intent.action.VIEW", "-d", quoted(url), "-t", quoted("video/*")]
        words += ["--ez", "forceresume", "false"]
        if let title, !title.isEmpty { words += ["--es", "forcename", quoted(title)] }
        if startSeconds > 1 {
            words += ["--ei", "startfrom", String(Int(min(startSeconds * 1_000, Double(Int32.max))))]
        }
        return words.joined(separator: " ")
    }

    /// The player's media session in `dumpsys media_session`, the active one if it has several. A playing position is brought
    /// forward from the moment it was reported. nil when the player has no session.
    static func parseStatus(_ output: String, appID: String = CastVimu.appID) -> Status? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let uptime = lines.first.flatMap { $0.split(separator: " ").first }.flatMap { Double($0) }
        var ours = false
        var active = false
        var best: Status?
        for line in lines {
            if line.hasPrefix("package=") {
                ours = line == "package=" + appID
                active = false
            } else if line.hasPrefix("active=") {
                active = line == "active=true"
            } else if ours, line.hasPrefix("state=PlaybackState"), let status = status(in: line, uptime: uptime) {
                if active { return status }
                best = best ?? status
            }
        }
        return best
    }

    private static func status(in line: String, uptime: Double?) -> Status? {
        func number(_ name: String) -> Double? {
            guard let start = line.range(of: name + "=") else { return nil }
            return Double(line[start.upperBound...].prefix { $0.isNumber || $0 == "." || $0 == "-" })
        }
        guard let code = line.range(of: "{state=").flatMap({ Int(line[$0.upperBound...].prefix { $0.isNumber }) }),
              var position = number("position") else { return nil }
        let state: String
        switch code {
        case 3: state = "PLAYING"
        case 2: state = "PAUSED"
        case 6, 8: state = "BUFFERING"
        default: state = "IDLE"
        }
        if state == "PLAYING", let uptime, let updated = number("updated"), updated > 0 {
            position += max(uptime * 1_000 - updated, 0) * (number("speed") ?? 1)
        }
        return Status(state: state, positionSec: max(position, 0) / 1_000)
    }

    // MARK: Discovery

    /// Every host on the local /24 with its debugging port open.
    static func discover() async -> [CastTarget] {
        guard let local = CastDiscovery.localIPv4() else { return [] }
        let hosts = CastDiscovery.subnetHosts(localIPv4: local)
        return await openHosts(hosts, port: adbPort).map { target(host: $0) }
    }

    static func openHosts(_ hosts: [String], port: UInt16) async -> [String] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[String], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                // A few dozen at a time: an iOS process may only hold a few hundred descriptors.
                var open: [String] = []
                for start in stride(from: 0, to: hosts.count, by: 64) {
                    open += blockingProbe(Array(hosts[start..<min(start + 64, hosts.count)]), port: port, seconds: 1)
                }
                continuation.resume(returning: open)
            }
        }
    }

    /// Starts every connection at once without blocking, then collects the ones that complete in time.
    private static func blockingProbe(_ hosts: [String], port: UInt16, seconds: Double) -> [String] {
        var waiting: [(descriptor: Int32, host: String)] = []
        var open: [String] = []
        for host in hosts {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { continue }
            let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard descriptor >= 0 else { continue }
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                    connect(descriptor, generic, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 {
                open.append(host)
                close(descriptor)
            } else if errno == EINPROGRESS {
                waiting.append((descriptor, host))
            } else {
                close(descriptor)
            }
        }
        let deadline = Date().addingTimeInterval(seconds)
        while !waiting.isEmpty, Date() < deadline {
            var descriptors = waiting.map { pollfd(fd: $0.descriptor, events: Int16(POLLOUT), revents: 0) }
            guard poll(&descriptors, nfds_t(descriptors.count), 100) > 0 else { continue }
            for (index, result) in descriptors.enumerated().reversed() where result.revents != 0 {
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(result.fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 {
                    open.append(waiting[index].host)
                }
                close(result.fd)
                waiting.remove(at: index)
            }
        }
        waiting.forEach { close($0.descriptor) }
        return open
    }
}
