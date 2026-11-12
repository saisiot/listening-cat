import CryptoKit
import Foundation

public enum WhisperModel: String, CaseIterable, Identifiable, Sendable {
    case turboQ8, largeV3, largeV3Q5, small
    public var id: String { rawValue }
    public static var preferred: WhisperModel {
        WhisperModel(rawValue: UserDefaults.standard.string(forKey: "whisperModel") ?? "") ?? .turboQ8
    }
    public var name: String {
        switch self {
        case .turboQ8: "Whisper Large v3 Turbo Q8"
        case .largeV3: "Whisper Large v3"
        case .largeV3Q5: "Whisper Large v3 Q5"
        case .small: "Whisper Small"
        }
    }
    public var sizeLabel: String {
        switch self { case .turboQ8: "874 MB"; case .largeV3: "3.10 GB"; case .largeV3Q5: "1.08 GB"; case .small: "488 MB" }
    }
    public var filename: String {
        switch self {
        case .turboQ8: "ggml-large-v3-turbo-q8_0.bin"
        case .largeV3: "ggml-large-v3.bin"
        case .largeV3Q5: "ggml-large-v3-q5_0.bin"
        case .small: "ggml-small.bin"
        }
    }
    public var sha256: String {
        switch self {
        case .turboQ8: "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1"
        case .largeV3: "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2"
        case .largeV3Q5: "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1"
        case .small: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
        }
    }
    public var downloadURL: URL {
        URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/\(filename)")!
    }
    public var location: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyRecorder/models", isDirectory: true).appendingPathComponent(filename)
    }
    public var isInstalled: Bool { FileManager.default.fileExists(atPath: location.path) }
    public func prepare() async throws {
        if isInstalled {
            try await Task.detached(priority: .utility) { try verify(location) }.value
            return
        }
        let (temporary, response) = try await URLSession.shared.download(from: downloadURL)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw WhisperDictationError.download }
        try Task.checkCancellation()
        try await Task.detached(priority: .utility) { try verify(temporary) }.value
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !isInstalled { try FileManager.default.moveItem(at: temporary, to: location) }
    }
    private func verify(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1_048_576), !bytes.isEmpty { hash.update(data: bytes) }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else { throw WhisperDictationError.invalidModel }
    }
}
