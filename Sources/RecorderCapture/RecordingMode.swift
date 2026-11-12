import Foundation
import RecorderCore

public enum RecordingMode: String, CaseIterable, Identifiable, Sendable {
    case microphone
    case onlineMeeting

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .microphone: "대면 · 마이크만"
        case .onlineMeeting: "온라인 회의 · 마이크 + Mac 소리"
        }
    }

    internal func sourceID(microphoneID: String) -> String {
        self == .onlineMeeting ? "online-meeting:\(microphoneID)" : microphoneID
    }

    /// The existing capture-run journal preserves the mode of each continuation.
    /// Older records and merged records without a direct capture run default to microphone.
    internal static func restored(from snapshot: Snapshot) -> Self {
        guard let event = snapshot.events.filter({ $0.kind == "capture.run" }).max(by: { $0.sequence < $1.sequence }),
              let payload = try? JSONCodec.decode([String: String].self, from: Data(event.payloadJSON.utf8)),
              let source = payload["deviceID"] else { return .microphone }
        return source.hasPrefix("online-meeting:") ? .onlineMeeting : .microphone
    }
}
