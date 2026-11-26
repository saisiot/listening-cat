import AVFoundation
import Foundation

public enum RecordingFileFormat: String, Codable, Sendable {
    case opus
    case wav
}

enum AudioStorageFormat: String {
    case wav
    case caf

    func path(sessionID: UUID, chunkID: UUID) -> String {
        "sessions/\(sessionID.uuidString)/audio/\(chunkID.uuidString).\(rawValue)"
    }
}

public enum RecordingAudioFormat: Sendable {
    case wav
    case opus
    case mixed

    public func combining(_ other: Self) -> Self {
        self == other ? self : .mixed
    }
}

extension AudioChunk {
    func replacingFile(with format: AudioStorageFormat, data: Data) -> Self {
        Self(id: id, sessionID: sessionID, captureRunID: captureRunID, trackID: trackID,
             sampleStart: sampleStart, sampleCount: sampleCount, sampleRate: sampleRate, channels: channels,
             sessionStartMS: sessionStartMS, relativePath: format.path(sessionID: sessionID, chunkID: id),
             sha256: WaveFile.sha256(data), byteCount: data.count, durableAt: durableAt, integrity: integrity, source: source)
    }

    var storageFormat: AudioStorageFormat? {
        let fileExtension = (relativePath as NSString).pathExtension
        guard let format = AudioStorageFormat(rawValue: fileExtension),
              relativePath == format.path(sessionID: sessionID, chunkID: id) else { return nil }
        return format
    }

    public var hasCanonicalAudioPath: Bool { storageFormat != nil }

    public var isVerifiedCompressedAudio: Bool { storageFormat == .caf && integrity == "verified" }

    public var verifiedAudioFormat: RecordingAudioFormat? {
        guard integrity == "verified", let storageFormat else { return nil }
        return storageFormat == .wav ? .wav : .opus
    }

    public var isAudioCompressionCandidate: Bool {
        // The native CAF packet table and one encoded packet require about 4 KB.
        storageFormat == .wav && integrity == "verified" && (1...2).contains(channels) && byteCount > 4_096
    }

    public func validateAudio(at url: URL) throws {
        _ = try verifiedAudioData(at: url)
    }

    func verifiedAudioData(at url: URL) throws -> Data {
        let data = try verifiedBytes(at: url)
        switch storageFormat {
        case .wav: _ = try validatedPCM(data)
        case .caf: try OpusCAF.validate(url, chunk: self)
        case nil: throw RecorderError.invalid("Audio path")
        }
        return data
    }

    func verifiedWave(at url: URL) throws -> WaveFile.PCM {
        guard storageFormat == .wav else { throw RecorderError.invalid("Expected WAV audio") }
        return try validatedPCM(verifiedBytes(at: url))
    }

    private func verifiedBytes(at url: URL) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == byteCount, WaveFile.sha256(data) == sha256 else {
            throw RecorderError.invalid("Audio hash/size mismatch")
        }
        return data
    }

    private func validatedPCM(_ data: Data) throws -> WaveFile.PCM {
        let pcm = try WaveFile.decode(data)
        guard pcm.sampleRate == sampleRate, pcm.channels == channels,
              pcm.samples.count / pcm.channels == sampleCount else {
            throw RecorderError.invalid("Audio samples mismatch")
        }
        return pcm
    }
}

enum OpusCAF {
    private static func encodedRate(_ inputRate: Int) -> Int {
        [8_000, 12_000, 16_000, 24_000, 48_000].contains(inputRate) ? inputRate : 48_000
    }

    private static func encodedFrames(_ frames: Int64, inputRate: Int) -> Int64 {
        let rate = Int64(inputRate)
        return (frames * Int64(encodedRate(inputRate)) + rate / 2) / rate
    }

    static func encode(_ pcm: WaveFile.PCM, to url: URL) throws {
        guard (1...2).contains(pcm.channels) else { throw RecorderError.invalid("Opus channel count") }
        let rate = encodedRate(pcm.sampleRate)
        let channels = AVAudioChannelCount(pcm.channels)
        let frames = pcm.samples.count / pcm.channels
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(pcm.sampleRate), channels: channels),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let planes = input.floatChannelData else { throw RecorderError.invalid("Opus PCM format") }
        input.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<pcm.channels {
            for frame in 0..<frames {
                planes[channel][frame] = Float(pcm.samples[frame * pcm.channels + channel]) / 32_768
            }
        }
        let targetFrames = encodedFrames(Int64(frames), inputRate: pcm.sampleRate)
        guard targetFrames > 0 else { throw RecorderError.invalid("Opus PCM frames") }
        let buffer = rate == pcm.sampleRate ? input : try resample(input, rate: rate, frames: AVAudioFrameCount(targetFrames))
        try write(buffer, to: url, bitrate: channels == 1 ? 32_000 : 64_000)
    }

    private static func write(_ buffer: AVAudioPCMBuffer, to url: URL, bitrate: UInt32) throws {
        var clientFormat = buffer.format.streamDescription.pointee
        var outputFormat = AudioStreamBasicDescription(mSampleRate: clientFormat.mSampleRate, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
            mChannelsPerFrame: clientFormat.mChannelsPerFrame, mBitsPerChannel: 0, mReserved: 0)
        var reference: ExtAudioFileRef?
        try checkFileOperation(ExtAudioFileCreateWithURL(url as CFURL, kAudioFileCAFType, &outputFormat, nil, 0, &reference))
        guard let file = reference else { throw RecorderError.invalid("Opus output file") }
        do {
            var audioFile: AudioFileID?
            var size = UInt32(MemoryLayout.size(ofValue: audioFile))
            try check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioFile, &size, &audioFile))
            guard let audioFile else { throw RecorderError.invalid("Opus CAF file") }
            // Bound the packet table reservation to this chunk. The encoder otherwise reserves about 240 KB.
            var seconds = Double(buffer.frameLength) / clientFormat.mSampleRate
            try check(AudioFileSetProperty(audioFile, kAudioFilePropertyReserveDuration,
                                           UInt32(MemoryLayout.size(ofValue: seconds)), &seconds))
            try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                                             UInt32(MemoryLayout.size(ofValue: clientFormat)), &clientFormat))
            var converter: AudioConverterRef?
            size = UInt32(MemoryLayout.size(ofValue: converter))
            try check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter))
            guard let converter else { throw RecorderError.invalid("Opus audio converter") }
            var targetBitrate = bitrate
            try check(AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate,
                                                UInt32(MemoryLayout.size(ofValue: targetBitrate)), &targetBitrate))
            var configuration: Unmanaged<CFArray>?
            try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ConverterConfig,
                                             UInt32(MemoryLayout.size(ofValue: configuration)), &configuration))
            try checkFileOperation(ExtAudioFileWrite(file, buffer.frameLength, buffer.audioBufferList))
        } catch {
            ExtAudioFileDispose(file)
            throw error
        }
        try checkFileOperation(ExtAudioFileDispose(file))
    }

    private static func checkFileOperation(_ status: OSStatus) throws {
        switch status {
        case noErr: return
        case kAudioConverterErr_FormatNotSupported, kAudioConverterErr_OperationNotSupported,
             kAudioConverterErr_InvalidInputSize, kAudioConverterErr_InvalidOutputSize,
             kAudioConverterErr_InputSampleRateOutOfRange, kAudioConverterErr_OutputSampleRateOutOfRange,
             kAudioConverterErr_UnspecifiedError:
            try check(status)
        default:
            throw RecorderError.database("Opus 파일 저장 오류 (\(status))")
        }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw RecorderError.invalid("Opus 인코딩 오류 (\(status))") }
    }

    private static func resample(_ input: AVAudioPCMBuffer, rate: Int, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: input.format.channelCount),
              let converter = AVAudioConverter(from: input.format, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw RecorderError.invalid("Opus sample-rate conversion")
        }
        // The frame budget preserves the original duration to the nearest encoded sample.
        let source = OpusInputBuffer(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            let buffer = source.take()
            status.pointee = buffer == nil ? .endOfStream : .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0, frames - output.frameLength <= 1 else {
            if let error { throw error }
            throw RecorderError.invalid("Opus resampled frame count")
        }
        if output.frameLength < frames, let planes = output.floatChannelData {
            // Core Audio may round down. Extend by one sample to keep the nearest duration.
            let lastFrame = Int(output.frameLength) - 1
            for channel in 0..<Int(format.channelCount) { planes[channel][lastFrame + 1] = planes[channel][lastFrame] }
            output.frameLength = frames
        }
        return output
    }

    static func validate(_ url: URL, chunk: AudioChunk) throws {
        guard (8_000...192_000).contains(chunk.sampleRate), (1...2).contains(chunk.channels),
              (1...Int64(Int32.max)).contains(chunk.sampleCount) else { throw RecorderError.invalid("Opus metadata") }
        let audio = try AVAudioFile(forReading: url)
        let rate = encodedRate(chunk.sampleRate)
        let frames = encodedFrames(chunk.sampleCount, inputRate: chunk.sampleRate)
        guard audio.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatOpus,
              audio.processingFormat.sampleRate == Double(rate), audio.processingFormat.channelCount == chunk.channels,
              audio.length == frames, frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 8_192) else {
            throw RecorderError.invalid("Opus format or frame count")
        }
        while audio.framePosition < frames {
            try audio.read(into: buffer)
            guard buffer.frameLength > 0 else { throw RecorderError.invalid("Incomplete Opus stream") }
        }
        guard audio.framePosition == frames else { throw RecorderError.invalid("Opus decoded frame count") }
    }
}

/// AVAudioConverter requests input via a sendable callback during the synchronous conversion.
private final class OpusInputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

    func take() -> AVAudioPCMBuffer? {
        lock.withLock {
            defer { buffer = nil }
            return buffer
        }
    }
}
