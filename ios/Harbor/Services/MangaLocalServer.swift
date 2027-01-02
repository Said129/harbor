import Foundation

/// The Suwayomi server that runs inside Harbor, when the app carries it (Frameworks/HarborJava.framework, which is added
/// to the device build). It answers only on this device and only with a password chosen for each launch. A process can
/// start its Java once, so the server stays until iOS closes the app.
actor MangaLocalServer {
    static let shared = MangaLocalServer()
    static let base = "http://127.0.0.1:4567"
    static let username = "harbor"
    static let server = MangaServer(base: base, username: username, password: UUID().uuidString)
    static var available: Bool { FileManager.default.fileExists(atPath: library) }
    /// Whether the saved Manga connection is this server, so that it can start while Harbor opens.
    static var chosen: Bool {
        get { available && UserDefaults.standard.bool(forKey: "manga.localServer") }
        set { UserDefaults.standard.set(newValue, forKey: "manga.localServer") }
    }
    private static var library: String { (Bundle.main.privateFrameworksPath ?? "") + "/HarborJava.framework/HarborJava" }

    private typealias Start = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>?, UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
    private var launched = false
    private var failed = false
    private var waiting: Task<Void, Error>?

    /// Starts the server if needed and returns once it answers.
    func ready() async throws {
        let task: Task<Void, Error>
        if let waiting { task = waiting }
        else {
            task = Task {
                try self.launch()
                try await self.answer()
            }
            waiting = task
        }
        do { try await task.value }
        catch {
            waiting = nil
            throw error
        }
    }

    private func launch() throws {
        guard !launched else { return }
        guard let handle = dlopen(Self.library, RTLD_NOW), let symbol = dlsym(handle, "harbor_java_start") else { throw HarborError(code: "manga-local-server") }
        let start = unsafeBitCast(symbol, to: Start.self)
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let work = support.appendingPathComponent("MangaServer", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let path = work.path, temporary = NSTemporaryDirectory(), password = Self.server.password
        let thread = Thread {
            let status = start("HarborServer", nil, path, temporary, password)
            if status != 0 { Task { await MangaLocalServer.shared.end() } }
        }
        thread.stackSize = 8 << 20
        thread.start()
        launched = true
    }

    private func end() { failed = true }

    /// Returns once the server answers. iOS closes its port while Harbor is suspended; it opens it again in a moment.
    func answer() async throws {
        guard let url = URL(string: Self.base + "/api/v1/settings/about") else { throw HarborError(code: "manga-local-server") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue(Self.server.authorization, forHTTPHeaderField: "Authorization")
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline && !failed {
            if let reply = try? await URLSession.shared.data(for: request), (reply.1 as? HTTPURLResponse)?.statusCode == 200 { return }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw HarborError(code: "manga-local-server")
    }
}
