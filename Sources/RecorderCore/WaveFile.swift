import Foundation
import CryptoKit
import Darwin

public enum WaveFile {
    public struct PCM: Sendable {
        public let samples: [Int16]
        public let sampleRate: Int
        public let channels: Int
        public let truncated: Bool
    }
    public static func encode(samples: [Int16], sampleRate: Int, channels: Int) throws -> Data {
        guard (8_000...192_000).contains(sampleRate), (1...8).contains(channels),
              !samples.isEmpty, samples.count % channels == 0, samples.count <= Int(UInt32.max / 2) - 36 else {
            throw RecorderError.invalid("PCM rate/channels/sample count")
        }
        var data = Data()
        func word<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); word(UInt32(36 + samples.count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8); word(UInt32(16)); word(UInt16(1)); word(UInt16(channels))
        word(UInt32(sampleRate)); word(UInt32(sampleRate * channels * 2)); word(UInt16(channels * 2)); word(UInt16(16))
        data.append(contentsOf: "data".utf8); word(UInt32(samples.count * 2))
        for sample in samples { word(sample) }
        return data
    }
    /// Strict parser for the canonical PCM16 format produced by this writer, not an arbitrary WAV importer.
    public static func decode(_ data: Data, allowTruncated: Bool = false) throws -> PCM {
        guard data.count >= 44 else { throw RecorderError.invalid("Incomplete WAV header") }
        func number(_ offset: Int, _ count: Int) -> UInt32 { (0..<count).reduce(0) { $0 | (UInt32(data[offset + $1]) << ($1 * 8)) } }
        func tag(_ offset: Int, _ string: String) -> Bool { Array(data[offset..<(offset + string.utf8.count)]) == Array(string.utf8) }
        let channels = Int(number(22,2)); let rate = Int(number(24,4)); let declared = Int(number(40,4))
        guard tag(0,"RIFF"), tag(8,"WAVEfmt "), tag(36,"data"), number(16,4) == 16,
              number(20,2) == 1, number(34,2) == 16, (1...8).contains(channels), (8_000...192_000).contains(rate),
              number(28,4) == rate * channels * 2, number(32,2) == channels * 2,
              declared > 0, declared % (channels * 2) == 0, Int(number(4,4)) == 36 + declared,
              data.count <= declared + 44 else { throw RecorderError.invalid("Invalid PCM16 WAV header or trailing bytes") }
        let truncated = data.count < declared + 44
        guard !truncated || allowTruncated else { throw RecorderError.invalid("Truncated WAV") }
        let count = min(declared, data.count - 44) / (channels * 2) * channels
        guard count > 0 else { throw RecorderError.invalid("No complete PCM frames") }
        let samples = (0..<count).map { Int16(bitPattern: UInt16(number(44 + $0 * 2, 2))) }
        return PCM(samples: samples, sampleRate: rate, channels: channels, truncated: truncated)
    }
    public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

enum DurableFile {
    static func write(_ data: Data, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RecorderError.database("Cannot create local file")
        }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.write(contentsOf: data)
        try file.synchronize()
    }
    static func atomic(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        try write(data, to: temp)
        guard rename(temp.path, url.path) == 0 else { throw RecorderError.database("Atomic file replacement failed: \(errno)") }
        try syncDirectory(url.deletingLastPathComponent())
    }
    static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw RecorderError.database("Cannot open storage directory") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw RecorderError.database("Directory synchronization failed: \(errno)") }
    }
}
