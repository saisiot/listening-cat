import AVFoundation
import Foundation
import RecorderCore

public enum AudioImportStage: String, Sendable {
    case copying, transcribing, saving, completed
}

public struct AudioImportUpdate: Sendable {
    public let sessionID: UUID?
    public let stage: AudioImportStage
    /// Progress within the current phase. Completion is published only after durable export.
    public let fraction: Double
    public let segments: [TranscriptSegment]
    public let filename: String

    public init(sessionID: UUID?, stage: AudioImportStage, fraction: Double,
                segments: [TranscriptSegment] = [], filename: String) {
        self.sessionID = sessionID; self.stage = stage; self.fraction = fraction
        self.segments = segments; self.filename = filename
    }
}

public enum AudioFileImport {
    internal typealias Transcriber = @Sendable (
        URL, @escaping @Sendable (LocalSpeechUpdate) -> Void,
        @escaping @Sendable (Double) -> Void
    ) async throws -> Void

    public static func run(url: URL, store: RecorderStore, companyID: String, projectID: String, model: WhisperModel = .preferred,
                           engine: TranscriptionEngine = .whisper,
                           onUpdate: @escaping @Sendable (AudioImportUpdate) -> Void) async throws -> UUID {
        try await run(url: url, store: store, companyID: companyID, projectID: projectID,
                      onUpdate: onUpdate, model: model, engine: engine, transcribe: { url, result, progress in
            try await AudioFileTranscriber.transcribe(url: url, model: model, engine: engine, onResult: result, onProgress: progress)
        })
    }

    internal static func run(url: URL, store: RecorderStore, companyID: String, projectID: String,
                             onUpdate: @escaping @Sendable (AudioImportUpdate) -> Void,
                             model: WhisperModel? = nil, engine: TranscriptionEngine? = nil,
                             transcribe: @escaping Transcriber) async throws -> UUID {
        try Task.checkCancellation()
        let filename = url.lastPathComponent
        onUpdate(.init(sessionID: nil, stage: .copying, fraction: 0, filename: filename))
        // Validate the decoder before creating a library record. No microphone is opened.
        let source: AVAudioFile
        do { source = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) }
        catch { throw AudioImportFailure.unreadable }
        let format = source.processingFormat
        let rate = Int(format.sampleRate.rounded())
        guard source.length > 0, (8_000...192_000).contains(rate),
              abs(format.sampleRate - Double(rate)) < 0.001, (1...8).contains(Int(format.channelCount)) else {
            throw AudioImportFailure.unsupported
        }
        let trimmedTitle = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = try store.createSession(title: trimmedTitle.isEmpty ? "가져온 오디오" : trimmedTitle,
            companyID: companyID.isEmpty ? "unclassified" : companyID,
            projectID: projectID.isEmpty ? "unclassified" : projectID)
        let id = session.id
        let runID = UUID()
        var committedEndMS: Int64 = 0
        func publish(_ stage: AudioImportStage, _ fraction: Double) {
            onUpdate(.init(sessionID: id, stage: stage, fraction: fraction, filename: filename))
        }
        publish(.copying, 0)
        do {
            let directory = store.root.appendingPathComponent("sessions/\(id.uuidString)/imported", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let ext = url.pathExtension.lowercased()
            let original = directory.appendingPathComponent(ext.isEmpty ? "source" : "source.\(ext)")
            try copyOriginal(url, to: original) { publish(.copying, $0 * 0.5) }
            // Decode the retained copy, so playback and transcription have the same immutable source.
            let audio = try AVAudioFile(forReading: original, commonFormat: .pcmFormatFloat32, interleaved: false)
            try store.recordCaptureRun(sessionID: id, runID: runID, deviceID: "audio-file", sampleRate: rate, offsetMS: 0)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(rate * 5)) else {
                throw AudioImportFailure.unsupported
            }
            var position: Int64 = 0
            while position < audio.length {
                try Task.checkCancellation()
                try audio.read(into: buffer)
                let frames = Int(buffer.frameLength)
                guard frames > 0, let planes = buffer.floatChannelData else { throw AudioImportFailure.unreadable }
                let channels = Int(buffer.format.channelCount)
                var samples = [Int16](); samples.reserveCapacity(frames * channels)
                for frame in 0..<frames {
                    for channel in 0..<channels {
                        let sample = planes[channel][frame]
                        guard sample.isFinite else { throw AudioImportFailure.unreadable }
                        samples.append(Int16(max(-32_768, min(32_767, (sample * 32_768).rounded()))))
                    }
                }
                let chunk = try store.appendAudio(sessionID: id, captureRunID: runID,
                    sampleStart: position, sessionStartMS: position * 1_000 / Int64(rate),
                    samples: samples, sampleRate: rate, channels: channels)
                position += Int64(frames)
                committedEndMS = chunk.sessionStartMS + chunk.durationMS
                publish(.copying, 0.5 + 0.5 * Double(position) / Double(audio.length))
            }
            try Task.checkCancellation()
            try store.transition(id, to: .ended, atMS: committedEndMS)
            _ = try store.exportSnapshot(id)
            if engine == .appleSpeech {
                try store.recordTranscriptionEngine(sessionID: id, sourceRunID: runID,
                    engineID: "apple-speech-analyzer", modelID: "ko-KR", modelSHA256: nil, offsetMS: 0)
            } else if let model {
                try store.recordTranscriptionModel(sessionID: id, sourceRunID: runID, modelID: model.rawValue,
                    modelSHA256: model.sha256, offsetMS: 0)
            }
            publish(.transcribing, 0)
            let sink = ImportedTranscriptSink(store: store, sessionID: id, runID: runID,
                                             filename: filename, onUpdate: onUpdate)
            try await transcribe(original, { sink.receive($0) }, { sink.progress($0) })
            try Task.checkCancellation()
            try sink.checkFailure()
            publish(.saving, 0.99)
            try store.markTranscriptionProcessed(id)
            let final = try store.snapshot(id)
            guard final.session.transcriptionState == "processed" else { throw AudioImportFailure.incomplete }
            _ = try store.exportSnapshot(id)
            publish(.completed, 1)
            return id
        } catch {
            // Imported bytes and any persisted transcript remain reviewable on cancellation/failure.
            if (try? store.session(id).captureState) == .recording {
                try? store.transition(id, to: .interrupted, atMS: committedEndMS)
            }
            try? store.setTranscriptionFailure(id)
            _ = try? store.exportSnapshot(id)
            throw error
        }
    }

    private static func copyOriginal(_ source: URL, to destination: URL, progress: (Double) -> Void) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        try input.seek(toOffset: 0)
        guard size > 0 else { throw AudioImportFailure.unreadable }
        let partial = destination.appendingPathExtension("partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw AudioImportFailure.storage
        }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        var copied: UInt64 = 0
        while let bytes = try input.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: bytes)
            copied += UInt64(bytes.count)
            progress(min(1, Double(copied) / Double(size)))
        }
        guard copied == size else { throw AudioImportFailure.unreadable }
        try output.synchronize()
        try FileManager.default.moveItem(at: partial, to: destination)
    }
}

private final class ImportedTranscriptSink: @unchecked Sendable {
    private let lock = NSLock()
    private let store: RecorderStore
    private let mapper: StreamingTranscriptMapper
    private let sessionID: UUID
    private let filename: String
    private let onUpdate: @Sendable (AudioImportUpdate) -> Void
    private var failed = false
    private var fraction: Double = 0

    init(store: RecorderStore, sessionID: UUID, runID: UUID, filename: String,
         onUpdate: @escaping @Sendable (AudioImportUpdate) -> Void) {
        self.store = store; self.sessionID = sessionID; self.filename = filename; self.onUpdate = onUpdate
        mapper = StreamingTranscriptMapper(sessionID: sessionID, sourceRunID: runID, sessionOffsetMS: 0)
    }
    func receive(_ update: LocalSpeechUpdate) {
        lock.withLock {
            guard !failed else { return }
            do {
                let segments = try mapper.apply(startMS: update.startMS, endMS: update.endMS,
                                                text: update.text, isFinal: update.isFinal)
                _ = try store.applyTranscripts(segments)
                onUpdate(.init(sessionID: sessionID, stage: .transcribing, fraction: fraction,
                               segments: segments, filename: filename))
            } catch { failed = true }
        }
    }
    func progress(_ value: Double) {
        lock.withLock {
            guard !failed, value.isFinite else { return }
            fraction = max(fraction, max(0, min(0.99, value)))
            onUpdate(.init(sessionID: sessionID, stage: .transcribing, fraction: fraction, filename: filename))
        }
    }
    func checkFailure() throws {
        if lock.withLock({ failed }) { throw AudioImportFailure.storage }
    }
}

private enum AudioImportFailure: Error, LocalizedError {
    case unreadable, unsupported, storage, incomplete
    var errorDescription: String? {
        switch self {
        case .unreadable: "오디오 파일을 읽지 못했습니다. 파일 형식과 손상 여부를 확인하세요."
        case .unsupported: "지원하지 않는 오디오 형식이거나 비어 있는 파일입니다."
        case .storage: "가져온 음원 또는 전사 결과를 저장하지 못했습니다."
        case .incomplete: "전사가 모두 확정되지 않았습니다. 저장된 음원과 전사 내용을 확인하세요."
        }
    }
}
