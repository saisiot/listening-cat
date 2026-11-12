import AVFoundation
import CryptoKit
import Foundation

/// Compatibility names for the default model; new callers snapshot a WhisperModel.
public enum WhisperDictationModel {
    public static var location: URL { WhisperModel.turboQ8.location }
    public static var isInstalled: Bool { WhisperModel.turboQ8.isInstalled }
    public static func prepare() async throws { try await WhisperModel.turboQ8.prepare() }
}

public enum WhisperDictationError: LocalizedError {
    case missingModel, missingHelper, invalidModel, download, input, failed
    public var errorDescription: String? {
        switch self {
        case .missingModel: "‘Whisper 모델 준비’를 먼저 눌러 주세요."
        case .missingHelper: "Whisper 엔진이 포함된 앱 빌드가 필요합니다."
        case .invalidModel: "Whisper 모델의 무결성 검사가 실패했습니다. 모델 파일을 다시 준비하세요."
        case .download: "Whisper 모델 다운로드에 실패했습니다."
        case .input: "받아쓰기 입력이 중단됐거나 5분 제한을 넘었습니다."
        case .failed: "Whisper 전사에 실패했습니다. 다시 시도하세요."
        }
    }
}

/// No microphone ownership and no audio files. Swift collects bounded PCM; the
/// bundled Rust helper runs Handy's original supervisor/worker and Whisper.
public final class WhisperDictationSession: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var invalid = false
    private var closed = false
    private var process: Process?
    public let sampleRate: Double
    private let helper: URL
    private let model: URL
    public var duration: Double { lock.withLock { Double(samples.count) / sampleRate } }

    public init(sampleRate: Double, helper: URL? = nil, model: URL = WhisperDictationModel.location) throws {
        guard sampleRate.isFinite, (8_000...192_000).contains(sampleRate) else { throw WhisperDictationError.input }
        self.sampleRate = sampleRate
        self.helper = helper ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/recorder-handy-whisper")
        self.model = model
        guard FileManager.default.isExecutableFile(atPath: self.helper.path) else { throw WhisperDictationError.missingHelper }
        guard FileManager.default.fileExists(atPath: model.path) else { throw WhisperDictationError.missingModel }
    }
    @discardableResult public func offer(_ frame: CapturedAudioFrame) -> Bool {
        lock.withLock {
            guard !closed, !invalid, frame.sampleRate == sampleRate,
                  frame.samples.allSatisfy({ $0.isFinite }),
                  samples.count + frame.samples.count <= Int(sampleRate * 300) else {
                invalid = true; return false
            }
            samples.append(contentsOf: frame.samples)
            return true
        }
    }
    public func cancel() {
        lock.withLock {
            closed = true; samples.removeAll()
            if let process, process.isRunning { process.terminate() }
        }
    }
    public func finish() async throws -> String {
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { [self] in
                let captured: [Float] = try lock.withLock {
                    guard !closed, !invalid else { throw WhisperDictationError.input }
                    let value = samples; samples = []; return value
                }
                guard !captured.isEmpty else { return "" }
                let pcm = try Self.resample(captured, from: sampleRate)
                return try run(pcm)
            }.value
        } onCancel: { self.cancel() }
    }
    /// Offline conversion with explicit EOF flush; output is 16 kHz mono f32.
    public static func resample(_ samples: [Float], from rate: Double) throws -> [Float] {
        guard rate.isFinite, (8_000...192_000).contains(rate), samples.allSatisfy({ $0.isFinite }) else { throw WhisperDictationError.input }
        if samples.isEmpty { return [] }
        if rate == 16_000 { return samples }
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) else { throw WhisperDictationError.input }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let feeder = WhisperPCMFeeder(input)
        var converted: [Float] = []
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                feeder.next(state)
            }
            guard error == nil, status != .error else { throw WhisperDictationError.input }
            converted.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
            if status == .endOfStream { return converted }
            if output.frameLength == 0 { throw WhisperDictationError.input }
        }
    }
    private func run(_ pcm: [Float]) throws -> String {
        let child = Process(); child.executableURL = helper; child.arguments = [model.path]
        let input = Pipe(), output = Pipe()
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw WhisperDictationError.failed }
        child.standardInput = input; child.standardOutput = output; child.standardError = FileHandle.nullDevice
        // Native worker isolation uses its own bounded timeouts. This outer cap
        // also handles a helper that never reaches its supervisor.
        try lock.withLock {
            guard !closed else { throw CancellationError() }
            process = child
            try child.run()
        }
        let deadline = DispatchWorkItem { [weak self] in self?.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: deadline)
        defer {
            deadline.cancel()
            try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close()
            lock.withLock { if child.isRunning { child.terminate() }; process = nil; closed = true }
        }
        // The helper consumes stdin before producing stdout; stderr is not a pipe.
        // Therefore a full pipe cannot deadlock against an unread diagnostic stream.
        let data = pcm.withUnsafeBytes { Data($0) }
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        guard !lock.withLock({ closed }), child.terminationStatus == 0,
              result.count < 1_048_576,
              let value = try? JSONDecoder().decode(WhisperResult.self, from: result) else { throw WhisperDictationError.failed }
        return value.text
    }
}
private struct WhisperResult: Decodable { let text: String }

/// AVAudioConverter calls its input block synchronously. The lock makes that
/// ownership explicit to Swift's Sendable checker and protects EOF state.
private final class WhisperPCMFeeder: @unchecked Sendable {
    private let lock = NSLock()
    private let input: AVAudioPCMBuffer
    private var supplied = false
    init(_ input: AVAudioPCMBuffer) { self.input = input }
    func next(_ state: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        lock.withLock {
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
    }
}
