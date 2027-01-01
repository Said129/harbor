import Foundation
import Observation

/// Desktop's `normalize_player_state` (`cast.rs`): the raw Roku or UPnP state as PLAYING, PAUSED, BUFFERING or IDLE.
enum CastPlayerState {
    static func normalize(_ raw: String) -> String {
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch upper {
        case "PLAY", "PLAYING": return "PLAYING"
        case "PAUSE", "PAUSED", "PAUSED_PLAYBACK", "PAUSED_RECORDING": return "PAUSED"
        case "BUFFER", "BUFFERING", "TRANSITIONING", "STARTUP": return "BUFFERING"
        case "STOP", "STOPPED", "IDLE", "NO_MEDIA_PRESENT": return "IDLE"
        default: return upper
        }
    }
}

/// Desktop's cast session (`use-cast-session.ts`) for Chromecast, Roku and DLNA renderers, and Just Player or Vimu on Android TV: the chosen target, polled state,
/// and the position to hand back to the local player when the cast stops.
@MainActor @Observable
final class CastController {
    enum Phase: Equatable {
        case idle
        case connecting
        case playing
        case paused
    }

    /// A message for the person. `steps` is Desktop's numbered fix list for the Roku errors.
    struct Failure: Equatable {
        let title: String
        let message: String
        let steps: [String]
    }

    private(set) var targets: [CastTarget] = []
    private(set) var scanning = false
    /// iOS is refusing the local network, so no scan can find anything until the person allows it in Settings.
    private(set) var localNetworkDenied = false
    private(set) var selected: CastTarget?
    private(set) var phase: Phase = .idle
    private(set) var positionSec: Double = 0
    private(set) var durationSec: Double?
    private(set) var failure: Failure?
    /// Where the local player should resume after a stop, in seconds; read it once with `takeResumePosition()`.
    private(set) var resumePositionSec: Double?
    /// The DLNA master volume shown in the sheet, 0 to 100. Roku has no volume call.
    var volume: Double = 50
    /// The app that Android TVs are sent to, remembered between casts.
    var tvPlayer: CastTVPlayer = .justPlayer {
        didSet { UserDefaults.standard.set(tvPlayer.rawValue, forKey: "harbor.cast.tvPlayer") }
    }
    /// Whether a film for Vimu is downloaded by this phone and passed on, which spares the TV the decryption.
    var relayThroughPhone = true {
        didSet { UserDefaults.standard.set(relayThroughPhone, forKey: "harbor.cast.relay") }
    }
    /// The film of the current cast is going through this phone.
    private(set) var relaying = false
    /// The app of the current Android TV cast: the chosen one, or the other when the TV only has that one.
    private(set) var activePlayer: CastTVPlayer = .justPlayer
    /// The subtitle sent to Just Player.
    private(set) var subtitle: PlaybackSource.Subtitle?

    @ObservationIgnored private let transport: CastTransport
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private var manualTargets: [CastTarget] = []
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var startTargetSec: Double = 0
    @ObservationIgnored private var seekConfirmed = true
    @ObservationIgnored private var lastPositionSec: Double = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var chromecast: CastChromecastSession?
    @ObservationIgnored private var adb: CastADBClient?
    /// What the Android TV was last given, so that a seek can launch it again at the new position.
    @ObservationIgnored private var tvMedia: (url: String, title: String?)?
    /// Serves the chosen subtitle to Just Player, or the film to Vimu, from this phone.
    @ObservationIgnored private var phoneServer: CastPhoneServer?
    /// Keeps Harbor running off screen while the film goes through it.
    @ObservationIgnored private let backgroundAudio = CastBackgroundAudio()
    /// The subtitle address Just Player was last given.
    @ObservationIgnored private var subtitleAddress: String?
    private let subtitleSession = UUID()

    init(transport: CastTransport = CastURLTransport(), pollInterval: Duration = .seconds(1)) {
        self.transport = transport
        self.pollInterval = pollInterval
        if let saved = UserDefaults.standard.string(forKey: "harbor.cast.tvPlayer").flatMap(CastTVPlayer.init(rawValue:)) { tvPlayer = saved }
        if let saved = UserDefaults.standard.object(forKey: "harbor.cast.relay") as? Bool { relayThroughPhone = saved }
    }

    /// Whether a renderer can fetch this source itself. The TV reads the URL, so a local file, a loopback host
    /// (for example a server on this device) or a source that needs request headers cannot be cast. Desktop handles
    /// those through its stream proxy, which iOS does not have. The cast button must be hidden when this is false.
    nonisolated static func canCast(url: String, headers: [String: String]?) -> Bool {
        guard headers?.isEmpty ?? true else { return false }
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let host = parsed.host?.lowercased(), !host.isEmpty else { return false }
        let loopback = host == "localhost" || host.hasSuffix(".localhost") || host == "::1"
            || host == "0.0.0.0" || host == "127.0.0.1" || host.hasPrefix("127.")
        return !loopback
    }

    // MARK: Discovery and manual entry

    func scan() async {
        guard !scanning else { return }
        scanning = true
        localNetworkDenied = false
        targets = manualTargets
        await discoverOnce()
        // The first search can run while iOS is still asking for local network access, so an empty one is repeated.
        if targets.isEmpty { await discoverOnce() }
        if targets.isEmpty { localNetworkDenied = await CastLocalNetwork.isDenied() }
        scanning = false
    }

    /// Each protocol adds its devices as soon as it finishes, so a slow one does not hide the others.
    private func discoverOnce() async {
        async let chromecasts: Void = discoverChromecasts()
        async let renderers: Void = discoverRenderers()
        async let rokus: Void = discoverRokus()
        async let televisions: Void = discoverAndroidTVs()
        _ = await (chromecasts, renderers, rokus, televisions)
    }

    private func discoverChromecasts() async { add(await CastChromecastDiscovery.discover()) }
    private func discoverRenderers() async { add(await CastDLNADiscovery.discover(transport: transport)) }
    private func discoverRokus() async { add(await CastDiscovery.discoverRokus(transport: transport)) }
    private func discoverAndroidTVs() async { add(await CastVimu.discover()) }
    private func add(_ found: [CastTarget]) { targets = Self.merged(targets, found) }

    /// A typed address: a Roku (bare host or port 8060), or a DLNA device-description URL. Desktop has no manual entry;
    /// iOS needs it because multicast discovery is unavailable.
    func addManual(_ text: String) async {
        failure = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let host = Self.debuggingHost(trimmed) {
            await addVimu(host: host)
        } else if let base = CastRoku.normalizedEcpBase(trimmed) {
            await addRoku(base: base)
        } else if !trimmed.isEmpty {
            await addDLNA(descriptionURL: trimmed.contains("://") ? trimmed : "http://" + trimmed)
        } else {
            failure = Self.noDeviceFailure
        }
    }

    /// A Roku answers ECP on 8060. If it does not, the host may still be a Samsung TV with a DLNA description on one of Desktop's fallback ports.
    private func addRoku(base: String) async {
        guard let host = URL(string: base)?.host else {
            failure = Self.noDeviceFailure
            return
        }
        if let target = await CastDiscovery.probeRoku(host: host, transport: transport) {
            remember(target)
            return
        }
        if let target = await CastDLNA.firstDescription(in: CastDLNA.samsungFallbackURLs(host: host), transport: transport) {
            remember(target)
            return
        }
        failure = Self.describe(CastProtocolError.rokuNotFound, deviceName: host)
    }

    /// The host of an address typed with the debugging port, such as `192.168.1.20:5555`.
    nonisolated static func debuggingHost(_ text: String) -> String? {
        guard let url = URL(string: text.contains("://") ? text : "http://" + text), url.port == Int(CastVimu.adbPort),
              url.path.isEmpty || url.path == "/", let host = url.host, !host.isEmpty else { return nil }
        return host
    }

    private func addVimu(host: String) async {
        if await CastVimu.openHosts([host], port: CastVimu.adbPort).isEmpty {
            failure = Self.noDeviceFailure
        } else {
            remember(CastVimu.target(host: host))
        }
    }

    private func addDLNA(descriptionURL: String) async {
        if let target = await CastDLNA.probeDescription(url: descriptionURL, transport: transport) {
            remember(target)
        } else {
            failure = Self.noDeviceFailure
        }
    }

    private func remember(_ target: CastTarget) {
        manualTargets.removeAll { $0.id == target.id }
        manualTargets.append(target)
        targets = Self.merged(targets, manualTargets)
    }

    private static func merged(_ first: [CastTarget], _ second: [CastTarget]) -> [CastTarget] {
        var seen = Set<String>()
        var controlURLs = Set<String>()
        let all = first + second
        // A TV reachable over ADB is offered only that way: its built-in DLNA receiver opens the maker's own player.
        let vimuHosts = Set(all.filter { $0.kind == .vimu }.map(\.host))
        return all.filter { target in
            if target.kind == .dlna, vimuHosts.contains(target.host) { return false }
            guard seen.insert(target.id).inserted else { return false }
            // One DLNA renderer can publish more than one description; its control URL identifies it.
            return target.endpoint.isEmpty || controlURLs.insert(target.endpoint).inserted
        }
    }

    // MARK: Session

    /// Desktop's `pickCastDevice`: launch or load the source, then poll the renderer. `startSeconds` is the resume point.
    /// A source that the renderer cannot fetch is refused before anything is sent.
    func cast(to target: CastTarget, source: PlaybackSource, title: String?, startSeconds: Double) async {
        guard Self.canCast(url: source.url, headers: source.headers) else {
            failure = Self.describe(CastProtocolError.unsupported, deviceName: target.name)
            return
        }
        stopPolling()
        // A new cast replaces the previous one, as Desktop's `replace_active_session` does.
        await releaseChromecast()
        releaseADB()
        generation += 1
        let current = generation
        selected = target
        subtitle = nil
        phase = .connecting
        failure = nil
        do {
            let link = try await transport.finalLink(of: source.url)
            guard current == generation else { return }
            switch target.kind {
            case .roku:
                try await launchRoku(target, mediaURL: link, title: title, startSeconds: startSeconds)
            case .dlna:
                try await loadDLNA(target, mediaURL: link, originalURL: source.url, title: title, startSeconds: startSeconds)
            case .chromecast:
                try await launchChromecast(target, mediaURL: link, originalURL: source.url, title: title, startSeconds: startSeconds)
            case .vimu:
                try await launchTV(target, mediaURL: link, title: title, startSeconds: startSeconds)
            }
        } catch {
            guard current == generation else { return }
            selected = nil
            phase = .idle
            failure = Self.describe(error, deviceName: target.name)
            return
        }
        guard current == generation else { return }
        phase = .playing
        startTargetSec = startSeconds
        seekConfirmed = startSeconds <= 1
        lastPositionSec = startSeconds
        positionSec = startSeconds
        startPolling()
    }

    func play() async {
        guard let target = selected else { return }
        do {
            switch target.kind {
            case .roku:
                _ = try await sendChecked(CastRoku.keypressRequest(base: target.endpoint, key: CastRoku.Key.play))
            case .dlna:
                try await perform(CastDLNA.playCall(controlURL: target.endpoint))
            case .chromecast:
                try await chromecastSession().play()
            case .vimu:
                try await adbShell(target, CastVimu.Key.play)
            }
        } catch {
            failure = Self.describe(error, deviceName: target.name)
            return
        }
        phase = .playing
    }

    /// Roku's pause is the same `Play` key as resume, a toggle, as in Desktop. The next poll corrects the phase.
    func pause() async {
        guard let target = selected else { return }
        do {
            switch target.kind {
            case .roku:
                _ = try await sendChecked(CastRoku.keypressRequest(base: target.endpoint, key: CastRoku.Key.play))
            case .dlna:
                try await perform(CastDLNA.pauseCall(controlURL: target.endpoint))
            case .chromecast:
                try await chromecastSession().pause()
            case .vimu:
                try await adbShell(target, CastVimu.Key.pause)
            }
        } catch {
            failure = Self.describe(error, deviceName: target.name)
            return
        }
        phase = .paused
    }

    func togglePlayback() async {
        if phase == .playing {
            await pause()
        } else if phase == .paused {
            await play()
        }
    }

    /// DLNA only. Roku has no absolute seek on Media Assistant, so Desktop's no-op is not ported as a control.
    func seek(to seconds: Double) async {
        guard let target = selected, target.kind != .roku else { return }
        do {
            if target.kind == .chromecast {
                try await chromecastSession().seek(to: seconds)
            } else if target.kind == .vimu {
                guard let media = tvMedia else { return }
                try await open(activePlayer, on: target, url: media.url, title: media.title, startSeconds: seconds)
                // The restart dropped the subtitle, so it is sent again once the film is open.
                if activePlayer == .justPlayer, let subtitleAddress {
                    try await adbShell(target, "sleep 3; " + CastJustPlayer.subtitleCommand(url: subtitleAddress, resume: true))
                }
            } else {
                try await perform(CastDLNA.seekCall(controlURL: target.endpoint, seconds: seconds))
            }
        } catch {
            failure = Self.describe(error, deviceName: target.name)
            return
        }
        lastPositionSec = seconds
        positionSec = seconds
        startTargetSec = seconds
        seekConfirmed = true
    }

    /// Just Player only: adds the chosen subtitle to the film on the TV. nil restarts the film without one.
    /// Choosing the same one again sends it again, for when the TV has lost it.
    func setSubtitle(_ value: PlaybackSource.Subtitle?) async {
        guard let target = selected, target.kind == .vimu, activePlayer == .justPlayer, value != nil || subtitle != nil else { return }
        let current = generation
        failure = nil
        do {
            var address: String?
            if let value {
                let published = try await publish(value)
                guard current == generation, selected?.id == target.id else { return }
                let reply = try await adbShell(target, CastJustPlayer.subtitleCommand(url: published, resume: phase != .paused))
                guard !reply.contains("Error") else { throw CastProtocolError.vimuRefused }
                address = published
            } else if let media = tvMedia {
                let paused = phase == .paused
                try await open(activePlayer, on: target, url: media.url, title: media.title, startSeconds: positionSec)
                // Just Player starts playing whatever it opens.
                if paused { try await adbShell(target, "sleep 3; " + CastVimu.Key.pause) }
            }
            guard current == generation else { return }
            subtitle = value
            subtitleAddress = address
        } catch {
            guard current == generation else { return }
            failure = Self.describe(error, deviceName: target.name)
        }
    }

    /// Fetches the subtitle, unpacked and in UTF-8, and returns where the TV can get it from this phone.
    private func publish(_ value: PlaybackSource.Subtitle) async throws -> String {
        do {
            guard let host = CastDiscovery.localIPv4() else { throw CastProtocolError.subtitleUnavailable }
            let file = try await SubtitleFileService.shared.download(value, session: subtitleSession)
            let data = try Data(contentsOf: file.url)
            await SubtitleFileService.shared.discard(file, session: subtitleSession)
            let server = phoneServer ?? CastPhoneServer()
            phoneServer = server
            let served = try await server.publish(data, language: SubtitleLanguages.normalize(value.lang ?? ""), ext: file.url.pathExtension)
            return "http://\(host):\(served.port)\(served.path)"
        } catch {
            throw CastProtocolError.subtitleUnavailable
        }
    }

    /// DLNA and Chromecast, on the speaker or TV. Desktop 0.9.132 has no volume control, so this is an iOS addition.
    func setVolume(_ percent: Double) async {
        guard let target = selected, target.kind == .chromecast || (target.kind == .dlna && target.volumeEndpoint != nil) else { return }
        volume = min(max(percent, 0), 100)
        do {
            if target.kind == .chromecast {
                try await chromecastSession().setVolume(volume / 100)
            } else if let url = target.volumeEndpoint {
                try await perform(CastDLNA.volumeCall(volumeControlURL: url, percent: Int(volume.rounded())))
            }
        } catch {
            failure = Self.describe(error, deviceName: target.name)
        }
    }

    /// Desktop's `stopCast`: the renderer stops, then the local player resumes from the last position.
    /// The view must also call this when the player closes while casting, as Desktop does on unmount.
    func stop() async {
        guard let target = selected else { return }
        stopPolling()
        do {
            switch target.kind {
            case .roku:
                _ = try await sendChecked(CastRoku.keypressRequest(base: target.endpoint, key: CastRoku.Key.home))
            case .dlna:
                try await perform(CastDLNA.stopCall(controlURL: target.endpoint))
            case .chromecast:
                await releaseChromecast()
            case .vimu:
                try await adbShell(target, activePlayer.stopCommand)
                releaseADB()
            }
        } catch {
            failure = Self.describe(error, deviceName: target.name)
            startPolling()
            return
        }
        if lastPositionSec > 1 {
            resumePositionSec = lastPositionSec
        }
        selected = nil
        phase = .idle
        positionSec = 0
        durationSec = nil
        seekConfirmed = true
    }

    /// The position to resume at, in seconds, cleared on read.
    func takeResumePosition() -> Double? {
        let value = resumePositionSec
        resumePositionSec = nil
        return value
    }

    /// One poll of the renderer's state and position (Desktop polls every second).
    func refresh() async {
        guard let target = selected else { return }
        let session = generation
        do {
            let state: String
            let position: Double
            var duration: Double?
            switch target.kind {
            case .roku:
                let body = try await sendChecked(CastRoku.mediaPlayerRequest(base: target.endpoint)).body
                let parsed = CastRoku.parseMediaPlayer(body)
                state = CastPlayerState.normalize(parsed.playerState)
                position = parsed.positionSec
                duration = parsed.durationSec
            case .chromecast:
                guard let entry = try await chromecastSession().mediaStatus() else { return }
                state = CastPlayerState.normalize(entry.playerState)
                position = entry.currentTime
                duration = entry.durationSec
            case .dlna:
                let positionBody = (try? await perform(CastDLNA.positionInfoCall(controlURL: target.endpoint))) ?? ""
                position = CastDLNA.parsePositionInfo(positionBody)
                duration = CastDLNA.parseTrackDuration(positionBody)
                let transportBody = try await perform(CastDLNA.transportInfoCall(controlURL: target.endpoint))
                state = CastPlayerState.normalize(CastDLNA.parseTransportState(transportBody))
            case .vimu:
                let report = try await adbShell(target, CastVimu.statusCommand)
                guard let status = CastVimu.parseStatus(report, appID: activePlayer.appID) else { return }
                state = status.state
                position = status.positionSec
            }
            guard session == generation, selected?.id == target.id else { return }
            switch state {
            case "PLAYING", "BUFFERING": phase = .playing
            case "PAUSED": phase = .paused
            default: break
            }
            if let duration {
                durationSec = duration
            }
            if !seekConfirmed {
                guard position >= startTargetSec - 5 else { return }
                seekConfirmed = true
            }
            if position > 0 {
                lastPositionSec = position
                positionSec = position
            }
        } catch {
            guard session == generation else { return }
            failure = Self.describe(error, deviceName: target.name)
        }
    }

    // MARK: Roku

    /// Desktop's `load` for Roku: find Media Assistant (by name, id, or an icon probe), then launch the source.
    private func launchRoku(_ target: CastTarget, mediaURL: String, title: String?, startSeconds: Double) async throws {
        let apps = CastRoku.parseApps(try await sendChecked(CastRoku.queryAppsRequest(base: target.endpoint)).body)
        var channel = CastRoku.mediaAssistantChannel(in: apps)
        if channel == nil, let probe = try? await send(CastRoku.iconProbeRequest(base: target.endpoint, channel: CastRoku.channelID)), (200..<300).contains(probe.status) {
            channel = CastRoku.channelID
        }
        guard let channel else { throw CastProtocolError.mediaAssistantMissing }
        let request = CastRoku.launchRequest(base: target.endpoint, channel: channel, url: mediaURL, title: title, contentType: nil, startSeconds: startSeconds)
        _ = try await sendChecked(request)
    }

    // MARK: DLNA

    private func loadDLNA(_ target: CastTarget, mediaURL: String, originalURL: String, title: String?, startSeconds: Double) async throws {
        let plan = CastDLNA.loadPlan(
            controlURL: target.endpoint,
            mediaURL: mediaURL,
            title: title,
            contentType: await mimeType(of: mediaURL, originalURL: originalURL, vendor: target.vendor),
            startSeconds: startSeconds,
            vendor: target.vendor
        )
        for call in plan {
            try await perform(call)
        }
    }

    /// The real type of the file, so the TV plays the original as it is: from the extension, or else asked of the server.
    /// nil leaves Desktop's vendor default.
    private func mimeType(of url: String, originalURL: String, vendor: DLNAVendor) async -> String? {
        // The link names the file more often than the address it redirects to.
        if let known = CastDLNA.mimeType(url: originalURL, vendor: vendor) ?? CastDLNA.mimeType(url: url, vendor: vendor) { return known }
        guard let request = CastNet.request(url, method: "HEAD", timeout: 4),
              let type = try? await transport.send(request).contentType?.lowercased(),
              type.hasPrefix("video/") else { return nil }
        return type
    }

    /// Sends one SOAP call and applies Desktop's ignore and retry rules. Returns the response body.
    @discardableResult
    private func perform(_ call: CastSOAPCall) async throws -> String {
        guard let request = call.request else { throw CastProtocolError.invalidURL }
        let first = await soapOutcome(request, call: call)
        if case .failure = first, let retry = call.retryAfterMilliseconds {
            await pause(milliseconds: retry)
            // Desktop retries a failed Seek once and ignores the second result.
            let second = await soapOutcome(request, call: call)
            if case .success(let reply) = second { return reply.body }
            return ""
        }
        switch first {
        case .success(let reply):
            await pause(milliseconds: call.pauseAfterMilliseconds)
            return reply.body
        case .failure(let error):
            if call.ignoresFailure {
                await pause(milliseconds: call.pauseAfterMilliseconds)
                return ""
            }
            throw error
        }
    }

    private func soapOutcome(_ request: URLRequest, call: CastSOAPCall) async -> Result<CastReply, CastProtocolError> {
        do {
            let reply = try await transport.send(request)
            guard (200..<300).contains(reply.status) else {
                return .failure(.soap(action: call.action, status: reply.status, upnpCode: CastDLNA.upnpErrorCode(reply.body)))
            }
            return .success(reply)
        } catch {
            return .failure(.transport)
        }
    }

    private func pause(milliseconds: Int) async {
        guard milliseconds > 0 else { return }
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    // MARK: Chromecast

    /// Ends the Chromecast session, if any. Desktop opens a new connection for each command, so a dead socket cannot carry
    /// STOP. The local hand-back must not depend on it, so the STOP error is ignored here and the session is closed anyway.
    private func releaseChromecast() async {
        let session = chromecast
        chromecast = nil
        try? await session?.stopReceiver()
        await session?.close()
    }

    /// Desktop's `cast_load` for `chromecast` (`cast.rs`), minus the HLS remux: connect, launch the default media receiver,
    /// then LOAD the source at the resume point.
    private func launchChromecast(_ target: CastTarget, mediaURL: String, originalURL: String, title: String?, startSeconds: Double) async throws {
        guard !CastChromecast.isUnsupportedContainer(url: originalURL),
              !CastChromecast.isUnsupportedContainer(url: mediaURL) else { throw CastProtocolError.unsupported }
        let session = try await openChromecast(host: target.host, port: target.port)
        do {
            try await session.launch(appID: CastChromecast.defaultMediaReceiverAppID)
            _ = try await session.load(
                url: mediaURL,
                contentType: CastChromecast.contentType(url: originalURL),
                title: title,
                poster: nil,
                startSeconds: startSeconds
            )
        } catch {
            await session.close()
            throw error
        }
        chromecast = session
        if let level = await session.currentVolume {
            volume = min(max(level * 100, 0), 100)
        }
    }

    /// Desktop retries a failed connect once after half a second.
    private func openChromecast(host: String, port: UInt16) async throws -> CastChromecastSession {
        do {
            return try await connectChromecast(host: host, port: port)
        } catch {
            await pause(milliseconds: 500)
            return try await connectChromecast(host: host, port: port)
        }
    }

    private func connectChromecast(host: String, port: UInt16) async throws -> CastChromecastSession {
        let stream = try await CastChromecastTLSStream.open(host: host, port: port)
        let session = CastChromecastSession(stream: stream)
        do {
            try await session.connect()
        } catch {
            await session.close()
            throw error
        }
        return session
    }

    private func chromecastSession() throws -> CastChromecastSession {
        guard let chromecast else { throw CastProtocolError.chromecastRejected("No Chromecast session") }
        return chromecast
    }

    // MARK: Android TV

    private func launchTV(_ target: CastTarget, mediaURL: String, title: String?, startSeconds: Double) async throws {
        var player: CastTVPlayer?
        for candidate in [tvPlayer] + CastTVPlayer.allCases.filter({ $0 != tvPlayer }) {
            if try await adbShell(target, candidate.installedCommand).contains("package:") {
                player = candidate
                break
            }
        }
        guard let player else { throw CastProtocolError.vimuMissing }
        var media = mediaURL
        if player == .vimu, relayThroughPhone, let address = await relayAddress(mediaURL) { media = address }
        try await open(player, on: target, url: media, title: title, startSeconds: startSeconds)
        activePlayer = player
        tvMedia = (media, title)
        relaying = media != mediaURL
        if relaying { backgroundAudio.start() }
    }

    /// Where this phone passes the film on, or nil when the TV has to fetch it itself.
    private func relayAddress(_ url: String) async -> String? {
        guard Self.canRelay(url), let source = URL(string: url), let host = CastDiscovery.localIPv4() else { return nil }
        let server = phoneServer ?? CastPhoneServer()
        phoneServer = server
        guard let served = try? await server.relay(source) else { return nil }
        return "http://\(host):\(served.port)\(served.path)"
    }

    /// Only an encrypted file is worth passing on, and a playlist would not find its parts at this phone's address.
    nonisolated static func canRelay(_ url: String) -> Bool {
        guard let parsed = URL(string: url), parsed.scheme?.lowercased() == "https" else { return false }
        return parsed.pathExtension.lowercased() != "m3u8"
    }

    private func open(_ player: CastTVPlayer, on target: CastTarget, url: String, title: String?, startSeconds: Double) async throws {
        let command = switch player {
        case .justPlayer: CastJustPlayer.launchCommand(url: url, title: title, startSeconds: startSeconds)
        case .vimu: CastVimu.launchCommand(url: url, title: title, startSeconds: startSeconds, restart: true)
        }
        let reply = try await adbShell(target, command)
        guard !reply.contains("Error") else { throw CastProtocolError.vimuRefused }
    }

    /// Runs one command on the TV, connecting first if needed. A connection that fails is dropped, so the next one is new.
    @discardableResult
    private func adbShell(_ target: CastTarget, _ command: String) async throws -> String {
        let client: CastADBClient
        if let adb {
            client = adb
        } else {
            let stream = try await CastADBTCPStream.open(host: target.host, port: target.port)
            let fresh = CastADBClient(stream: stream, key: try CastADBKey.loadOrCreate())
            do {
                try await fresh.connect()
            } catch {
                fresh.close()
                throw error
            }
            adb = fresh
            client = fresh
        }
        do {
            return try await client.shell(command, timeout: 20)
        } catch {
            client.close()
            if adb === client { adb = nil }
            throw error
        }
    }

    private func releaseADB() {
        adb?.close()
        adb = nil
        phoneServer?.stop()
        phoneServer = nil
        subtitleAddress = nil
        backgroundAudio.stop()
        relaying = false
    }

    // MARK: HTTP helpers

    private func send(_ request: URLRequest?) async throws -> CastReply {
        guard let request else { throw CastProtocolError.invalidURL }
        do {
            return try await transport.send(request)
        } catch {
            throw CastProtocolError.transport
        }
    }

    /// A request whose HTTP status must be 2xx, mapped to Desktop's Roku error codes.
    private func sendChecked(_ request: URLRequest?) async throws -> CastReply {
        let reply = try await send(request)
        guard (200..<300).contains(reply.status) else { throw CastRoku.error(forStatus: reply.status) }
        return reply
    }

    /// The poll holds the controller weakly and does not keep it alive across the sleep, so a closed player stops polling.
    private func startPolling() {
        stopPolling()
        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                if self == nil { return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: Copy

    private static var noDeviceFailure: Failure {
        Failure(
            title: "",
            message: DesktopInterfaceText.value("No Chromecast, DLNA, or Roku devices found. Make sure your TV is on, woken up, and on the same Wi-Fi."),
            steps: []
        )
    }

    /// Desktop's cast error copy (`use-cast-session.ts`, `buildActionableCastError`), with the generic fallback.
    static func describe(_ error: Error, deviceName: String) -> Failure {
        switch error as? CastProtocolError {
        case .linkRefused?:
            return Failure(title: "", message: DesktopInterfaceText.value("This link only works on the connection that asked for it. Open the title again and cast the new link."), steps: [])
        case .adbNotAuthorized?:
            return Failure(title: "", message: DesktopInterfaceText.value("The TV did not allow Harbor. Cast again, then accept the debugging prompt on the TV and tick Always allow."), steps: [])
        case .vimuMissing?:
            return Failure(title: "", message: DesktopInterfaceText.value("Install Just Player or Vimu Media Player on this TV, then cast again."), steps: [])
        case .subtitleUnavailable?:
            return Failure(title: "", message: DesktopInterfaceText.value("Could not send this subtitle to the TV. Try another one."), steps: [])
        case .rokuBlocked?:
            return Failure(
                title: DesktopInterfaceText.value("Enable Roku Network Access"),
                message: DesktopInterfaceText.value("Your Roku is set to block control requests from apps on your network, so Harbor can't reach it. This is a one-time setting on the Roku."),
                steps: [
                    DesktopInterfaceText.value("On your Roku remote, press Home."),
                    DesktopInterfaceText.value("Open Settings, then System, then Advanced system settings."),
                    DesktopInterfaceText.value("Select \"Control by mobile apps\" and set Network access to \"Default\"."),
                    DesktopInterfaceText.value("Come back to Harbor and try casting again."),
                ]
            )
        case .rokuNotFound?:
            return Failure(
                title: DesktopInterfaceText.value("Couldn't reach this Roku"),
                message: DesktopInterfaceText.value("Harbor found something at this address that looked like a Roku, but it didn't respond like one. The device may be offline or another product picked up the same broadcast."),
                steps: [
                    DesktopInterfaceText.value("Make sure the Roku is powered on and on the same Wi-Fi as your computer."),
                    DesktopInterfaceText.value("Close the cast menu and reopen it to rescan the network."),
                    DesktopInterfaceText.value("If multiple Rokus appear, pick the one matching your TV's name."),
                ]
            )
        case .mediaAssistantMissing?:
            return Failure(
                title: DesktopInterfaceText.value("Install Media Assistant"),
                message: DesktopInterfaceText.value("Roku changed its OS to block the built-in Media Player from accepting video from other apps. Media Assistant is a free channel built to take over that job. One-time install on your Roku and casting works."),
                steps: [
                    DesktopInterfaceText.value("On your Roku, open Streaming Channels from the home screen."),
                    DesktopInterfaceText.value("Search for \"Media Assistant\" (channel ID 782875, free)."),
                    DesktopInterfaceText.value("Install it."),
                    DesktopInterfaceText.value("Come back to Harbor and try casting again."),
                ]
            )
        default:
            if let message = CastChromecast.failureMessage(for: error) {
                return Failure(title: "", message: message, steps: [])
            }
            return Failure(
                title: "",
                message: DesktopInterfaceText.value("Could not cast to {deviceName}.", variables: ["deviceName": deviceName]),
                steps: []
            )
        }
    }
}
