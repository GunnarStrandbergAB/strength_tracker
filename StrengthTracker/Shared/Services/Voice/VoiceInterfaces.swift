import Foundation

/// The languages the assistant can be spoken to in.
public enum VoiceLanguage: String, CaseIterable, Sendable, Identifiable {
    case english = "en-US"
    case swedish = "sv-SE"

    public var id: String { rawValue }
    public var locale: Locale { Locale(identifier: rawValue) }

    /// The language's own name, for the picker.
    public var displayName: String { self == .english ? "English" : "Svenska" }

    /// The name the assistant is told to answer in.
    public var englishName: String { self == .english ? "English" : "Swedish" }

    /// The phone's language when it is one of the two, English otherwise.
    public static func preferred(from languages: [String] = Locale.preferredLanguages) -> VoiceLanguage {
        languages.first?.lowercased().hasPrefix("sv") == true ? .swedish : .english
    }
}

/// What a listening microphone reports.
public enum VoiceListeningEvent: Sendable, Equatable {
    /// The language's speech model is being downloaded, which happens once per language.
    case downloadingLanguage
    /// The microphone is open.
    case ready
    /// Everything heard so far.
    case transcript(String)
}

public enum VoiceError: Error, Equatable, Sendable {
    case microphoneDenied
    case unsupportedLanguage
    case unavailable

    /// Shown to the user as it is.
    public var message: String {
        switch self {
        case .microphoneDenied: "The microphone is turned off for HellBentIron. Turn it on in Settings to talk to the assistant."
        case .unsupportedLanguage: "This iPhone cannot transcribe that language."
        case .unavailable: "Voice could not start. Try again."
        }
    }
}

/// Speech to text from the microphone.
@MainActor
public protocol SpeechTranscribing: AnyObject {
    /// Opens the microphone. The stream ends after `finish()`, with the settled
    /// transcript as its last event.
    ///
    /// - Parameter skipsSilence: The microphone may wait a long time for speech, so
    ///   audio is only transcribed while someone is talking, which saves battery.
    func listen(language: VoiceLanguage, hints: [String], skipsSilence: Bool) -> AsyncThrowingStream<VoiceListeningEvent, Error>
    /// Closes the microphone and lets the stream deliver what was heard.
    func finish()
    /// Closes the microphone at once; what was heard is dropped.
    func cancel()
}

/// Text to speech.
@MainActor
public protocol SpeechSpeaking: AnyObject {
    /// Returns when the text has been spoken, or `stop()` was called.
    func speak(_ text: String, language: VoiceLanguage) async
    func stop()
}

/// The phone's audio route. Taken while a voice exchange runs and given back when it
/// ends, so music returns to normal.
@MainActor
public protocol VoiceAudioSessionManaging: AnyObject {
    /// - Parameter loweringOtherAudio: Whether music from other apps is turned down
    ///   from the start.
    func begin(loweringOtherAudio: Bool) throws
    /// Turns music from other apps down or back up while the exchange runs. An open
    /// microphone that waits for minutes leaves the music alone; a reply being read
    /// aloud lowers it.
    func lowerOtherAudio(_ lower: Bool)
    func end()
}

/// The note that travels with a spoken message, telling the assistant that the words
/// came from speech recognition and that its reply is read aloud.
public enum VoiceTurnNote {
    /// A message spoken in the app, in a known language.
    public static func spoken(in language: VoiceLanguage) -> String {
        note(replyLanguage: "Answer in \(language.englishName).")
    }

    /// A question asked through Siri, in whatever language Siri is set to.
    public static let siri = note(replyLanguage: "Answer in the language of the user's message.")

    private static func note(replyLanguage: String) -> String {
        "[Voice mode, auto-generated: the user spoke this message and speech recognition wrote it down, so words can be "
            + "wrong, most often exercise names and numbers. Read it by what makes sense for the workout and the app's "
            + "data. If an exercise or a number is unclear and the request would change data, ask instead of guessing. "
            + "Your reply is read aloud. \(replyLanguage) Use one to three short sentences of plain text: no Markdown, "
            + "lists, tables, symbols or emoji. After changing something, say in one sentence what was changed. A card "
            + "cannot be confirmed by voice; when you produce one, say that it is on the screen.]"
    }
}
