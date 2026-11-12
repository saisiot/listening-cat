import AVFoundation
import CoreMedia
import Darwin
import Foundation
import Speech

private struct ProbeFailure: Error {
    let code: String
    let message: String
}

private func frameworkFailure(_ stage: String, _ error: Error) -> ProbeFailure {
    if let failure = error as? ProbeFailure { return failure }
    let value = error as NSError
    return ProbeFailure(code: stage, message: "\(value.domain) (\(value.code)); no fallback was attempted.")
}

private enum OutputSink { static let lock = NSLock() }

private func emit<T: Encodable>(_ value: T) throws {
    OutputSink.lock.lock()
    defer { OutputSink.lock.unlock() }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([0x0a]))
}

private struct CheckReport: Encodable {
    let type = "capability_check"
    let checkedAtUTC: String
    let operatingSystem: String
    let engine = "SpeechAnalyzer/SpeechTranscriber"
    let isAvailable: Bool
    let supportedLocales: [String]
    let installedLocales: [String]
    let requestedLocale = "ko-KR"
    let equivalentSupportedLocale: String?
    let koreanSupported: Bool
    let koreanInstalled: Bool
    let modelDownloadAttempted = false
    let microphoneRequested = false
    let audioRead = false
    let qualityValidated = false
}

private struct ErrorReport: Encodable {
    let type = "error"
    let code: String
    let message: String
}

private struct ResultEvent: Encodable {
    let type = "transcript"
    let eventSequence: Int
    let state: String
    let text: String
    let audioStartSeconds: Double?
    let audioDurationSeconds: Double?
    let resultsFinalizationSeconds: Double?
    let receivedAfterStartSeconds: Double
    let receivedAtUTC: String
}

private struct CompletionEvent: Encodable {
    let type = "completed"
    let resultCount: Int
    let volatileCount: Int
    let finalCount: Int
    let elapsedSeconds: Double
    let audioDurationSeconds: Double
    let realtimePaced: Bool
    let fastResultsEnabled: Bool
    let qualityValidated = false
}

private func seconds(_ time: CMTime) -> Double? {
    let value = CMTimeGetSeconds(time)
    return value.isFinite ? value : nil
}

@main
struct SpeechProbe {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["--help"] || args == ["-h"] {
                print("""
                Usage: speech-probe [--check]
                       speech-probe --prepare-ko
                       speech-probe --file /explicit/path/to/audio.wav [--realtime] [--fast]
                --check is read-only. --file accepts WAV/AIFF and uses an already
                installed Korean SpeechTranscriber model. --prepare-ko explicitly downloads
                Korean model assets. No microphone, voice upload,
                external transcription, or legacy fallback is used.
                File mode writes transcript text to stdout as JSONL.
                """)
            } else if args.isEmpty || args == ["--check"] {
                try emit(await check())
            } else if args == ["--prepare-ko"] {
                try await prepareKorean()
            } else if args.count >= 2 && args[0] == "--file" {
                let options = Array(args.dropFirst(2))
                guard options.allSatisfy({ $0 == "--realtime" || $0 == "--fast" }), Set(options).count == options.count else {
                    throw ProbeFailure(code: "invalid_arguments", message: "Use --file PATH [--realtime] [--fast], each option at most once.")
                }
                try await transcribe(path: args[1], realtime: options.contains("--realtime"), fast: options.contains("--fast"))
            } else {
                throw ProbeFailure(code: "invalid_arguments", message: "Use --check, --prepare-ko, --help, or --file <WAV/AIFF path> [--realtime] [--fast].")
            }
        } catch let error as ProbeFailure {
            try? emit(ErrorReport(code: error.code, message: error.message))
            exit(1)
        } catch {
            // Framework descriptions can contain source content. Emit only domain/code.
            let error = error as NSError
            try? emit(ErrorReport(code: "framework_error", message: "\(error.domain) (\(error.code)); no fallback was attempted."))
            exit(1)
        }
    }

    private static func check() async -> CheckReport {
        let supported = await SpeechTranscriber.supportedLocales
        let installed = await SpeechTranscriber.installedLocales
        let equivalent = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR"))
        let installedIDs = installed.map(\.identifier)
        return CheckReport(
            checkedAtUTC: Date().ISO8601Format(),
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            isAvailable: SpeechTranscriber.isAvailable,
            supportedLocales: supported.map(\.identifier).sorted(),
            installedLocales: installedIDs.sorted(),
            equivalentSupportedLocale: equivalent?.identifier,
            koreanSupported: equivalent != nil,
            koreanInstalled: equivalent.map { candidate in installed.contains { $0 == candidate } } ?? false
        )
    }

    private static func prepareKorean() async throws {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else {
            throw ProbeFailure(code: "korean_unavailable", message: "Korean SpeechTranscriber is unavailable on this device.")
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber])
        if let request { try await request.downloadAndInstall() }
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw ProbeFailure(code: "preparation_incomplete", message: "Korean assets did not reach installed state.")
        }
        try emit(PreparationEvent(locale: locale.identifier, downloadRequested: request != nil))
    }

    private static func transcribe(path: String, realtime: Bool, fast: Bool) async throws {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard ["wav", "aif", "aiff"].contains(url.pathExtension.lowercased()) else {
            throw ProbeFailure(code: "unsupported_file_type", message: "Only an explicitly selected WAV or AIFF file is accepted.")
        }
        guard SpeechTranscriber.isAvailable else {
            throw ProbeFailure(code: "engine_unavailable", message: "SpeechTranscriber is unavailable on this device.")
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else {
            throw ProbeFailure(code: "korean_unsupported", message: "This device does not report a supported Korean locale.")
        }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(locale) else {
            throw ProbeFailure(code: "korean_model_not_installed", message: "The Korean model is not installed. No download was requested. Run --prepare-ko to prepare the local model explicitly.")
        }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: fast ? [.volatileResults, .fastResults] : [.volatileResults],
            attributeOptions: [.audioTimeRange]
        )
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw ProbeFailure(code: "assets_not_ready", message: "Korean transcription assets are not installed and ready. No download was requested.")
        }
        // AVAudioFile opens only the explicit path after all model readiness guards.
        let file = try AVAudioFile(forReading: url)
        let audioDuration = Double(file.length) / file.processingFormat.sampleRate
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .whileInUse))
        let clock = ContinuousClock()
        let began = clock.now
        let results = Task {
            var count = 0
            var volatileCount = 0
            var finalCount = 0
            for try await result in transcriber.results {
                count += 1
                if result.isFinal { finalCount += 1 } else { volatileCount += 1 }
                let elapsed = began.duration(to: clock.now)
                try emit(ResultEvent(
                    eventSequence: count,
                    state: result.isFinal ? "final" : "volatile",
                    text: String(result.text.characters),
                    audioStartSeconds: seconds(result.range.start),
                    audioDurationSeconds: seconds(result.range.duration),
                    resultsFinalizationSeconds: seconds(result.resultsFinalizationTime),
                    receivedAfterStartSeconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                    receivedAtUTC: Date().ISO8601Format()
                ))
            }
            return (count, volatileCount, finalCount)
        }
        do {
            if realtime {
                try await feedRealtime(file: file, analyzer: analyzer, transcriber: transcriber)
            } else {
                try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            }
            let counts = try await results.value
            let elapsed = began.duration(to: clock.now)
            try emit(CompletionEvent(resultCount: counts.0, volatileCount: counts.1, finalCount: counts.2,
                elapsedSeconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                audioDurationSeconds: audioDuration, realtimePaced: realtime, fastResultsEnabled: fast))
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}


private struct PreparationEvent: Encodable {
    let type = "korean_assets_prepared"
    let locale: String
    let downloadRequested: Bool
    let audioRead = false
    let microphoneRequested = false
    let qualityValidated = false
}

private struct InputStartedEvent: Encodable {
    let type = "audio_input_started"
    let startedAtUTC: String
    let nominalBufferDurationSeconds = 0.1
    let maximumBufferedInputs = 10
    let realtimePaced = true
    let microphoneLatencyMeasured = false
}

private struct InputCompleteEvent: Encodable {
    let type = "input_completed_finalizing"
    let bufferCount: Int
    let suppliedAudioSeconds: Double
    let sourceSampleRate: Double
    let analyzerSampleRate: Double
    let analyzerChannels: UInt32
    let maximumPacingLagSeconds: Double
    let realtimePaced = true
    let microphoneLatencyMeasured = false
}

/// The converter invokes its input callback synchronously. Only that callback reads the file.
private final class PCMReader: @unchecked Sendable {
    let file: AVAudioFile
    var readError: Error?
    init(_ file: AVAudioFile) { self.file = file }
    func read(_ requested: AVAudioPacketCount, status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        do {
            // AVAudioFile can throw an Objective-C EOF error when asked to read
            // beyond its known length, rather than returning an empty buffer.
            let remaining = file.length - file.framePosition
            guard remaining > 0 else { status.pointee = .endOfStream; return nil }
            let frames = AVAudioFrameCount(min(Int64(requested), remaining))
            guard frames > 0 else { status.pointee = .noDataNow; return nil }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
                throw ProbeFailure(code: "buffer_allocation", message: "Cannot allocate PCM input buffer.")
            }
            try file.read(into: buffer, frameCount: frames)
            guard buffer.frameLength > 0 else { status.pointee = .endOfStream; return nil }
            status.pointee = .haveData
            return buffer
        } catch {
            readError = frameworkFailure("pcm_file_read_failed", error)
            status.pointee = .endOfStream
            return nil
        }
    }
}

extension SpeechProbe {
    private static func feedRealtime(file: AVAudioFile, analyzer: SpeechAnalyzer, transcriber: SpeechTranscriber) async throws {
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: file.processingFormat),
              let converter = AVAudioConverter(from: file.processingFormat, to: format) else {
            throw ProbeFailure(code: "conversion_unavailable", message: "No compatible PCM conversion format.")
        }
        do { try await analyzer.prepareToAnalyze(in: format) }
        catch { throw frameworkFailure("analyzer_prepare_failed", error) }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(10))
        defer { continuation.finish() }
        do { try await analyzer.start(inputSequence: stream) }
        catch { throw frameworkFailure("analyzer_stream_start_failed", error) }
        let reader = PCMReader(file)
        let clock = ContinuousClock()
        let began = clock.now
        try emit(InputStartedEvent(startedAtUTC: Date().ISO8601Format()))
        let capacity = AVAudioFrameCount(max(1, (format.sampleRate * 0.1).rounded()))
        var framePosition: Int64 = 0
        var count = 0
        var maximumLag = 0.0
        while true {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                throw ProbeFailure(code: "buffer_allocation", message: "Cannot allocate PCM output buffer.")
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { packets, status in
                reader.read(packets, status: status)
            }
            if let error = reader.readError { throw error }
            if let error { throw frameworkFailure("pcm_conversion_failed", error) }
            guard status != .error else {
                throw ProbeFailure(code: "conversion_failed", message: "PCM conversion failed.")
            }
            if output.frameLength > 0 {
                let start = CMTime(value: framePosition, timescale: CMTimeScale(format.sampleRate))
                framePosition += Int64(output.frameLength)
                let elapsedAudio = Double(framePosition) / format.sampleRate
                let deadline = began.advanced(by: .seconds(elapsedAudio))
                try await clock.sleep(until: deadline)
                let lag = deadline.duration(to: clock.now)
                maximumLag = max(maximumLag, Double(lag.components.seconds) + Double(lag.components.attoseconds) / 1e18)
                // Falling behind must be visible; do not burst-deliver a large backlog as if real time.
                guard maximumLag < 1 else {
                    throw ProbeFailure(code: "realtime_pacing_overrun", message: "Input pacing fell at least one second behind; this run is incomplete.")
                }
                switch continuation.yield(AnalyzerInput(buffer: output, bufferStartTime: start)) {
                case .enqueued: count += 1
                case .dropped: throw ProbeFailure(code: "input_buffer_overflow", message: "Analyzer input exceeded the ten-buffer limit; this run is incomplete.")
                case .terminated: throw ProbeFailure(code: "input_terminated", message: "Analyzer input terminated before all audio was supplied.")
                @unknown default: throw ProbeFailure(code: "unknown_stream_state", message: "Unknown input stream state.")
                }
            }
            if status == .endOfStream { break }
            guard output.frameLength > 0 else {
                throw ProbeFailure(code: "conversion_stalled", message: "PCM conversion made no progress.")
            }
        }
        continuation.finish()
        try emit(InputCompleteEvent(bufferCount: count, suppliedAudioSeconds: Double(framePosition) / format.sampleRate,
            sourceSampleRate: file.processingFormat.sampleRate, analyzerSampleRate: format.sampleRate,
            analyzerChannels: format.channelCount, maximumPacingLagSeconds: maximumLag))
        do { try await analyzer.finalizeAndFinishThroughEndOfInput() }
        catch { throw frameworkFailure("analyzer_finalization_failed", error) }
    }
}
