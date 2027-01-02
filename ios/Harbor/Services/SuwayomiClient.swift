import Foundation

private final class MangaRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let next = request.url, MangaServer.sameOrigin(original, next), next.user == nil, next.password == nil else { completionHandler(nil); return }
        completionHandler(request)
    }
}

/// Desktop's ProbeReason: why a Suwayomi server test failed.
enum MangaProbeFailure: String, Sendable {
    case auth, notFound, unsupported, unreachable
    /// The server signs people in a way that takes neither the password nor a token.
    case loginMode
    /// Desktop's classifyFailure: no response, 401/403, 404, anything else.
    static func classify(status: Int?) -> MangaProbeFailure {
        guard let status else { return .unreachable }
        if status == 401 || status == 403 { return .auth }
        if status == 404 { return .notFound }
        return .unsupported
    }
}

struct MangaServerProbe: Sendable {
    let name: String?
    let version: String?
    let failure: MangaProbeFailure?
}

/// The same GraphQL/REST operations used by Desktop's Suwayomi provider.
/// Chapter identifiers retain their protocol: a GraphQL ID is not a REST index.
actor SuwayomiClient {
    let server: MangaServer
    private let session: URLSession
    private var graphql: Bool?
    /// The token of Suwayomi's "UI Login", once the server has asked for it.
    private var token: String?
    private var progressTail: Task<Void, Error>?
    private var progressGeneration = UUID()
    private let images = NSCache<NSString, NSData>()
    init(server: MangaServer, configuration: URLSessionConfiguration = .ephemeral) {
        self.server = server
        configuration.httpShouldSetCookies = false; configuration.httpCookieStorage = nil; configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration, delegate: MangaRedirectPolicy(), delegateQueue: nil)
        images.totalCostLimit = 32 * 1024 * 1024
    }
    deinit { session.invalidateAndCancel() }
    func sources() async throws -> [MangaSource] {
        let list: [JSONValue]
        do {
            let data = try await gql("query { sources { nodes { id name lang supportsLatest isNsfw } } }")
            guard case .array(let nodes) = data["sources"]["nodes"] else { throw HarborError(code: "manga-protocol") }
            graphql = true; list = nodes
        } catch {
            if Self.authorizationError(error) { throw error }
            let response = try await json("/api/v1/source/list")
            guard case .array(let nodes) = response else { throw HarborError(code: "manga-protocol") }
            graphql = false; list = nodes
        }
        var seen = Set<String>()
        return list.compactMap { value -> MangaSource? in
            guard let id = value["id"].mangaID else { return nil }
            return MangaSource(id: id, name: value["name"].string ?? value["displayName"].string ?? id, language: value["lang"].string ?? "", latest: value["supportsLatest"].mangaBool, adult: value["isNsfw"].mangaBool)
        }.filter { seen.insert($0.id).inserted }
    }
    /// Desktop's testConnection: About over GraphQL or REST first; on failure the About status tells the reason apart.
    func probe() async -> MangaServerProbe {
        if let about = try? await aboutInfo() {
            // The server tells anyone its version, so something that needs the sign-in is asked for too.
            do { _ = try await sources() } catch {
                let failure: MangaProbeFailure
                switch (error as? HarborError)?.code {
                case "manga-login-mode": failure = .loginMode
                case "manga-authorization": failure = .auth
                default: failure = .unsupported
                }
                return MangaServerProbe(name: nil, version: nil, failure: failure)
            }
            return MangaServerProbe(name: about.name, version: about.version, failure: nil)
        }
        let status = await aboutStatus()
        return MangaServerProbe(name: nil, version: nil, failure: MangaProbeFailure.classify(status: status))
    }
    private func aboutInfo() async throws -> (name: String?, version: String?) {
        let value: JSONValue
        do { value = try await gql("query { aboutServer { name version } }")["aboutServer"] }
        catch { value = try await json("/api/v1/settings/about") }
        let name = value["name"].string, version = value["version"].string
        guard name != nil || version != nil else { throw HarborError(code: "manga-protocol") }
        return (name, version)
    }
    private func aboutStatus() async -> Int? {
        guard let url = try? server.url("/api/v1/settings/about") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 45)
        request.setValue(server.authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do { let (_, response) = try await session.data(for: request); return (response as? HTTPURLResponse)?.statusCode }
        catch { return nil }
    }
    func browse(source: String, latest: Bool, query: String, page: Int) async throws -> ([MangaBook], Bool) {
        guard Self.digits(source) else { throw HarborError(code: "manga-protocol") }
        if graphql == nil { _ = try await sources() }
        let response: JSONValue, values: [JSONValue]
        if graphql == true {
            let kind = !query.isEmpty ? "SEARCH" : latest ? "LATEST" : "POPULAR"
            response = try await gql("mutation($page: Int!, $query: String) { fetchSourceManga(input: { source: \"\(source)\", type: \(kind), page: $page, query: $query }) { hasNextPage mangas { id title author artist description } } }", variables: ["page": .integer(Int64(page)), "query": query.isEmpty ? .null : .string(query)])["fetchSourceManga"]
            guard case .array(let list) = response["mangas"] else { throw HarborError(code: "manga-protocol") }
            values = list
        } else {
            if query.isEmpty { response = try await json("/api/v1/source/\(source)/\(latest ? "latest" : "popular")/\(page)") }
            else {
                var path = URLComponents(); path.path = "/api/v1/source/\(source)/search"; path.queryItems = [URLQueryItem(name: "searchTerm", value: query), URLQueryItem(name: "pageNum", value: String(page))]
                response = try await json(path.string!)
            }
            if case .array(let list) = response { values = list }
            else if case .array(let list) = response["mangaList"] { values = list }
            else { throw HarborError(code: "manga-protocol") }
        }
        return (values.compactMap { book($0, source: source) }, response["hasNextPage"].mangaBool)
    }
    func library() async throws -> [MangaBook] {
        if graphql == nil { _ = try await sources() }
        let values: [JSONValue]
        if graphql == true {
            let response = try await gql("query { mangas(condition: { inLibrary: true }) { nodes { id title author artist description sourceId } } }")
            guard case .array(let nodes) = response["mangas"]["nodes"] else { throw HarborError(code: "manga-protocol") }
            values = nodes
        } else {
            let response = try await json("/api/v1/library")
            if case .array(let nodes) = response { values = nodes }
            else if case .array(let nodes) = response["mangaList"] { values = nodes }
            else { throw HarborError(code: "manga-protocol") }
        }
        return values.compactMap { book($0, source: $0["sourceId"].mangaID ?? "") }
    }
    /// Desktop's gqlCategories and restCategories: server categories in server order.
    func categories() async throws -> [MangaCategory] {
        if graphql == nil { _ = try await sources() }
        if graphql == true {
            do {
                let response = try await gql("query { categories { nodes { id name order } } }")
                guard case .array(let nodes) = response["categories"]["nodes"] else { throw HarborError(code: "manga-protocol") }
                return MangaCategoryRules.categories(from: nodes)
            } catch {
                if Self.authorizationError(error) { throw error }
                try Task.checkCancellation()
            }
        }
        let response = try await json("/api/v1/category")
        guard case .array(let nodes) = response else { throw HarborError(code: "manga-protocol") }
        return MangaCategoryRules.categories(from: nodes)
    }
    /// Desktop's gqlCategoryManga and restCategoryManga: the complete saved list of one category.
    func categoryBooks(id: String) async throws -> [MangaBook] {
        guard Self.digits(id) else { throw HarborError(code: "manga-protocol") }
        if graphql == nil { _ = try await sources() }
        if graphql == true, let number = Int32(id) {
            do {
                let response = try await gql("query($id: Int!) { category(id: $id) { mangas { nodes { id title author artist description sourceId } } } }", variables: ["id": .integer(Int64(number))])
                guard case .array(let nodes) = response["category"]["mangas"]["nodes"] else { throw HarborError(code: "manga-protocol") }
                return nodes.compactMap { book($0, source: $0["sourceId"].mangaID ?? $0["source"]["id"].mangaID ?? "") }
            } catch {
                if Self.authorizationError(error) { throw error }
                try Task.checkCancellation()
            }
        }
        let response = try await json("/api/v1/category/\(id)")
        guard case .array(let nodes) = response else { throw HarborError(code: "manga-protocol") }
        return nodes.compactMap { book($0, source: $0["sourceId"].mangaID ?? $0["source"]["id"].mangaID ?? "") }
    }
    func setLibrary(_ book: MangaBook, enabled: Bool) async throws {
        let id = try remoteID(book)
        if graphql == nil { _ = try await sources() }
        if graphql == true {
            guard let number = Int64(id) else { throw HarborError(code: "manga-protocol") }
            let data = try await gql("mutation($id: Int!, $inLibrary: Boolean!) { updateManga(input: { id: $id, patch: { inLibrary: $inLibrary } }) { manga { id } } }", variables: ["id": .integer(number), "inLibrary": .bool(enabled)])
            guard data["updateManga"]["manga"]["id"].mangaID != nil else { throw HarborError(code: "manga-protocol") }
        } else { _ = try await bytes("/api/v1/manga/\(id)/library", method: enabled ? "GET" : "DELETE", limit: 1024 * 1024) }
    }
    func detail(_ input: MangaBook) async throws -> MangaBook {
        let id = try remoteID(input)
        if graphql == nil { _ = try await sources() }
        let value: JSONValue
        if graphql == true {
            let data = try await gql("query { manga(id: \(id)) { id title author artist description sourceId initialized } }")
            if data["manga"]["initialized"] == .bool(false) {
                let fetched = try? await gql("mutation { fetchMangaAndChapters(input: { id: \(id), fetchManga: true, fetchChapters: false }) { manga { id title author artist description sourceId } } }")["fetchMangaAndChapters"]["manga"]
                if let fetched { value = fetched }
                else {
                    // Older servers only have fetchManga.
                    try Task.checkCancellation()
                    value = try await gql("mutation { fetchManga(input: { id: \(id) }) { manga { id title author artist description sourceId } } }")["fetchManga"]["manga"]
                }
            } else { value = data["manga"] }
        } else { value = try await json("/api/v1/manga/\(id)/full") }
        guard let result = book(value, source: value["sourceId"].mangaID ?? input.sourceID ?? "") else { throw HarborError(code: "manga-protocol") }
        return result
    }
    func extensions() async throws -> [MangaExtension] {
        if graphql == nil { _ = try await sources() }
        let values: [JSONValue]
        if graphql == true { values = try await gql("query { extensions { nodes { pkgName name lang versionName isInstalled hasUpdate isObsolete isNsfw } } }")["extensions"]["nodes"].array }
        else { values = try await json("/api/v1/extension/list").array }
        return values.compactMap { value in
            guard let id = value["pkgName"].string else { return nil }
            return MangaExtension(id: id, name: value["name"].string ?? id, language: value["lang"].string ?? "", version: value["versionName"].string ?? "", installed: value[graphql == true ? "isInstalled" : "installed"].mangaBool, update: value["hasUpdate"].mangaBool, obsolete: value[graphql == true ? "isObsolete" : "obsolete"].mangaBool, adult: value["isNsfw"].mangaBool)
        }
    }
    func extensionRepositories() async throws -> [MangaExtensionRepository]? {
        if graphql == nil { _ = try await sources() }
        guard graphql == true else { return nil }
        do {
            let response = try await gql("query { extensionStores { nodes { name indexUrl } } }")
            guard case .array(let nodes) = response["extensionStores"]["nodes"] else { return nil }
            var seen = Set<String>()
            return nodes.compactMap { node in
                guard let url = node["indexUrl"].string, !url.isEmpty, seen.insert(url).inserted else { return nil }
                return MangaExtensionRepository(name: node["name"].string ?? url, indexURL: url)
            }
        } catch let error as HarborError where error.code == "manga-protocol" {
            return nil
        }
    }
    func addExtensionRepository(_ indexURL: String) async throws {
        if graphql == nil { _ = try await sources() }
        guard graphql == true else { throw HarborError(code: "manga-protocol") }
        let response = try await gql(
            "mutation($url: String!) { addExtensionStore(input: { indexUrl: $url }) { extensionStore { indexUrl } } }",
            variables: ["url": .string(indexURL)]
        )
        guard response["addExtensionStore"]["extensionStore"]["indexUrl"].string != nil else { throw HarborError(code: "manga-protocol") }
    }
    func removeExtensionRepository(_ repository: MangaExtensionRepository) async throws {
        if graphql == nil { _ = try await sources() }
        guard graphql == true else { throw HarborError(code: "manga-protocol") }
        let response = try await gql(
            "mutation($url: String!) { removeExtensionStore(input: { indexUrl: $url }) { clientMutationId } }",
            variables: ["url": .string(repository.indexURL)]
        )
        guard case .object = response["removeExtensionStore"] else { throw HarborError(code: "manga-protocol") }
    }
    func refreshExtensionIndex() async throws {
        let response = try await gql("mutation { fetchExtensions(input: {}) { clientMutationId } }")
        guard case .object = response["fetchExtensions"] else { throw HarborError(code: "manga-protocol") }
    }
    func changeExtension(_ entry: MangaExtension, action: String) async throws {
        guard ["install", "uninstall", "update"].contains(action), !entry.id.isEmpty, entry.id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }) else { throw HarborError(code: "manga-protocol") }
        if graphql == nil { _ = try await sources() }
        if graphql == true {
            let data = try await gql("mutation($id: String!) { updateExtension(input: { id: $id, patch: { \(action): true } }) { extension { pkgName isInstalled } } }", variables: ["id": .string(entry.id)])
            // An obsolete extension is gone once uninstalled, and the server then has nothing to describe.
            let payload = data["updateExtension"]
            guard case .object = payload, action == "uninstall" || payload["extension"]["pkgName"].string != nil else { throw HarborError(code: "manga-protocol") }
        } else { _ = try await bytes("/api/v1/extension/\(action)/\(entry.id)", limit: 1024 * 1024) }
    }
    /// The server's saved list, which it only updates for its library. `refresh` asks the source again.
    func chapters(_ book: MangaBook, refresh: Bool = false) async throws -> [MangaChapter] {
        let id = try remoteID(book)
        if graphql == nil { _ = try await sources() }
        let values: [JSONValue]
        if graphql == true {
            var cached: [JSONValue] = []
            if !refresh { cached = try await gql("query { chapters(condition: { mangaId: \(id) }) { nodes { id name chapterNumber scanlator pageCount isRead lastPageRead } } }")["chapters"]["nodes"].array }
            if !cached.isEmpty { values = cached }
            else {
                let response = try await gql("mutation { fetchChapters(input: { mangaId: \(id) }) { chapters { id name chapterNumber scanlator pageCount isRead lastPageRead } } }")
                guard case .array(let nodes) = response["fetchChapters"]["chapters"] else { throw HarborError(code: "manga-protocol") }
                values = nodes
            }
        } else {
            let response = try await json("/api/v1/manga/\(id)/chapters" + (refresh ? "?onlineFetch=true" : ""))
            guard case .array(let nodes) = response else { throw HarborError(code: "manga-protocol") }
            values = nodes
        }
        let useGraphQL = graphql == true
        return values.compactMap { value -> MangaChapter? in
            guard let key = value[useGraphQL ? "id" : "index"].mangaID else { return nil }
            let number = value["chapterNumber"].mangaNumber ?? 0
            let title = value["name"].string ?? "Capítulo \(number.formatted())"
            let scanlator = value["scanlator"].string ?? ""
            return MangaChapter(id: key, title: scanlator.isEmpty ? title : title + " · " + scanlator, number: number, pages: value["pageCount"].integer ?? 0, read: value[useGraphQL ? "isRead" : "read"].mangaBool, lastPage: value["lastPageRead"].integer ?? 0, graphql: useGraphQL)
        }.sorted { $0.number == $1.number ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : $0.number < $1.number }
    }
    func pages(_ book: MangaBook, chapter: MangaChapter) async throws -> [MangaPage] {
        let manga = try remoteID(book)
        guard Self.digits(chapter.id) else { throw HarborError(code: "manga-protocol") }
        if chapter.graphql {
            let data = try await gql("mutation { fetchChapterPages(input: { chapterId: \(chapter.id) }) { pages } }")
            guard case .array(let pages) = data["fetchChapterPages"]["pages"], !pages.isEmpty, pages.count <= 5_000 else { throw HarborError(code: "manga-pages") }
            return try pages.enumerated().map { index, value in
                guard let path = value.string else { throw HarborError(code: "manga-pages") }
                _ = try imageURL(path)
                return MangaPage(id: index, path: path)
            }
        }
        let data = try await json("/api/v1/manga/\(manga)/chapter/\(chapter.id)")
        guard let count = data["pageCount"].integer, (1...5_000).contains(count) else { throw HarborError(code: "manga-pages") }
        return (0..<count).map { MangaPage(id: $0, path: "/api/v1/manga/\(manga)/chapter/\(chapter.id)/page/\($0)") }
    }
    func progress(_ book: MangaBook, chapter: MangaChapter, page: Int, completed: Bool) async throws {
        let previous = progressTail, token = UUID(); progressGeneration = token
        let task = Task {
            _ = try? await previous?.value
            try await sendProgress(book, chapter: chapter, page: page, completed: completed)
        }
        progressTail = task
        defer { if progressGeneration == token { progressTail = nil } }
        try await task.value
    }
    private func sendProgress(_ book: MangaBook, chapter: MangaChapter, page: Int, completed: Bool) async throws {
        let id = try remoteID(book)
        guard Self.digits(chapter.id) else { throw HarborError(code: "manga-protocol") }
        // A GraphQL id is not a REST chapter index, so a refused update is not sent again over REST: it would mark another chapter.
        if chapter.graphql {
            guard let number = Int64(chapter.id) else { throw HarborError(code: "manga-protocol") }
            // Never send false: opening an earlier page must not unfinish a chapter.
            let patch = completed ? "isRead: true, lastPageRead: $last" : "lastPageRead: $last"
            let data = try await gql("mutation($id: Int!, $last: Int!) { updateChapter(input: { id: $id, patch: { \(patch) } }) { chapter { id } } }", variables: ["id": .integer(number), "last": .integer(Int64(max(0, page)))])
            guard data["updateChapter"]["chapter"]["id"].mangaID != nil else { throw HarborError(code: "manga-protocol") }
            return
        }
        let body = "lastPageRead=\(max(0, page))" + (completed ? "&read=true" : "")
        _ = try await bytes("/api/v1/manga/\(id)/chapter/\(chapter.id)", method: "PATCH", body: Data(body.utf8), contentType: "application/x-www-form-urlencoded", limit: 1024 * 1024)
    }
    func image(_ path: String) async throws -> Data {
        let url = try imageURL(path), key = url.absoluteString as NSString
        if let cached = images.object(forKey: key) { return cached as Data }
        var request = URLRequest(url: url, timeoutInterval: 40)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let own = URL(string: server.base).map { MangaServer.sameOrigin($0, url) } ?? false
        let limit = 32 * 1024 * 1024
        let data: Data
        if own { data = try await send(request, limit: limit) } else { data = try await receive(request, limit: limit) }
        images.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }
    private func imageURL(_ path: String) throws -> URL {
        guard let url = URL(string: path.hasPrefix("http") ? path : server.base + (path.hasPrefix("/") ? path : "/" + path)), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil else { throw HarborError(code: "manga-image-origin") }
        return url
    }
    private func remoteID(_ book: MangaBook) throws -> String {
        guard book.server == server.id, let id = book.remoteID, Self.digits(id) else { throw HarborError(code: "manga-connection") }
        return id
    }
    private func book(_ value: JSONValue, source: String) -> MangaBook? {
        guard let id = value["id"].mangaID, let title = value["title"].string else { return nil }
        return MangaBook(id: server.id + ":" + id, title: title, author: value["author"].string ?? value["artist"].string ?? "", description: value["description"].string ?? "", cover: "/api/v1/manga/\(id)/thumbnail", server: server.id, remoteID: id, sourceID: source)
    }
    private func gql(_ query: String, variables: [String: JSONValue] = [:]) async throws -> JSONValue {
        let data = try await bytes("/api/graphql", method: "POST", body: JSONEncoder().encode(JSONValue.object(["query": .string(query), "variables": .object(variables)])), limit: 8 * 1024 * 1024)
        let response = try JSONDecoder().decode(JSONValue.self, from: data)
        guard response["errors"].array.isEmpty, case .object = response["data"] else { throw HarborError(code: "manga-protocol") }
        return response["data"]
    }
    private func json(_ path: String) async throws -> JSONValue {
        let data = try await bytes(path, limit: 8 * 1024 * 1024)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
    private func bytes(_ path: String, method: String = "GET", body: Data? = nil, contentType: String = "application/json", limit: Int) async throws -> Data {
        var request = URLRequest(url: try server.url(path), timeoutInterval: 45)
        request.httpMethod = method; request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await send(request, limit: limit)
    }
    /// A request to the server with the person's sign-in. Suwayomi's "UI Login" refuses the password as it is and wants a token
    /// that lasts a few minutes, so one is asked for when a request is turned down, and the request is made again.
    private func send(_ request: URLRequest, limit: Int) async throws -> Data {
        // The server inside Harbor may still be starting.
        if server.isEmbedded { try await MangaLocalServer.shared.ready() }
        var request = request
        var signedIn = false, waitedForPort = false
        while true {
            let used = token
            request.setValue(used.map { "Bearer " + $0 } ?? server.authorization, forHTTPHeaderField: "Authorization")
            do {
                let data = try await receive(request, limit: limit)
                if request.url?.path.hasSuffix("/api/graphql") == true, Self.refused(data) { throw HarborError(code: "manga-authorization") }
                return data
            } catch let error as HarborError where error.code == "manga-port-closed" {
                // Nothing reached the server inside Harbor, so the same request can be made again.
                if waitedForPort { throw HarborError(code: "manga-network") }
                try await MangaLocalServer.shared.answer()
                waitedForPort = true
            } catch let error as HarborError where error.code == "manga-authorization" && !server.username.isEmpty {
                if signedIn { throw HarborError(code: "manga-login-mode") }
                // Another request may have signed in while this one was waiting.
                if token == used { try await signIn() }
                signedIn = true
            }
        }
    }
    private func signIn() async throws {
        var request = URLRequest(url: try server.url("/api/graphql"), timeoutInterval: 45)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(JSONValue.object([
            "query": .string("mutation($username: String!, $password: String!) { login(input: { username: $username, password: $password }) { accessToken } }"),
            "variables": .object(["username": .string(server.username), "password": .string(server.password)]),
        ]))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await receive(request, limit: 64 * 1024)
        let reply = try? JSONDecoder().decode(JSONValue.self, from: data)
        guard let issued = reply?["data"]["login"]["accessToken"].string, !issued.isEmpty else { throw HarborError(code: "manga-authorization") }
        token = issued
    }
    /// GraphQL turns a request down inside a successful reply. Such a reply is short, and the server adds its stack trace
    /// under the first line of the message.
    nonisolated private static func refused(_ data: Data) -> Bool {
        guard data.count < 64 * 1024, let reply = try? JSONDecoder().decode(JSONValue.self, from: data) else { return false }
        return reply["errors"].array.contains { $0["message"].string?.prefix { !$0.isNewline }.hasSuffix("Unauthorized") == true }
    }
    private func receive(_ request: URLRequest, limit: Int) async throws -> Data {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw HarborError(code: "manga-network") }
            if [401, 403].contains(response.statusCode) { throw HarborError(code: "manga-authorization") }
            guard (200..<300).contains(response.statusCode) else { throw HarborError(code: "manga-network") }
            guard response.expectedContentLength <= Int64(limit) else { throw HarborError(code: "manga-size") }
            var payload = Data()
            for try await byte in bytes { try Task.checkCancellation(); guard payload.count < limit else { throw HarborError(code: "manga-size") }; payload.append(byte) }
            return payload
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch let error as HarborError { throw error }
        catch let error as URLError where error.code == .cannotConnectToHost && server.isEmbedded { throw HarborError(code: "manga-port-closed") }
        catch { throw HarborError(code: "manga-network") }
    }
    nonisolated private static func digits(_ value: String) -> Bool { !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) } }
    nonisolated private static func authorizationError(_ error: Error) -> Bool { ["manga-authorization", "manga-login-mode"].contains((error as? HarborError)?.code ?? "") || error is CancellationError }
}

private extension JSONValue {
    var mangaID: String? {
        switch self {
        case .string(let value): !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) } ? value : nil
        case .integer(let value): value >= 0 ? String(value) : nil
        case .unsigned(let value): String(value)
        default: nil
        }
    }
    var mangaBool: Bool { if case .bool(let value) = self { return value }; return false }
    var mangaNumber: Double? {
        switch self {
        case .number(let value): value.isFinite ? value : nil
        case .integer(let value): Double(value)
        case .string(let value): Double(value).flatMap { $0.isFinite ? $0 : nil }
        default: nil
        }
    }
}
