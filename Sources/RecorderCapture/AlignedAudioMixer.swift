import Foundation

/// Timestamp-addressed bounded buffer. A short look-ahead allows the two input queues to
/// arrive in either order. Missing system samples mean silence; microphone loss is an error.
internal final class AlignedAudioMixer: @unchecked Sendable {
    static let sampleRate = 48_000.0
    private let lock = NSLock()
    private let capacity = 144_000
    private let lookAhead = 24_000
    private var microphone = [Float](repeating: 0, count: 144_000)
    private var system = [Float](repeating: 0, count: 144_000)
    private var origin: Double?
    private var cursor = 0
    private var micEnd = 0
    private var lastMicEnd: Double?
    private var pendingSystem: [CapturedAudioFrame] = []
    private var closed = false
    private let output: @Sendable (CapturedAudioFrame) -> Void
    private let failure: @Sendable (String) -> Void

    init(output: @escaping @Sendable (CapturedAudioFrame) -> Void,
         failure: @escaping @Sendable (String) -> Void) {
        self.output = output; self.failure = failure
    }

    func acceptMicrophone(_ frame: CapturedAudioFrame) {
        lock.withLock {
            guard !closed else { return }
            guard valid(frame) else { fail("마이크 오디오 형식을 확인할 수 없습니다."); return }
            if let lastMicEnd, abs(frame.hostTimeSeconds - lastMicEnd) > 0.050 {
                fail("마이크 입력 시간이 끊겨 온라인 녹음을 중단했습니다."); return
            }
            if origin == nil {
                origin = frame.hostTimeSeconds
                for pending in pendingSystem { insert(pending, isMicrophone: false) }
                pendingSystem.removeAll()
            }
            insert(frame, isMicrophone: true)
            lastMicEnd = frame.hostTimeSeconds + Double(frame.samples.count) / frame.sampleRate
            emit(until: max(0, micEnd - lookAhead))
        }
    }

    func acceptSystem(_ frame: CapturedAudioFrame) {
        lock.withLock {
            guard !closed else { return }
            guard valid(frame) else { fail("시스템 오디오 형식을 확인할 수 없습니다."); return }
            if origin == nil {
                guard pendingSystem.count < 128,
                      pendingSystem.reduce(0, { $0 + $1.samples.count }) + frame.samples.count <= 384_000 else {
                    fail("마이크 입력 대기가 너무 길어 온라인 녹음을 중단했습니다."); return
                }
                pendingSystem.append(frame)
            } else { insert(frame, isMicrophone: false) }
        }
    }

    func finish() {
        lock.withLock {
            guard !closed else { return }
            emit(until: micEnd)
            closed = true; pendingSystem.removeAll()
        }
    }

    func abort(_ message: String) {
        lock.withLock { fail(message) }
    }

    private func valid(_ frame: CapturedAudioFrame) -> Bool {
        frame.sampleRate.isFinite && (8_000...192_000).contains(frame.sampleRate)
            && frame.hostTimeSeconds.isFinite && frame.hostTimeSeconds > 0
            && !frame.samples.isEmpty && frame.samples.count <= 32_768
            && frame.samples.allSatisfy(\.isFinite)
    }

    private func fail(_ message: String) {
        guard !closed else { return }
        // Preserve already aligned pending microphone audio when the controller stops.
        emit(until: micEnd)
        closed = true; pendingSystem.removeAll(); failure(message)
    }

    private func insert(_ frame: CapturedAudioFrame, isMicrophone: Bool) {
        guard !closed, let origin else { return }
        let start = (frame.hostTimeSeconds - origin) * Self.sampleRate
        let end = start + Double(frame.samples.count) * Self.sampleRate / frame.sampleRate
        guard start.isFinite, end.isFinite,
              start >= -Self.sampleRate * 10, end <= Double(cursor + capacity) else {
            fail("온라인 오디오 입력 시간차가 허용 범위를 넘었습니다."); return
        }
        let first = Int((start - 0.001).rounded(.up))
        let last = Int((end - 0.001).rounded(.up))
        if cursor > 0, first < cursor - 2, last > 0 {
            fail("시스템·마이크 오디오가 늦게 도착해 온라인 녹음을 중단했습니다."); return
        }
        guard last > max(cursor, first) else { return }
        for position in max(cursor, first)..<last {
            let source = max(0, (Double(position) - start) * frame.sampleRate / Self.sampleRate)
            let low = min(frame.samples.count - 1, Int(source))
            let high = min(frame.samples.count - 1, low + 1)
            let fraction = Float(source - Double(low))
            let value = frame.samples[low] + (frame.samples[high] - frame.samples[low]) * fraction
            if isMicrophone { microphone[position % capacity] = value }
            else { system[position % capacity] = value }
        }
        if isMicrophone { micEnd = max(micEnd, last) }
    }

    private func emit(until end: Int) {
        guard let origin else { return }
        while cursor < end {
            let count = min(4_800, end - cursor)
            var samples = [Float](repeating: 0, count: count)
            for offset in 0..<count {
                let index = (cursor + offset) % capacity
                samples[offset] = max(-1, min(1, microphone[index] * 0.5 + system[index] * 0.5))
                microphone[index] = 0; system[index] = 0
            }
            output(CapturedAudioFrame(samples: samples, sampleRate: Self.sampleRate,
                                      hostTimeSeconds: origin + Double(cursor) / Self.sampleRate))
            cursor += count
        }
    }
}
