import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Captures the selected microphone and Mac playback without recording any screen frames.
@MainActor
public final class OnlineMeetingInput {
    public private(set) var microphoneMeter = CaptureMeter()
    public private(set) var systemMeter = CaptureMeter()
    private let microphone = MicrophoneInput()
    private var filter: SCContentFilter?
    private var preparedDevice: AudioInputDevice?
    private var stream: OnlineSystemStream?
    private var receiver: SystemAudioReceiver?
    private var mixer: AlignedAudioMixer?

    public init() {}

    public func prepare(device: AudioInputDevice) async throws -> Double {
        await stop()
        _ = try microphone.prepare(device: device)
        // getShareableContent is the permission-aware system API. Enumeration alone does not record.
        let content = try await withAsyncDeadline(timeout: .seconds(30)) {
            ShareableContentReference(try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true))
        }
        try Task.checkCancellation()
        guard let display = content.value.displays.first else {
            throw OnlineAudioError.message("시스템 오디오를 캡처할 디스플레이가 없습니다.")
        }
        filter = SCContentFilter(display: display, excludingWindows: [])
        preparedDevice = device
        return AlignedAudioMixer.sampleRate
    }

    public func start(device: AudioInputDevice,
                      onFrame: @escaping @Sendable (CapturedAudioFrame) -> Void,
                      onFailure: @escaping @Sendable (String) -> Void) async throws {
        guard stream == nil, preparedDevice == device, let filter else {
            throw OnlineAudioError.message("온라인 회의 입력을 먼저 준비해 주세요.")
        }
        try Task.checkCancellation()
        microphoneMeter = CaptureMeter(); systemMeter = CaptureMeter()
        let mixer = AlignedAudioMixer(output: onFrame, failure: onFailure)
        self.mixer = mixer
        let receiver = SystemAudioReceiver(mixer: mixer, meter: systemMeter)
        self.receiver = receiver
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        // No screen output is registered, and no image is saved.
        configuration.width = 2; configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: receiver)
        let handle = OnlineSystemStream(stream)
        self.stream = handle
        do {
            try stream.addStreamOutput(receiver, type: .audio, sampleHandlerQueue: receiver.queue)
            try await withAsyncDeadline(timeout: .seconds(15)) { try await handle.start() }
            try Task.checkCancellation()
            let meter = microphoneMeter
            try microphone.start(device: device, onFrame: { frame in
                meter.accept(frame.samples); mixer.acceptMicrophone(frame)
            }, onFailure: { mixer.abort($0) })
        } catch {
            await stop()
            throw error
        }
    }

    public func stop() async {
        let stream = self.stream
        self.stream = nil
        microphone.stop()
        stream?.markStopping()
        // Disable stream-error notifications before an intentional stop.
        receiver?.beginStopping()
        if let stream {
            // Cleanup must run even when the caller cancelled preparation.
            let cleanup = Task.detached { () -> String? in
                do {
                    try await withAsyncDeadline(timeout: .seconds(5)) { try await stream.stop() }
                    return nil
                } catch { return error.localizedDescription }
            }
            if let failure = await cleanup.value {
                mixer?.abort("시스템 오디오 종료를 확인하지 못했습니다: \(failure)")
            }
        }
        // Drain callbacks accepted by ScreenCaptureKit before finishing the tail.
        if let receiver { await receiver.drain() }
        mixer?.finish()
        mixer = nil; receiver = nil; filter = nil; preparedDevice = nil
    }
}

private enum OnlineAudioError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let message): message } }
}

private final class SystemAudioReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "local.my-recorder.system-audio", qos: .userInitiated)
    private let mixer: AlignedAudioMixer
    private let meter: CaptureMeter
    private let lock = NSLock()
    private var stopping = false
    init(mixer: AlignedAudioMixer, meter: CaptureMeter) { self.mixer = mixer; self.meter = meter }
    func beginStopping() { lock.withLock { stopping = true } }
    func drain() async { await withCheckedContinuation { continuation in queue.async { continuation.resume() } } }
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        if !lock.withLock({ stopping }) { mixer.abort("시스템 오디오 수집이 중단됐습니다: \(error.localizedDescription)") }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !lock.withLock({ stopping }), type == .audio, sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }
        do {
            let frame = try SystemAudioFrameDecoder.decode(sampleBuffer)
            meter.accept(frame.samples); mixer.acceptSystem(frame)
        } catch { mixer.abort("시스템 오디오를 읽지 못했습니다: \(error.localizedDescription)") }
    }
}

internal enum SystemAudioFrameDecoder {
    static func decode(_ buffer: CMSampleBuffer) throws -> CapturedAudioFrame {
        guard let description = buffer.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, asbd.mChannelsPerFrame > 0, asbd.mChannelsPerFrame <= 8 else {
            throw OnlineAudioError.message("지원하지 않는 시스템 오디오 형식")
        }
        let count = buffer.numSamples
        guard count > 0, count <= 32_768 else { throw OnlineAudioError.message("시스템 오디오 버퍼 크기 오류") }
        let channels = Int(asbd.mChannelsPerFrame)
        var needed = 0
        let sizing = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(buffer,
            bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard sizing == noErr, needed >= MemoryLayout<AudioBufferList>.size, needed <= 4096 else {
            throw OnlineAudioError.message("시스템 오디오 버퍼 목록 크기 오류")
        }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: 16)
        defer { storage.deallocate() }
        let pointer = storage.assumingMemoryBound(to: AudioBufferList.self)
        var block: CMBlockBuffer?
        defer { withExtendedLifetime(block) {} }
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(buffer, bufferListSizeNeededOut: nil,
            bufferListOut: pointer, bufferListSize: needed,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment), blockBufferOut: &block)
        guard status == noErr else { throw OnlineAudioError.message("시스템 오디오 버퍼 접근 오류 (\(status))") }
        var samples = [Float](repeating: 0, count: count)
        var totalChannels = 0
        for audio in UnsafeMutableAudioBufferListPointer(pointer) {
            let localChannels = Int(audio.mNumberChannels)
            guard localChannels > 0, let data = audio.mData,
                  Int(audio.mDataByteSize) >= count * localChannels * MemoryLayout<Float>.size else {
                throw OnlineAudioError.message("시스템 오디오 채널 크기 오류")
            }
            totalChannels += localChannels
            let values = data.assumingMemoryBound(to: Float.self)
            for index in 0..<count {
                for channel in 0..<localChannels { samples[index] += values[index * localChannels + channel] / Float(channels) }
            }
        }
        guard totalChannels == channels else { throw OnlineAudioError.message("시스템 오디오 채널 불일치") }
        let hostTime = buffer.presentationTimeStamp.seconds
        return CapturedAudioFrame(samples: samples, sampleRate: asbd.mSampleRate, hostTimeSeconds: hostTime)
    }
}

// SCShareableContent is a read-only snapshot from Apple's completion handler.
private struct ShareableContentReference: @unchecked Sendable {
    let value: SCShareableContent
    init(_ value: SCShareableContent) { self.value = value }
}

/// Serializes start/stop intent and cleans up even if a timed-out start completes late.
@MainActor private final class OnlineSystemStream {
    private let value: SCStream
    private var stopping = false
    init(_ value: SCStream) { self.value = value }
    func start() async throws {
        guard !stopping else { throw CancellationError() }
        try await value.startCapture()
        if stopping || Task.isCancelled {
            try? await value.stopCapture()
            throw CancellationError()
        }
    }
    func markStopping() { stopping = true }
    func stop() async throws {
        stopping = true
        try await value.stopCapture()
    }
}
