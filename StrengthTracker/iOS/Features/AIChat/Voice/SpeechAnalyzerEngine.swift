@preconcurrency import AVFoundation
import Speech

/// A microphone buffer on its way to the transcriber. Each buffer is handed over once
/// and never touched again by the sender.
struct AudioChunk: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

/// Turns audio into a running transcript with Apple's on-device speech models.
///
/// English runs on the newer `SpeechTranscriber`. Languages it does not cover, Swedish
/// among them, fall back to `DictationTranscriber`, the model behind keyboard dictation.
/// Nothing here touches the microphone or the audio session, so the same code can be
/// fed from a file.
@available(iOS 26, macOS 26, *)
enum SpeechAnalyzerEngine {
    enum Event: Sendable, Equatable {
        /// The language's model is being downloaded; this can take a while the first time.
        case downloadingLanguage
        /// Audio is being analyzed from here on.
        case ready
        /// Everything heard so far.
        case transcript(String)
    }

    enum Failure: Error, Equatable {
        case unsupportedLanguage
        case noAudioFormat
        case conversionFailed
    }

    /// The stream ends after `audio` ends, with the settled transcript as its last event.
    /// Cancelling the consumer stops the analysis at once.
    ///
    /// - Parameter skipsSilence: For a microphone that waits a long time for speech:
    ///   the audio is only transcribed while someone is talking, which saves battery.
    static func transcribe(locale: Locale, hints: [String], skipsSilence: Bool = false,
        audio: AsyncStream<AudioChunk>) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await run(locale: locale, hints: hints, skipsSilence: skipsSilence, audio: audio) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Whether either model can transcribe this language on this device.
    static func supports(_ locale: Locale) async -> Bool {
        if SpeechTranscriber.isAvailable, await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil { return true }
        return await DictationTranscriber.supportedLocale(equivalentTo: locale) != nil
    }

    private static func run(locale: Locale, hints: [String], skipsSilence: Bool, audio: AsyncStream<AudioChunk>,
        emit: @escaping @Sendable (Event) -> Void) async throws {
        if SpeechTranscriber.isAvailable, let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            let module = SpeechTranscriber(locale: match, transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
            try await analyze(module, hints: hints, skipsSilence: skipsSilence, audio: audio, emit: emit) { $0.text }
        } else if let match = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            let module = DictationTranscriber(locale: match, contentHints: [.shortForm],
                transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults, .frequentFinalization],
                attributeOptions: [])
            try await analyze(module, hints: hints, skipsSilence: skipsSilence, audio: audio, emit: emit) { $0.text }
        } else {
            throw Failure.unsupportedLanguage
        }
    }

    private static func analyze<Module: SpeechModule>(_ module: Module, hints: [String], skipsSilence: Bool,
        audio: AsyncStream<AudioChunk>, emit: @escaping @Sendable (Event) -> Void,
        text: @escaping @Sendable (Module.Result) -> AttributedString) async throws {
        // The detector gates the transcriber, so silence costs next to nothing.
        let modules: [any SpeechModule] = skipsSilence ? [SpeechDetector(), module] : [module]
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            emit(.downloadingLanguage)
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw Failure.noAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        if !hints.isEmpty {
            // Names the user is likely to say, such as the exercises of the workout.
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            try await analyzer.setContext(context)
        }
        let (inputs, input) = AsyncStream<AnalyzerInput>.makeStream()
        try await analyzer.start(inputSequence: inputs)
        emit(.ready)

        // Settled text only grows; the part still being worked out replaces itself.
        let reader = Task {
            var settled = ""
            for try await result in module.results {
                let piece = String(text(result).characters)
                if result.isFinal {
                    settled += piece
                    emit(.transcript(settled.trimmingCharacters(in: .whitespacesAndNewlines)))
                } else {
                    emit(.transcript((settled + piece).trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
        }

        let converter = BufferConverter(to: format)
        do {
            for await chunk in audio {
                input.yield(AnalyzerInput(buffer: try converter.convert(chunk.buffer)))
            }
        } catch {
            input.finish()
            reader.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
        input.finish()
        if Task.isCancelled {
            reader.cancel()
            await analyzer.cancelAndFinishNow()
            return
        }
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        try await reader.value
    }
}

/// Resamples microphone buffers to the format the speech model asks for.
private final class BufferConverter {
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?

    init(to target: AVAudioFormat) {
        self.target = target
    }

    func convert(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        if buffer.format == target { return buffer }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            // Each buffer is converted on its own; priming would drop the start of every one.
            converter?.primeMethod = .none
        }
        guard let converter else { throw SpeechAnalyzerFormatError() }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { throw SpeechAnalyzerFormatError() }
        var failure: NSError?
        var handedOver = false
        let status = converter.convert(to: output, error: &failure) { _, inputStatus in
            if handedOver {
                inputStatus.pointee = .noDataNow
                return nil
            }
            handedOver = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw failure ?? SpeechAnalyzerFormatError() }
        return output
    }
}

private struct SpeechAnalyzerFormatError: Error {}
