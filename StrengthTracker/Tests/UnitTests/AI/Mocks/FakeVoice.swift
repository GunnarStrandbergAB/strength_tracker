import Foundation
@testable import StrengthTrackerShared

/// A microphone the test speaks into. Each listening is "ready" at once; scripted
/// transcripts arrive right after, and more can be said with `say`.
@MainActor
final class FakeTranscriber: SpeechTranscribing {
    private(set) var listenings: [(language: VoiceLanguage, hints: [String], skipsSilence: Bool)] = []
    private(set) var finishCount = 0
    private(set) var cancelCount = 0
    var failure: VoiceError?
    /// What is heard in each listening, in order.
    var script: [[String]] = []
    private var continuation: AsyncThrowingStream<VoiceListeningEvent, Error>.Continuation?

    func listen(language: VoiceLanguage, hints: [String], skipsSilence: Bool) -> AsyncThrowingStream<VoiceListeningEvent, Error> {
        listenings.append((language, hints, skipsSilence))
        let (stream, continuation) = AsyncThrowingStream<VoiceListeningEvent, Error>.makeStream()
        if let failure {
            continuation.finish(throwing: failure)
            return stream
        }
        self.continuation = continuation
        continuation.yield(.ready)
        for text in script.isEmpty ? [] : script.removeFirst() {
            continuation.yield(.transcript(text))
        }
        return stream
    }

    func say(_ text: String) {
        continuation?.yield(.transcript(text))
    }

    func finish() {
        finishCount += 1
        continuation?.finish()
        continuation = nil
    }

    func cancel() {
        cancelCount += 1
        continuation?.finish()
        continuation = nil
    }
}

@MainActor
final class FakeSpeaker: SpeechSpeaking {
    private(set) var spoken: [(text: String, language: VoiceLanguage)] = []
    private(set) var stopCount = 0
    /// Speaking lasts until `stop()`, like a long reply.
    var holds = false
    private var waiting: CheckedContinuation<Void, Never>?

    func speak(_ text: String, language: VoiceLanguage) async {
        spoken.append((text, language))
        guard holds else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func stop() {
        stopCount += 1
        waiting?.resume()
        waiting = nil
    }
}

@MainActor
final class FakeAudioSession: VoiceAudioSessionManaging {
    private(set) var beginCount = 0
    private(set) var endCount = 0
    /// Whether other apps' music is turned down, after each change.
    private(set) var lowering: [Bool] = []
    var fails = false

    func begin(loweringOtherAudio: Bool) throws {
        if fails { throw VoiceError.unavailable }
        beginCount += 1
        lowering.append(loweringOtherAudio)
    }

    func lowerOtherAudio(_ lower: Bool) {
        if lowering.last != lower { lowering.append(lower) }
    }

    func end() {
        endCount += 1
    }
}

/// An agent whose answer takes a while, for turns that overlap or run out of time.
@MainActor
final class SlowAgent: AIAgentRunning {
    let delay: Duration
    let reply: String
    private(set) var runCount = 0

    init(delay: Duration, reply: String) {
        self.delay = delay
        self.reply = reply
    }

    func run(userText: String, contextNotes: [String], previousResponseID: String?, conversationID: UUID) -> AsyncStream<AgentEvent> {
        runCount += 1
        let delay = delay
        let reply = reply
        return AsyncStream { continuation in
            let task = Task {
                try? await Task.sleep(for: delay)
                continuation.yield(.assistantDelta(reply))
                continuation.yield(.turnCompleted(responseID: "slow", text: reply, activities: []))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
