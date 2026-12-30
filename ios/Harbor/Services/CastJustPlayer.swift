import Foundation

/// The app that plays a cast on an Android TV.
enum CastTVPlayer: String, CaseIterable, Identifiable, Sendable {
    case justPlayer
    case vimu

    var id: String { rawValue }
    var label: String { self == .justPlayer ? "Just Player" : "Vimu" }
    var appID: String { self == .justPlayer ? CastJustPlayer.appID : CastVimu.appID }
    var installedCommand: String { "pm path \(appID)" }
    var stopCommand: String { "am force-stop \(appID)" }
}

/// Just Player on an Android TV, driven over ADB. It decrypts with the TV's own hardware, so it keeps up with remuxes that
/// Vimu cannot. A shell cannot hand it a list of subtitles, so a subtitle is sent as a second thing to open.
enum CastJustPlayer {
    static let appID = "com.brouken.player"
    private static let activity = "\(appID)/.PlayerActivity"
    private static let captions = "secure accessibility_captioning_enabled"

    /// `-S` restarts it, so that the position here is the one it starts from. No type is given: the player tells an HLS
    /// playlist from a file by the address, and "video/*" would hide that.
    static func launchCommand(url: String, title: String?, startSeconds: Double) -> String {
        var words = ["am", "start", "-S", "-n", activity, "-a", "android.intent.action.VIEW", "-d", CastVimu.quoted(url)]
        words += ["--ei", "position", String(Int(min(max(startSeconds, 0) * 1_000, Double(Int32.max))))]
        if let title, !title.isEmpty { words += ["--es", "title", CastVimu.quoted(title)] }
        return words.joined(separator: " ")
    }

    /// Adds a subtitle to the film that is open. Just Player only shows one added this way while the TV's captions are on,
    /// and reads that setting as it opens it, so captions are turned on for that moment and then put back as they were.
    static func subtitleCommand(url: String, resume: Bool) -> String {
        var steps = [
            "was=$(settings get \(captions))",
            "settings put \(captions) 1",
            "am start -n \(activity) -a android.intent.action.VIEW -d \(CastVimu.quoted(url)) -t \(CastVimu.quoted(mimeType(url)))",
            "sleep 4",
            "case $was in 1) ;; null) settings delete \(captions) ;; *) settings put \(captions) \"$was\" ;; esac"
        ]
        if resume { steps.append(CastVimu.Key.play) }
        return steps.joined(separator: "; ")
    }

    static func mimeType(_ url: String) -> String {
        switch URL(string: url)?.pathExtension.lowercased() {
        case "vtt": "text/vtt"
        case "ass", "ssa": "text/x-ssa"
        default: "application/x-subrip"
        }
    }

    /// Whether the TV can fetch this subtitle by itself: a web address that needs no key and is not an archive.
    static func canSend(_ subtitle: PlaybackSource.Subtitle) -> Bool {
        guard subtitle.providerDownload?.requiresKey != true, CastController.canCast(url: subtitle.url, headers: nil) else { return false }
        return !["zip", "rar", "7z", "gz"].contains(URL(string: subtitle.url)?.pathExtension.lowercased() ?? "")
    }

    /// The subtitles offered for the TV: those it can fetch, each address once, the preferred languages first.
    static func choices(_ subtitles: [PlaybackSource.Subtitle], preferred: [String]) -> [PlaybackSource.Subtitle] {
        func rank(_ subtitle: PlaybackSource.Subtitle) -> Int {
            preferred.firstIndex(of: SubtitleLanguages.normalize(subtitle.lang ?? "")) ?? preferred.count
        }
        var seen = Set<String>()
        return subtitles.filter { canSend($0) && seen.insert($0.url).inserted }
            .enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }
}
