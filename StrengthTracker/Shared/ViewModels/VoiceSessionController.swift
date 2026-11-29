import Foundation
import Observation

/// Talking to the assistant: listen, send what was heard, read the reply aloud, and
/// listen again when hands-free is on. One exchange runs at a time.
///
/// The microphone closes after a pause in speech, which is what sends the message.
/// Unless the user chose to keep it open, it also closes when nothing is said within
/// `waitForSpeech`, so noise around the user cannot keep a conversation going.
@MainActor
@Observable
public final class VoiceSessionController {
    public enum Phase: Equatable, Sendable {
        case idle
        /// The microphone is being opened.
        case preparing
        case listening
        /// The message is sent and the assistant is working.
        case thinking
        case speaking
    }

    public private(set) var phase: Phase = .idle
    /// What has been heard so far.
    public private(set) var transcript = ""
    /// The language's speech model is being fetched, which happens once per language.
    public private(set) var isDownloadingLanguage = false
    public var errorMessage: String?

    public var language: VoiceLanguage {
        didSet { defaults.set(language.rawValue, forKey: Keys.language) }
    }
    /// Hands-free: after each answer the microphone opens again for a follow-up.
    public var keepsListening: Bool {
        didSet { defaults.set(keepsListening, forKey: Keys.keepsListening) }
    }
    public var speaksReplies: Bool {
        didSet { defaults.set(speaksReplies, forKey: Keys.speaksReplies) }
    }
    /// The microphone waits for speech until the user stops it, instead of closing
    /// after `waitForSpeech` of silence. It then hears everything around the phone.
    public var staysOpen: Bool {
        didSet {
            defaults.set(staysOpen, forKey: Keys.staysOpen)
            // An open microphone that has heard nothing yet follows the new choice at once.
            if phase == .listening, transcript.isEmpty, !isClosingMicrophone { waitForSpeechUnlessOpen() }
        }
    }

    /// How long a microphone that is not kept open waits for the first word.
    nonisolated public static let silenceLimitSeconds = 8

    /// Bumped when something outside the chat asks for a spoken conversation, such as
    /// the "Talk to the assistant" shortcut. The root view opens the chat on a change.
    public private(set) var conversationRequests = 0

    /// Names worth recognising, such as the exercises of the workout.
    @ObservationIgnored public var hintProvider: (@MainActor () -> [String])?

    private let chat: AIChatViewModel
    private let transcriber: any SpeechTranscribing
    private let speaker: any SpeechSpeaking
    private let audio: any VoiceAudioSessionManaging
    private let defaults: UserDefaults
    private let pauseBeforeSending: Duration
    private let waitForSpeech: Duration

    @ObservationIgnored private var exchangeID: UUID?
    @ObservationIgnored private var exchange: Task<Void, Never>?
    @ObservationIgnored private var silenceTimer: Task<Void, Never>?
    @ObservationIgnored private var isClosingMicrophone = false
    @ObservationIgnored private var listensAgainOnce = false
    /// When a conversation was asked for from outside the chat. It lapses, so a request
    /// the chat could not honour does not open the microphone much later.
    @ObservationIgnored private var conversationRequestedAt: Date?
    private static let requestLifetime: TimeInterval = 15

    private enum Keys {
        static let language = "voiceLanguage"
        static let keepsListening = "voiceKeepsListening"
        static let speaksReplies = "voiceSpeaksReplies"
        static let staysOpen = "voiceStaysOpen"
    }

    public init(
        chat: AIChatViewModel,
        transcriber: any SpeechTranscribing,
        speaker: any SpeechSpeaking,
        audio: any VoiceAudioSessionManaging,
        defaults: UserDefaults = .standard,
        pauseBeforeSending: Duration = .milliseconds(1400),
        waitForSpeech: Duration = .seconds(VoiceSessionController.silenceLimitSeconds)
    ) {
        self.chat = chat
        self.transcriber = transcriber
        self.speaker = speaker
        self.audio = audio
        self.defaults = defaults
        self.pauseBeforeSending = pauseBeforeSending
        self.waitForSpeech = waitForSpeech
        language = defaults.string(forKey: Keys.language).flatMap(VoiceLanguage.init) ?? .preferred()
        keepsListening = defaults.bool(forKey: Keys.keepsListening)
        speaksReplies = defaults.object(forKey: Keys.speaksReplies) as? Bool ?? true
        staysOpen = defaults.bool(forKey: Keys.staysOpen)
    }

    public var isActive: Bool { phase != .idle }

    // MARK: - What the user does

    /// Opens the microphone. While a reply is being read aloud, it interrupts the reply
    /// and listens instead.
    public func startListening() {
        switch phase {
        case .idle:
            guard !chat.isStreaming else { return }
            errorMessage = nil
            let id = UUID()
            exchangeID = id
            phase = .preparing
            exchange = Task { [weak self] in await self?.converse(id) }
        case .speaking:
            listensAgainOnce = true
            speaker.stop()
        case .preparing, .listening, .thinking:
            break
        }
    }

    /// Sends what has been heard without waiting for a pause.
    public func sendNow() {
        guard phase == .listening, !transcript.isEmpty else { return }
        closeMicrophone()
    }

    /// Ends the exchange: closes the microphone and stops the voice. A turn the
    /// assistant is already working on is left to the chat.
    public func cancel() {
        guard let id = exchangeID else { return }
        transcriber.cancel()
        speaker.stop()
        end(id, error: nil)
    }

    /// Asks for the chat to open with the microphone on.
    public func requestConversation(now: Date = Date()) {
        conversationRequestedAt = now
        conversationRequests += 1
    }

    /// The chat is on screen: start listening if a conversation was just asked for.
    public func chatDidAppear(now: Date = Date()) {
        guard let requested = conversationRequestedAt else { return }
        conversationRequestedAt = nil
        guard now.timeIntervalSince(requested) <= Self.requestLifetime else { return }
        startListening()
    }

    // MARK: - The exchange

    private func converse(_ id: UUID) async {
        do {
            try audio.begin(loweringOtherAudio: !staysOpen)
        } catch {
            end(id, error: VoiceError.unavailable.message)
            return
        }
        // A conversation that is still loading would otherwise be replaced by a new one.
        await chat.loadLatestConversation()

        var listenAgain = true
        while listenAgain, exchangeID == id {
            listenAgain = false
            let heard: String
            do {
                heard = try await hear(id)
            } catch {
                end(id, error: ((error as? VoiceError) ?? .unavailable).message)
                return
            }
            guard exchangeID == id, !heard.isEmpty else { break }

            phase = .thinking
            transcript = ""
            let outcome = await chat.ask(heard, turnNote: VoiceTurnNote.spoken(in: language))
            guard exchangeID == id, let outcome, !outcome.wasStopped else { break }

            if speaksReplies, let text = spokenReply(outcome) {
                phase = .speaking
                audio.lowerOtherAudio(true)
                await speaker.speak(text, language: language)
                guard exchangeID == id else { break }
            }
            listenAgain = (keepsListening && outcome.failure == nil) || listensAgainOnce
            listensAgainOnce = false
        }
        end(id, error: nil)
    }

    /// One utterance: everything said until the user pauses. Empty when nothing was said.
    private func hear(_ id: UUID) async throws -> String {
        phase = .preparing
        transcript = ""
        isClosingMicrophone = false
        // Music keeps its volume while an open microphone waits, which can be minutes.
        audio.lowerOtherAudio(!staysOpen)
        let events = transcriber.listen(language: language, hints: hintProvider?() ?? [], skipsSilence: staysOpen)
        for try await event in events {
            guard exchangeID == id else { return "" }
            switch event {
            case .downloadingLanguage:
                isDownloadingLanguage = true
            case .ready:
                isDownloadingLanguage = false
                phase = .listening
                waitForSpeechUnlessOpen()
            case .transcript(let text):
                guard text != transcript else { continue }
                transcript = text
                // Words still settling after the microphone closed must not reopen the wait.
                guard !isClosingMicrophone else { continue }
                if text.isEmpty { waitForSpeechUnlessOpen() } else { closeMicrophone(after: pauseBeforeSending) }
            }
        }
        silenceTimer?.cancel()
        return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Nothing has been said yet: give up after a while, unless the microphone stays open.
    private func waitForSpeechUnlessOpen() {
        silenceTimer?.cancel()
        if !staysOpen { closeMicrophone(after: waitForSpeech) }
    }

    private func closeMicrophone(after delay: Duration) {
        silenceTimer?.cancel()
        silenceTimer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.closeMicrophone()
        }
    }

    private func closeMicrophone() {
        guard !isClosingMicrophone else { return }
        isClosingMicrophone = true
        silenceTimer?.cancel()
        transcriber.finish()
    }

    private func end(_ id: UUID, error: String?) {
        // A newer exchange owns the state by now.
        guard exchangeID == id else { return }
        exchangeID = nil
        exchange?.cancel()
        exchange = nil
        silenceTimer?.cancel()
        silenceTimer = nil
        isClosingMicrophone = false
        listensAgainOnce = false
        isDownloadingLanguage = false
        transcript = ""
        phase = .idle
        audio.end()
        if let error { errorMessage = error }
    }

    /// What the voice says for a finished turn; nil when there is nothing to say.
    private func spokenReply(_ outcome: ChatTurnOutcome) -> String? {
        let swedish = language == .swedish
        if outcome.failure != nil {
            return swedish ? "Något gick fel. Titta på skärmen." : "Something went wrong. Look at the screen."
        }
        var text = SpokenText.plain(outcome.reply, language: language)
        if let clipped = SpokenText.clipped(text) {
            text = clipped + (swedish ? " Resten står på skärmen." : " The rest is on the screen.")
        }
        if text.isEmpty, outcome.producedDraft {
            text = swedish ? "Det finns ett förslag på skärmen som du kan granska." : "There is a proposal on the screen for you to review."
        }
        return text.isEmpty ? nil : text
    }
}
