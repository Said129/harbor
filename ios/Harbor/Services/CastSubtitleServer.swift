import Foundation
import Network

/// Hands subtitle files to the TV over the local network. Just Player chooses how to read a subtitle from the end of its
/// address, and many addon links have no extension, so the phone fetches the file and serves it under the right name.
final class CastSubtitleServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "harbor.cast.subtitles")
    // Everything below is only touched on `queue`.
    private var listener: NWListener?
    private var port: NWEndpoint.Port = .any
    private var ready = false
    private var waiting: [CheckedContinuation<UInt16, Error>] = []
    private var files: [String: Data] = [:]
    private var published = 0

    /// Makes a file available and says where, listening first if needed.
    func publish(_ data: Data, language: String, ext: String) async throws -> (port: UInt16, path: String) {
        let path: String = queue.sync {
            published += 1
            let code = language.filter { $0.isASCII && ($0.isLetter || $0 == "-") }
            let path = "/\(published)/harbor.\(code.isEmpty ? "und" : code).\(ext)"
            files[path] = data
            return path
        }
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            queue.async {
                if self.ready, let port = self.listener?.port {
                    continuation.resume(returning: port.rawValue)
                    return
                }
                self.waiting.append(continuation)
                if self.listener == nil { self.listen() }
            }
        }
        return (port, path)
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.ready = false
            self.files = [:]
            self.finish(.failure(CancellationError()))
        }
    }

    private func finish(_ result: Result<UInt16, Error>) {
        let continuations = waiting
        waiting = []
        for continuation in continuations { continuation.resume(with: result) }
    }

    private func listen() {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: port)
        } catch {
            finish(.failure(error))
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, listener === self.listener else { return }
            switch state {
            case .ready:
                guard let port = listener.port else { return }
                self.ready = true
                self.port = port
                self.finish(.success(port.rawValue))
            case .failed(let error):
                // iOS can take the socket back while Harbor is suspended. The TV keeps the old address, so listen there again.
                let wasReady = self.ready
                listener.cancel()
                self.listener = nil
                self.ready = false
                if wasReady { self.listen() } else { self.finish(.failure(error)) }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: self.queue)
            self.receive(connection, Data())
        }
        listener.start(queue: queue)
    }

    private func receive(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] data, _, complete, error in
            guard let self else { return connection.cancel() }
            var request = received
            request.append(data ?? Data())
            if request.range(of: Data("\r\n\r\n".utf8)) != nil {
                connection.send(content: Self.response(to: request, files: self.files), contentContext: .finalMessage,
                                isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            } else if complete || error != nil || request.count > 16_384 {
                connection.cancel()
            } else {
                self.receive(connection, request)
            }
        }
    }

    static func response(to request: Data, files: [String: Data]) -> Data {
        let words = String(decoding: request.prefix(1_024), as: UTF8.self).prefix { $0 != "\r\n" }.split(separator: " ")
        guard words.count >= 2, words[0] == "GET" || words[0] == "HEAD", let body = files[String(words[1])] else {
            return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        let type = CastJustPlayer.mimeType("http://phone" + String(words[1]))
        var response = Data(("HTTP/1.1 200 OK\r\nContent-Type: \(type); charset=utf-8\r\nContent-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n").utf8)
        if words[0] == "GET" { response.append(body) }
        return response
    }
}
