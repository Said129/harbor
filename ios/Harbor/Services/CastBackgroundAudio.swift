import AVFoundation
import UIKit

/// iOS suspends an app soon after it leaves the screen, and the film passing through it would stop. An app that is playing
/// audio is left running, so silence is played while this phone passes a film to the TV.
@MainActor
final class CastBackgroundAudio {
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard player == nil else { return }
        player = try? AVAudioPlayer(data: Self.silence)
        player?.numberOfLoops = -1
        play()
        // Again on leaving the screen, after the local player has set the audio session its way, and after a call.
        for name in [UIApplication.didEnterBackgroundNotification, AVAudioSession.interruptionNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.play() }
            })
        }
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        guard player != nil else { return }
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    /// Mixed with other apps, so that sound elsewhere on the phone neither stops this nor is stopped by it.
    private func play() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: .mixWithOthers)
        try? session.setActive(true)
        player?.play()
    }

    /// One second of silence as a WAV file: 16-bit mono at 8 kHz.
    static let silence: Data = {
        var wave = Data()
        func text(_ value: String) { wave.append(contentsOf: value.utf8) }
        func number(_ value: Int, bytes: Int) {
            for index in 0..<bytes { wave.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
        }
        let samples = 16_000
        text("RIFF"); number(36 + samples, bytes: 4); text("WAVE")
        text("fmt "); number(16, bytes: 4); number(1, bytes: 2); number(1, bytes: 2)
        number(8_000, bytes: 4); number(16_000, bytes: 4); number(2, bytes: 2); number(16, bytes: 2)
        text("data"); number(samples, bytes: 4)
        wave.append(Data(count: samples))
        return wave
    }()
}
