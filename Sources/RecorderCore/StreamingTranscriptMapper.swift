import Foundation

/// Converts volatile speech-recognition ranges into revisioned store segments.
/// Use one mapper per transcription source run and call it from that run's serial writer.
public final class StreamingTranscriptMapper {
    private let sessionID: UUID
    private let sourceRunID: UUID
    private let sessionOffsetMS: Int64
    private var latestByID: [UUID: TranscriptSegment] = [:]

    public init(sessionID: UUID, sourceRunID: UUID, sessionOffsetMS: Int64) {
        self.sessionID = sessionID
        self.sourceRunID = sourceRunID
        self.sessionOffsetMS = sessionOffsetMS
    }

    /// Applies a recognizer range expressed in milliseconds relative to this run.
    /// Returned values are the ordered upserts that the caller should persist atomically.
    public func apply(startMS: Int64, endMS: Int64, text: String, isFinal: Bool) throws -> [TranscriptSegment] {
        guard startMS >= 0, endMS >= startMS, sessionOffsetMS >= 0 else {
            throw RecorderError.invalid("Transcript range must be nonnegative and ordered")
        }
        let (absoluteStart, startOverflow) = startMS.addingReportingOverflow(sessionOffsetMS)
        let (absoluteEnd, endOverflow) = endMS.addingReportingOverflow(sessionOffsetMS)
        guard !startOverflow, !endOverflow, absoluteStart >= 0, absoluteEnd >= absoluteStart else {
            throw RecorderError.invalid("Transcript range overflows session time")
        }

        let state: TranscriptState = isFinal ? .final : .partial
        let sameStart = latestByID.values.first { $0.startMS == absoluteStart }

        if !isFinal {
            for segment in latestByID.values where segment.state == .final {
                guard overlaps(segment, start: absoluteStart, end: absoluteEnd) else { continue }
                if contains(segment, start: absoluteStart, end: absoluteEnd) { return [] }
                if overlaps(segment, start: absoluteStart, end: absoluteEnd) {
                    throw RecorderError.conflict("Partial transcript extends beyond committed final text")
                }
            }
            if let sameStart, sameStart.state == .retracted { return [] }
        }

        if isFinal {
            for segment in latestByID.values where segment.state == .final {
                guard overlaps(segment, start: absoluteStart, end: absoluteEnd) else { continue }
                if segment.startMS == absoluteStart && segment.endMS == absoluteEnd {
                    if segment.text == text { return [] }
                    return [makeRevision(of: segment, end: absoluteEnd, text: text, state: .final)]
                }
                throw RecorderError.conflict("Final transcript overlaps already committed final text")
            }
        }

        if let sameStart, sameStart.state == state {
            if sameStart.endMS == absoluteEnd && sameStart.text == text { return [] }
            if isFinal && sameStart.endMS != absoluteEnd {
                throw RecorderError.conflict("Final transcript range changed after finalization")
            }
            let otherOverlappingPartials = latestByID.values
                .filter { $0.id != sameStart.id && $0.state == .partial && overlaps($0, start: absoluteStart, end: absoluteEnd) }
                .sorted { $0.startMS == $1.startMS ? $0.id.uuidString < $1.id.uuidString : $0.startMS < $1.startMS }
            var changes = otherOverlappingPartials.map { old -> TranscriptSegment in
                makeRevision(of: old, end: old.endMS, text: old.text, state: .retracted)
            }
            let revised = makeRevision(of: sameStart, end: absoluteEnd, text: text, state: state)
            changes.append(revised)
            return changes
        }

        var changes: [TranscriptSegment] = []
        let superseded = latestByID.values
            .filter { $0.state == .partial && overlaps($0, start: absoluteStart, end: absoluteEnd) }
            .sorted { $0.startMS == $1.startMS ? $0.id.uuidString < $1.id.uuidString : $0.startMS < $1.startMS }

        // Reuse the identity of a same-start partial when it is being finalized.
        for old in superseded where old.startMS != absoluteStart {
            changes.append(makeRevision(of: old, end: old.endMS, text: old.text, state: .retracted))
        }
        if isFinal, let sameStart, sameStart.state == .partial {
            changes.append(makeRevision(of: sameStart, end: absoluteEnd, text: text, state: .final))
        } else if isFinal, let sameStart, sameStart.state == .retracted {
            changes.append(makeRevision(of: sameStart, end: absoluteEnd, text: text, state: .final))
        } else {
            let segment = TranscriptSegment(
                id: stableID(startMS: absoluteStart), sessionID: sessionID, sourceRunID: sourceRunID,
                revision: 1, orderKey: absoluteStart, startMS: absoluteStart, endMS: absoluteEnd,
                text: text, state: state
            )
            latestByID[segment.id] = segment
            changes.append(segment)
        }
        return changes
    }

    private func makeRevision(of segment: TranscriptSegment, end: Int64, text: String, state: TranscriptState) -> TranscriptSegment {
        let revised = TranscriptSegment(
            id: segment.id, sessionID: sessionID, sourceRunID: sourceRunID,
            revision: segment.revision + 1, orderKey: segment.orderKey,
            startMS: segment.startMS, endMS: end, text: text, state: state
        )
        latestByID[revised.id] = revised
        return revised
    }

    private func overlaps(_ segment: TranscriptSegment, start: Int64, end: Int64) -> Bool {
        // Treat zero-duration ranges as points, though recognizer ranges are normally nonempty.
        if segment.startMS == segment.endMS || start == end {
            return segment.startMS <= end && start <= segment.endMS
        }
        return segment.startMS < end && start < segment.endMS
    }

    private func contains(_ segment: TranscriptSegment, start: Int64, end: Int64) -> Bool {
        segment.startMS <= start && end <= segment.endMS
    }

    /// Stable across mapper recreation for the same session, source run, and absolute start.
    private func stableID(startMS: Int64) -> UUID {
        let bytes = Array("\(sessionID.uuidString):\(sourceRunID.uuidString):\(startMS)".utf8)
        var a: UInt64 = 14_695_981_039_346_656_037
        var b: UInt64 = 10_995_116_282_11
        for byte in bytes {
            a = (a ^ UInt64(byte)) &* 1_099_511_628_211
            b = (b ^ UInt64(byte &+ 0x9d)) &* 1_099_511_628_211
        }
        var raw = [UInt8](repeating: 0, count: 16)
        for index in 0..<8 {
            raw[index] = UInt8(truncatingIfNeeded: a >> UInt64((7 - index) * 8))
            raw[index + 8] = UInt8(truncatingIfNeeded: b >> UInt64((7 - index) * 8))
        }
        raw[6] = (raw[6] & 0x0f) | 0x50
        raw[8] = (raw[8] & 0x3f) | 0x80
        let tuple = (raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7], raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15])
        return UUID(uuid: tuple)
    }
}
