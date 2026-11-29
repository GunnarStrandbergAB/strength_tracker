#if canImport(SwiftUI)
import SwiftUI
import StrengthTrackerShared

/// Takes the place of the text field while a voice exchange runs: the words as they
/// are heard, or what the assistant is doing with them.
struct VoiceStatusField: View {
    let voice: VoiceSessionController

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(STColors.primary)
                .symbolEffect(.variableColor.iterative, isActive: voice.phase == .listening || voice.phase == .speaking)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            Text(text)
                .font(.body)
                .foregroundStyle(hasWords ? STColors.textPrimary : STColors.textSecondary)
                .lineLimit(1...4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(STColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(voice.phase == .listening ? STColors.primary : STColors.border, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-voice-status")
    }

    private var hasWords: Bool { voice.phase == .listening && !voice.transcript.isEmpty }

    private var icon: String {
        switch voice.phase {
        case .speaking: "speaker.wave.2.fill"
        case .thinking: "ellipsis"
        case .idle, .preparing, .listening: "waveform"
        }
    }

    private var text: String {
        switch voice.phase {
        case .idle: ""
        case .preparing:
            voice.isDownloadingLanguage
                ? "Getting \(voice.language.displayName) ready. This takes a moment the first time."
                : "Starting…"
        case .listening: voice.transcript.isEmpty ? "Listening…" : voice.transcript
        case .thinking: "Working on it…"
        case .speaking: "Speaking…"
        }
    }
}

/// The round button beside the composer that starts and stops talking.
struct VoiceButton: View {
    let voice: VoiceSessionController
    let isStreaming: Bool
    let onStart: () -> Void

    var body: some View {
        Button(action: act) {
            Image(systemName: isListening ? "xmark" : "mic.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isEnabled ? (isListening ? STColors.textSecondary : STColors.primary) : STColors.textTertiary)
                .frame(width: 44, height: 44)
                .background(STColors.surface)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier("chat-voice")
    }

    private var isListening: Bool { voice.phase == .preparing || voice.phase == .listening }

    private var isEnabled: Bool {
        switch voice.phase {
        case .idle: !isStreaming
        case .preparing, .listening, .speaking: true
        case .thinking: false
        }
    }

    private var label: String {
        switch voice.phase {
        case .preparing, .listening: "Stop listening"
        case .speaking: "Interrupt and talk"
        case .idle, .thinking: "Talk to the assistant"
        }
    }

    private func act() {
        if isListening {
            voice.cancel()
        } else {
            onStart()
            voice.startListening()
        }
    }
}

/// What the voice settings are called, in the chat's menu and in Settings alike.
enum VoiceSettingText {
    static let handsFree = "Hands-free"
    static let handsFreeDetail = "Listen again after each answer"
    static let staysOpen = "Keep the microphone open"
    static let staysOpenDetail = "Wait for you instead of closing after \(VoiceSessionController.silenceLimitSeconds) seconds of silence"
    static let speaksReplies = "Read answers aloud"
}

/// The voice choices, in the chat's toolbar.
struct VoiceSettingsMenu: View {
    @Bindable var voice: VoiceSessionController

    var body: some View {
        Menu {
            Picker("Language", selection: $voice.language) {
                ForEach(VoiceLanguage.allCases) { language in
                    Text(language.displayName).tag(language)
                }
            }
            Toggle(isOn: $voice.keepsListening) {
                Text(VoiceSettingText.handsFree)
                Text(VoiceSettingText.handsFreeDetail)
            }
            Toggle(isOn: $voice.staysOpen) {
                Text(VoiceSettingText.staysOpen)
                Text(VoiceSettingText.staysOpenDetail)
            }
            Toggle(VoiceSettingText.speaksReplies, isOn: $voice.speaksReplies)
        } label: {
            Image(systemName: "waveform")
                .font(.system(size: 15))
                .foregroundStyle(STColors.textSecondary)
        }
        .accessibilityLabel("Voice settings")
        .accessibilityIdentifier("chat-voice-settings")
    }
}

/// The same choices as a section of the app's Settings.
struct VoiceSettingsSection: View {
    @Bindable var voice: VoiceSessionController

    var body: some View {
        Section {
            Picker("Language", selection: $voice.language) {
                ForEach(VoiceLanguage.allCases) { language in
                    Text(language.displayName).tag(language)
                }
            }
            toggle(VoiceSettingText.handsFree, VoiceSettingText.handsFreeDetail, isOn: $voice.keepsListening)
                .accessibilityIdentifier("settings-voice-hands-free")
            toggle(VoiceSettingText.staysOpen, VoiceSettingText.staysOpenDetail, isOn: $voice.staysOpen)
                .accessibilityIdentifier("settings-voice-stays-open")
            Toggle(VoiceSettingText.speaksReplies, isOn: $voice.speaksReplies)
        } header: {
            Text("Voice")
        } footer: {
            Text("Talk to the assistant with the microphone button in the chat. A pause sends what you said. "
                + "An open microphone also hears other people and music, and stays on until you stop it or close the chat.")
        }
    }

    private func toggle(_ title: String, _ detail: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(STColors.textSecondary)
            }
        }
    }
}
#endif
