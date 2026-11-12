import Foundation

/// A percentage describes the current stage, not elapsed wall-clock time.
public struct AudioImportStatus: Sendable {
    public var filename: String
    public var message: String
    public var fraction: Double
    public var isRunning: Bool
    public var isCancelling: Bool = false
    public var percent: Int { Int((min(1, max(0, fraction.isFinite ? fraction : 0)) * 100).rounded(.down)) }

    public init(filename: String, message: String, fraction: Double, isRunning: Bool) {
        self.filename = filename; self.message = message
        self.fraction = fraction; self.isRunning = isRunning
    }
}
