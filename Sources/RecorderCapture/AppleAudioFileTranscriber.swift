import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Native file analysis avoids feeding an entire file into the live lane's small
/// microphone queue. Audio stays local, and assets are only installed by Settings.
internal enum AppleAudioFileTranscriber {
    static func transcribe(url: URL,
                           onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
                           onProgress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let callbacks = FileTranscriptionCallbacks(onResult: onResult, onProgress: onProgress)
        let cancellation = AppleFileCancellation(callbacks: callbacks)
        defer { cancellation.cancel() }
        do {
            // Validate before querying Speech assets, and never expose the source filename in errors.
            let duration = try await Task.detached(priority: .userInitiated) {
                let audio = try AVAudioFile(forReading: url)
                let rate = audio.processingFormat.sampleRate
                let duration = Double(audio.length) / rate
                guard audio.length > 0, duration.isFinite, duration > 0,
                      (8_000...192_000).contains(rate), (1...8).contains(audio.processingFormat.channelCount) else {
                    throw AudioFileTranscriptionError.invalidAudio
                }
                return duration
            }.value
            try Task.checkCancellation()
            try await withTaskCancellationHandler {
                // A stalled framework call must not retain the import UI forever.
                try await withAsyncDeadline(timeout: .seconds(max(60, duration * 2 + 30))) {
                    let prepared = try await withAsyncDeadline(timeout: .seconds(8)) {
                        try await prepare(cancellation: cancellation)
                    }
                    try Task.checkCancellation()
                    let analyzer = prepared.analyzer, transcriber = prepared.transcriber
                    await analyzer.setVolatileRangeChangedHandler { range, _, _ in
                        callbacks.advance(seconds: CMTimeGetSeconds(CMTimeRangeGetEnd(range)), duration: duration)
                    }
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            for try await result in transcriber.results {
                                try Task.checkCancellation()
                                let start = CMTimeGetSeconds(result.range.start)
                                let end = CMTimeGetSeconds(CMTimeRangeGetEnd(result.range))
                                guard start.isFinite, end.isFinite, start >= 0, end >= start,
                                      end < Double(Int64.max) / 1_000 else {
                                    throw AudioFileTranscriptionError.processingFailed
                                }
                                callbacks.receive(LocalSpeechUpdate(startMS: Int64((start * 1_000).rounded()),
                                    endMS: Int64((end * 1_000).rounded()), text: String(result.text.characters), isFinal: result.isFinal))
                                callbacks.advance(seconds: end, duration: duration)
                            }
                            guard callbacks.isFinalizing else { throw AudioFileTranscriptionError.processingFailed }
                        }
                        group.addTask {
                            let audio = try AVAudioFile(forReading: url)
                            _ = try await analyzer.analyzeSequence(from: audio)
                            try Task.checkCancellation()
                            callbacks.beginFinalization()
                            // Reading can finish before analysis does. Keep long files
                            // under the duration-aware whole-job deadline above.
                            try await analyzer.finalizeAndFinishThroughEndOfInput()
                        }
                        do { while try await group.next() != nil {} }
                        catch { group.cancelAll(); cancellation.cancel(); throw error }
                    }
                    try Task.checkCancellation()
                    callbacks.advance(seconds: duration, duration: duration)
                }
            } onCancel: { cancellation.cancel() }
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if error is AsyncDeadlineError { throw AudioFileTranscriptionError.timedOut }
            if let error = error as? AudioFileTranscriptionError { throw error }
            throw AudioFileTranscriptionError.processingFailed
        }
    }

    private struct Prepared: Sendable {
        let analyzer: SpeechAnalyzer
        let transcriber: SpeechTranscriber
    }

    private static func prepare(cancellation: AppleFileCancellation) async throws -> Prepared {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else {
            throw AudioFileTranscriptionError.unavailable
        }
        try Task.checkCancellation()
        guard await SpeechTranscriber.installedLocales.contains(locale) else {
            throw AudioFileTranscriptionError.modelNotInstalled
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
            reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
        try await AssetInventory.reserve(locale: locale)
        try Task.checkCancellation()
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw AudioFileTranscriptionError.modelNotInstalled
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .whileInUse))
        guard cancellation.install(analyzer) else { throw CancellationError() }
        try await analyzer.prepareToAnalyze(in: nil)
        try Task.checkCancellation()
        return Prepared(analyzer: analyzer, transcriber: transcriber)
    }
}

/// The framework may finish late after the caller's timeout. Close callbacks
/// synchronously, and cancel the SDK without awaiting an unresponsive actor.
private final class AppleFileCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var analyzer: SpeechAnalyzer?
    private let callbacks: FileTranscriptionCallbacks
    init(callbacks: FileTranscriptionCallbacks) { self.callbacks = callbacks }
    func install(_ value: SpeechAnalyzer) -> Bool {
        let accepted = lock.withLock {
            guard !stopped else { return false }
            analyzer = value
            return true
        }
        if !accepted { Task { await value.cancelAndFinishNow() } }
        return accepted
    }
    func cancel() {
        callbacks.close()
        let value = lock.withLock {
            stopped = true
            defer { analyzer = nil }
            return analyzer
        }
        if let value { Task { await value.cancelAndFinishNow() } }
    }
}
