import SwiftUI
import UIKit

/// Desktop's cast menu (`cast-menu.tsx`) and cast session bar (`cast-session-bar.tsx`) for Chromecast, Roku and DLNA renderers, and Android TV.
/// AirPlay is not here; it already has its own route picker in the player.
struct CastSheet: View {
    let controller: CastController
    /// The source the renderer will fetch. The player only shows this sheet when `CastController.canCast` is true.
    let source: PlaybackSource
    let title: String
    /// The local player's position in seconds, where the cast starts.
    let startSeconds: Double
    /// The local player's duration in seconds, used for the seek range until the renderer reports its own.
    let duration: Double
    /// The subtitles that can be sent to Just Player.
    let subtitles: [PlaybackSource.Subtitle]
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""

    var body: some View {
        NavigationStack {
            List {
                if controller.selected != nil {
                    CastSessionSection(controller: controller, duration: duration, subtitles: subtitles)
                }
                CastTargetsSection(controller: controller, source: source, title: title, startSeconds: startSeconds)
                CastAddressSection(controller: controller, address: $address)
                if let failure = controller.failure {
                    CastFailureSection(failure: failure)
                }
            }
            .navigationTitle(DesktopInterfaceText.value("Cast to TV or speaker"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(DesktopInterfaceText.value("Close")) { dismiss() }
                }
            }
            .task {
                if controller.targets.isEmpty { await controller.scan() }
            }
        }
        .tint(HarborTheme.accent)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}

private struct CastTargetsSection: View {
    let controller: CastController
    let source: PlaybackSource
    let title: String
    let startSeconds: Double
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section {
            if controller.scanning {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(DesktopInterfaceText.value("Scanning your network…"))
                }
            } else if controller.localNetworkDenied {
                Text(DesktopInterfaceText.value("Harbor is not allowed to use your local network. Allow it in Settings, then scan again."))
                    .foregroundStyle(.secondary)
                Button(DesktopInterfaceText.value("Open Settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } else if controller.targets.isEmpty {
                Text(DesktopInterfaceText.value("No Chromecast, DLNA, or Roku devices found. Make sure your TV is on, woken up, and on the same Wi-Fi."))
                    .foregroundStyle(.secondary)
            }
            ForEach(controller.targets) { target in
                Button {
                    Task { await controller.cast(to: target, source: source, title: title, startSeconds: startSeconds) }
                } label: {
                    CastTargetRow(target: target, tvPlayer: controller.tvPlayer)
                }
                .accessibilityIdentifier("cast-target-" + target.kind.rawValue)
            }
            Button(DesktopInterfaceText.value(controller.targets.isEmpty ? "Scan again" : "Rescan")) {
                Task { await controller.scan() }
            }
            .disabled(controller.scanning)
            if controller.targets.contains(where: { $0.kind == .vimu }) {
                Picker(DesktopInterfaceText.value("Player on the TV"), selection: Bindable(controller).tvPlayer) {
                    ForEach(CastTVPlayer.allCases) { player in
                        Text(player.label).tag(player)
                    }
                }
                .accessibilityIdentifier("cast-tv-player")
                if controller.tvPlayer == .vimu {
                    Toggle(DesktopInterfaceText.value("Pass the film through this phone"), isOn: Bindable(controller).relayThroughPhone)
                        .accessibilityIdentifier("cast-relay")
                }
            }
        }
    }
}

private struct CastTargetRow: View {
    let target: CastTarget
    let tvPlayer: CastTVPlayer

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "tv")
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(target.name)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var detail: String {
        // One TV can appear under two protocols, which play different files, so the protocol is named.
        let name: String
        switch target.kind {
        case .chromecast: name = "Chromecast"
        case .dlna: name = "DLNA"
        case .roku: name = "Roku"
        case .vimu: name = tvPlayer.label
        }
        let model = target.model ?? ""
        return name + " · " + (model.isEmpty ? target.host : model)
    }
}

/// Manual entry for a device the search missed: a Roku address on port 8060, or a DLNA device-description URL.
private struct CastAddressSection: View {
    let controller: CastController
    @Binding var address: String

    var body: some View {
        Section {
            TextField(DesktopInterfaceText.value("Host or address"), text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .accessibilityIdentifier("cast-address-field")
            Button(DesktopInterfaceText.value("Add")) {
                let value = address
                address = ""
                Task { await controller.addManual(value) }
            }
            .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}

private struct CastSessionSection: View {
    let controller: CastController
    let duration: Double
    let subtitles: [PlaybackSource.Subtitle]
    @State private var seekDraft: Double = 0
    @State private var editingSeek = false

    var body: some View {
        Section {
            if let target = controller.selected {
                Text(sessionLabel(target)).font(.headline)
                transportRow
                if controller.relaying {
                    Text(DesktopInterfaceText.value("The film goes through this phone. Leave it on this Wi-Fi with Harbor open, and press Stop when you finish."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if target.kind == .vimu, controller.phase == .connecting {
                    Text(DesktopInterfaceText.value("If your TV asks to allow debugging, accept it and tick Always allow."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if target.kind != .roku {
                    seekRow
                }
                if target.kind == .vimu, controller.phase != .connecting {
                    subtitleRow
                }
                // An Android TV's volume is left to its remote.
                if target.kind == .chromecast || target.kind == .dlna {
                    volumeRow
                }
            }
        }
        .onChange(of: controller.positionSec) { _, value in
            if !editingSeek { seekDraft = value }
        }
    }

    @ViewBuilder private var subtitleRow: some View {
        if controller.activePlayer == .justPlayer {
            NavigationLink {
                CastSubtitleList(controller: controller, subtitles: subtitles)
            } label: {
                LabeledContent(DesktopInterfaceText.value("Subtitles"),
                               value: controller.subtitle.map { CastSubtitleList.name($0) } ?? DesktopInterfaceText.value("Off"))
            }
            .accessibilityIdentifier("cast-subtitles")
        } else {
            Text(DesktopInterfaceText.value("Vimu searches for subtitles itself, from its menu on the TV."))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func sessionLabel(_ target: CastTarget) -> String {
        let prefix: String
        switch controller.phase {
        case .connecting: prefix = "Connecting to"
        case .paused: prefix = "Paused on"
        case .playing, .idle: prefix = "Casting to"
        }
        return DesktopInterfaceText.value(prefix) + " " + target.name
    }

    private var transportRow: some View {
        HStack(spacing: 18) {
            Button {
                Task { await controller.togglePlayback() }
            } label: {
                Image(systemName: controller.phase == .playing ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(DesktopInterfaceText.value(controller.phase == .playing ? "Pause" : "Play"))
            Text(CastNet.formatHMS(controller.positionSec))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(DesktopInterfaceText.value("Stop"), role: .destructive) {
                Task { await controller.stop() }
            }
            .accessibilityIdentifier("cast-stop")
        }
        // With the default style a List row fires every button in it, so Pause would also Stop.
        .buttonStyle(.borderless)
    }

    private var seekRow: some View {
        let known = controller.durationSec ?? duration
        return Slider(
            value: $seekDraft,
            in: 0...max(known, controller.positionSec, 1),
            onEditingChanged: { editing in
                editingSeek = editing
                if !editing {
                    Task { await controller.seek(to: seekDraft) }
                }
            }
        )
    }

    private var volumeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(DesktopInterfaceText.value("Volume")).font(.caption).foregroundStyle(.secondary)
            Slider(
                value: Binding(get: { controller.volume }, set: { controller.volume = $0 }),
                in: 0...100,
                onEditingChanged: { editing in
                    if !editing {
                        Task { await controller.setVolume(controller.volume) }
                    }
                }
            )
            Text(DesktopInterfaceText.value("Adjust volume on the speaker. Computer volume and boost do not apply."))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

/// The player's subtitles, to add one to the film on the TV. Sending one takes a few seconds.
private struct CastSubtitleList: View {
    let controller: CastController
    let subtitles: [PlaybackSource.Subtitle]
    @State private var sending: String? = nil

    static func name(_ subtitle: PlaybackSource.Subtitle) -> String {
        guard let lang = subtitle.lang, !lang.isEmpty else { return DesktopInterfaceText.value("Unknown") }
        return SubtitleLanguages.name(lang)
    }

    var body: some View {
        List {
            Text(DesktopInterfaceText.value("This phone sends the subtitle to the TV. If subtitles disappear after going back, choose it again."))
                .font(.footnote)
                .foregroundStyle(.secondary)
            row(nil)
            ForEach(subtitles, id: \.url) { row($0) }
            if subtitles.isEmpty {
                Text(DesktopInterfaceText.value("No subtitles found yet. Harbor looks for them while the title is open."))
                    .foregroundStyle(.secondary)
            }
            if let failure = controller.failure {
                Text(failure.message).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(DesktopInterfaceText.value("Subtitles"))
    }

    private func row(_ subtitle: PlaybackSource.Subtitle?) -> some View {
        Button {
            sending = subtitle?.url ?? ""
            Task {
                await controller.setSubtitle(subtitle)
                sending = nil
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(subtitle.map { Self.name($0) } ?? DesktopInterfaceText.value("Off"))
                    if let title = subtitle?.title, !title.isEmpty {
                        Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if sending == subtitle?.url ?? "" {
                    ProgressView()
                } else if controller.subtitle?.url == subtitle?.url {
                    Image(systemName: "checkmark")
                }
            }
        }
        .disabled(sending != nil)
    }
}

private struct CastFailureSection: View {
    let failure: CastController.Failure

    var body: some View {
        Section {
            if !failure.title.isEmpty {
                Text(failure.title).font(.headline)
            }
            Text(failure.message)
            ForEach(Array(failure.steps.enumerated()), id: \.offset) { index, step in
                Text("\(index + 1). " + step).font(.footnote)
            }
        }
    }
}
