import AppIntents
import StrengthTrackerShared

/// What the shortcuts reach in the running app. Registered once at launch.
@MainActor
final class AssistantShortcutBridge {
    let answers: SpokenAnswerService
    /// Nil where this iPhone cannot transcribe speech.
    let voice: VoiceSessionController?
    let isAvailable: @MainActor () -> Bool

    init(answers: SpokenAnswerService, voice: VoiceSessionController?, isAvailable: @escaping @MainActor () -> Bool) {
        self.answers = answers
        self.voice = voice
        self.isAvailable = isAvailable
    }
}

/// "Ask HellBentIron": Siri asks for the question, the assistant answers, Siri reads
/// the answer. The app stays in the background, so it works with the phone locked.
struct AskAssistantIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask the Assistant"
    static let description = IntentDescription("Ask the training assistant one question and hear the answer.")

    @Parameter(title: "Question", requestValueDialog: "What do you want to ask?")
    var question: String

    @AppDependency private var bridge: AssistantShortcutBridge

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let answer = await bridge.answers.answer(question)
        return .result(dialog: IntentDialog(stringLiteral: answer))
    }
}

/// "Talk to HellBentIron": opens the chat with the microphone on. This is the one to
/// put on the Action button.
struct TalkToAssistantIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to the Assistant"
    static let description = IntentDescription("Open the training assistant with the microphone on.")
    static let openAppWhenRun = true

    @AppDependency private var bridge: AssistantShortcutBridge

    @MainActor
    func perform() async throws -> some IntentResult {
        guard bridge.isAvailable() else { throw AssistantShortcutError.notSetUp }
        guard let voice = bridge.voice else { throw AssistantShortcutError.voiceUnavailable }
        voice.requestConversation()
        return .result()
    }
}

enum AssistantShortcutError: Error, CustomLocalizedStringResourceConvertible {
    case notSetUp
    case voiceUnavailable

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notSetUp: "The assistant is not set up yet. Open HellBentIron and add your key under Settings."
        case .voiceUnavailable: "Talking to the assistant needs iOS 26 or later."
        }
    }
}

struct AssistantShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: TalkToAssistantIntent(),
            phrases: [
                "Talk to \(.applicationName)",
                "Start voice mode in \(.applicationName)",
            ],
            shortTitle: "Talk to the Assistant",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: AskAssistantIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Ask \(.applicationName) a question",
            ],
            shortTitle: "Ask the Assistant",
            systemImageName: "sparkles"
        )
    }
}
