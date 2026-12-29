import Foundation

/// Follows a stream link's redirects on the phone, so the TV is handed the address of the file itself. Some playback links
/// only answer the connection that asked for them: a phone on IPv6 and a TV on IPv4 are two connections to them, and the
/// TV was served a warning video instead of the film.
enum CastStreamLink {
    struct Answer: Equatable, Sendable {
        let status: Int
        let location: String?
    }

    typealias Hop = @Sendable (URL) async throws -> Answer

    static let maximumHops = 5
    /// Hosts that serve a "this link belongs to another connection" video in place of the file.
    static let refusalHosts: Set<String> = ["slate.elfhosted.com"]

    /// The address at the end of the redirects. A hop that fails keeps the last good address, so the TV can still try it.
    static func resolve(_ url: String, hop: Hop = CastStreamLink.redirectHop) async throws -> String {
        guard let start = URL(string: url) else { return url }
        var current = start
        for _ in 0..<maximumHops {
            guard let answer = try? await hop(current), (300..<400).contains(answer.status),
                  let location = answer.location, let next = URL(string: location, relativeTo: current)?.absoluteURL,
                  let scheme = next.scheme?.lowercased(), scheme == "http" || scheme == "https" else { break }
            if refusalHosts.contains(next.host?.lowercased() ?? "") { throw CastProtocolError.linkRefused }
            current = next
        }
        return current == start ? url : current.absoluteString
    }

    /// One request that reads only the response headers and does not follow a redirect. The file is never downloaded.
    static func redirectHop(_ url: URL) async throws -> Answer {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: KeepRedirect())
        bytes.task.cancel()
        let http = response as? HTTPURLResponse
        return Answer(status: http?.statusCode ?? 0, location: http?.value(forHTTPHeaderField: "Location"))
    }

    private final class KeepRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
