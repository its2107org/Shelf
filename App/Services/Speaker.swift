import AVFoundation
import Foundation
import MediaPlayer
import UIKit

/// Reads an article aloud with the iPhone's own voice, a paragraph at a time, with play, pause and
/// skip on the Lock Screen, in Control Centre and on headphones.
@MainActor
final class Speaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = Speaker()

    @Published private(set) var speakingID: UUID?
    @Published private(set) var isPaused = false

    private let synthesizer = AVSpeechSynthesizer()
    private var parts: [String] = []
    private var part = 0
    /// How far into that paragraph the voice has got, in characters.
    private var spoken = 0
    /// The paragraph being read. Word of any other one finishing is out of date.
    private var current: AVSpeechUtterance?
    private var title = ""
    private var source = ""
    private var artwork: MPMediaItemArtwork?
    /// Paused by a phone call or similar, so it carries on afterwards; not when the owner paused it.
    private var interrupted = false

    override private init() {
        super.init()
        synthesizer.delegate = self
        listenForButtons()
        listenForInterruptions()
    }

    func toggle(_ article: Article) {
        if speakingID == article.id {
            if isPaused { resume() } else { pause() }
            return
        }
        stop()
        let parts = article.speechParts
        guard !parts.isEmpty else { return }
        self.parts = parts
        title = article.title
        source = article.sourceName
        speakingID = article.id
        setButtons(on: true)
        speak(0)
        loadArtwork(article)
    }

    func stop() {
        guard speakingID != nil else { return }
        current = nil
        synthesizer.stopSpeaking(at: .immediate)
        finish()
    }

    // MARK: Reading

    private func speak(_ index: Int) {
        // Forgotten first, so the paragraph being cut off isn't taken for one that finished.
        current = nil
        if synthesizer.isSpeaking || synthesizer.isPaused { synthesizer.stopSpeaking(at: .immediate) }
        part = index
        spoken = 0
        isPaused = false
        interrupted = false
        let utterance = AVSpeechUtterance(string: parts[index])
        utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier.hasPrefix("en_US") ? "en-US" : "en-GB")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.postUtteranceDelay = 0.25
        current = utterance
        Self.takeSound()
        synthesizer.speak(utterance)
        showNowPlaying()
    }

    /// Set each time, since a web page with sound in it can change it.
    private static func takeSound() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func pause() {
        // Whoever paused it last decides: only a call that did so itself starts it again.
        interrupted = false
        guard speakingID != nil, !isPaused else { return }
        synthesizer.pauseSpeaking(at: .word)
        isPaused = true
        showNowPlaying()
    }

    private func resume() {
        guard speakingID != nil, isPaused else { return }
        Self.takeSound()
        if current != nil, synthesizer.isPaused, synthesizer.continueSpeaking() {
            isPaused = false
            interrupted = false
            showNowPlaying()
        } else {
            // Paused between paragraphs, or the voice lost its place: read this paragraph from its start.
            speak(part)
        }
    }

    private func skip(by step: Int) {
        guard speakingID != nil else { return }
        // Skipping past the last paragraph ends it.
        guard part + step < parts.count else { stop(); return }
        speak(max(part + step, 0))
    }

    private func finish() {
        speakingID = nil
        isPaused = false
        interrupted = false
        current = nil
        parts = []
        part = 0
        spoken = 0
        artwork = nil
        setButtons(on: false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finished = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let current = self.current, ObjectIdentifier(current) == finished else { return }
            guard self.part + 1 < self.parts.count else { self.finish(); return }
            if self.isPaused {
                // Paused just as the paragraph ended: stay quiet, and start with the next one.
                self.current = nil
                self.part += 1
                self.spoken = 0
                self.showNowPlaying()
            } else {
                self.speak(self.part + 1)
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        let speaking = ObjectIdentifier(utterance)
        let position = range.location
        Task { @MainActor in
            guard let current = self.current, ObjectIdentifier(current) == speaking else { return }
            self.spoken = position
        }
    }

    // MARK: Lock Screen, Control Centre and headphones

    private func listenForButtons() {
        let centre = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (Speaker) -> Void) {
            command.addTarget { _ in
                Task { @MainActor in action(Speaker.shared) }
                return .success
            }
        }
        on(centre.playCommand) { $0.resume() }
        on(centre.pauseCommand) { $0.pause() }
        on(centre.togglePlayPauseCommand) { $0.isPaused ? $0.resume() : $0.pause() }
        on(centre.stopCommand) { $0.stop() }
        on(centre.nextTrackCommand) { $0.skip(by: 1) }
        on(centre.previousTrackCommand) { $0.skip(by: -1) }
        setButtons(on: false)
    }

    private func setButtons(on: Bool) {
        let centre = MPRemoteCommandCenter.shared()
        for command in [centre.playCommand, centre.pauseCommand, centre.togglePlayPauseCommand,
                        centre.stopCommand, centre.nextTrackCommand, centre.previousTrackCommand] {
            command.isEnabled = on
        }
    }

    /// The iPhone's voice doesn't say how long it will take, so the times are worked out from the
    /// length of the text and put right at each paragraph.
    private static func seconds(_ parts: some Sequence<String>) -> Double {
        parts.reduce(0) { $0 + Double($1.count) / 15 + 0.25 }
    }

    private func showNowPlaying() {
        guard speakingID != nil else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: source,
            MPMediaItemPropertyPlaybackDuration: Self.seconds(parts),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Self.seconds(parts.prefix(part)) + Double(spoken) / 15,
            MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadArtwork(_ article: Article) {
        guard let url = article.leadImage.flatMap(URL.init(string:)) else { return }
        let id = article.id
        Task {
            guard let image = await ImageCache.shared.image(for: url, maxPixel: 600)?.image, speakingID == id else { return }
            artwork = Self.artwork(image)
            showNowPlaying()
        }
    }

    /// Outside the main actor because iOS asks for the picture from a thread of its own.
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    // MARK: Phone calls and headphones

    private func listenForInterruptions() {
        let centre = NotificationCenter.default
        centre.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            Task { @MainActor in
                let speaker = Speaker.shared
                guard speaker.speakingID != nil else { return }
                if type == .began, !speaker.isPaused {
                    speaker.pause()
                    speaker.interrupted = true
                } else if type == .ended, speaker.interrupted {
                    speaker.interrupted = false
                    if options.contains(.shouldResume) { speaker.resume() }
                }
            }
        }
        // Headphones unplugged or switched off: stop talking rather than carry on out loud.
        centre.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            guard reason == .oldDeviceUnavailable else { return }
            Task { @MainActor in Speaker.shared.pause() }
        }
    }
}
