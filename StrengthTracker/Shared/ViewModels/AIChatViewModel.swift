import Foundation
import Observation

/// How one turn ended, for callers that wait for it: the voice session reads the reply
/// aloud, and a Siri question hands it back to Siri.
public struct ChatTurnOutcome: Equatable, Sendable {
    /// The assistant's text for the whole turn.
    public var reply = ""
    /// A card that waits for the user on screen.
    public var producedDraft = false
    /// The error shown in the chat, when the turn failed.
    public var failure: String?
    /// The turn was stopped or replaced before it finished.
    public var wasStopped = false

    public init(reply: String = "", producedDraft: Bool = false, failure: String? = nil, wasStopped: Bool = false) {
        self.reply = reply
        self.producedDraft = producedDraft
        self.failure = failure
        self.wasStopped = wasStopped
    }
}

@MainActor
@Observable
public final class AIChatViewModel {

    // MARK: - Observable state

    public private(set) var messages: [ChatMessage] = []
    public private(set) var isStreaming = false
    /// Name of the tool currently executing, for the live activity chip.
    public private(set) var activeToolName: String?
    /// The draft message currently being saved (disables its card's buttons).
    public private(set) var savingDraftID: UUID?
    public var errorMessage: String?

    // MARK: - Dependencies

    private let agent: any AIAgentRunning
    private let chatRepository: any ChatRepository
    private let userPreferencesService: UserPreferencesService

    /// Routes accepted drafts into the app (wired by AppContainer).
    public var appliedPlanContext: (@MainActor () -> String?)?
    public var onSaveDraft: (@MainActor (AIDraft) async throws -> Void)?
    /// Per-turn app-state note (e.g. the active workout), prepended to every
    /// turn's input because the system prompt is frozen per conversation.
    public var contextNoteProvider: (@MainActor () -> String?)?

    // MARK: - Private state

    private var conversation: ChatConversation?
    /// Notes queued for the next turn (e.g. "[User accepted the proposed template 'Legs A']").
    private var pendingContextNotes: [String] = []
    private var currentTask: Task<ChatTurnOutcome, Never>?
    private var lastUserText: String?
    @ObservationIgnored private var conversationRevision = UUID()
    @ObservationIgnored private var didLoadConversation = false
    @ObservationIgnored private var isLoadingConversation = false
    @ObservationIgnored private var currentTurnID: UUID?
    @ObservationIgnored private var pendingStreamingMessage: ChatMessage?
    @ObservationIgnored private var streamingUpdateTask: Task<Void, Never>?
    private let streamingUpdateInterval: Duration

    public init(
        agent: any AIAgentRunning,
        chatRepository: any ChatRepository,
        userPreferencesService: UserPreferencesService,
        streamingUpdateInterval: Duration = .milliseconds(50)
    ) {
        self.agent = agent
        self.chatRepository = chatRepository
        self.userPreferencesService = userPreferencesService
        self.streamingUpdateInterval = streamingUpdateInterval
    }

    // MARK: - Conversation lifecycle

    public func loadLatestConversation() async {
        guard conversation == nil, !didLoadConversation, !isLoadingConversation else { return }
        isLoadingConversation = true
        let revision = conversationRevision
        defer { isLoadingConversation = false }
        do {
            if let latest = try await chatRepository.fetchConversations().first {
                let loaded = try await chatRepository.fetchMessages(conversationID: latest.id)
                guard !Task.isCancelled, revision == conversationRevision else { return }
                conversation = latest
                messages = loaded
            }
            guard !Task.isCancelled, revision == conversationRevision else { return }
            didLoadConversation = true
        } catch {
            if !Task.isCancelled, revision == conversationRevision { errorMessage = error.localizedDescription }
        }
    }

    public func startNewConversation() {
        stop()
        conversationRevision = UUID()
        didLoadConversation = true
        conversation = nil
        messages = []
        pendingContextNotes = []
        errorMessage = nil
        lastUserText = nil
    }

    // MARK: - Sending

    public func send(_ text: String) {
        _ = begin(text, turnNote: nil)
    }

    /// Sends a message and waits for the whole turn. `turnNote` travels with this turn
    /// only, like the app-state note. Nil when nothing was sent: the text was empty or
    /// another turn is running.
    public func ask(_ text: String, turnNote: String? = nil) async -> ChatTurnOutcome? {
        guard let task = begin(text, turnNote: turnNote) else { return nil }
        return await task.value
    }

    private func begin(_ text: String, turnNote: String?) -> Task<ChatTurnOutcome, Never>? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isStreaming else { return nil }
        lastUserText = trimmed
        errorMessage = nil
        isStreaming = true
        conversationRevision = UUID()
        didLoadConversation = true
        let turnID = UUID()
        currentTurnID = turnID

        let task = Task { [weak self] in
            await self?.runTurn(userText: trimmed, turnNote: turnNote, turnID: turnID) ?? ChatTurnOutcome(wasStopped: true)
        }
        currentTask = task
        return task
    }

    /// Re-sends the last user message after a failure.
    public func retry() {
        guard let lastUserText, !isStreaming else { return }
        messages.removeAll { $0.kind == .error }
        send(lastUserText)
    }

    public func stop() {
        flushStreamingMessage()
        currentTurnID = nil
        currentTask?.cancel()
        currentTask = nil
        if isStreaming {
            isStreaming = false
            activeToolName = nil
            // Keep whatever partial text arrived, marked as stopped.
            if var last = messages.last, last.role == .assistant, last.kind == .text, !last.text.isEmpty {
                last.text += "\n\n*(stopped)*"
                replaceMessage(last)
                persistMessage(last, update: true)
            }
        }
    }

    // MARK: - Drafts

    public func saveDraft(messageID: UUID) async {
        // Re-entrancy guard: the card's Save stays tappable until this returns.
        guard savingDraftID == nil,
              let message = messages.first(where: { $0.id == messageID }),
              message.draftStatus == .pending,
              let draft = decodeDraft(message) else { return }
        savingDraftID = messageID
        let savedConversationID = conversation?.id
        defer { savingDraftID = nil }
        do {
            try await onSaveDraft?(draft)
            // The object is saved — persist the accepted status unconditionally
            // (even if the visible chat changed during the await, the stored
            // card must never re-arm a duplicate save after relaunch).
            var accepted = message
            accepted.draftStatus = .accepted
            persistMessage(accepted, update: true)
            // Update the in-memory list only if the message is still shown.
            if let index = messages.firstIndex(where: { $0.id == messageID }) {
                messages[index].draftStatus = .accepted
            }
            if savedConversationID == conversation?.id { pendingContextNotes.append(acceptanceNote(for: draft, accepted: true)) }
        } catch {
            if savedConversationID == conversation?.id { errorMessage = error.localizedDescription }
        }
    }

    public func discardDraft(messageID: UUID) {
        guard savingDraftID != messageID,
              let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].draftStatus == .pending else { return }
        messages[index].draftStatus = .discarded
        persistMessage(messages[index], update: true)
        if let draft = decodeDraft(messages[index]) {
            pendingContextNotes.append(acceptanceNote(for: draft, accepted: false))
        }
    }

    public func decodeDraft(_ message: ChatMessage) -> AIDraft? {
        guard message.kind == .draft, let json = message.draftJSON else { return nil }
        return try? JSONDecoder().decode(AIDraft.self, from: Data(json.utf8))
    }

    public func decodeReceipt(_ message: ChatMessage) -> AIReceipt? {
        guard message.kind == .receipt, let json = message.receiptJSON else { return nil }
        return try? JSONDecoder().decode(AIReceipt.self, from: Data(json.utf8))
    }

    private func acceptanceNote(for draft: AIDraft, accepted: Bool) -> String {
        switch draft {
        case .action(let action):
            if accepted, case .editPlan = action.kind, let result = appliedPlanContext?() {
                return "[Plan edit applied successfully. Actual saved result: \(result)]"
            }
            return accepted
                ? "[User confirmed and the app executed the action '\(action.title)'.]"
                : "[User declined the action '\(action.title)'. Nothing was changed.]"
        default:
            return accepted
                ? "[User accepted the proposed \(draftNoun(draft)) '\(draft.title)'.]"
                : "[User discarded the proposed \(draftNoun(draft)) '\(draft.title)'.]"
        }
    }

    // MARK: - Turn execution

    private func runTurn(userText: String, turnNote: String?, turnID: UUID) async -> ChatTurnOutcome {
        var outcome = ChatTurnOutcome()
        let stopped = ChatTurnOutcome(wasStopped: true)
        guard !Task.isCancelled, currentTurnID == turnID else { return stopped }
        let conversation = await ensureConversation(firstMessage: userText)
        guard !Task.isCancelled, currentTurnID == turnID else { return stopped }

        let userMessage = ChatMessage(role: .user, text: userText)
        messages.append(userMessage)
        persistMessage(userMessage)

        var notes: [String] = []
        if let stateNote = contextNoteProvider?() {
            notes.append(stateNote)
        }
        notes += pendingContextNotes
        pendingContextNotes = []
        if let turnNote { notes.append(turnNote) }

        var assistantMessage: ChatMessage?
        /// The receipt card consecutive write receipts merge into.
        var receiptMessage: ChatMessage?

        let events = agent.run(
            userText: userText,
            contextNotes: notes,
            previousResponseID: conversation.lastResponseID,
            conversationID: conversation.id
        )

        for await event in events {
            guard !Task.isCancelled, currentTurnID == turnID else { return stopped }
            if case .assistantDelta = event {} else { flushStreamingMessage() }
            switch event {
            case .assistantDelta(let delta):
                if var message = assistantMessage {
                    message.text += delta
                    assistantMessage = message
                    queueStreamingMessage(message)
                } else {
                    let message = ChatMessage(role: .assistant, text: delta)
                    assistantMessage = message
                    messages.append(message)
                    persistMessage(message)
                    // Text after a card: later receipts start a new card.
                    receiptMessage = nil
                }

            case .toolStarted(let name):
                activeToolName = name

            case .toolFinished(let activity):
                activeToolName = nil
                if var message = assistantMessage {
                    message.toolActivities.append(activity)
                    assistantMessage = message
                    replaceMessage(message)
                } else if var card = receiptMessage {
                    // Chips between merged receipt sections hang on the card itself.
                    card.toolActivities.append(activity)
                    receiptMessage = card
                    replaceMessage(card)
                    persistMessage(card, update: true)
                } else {
                    // Chip with no text yet: hang activities on an empty assistant message.
                    let message = ChatMessage(role: .assistant, text: "", toolActivities: [activity])
                    assistantMessage = message
                    messages.append(message)
                    persistMessage(message)
                }

            case .draftProduced(let draft):
                if let data = try? JSONEncoder().encode(draft),
                   let json = String(data: data, encoding: .utf8) {
                    let draftMessage = ChatMessage(
                        role: .assistant, kind: .draft, text: draft.title,
                        draftJSON: json, draftStatus: .pending
                    )
                    // The draft card becomes the latest message; further text
                    // deltas start a fresh bubble after it.
                    if let message = assistantMessage {
                        persistMessage(message, update: true)
                    }
                    assistantMessage = nil
                    receiptMessage = nil
                    messages.append(draftMessage)
                    persistMessage(draftMessage)
                    outcome.producedDraft = true
                }

            case .receiptProduced(let receipt):
                if var card = receiptMessage,
                   var existing = decodeReceipt(card),
                   existing.canMerge(receipt) {
                    existing.merge(receipt)
                    if let json = encode(existing) {
                        card.receiptJSON = json
                        card.text = existing.headline
                        receiptMessage = card
                        replaceMessage(card)
                        persistMessage(card, update: true)
                    }
                } else if let json = encode(receipt) {
                    if var message = assistantMessage, message.text.isEmpty {
                        // A chip-only bubble (tool ran before any text): turn it
                        // into the card so the chips sit on the receipt.
                        message.kind = .receipt
                        message.text = receipt.headline
                        message.receiptJSON = json
                        assistantMessage = nil
                        receiptMessage = message
                        replaceMessage(message)
                        persistMessage(message, update: true)
                    } else {
                        let card = ChatMessage(
                            role: .assistant, kind: .receipt, text: receipt.headline,
                            receiptJSON: json
                        )
                        // The card becomes the latest message; further text deltas
                        // start a fresh bubble after it.
                        if let message = assistantMessage {
                            persistMessage(message, update: true)
                        }
                        assistantMessage = nil
                        receiptMessage = card
                        messages.append(card)
                        persistMessage(card)
                    }
                }

            case .turnCompleted(let responseID, let text, _):
                outcome.reply = text
                if let message = assistantMessage {
                    persistMessage(message, update: true)
                }
                var updated = conversation
                updated.lastResponseID = responseID
                updated.updatedAt = Date()
                self.conversation = updated
                persistConversation(updated)

            case .failed(let message, let conversationExpired):
                if let partial = assistantMessage { persistMessage(partial, update: true) }
                if conversationExpired {
                    // Server-side state is gone (30-day TTL). Clear the pointer so
                    // the next send starts a fresh server conversation.
                    var updated = conversation
                    updated.lastResponseID = nil
                    self.conversation = updated
                    persistConversation(updated)
                }
                let errorBubble = ChatMessage(
                    role: .assistant, kind: .error,
                    text: conversationExpired
                        ? "This conversation expired on the server. Tap retry to continue in a fresh session."
                        : message
                )
                messages.append(errorBubble)
                outcome.failure = errorBubble.text
                // Later deltas must start a fresh bubble, never overwrite the error.
                assistantMessage = nil
                receiptMessage = nil
            }
        }

        guard !Task.isCancelled, currentTurnID == turnID else { return stopped }
        flushStreamingMessage()
        currentTurnID = nil
        currentTask = nil
        activeToolName = nil
        isStreaming = false
        return outcome
    }

    private func ensureConversation(firstMessage: String) async -> ChatConversation {
        if let conversation { return conversation }
        let title = String(firstMessage.prefix(60))
        let new = ChatConversation(title: title)
        conversation = new
        do {
            try await chatRepository.createConversation(new)
        } catch {
            if self.conversation?.id == new.id, !Task.isCancelled { errorMessage = error.localizedDescription }
        }
        return new
    }

    /// Replaces a message by id — never by positional index, which can go
    /// stale whenever the array shrinks.
    private func replaceMessage(_ message: ChatMessage) {
        guard let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        messages[index] = message
    }

    /// Publish at most twenty text updates per second, rather than relaying
    /// every token into SwiftUI layout and Markdown parsing. Boundaries flush
    /// synchronously so Stop, cards, errors and completion never lose text.
    private func queueStreamingMessage(_ message: ChatMessage) {
        pendingStreamingMessage = message
        guard streamingUpdateTask == nil else { return }
        let interval = streamingUpdateInterval
        streamingUpdateTask = Task { [weak self] in
            do { try await Task.sleep(for: interval) } catch { return }
            guard !Task.isCancelled else { return }
            self?.flushStreamingMessage()
        }
    }

    private func flushStreamingMessage() {
        streamingUpdateTask?.cancel()
        streamingUpdateTask = nil
        guard let message = pendingStreamingMessage else { return }
        pendingStreamingMessage = nil
        replaceMessage(message)
    }

    // MARK: - Persistence (fire-and-forget; chat must never block on disk)

    private func persistMessage(_ message: ChatMessage, update: Bool = false) {
        let repository = chatRepository
        if update {
            // Updates address the message by id — they must go through even
            // when the visible conversation has changed (e.g. draft accepted
            // while the user already started a new chat).
            Task { try? await repository.updateMessage(message) }
            return
        }
        guard let conversationID = conversation?.id else { return }
        Task { try? await repository.appendMessage(message, to: conversationID) }
    }

    private func persistConversation(_ conversation: ChatConversation) {
        let repository = chatRepository
        Task {
            try? await repository.updateConversation(conversation)
        }
    }

    private func draftNoun(_ draft: AIDraft) -> String {
        switch draft {
        case .exercise: return "exercise"
        case .template: return "template"
        case .plan: return "training plan"
        case .action: return "action"
        }
    }

    private func encode<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
