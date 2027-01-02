import SwiftUI
import XCTest
@testable import Harbor

/// What the app sends to a Suwayomi server, against a stand-in that answers as the server does. No network.
final class SuwayomiClientTests: XCTestCase {
    private static let sources = #"{"data":{"sources":{"nodes":[{"id":"7","name":"Source","lang":"es","supportsLatest":true,"isNsfw":false}]}}}"#
    private static let refused = #"{"errors":[{"message":"Exception while fetching data (/sources) : Unauthorized\n\nsuwayomi.tachidesk.server.user.UnauthorizedException: Unauthorized\n\tat suwayomi.tachidesk.server.user.UserTypeKt.requireUser(UserType.kt:23)\n"}],"data":null}"#

    override func tearDown() {
        SuwayomiStub.handler = nil
        SuwayomiStub.seen = []
        super.tearDown()
    }

    private func server(username: String = "", password: String = "") throws -> MangaServer {
        try MangaServer.normalized("http://suwayomi.test:4567", username: username, password: password)
    }

    private func make(_ server: MangaServer, _ handler: @escaping (SuwayomiStub.Call) -> (Int, String)) -> SuwayomiClient {
        SuwayomiStub.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuwayomiStub.self]
        return SuwayomiClient(server: server, configuration: configuration)
    }

    func testExtensionsAreFilteredByStateAndLanguage() {
        func entry(_ id: String, _ language: String, installed: Bool = false, update: Bool = false, adult: Bool = false) -> MangaExtension {
            MangaExtension(id: id, name: id, language: language, version: "1", installed: installed, update: update, obsolete: false, adult: adult)
        }
        let entries = [entry("a", "en"), entry("b", "es-419"), entry("c", "all"), entry("d", "es", installed: true), entry("e", "es", installed: true, update: true), entry("f", "es", adult: true)]
        XCTAssertEqual(MangaExtensionFilter(language: "es").apply(entries).map(\.id), ["e", "d", "b", "c"])
        XCTAssertEqual(MangaExtensionFilter(state: .installed).apply(entries).map(\.id), ["e", "d"])
        XCTAssertEqual(MangaExtensionFilter(state: .notInstalled, language: "en").apply(entries).map(\.id), ["a", "c"])
        XCTAssertEqual(MangaExtensionFilter(state: .updates, adult: true).apply(entries).map(\.id), ["e"])
        XCTAssertEqual(MangaExtensionFilter(query: "F", adult: true).apply(entries).map(\.id), ["f"])
        XCTAssertEqual(MangaExtensionFilter.languages(entries).sorted(), ["all", "en", "es"])
        XCTAssertEqual(MangaExtensionFilter.name("es"), "Español")
        XCTAssertEqual(MangaExtensionFilter.name("all"), "Multilingüe")
    }
    func testOnlyTheServerInsideHarborIsTreatedAsItsOwn() throws {
        XCTAssertTrue(MangaLocalServer.server.isEmbedded)
        XCTAssertFalse(try server().isEmbedded)
        XCTAssertFalse(try MangaServer.normalized(MangaLocalServer.base, username: "", password: "").isEmbedded)
        // The test app does not carry the server: nothing about it is offered or started.
        XCTAssertFalse(MangaLocalServer.available)
        XCTAssertFalse(MangaLocalServer.chosen)
    }
    /// The box to add a repository only appears once its list has been asked for, so the screen must ask by itself.
    @MainActor
    func testTheRepositorySectionAsksForItsListOnItsOwn() async throws {
        let asked = expectation(description: "the repositories were asked for")
        asked.assertForOverFulfill = false
        let client = make(try server()) { call in
            guard call.body.contains("extensionStores") else { return (200, Self.sources) }
            asked.fulfill()
            return (200, #"{"data":{"extensionStores":{"nodes":[]}}}"#)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }, window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: List { MangaExtensionRepositoriesSection(client: client) {} })
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        await fulfillment(of: [asked], timeout: 10)
    }
    func testAnAddressWithoutSchemeIsHTTP() throws {
        let server = try MangaServer.normalized("192.168.1.20:4567", username: "", password: "")
        XCTAssertEqual(server.base, "http://192.168.1.20:4567")
    }

    func testSignsInWhenTheServerWantsItsOwnLogin() async throws {
        let client = make(try server(username: "ana", password: "secret")) { call in
            if call.body.contains("login(") {
                return call.authorization == nil ? (200, #"{"data":{"login":{"accessToken":"t1"}}}"#) : (400, "")
            }
            let signedIn = call.authorization == "Bearer t1"
            if call.path == "/api/graphql" { return (200, signedIn ? Self.sources : Self.refused) }
            return signedIn ? (200, "image") : (401, "")
        }
        let sources = try await client.sources()
        XCTAssertEqual(sources.map(\.id), ["7"])
        let image = try await client.image("/api/v1/manga/1/thumbnail")
        XCTAssertEqual(image, Data("image".utf8))
        XCTAssertEqual(SuwayomiStub.seen.count, 4)
    }

    func testAWrongPasswordIsNotReportedAsConnected() async throws {
        let client = make(try server(username: "ana", password: "wrong")) { call in
            if call.body.contains("aboutServer") { return (200, #"{"data":{"aboutServer":{"name":"Suwayomi-Server","version":"v2"}}}"#) }
            if call.body.contains("login(") { return (200, #"{"errors":[{"message":"Incorrect username or password."}],"data":null}"#) }
            return (200, Self.refused)
        }
        let probe = await client.probe()
        XCTAssertEqual(probe.failure, .auth)
    }

    func testASignInThatTakesNoTokenIsNamed() async throws {
        let client = make(try server(username: "ana", password: "secret")) { call in
            call.body.contains("login(") ? (200, #"{"data":{"login":{"accessToken":"t1"}}}"#) : (200, Self.refused)
        }
        do {
            _ = try await client.sources()
            XCTFail("Expected the sign-in to be refused")
        } catch {
            XCTAssertEqual((error as? HarborError)?.code, "manga-login-mode")
        }
    }

    func testRefusedProgressIsNotSentToAnotherChapter() async throws {
        let server = try server()
        let client = make(server) { _ in (200, #"{"errors":[{"message":"Failed"}],"data":null}"#) }
        let book = MangaBook(id: server.id + ":1", title: "Title", server: server.id, remoteID: "1")
        do {
            try await client.progress(book, chapter: MangaChapter(id: "55", title: "Chapter", graphql: true), page: 3, completed: true)
            XCTFail("Expected the update to fail")
        } catch {}
        XCTAssertEqual(SuwayomiStub.seen.map(\.method), ["POST"])
    }

    func testUninstallingAnObsoleteExtensionSucceeds() async throws {
        let client = make(try server()) { call in
            (200, call.body.contains("updateExtension") ? #"{"data":{"updateExtension":{"extension":null}}}"# : Self.sources)
        }
        let entry = MangaExtension(id: "org.example.source", name: "Old", language: "es", version: "1", installed: true, update: false, obsolete: true, adult: false)
        try await client.changeExtension(entry, action: "uninstall")
    }
}

private final class SuwayomiStub: URLProtocol {
    struct Call {
        let method: String
        let path: String
        let authorization: String?
        let body: String
    }

    // The tests run one at a time and each request is awaited.
    nonisolated(unsafe) static var handler: ((Call) -> (Int, String))?
    nonisolated(unsafe) static var seen: [Call] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
        }
        let call = Call(method: request.httpMethod ?? "GET", path: request.url?.path ?? "",
                        authorization: request.value(forHTTPHeaderField: "Authorization"), body: String(decoding: body, as: UTF8.self))
        Self.seen.append(call)
        let (status, text) = Self.handler?(call) ?? (404, "")
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
