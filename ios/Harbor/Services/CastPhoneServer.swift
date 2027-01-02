import Foundation
import Network

/// Hands the TV things from this phone over the local network.
/// - Subtitle files: Just Player chooses how to read a subtitle from the end of its address, and many addon links have no
///   extension, so the phone fetches the file and serves it under the right name.
/// - The film, for Vimu: it decrypts in software and cannot keep up with a large file, so the phone downloads it over HTTPS
///   and passes it on unencrypted as it arrives. Nothing is saved on the phone.
final class CastPhoneServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "harbor.cast.phone")
    // Everything below is only touched on `queue`.
    private var listener: NWListener?
    private var port: NWEndpoint.Port = .any
    private var ready = false
    private var waiting: [CheckedContinuation<UInt16, Error>] = []
    private var files: [String: Data] = [:]
    private var published = 0
    private var film: (prefix: String, source: URL)?
    private var relays: [ObjectIdentifier: CastRelay] = [:]

    /// Makes a file available and says where, listening first if needed.
    func publish(_ data: Data, language: String, ext: String) async throws -> (port: UInt16, path: String) {
        let path: String = queue.sync {
            published += 1
            let code = language.filter { $0.isASCII && ($0.isLetter || $0 == "-") }
            let path = "/\(published)/harbor.\(code.isEmpty ? "und" : code).\(ext)"
            files[path] = data
            return path
        }
        return (try await listeningPort(), path)
    }

    /// Passes on the film at `source`, behind an address that others on the network cannot guess. The file keeps its name,
    /// which is what Vimu searches subtitles with.
    func relay(_ source: URL) async throws -> (port: UInt16, path: String) {
        let prefix = "/\(UUID().uuidString)/"
        queue.sync { film = (prefix, source) }
        let name = source.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        return (try await listeningPort(), prefix + (name.isEmpty || name == "/" ? "film" : name))
    }

    private func listeningPort() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            queue.async {
                if self.ready, let port = self.listener?.port {
                    continuation.resume(returning: port.rawValue)
                    return
                }
                self.waiting.append(continuation)
                if self.listener == nil { self.listen() }
            }
        }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.ready = false
            self.files = [:]
            self.film = nil
            for relay in Array(self.relays.values) { relay.close() }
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
                self.answer(connection, request)
            } else if complete || error != nil || request.count > 16_384 {
                connection.cancel()
            } else {
                self.receive(connection, request)
            }
        }
    }

    private func answer(_ connection: NWConnection, _ request: Data) {
        guard let film, let upstream = Self.upstreamRequest(for: request, prefix: film.prefix, source: film.source) else {
            connection.send(content: Self.response(to: request, files: files), contentContext: .finalMessage,
                            isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let relay = CastRelay(connection: connection, request: upstream, queue: queue) { [weak self] ended in
            self?.relays[ObjectIdentifier(ended)] = nil
        }
        relays[ObjectIdentifier(relay)] = relay
        relay.start()
    }

    /// What to ask the film's server for, when the TV's request is for the film. The part it wants is passed on.
    static func upstreamRequest(for request: Data, prefix: String, source: URL) -> URLRequest? {
        let lines = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
        let words = lines[0].split(separator: " ")
        guard words.count >= 2, words[0] == "GET" || words[0] == "HEAD", words[1].hasPrefix(prefix) else { return nil }
        var upstream = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        upstream.httpMethod = String(words[0])
        // A compressed reply would not match the length and the ranges that the TV is told.
        upstream.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
            upstream.setValue(line.dropFirst(6).trimmingCharacters(in: .whitespaces), forHTTPHeaderField: "Range")
        }
        return upstream
    }

    /// The header the TV gets for the film server's reply. A refusal is passed on without its body.
    static func relayHeader(_ reply: HTTPURLResponse) -> Data {
        let status = reply.statusCode
        var header = "HTTP/1.1 \(status) \(status == 206 ? "Partial Content" : status == 200 ? "OK" : "Error")\r\n"
        for name in ["Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"] where status < 300 || name != "Content-Length" {
            if let value = reply.value(forHTTPHeaderField: name) { header += "\(name): \(value)\r\n" }
        }
        if status >= 300 { header += "Content-Length: 0\r\n" }
        return Data((header + "Connection: close\r\n\r\n").utf8)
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

/// One connection from the TV, fed by one request to the film's server. Everything runs on the phone server's queue.
private final class CastRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// How much may wait to be sent to the TV before the download is held, and when it goes on again.
    private static let most = 8 << 20
    private static let least = 2 << 20
    /// How many times in a row the film's server is asked again without a single byte arriving.
    private static let attempts = 5

    private let connection: NWConnection
    private let request: URLRequest
    private let queue: DispatchQueue
    private let ended: (CastRelay) -> Void
    private var session: URLSession?
    private var task: URLSessionDataTask?
    /// The TV has its header, and these bytes of the file are still to be passed on. nil when the server gave no length.
    private var answered = false
    private var owed: Range<Int64>?
    private var failures = 0
    private var waiting = 0
    private var held = false
    private var finishing = false
    private var closed = false

    init(connection: NWConnection, request: URLRequest, queue: DispatchQueue, ended: @escaping (CastRelay) -> Void) {
        self.connection = connection
        self.request = request
        self.queue = queue
        self.ended = ended
    }

    func start() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        let callbacks = OperationQueue()
        callbacks.underlyingQueue = queue
        callbacks.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: callbacks)
        ask()
    }

    /// Asks for the film, or, after the download broke off, for the part that is still owed.
    private func ask() {
        guard !closed else { return }
        var next = request
        if let owed { next.setValue("bytes=\(owed.lowerBound)-\(owed.upperBound - 1)", forHTTPHeaderField: "Range") }
        held = false
        task = session?.dataTask(with: next)
        task?.resume()
    }

    /// The bytes of the file that a reply carries.
    private static func span(of reply: HTTPURLResponse) -> Range<Int64>? {
        if reply.statusCode == 200 { return reply.expectedContentLength >= 0 ? 0..<reply.expectedContentLength : nil }
        guard reply.statusCode == 206, let text = reply.value(forHTTPHeaderField: "Content-Range") else { return nil }
        let numbers = text.split { !$0.isNumber }.compactMap { Int64($0) }
        guard numbers.count >= 2, numbers[0] <= numbers[1] else { return nil }
        return numbers[0]..<(numbers[1] + 1)
    }

    func close() {
        guard !closed else { return }
        closed = true
        session?.invalidateAndCancel()
        session = nil
        connection.cancel()
        ended(self)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !closed, dataTask === task, let reply = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        // The TV already has its header, so a later reply only counts if it goes on from the right byte.
        if answered {
            completionHandler(Self.span(of: reply)?.lowerBound == owed?.lowerBound ? .allow : .cancel)
            return
        }
        answered = true
        let headerOnly = request.httpMethod == "HEAD" || reply.statusCode >= 300
        if !headerOnly { owed = Self.span(of: reply) }
        send(CastPhoneServer.relayHeader(reply), last: headerOnly)
        completionHandler(headerOnly ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !closed, dataTask === task else { return }
        failures = 0
        if let left = owed { owed = min(left.lowerBound + Int64(data.count), left.upperBound)..<left.upperBound }
        send(data, last: false)
        // A paused or slower TV must not make the phone keep the film in memory.
        if !held, waiting > Self.most {
            held = true
            dataTask.suspend()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !closed, !finishing, task === self.task else { return }
        if answered, owed?.isEmpty ?? (error == nil) {
            send(nil, last: true)
        } else if !answered || owed != nil, failures < Self.attempts {
            // A server can drop a long download, above all one held back while the TV catches up.
            failures += 1
            self.task = nil
            queue.asyncAfter(deadline: .now() + 1) { self.ask() }
        } else {
            close()
        }
    }

    private func send(_ data: Data?, last: Bool) {
        let count = data?.count ?? 0
        waiting += count
        if last { finishing = true }
        connection.send(content: data, contentContext: last ? .finalMessage : .defaultMessage, isComplete: true,
                        completion: .contentProcessed { [self] error in
            waiting -= count
            // The player closes a connection when it seeks.
            if error != nil || last {
                close()
            } else if held, waiting < Self.least {
                held = false
                task?.resume()
            }
        })
    }
}
