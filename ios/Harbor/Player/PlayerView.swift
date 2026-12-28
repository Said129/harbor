import SwiftUI
import UIKit

private struct PlayerSurface: UIViewControllerRepresentable {
    let source: PlaybackSource
    let subtitleRequest: SubtitleRequest?
    let startMs: Double
    let preservePosition: Bool
    let startPaused: Bool
    let state: PlayerState
    let playback: ProfilePlaybackRegistry
    let generation: UUID
    func makeCoordinator() -> ProfilePlaybackRegistry { playback }
    func makeUIViewController(context: Context) -> MPVController {
        let controller = MPVController(source: source, state: state, startMs: startMs, preservePosition: preservePosition,
                                       startPaused: startPaused, subtitleRequest: subtitleRequest, usesInlineSecondarySubtitleOverlay: true)
        playback.register(controller, generation: generation)
        return controller
    }
    func updateUIViewController(_ controller: MPVController, context: Context) {
        if generation != playback.generation { controller.close() }
    }
    static func dismantleUIViewController(_ controller: MPVController, coordinator: ProfilePlaybackRegistry) { coordinator.remove(controller); controller.close() }
}

private struct PlayerGlyph: View {
    let name: String
    var size: CGFloat = 24
    var body: some View {
        Image("player-" + name).resizable().scaledToFit().frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct PlayerSeekGlyph: View {
    let direction: String
    let seconds: Double
    private static let originalIntervals: Set<Double> = [1, 3, 5, 10, 15, 30, 60, 90]
    var body: some View {
        if Self.originalIntervals.contains(seconds) {
            PlayerGlyph(name: "seek-" + direction + "-" + String(Int(seconds)), size: 26)
        } else {
            PlayerGlyph(name: "seek-" + direction + "-custom", size: 26)
                .overlay {
                    Text(seconds.formatted(.number.precision(.fractionLength(0...1))))
                        .font(.system(size: 9, weight: .semibold)).monospacedDigit().offset(y: 3)
                        .accessibilityHidden(true)
                }
        }
    }
}

enum PlayerEpisodeSelection: Equatable {
    case panel, transport

    func playsImmediately(instantPlay: Bool) -> Bool {
        self == .transport || instantPlay
    }
}

struct PlayerView: View {
    let session: PlaybackSession
    let resume: ResumeStore
    let title: String
    var media: Media? = nil
    var library: LibraryModel? = nil
    var episodeOrder: EpisodeOrderProjection? = nil
    var episodePool: AnimeEpisodePool? = nil
    var loadingExtraEntries = Set<String>()
    var changeExtra: ((AnimeFranchiseExtra) -> Void)? = nil
    var toggleExtraWatched: ((AnimeFranchiseExtra) -> Void)? = nil
    var changeEpisode: ((Episode, Bool) -> Void)? = nil
    var changeSource: ((ResumeSnapshot?) -> Void)? = nil
    @State private var state = PlayerState()
    @State private var playbackGeneration = AppProfileContext.shared.playback.generation
    @State private var editingSeek = false
    @State private var progressError: String?
    @State private var lastSavedMs: Double = 0
    @State private var controlsVisible = true
    @State private var hideRevision = 0
    @State private var settingsPage: PlayerSettingsPage?
    @State private var showEpisodes = false
    @State private var pendingEpisode: Episode?
    @State private var episodeChanging = false
    @State private var sourceChanging = false
    @State private var retrying = false
    @State private var pendingSourceChange = false
    @State private var autoNextCancelled = false
    private let sleepTimer = SleepTimer.shared
    @State private var restartStartedAtMs: Double?
    @State private var adjacent: (previous: Episode?, next: Episode?) = (nil, nil)
    @State private var previousIdleTimer = false
    @State private var active = false
    @State private var resumeAcknowledged = false
    @State private var confirmingResume = false
    @State private var resumeError: String?
    @State private var skipSegments: [SkipSegment] = []
    @State private var chapterSkipSegments: [SkipSegment] = []
    @State private var dismissedSkips: Set<String> = []
    @State private var autoSkipped: Set<String> = []
    @State private var stillWatchingEpisode: Episode?
    @State private var screenLocked = false
    @State private var leaveConfirm = false
    @State private var offsetShown: Double?
    @State private var offsetTask: Task<Void, Never>?
    @State private var unlockVisible = false
    @State private var casting = CastController()
    @State private var showCasting = false
    @State private var unlockTask: Task<Void, Never>?
    @Bindable private var preferences = PlaybackPreferences.shared
    @AppStorage("mpvHwdec") private var hardwareDecoding = HardwareDecoding.auto
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    var body: some View {
        withLifecycle(AnyView(surface
            .foregroundStyle(.white)
            .onChange(of: state.subtitleSyncRevision) { _, _ in
                if state.subtitleSyncPhase == .analyzing { settingsPage = nil }
            }
            // A question that needs an answer, or switching the option off, ends the lock.
            .onChange(of: stillWatchingEpisode) { _, episode in if episode != nil, screenLocked { unlockScreen() } }
            .onChange(of: preferences.options.screenLock) { _, enabled in if !enabled, screenLocked { unlockScreen() } }
            // Desktop shows the new subtitle delay for 1.8 s whenever it is nudged.
            .onChange(of: state.subtitleDelay) { old, new in
                guard preferences.options.subOffsetIndicator, state.loaded, old != new else { return }
                offsetTask?.cancel(); offsetShown = new
                offsetTask = Task {
                    try? await Task.sleep(for: .milliseconds(SubtitleOffset.visibleMilliseconds))
                    if !Task.isCancelled { offsetShown = nil }
                }
            }
            .statusBarHidden(!controlsVisible)
            .persistentSystemOverlays(controlsVisible ? .visible : .hidden)
            .sheet(item: $settingsPage, onDismiss: {
                restartHideTimer()
                if pendingSourceChange { pendingSourceChange = false; requestSourceChange() }
            }) { page in
                NavigationStack {
                    Group {
                        if page == .audio || page == .subtitles { PlayerTrackPanel(page: page, state: state) }
                        else { PlayerSettingsView(page: page, state: state, changeSource: changeSource == nil ? nil : {
                            pendingSourceChange = true
                            settingsPage = nil
                        }, session: session, media: media) }
                    }
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Listo") { settingsPage = nil } } }
                }.tint(HarborTheme.accent).preferredColorScheme(.dark).presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showEpisodes, onDismiss: {
                restartHideTimer()
                if let episode = pendingEpisode {
                    pendingEpisode = nil
                    requestEpisode(episode, from: .panel)
                }
            }) { episodePanel }))
    }

    private var surface: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlayerSurface(source: session.source, subtitleRequest: session.subtitleRequest,
                          startMs: session.promptForResume ? 0 : session.startMs, preservePosition: session.preservePosition,
                          startPaused: session.promptForResume, state: state, playback: AppProfileContext.shared.playback,
                          generation: playbackGeneration).ignoresSafeArea().accessibilityHidden(true)
            SecondarySubtitleOverlay(state: state, options: preferences.options)
            // This sibling receives taps only on the video, so a transport
            // button or a slider never also toggles the entire interface.
            Color.clear.ignoresSafeArea().contentShape(Rectangle())
                .onTapGesture { StillWatching.shared.reset(); guard !resumePending else { return }; withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }; restartHideTimer() }
                .simultaneousGesture(MagnifyGesture().onEnded { value in
                    guard !resumePending, state.loaded, state.error == nil, scenePhase == .active else { return }
                    let scale = value.magnification
                    guard scale.isFinite else { return }
                    if scale < 0.9 {
                        preferences.options.fit = .original; preferences.options.zoom = 0
                    } else if scale > 1.1 {
                        preferences.options.fit = .fill; preferences.options.zoom = 0
                    } else { return }
                    restartHideTimer()
                })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Reproductor. \(controlsVisible ? "Ocultar" : "Mostrar") controles")
                .accessibilityValue(state.renderReady ? "Preparado" : "Iniciando")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { if !resumePending { controlsVisible.toggle(); restartHideTimer() } }
                .accessibilityIdentifier("player-surface")
            VStack(spacing: 12) {
                if state.buffering && state.loaded && !state.ended && state.error == nil { HarborLoader() }
                if state.ended && state.error == nil { Text("La reproducción ha terminado.").padding().background(.black.opacity(0.6)) }
                if let error = progressError ?? session.storageWarning { Text(error).font(.caption).padding().background(.black.opacity(0.8)) }
                if let issue = state.playbackIssue { Text(issue).font(.caption).padding().background(.black.opacity(0.8)) }
            }.padding().allowsHitTesting(false)
            if !state.loaded && !state.ended && state.error == nil { HarborPlaybackConnecting(media: media, cancelIdentifier: "player-close") { dismiss() } }
            if let error = state.error { failureNotice(error) }
            if !resumePending && controlsVisible && (state.loaded || state.error != nil) { controls.environment(\.layoutDirection, .leftToRight).transition(.opacity).simultaneousGesture(TapGesture().onEnded { StillWatching.shared.reset() }) }
            if let next = adjacent.next, showUpNext {
                VStack {
                    Spacer()
                    HStack {
                        Spacer(minLength: 0)
                        PlayerUpNextView(episode: next, remaining: max(0, state.duration - state.position), automatic: automaticAdvanceEnabled,
                            hideSpoiler: InterfacePreferences.shared.hideSpoilers && !InterfacePreferences.shared.spoilerSkipNext && library?.watchedEpisodes(episodePool?.source(for: next) ?? media ?? Media(id: session.target.id, type: "series", name: title)).contains(next.watchedKey) != true,
                            play: { requestEpisode(next) }, cancel: { autoNextCancelled = true })
                    }
                }.padding(.horizontal, 12).padding(.bottom, controlsVisible ? 160 : 24).transition(.opacity)
            }
            if resumePending && state.loaded && state.error == nil { resumePrompt }
            if let segment = activeSkip {
                VStack { Spacer(); HStack { PlayerSkipControl(segment: segment, skip: { PlayerSkipAction.perform(segment, state: state); restartHideTimer() }, dismiss: { dismissedSkips.insert(segment.id) }); Spacer(minLength: 0) } }
                    .padding(.horizontal, 16).padding(.bottom, (controlsVisible ? (verticalSizeClass == .compact ? 115.0 : 160) : 24) + (showUpNext && verticalSizeClass != .compact ? 140 : 0))
            }
            SubtitleSyncFeedback(state: state)
            // Desktop's default hotkeys for an iPad keyboard: Space, arrows, comma and period, M, Home, End, Esc.
            PlayerKeyboardShortcuts(state: state, enabled: active && !resumePending && state.loaded && state.error == nil && settingsPage == nil && !showEpisodes && stillWatchingEpisode == nil && !screenLocked && !leaveConfirm,
                                    seekBack: preferences.options.seekBackSeconds, seekForward: preferences.options.seekForwardSeconds,
                                    seekBackShort: preferences.options.seekBackShortSeconds, seekForwardShort: preferences.options.seekForwardShortSeconds,
                                    jump: { jump($0); restartHideTimer() },
                                    togglePause: { if state.ended { state.controller?.replay() } else { state.controller?.togglePause() }; restartHideTimer() },
                                    close: { requestClose() })
            if let episode = stillWatchingEpisode {
                StillWatchingPrompt(show: title, nextLabel: "\(DesktopInterfaceText.value("Episode")) \(episode.listedEpisode ?? 0)", keepWatching: {
                    StillWatching.shared.reset(); stillWatchingEpisode = nil; requestEpisode(episode)
                }, stop: {
                    StillWatching.shared.reset(); stillWatchingEpisode = nil; dismiss()
                }).transition(.opacity).zIndex(10)
            }
            if preferences.options.subOffsetIndicator {
                SubtitleOffsetIndicator(delay: offsetShown, position: SubtitleOffsetPosition.sanitized(preferences.options.subOffsetPosition),
                                        size: SubtitleOffsetSize.sanitized(preferences.options.subOffsetSize))
            }
            if preferences.options.showStats {
                VStack { HStack { PlayerStatsOverlay(state: state); Spacer(minLength: 0) }; Spacer() }
                    .padding(.horizontal, 16).padding(.top, 64)
            }
            if screenLocked { lockOverlay.zIndex(20) }
        }
    }

    /// Desktop's player screen lock: touches reach nothing but the unlock control, which shows for 2.2 seconds after any touch.
    private var lockOverlay: some View {
        ZStack {
            Color.black.opacity(0.001).ignoresSafeArea().contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { _ in wakeUnlockButton() })
                .accessibilityHidden(true)
            if unlockVisible || voiceOver {
                VStack {
                    Spacer()
                    Button { unlockScreen() } label: {
                        Label(DesktopInterfaceText.value("Unlock controls"), systemImage: "lock.open.fill").font(HarborTheme.font(14, weight: .semibold))
                            .padding(.horizontal, 18).frame(minHeight: 48).background(.black.opacity(0.7), in: .capsule)
                    }.accessibilityIdentifier("player-unlock")
                }.padding(.bottom, 36).transition(.opacity)
            }
        }
    }
    private func lockScreen() {
        guard preferences.options.screenLock else { return }
        screenLocked = true; controlsVisible = false; settingsPage = nil; showEpisodes = false
        wakeUnlockButton()
        UIAccessibility.post(notification: .announcement, argument: DesktopInterfaceText.value("Player controls locked"))
    }
    private func unlockScreen() {
        unlockTask?.cancel(); unlockVisible = false; screenLocked = false; controlsVisible = true
        restartHideTimer()
        UIAccessibility.post(notification: .announcement, argument: DesktopInterfaceText.value("Player controls unlocked"))
    }
    private func wakeUnlockButton() {
        unlockTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { unlockVisible = true }
        unlockTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            if !Task.isCancelled { withAnimation(.easeInOut(duration: 0.2)) { unlockVisible = false } }
        }
    }

    /// Desktop's auto-skip: the moment a switched-on segment starts, jump to its end, once.
    private func autoSkipIfWanted(at position: Double) {
        guard active, !resumePending, state.loaded, !state.ended, !state.restarting, state.error == nil, scenePhase == .active,
              preferences.options.autoSkipsAnySegment, library.map({ $0.owner == session.owner }) ?? true else { return }
        let segments = SkipSegment.merge([skipSegments, chapterSkipSegments], duration: state.duration)
        guard let segment = SkipSegment.autoSkipCandidate(at: position, in: segments, options: preferences.options, skipped: autoSkipped) else { return }
        autoSkipped.insert(segment.id)
        PlayerSkipAction.perform(segment, state: state)
    }
    private var resumePending: Bool { session.promptForResume && !resumeAcknowledged }
    private var activeSkip: SkipSegment? {
        guard active, preferences.options.showSkipIntro, !resumePending, state.loaded, !state.ended, !state.restarting, state.error == nil,
              !state.pictureInPictureActive, settingsPage == nil, !showEpisodes, !episodeChanging, !sourceChanging, !retrying, scenePhase == .active,
              library.map({ $0.owner == session.owner }) ?? true else { return nil }
        return SkipSegment.merge([skipSegments, chapterSkipSegments], duration: state.duration)
            .first { $0.active(at: state.position) && !dismissedSkips.contains($0.id) }
    }
    private var resumePrompt: some View {
        PlayerResumePrompt(title: title, resumeMs: session.startMs, duration: state.duration, busy: confirmingResume,
                           onResume: { acknowledgeResume(true) }, onStartOver: { acknowledgeResume(false) })
            .overlay(alignment: .topLeading) {
                Button { dismiss() } label: { PlayerGlyph(name: "back").frame(width: 44, height: 44).background(.black.opacity(0.5), in: .circle) }
                    .buttonStyle(.plain).padding(8).accessibilityLabel(DesktopInterfaceText.value("Back")).accessibilityIdentifier("player-close")
            }
            .overlay(alignment: .top) {
                if let resumeError { Text(resumeError).font(HarborTheme.font(13)).padding(12).background(.black.opacity(0.8), in: .rect(cornerRadius: 8)).padding(.horizontal, 60).padding(.top, 12) }
            }
    }
    private func acknowledgeResume(_ continuing: Bool) {
        guard resumePending, !confirmingResume, active, scenePhase == .active, state.loaded, state.error == nil,
              library.map({ $0.owner == session.owner }) ?? true, let controller = state.controller else { return }
        confirmingResume = true; resumeError = nil
        Task {
            defer { confirmingResume = false }
            do {
                let position = continuing ? session.startMs : 0
                let actualPosition = try await controller.seekForResume(position)
                guard active, scenePhase == .active, library.map({ $0.owner == session.owner }) ?? true else { return }
                if !continuing && session.progressEnabled {
                    do {
                        try await PlaybackProgressCommit.restart(session: session, resume: resume, timestampMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
                        lastSavedMs = 0; progressError = nil
                    } catch { progressError = safeMessage(error) }
                }
                guard active, scenePhase == .active, library.map({ $0.owner == session.owner }) ?? true else { return }
                restartStartedAtMs = actualPosition
                controller.set("pause", "no")
                resumeAcknowledged = true
                controlsVisible = true; restartHideTimer()
            } catch { if active { resumeError = safeMessage(error) } }
        }
    }

    private func failureNotice(_ message: String) -> some View {
        let layout = verticalSizeClass == .compact ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 10))
        return VStack(spacing: 14) {
            Text(message).multilineTextAlignment(.center).accessibilityIdentifier("player-error")
            layout {
                if state.controller?.canRestartPlayback == true {
                    Button(retrying || state.restarting ? "Reintentando…" : "Reintentar") { requestRetry() }
                        .frame(maxWidth: .infinity)
                        .disabled(retrying || state.restarting || sourceChanging || episodeChanging)
                        .accessibilityIdentifier("player-error-retry")
                }
                if changeSource != nil {
                    Button("Cambiar fuente") { requestSourceChange() }.frame(maxWidth: .infinity)
                        .disabled(retrying || state.restarting || sourceChanging || episodeChanging)
                        .accessibilityIdentifier("player-error-change-source")
                }
                Button("Cerrar") { dismiss() }.frame(maxWidth: .infinity).accessibilityIdentifier("player-error-close")
            }.font(.subheadline.weight(.semibold)).buttonStyle(.bordered)
        }.padding(20).frame(maxWidth: 420).background(.black.opacity(0.88), in: .rect(cornerRadius: 14)).padding()
    }

    @ViewBuilder private var episodePanel: some View {
        if let media {
            makeEpisodePanel(media).tint(HarborTheme.accent).preferredColorScheme(.dark)
        }
    }

    private var extraSelectionAction: ((AnimeFranchiseExtra) -> Void)? {
        guard changeExtra != nil else { return nil }
        return { extra in requestExtra(extra) }
    }

    private func makeEpisodePanel(_ media: Media) -> PlayerEpisodesView {
        PlayerEpisodesView(media: media, current: session.target, library: library, episodeOrder: episodeOrder, episodePool: episodePool,
            loadingExtraEntries: loadingExtraEntries, playExtra: extraSelectionAction, toggleExtraWatched: toggleExtraWatched,
            canRestart: canRestartEpisode, restart: { restartEpisode() }, close: { showEpisodes = false }, play: { episode in
                pendingEpisode = episode; showEpisodes = false
            })
    }

    private func skipIntroLayer<V: View>(_ content: V) -> some View {
        content
        .onChange(of: state.chapters) { _, chapters in chapterSkipSegments = SkipSegment.chapters(chapters, duration: state.duration) }
        .onChange(of: state.duration) { _, duration in chapterSkipSegments = SkipSegment.chapters(state.chapters, duration: duration) }
        .onChange(of: state.position) { _, position in autoSkipIfWanted(at: position) }
        // Desktop hides the Skip button on its own after a few seconds, so a wrong one does not stay all episode.
        .task(id: activeSkip?.id ?? "") {
            guard let id = activeSkip?.id, preferences.options.skipButtonHideSeconds > 0 else { return }
            try? await Task.sleep(for: .seconds(preferences.options.skipButtonHideSeconds))
            if !Task.isCancelled { dismissedSkips.insert(id) }
        }
        .task(id: "skip:\(state.mediaGeneration):\(state.loaded && state.duration > 0):\(preferences.options.showSkipIntro):\(preferences.options.autoSkipsAnySegment)") {
            skipSegments = []; dismissedSkips = []; autoSkipped = []
            guard preferences.options.showSkipIntro || preferences.options.autoSkipsAnySegment, state.loaded, state.duration > 0 else { return }
            let generation = state.mediaGeneration
            do {
                let segments = try await SkipIntroService.shared.segments(target: session.target, media: media, duration: state.duration, stream: session.adSkipStream)
                try Task.checkCancellation()
                guard generation == state.mediaGeneration, library.map({ $0.owner == session.owner }) ?? true else { return }
                skipSegments = segments
            } catch {}
        }
    }

    private func addonSubtitlesLayer<V: View>(_ content: V) -> some View {
        content.task(id: "\(state.mediaGeneration):\(state.loaded):\(state.addonSubtitlesRetry)") {
            guard state.loaded, let request = session.subtitleRequest, library.map({ $0.owner == session.owner }) ?? true else { return }
            state.canSearchAddonSubtitles = true
            state.addonSubtitlesLoading = true; state.addonSubtitlesMessage = nil
            let generation = state.mediaGeneration
            let retry = state.addonSubtitlesRetry
            defer { if generation == state.mediaGeneration, retry == state.addonSubtitlesRetry { state.addonSubtitlesLoading = false } }
            let settingsOwner = MetadataPreferences.shared.settingsOwner ?? "guest"
            let preferredLanguages = SubtitleLanguages.preferredCodes(preferences.options.subtitleLanguage)
            let addonDownload = SubtitleProviderDownload(owner: settingsOwner, provider: nil, requiresKey: false,
                season: request.season, episode: request.episode, release: nil, filename: request.filename)
            state.addonSubtitles = []
            let addonsEnabled = SubtitleProviderPreferences.addonsEnabled()
            async let optional = OptionalSubtitleProviders.search(request, owner: settingsOwner, addonsEnabled: addonsEnabled)
            let result: SubtitleAddonService.Result?
            if addonsEnabled {
                do {
                    result = try await SubtitleAddonService().search(request, source: session.source) { batch in
                        guard !Task.isCancelled, generation == state.mediaGeneration, retry == state.addonSubtitlesRetry,
                              settingsOwner == (MetadataPreferences.shared.settingsOwner ?? "guest"),
                              library.map({ $0.owner == session.owner }) ?? true else { return }
                        let prepared = batch.map { subtitle in
                            var prepared = subtitle
                            prepared.providerDownload = addonDownload
                            return prepared
                        }
                        state.addonSubtitles = SubtitleSearchRanking.mergeResults(state.addonSubtitles, prepared,
                                                                                  preferredLanguages: preferredLanguages)
                    }
                } catch is CancellationError { return }
                catch { result = nil }
            } else {
                result = SubtitleAddonService.Result()
            }
            let extra = await optional
            guard !Task.isCancelled, generation == state.mediaGeneration, retry == state.addonSubtitlesRetry,
                  settingsOwner == (MetadataPreferences.shared.settingsOwner ?? "guest"),
                  library.map({ $0.owner == session.owner }) ?? true else { return }
            if !extra.isEmpty {
                state.addonSubtitles = SubtitleSearchRanking.mergeResults(state.addonSubtitles, extra,
                                                                          preferredLanguages: preferredLanguages)
            }
            if let result {
                if result.providers == 0 && state.addonSubtitles.isEmpty { state.addonSubtitlesMessage = "No hay addons de subtítulos activados compatibles con este título." }
                else if result.failures > 0 { state.addonSubtitlesMessage = "Algunos addons no respondieron. Puedes reintentar la búsqueda." }
                else if state.addonSubtitles.isEmpty { state.addonSubtitlesMessage = "Tus addons no devolvieron subtítulos para este título." }
            } else if state.addonSubtitles.isEmpty {
                state.addonSubtitlesMessage = "No se pudieron buscar subtítulos. Puedes reintentarlo."
            }
        }
    }

    /// The trackers that report playback, kept in a function of their own so the lifecycle chain below stays quick to type-check.
    private func trackersLayer<V: View>(_ content: V) -> some View {
        content
            .modifier(SimklPlaybackTracking(state: state, session: session, media: media, library: library, resumePending: resumePending))
            .modifier(TraktPlaybackTracking(state: state, session: session, media: media, library: library, resumePending: resumePending))
            .modifier(AniListPlaybackSync(state: state, session: session, media: media, library: library, resumePending: resumePending))
            .modifier(MyAnimeListPlaybackSync(state: state, session: session, media: media, library: library, resumePending: resumePending))
            .modifier(LiveReconnectDriver(state: state, session: session))
            .modifier(TogetherPlayerSync(state: state, session: session, media: media))
            .modifier(ContentAdvisoryDriver(state: state, session: session, media: media))
            .modifier(StreamStallDriver(state: state, session: session))
            .modifier(XrayOverlayDriver(session: session, state: state, visible: controlsVisible && !resumePending))
            .modifier(AdReportDriver(session: session, media: media, state: state, visible: controlsVisible && !resumePending))
    }

    /// Reactions to playback state and settings, kept in a function of their own so the lifecycle chain stays quick to type-check.
    private func stateObserversLayer<V: View>(_ content: V) -> some View {
        content
        .onChange(of: state.paused) { _, paused in
            if paused { controlsVisible = true; saveCheckpoint(exiting: false) }
            restartHideTimer(); updateIdleTimer()
        }
        .onChange(of: state.loaded) { _, _ in restartHideTimer(); updateIdleTimer(); recordWatcher() }
        .onChange(of: state.buffering) { _, _ in restartHideTimer() }
        .onChange(of: state.choosingAudioRoute) { _, _ in controlsVisible = true; restartHideTimer() }
        .onChange(of: state.pictureInPictureChanging) { _, _ in controlsVisible = true; restartHideTimer() }
        .onChange(of: state.error) { _, error in if error != nil { controlsVisible = true }; restartHideTimer() }
        .onChange(of: preferences.options) { old, new in
            let previous = Dictionary(uniqueKeysWithValues: old.mpvOptions)
            for (name, value) in new.mpvOptions where previous[name] != value && name != "af" { state.controller?.set(name, value) }
            // An empty chain has to be sent to take the filters off, which a property diff would not do.
            if old.audioFilters != new.audioFilters { state.controller?.run(["af", "set", new.audioFilters]) }
            if old.secondarySubtitleLanguage != new.secondarySubtitleLanguage { state.controller?.applyPreferredSecondary(reset: true) }
            if !new.autoHideControls { controlsVisible = true }
            restartHideTimer(); updateIdleTimer()
        }
        .onChange(of: voiceOver) { _, enabled in if enabled { controlsVisible = true }; restartHideTimer() }
        .onChange(of: hardwareDecoding) { _, mode in state.controller?.set("hwdec", mode.mpvValue) }
    }

    // Each layer below is type-erased. The player stacks dozens of modifiers, and a single concrete type that deep makes the Swift runtime
    // recurse until the main thread's stack is exhausted when it builds the type's metadata (the crash on pressing play in build 93).
    private func withSkipIntro<V: View>(_ content: V) -> AnyView { AnyView(skipIntroLayer(content)) }
    private func withAddonSubtitles<V: View>(_ content: V) -> AnyView { AnyView(addonSubtitlesLayer(content)) }
    private func withTrackers<V: View>(_ content: V) -> AnyView { AnyView(trackersLayer(content)) }
    private func withStateObservers<V: View>(_ content: V) -> AnyView { AnyView(stateObserversLayer(content)) }

    private func withCasting<V: View>(_ content: V) -> AnyView {
        AnyView(content.modifier(PlayerCasting(controller: casting, presenting: $showCasting, state: state, session: session, title: session.media?.name ?? "", dismissed: { restartHideTimer() })))
    }

    private func withLifecycle<V: View>(_ content: V) -> some View {
        withCasting(withStateObservers(withTrackers(withAddonSubtitles(withSkipIntro(content.background { PlayerOrientationAnchor().allowsHitTesting(false) })))))
        .task(id: autoAdvanceReady) {
            guard autoAdvanceReady, let next = adjacent.next else { return }
            // Desktop's check-in: after several episodes in a row with no input, ask before the next one.
            if StillWatching.shared.gate(enabled: preferences.options.autoPlayNextEpisode && preferences.options.stillWatching, threshold: preferences.options.stillWatchingAfter) {
                stillWatchingEpisode = next; return
            }
            requestEpisode(next)
        }
        .task(id: hideRevision) {
            guard canAutoHide else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard canAutoHide else { return }
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) }
                catch { return }
                if state.loaded && !state.paused { await checkpoint(exiting: false) }
            }
        }
        .onChange(of: state.ended) { _, ended in
            if ended { controlsVisible = true; saveCheckpoint(exiting: false); if scenePhase != .active { autoNextCancelled = true } }
            // Desktop's sleep timer: an episode that finished by itself ends the night, or counts down.
            if ended, state.endedNaturally, sleepTimer.episodeEnded() { autoNextCancelled = true }
            updateIdleTimer()
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { saveCheckpoint(exiting: false) }; restartHideTimer(); updateIdleTimer() }
        .modifier(PlayerLeaveConfirmOverlay(presented: leaveConfirm, keep: keepWatching, leave: leavePlayer(remember:)))
        .onChange(of: library?.owner) { _, owner in if let owner, owner != session.owner { dismiss() } }
        .onChange(of: episodeNavigationIdentity) { _, _ in updateAdjacentEpisodes() }
        .onChange(of: AppProfileContext.shared.activationID) { _, _ in dismiss() }
        .onAppear {
            updateAdjacentEpisodes()
            previousIdleTimer = UIApplication.shared.isIdleTimerDisabled; active = true; updateIdleTimer()
            // A minutes timer pauses this video; "end of episode" set for an earlier video is dropped.
            sleepTimer.videoChanged()
            sleepTimer.onFire = { [state] in if !state.paused { state.controller?.togglePause() } }
        }
        .onDisappear { active = false; UIApplication.shared.isIdleTimerDisabled = previousIdleTimer; saveCheckpoint(exiting: true); sleepTimer.onFire = nil }
    }

    private var canAutoHide: Bool {
        !resumePending && controlsVisible && preferences.options.autoHideControls && state.loaded && !state.paused && !state.buffering && !state.ended && state.error == nil && !editingSeek && !state.choosingAudioRoute && !state.pictureInPictureChanging && settingsPage == nil && !showEpisodes && !showCasting && !episodeChanging && !sourceChanging && !retrying && !state.restarting && !voiceOver && scenePhase == .active
    }
    private var episodeNavigationIdentity: [String] { episodeOrder?.sections.flatMap(\.episodes).map(\.routingKey) ?? (media?.videos ?? []).map(\.routingKey) }
    private func updateAdjacentEpisodes() {
        adjacent = EpisodeSequence.adjacent(episodeOrder?.videos ?? media?.videos ?? [], current: session.target, presentation: episodeOrder,
                                            hidden: InterfacePreferences.shared.episodeHiding ? HiddenEpisodes.all() : [])
    }
    private var canChangeEpisode: Bool {
        let oneOff = media.map { $0.type == "movie" || AnimeOneOffPresentation.isOneOff($0) } ?? false
        return !oneOff && changeEpisode != nil && media?.episodic == true && !(episodeOrder?.videos ?? media?.videos ?? []).isEmpty && (library.map { $0.owner == session.owner } ?? true)
    }
    private func requestExtra(_ extra: AnimeFranchiseExtra) {
        guard active, !episodeChanging, !sourceChanging, !retrying, !state.restarting, scenePhase == .active,
              library.map({ $0.owner == session.owner }) ?? true, let changeExtra else { return }
        episodeChanging = true; saveCheckpoint(exiting: true); changeExtra(extra)
    }
    private var automaticAdvanceEnabled: Bool {
        !resumePending && preferences.options.autoPlayNextEpisode && !autoNextCancelled && EpisodeSequence.permitsAutomaticAdvance(duration: state.duration, startedAtMs: restartStartedAtMs ?? session.advanceStartedAtMs ?? session.startMs, ended: true, hasError: state.error != nil)
    }
    private var autoAdvanceReady: Bool {
        active && canChangeEpisode && adjacent.next != nil && automaticAdvanceEnabled && state.endedNaturally && !episodeChanging && !sourceChanging && !retrying && !state.restarting && !pendingSourceChange && pendingEpisode == nil && settingsPage == nil && !showEpisodes && scenePhase == .active
    }
    private var showUpNext: Bool {
        let remaining = state.duration - state.position
        let lead = EpisodeSequence.leadSeconds(setting: preferences.options.nextEpisodeLeadSeconds, duration: state.duration)
        return !resumePending && canChangeEpisode && !episodeChanging && !sourceChanging && !retrying && !state.restarting && !pendingSourceChange && !autoNextCancelled && state.loaded && state.error == nil && settingsPage == nil && !showEpisodes && scenePhase == .active && lead > 0 && remaining > 0.5 && remaining <= lead && !state.ended
    }
    private func requestEpisode(_ episode: Episode, from selection: PlayerEpisodeSelection = .transport) {
        guard active, canChangeEpisode, !episodeChanging, !sourceChanging, !retrying, !state.restarting, scenePhase == .active, let changeEpisode else { return }
        episodeChanging = true
        saveCheckpoint(exiting: true)
        changeEpisode(episode, selection.playsImmediately(instantPlay: StreamPreferences.shared.automatic))
    }
    private var canRestartEpisode: Bool {
        active && !episodeChanging && !sourceChanging && !retrying && !state.restarting && scenePhase == .active &&
            (library.map { $0.owner == session.owner } ?? true) && state.controller?.canRestartPlayback == true
    }
    private func restartEpisode() {
        guard canRestartEpisode, let controller = state.controller else { return }
        restartStartedAtMs = 0
        autoNextCancelled = false
        controller.retry(positionMs: 0, autoplay: true)
        controlsVisible = true
        restartHideTimer()
    }
    private func requestSourceChange() {
        guard active, !sourceChanging, !episodeChanging, !retrying, !state.restarting, scenePhase == .active, library.map({ $0.owner == session.owner }) ?? true, let changeSource else { return }
        sourceChanging = true
        let value = snapshot(exiting: true)
        state.controller?.set("pause", "yes")
        Task {
            // Save locally before dismissal. The existing disappearance
            // checkpoint synchronizes cloud progress without delaying the picker.
            if let value { await persist(value, syncCloud: false) }
            guard active, scenePhase == .active, library.map({ $0.owner == session.owner }) ?? true else { sourceChanging = false; return }
            changeSource(value)
        }
    }
    private func requestRetry() {
        guard active, !retrying, !state.restarting, !sourceChanging, !episodeChanging, scenePhase == .active, library.map({ $0.owner == session.owner }) ?? true else { return }
        guard let controller = state.controller, controller.canRestartPlayback else { return }
        let value = snapshot(exiting: true)
        let position = value?.positionMs ?? session.startMs
        guard position.isFinite, position >= 0 else { return }
        retrying = true
        Task {
            defer { retrying = false }
            if let value { await persist(value, syncCloud: false) }
            guard active, scenePhase == .active, library.map({ $0.owner == session.owner }) ?? true else { return }
            controller.retry(positionMs: resumePending ? 0 : position, autoplay: !resumePending)
            controlsVisible = true; restartHideTimer()
        }
    }
    private func restartHideTimer() { hideRevision += 1 }
    private func updateIdleTimer() {
        guard active else { return }
        UIApplication.shared.isIdleTimerDisabled = previousIdleTimer || (preferences.options.keepScreenAwake && state.loaded && !state.paused && !state.ended && scenePhase == .active)
    }

    private var controls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: { PlayerGlyph(name: "back").frame(width: 44, height: 44) }
                    .accessibilityLabel("Cerrar reproductor").accessibilityIdentifier("player-close")
                PlayerTitleLines(state: state, title: title, media: media, target: session.target).frame(maxWidth: .infinity, alignment: .leading)
                if canChangeEpisode {
                    Button { showEpisodes = true; restartHideTimer() } label: { Image("nav-shows").resizable().scaledToFit().frame(width: 24, height: 24).frame(width: 44, height: 44) }
                        .accessibilityLabel("Temporadas y episodios").accessibilityIdentifier("player-episodes")
                }
                if preferences.options.screenLock {
                    Button { lockScreen() } label: { Image(systemName: "lock").frame(width: 44, height: 44) }
                        .accessibilityLabel(DesktopInterfaceText.value("Player screen lock")).accessibilityIdentifier("player-lock")
                }
                Button { settingsPage = .options } label: { Image("nav-settings").frame(width: 44, height: 44) }
                    .accessibilityLabel("Opciones del reproductor").accessibilityIdentifier("player-options")
            }.padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.7))
            Spacer()
            VStack(spacing: 4) {
                if canChangeEpisode {
                    HStack {
                        Button { if let previous = adjacent.previous { requestEpisode(previous) } } label: {
                            HStack(spacing: 6) { PlayerGlyph(name: "prev-episode", size: 17); Text("Anterior") }
                        }.frame(minHeight: 44).disabled(adjacent.previous == nil || episodeChanging).accessibilityIdentifier("player-previous-episode")
                        Spacer()
                        if let coordinates = EpisodePresentation.coordinates(in: media, target: session.target, presentation: episodeOrder) {
                            Text(coordinates.caption).foregroundStyle(.secondary).accessibilityIdentifier("player-episode-caption")
                        }
                        Spacer()
                        Button { if let next = adjacent.next { requestEpisode(next) } } label: {
                            HStack(spacing: 6) { Text("Siguiente"); PlayerGlyph(name: "next-episode", size: 17) }
                        }.frame(minHeight: 44).disabled(adjacent.next == nil || episodeChanging).accessibilityIdentifier("player-next-episode")
                    }.font(.caption)
                }
                HStack(spacing: 10) {
                    Text(time(state.position)).monospacedDigit().accessibilityLabel("Tiempo reproducido").accessibilityIdentifier("player-position")
                    HarborSeekBar(position: state.position, duration: state.duration, cacheEnd: state.cacheEnd,
                        enabled: state.loaded && !retrying && !state.restarting && !sourceChanging && !episodeChanging,
                        editing: { editingSeek = $0; restartHideTimer() },
                        seek: { state.controller?.run(["seek", String($0), "absolute+exact"]); restartHideTimer() })
                    Text(time(state.duration)).monospacedDigit()
                }.font(HarborTheme.font(12, weight: .medium))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { transportControls; trackControls }
                    VStack(spacing: 4) { transportControls; trackControls }
                }
            }.padding(.horizontal).padding(.bottom, 8).background(.black.opacity(0.7))
        }
    }
    private var transportControls: some View {
        HStack(spacing: 8) {
            Button { state.controller?.set("mute", state.muted ? "no" : "yes") } label: { PlayerGlyph(name: state.muted ? "volume--mute" : "volume").frame(width: 44, height: 44) }.accessibilityLabel(state.muted ? "Activar sonido" : "Silenciar")
            Spacer(minLength: 0)
            Button { jump(-preferences.options.seekBackSeconds) } label: { PlayerSeekGlyph(direction: "back", seconds: preferences.options.seekBackSeconds).frame(width: 44, height: 44).contentShape(Rectangle()) }.accessibilityLabel("Retroceder \(Int(preferences.options.seekBackSeconds)) segundos").accessibilityIdentifier("player-seek-back")
            Button {
                if state.ended { state.controller?.replay() }
                else { state.controller?.togglePause() }
                restartHideTimer()
            } label: { PlayerGlyph(name: state.ended ? "seek-back-custom" : state.paused ? "play-pause--paused" : "play-pause--playing", size: 28).frame(width: 44, height: 44).contentShape(Rectangle()) }
                .disabled(retrying || state.restarting || sourceChanging || episodeChanging)
                .accessibilityLabel(state.ended ? "Repetir" : state.paused ? "Reproducir" : "Pausar").accessibilityIdentifier("player-pause")
            Button { jump(preferences.options.seekForwardSeconds) } label: { PlayerSeekGlyph(direction: "forward", seconds: preferences.options.seekForwardSeconds).frame(width: 44, height: 44).contentShape(Rectangle()) }.accessibilityLabel("Avanzar \(Int(preferences.options.seekForwardSeconds)) segundos").accessibilityIdentifier("player-seek-forward")
            Spacer(minLength: 0)
        }.font(.caption)
    }
    private var trackControls: some View {
        HStack(spacing: 10) {
            if changeSource != nil {
                Button { requestSourceChange() } label: { PlayerGlyph(name: "pick-another", size: 22).frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .disabled(sourceChanging || episodeChanging || retrying || state.restarting)
                    .accessibilityLabel(DesktopInterfaceText.value("Switch stream")).accessibilityIdentifier("player-change-source")
            }
            Button { settingsPage = .audio } label: { PlayerGlyph(name: "audio").frame(width: 44, height: 44) }.accessibilityLabel("Audio").accessibilityIdentifier("player-audio")
            Button { settingsPage = .subtitles } label: { PlayerGlyph(name: "subtitle").frame(width: 44, height: 44) }.accessibilityLabel("Subtítulos").accessibilityIdentifier("player-subtitles")
            Button { settingsPage = .video } label: { PlayerGlyph(name: "aspect").frame(width: 44, height: 44) }.accessibilityLabel(DesktopInterfaceText.value("Picture")).accessibilityIdentifier("player-picture")
            Button { settingsPage = .playback } label: {
                VStack(spacing: 1) {
                    PlayerGlyph(name: "speed", size: 19)
                    // Desktop shows the sleep countdown (or what it waits for) in place of the speed.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(sleepTimer.badge(at: context.date) ?? "\(state.speed.formatted())×").font(.system(size: 9)).monospacedDigit()
                    }
                }
            }.accessibilityLabel("Velocidad").accessibilityValue(sleepTimer.badge() ?? "\(state.speed.formatted())×").frame(minWidth: 44, minHeight: 44)
            AudioRoutePicker(state: state)
            CastButton(controller: casting, session: session) { showCasting = true }
            if state.pictureInPictureSupported {
                Button { state.controller?.togglePictureInPicture(); restartHideTimer() } label: {
                    PlayerGlyph(name: "pip", size: 22).frame(width: 44, height: 44)
                }
                .disabled(state.pictureInPictureChanging || state.subtitleChanging || retrying || state.restarting || sourceChanging || episodeChanging || !state.loaded || state.ended || !state.tracks.contains(where: { $0.type == "video" && $0.selected }))
                .accessibilityLabel(DesktopInterfaceText.value(state.pictureInPictureActive ? "Exit Picture in Picture" : "Picture in Picture"))
                .accessibilityIdentifier("player-pip")
            }
        }
    }
    /// Desktop's `requestPlayerClose`: Esc leaves at once, or asks first while "Ask before leaving" is on.
    private func requestClose() {
        if leaveConfirm { leaveConfirm = false; return }
        if preferences.options.confirmLeave { leaveConfirm = true } else { dismiss() }
    }

    private func keepWatching() { leaveConfirm = false }

    private func leavePlayer(remember: Bool) {
        if remember { preferences.options.confirmLeave = false }
        leaveConfirm = false
        dismiss()
    }

    private func jump(_ seconds: Double) {
        guard !retrying, !state.restarting, !sourceChanging, !episodeChanging, state.loaded else { return }
        state.controller?.seekRelative(seconds); restartHideTimer()
    }

    @MainActor private func snapshot(exiting: Bool) -> ResumeSnapshot? {
        guard !resumePending, !confirmingResume, session.progressEnabled, state.hasPosition, state.position.isFinite, state.duration.isFinite else { return nil }
        return ResumeSnapshot(positionMs: state.position * 1000, durationMs: state.duration * 1000, timestampMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000)), exiting: exiting)
    }

    @MainActor private func recordWatcher() {
        let context = AppProfileContext.shared
        guard state.loaded, library != nil, let media, context.ready,
              playbackGeneration == context.playback.generation,
              let binding = context.binding, let active = context.profiles.active else { return }
        let watches = ProfilePreferences.forOwner(binding.identityOwner).cloud.watchedBy
        do {
            let now = Date().timeIntervalSince1970 * 1_000
            try watches.record(mediaID: session.target.id, profileID: active.id, at: now)
            if media.id != session.target.id { try watches.record(mediaID: media.id, profileID: active.id, at: now) }
        } catch { Diagnostics.shared.recordFailure(error) }
    }

    @MainActor private func saveCheckpoint(exiting: Bool) {
        guard let value = snapshot(exiting: exiting) else { return }
        Task { await persist(value) }
    }

    @MainActor private func checkpoint(exiting: Bool) async {
        guard let value = snapshot(exiting: exiting), abs(value.positionMs - lastSavedMs) >= 1500 else { return }
        await persist(value)
    }

    @MainActor private func persist(_ value: ResumeSnapshot, syncCloud: Bool = true) async {
        do {
            if try await PlaybackProgressCommit.save(value, session: session, resume: resume, media: media, library: library) {
                lastSavedMs = value.positionMs
                progressError = nil
                Diagnostics.shared.record(.progressSaved)
            }
        } catch {
            progressError = safeMessage(error)
            Diagnostics.shared.recordFailure(error)
        }
        if syncCloud, let media, let library { await library.saveProgress(media, target: session.target, snapshot: value, owner: session.owner) }
    }
    private func time(_ value: Double) -> String { HarborSeekBar.time(value) }
}
