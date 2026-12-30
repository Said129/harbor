import SwiftUI

/// The player's button for casting to a TV (Desktop's cast menu). AirPlay keeps its own route picker beside it.
/// The controller and the sheet belong to `PlayerView` through `PlayerCasting`: the controls hide themselves after a few
/// seconds, and anything they owned was closed with them.
struct CastButton: View {
    let controller: CastController
    let session: PlaybackSession
    let present: () -> Void

    private var castable: Bool { CastController.canCast(url: session.source.url, headers: session.source.headers) }
    private var casting: Bool { controller.selected != nil }

    var body: some View {
        Group {
            if castable || casting { castControl }
        }
    }

    private var castControl: some View {
        Button(action: present) {
            Image(systemName: casting ? "tv.fill" : "tv").frame(width: 44, height: 44)
                .foregroundStyle(casting ? HarborTheme.accent : Color.white)
        }
        .accessibilityLabel(DesktopInterfaceText.value("Cast to TV or speaker"))
        .accessibilityIdentifier("player-cast-renderer")
    }
}

/// The cast sheet and the hand-over between the TV and the local player, mounted on the player itself.
struct PlayerCasting: ViewModifier {
    let controller: CastController
    @Binding var presenting: Bool
    let state: PlayerState
    let session: PlaybackSession
    let title: String
    let dismissed: () -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $presenting, onDismiss: dismissed) {
                CastSheet(controller: controller, source: session.source, title: title, startSeconds: state.position, duration: state.duration,
                          subtitles: televisionSubtitles)
            }
            .onChange(of: controller.selected != nil) { _, isCasting in castingChanged(isCasting) }
            .onDisappear { Task { await controller.stop() } }
    }

    /// What the player has found for this title, plus what came with the source.
    private var televisionSubtitles: [PlaybackSource.Subtitle] {
        CastJustPlayer.choices((session.source.subtitles ?? []) + state.addonSubtitles,
                               preferred: SubtitleLanguages.preferredCodes(PlaybackPreferences.shared.options.subtitleLanguage))
    }

    /// While the TV plays, the local player stays paused; when the cast stops it resumes where the TV ended.
    private func castingChanged(_ isCasting: Bool) {
        if isCasting {
            if !state.paused { state.controller?.togglePause() }
            return
        }
        guard let seconds = controller.takeResumePosition() else { return }
        Task { _ = try? await state.controller?.seekForResume(seconds * 1_000) }
    }
}
