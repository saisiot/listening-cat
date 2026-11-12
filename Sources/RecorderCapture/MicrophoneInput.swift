import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import RecorderAudioBridge

public struct AudioInputDevice: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let hardwareID: UInt32

    public init(id: String, name: String, hardwareID: UInt32) {
        self.id = id
        self.name = name
        self.hardwareID = hardwareID
    }
}

public struct CapturedAudioFrame: Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    public let hostTimeSeconds: Double

    public init(samples: [Float], sampleRate: Double, hostTimeSeconds: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.hostTimeSeconds = hostTimeSeconds
    }
}

/// Owns one explicitly selected input. Callbacks run off the main actor and must return promptly.
/// A failure disables frame delivery; the owner must call `stop()` on the main actor.
@MainActor
public final class MicrophoneInput {
    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var configurationObserver: AudioConfigurationObserver?
    private var watchdog: DispatchSourceTimer?
    private var captureState: CaptureState?
    private var preparedDevice: AudioInputDevice?
    private var preparedSampleRate: Double?

    public init() {}

    isolated deinit { stop() }

    /// Enumerates hardware without activating an input or asking for microphone permission.
    public static func devices() throws -> [AudioInputDevice] {
        try AudioHardware.inputDevices()
    }

    /// Used by first-launch setup or an explicit recording/permission action; never starts capture.
    public static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return !Task.isCancelled
        case .denied, .restricted: return false
        case .notDetermined:
            return (try? await withAsyncDeadline(timeout: .seconds(30)) {
                await AVCaptureDevice.requestAccess(for: .audio)
            }) ?? false
        @unknown default: return false
        }
    }

    /// Selects an authorized device and returns its native rate without installing a tap or starting capture.
    @discardableResult
    public func prepare(device: AudioInputDevice) throws -> Double {
        guard captureState == nil else { throw InputError.message("마이크 입력이 이미 실행 중입니다.") }
        stop()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw InputError.message("마이크 권한을 먼저 허용해 주세요.")
        }
        guard try Self.devices().contains(where: { $0.id == device.id && $0.hardwareID == device.hardwareID }) else {
            throw InputError.message("선택한 입력 장치를 찾을 수 없습니다. 장치를 다시 선택해 주세요.")
        }

        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        guard let audioUnit = input.audioUnit else {
            throw InputError.message("마이크 입력 Audio Unit을 만들 수 없습니다.")
        }
        // This changes this engine's input unit, never the system default input device.
        var selectedID = AudioDeviceID(device.hardwareID)
        try AudioHardware.check(AudioUnitSetProperty(
            audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &selectedID, UInt32(MemoryLayout<AudioDeviceID>.size)
        ), operation: "선택한 마이크 연결")
        guard try AudioHardware.currentDevice(audioUnit) == device.hardwareID else {
            throw InputError.message("선택한 마이크가 연결되지 않았습니다.")
        }

        let format = try Self.checkedFormat(input)
        engine = newEngine
        preparedDevice = device
        preparedSampleRate = format.sampleRate
        return format.sampleRate
    }

    private static func checkedFormat(_ input: AVAudioInputNode) throws -> AVAudioFormat {
        let hardwareFormat = input.inputFormat(forBus: 0)
        return try nativeCaptureFormat(hardwareFormat)
    }

    /// After switching CurrentDevice, outputFormat can still describe the old graph.
    /// The tap must use the selected device's hardware rate and channel count.
    internal static func nativeCaptureFormat(_ hardwareFormat: AVAudioFormat) throws -> AVAudioFormat {
        guard hardwareFormat.sampleRate.isFinite,
              hardwareFormat.sampleRate >= 8_000, hardwareFormat.sampleRate <= 192_000,
              hardwareFormat.channelCount > 0, hardwareFormat.channelCount <= 64,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: hardwareFormat.sampleRate,
                                         channels: hardwareFormat.channelCount, interleaved: false) else {
            throw InputError.message("선택한 마이크의 입력 형식을 지원하지 않습니다.")
        }
        return format
    }

    /// Preview needs fresh meter samples, rather than the recording path's larger
    /// batches. This is a tap request; hardware can deliver a different frame count.
    internal static func requestedBufferSize(sampleRate: Double, lowLatencyMetering: Bool) -> AVAudioFrameCount {
        guard lowLatencyMetering, sampleRate.isFinite, (8_000...192_000).contains(sampleRate) else { return 4096 }
        return AVAudioFrameCount((sampleRate * 0.020).rounded(.up))
    }

    public func start(
        device: AudioInputDevice,
        lowLatencyMetering: Bool = false,
        onFrame: @escaping @Sendable (CapturedAudioFrame) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) throws {
        guard captureState == nil else { throw InputError.message("마이크 입력이 이미 실행 중입니다.") }
        if preparedDevice != device || engine == nil { try prepare(device: device) }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw InputError.message("마이크 권한을 먼저 허용해 주세요.")
        }
        guard let newEngine = engine, let audioUnit = newEngine.inputNode.audioUnit,
              try AudioHardware.deviceIsAlive(device.hardwareID),
              try AudioHardware.stringProperty(device.hardwareID, selector: kAudioDevicePropertyDeviceUID) == device.id,
              try AudioHardware.currentDevice(audioUnit) == device.hardwareID else {
            stop()
            throw InputError.message("준비한 마이크가 연결 해제되거나 바뀌었습니다. 다시 선택해 주세요.")
        }
        let input = newEngine.inputNode
        let format = try Self.checkedFormat(input)
        guard format.sampleRate == preparedSampleRate else {
            stop()
            throw InputError.message("준비한 마이크의 샘플 속도가 바뀌었습니다. 다시 시작해 주세요.")
        }
        let state = CaptureState(
            device: device, audioUnit: audioUnit, sampleRate: format.sampleRate,
            channels: Int(format.channelCount), interleaved: format.isInterleaved,
            onFrame: onFrame, onFailure: onFailure
        )
        captureState = state
        // Tap sizes are requests. Oversized delivered buffers fail explicitly instead of truncating.
        do {
            // AVFAudio raises NSException for a tap/graph mismatch. Swift catch cannot
            // catch it; keep those Objective-C calls inside the native bridge.
            let bufferSize = Self.requestedBufferSize(sampleRate: format.sampleRate, lowLatencyMetering: lowLatencyMetering)
            try MRRecorderAudioBridge.installInputTap(on: input, bufferSize: bufferSize, format: format) { @Sendable [state] buffer, time in
                state.receive(buffer, at: time)
            }
            tapInstalled = true
            try MRRecorderAudioBridge.startEngine(newEngine)
            guard try AudioHardware.currentDevice(audioUnit) == device.hardwareID else {
                throw InputError.message("시작 중 입력 장치가 바뀌었습니다. 마이크를 다시 선택해 주세요.")
            }
            configurationObserver = AudioConfigurationObserver(engine: newEngine, validateInput: { [weak self, state] in
                guard let self, self.captureState === state, let engine = self.engine else { return nil }
                return state.configurationFailure(format: engine.inputNode.inputFormat(forBus: 0))
            }, onFailure: { [weak self, state] message in
                guard self?.captureState === state else { return }
                state.fail(message)
            })
            state.armWatchdog()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "MyRecorder.input-watchdog"))
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(25))
            // DispatchSourceHandler has no Sendable annotation in the SDK; spell it
            // out so this callback does not inherit this method's MainActor isolation.
            timer.setEventHandler { @Sendable [state] in state.checkHealth() }
            watchdog = timer
            timer.resume()
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        captureState?.deactivate()
        watchdog?.cancel()
        watchdog = nil
        configurationObserver?.invalidate()
        configurationObserver = nil
        if let engine {
            try? MRRecorderAudioBridge.stopEngine(engine, node: engine.inputNode, tapInstalled: tapInstalled)
        }
        tapInstalled = false
        engine = nil
        captureState = nil
        preparedDevice = nil
        preparedSampleRate = nil
    }
}

private enum InputError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

/// Synchronizes the audio and watchdog queues without passing AVAudioPCMBuffer across actors.
/// Audio Unit lifetime is retained by MicrophoneInput until the state has been deactivated.
private final class CaptureState: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var failed = false
    private var lastHostTime: Double?
    private var lastArrival = ProcessInfo.processInfo.systemUptime
    private let device: AudioInputDevice
    private let audioUnit: AudioUnit
    private let sampleRate: Double
    private let channels: Int
    private let interleaved: Bool
    private let onFrame: @Sendable (CapturedAudioFrame) -> Void
    private let onFailure: @Sendable (String) -> Void

    init(
        device: AudioInputDevice, audioUnit: AudioUnit, sampleRate: Double,
        channels: Int, interleaved: Bool,
        onFrame: @escaping @Sendable (CapturedAudioFrame) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.device = device
        self.audioUnit = audioUnit
        self.sampleRate = sampleRate
        self.channels = channels
        self.interleaved = interleaved
        self.onFrame = onFrame
        self.onFailure = onFailure
    }

    func deactivate() { lock.withLock { active = false } }

    func armWatchdog() { lock.withLock { lastArrival = ProcessInfo.processInfo.systemUptime } }

    func fail(_ message: String) {
        let shouldNotify = lock.withLock {
            guard active, !failed else { return false }
            failed = true
            return true
        }
        if shouldNotify { onFailure(message) }
    }

    func receive(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        let frameCount = Int(buffer.frameLength)
        // A zero-length callback is not evidence of arriving audio. The watchdog handles it.
        guard frameCount > 0 else { return }
        guard frameCount <= 8192 else {
            fail("마이크 입력 버퍼가 허용 크기를 넘어 입력을 중단했습니다.")
            return
        }
        let format = buffer.format
        guard format.commonFormat == .pcmFormatFloat32,
              format.sampleRate == sampleRate,
              Int(format.channelCount) == channels,
              format.isInterleaved == interleaved,
              let channelData = buffer.floatChannelData else {
            fail("마이크 입력 형식이 바뀌어 입력을 중단했습니다.")
            return
        }
        guard time.isHostTimeValid else {
            fail("마이크 입력 시각을 확인할 수 없어 입력을 중단했습니다.")
            return
        }
        let hostTime = AVAudioTime.seconds(forHostTime: time.hostTime)
        guard hostTime.isFinite, hostTime > 0 else {
            fail("마이크 입력 시각이 유효하지 않아 입력을 중단했습니다.")
            return
        }
        var samples = [Float](repeating: 0, count: frameCount)
        for frame in 0..<frameCount {
            var sum: Double = 0
            for channel in 0..<channels {
                let value = interleaved ? channelData[0][frame * channels + channel] : channelData[channel][frame]
                guard value.isFinite else {
                    fail("마이크에서 유효하지 않은 샘플이 들어와 입력을 중단했습니다.")
                    return
                }
                sum += Double(value)
            }
            samples[frame] = Float(sum / Double(channels))
        }
        var invalidTime = false
        let deliver = lock.withLock {
            guard active, !failed else { return false }
            if let lastHostTime, hostTime <= lastHostTime {
                invalidTime = true
                return false
            }
            lastHostTime = hostTime
            lastArrival = ProcessInfo.processInfo.systemUptime
            return true
        }
        if invalidTime { fail("마이크 입력 시각이 역행해 입력을 중단했습니다.") }
        if deliver { onFrame(CapturedAudioFrame(samples: samples, sampleRate: sampleRate, hostTimeSeconds: hostTime)) }
    }

    func configurationFailure(format: AVAudioFormat) -> String? {
        lock.withLock {
            guard active, !failed else { return nil }
            if let failure = deviceFailure() { return failure }
            guard format.sampleRate == sampleRate, Int(format.channelCount) == channels else {
                return "마이크 입력 형식이 바뀌었습니다. 입력 장치를 확인하고 다시 시작해 주세요."
            }
            return nil
        }
    }

    // Caller holds lock, which keeps the Audio Unit alive until its properties are read.
    private func deviceFailure() -> String? {
        do {
            guard try AudioHardware.deviceIsAlive(device.hardwareID),
                  try AudioHardware.stringProperty(device.hardwareID, selector: kAudioDevicePropertyDeviceUID) == device.id,
                  try AudioHardware.currentDevice(audioUnit) == device.hardwareID else {
                return "선택한 마이크가 연결 해제되거나 바뀌었습니다. 장치를 다시 선택해 주세요."
            }
        } catch {
            return "선택한 마이크 상태를 확인할 수 없습니다. 장치를 확인해 주세요."
        }
        return nil
    }

    func checkHealth() {
        // Hold the lock while reading the Audio Unit so stop cannot invalidate its lifetime.
        let failure: String? = lock.withLock {
            guard active, !failed else { return nil }
            if let failure = deviceFailure() { return failure }
            if ProcessInfo.processInfo.systemUptime - lastArrival > 1.5 {
                return "마이크 샘플이 들어오지 않아 입력을 중단했습니다. 장치를 확인해 주세요."
            }
            return nil
        }
        if let failure { fail(failure) }
    }
}

private enum AudioHardware {
    static func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else { throw InputError.message("\(operation)에 실패했습니다 (\(status)).") }
    }

    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func inputDevices() throws -> [AudioInputDevice] {
        var property = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size), operation: "입력 장치 목록 조회")
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        try ids.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, base), operation: "입력 장치 목록 조회")
        }
        var result: [AudioInputDevice] = []
        for id in ids {
            // A device can disappear while the hardware list is being enumerated.
            guard (try? inputChannelCount(id)) ?? 0 > 0,
                  (try? deviceIsAlive(id)) == true,
                  let uid = try? stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = try? stringProperty(id, selector: kAudioObjectPropertyName) else { continue }
            result.append(AudioInputDevice(id: uid, name: name, hardwareID: id))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func inputChannelCount(_ device: AudioDeviceID) throws -> Int {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size), operation: "입력 채널 조회")
        guard size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try check(AudioObjectGetPropertyData(device, &property, 0, nil, &size, storage), operation: "입력 채널 조회")
        return UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func stringProperty(_ device: AudioDeviceID, selector: AudioObjectPropertySelector) throws -> String {
        var property = address(selector)
        // CoreAudio's DeviceUID and ObjectName properties return a retained CFObject.
        // Use an unmanaged output slot rather than exposing a Swift reference's raw storage.
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try check(AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value), operation: "입력 장치 정보 조회")
        guard let value else { throw InputError.message("입력 장치 정보가 비어 있습니다.") }
        return value.takeRetainedValue() as String
    }

    static func deviceIsAlive(_ device: AudioDeviceID) throws -> Bool {
        var property = address(kAudioDevicePropertyDeviceIsAlive)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        try check(AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value), operation: "입력 장치 연결 확인")
        return value != 0
    }

    static func currentDevice(_ audioUnit: AudioUnit) throws -> AudioDeviceID {
        var value: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioUnitGetProperty(audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &value, &size), operation: "선택한 입력 장치 확인")
        return value
    }
}
