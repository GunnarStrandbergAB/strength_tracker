#if canImport(UIKit)
import XCTest
import SwiftUI
@testable import StrengthTracker
@testable import StrengthTrackerShared

/// The chat screen through one spoken exchange, rendered with a scripted microphone.
@MainActor
final class VoiceChatRenderingTests: XCTestCase {
    func testTheChatShowsEachStepOfASpokenExchange() async throws {
        let reply = "Logged 8 reps at 100 kg on Bench Press. Two sets left."
        let agent = MockAIAgent(script: [[.assistantDelta(reply), .turnCompleted(responseID: "r", text: reply, activities: [])]])
        let chat = AIChatViewModel(agent: agent, chatRepository: InMemoryChatRepository(), userPreferencesService: UserPreferencesService())
        let transcriber = FakeTranscriber()
        let speaker = FakeSpeaker()
        speaker.holds = true
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "voice-render-\(UUID().uuidString)"))
        let voice = VoiceSessionController(chat: chat, transcriber: transcriber, speaker: speaker, audio: FakeAudioSession(),
            defaults: defaults, pauseBeforeSending: .seconds(30), waitForSpeech: .seconds(30))
        voice.language = .english

        let host = UIHostingController(rootView: AIChatView(viewModel: chat, userPreferencesService: UserPreferencesService(), voice: voice))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func settle() async throws {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(400))
        }
        func capture(_ name: String) {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        try await settle()
        XCTAssertEqual(voice.phase, .idle, "Opening the chat does not open the microphone")
        capture("voice-chat-1-idle")

        voice.startListening()
        try await settle()
        XCTAssertEqual(voice.phase, .listening)
        capture("voice-chat-2-listening")

        transcriber.say("Log eight reps at one hundred kilos on the bench press")
        try await settle()
        XCTAssertEqual(voice.transcript, "Log eight reps at one hundred kilos on the bench press")
        capture("voice-chat-3-heard")

        voice.sendNow()
        try await settle()
        XCTAssertEqual(voice.phase, .speaking)
        XCTAssertEqual(speaker.spoken.map(\.text), [reply])
        XCTAssertEqual(chat.messages.map(\.text), ["Log eight reps at one hundred kilos on the bench press", reply])
        capture("voice-chat-4-speaking")

        voice.cancel()
        try await settle()
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertEqual(speaker.stopCount, 1)

        // The same choices in the app's Settings.
        voice.keepsListening = true
        voice.staysOpen = true
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            Form { VoiceSettingsSection(voice: voice) }
                .scrollContentBackground(.hidden)
                .background(STColors.background)
        }.preferredColorScheme(.dark))
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 520)
        window.rootViewController?.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        capture("voice-settings")
    }
}
#endif
