import Foundation

/// One question in, one answer to read aloud out. This is what Siri gets when the
/// assistant is asked through a shortcut: the question goes through the same chat, so
/// it and its answer are in the conversation afterwards.
@MainActor
public final class SpokenAnswerService {
    private let chat: AIChatViewModel
    private let isAvailable: @MainActor () -> Bool
    private let timeout: Duration
    private let language: @MainActor () -> VoiceLanguage

    /// - Parameter timeout: Siri gives an action about half a minute; past this the
    ///   answer is left for the chat instead.
    public init(
        chat: AIChatViewModel,
        isAvailable: @escaping @MainActor () -> Bool,
        timeout: Duration = .seconds(24),
        language: @escaping @MainActor () -> VoiceLanguage = { .preferred() }
    ) {
        self.chat = chat
        self.isAvailable = isAvailable
        self.timeout = timeout
        self.language = language
    }

    public func answer(_ question: String) async -> String {
        let swedish = language() == .swedish
        guard isAvailable() else {
            return swedish
                ? "Assistenten är inte inställd än. Öppna HellBentIron och lägg in din nyckel under Inställningar."
                : "The assistant is not set up yet. Open HellBentIron and add your key under Settings."
        }
        // Continue the latest conversation instead of starting a new one beside it.
        await chat.loadLatestConversation()
        guard !chat.isStreaming else {
            return swedish
                ? "Assistenten arbetar redan med något. Försök igen om en stund."
                : "The assistant is still working on something. Try again in a moment."
        }

        let chat = chat
        let turn = Task { await chat.ask(question, turnNote: VoiceTurnNote.siri) }
        let timeout = timeout
        // The turn itself is not cancelled when time runs out: it finishes into the chat.
        let outcome = await withTaskGroup(of: ChatTurnOutcome?.self) { group -> ChatTurnOutcome? in
            group.addTask { await turn.value }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        guard let outcome else {
            return swedish
                ? "Det tar längre tid än Siri tillåter. Svaret kommer i chatten i HellBentIron."
                : "This is taking longer than Siri allows. The answer will be in the chat in HellBentIron."
        }
        if outcome.failure != nil || outcome.wasStopped {
            return swedish
                ? "Något gick fel. Öppna HellBentIron för att se mer."
                : "Something went wrong. Open HellBentIron to see more."
        }
        var text = SpokenText.plain(outcome.reply, language: language())
        if let clipped = SpokenText.clipped(text) {
            text = clipped + (swedish ? " Resten står i chatten." : " The rest is in the chat.")
        }
        if text.isEmpty {
            if outcome.producedDraft {
                return swedish
                    ? "Jag har gjort ett förslag. Öppna HellBentIron för att granska det."
                    : "I made a proposal. Open HellBentIron to review it."
            }
            return swedish ? "Klart." : "Done."
        }
        return text
    }
}
