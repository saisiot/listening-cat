import Foundation

struct WhisperDecodedChunk: Decodable, Sendable {
    struct Segment: Decodable, Sendable { let startMS: Int64; let endMS: Int64; let text: String }
    let text: String
    let segments: [Segment]
    func updates(offsetMS: Int64, durationMS: Int64) throws -> [LocalSpeechUpdate] {
        guard offsetMS >= 0, durationMS >= 0, offsetMS <= Int64.max - durationMS else { throw WhisperDictationError.input }
        if segments.isEmpty {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? [] : [.init(startMS: offsetMS, endMS: offsetMS + durationMS, text: cleaned, isFinal: true)]
        }
        var end: Int64 = 0
        var output: [LocalSpeechUpdate] = []
        for segment in segments {
            guard segment.startMS >= 0, segment.endMS >= segment.startMS,
                  segment.endMS <= durationMS + 100 else { throw WhisperDictationError.failed }
            let start = max(end, min(segment.startMS, durationMS))
            let stop = min(segment.endMS, durationMS)
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard stop > start else {
                if !text.isEmpty { throw WhisperDictationError.failed }
                continue
            }
            if !text.isEmpty { output.append(.init(startMS: offsetMS + start, endMS: offsetMS + stop, text: text, isFinal: true)) }
            end = stop
        }
        return output
    }
}

/// Synchronous framed IPC on a dedicated caller queue. The original Handy
/// supervisor in the helper owns one model/worker across all decode requests.
final class WhisperWorker: @unchecked Sendable {
    private let gate = NSLock()
    private var cancelled = false
    private var child: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private let helper: URL
    private let model: URL
    init(model: URL, helper: URL? = nil) {
        self.model = model
        self.helper = helper ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/recorder-handy-whisper")
    }
    deinit { cancel() }
    func start() throws {
        guard FileManager.default.fileExists(atPath: model.path) else { throw WhisperDictationError.missingModel }
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw WhisperDictationError.missingHelper }
        let process = Process(); process.executableURL = helper; process.arguments = ["--serve", model.path]
        let toChild = Pipe(), fromChild = Pipe()
        guard fcntl(toChild.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw WhisperDictationError.failed }
        process.standardInput = toChild; process.standardOutput = fromChild; process.standardError = FileHandle.nullDevice
        try gate.withLock {
            guard !cancelled, child == nil else { throw CancellationError() }
            child = process; input = toChild.fileHandleForWriting; output = fromChild.fileHandleForReading
            try process.run()
        }
        try bounded(seconds: 250) {
            struct Ready: Decodable { let ready: Bool }
            guard try JSONDecoder().decode(Ready.self, from: readFrame()).ready else { throw WhisperDictationError.failed }
        }
    }
    func decode(_ pcm: [Float]) throws -> WhisperDecodedChunk {
        guard !pcm.isEmpty, pcm.count <= 16_000 * 30, pcm.allSatisfy(\.isFinite) else { throw WhisperDictationError.input }
        return try bounded(seconds: 600) {
            let writer = try gate.withLock {
                guard !cancelled, let input else { throw CancellationError() }; return input
            }
            var length = UInt32(pcm.count * 4).littleEndian
            try writer.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) })
            try writer.write(contentsOf: pcm.withUnsafeBytes { Data($0) })
            let result = try JSONDecoder().decode(WhisperDecodedChunk.self, from: readFrame())
            guard !gate.withLock({ cancelled }) else { throw CancellationError() }
            return result
        }
    }
    private func readFrame() throws -> Data {
        let reader = try gate.withLock {
            guard !cancelled, let output else { throw CancellationError() }; return output
        }
        func exact(_ count: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < count {
                guard let part = try reader.read(upToCount: count - bytes.count), !part.isEmpty else { throw WhisperDictationError.failed }
                bytes.append(part)
            }
            return bytes
        }
        let header = try exact(4)
        let size = header.enumerated().reduce(0) { $0 | (Int($1.element) << ($1.offset * 8)) }
        guard size > 0, size <= 1_048_576 else { throw WhisperDictationError.failed }
        return try exact(size)
    }
    private func bounded<T>(seconds: Double, _ body: () throws -> T) throws -> T {
        let timeout = DispatchWorkItem { [weak self] in self?.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeout)
        defer { timeout.cancel() }
        return try body()
    }
    func cancel() {
        gate.withLock {
            cancelled = true
            if let child, child.isRunning { child.terminate() }
            try? input?.close(); input = nil
        }
    }
}

/// Exact, non-overlapping sample ownership. Prefer a 0.5 s quiet tail after
/// six seconds; continuous speech is bounded at 25 seconds. No sample is lost
/// or reused when splitting, draining the tail, or moving to the next chunk.
struct WhisperAudioChunker {
    let sampleRate: Double
    private(set) var offsetSamples: Int64 = 0
    private var pending: [Float] = []
    private var scanned = 0
    private var quiet = 0
    init(sampleRate: Double) { self.sampleRate = sampleRate }
    mutating func append(_ samples: [Float]) throws {
        guard sampleRate.isFinite, (8_000...192_000).contains(sampleRate), samples.allSatisfy(\.isFinite) else { throw WhisperDictationError.input }
        pending.append(contentsOf: samples)
    }
    mutating func next(final: Bool) -> (offset: Int64, samples: [Float])? {
        let step = max(1, Int(sampleRate * 0.02))
        var cut: Int?
        while scanned + step <= pending.count {
            let energy = pending[scanned..<(scanned + step)].reduce(Float(0)) { $0 + $1 * $1 } / Float(step)
            quiet = energy < 0.000025 ? quiet + step : 0
            scanned += step
            if (scanned >= Int(sampleRate * 6) && quiet >= Int(sampleRate * 0.5)) || scanned >= Int(sampleRate * 25) { cut = scanned; break }
        }
        if cut == nil, final, !pending.isEmpty { cut = pending.count }
        guard let cut else { return nil }
        let value = (offsetSamples, Array(pending.prefix(cut)))
        pending.removeFirst(cut); offsetSamples += Int64(cut); scanned = 0; quiet = 0
        return value
    }
}
