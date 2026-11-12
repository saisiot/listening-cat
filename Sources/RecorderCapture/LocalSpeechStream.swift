import AVFoundation
import CoreMedia
import Foundation
import Speech

public struct LocalSpeechUpdate: Sendable {
    public let startMS: Int64
    public let endMS: Int64
    public let text: String
    public let isFinal: Bool

    public init(startMS: Int64, endMS: Int64, text: String, isFinal: Bool) {
        self.startMS = startMS
        self.endMS = endMS
        self.text = text
        self.isFinal = isFinal
    }
}

/// A local-only SpeechAnalyzer input lane. It never opens a microphone or file,
/// installs assets, or falls back to a network/legacy recognizer.
public actor LocalSpeechStream {
    private nonisolated let input = SpeechInputBridge()
    private var job: LocalSpeechJob?
    private var generation: UInt64 = 0
    private var starting = false
    private var preparingAnalyzer: SpeechAnalyzer?

    public init() {}

    /// Read-only asset status. Only prepareKoreanModel requests a download.
    public static func koreanModelAvailability() async -> AppleSpeechAvailability {
        guard SpeechTranscriber.isAvailable else { return .unavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else {
            return .needsVerification
        }
        // These nonthrowing SDK queries can return an empty/not-ready result after
        // a service connection failure. Absence here is not proof a download is needed.
        let localeInstalled = await SpeechTranscriber.installedLocales.contains(locale)
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
        let assetsInstalled = await AssetInventory.status(forModules: [transcriber]) == .installed
        return AppleSpeechAvailability.verified(localeInstalled: localeInstalled, assetsInstalled: assetsInstalled)
    }

    deinit {
        job?.cancel()
        if let preparingAnalyzer { Task { await preparingAnalyzer.cancelAndFinishNow() } }
    }

    /// Explicit model preparation may download OS-managed assets. Neither init
    /// nor start calls this method; the UI must expose it as a separate action.
    public static func prepareKoreanModel() async throws {
        try Task.checkCancellation()
        guard SpeechTranscriber.isAvailable else { throw AppleSpeechFailure.unsupported }
        let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR"))
        try Task.checkCancellation()
        guard let locale = supportedLocale else { throw AppleSpeechFailure.modelStateUnknown }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw AppleSpeechFailure.classify(error: error)
        }
        try Task.checkCancellation()
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw AppleSpeechFailure.modelStateUnknown
        }
    }

    public func start(
        sampleRate: Double,
        onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard job == nil, !starting else { throw SpeechStreamFailure("speech_already_running") }
        generation &+= 1
        let token = generation
        starting = true
        defer { if generation == token { starting = false } }
        do {
            try await withAsyncDeadline(timeout: .seconds(8)) { [self] in
                try await prepareAndStart(sampleRate: sampleRate, token: token, onResult: onResult, onFailure: onFailure)
            }
        } catch {
            // Invalidate before returning: a late SDK reply must not install an input lane.
            let wasCancelled = Task.isCancelled || error is CancellationError || generation != token
            if generation == token { await cancel() }
            if wasCancelled { throw CancellationError() }
            throw AppleSpeechFailure.classify(error: error)
        }
    }

    private func prepareAndStart(
        sampleRate: Double, token: UInt64,
        onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) async throws {
        try checkStart(token)
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 192_000,
              let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                               channels: 1, interleaved: false) else {
            throw SpeechStreamFailure("speech_invalid_sample_rate")
        }
        guard SpeechTranscriber.isAvailable else { throw AppleSpeechFailure.unsupported }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else {
            throw AppleSpeechFailure.modelStateUnknown
        }
        try checkStart(token)
        guard await SpeechTranscriber.installedLocales.contains(locale) else {
            throw AppleSpeechFailure.modelStateUnknown
        }
        try checkStart(token)
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
        // installedLocales describes device assets; reserve makes those local
        // assets available to this app. It does not create an installation
        // request or call downloadAndInstall. Keep the reservation across runs.
        do { try await AssetInventory.reserve(locale: locale) }
        catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw AppleSpeechFailure.classify(error: error)
        }
        try checkStart(token)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw AppleSpeechFailure.modelStateUnknown
        }
        try checkStart(token)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: sourceFormat),
              let converter = AVAudioConverter(from: sourceFormat, to: format) else {
            throw SpeechStreamFailure("speech_conversion_unavailable")
        }
        try checkStart(token)
        let analyzer = SpeechAnalyzer(modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .whileInUse))
        preparingAnalyzer = analyzer
        defer { if generation == token { preparingAnalyzer = nil } }
        let (analyzerInput, analyzerContinuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(32))
        do {
            try await analyzer.prepareToAnalyze(in: format)
            try checkStart(token)
            try await analyzer.start(inputSequence: analyzerInput)
            try checkStart(token)
        } catch {
            analyzerContinuation.finish()
            Task { await analyzer.cancelAndFinishNow() }
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw AppleSpeechFailure.classify(error: error)
        }
        let lane = SpeechRawInput(maximumSamples: Int(sampleRate.rounded(.up)))
        let conversion = SpeechPCMConversion(converter: converter, sourceFormat: sourceFormat, outputFormat: format)
        let current = LocalSpeechJob(analyzer: analyzer, raw: lane, output: analyzerContinuation,
                                     onResult: onResult, onFailure: onFailure)
        job = current
        current.launch(transcriber: transcriber, conversion: conversion)
        input.install(lane)
    }

    /// Copies are owned by the caller before this call. This only performs a
    /// bounded synchronous enqueue; conversion never runs on the audio callback.
    /// False means stopped/invalid/overflow and must disable this transcription
    /// lane. It must not stop the independent original-audio writer.
    public nonisolated func offer(samples: [Float]) -> Bool { input.offer(samples) }

    /// Drains all accepted PCM, flushes converter EOF, and waits for engine final
    /// results. A fixed deadline also covers a stalled converter/results task.
    public func finish() async throws {
        guard let current = job else {
            if starting { await cancel() }
            return
        }
        input.remove(current.raw)
        current.raw.finish()
        let deadline = Task.detached {
            do { try await Task.sleep(for: .seconds(10)) }
            catch { return }
            current.fail(SpeechStreamFailure("speech_finish_timeout"))
        }
        defer { deadline.cancel() }
        let outcome = await withTaskCancellationHandler {
            await current.completion.wait()
        } onCancel: {
            current.cancel()
        }
        if job === current { job = nil }
        try outcome.get()
    }

    public func cancel() async {
        generation &+= 1
        starting = false
        if let preparingAnalyzer {
            self.preparingAnalyzer = nil
            Task { await preparingAnalyzer.cancelAndFinishNow() }
        }
        guard let current = job else { return }
        input.remove(current.raw)
        job = nil
        current.cancel()
    }

    private func checkStart(_ token: UInt64) throws {
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
    }
}

/// A fixed code is deliberately the whole error. Framework descriptions can
/// contain transcript content or paths and must never reach UI/log callbacks.
private struct SpeechStreamFailure: Error, LocalizedError, Sendable {
    let code: String
    init(_ code: String) { self.code = code }
    var errorDescription: String? { code }
}

private final class SpeechInputBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SpeechRawInput?

    func install(_ value: SpeechRawInput) { lock.withLock { current = value } }
    func remove(_ value: SpeechRawInput) { lock.withLock { if current === value { current = nil } } }
    func offer(_ samples: [Float]) -> Bool {
        lock.withLock { current?.offer(samples) ?? false }
    }
}

/// NSLock guards only continuation state. No task is created per input frame.
private final class SpeechRawInput: @unchecked Sendable {
    let stream: AsyncStream<[Float]>
    private let continuation: AsyncStream<[Float]>.Continuation
    private let maximumSamples: Int
    private let lock = NSLock()
    private var accepting = true
    private var failure: SpeechStreamFailure?

    init(maximumSamples: Int) {
        (stream, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingOldest(32))
        self.maximumSamples = maximumSamples
    }

    func offer(_ samples: [Float]) -> Bool {
        lock.withLock {
            guard accepting else { return false }
            guard !samples.isEmpty, samples.count <= maximumSamples else {
                failure = SpeechStreamFailure("speech_invalid_input_frame")
                accepting = false
                continuation.finish()
                return false
            }
            switch continuation.yield(samples) {
            case .enqueued: return true
            case .dropped: failure = SpeechStreamFailure("speech_input_overflow")
            case .terminated: failure = SpeechStreamFailure("speech_input_terminated")
            @unknown default: failure = SpeechStreamFailure("speech_input_unknown_state")
            }
            accepting = false
            continuation.finish()
            return false
        }
    }

    func finish() { lock.withLock { accepting = false; continuation.finish() } }
    func checkFailure() throws { try lock.withLock { if let failure { throw failure } } }
}

/// This object is transferred to exactly one conversion task. Its converter and
/// PCM buffers are never accessed by the microphone callback or results task.
private final class SpeechPCMConversion: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let sourceFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private var samples: [Float] = []
    private var sourceOffset = 0
    private var outputPosition: Int64 = 0
    private var ending = false
    private var inputFailure: SpeechStreamFailure?

    init(converter: AVAudioConverter, sourceFormat: AVAudioFormat, outputFormat: AVAudioFormat) {
        self.converter = converter
        self.sourceFormat = sourceFormat
        self.outputFormat = outputFormat
    }

    func append(_ samples: [Float], to continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        guard sourceOffset == self.samples.count, samples.allSatisfy(\.isFinite) else {
            throw SpeechStreamFailure("speech_invalid_pcm")
        }
        self.samples = samples
        sourceOffset = 0
        try convert(to: continuation)
        guard sourceOffset == samples.count else { throw SpeechStreamFailure("speech_conversion_incomplete") }
        self.samples = []
        sourceOffset = 0
    }

    func finish(to continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        ending = true
        try convert(to: continuation)
    }

    private func convert(to continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        let capacity = AVAudioFrameCount(max(1, (outputFormat.sampleRate * 0.1).rounded(.up)))
        while true {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                throw SpeechStreamFailure("speech_pcm_allocation_failed")
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { [self] requested, status in
                read(requested, status: status)
            }
            if let inputFailure { throw inputFailure }
            guard error == nil, status != .error else { throw SpeechStreamFailure("speech_pcm_conversion_failed") }
            if output.frameLength > 0 {
                let start = CMTime(value: outputPosition, timescale: CMTimeScale(outputFormat.sampleRate.rounded()))
                outputPosition += Int64(output.frameLength)
                switch continuation.yield(AnalyzerInput(buffer: output, bufferStartTime: start)) {
                case .enqueued: break
                case .dropped: throw SpeechStreamFailure("speech_analyzer_input_overflow")
                case .terminated: throw SpeechStreamFailure("speech_analyzer_input_terminated")
                @unknown default: throw SpeechStreamFailure("speech_analyzer_input_unknown_state")
                }
            }
            if status == .endOfStream { return }
            if status == .inputRanDry {
                guard !ending else { throw SpeechStreamFailure("speech_conversion_eof_incomplete") }
                return
            }
            guard output.frameLength > 0 else { throw SpeechStreamFailure("speech_conversion_stalled") }
        }
    }

    private func read(_ requested: AVAudioPacketCount, status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        let remaining = samples.count - sourceOffset
        guard remaining > 0 else {
            // noDataNow preserves converter history between hardware frames;
            // endOfStream is supplied only after every accepted frame drains.
            status.pointee = ending ? .endOfStream : .noDataNow
            return nil
        }
        let count = min(remaining, Int(requested))
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?[0] else {
            inputFailure = SpeechStreamFailure("speech_pcm_allocation_failed")
            status.pointee = .endOfStream
            return nil
        }
        samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!.advanced(by: sourceOffset), count: count)
        }
        buffer.frameLength = AVAudioFrameCount(count)
        sourceOffset += count
        status.pointee = .haveData
        return buffer
    }
}

private final class SpeechCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<Void, SpeechStreamFailure>?
    private var waiters: [CheckedContinuation<Result<Void, SpeechStreamFailure>, Never>] = []

    func resolve(_ outcome: Result<Void, SpeechStreamFailure>) {
        let pending = lock.withLock { () -> [CheckedContinuation<Result<Void, SpeechStreamFailure>, Never>] in
            guard self.outcome == nil else { return [] }
            self.outcome = outcome
            defer { waiters.removeAll() }
            return waiters
        }
        pending.forEach { $0.resume(returning: outcome) }
    }

    func wait() async -> Result<Void, SpeechStreamFailure> {
        await withCheckedContinuation { waiter in
            let ready = lock.withLock { () -> Result<Void, SpeechStreamFailure>? in
                if let outcome { return outcome }
                waiters.append(waiter)
                return nil
            }
            if let ready { waiter.resume(returning: ready) }
        }
    }
}

private final class LocalSpeechJob: @unchecked Sendable {
    let raw: SpeechRawInput
    let completion = SpeechCompletion()
    private let analyzer: SpeechAnalyzer
    private let output: AsyncStream<AnalyzerInput>.Continuation
    private let onResult: @Sendable (LocalSpeechUpdate) -> Void
    private let onFailure: @Sendable (String) -> Void
    private let lock = NSLock()
    private var active = true
    private var finalizing = false
    private var tasks: [Task<Void, Never>] = []

    init(analyzer: SpeechAnalyzer, raw: SpeechRawInput, output: AsyncStream<AnalyzerInput>.Continuation,
         onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
         onFailure: @escaping @Sendable (String) -> Void) {
        self.analyzer = analyzer
        self.raw = raw
        self.output = output
        self.onResult = onResult
        self.onFailure = onFailure
    }

    func launch(transcriber: SpeechTranscriber, conversion: SpeechPCMConversion) {
        let results = Task.detached { [self] in
            do {
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    let start = CMTimeGetSeconds(result.range.start)
                    let end = CMTimeGetSeconds(CMTimeRangeGetEnd(result.range))
                    guard start.isFinite, end.isFinite, start >= 0, end >= start,
                          end < Double(Int64.max) / 1_000 else {
                        throw SpeechStreamFailure("speech_invalid_result_time")
                    }
                    if lock.withLock({ active }) {
                        onResult(LocalSpeechUpdate(startMS: Int64((start * 1_000).rounded()),
                            endMS: Int64((end * 1_000).rounded()), text: String(result.text.characters), isFinal: result.isFinal))
                    }
                }
                if lock.withLock({ active && !finalizing }) {
                    fail(SpeechStreamFailure("speech_results_ended_early"))
                }
            } catch {
                fail((error as? SpeechStreamFailure) ?? SpeechStreamFailure("speech_results_failed"))
            }
        }
        add(results)
        let worker = Task.detached { [self] in
            do {
                for await samples in raw.stream {
                    try Task.checkCancellation()
                    try raw.checkFailure()
                    try conversion.append(samples, to: output)
                }
                try Task.checkCancellation()
                try raw.checkFailure()
                try conversion.finish(to: output)
                lock.withLock { finalizing = true }
                output.finish()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                await results.value
                if lock.withLock({ active }) {
                    lock.withLock { active = false; tasks.removeAll() }
                    completion.resolve(.success(()))
                }
            } catch {
                fail((error as? SpeechStreamFailure) ?? SpeechStreamFailure("speech_processing_failed"))
            }
        }
        add(worker)
    }

    func fail(_ failure: SpeechStreamFailure) { stop(failure, report: true) }
    func cancel() { stop(SpeechStreamFailure("speech_cancelled"), report: false) }

    private func add(_ task: Task<Void, Never>) {
        let cancelled = lock.withLock { () -> Bool in
            guard active else { return true }
            tasks.append(task)
            return false
        }
        if cancelled { task.cancel() }
    }

    private func stop(_ failure: SpeechStreamFailure, report: Bool) {
        let pending = lock.withLock { () -> [Task<Void, Never>]? in
            guard active else { return nil }
            active = false
            defer { tasks.removeAll() }
            return tasks
        }
        guard let pending else { return }
        raw.finish()
        output.finish()
        pending.forEach { $0.cancel() }
        completion.resolve(.failure(failure))
        // An unresponsive SDK cancellation must not hold the recording UI open.
        Task { [analyzer] in await analyzer.cancelAndFinishNow() }
        if report { onFailure(failure.code) }
    }
}
