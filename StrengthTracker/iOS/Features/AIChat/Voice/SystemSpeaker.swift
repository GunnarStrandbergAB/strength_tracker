#if canImport(UIKit)
@preconcurrency import AVFoundation
import StrengthTrackerShared

/// Reads text aloud with the phone's own voices.
@MainActor
final class SystemSpeaker: NSObject, SpeechSpeaking {
    /// Made when first needed, so launching the app does not set up speech.
    private var synthesizer: AVSpeechSynthesizer?
    private var speaking: (utterance: ObjectIdentifier, done: CheckedContinuation<Void, Never>)?

    func speak(_ text: String, language: VoiceLanguage) async {
        stop()
        let synthesizer = synthesizer ?? {
            let made = AVSpeechSynthesizer()
            made.delegate = self
            self.synthesizer = made
            return made
        }()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice(for: language)
        await withCheckedContinuation { done in
            speaking = (ObjectIdentifier(utterance), done)
            synthesizer.speak(utterance)
        }
    }

    func stop() {
        if let synthesizer, synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        finish(nil)
    }

    /// Ends the wait for an utterance. A late callback for an earlier utterance must
    /// not end the wait for the one that replaced it.
    private func finish(_ utterance: ObjectIdentifier?) {
        guard let speaking, utterance == nil || utterance == speaking.utterance else { return }
        self.speaking = nil
        speaking.done.resume()
    }

    /// The best voice installed for the language. Better voices can be downloaded in
    /// Settings, under Accessibility, Read & Speak, Voices.
    private static func voice(for language: VoiceLanguage) -> AVSpeechSynthesisVoice? {
        let standard = AVSpeechSynthesisVoice(language: language.rawValue)
        let better = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == language.rawValue && $0.quality.rawValue > (standard?.quality.rawValue ?? 0) }
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice) }
            .max { $0.quality.rawValue < $1.quality.rawValue }
        return better ?? standard
    }
}

extension SystemSpeaker: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finish(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finish(id) }
    }
}

/// Takes the audio route for a voice exchange and hands it back afterwards, so music
/// that was ducked returns to normal.
@MainActor
final class VoiceAudioSession: VoiceAudioSessionManaging {
    /// A call or another app took the audio.
    var onInterruption: (@MainActor () -> Void)?
    private var previous: (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)?
    private var observer: (any NSObjectProtocol)?
    private var isLowering = true

    func begin(loweringOtherAudio lower: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if previous == nil { previous = (session.category, session.mode, session.categoryOptions) }
        try session.setCategory(.playAndRecord, mode: .default, options: Self.options(lowering: lower))
        isLowering = lower
        try session.setActive(true)
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
            object: session, queue: .main) { [weak self] notification in
            let began = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            guard began else { return }
            Task { @MainActor in self?.onInterruption?() }
        }
    }

    func lowerOtherAudio(_ lower: Bool) {
        guard lower != isLowering else { return }
        isLowering = lower
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: Self.options(lowering: lower))
        // Activating again is what makes the new choice take hold.
        try? session.setActive(true)
    }

    private static func options(lowering: Bool) -> AVAudioSession.CategoryOptions {
        [lowering ? .duckOthers : .mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]
    }

    func end() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        if let previous { try? session.setCategory(previous.category, mode: previous.mode, options: previous.options) }
        previous = nil
    }
}
#endif
