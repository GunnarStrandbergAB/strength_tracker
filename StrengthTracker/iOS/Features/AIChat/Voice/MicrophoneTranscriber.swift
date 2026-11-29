#if canImport(UIKit)
@preconcurrency import AVFoundation
import StrengthTrackerShared

/// The phone's microphone, transcribed on the device.
@available(iOS 26, *)
@MainActor
final class MicrophoneTranscriber: SpeechTranscribing {
    /// A new engine for every listening: an engine keeps the input format it first saw,
    /// and tapping it after the route changed (headphones connected, say) would trap.
    private var engine: AVAudioEngine?
    private var feed: AsyncStream<AudioChunk>.Continuation?
    private var pump: Task<Void, Never>?
    private var routeObserver: (any NSObjectProtocol)?
    /// Counts listenings, so one that was replaced cannot close its successor's microphone.
    private var listening = 0

    func listen(language: VoiceLanguage, hints: [String], skipsSilence: Bool) -> AsyncThrowingStream<VoiceListeningEvent, Error> {
        cancel()
        listening += 1
        let mine = listening
        let (events, output) = AsyncThrowingStream<VoiceListeningEvent, Error>.makeStream()
        pump = Task { [weak self] in
            do {
                guard await AVAudioApplication.requestRecordPermission() else { throw VoiceError.microphoneDenied }
                guard await SpeechAnalyzerEngine.supports(language.locale) else { throw VoiceError.unsupportedLanguage }
                let (audio, feed) = AsyncStream<AudioChunk>.makeStream()
                let transcription = SpeechAnalyzerEngine.transcribe(locale: language.locale, hints: hints,
                    skipsSilence: skipsSilence, audio: audio)
                for try await event in transcription {
                    switch event {
                    case .downloadingLanguage:
                        output.yield(.downloadingLanguage)
                    case .ready:
                        // Opened only now, so nothing is recorded while a model downloads.
                        guard let self, !Task.isCancelled, self.listening == mine else { break }
                        try self.openMicrophone(into: feed)
                        output.yield(.ready)
                    case .transcript(let text):
                        output.yield(.transcript(text))
                    }
                }
                if let self, self.listening == mine { self.closeMicrophone() }
                output.finish()
            } catch {
                if let self, self.listening == mine { self.closeMicrophone() }
                output.finish(throwing: Self.voiceError(for: error))
            }
        }
        return events
    }

    func finish() {
        guard let feed else {
            // Nothing was recorded yet, so there is nothing to wait for.
            cancel()
            return
        }
        closeMicrophone()
        feed.finish()
        self.feed = nil
    }

    func cancel() {
        pump?.cancel()
        pump = nil
        closeMicrophone()
        feed?.finish()
        feed = nil
    }

    private func openMicrophone(into feed: AsyncStream<AudioChunk>.Continuation) throws {
        closeMicrophone()
        let engine = AVAudioEngine()
        self.engine = engine
        self.feed = feed
        do {
            try capture(with: engine, into: feed)
        } catch {
            closeMicrophone()
            throw error
        }
        // Headphones connecting or disconnecting stops the engine and changes its
        // format. An open microphone can wait for minutes, so it has to survive that.
        routeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.audioRouteChanged() }
        }
    }

    private func capture(with engine: AVAudioEngine, into feed: AsyncStream<AudioChunk>.Continuation) throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceError.unavailable }
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: Self.tap(into: feed))
        engine.prepare()
        try engine.start()
    }

    private func audioRouteChanged() {
        guard let engine, let feed else { return }
        do {
            try capture(with: engine, into: feed)
        } catch {
            // No usable microphone on the new route: hand over what was heard.
            finish()
        }
    }

    private func closeMicrophone() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        self.engine = nil
    }

    /// The tap runs on an audio thread. Built outside the main actor so the closure does
    /// not inherit it, which would trap the first time audio arrives.
    nonisolated private static func tap(into feed: AsyncStream<AudioChunk>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            // The engine owns the buffer it passes in, so the transcriber gets a copy.
            guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
            copy.frameLength = buffer.frameLength
            let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for (from, to) in zip(source, target) {
                guard let fromData = from.mData, let toData = to.mData else { continue }
                memcpy(toData, fromData, Int(min(from.mDataByteSize, to.mDataByteSize)))
            }
            feed.yield(AudioChunk(buffer: copy))
        }
    }

    nonisolated private static func voiceError(for error: Error) -> VoiceError {
        if let error = error as? VoiceError { return error }
        if let failure = error as? SpeechAnalyzerEngine.Failure, failure == .unsupportedLanguage { return .unsupportedLanguage }
        return .unavailable
    }
}
#endif
