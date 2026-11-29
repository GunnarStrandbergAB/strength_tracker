import Testing
import Foundation
@testable import StrengthTrackerShared

/// Talking to the assistant, with a scripted microphone, voice and agent.
@Suite("Voice session")
@MainActor
struct VoiceSessionTests {
    private struct Rig {
        let voice: VoiceSessionController
        let chat: AIChatViewModel
        let agent: MockAIAgent
        let transcriber: FakeTranscriber
        let speaker: FakeSpeaker
        let audio: FakeAudioSession
        let defaults: UserDefaults
    }

    private func reply(_ text: String) -> [AgentEvent] {
        [.assistantDelta(text), .turnCompleted(responseID: "r", text: text, activities: [])]
    }

    /// Short waits, so a pause in speech is a few hundredths of a second.
    private func makeRig(
        script: [[AgentEvent]] = [],
        heard: [[String]] = [],
        pause: Duration = .milliseconds(30),
        wait: Duration = .milliseconds(120),
        defaults: UserDefaults? = nil
    ) -> Rig {
        let agent = MockAIAgent(script: script)
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(),
            userPreferencesService: UserPreferencesService())
        let transcriber = FakeTranscriber()
        transcriber.script = heard
        let speaker = FakeSpeaker()
        let audio = FakeAudioSession()
        let store = defaults ?? UserDefaults(suiteName: "voice-tests-\(UUID().uuidString)")!
        let voice = VoiceSessionController(chat: chat, transcriber: transcriber, speaker: speaker, audio: audio,
            defaults: store, pauseBeforeSending: pause, waitForSpeech: wait)
        voice.language = .english
        return Rig(voice: voice, chat: chat, agent: agent, transcriber: transcriber, speaker: speaker, audio: audio, defaults: store)
    }

    private func wait(_ what: String, until condition: () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition(), "Timed out waiting for: \(what)")
    }

    private func settle() async {
        try? await Task.sleep(for: .milliseconds(60))
    }

    @Test("What is said is sent after a pause, and the reply is read aloud")
    func spokenTurn() async {
        let rig = makeRig(script: [reply("Logged **8 reps** at 100 kg.")], heard: [["log eight", "log eight reps at one hundred"]])

        rig.voice.startListening()
        #expect(rig.voice.isActive)
        await wait("the reply to be spoken") { rig.speaker.spoken.count == 1 }
        await wait("the exchange to end") { rig.voice.phase == .idle }

        #expect(rig.agent.runs.map(\.userText) == ["log eight reps at one hundred"])
        let note = rig.agent.runs[0].contextNotes.last ?? ""
        #expect(note.contains("Voice mode"))
        #expect(note.contains("Answer in English."))
        #expect(rig.speaker.spoken[0].text == "Logged 8 reps at 100 kg.", "Markdown is not read out")
        #expect(rig.speaker.spoken[0].language == .english)
        #expect(rig.transcriber.finishCount == 1, "The pause closed the microphone once")
        #expect(rig.transcriber.listenings.count == 1, "Without hands-free the microphone stays closed afterwards")
        #expect(!rig.transcriber.listenings[0].skipsSilence)
        #expect(rig.audio.lowering == [true], "Music is turned down for the whole short exchange")
        #expect(rig.audio.beginCount == 1)
        #expect(rig.audio.endCount == 1, "The audio route is handed back")
        #expect(rig.chat.messages.map(\.role) == [.user, .assistant], "The spoken turn is an ordinary chat turn")
    }

    @Test("Saying nothing closes the microphone and sends nothing")
    func nothingSaid() async {
        let rig = makeRig()

        rig.voice.startListening()
        await wait("the microphone to open") { rig.transcriber.listenings.count == 1 }
        await wait("the exchange to end") { rig.voice.phase == .idle }

        #expect(rig.agent.runs.isEmpty)
        #expect(rig.speaker.spoken.isEmpty)
        #expect(rig.transcriber.finishCount == 1)
        #expect(rig.audio.endCount == 1)
    }

    @Test("Hands-free listens again after the answer, and stops when nothing more is said")
    func handsFree() async {
        let rig = makeRig(script: [reply("Squat is next."), reply("Three sets.")], heard: [["what is next"], ["how many sets"], []])
        rig.voice.keepsListening = true

        rig.voice.startListening()
        await wait("the exchange to end") { rig.voice.phase == .idle && rig.transcriber.listenings.count == 3 }

        #expect(rig.agent.runs.map(\.userText) == ["what is next", "how many sets"])
        #expect(rig.speaker.spoken.map(\.text) == ["Squat is next.", "Three sets."])
        #expect(rig.audio.beginCount == 1, "One exchange holds the audio route throughout")
        #expect(rig.audio.endCount == 1)
    }

    @Test("A microphone kept open waits past the silence limit, and still sends after a pause")
    func staysOpen() async {
        let rig = makeRig(script: [reply("Squat is next.")], wait: .milliseconds(40))
        rig.voice.staysOpen = true

        rig.voice.startListening()
        await wait("listening") { rig.voice.phase == .listening }
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.voice.phase == .listening, "Silence does not close it")
        #expect(rig.transcriber.finishCount == 0)
        #expect(rig.transcriber.listenings[0].skipsSilence, "Silence is skipped to save battery")
        #expect(rig.audio.lowering == [false], "Music keeps its volume while the microphone waits")

        rig.transcriber.say("what is next")
        await wait("the exchange to end") { rig.voice.phase == .idle }

        #expect(rig.agent.runs.map(\.userText) == ["what is next"])
        #expect(rig.speaker.spoken.map(\.text) == ["Squat is next."])
        #expect(rig.audio.lowering == [false, true], "Music is turned down for the spoken reply")
        #expect(rig.transcriber.listenings.count == 1, "Without hands-free it does not open again")
    }

    @Test("Hands-free with the microphone kept open goes on until it is stopped")
    func openConversation() async {
        let rig = makeRig(script: [reply("Squat is next."), reply("Three sets.")], heard: [["what is next"], ["how many sets"]],
            wait: .milliseconds(40))
        rig.voice.keepsListening = true
        rig.voice.staysOpen = true

        rig.voice.startListening()
        await wait("the third listening") { rig.transcriber.listenings.count == 3 && rig.voice.phase == .listening }
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.voice.phase == .listening, "It waits for the next question")
        #expect(rig.agent.runs.count == 2)
        #expect(rig.audio.lowering == [false, true, false, true, false], "Music returns between the replies")

        rig.voice.cancel()
        #expect(rig.voice.phase == .idle)
        #expect(rig.audio.endCount == 1)
    }

    @Test("Turning the open microphone off while it waits brings the silence limit back")
    func staysOpenChangedWhileListening() async {
        let rig = makeRig(wait: .milliseconds(60))
        rig.voice.staysOpen = true

        rig.voice.startListening()
        await wait("listening") { rig.voice.phase == .listening }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(rig.voice.phase == .listening)

        rig.voice.staysOpen = false
        await wait("the microphone to close") { rig.voice.phase == .idle }
        #expect(rig.agent.runs.isEmpty)
    }

    @Test("Cancelling while listening sends nothing")
    func cancelWhileListening() async {
        let rig = makeRig(pause: .seconds(5), wait: .seconds(5))

        rig.voice.startListening()
        await wait("listening") { rig.voice.phase == .listening }
        rig.transcriber.say("log ten")
        await wait("the words to show") { rig.voice.transcript == "log ten" }
        rig.voice.cancel()
        #expect(rig.voice.phase == .idle)
        #expect(rig.voice.transcript.isEmpty)
        await settle()

        #expect(rig.agent.runs.isEmpty)
        #expect(rig.transcriber.cancelCount == 1)
        #expect(rig.audio.endCount == 1)
    }

    @Test("Send now does not wait for a pause")
    func sendNow() async {
        let rig = makeRig(script: [reply("Done.")], pause: .seconds(5), wait: .seconds(5))

        rig.voice.startListening()
        await wait("listening") { rig.voice.phase == .listening }
        rig.voice.sendNow()
        #expect(rig.transcriber.finishCount == 0, "There is nothing to send yet")
        rig.transcriber.say("finish the workout")
        await wait("the words to show") { rig.voice.transcript == "finish the workout" }
        rig.voice.sendNow()
        await wait("the exchange to end") { rig.voice.phase == .idle }

        #expect(rig.agent.runs.map(\.userText) == ["finish the workout"])
    }

    @Test("Talking over a reply stops the voice and listens once more")
    func interrupt() async {
        let rig = makeRig(script: [reply("A long answer."), reply("Short.")], heard: [["first"], ["second"]])
        rig.speaker.holds = true

        rig.voice.startListening()
        await wait("the first reply") { rig.voice.phase == .speaking }
        rig.voice.startListening()
        await wait("the second reply") { rig.speaker.spoken.count == 2 && rig.voice.phase == .speaking }
        #expect(rig.agent.runs.map(\.userText) == ["first", "second"])
        #expect(rig.transcriber.listenings.count == 2)

        rig.voice.cancel()
        #expect(rig.voice.phase == .idle)
        await settle()
        #expect(rig.transcriber.listenings.count == 2, "Stopping the voice does not open the microphone")
        #expect(rig.audio.endCount == 1)
    }

    @Test("A failed turn is said so, and hands-free stops")
    func failedTurn() async {
        let rig = makeRig(script: [[.failed(message: "The network is down.", conversationExpired: false)]], heard: [["what is next"]])
        rig.voice.keepsListening = true

        rig.voice.startListening()
        await wait("the exchange to end") { rig.voice.phase == .idle && !rig.speaker.spoken.isEmpty }

        #expect(rig.speaker.spoken.map(\.text) == ["Something went wrong. Look at the screen."])
        #expect(rig.transcriber.listenings.count == 1)
    }

    @Test("A refused microphone is explained and leaves nothing running")
    func microphoneDenied() async {
        let rig = makeRig()
        rig.transcriber.failure = .microphoneDenied

        rig.voice.startListening()
        await wait("the error") { rig.voice.errorMessage != nil }

        #expect(rig.voice.errorMessage == VoiceError.microphoneDenied.message)
        #expect(rig.voice.phase == .idle)
        #expect(rig.audio.endCount == 1)
        #expect(rig.agent.runs.isEmpty)
    }

    @Test("Swedish is heard, answered and spoken in Swedish, with the workout's exercises as hints")
    func swedish() async {
        let rig = makeRig(script: [reply("Nästa övning är knäböj, 3 × 5.")], heard: [["vilken övning kommer sen"]])
        rig.voice.language = .swedish
        rig.voice.hintProvider = { ["Bench Press", "Squat"] }

        rig.voice.startListening()
        await wait("the exchange to end") { rig.voice.phase == .idle && !rig.speaker.spoken.isEmpty }

        #expect(rig.transcriber.listenings[0].language == .swedish)
        #expect(rig.transcriber.listenings[0].hints == ["Bench Press", "Squat"])
        #expect(rig.agent.runs[0].contextNotes.last?.contains("Answer in Swedish.") == true)
        #expect(rig.speaker.spoken[0].language == .swedish)
        #expect(rig.speaker.spoken[0].text == "Nästa övning är knäböj, 3 gånger 5.")
    }

    @Test("With reading aloud off, the reply stays on the screen")
    func silentReplies() async {
        let rig = makeRig(script: [reply("Done.")], heard: [["log it"]])
        rig.voice.speaksReplies = false

        rig.voice.startListening()
        await wait("the exchange to end") { rig.voice.phase == .idle && rig.agent.runs.count == 1 }

        #expect(rig.speaker.spoken.isEmpty)
        #expect(rig.chat.messages.last?.text == "Done.")
    }

    @Test("A card without words is announced")
    func cardOnly() async {
        let draft = AIDraft.exercise(Exercise(id: UUID(), name: "Cable Fly", primaryMuscleGroup: .chest,
            secondaryMuscleGroups: [], category: .cable, exerciseType: .weightedReps, instructions: nil,
            isCustom: true, isArchived: false))
        let rig = makeRig(script: [[.draftProduced(draft), .turnCompleted(responseID: "r", text: "", activities: [])]],
            heard: [["make a cable fly exercise"]])

        rig.voice.startListening()
        await wait("the exchange to end") { rig.voice.phase == .idle && !rig.speaker.spoken.isEmpty }

        #expect(rig.speaker.spoken.map(\.text) == ["There is a proposal on the screen for you to review."])
    }

    @Test("A shortcut's request starts listening when the chat appears, unless it has gone stale")
    func shortcutRequest() async {
        let rig = makeRig(pause: .seconds(5), wait: .seconds(5))

        rig.voice.chatDidAppear()
        #expect(rig.voice.phase == .idle, "Opening the chat by hand does not open the microphone")

        rig.voice.requestConversation()
        #expect(rig.voice.conversationRequests == 1)
        rig.voice.chatDidAppear()
        #expect(rig.voice.isActive)
        await wait("listening") { rig.voice.phase == .listening }
        rig.voice.cancel()

        rig.voice.requestConversation(now: Date(timeIntervalSinceNow: -60))
        rig.voice.chatDidAppear()
        #expect(rig.voice.phase == .idle)
        rig.voice.chatDidAppear()
        #expect(rig.voice.phase == .idle, "A request is used once")
    }

    @Test("The voice choices are remembered")
    func preferences() {
        let first = makeRig()
        #expect(first.voice.speaksReplies, "Reading aloud starts on")
        #expect(!first.voice.keepsListening, "Hands-free starts off")
        #expect(!first.voice.staysOpen, "The microphone closes on silence until asked to stay open")
        first.voice.language = .swedish
        first.voice.keepsListening = true
        first.voice.staysOpen = true
        first.voice.speaksReplies = false

        let agent = MockAIAgent()
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(), userPreferencesService: UserPreferencesService())
        let second = VoiceSessionController(chat: chat, transcriber: FakeTranscriber(), speaker: FakeSpeaker(),
            audio: FakeAudioSession(), defaults: first.defaults)
        #expect(second.language == .swedish)
        #expect(second.keepsListening)
        #expect(second.staysOpen)
        #expect(!second.speaksReplies)
        #expect(VoiceLanguage.preferred(from: ["sv-SE", "en-US"]) == .swedish)
        #expect(VoiceLanguage.preferred(from: ["de-DE"]) == .english)
    }

    // MARK: - The chat turn behind it

    @Test("A waited-for turn reports its reply, and its note travels with that turn only")
    func waitedTurn() async {
        let agent = MockAIAgent(script: [reply("Hi."), reply("Again.")])
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(), userPreferencesService: UserPreferencesService())
        chat.contextNoteProvider = { "[App state]" }

        let outcome = await chat.ask("hello", turnNote: "[Voice]")
        #expect(outcome == ChatTurnOutcome(reply: "Hi."))
        #expect(agent.runs[0].contextNotes == ["[App state]", "[Voice]"])
        #expect(!chat.isStreaming)

        _ = await chat.ask("typed")
        #expect(agent.runs[1].contextNotes == ["[App state]"])
        #expect(await chat.ask("   ") == nil, "Nothing to send")
    }

    @Test("A second turn is refused while one runs, and a stopped turn says so")
    func overlappingTurns() async {
        let agent = SlowAgent(delay: .milliseconds(150), reply: "Later.")
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(), userPreferencesService: UserPreferencesService())

        async let first = chat.ask("one")
        await wait("the first turn to start") { chat.isStreaming }
        #expect(await chat.ask("two") == nil)
        chat.stop()
        #expect(await first?.wasStopped == true)
        #expect(agent.runCount == 1)
    }

    // MARK: - Answers for Siri

    @Test("A question through Siri gets the reply as plain words, in the same chat")
    func siriAnswer() async {
        let agent = MockAIAgent(script: [reply("Your squat is **up 5 kg** this month.")])
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(), userPreferencesService: UserPreferencesService())
        let service = SpokenAnswerService(chat: chat, isAvailable: { true }, language: { .english })

        let answer = await service.answer("how is my squat going")

        #expect(answer == "Your squat is up 5 kg this month.")
        #expect(agent.runs[0].contextNotes.last?.contains("Answer in the language of the user's message.") == true)
        #expect(chat.messages.map(\.text) == ["how is my squat going", "Your squat is **up 5 kg** this month."])
    }

    @Test("Without a key Siri is told how to set the assistant up, and nothing is sent")
    func siriNotSetUp() async {
        let agent = MockAIAgent()
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(), userPreferencesService: UserPreferencesService())
        let service = SpokenAnswerService(chat: chat, isAvailable: { false }, language: { .english })

        let answer = await service.answer("how is my squat going")

        #expect(answer.contains("not set up"))
        #expect(agent.runs.isEmpty)
    }

    @Test("An answer that takes too long is left for the chat")
    func siriTimeout() async {
        let agent = SlowAgent(delay: .milliseconds(200), reply: "Here it is.")
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(), userPreferencesService: UserPreferencesService())
        let service = SpokenAnswerService(chat: chat, isAvailable: { true }, timeout: .milliseconds(40), language: { .english })

        let answer = await service.answer("summarize my month")
        #expect(answer.contains("longer than Siri allows"))

        await wait("the turn to finish anyway") { chat.messages.last?.text == "Here it is." }
        #expect(!chat.isStreaming)
    }

    @Test("A failed turn through Siri says so")
    func siriFailure() async {
        let agent = MockAIAgent(script: [[.failed(message: "No network.", conversationExpired: false)]])
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(), userPreferencesService: UserPreferencesService())
        let service = SpokenAnswerService(chat: chat, isAvailable: { true }, language: { .swedish })

        #expect(await service.answer("hur går det") == "Något gick fel. Öppna HellBentIron för att se mer.")
    }

    // MARK: - Words for a voice

    @Test("Markdown, tables, links and symbols are turned into sentences")
    func spokenText() {
        let reply = """
        ## Today
        **Logged** 8 reps × 100 kg on *Bench Press* 💪

        - Next: Squat, 3x5
        1. Then [the guide](https://example.com/guide)

        | Lift | Now |
        |---|---|
        | Squat | 100 kg → 105 kg |
        """
        #expect(SpokenText.plain(reply) == "Today. Logged 8 reps times 100 kg on Bench Press. Next: Squat, 3 times 5. "
            + "Then the guide. Lift, Now. Squat, 100 kg to 105 kg.")
        #expect(SpokenText.plain("Klart: 3 × 10") == "Klart: 3 times 10.")
        #expect(SpokenText.plain("Klart: 3 × 10", language: .swedish) == "Klart: 3 gånger 10.")
        #expect(SpokenText.plain("Half done\n\n*(stopped)*") == "Half done.")
        #expect(SpokenText.plain("```\ncode\n```").isEmpty)
        #expect(SpokenText.plain("Add 2.5 kg next time.") == "Add 2.5 kg next time.")
    }

    @Test("A long reply is cut at a sentence")
    func clipping() {
        #expect(SpokenText.clipped("Short.") == nil)
        let long = "First sentence here. Second sentence here. " + String(repeating: "word ", count: 40)
        #expect(SpokenText.clipped(long, limit: 60) == "First sentence here. Second sentence here.")
        #expect(SpokenText.clipped(String(repeating: "a", count: 50), limit: 20) == String(repeating: "a", count: 20) + ".")
    }
}
