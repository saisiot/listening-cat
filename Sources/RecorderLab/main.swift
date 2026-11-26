import Foundation
import RecorderCore
import Darwin

func printJSON<T: Encodable>(_ value: T) throws { print(String(decoding: try JSONCodec.encode(value), as: UTF8.self)) }
func syntheticSamples(seconds: Int, rate: Int = 16_000) -> [Int16] {
    (0..<(seconds * rate)).map { Int16((sin(Double($0) * 2 * .pi * 440 / Double(rate)) * 4_000).rounded()) }
}

func audioOptions(_ arguments: ArraySlice<String>) throws -> (format: RecordingFileFormat, sampleRate: Int) {
    guard arguments.count <= 2 else { throw RecorderError.invalid("Unexpected arguments") }
    guard let format = RecordingFileFormat(rawValue: arguments.first ?? "wav") else {
        throw RecorderError.invalid("Audio format must be wav or opus")
    }
    guard let rate = Int(arguments.dropFirst().first ?? "16000"), (8_000...48_000).contains(rate) else {
        throw RecorderError.invalid("Sample rate must be 8000...48000 Hz")
    }
    return (format, rate)
}

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    guard arguments.count >= 3, arguments[1] == "--root" else {
        print("""
        Recorder stage-0 lab — synthetic PCM only; never opens a microphone.
          recorder-lab demo --root PATH
          recorder-lab crash --root PATH FAULT_POINT [wav|opus [SAMPLE_RATE]]
          recorder-lab recover --root PATH
          recorder-lab list --root PATH
          recorder-lab export --root PATH SESSION_UUID
          recorder-lab endurance --root NEW_PATH MINUTES [wav|opus [SAMPLE_RATE]]
        Fault points: \(FaultPoint.allCases.map(\.rawValue).joined(separator: ", "))
        Use a dedicated local test directory. Existing recordings are preserved.
        """)
        exit(arguments.isEmpty || arguments == ["--help"] ? 0 : 2)
    }
    let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
    if arguments[0] == "endurance", FileManager.default.fileExists(atPath: root.path) {
        throw RecorderError.invalid("Endurance requires a new dedicated directory")
    }
    let store = try RecorderStore(root: root)
    switch arguments[0] {
    case "endurance":
        guard arguments.count >= 4, let minutes = Int(arguments[3]), (1...240).contains(minutes) else {
            throw RecorderError.invalid("Endurance minutes must be 1...240")
        }
        let options = try audioOptions(arguments.dropFirst(4))
        let session = try store.createSession(title: "Synthetic endurance \(minutes) minutes", companyID: "fixture", projectID: "endurance")
        let run = UUID(), source = UUID()
        let samples = syntheticSamples(seconds: 2, rate: options.sampleRate)
        let began = ProcessInfo.processInfo.systemUptime
        var timings: [Double] = []
        var audioBytes = 0
        var wavChunks = 0
        for index in 0..<(minutes * 30) {
            let started = ProcessInfo.processInfo.systemUptime
            let chunk = try store.appendAudio(sessionID: session.id, captureRunID: run,
                sampleStart: Int64(index * samples.count), sessionStartMS: Int64(index * 2_000), samples: samples,
                sampleRate: options.sampleRate, format: options.format)
            timings.append(ProcessInfo.processInfo.systemUptime - started)
            audioBytes += chunk.byteCount
            if chunk.relativePath.hasSuffix(".wav") { wavChunks += 1 }
            if index % 30 == 29 {
                _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: source,
                    revision: 1, orderKey: Int64(index), startMS: Int64((index - 29) * 2_000),
                    endMS: Int64((index + 1) * 2_000), text: "합성 시험 문장 \(index / 30 + 1)", state: .final))
            }
        }
        try store.transition(session.id, to: .ended, atMS: Int64(minutes * 60_000))
        try store.markTranscriptionProcessed(session.id)
        let pointer = try store.exportSnapshot(session.id)
        timings.sort()
        try printJSON(["session_id": session.id.uuidString, "snapshot_pointer": pointer.path,
            "fixture": "accelerated_synthetic_pcm_not_realtime_capture", "minutes": String(minutes),
            "chunks": String(timings.count), "elapsed_seconds": String(ProcessInfo.processInfo.systemUptime - began),
            "requested_format": options.format.rawValue, "sample_rate_hz": String(options.sampleRate),
            "stored_audio_bytes": String(audioBytes), "wav_chunks": String(wavChunks),
            "append_p95_seconds": String(timings[Int(Double(timings.count - 1) * 0.95)]),
            "append_max_seconds": String(timings.last ?? 0)])
    case "demo", "crash":
        let crashPoint: FaultPoint?
        if arguments[0] == "crash" {
            guard arguments.count >= 4, let point = FaultPoint(rawValue: arguments[3]) else { throw RecorderError.invalid("Specify one known fault point") }
            crashPoint = point
        } else { guard arguments.count == 3 else { throw RecorderError.invalid("Unexpected arguments") }; crashPoint = nil }
        let options = try audioOptions(arguments.dropFirst(4))
        let samples = syntheticSamples(seconds: 2, rate: options.sampleRate)
        let session = try store.createSession(title: "가상 업체 A · 저장 복구 시험", companyID: "fixture-company-a", projectID: "fixture-project-a")
        let run = UUID()
        let first = try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 0, sessionStartMS: 0,
            samples: samples, sampleRate: options.sampleRate, format: options.format)
        let segmentID = UUID(); let sourceRunID = UUID()
        _ = try store.applyTranscript(TranscriptSegment(id: segmentID, sessionID: session.id, sourceRunID: sourceRunID, revision: 1, orderKey: 0, startMS: 0, endMS: 1_800, text: "이것은 합성 전사", state: .partial))
        _ = try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: first.sampleCount, sessionStartMS: 2_000,
            samples: samples, sampleRate: options.sampleRate, format: options.format, fault: { point in
            if point == crashPoint { _exit(86) }
        })
        _ = try store.applyTranscript(TranscriptSegment(id: segmentID, sessionID: session.id, sourceRunID: sourceRunID, revision: 2, orderKey: 0, startMS: 0, endMS: 3_800, text: "이것은 합성 전사 이벤트입니다. 실제 음성 인식 결과가 아닙니다.", state: .final))
        try store.transition(session.id, to: .paused, atMS: 4_000)
        try store.transition(session.id, to: .recording, atMS: 5_000)
        _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 5_000,
            samples: samples, sampleRate: options.sampleRate, format: options.format)
        try store.transition(session.id, to: .ended, atMS: 7_000)
        let pointer = try store.exportSnapshot(session.id)
        try printJSON(["session_id": session.id.uuidString, "snapshot_pointer": pointer.path, "fixture": "synthetic_pcm_and_transcript", "central_state": "not_connected"])
    case "recover":
        guard arguments.count == 3 else { throw RecorderError.invalid("Unexpected arguments") }
        try printJSON(store.recover())
        for session in try store.listSessions() { _ = try store.exportSnapshot(session.id) }
    case "list":
        guard arguments.count == 3 else { throw RecorderError.invalid("Unexpected arguments") }
        try printJSON(store.listSessions())
    case "export":
        guard arguments.count == 4, let id = UUID(uuidString: arguments[3]) else { throw RecorderError.invalid("Session UUID required") }
        try printJSON(["snapshot_pointer": store.exportSnapshot(id).path])
    default: throw RecorderError.invalid("Unknown command")
    }
} catch {
    FileHandle.standardError.write(Data("recorder-lab: \(error)\n".utf8)); exit(1)
}
