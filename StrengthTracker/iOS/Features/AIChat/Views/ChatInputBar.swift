#if canImport(SwiftUI)
import SwiftUI
import StrengthTrackerShared

struct ChatInputBar: View {
    @Binding var text: String
    let isStreaming: Bool
    @FocusState.Binding var isFocused: Bool
    /// Talking to the assistant; nil where this iPhone cannot transcribe speech.
    var voice: VoiceSessionController? = nil
    let onSend: () -> Void
    let onStop: () -> Void
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    private var maximumLines: Int {
        verticalSizeClass == .compact ? 2 : (typeSize.isAccessibilitySize ? 3 : 5)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            if let voice, voice.isActive {
                VoiceStatusField(voice: voice)
            } else {
                textField
            }

            if let voice {
                VoiceButton(voice: voice, isStreaming: isStreaming) { isFocused = false }
            }

            Button(action: primaryAction) {
                Image(systemName: primaryIcon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(primaryIsEnabled ? .black : STColors.textTertiary)
                    .frame(width: 44, height: 44)
                    .background(primaryIsEnabled ? STColors.primary : STColors.surface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!primaryIsEnabled)
            .accessibilityLabel(primaryLabel)
            .accessibilityIdentifier("chat-send-or-stop")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(STColors.background)
        .overlay(alignment: .top) { STColors.border.frame(height: 1) }
    }

    private var textField: some View {
        TextField("Message", text: $text,
            prompt: Text("Ask about your training…").foregroundStyle(STColors.textSecondary), axis: .vertical)
            .font(.body)
            .foregroundStyle(STColors.textPrimary)
            .tint(STColors.primary)
            .lineLimit(1...maximumLines)
            .focused($isFocused)
            .accessibilityLabel("Message to AI assistant")
            .accessibilityIdentifier("chat-message-input")
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(STColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(STColors.border, lineWidth: 1)
            )
    }

    /// While the microphone is open the round button sends what was heard so far;
    /// while a reply is read aloud it stops the voice.
    private var voicePhase: VoiceSessionController.Phase { voice?.phase ?? .idle }

    private var primaryIcon: String {
        switch voicePhase {
        case .preparing, .listening: "arrow.up"
        case .speaking: "stop.fill"
        case .idle, .thinking: isStreaming ? "stop.fill" : "arrow.up"
        }
    }

    private var primaryIsEnabled: Bool {
        switch voicePhase {
        case .preparing: false
        case .listening: voice?.transcript.isEmpty == false
        case .speaking: true
        case .idle, .thinking: canSend || isStreaming
        }
    }

    private var primaryLabel: String {
        switch voicePhase {
        case .preparing, .listening: "Send what was heard"
        case .speaking: "Stop speaking"
        case .idle, .thinking: isStreaming ? "Stop response" : "Send message"
        }
    }

    private func primaryAction() {
        switch voicePhase {
        case .preparing, .listening: voice?.sendNow()
        case .speaking: voice?.cancel()
        case .idle, .thinking: isStreaming ? onStop() : onSend()
        }
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
#endif
