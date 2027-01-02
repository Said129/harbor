import Network
import XCTest
@testable import Harbor

/// Sending to Vimu over ADB, the redirect resolution before a cast, and the person's own Trakt app. No network.
final class CastVimuTests: XCTestCase {
    /// Hands out the device's bytes in order and keeps what was sent.
    private final class ScriptedStream: CastADBStream, @unchecked Sendable {
        private let lock = NSLock()
        private var incoming: Data
        private var packets: [Data] = []

        init(_ replies: [CastADBPacket]) { incoming = replies.reduce(into: Data()) { $0.append($1.encoded) } }
        var sent: [Data] { lock.withLock { packets } }
        func send(_ data: Data) async throws { lock.withLock { packets.append(data) } }
        func receive(count: Int, timeout: TimeInterval) async throws -> Data {
            try lock.withLock {
                guard incoming.count >= count else { throw CastProtocolError.transport }
                let head = Data(incoming.prefix(count))
                incoming = Data(incoming.dropFirst(count))
                return head
            }
        }
        func close() {}
    }

    func testADBPublicKeyMatchesAndroidTools() throws {
        // A throwaway key: the modulus from openssl and the line `adb pubkey` printed for it.
        let hex = [
            "bbc9208072505202e6f4093da200c82a89d9507edff82b296b791b670995364adf686e14196322a679148ceb4bfa0c54",
            "457a65ba9e113b9e99c09489e2bf67511e7d7681f9a7666c5ae64df2e5226b6bc8734f31fa80f3469e9c15fe93eb6c5e",
            "62d13830a880f8cdf83397885d522c34537e332b605d4a41289bcb4fae58d56b9fbd51daefe25fa0deb2efbf74c65fb2",
            "df8c6ccc274fcfff109d5c219caeec21f4f9fb3ef4935d304d9315053271080dc6895cfcb7ef446cc6ac9020f180c8eb",
            "3a959a23aa385dc770a9a0bf2ffa39aac3b82de8d7b81acccd46cb8802b46cc47c570580183423093048d09fc2998d9c",
            "d50c966e8d59c0d7e01623cc760751bd"
        ].joined()
        let expected = [
            "QAAAAGuOooq9UQd2zCMW4NfAWY1ulgzVnI2Zwp/QSDAJIzQYgAVXfMRstAKIy0bNzBq41+gtuMOqOfovv6CpcMddOKojmpU6",
            "68iA8SCQrMZsRO+3/FyJxg0IcTIFFZNNMF2T9D77+fQh7K6cIVydEP/PTyfMbIzfsl/GdL/vst6gX+Lv2lG9n2vVWK5Py5so",
            "QUpdYCszflM0LFJdiJcz+M34gKgwONFiXmzrk/4VnJ5G84D6MU9zyGtrIuXyTeZabGan+YF2fR5RZ7/iiZTAmZ47EZ66ZXpF",
            "VAz6S+uMFHmmImMZFG5o30o2lQlnG3lrKSv4335Q2YkqyACiPQn05gJSUHKAIMm7hia//BkXA7pBTPQYWLEDbR31QElnRIk5",
            "T9mdByrC+CAmvVMERzmmNGieOHff9oU0Ul1yv49gZ1UYamgVcosZ0fan73YTCS/R9XtM/XzwYVu3/+U8mwEeykcDTAGftxyz",
            "+K+TkN1qq91MkG6FN7ySugK54ylZhkiYybcb7Pfoc/2RQPgQU1mNdxHPyVIZg7qlP5HG05D+w+SKp9ARgSdcMTnrA2rZAS+S",
            "Xuiik9FOpXCKBusCswxgg9sPmY8mi+jDoVe86rRK6Suf0ghNqbeJ/EqwNjza+hHs41s7Wfi3caftX/FUUxhpcO8LTbHHX5PN",
            "gb01wmmDVRbofjvgn7o5KgEAAQA="
        ].joined()
        let digits = Array(hex)
        let modulus = stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) }
        XCTAssertEqual(modulus.count, 256)
        XCTAssertEqual(CastADBKey.androidPublicKey(modulus: modulus, exponent: 65_537).base64EncodedString(), expected)
    }

    func testADBClientSignsInAndRunsACommand() async throws {
        let stream = ScriptedStream([
            CastADBPacket(command: CastADBPacket.auth, arg0: 1, arg1: 0, payload: Data(repeating: 7, count: 20)),
            CastADBPacket(command: CastADBPacket.connect, arg0: 0x0100_0000, arg1: 4096, payload: Data("device::".utf8)),
            CastADBPacket(command: CastADBPacket.okay, arg0: 9, arg1: 1),
            CastADBPacket(command: CastADBPacket.write, arg0: 9, arg1: 1, payload: Data("package:/data/app/vimu.apk".utf8)),
            CastADBPacket(command: CastADBPacket.close, arg0: 9, arg1: 1)
        ])
        let client = CastADBClient(stream: stream, key: try CastADBKey.create(permanent: false))
        try await client.connect()
        let output = try await client.shell(CastTVPlayer.vimu.installedCommand)
        XCTAssertEqual(output, "package:/data/app/vimu.apk")
        let commands = try stream.sent.map { try CastADBPacket.header(Data($0.prefix(CastADBPacket.headerLength))).packet.command }
        XCTAssertEqual(commands, [CastADBPacket.connect, CastADBPacket.auth, CastADBPacket.open, CastADBPacket.okay, CastADBPacket.close])
        XCTAssertEqual(stream.sent[1].count, CastADBPacket.headerLength + 256)
    }

    func testLaunchCommandQuotesTheLinkAndTitle() {
        let command = CastVimu.launchCommand(url: "http://host/a.mkv?x=1&y=$(reboot)", title: "Ocean's Eleven", startSeconds: 90, restart: true)
        XCTAssertEqual(command, "am start -S -n net.gtvbox.videoplayer/.PlayerActivity -a android.intent.action.VIEW "
            + "-d 'http://host/a.mkv?x=1&y=$(reboot)' -t 'video/*' --ez forceresume false "
            + "--es forcename 'Ocean'\\''s Eleven' --ei startfrom 90000")
    }

    func testStatusComesFromVimuAndMovesForwardWhilePlaying() {
        let output = """
        100.00 50.00
          PlayerActivity other.app/PlayerActivity (userId=0)
            package=other.app
            active=true
            state=PlaybackState {state=2, position=5, buffered position=0, speed=1.0, updated=1}
          PlayerActivity net.gtvbox.videoplayer/PlayerActivity (userId=0)
            package=net.gtvbox.videoplayer
            active=true
            state=PlaybackState {state=3, position=27000, buffered position=0, speed=1.0, updated=90000, actions=3963}
        """
        XCTAssertEqual(CastVimu.parseStatus(output), CastVimu.Status(state: "PLAYING", positionSec: 37))
        XCTAssertNil(CastVimu.parseStatus("100.00 50.00\nSessions Stack - have 0 sessions:"))
    }

    func testJustPlayerLaunchCommandStartsAtThePosition() {
        let command = CastJustPlayer.launchCommand(url: "https://cdn.invalid/film?a=1&b=2", title: "Ocean's Eleven", startSeconds: 0)
        XCTAssertEqual(command, "am start -S -n com.brouken.player/.PlayerActivity -a android.intent.action.VIEW "
            + "-d 'https://cdn.invalid/film?a=1&b=2' --ei position 0 --es title 'Ocean'\\''s Eleven'")
    }

    func testJustPlayerSubtitleIsAddedWithCaptionsPutBackAfterwards() {
        let command = CastJustPlayer.subtitleCommand(url: "https://subs.invalid/file/57133", resume: false)
        let expected = [
            "was=$(settings get secure accessibility_captioning_enabled); ",
            "settings put secure accessibility_captioning_enabled 1; ",
            "am start -n com.brouken.player/.PlayerActivity -a android.intent.action.VIEW ",
            "-d 'https://subs.invalid/file/57133' -t 'application/x-subrip'; sleep 4; ",
            "case $was in 1) ;; null) settings delete secure accessibility_captioning_enabled ;; ",
            "*) settings put secure accessibility_captioning_enabled \"$was\" ;; esac; input keyevent 127"
        ].joined()
        XCTAssertEqual(command, expected)
        XCTAssertTrue(CastJustPlayer.subtitleCommand(url: "https://subs.invalid/a.vtt", resume: true).hasSuffix("; input keyevent 126"))
        XCTAssertEqual(CastJustPlayer.mimeType("https://subs.invalid/a.vtt?x=1"), "text/vtt")
    }

    func testOnlySubtitlesHarborCanFetchAreOffered() {
        func subtitle(_ url: String, _ lang: String) -> PlaybackSource.Subtitle { .init(url: url, lang: lang, id: nil) }
        let offered = CastJustPlayer.choices([
            subtitle("https://subs.invalid/en.srt", "eng"),
            subtitle("file:///tmp/local.srt", "spa"),
            subtitle("https://subs.invalid/es.srt", "spa"),
            subtitle("https://subs.invalid/es.srt", "spa")
        ], preferred: ["es"])
        XCTAssertEqual(offered.map(\.url), ["https://subs.invalid/es.srt", "https://subs.invalid/en.srt"])
    }

    func testSubtitleServerServesTheFileUnderItsName() async throws {
        let server = CastPhoneServer()
        defer { server.stop() }
        let body = Data("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nHola\n".utf8)
        let served = try await server.publish(body, language: "es", ext: "vtt")
        XCTAssertEqual(served.path, "/1/harbor.es.vtt")
        let base = "http://127.0.0.1:\(served.port)"
        let (data, response) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: base + served.path)))
        XCTAssertEqual(data, body)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "text/vtt; charset=utf-8")
        let (_, missing) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: base + "/2/harbor.es.vtt")))
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)
    }

    func testOnlyEncryptedFilesGoThroughThePhone() {
        XCTAssertTrue(CastController.canRelay("https://cdn.example/dl/Film.mkv?token=1"))
        XCTAssertFalse(CastController.canRelay("http://cdn.example/Film.mkv"))
        XCTAssertFalse(CastController.canRelay("https://cdn.example/live/index.m3u8"))
    }

    func testRelayAsksForThePartTheTVWants() throws {
        let source = try XCTUnwrap(URL(string: "https://cdn.example/Film.mkv"))
        let request = Data("GET /secret/Film.mkv HTTP/1.1\r\nHost: phone\r\nRange: bytes=500-\r\n\r\n".utf8)
        let upstream = try XCTUnwrap(CastPhoneServer.upstreamRequest(for: request, prefix: "/secret/", source: source))
        XCTAssertEqual(upstream.url, source)
        XCTAssertEqual(upstream.httpMethod, "GET")
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "Range"), "bytes=500-")
        XCTAssertNil(CastPhoneServer.upstreamRequest(for: request, prefix: "/other/", source: source))

        let reply = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: 206, httpVersion: nil,
                                                  headerFields: ["Content-Length": "10", "Content-Range": "bytes 500-509/510"]))
        XCTAssertEqual(String(decoding: CastPhoneServer.relayHeader(reply), as: UTF8.self),
                       "HTTP/1.1 206 Partial Content\r\nContent-Length: 10\r\nContent-Range: bytes 500-509/510\r\nConnection: close\r\n\r\n")
    }

    /// One phone server stands in for the film's server, and a second one passes its file on.
    func testRelayPassesTheWholeFileOn() async throws {
        let origin = CastPhoneServer()
        let phone = CastPhoneServer()
        defer { origin.stop(); phone.stop() }
        let body = Data((0..<20_000_000).map { UInt8(truncatingIfNeeded: $0) })
        let file = try await origin.publish(body, language: "es", ext: "srt")
        let served = try await phone.relay(try XCTUnwrap(URL(string: "http://127.0.0.1:\(file.port)\(file.path)")))
        XCTAssertTrue(served.path.hasSuffix("/harbor.es.srt"))
        let (data, response) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: "http://127.0.0.1:\(served.port)\(served.path)")))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, body)
    }

    func testRelayGoesOnWhenTheServerHangsUp() async throws {
        let body = Data((0..<4_000_000).map { UInt8(truncatingIfNeeded: $0 % 251) })
        let origin = try NWListener(using: .tcp, on: .any)
        // Sends half the file and hangs up; asked for a part, it sends that part.
        origin.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self).lowercased()
                var reply: Data
                if let range = request.range(of: "range: bytes="),
                   let start = Int(request[range.upperBound...].prefix { $0.isNumber }) {
                    reply = Data(("HTTP/1.1 206 Partial Content\r\nContent-Length: \(body.count - start)\r\n"
                        + "Content-Range: bytes \(start)-\(body.count - 1)/\(body.count)\r\nConnection: close\r\n\r\n").utf8)
                    reply.append(body.dropFirst(start))
                } else {
                    reply = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                    reply.append(body.prefix(body.count / 2))
                }
                connection.send(content: reply, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            origin.stateUpdateHandler = { [weak origin] state in
                if case .ready = state, let port = origin?.port { continuation.resume(returning: port.rawValue) }
                if case .failed(let error) = state { continuation.resume(throwing: error) }
            }
            origin.start(queue: .global())
        }
        let phone = CastPhoneServer()
        defer { phone.stop(); origin.cancel() }
        let served = try await phone.relay(try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/film.mkv")))
        let (data, _) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: "http://127.0.0.1:\(served.port)\(served.path)")))
        XCTAssertEqual(data, body)
    }

    func testStatusCanBeReadForJustPlayer() {
        let output = """
        100.00 50.00
          Media3 com.brouken.player/ (userId=0)
            package=com.brouken.player
            active=true
            state=PlaybackState {state=2, position=61000, buffered position=70000, speed=1.0, updated=1}
        """
        XCTAssertEqual(CastVimu.parseStatus(output, appID: CastJustPlayer.appID), CastVimu.Status(state: "PAUSED", positionSec: 61))
        XCTAssertNil(CastVimu.parseStatus(output))
    }

    func testDebuggingPortAddressesAreAndroidTVs() {
        XCTAssertEqual(CastController.debuggingHost("192.168.1.20:5555"), "192.168.1.20")
        XCTAssertNil(CastController.debuggingHost("192.168.1.20"))
        XCTAssertNil(CastController.debuggingHost("http://192.168.1.20:16109/"))
    }

    func testStreamLinkIsFollowedToTheFile() async throws {
        let link = try await CastStreamLink.resolve("https://addon.invalid/playback/abc") { url in
            url.host == "addon.invalid" ? .init(status: 307, location: "https://cdn.invalid/film") : .init(status: 206, location: nil)
        }
        XCTAssertEqual(link, "https://cdn.invalid/film")
    }

    func testStreamLinkOfAnotherConnectionIsRefused() async {
        do {
            _ = try await CastStreamLink.resolve("https://addon.invalid/playback/abc") { _ in
                .init(status: 302, location: "https://slate.elfhosted.com/ip.mp4")
            }
            XCTFail("The warning video must not be sent to the TV")
        } catch {
            XCTAssertEqual(error as? CastProtocolError, .linkRefused)
        }
    }

    func testOwnTraktAppSignsInDirectlyWithTrakt() throws {
        let app = try XCTUnwrap(TraktCredentials(clientID: " own-id ", clientSecret: "own-secret"))
        let poll = try TraktEndpoint.poll("owned-device").request(app: app)
        XCTAssertEqual(poll.url?.absoluteString, "https://api.trakt.tv/oauth/device/token")
        let body = try JSONDecoder().decode(JSONValue.self, from: XCTUnwrap(poll.httpBody))
        XCTAssertEqual(body["client_id"].string, "own-id")
        XCTAssertEqual(body["client_secret"].string, "own-secret")
        XCTAssertEqual(poll.value(forHTTPHeaderField: "trakt-api-key"), "own-id")
        XCTAssertNil(TraktCredentials(clientID: "has space", clientSecret: "x"))
    }
}
