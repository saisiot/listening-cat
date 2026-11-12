import AVFoundation
import Darwin
import Foundation
import RecorderCore

/// A per-run pairing of the device wall clock with the same monotonic clock used by audio frames.
/// Subsequent wall-clock adjustments do not rewrite the date of already captured samples.
public struct RecordingClockReference: Sendable {
    public let wallClock: Date
    public let hostSeconds: Double
    public init(wallClock: Date, hostSeconds: Double) {
        self.wallClock = wallClock
        self.hostSeconds = hostSeconds
    }
    public static func now() -> RecordingClockReference {
        let host = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        return RecordingClockReference(wallClock: Date(), hostSeconds: host)
    }
    public func date(forHostSeconds value: Double) throws -> Date {
        let delta = value - hostSeconds
        guard value.isFinite, hostSeconds.isFinite, delta.isFinite,
              wallClock.timeIntervalSince1970.isFinite else { throw RecorderError.invalid("Capture clock reference") }
        let result = wallClock.addingTimeInterval(delta)
        guard result.timeIntervalSince1970.isFinite else { throw RecorderError.invalid("Capture date overflow") }
        return result
    }
}
