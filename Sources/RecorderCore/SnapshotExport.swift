import Foundation

public struct SnapshotPointer: Codable, Sendable {
    public let schemaVersion: Int
    public let sessionID: UUID
    public let versionID: String
    public let cursor: ChangeCursor
    public let directory: String
    public let sha256: [String: String]
}

extension RecorderStore {
    /// Each immutable generation is completed before current.json is atomically replaced.
    /// A reader resolves current.json ONCE and verifies all files against that generation.
    @discardableResult public func exportSnapshot(_ sessionID: UUID) throws -> URL {
        try locked {
        let value = try snapshot(sessionID)
        let base = root.appendingPathComponent("read/\(sessionID.uuidString)", isDirectory: true)
        let name = "snapshots/\(value.cursor.sequence)-\(UUID().uuidString)"
        let directory = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let changes = try value.events.map { try JSONCodec.string($0) }.joined(separator: "\n") + "\n"
        let files: [String: Data] = [
            "session.json": try JSONCodec.encode(value.session),
            "transcript.json": try JSONCodec.encode(value),
            "bookmarks.json": try JSONCodec.encode(value.bookmarks),
            "time-anchors.json": try JSONCodec.encode(value.timeContext),
            "source-origins.json": try JSONCodec.encode(sourceManifest(value)),
            "changes.jsonl": Data(changes.utf8),
            "transcript.md": Data(markdown(value).utf8),
        ]
        for (file,data) in files { try DurableFile.write(data, to: directory.appendingPathComponent(file)) }
        try DurableFile.syncDirectory(directory)
        try DurableFile.syncDirectory(directory.deletingLastPathComponent())
        let pointer = SnapshotPointer(schemaVersion: 1, sessionID: sessionID, versionID: value.versionID, cursor: value.cursor, directory: name, sha256: files.mapValues(WaveFile.sha256))
        let current = base.appendingPathComponent("current.json")
        try DurableFile.atomic(try JSONCodec.encode(pointer), to: current)
        return current
        }
    }
    /// Saves the same Markdown shown in snapshot exports to a user-chosen standalone file.
    /// Atomic replacement preserves an existing destination if generation or writing fails.
    public func exportMarkdown(_ sessionID: UUID, to destination: URL) throws {
        guard destination.isFileURL else { throw RecorderError.invalid("Markdown destination must be a local file") }
        let target = destination.standardizedFileURL
        let roots = [root.standardizedFileURL, root.resolvingSymlinksInPath().standardizedFileURL]
        // Foundation may leave a symlinked parent unresolved when the leaf does not exist.
        // Resolve the existing destination directory separately before appending the new filename.
        let resolvedParentTarget = target.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(target.lastPathComponent).standardizedFileURL
        let resolvedOriginalParentTarget = destination.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(destination.lastPathComponent).standardizedFileURL
        let targets = [target, destination.resolvingSymlinksInPath().standardizedFileURL,
                       target.resolvingSymlinksInPath().standardizedFileURL,
                       resolvedParentTarget, resolvedOriginalParentTarget]
        guard !targets.contains(where: { candidate in
            roots.contains { protected in
                candidate.path == protected.path || candidate.path.hasPrefix(protected.path + "/")
            }
        }) else { throw RecorderError.invalid("앱 저장소 안에는 내보낼 수 없습니다. 다른 폴더를 선택하세요.") }
        let value = try snapshot(sessionID)
        try DurableFile.atomic(Data(markdown(value).utf8), to: target)
    }

    private func markdown(_ snapshot: Snapshot) -> String {
        let s = snapshot.session
        // Escape user text so exported recordings do not introduce active HTML or fake headings.
        func literal(_ text: String) -> String {
            var output = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            for character in ["\\", "`", "*", "_", "[", "]", "#", "!"] { output = output.replacingOccurrences(of: character, with: "\\" + character) }
            return output.replacingOccurrences(of: "\n", with: "  \n")
        }
        var lines = ["# \(literal(s.title))", "", "- 세션: \(s.id)", "- 종류: \(literal(s.kind))", "- 업체: \(literal(s.companyID))", "- 프로젝트: \(literal(s.projectID))", "- 회차: \(s.round)", "- 기록 생성 UTC: \(ISO8601DateFormatter().string(from: s.startedAt))", "- 시간대: \(s.timezone)", "- 녹음 상태: \(s.captureState.rawValue)", "- 전사 상태: \(s.transcriptionState)", "- 중앙 저장: \(s.centralState)", "- 확인된 녹음 길이: \(snapshot.recordedDurationMS)ms", "- 마지막 확인 음원 위치: \(snapshot.lastDurableEndMS)ms", "- 버전: \(snapshot.versionID)", "- 포함 이벤트: 1...\(snapshot.cursor.sequence)", "", s.captureState == .ended ? "종료된 세션의 스냅샷입니다. 전사 완료 여부는 별도입니다." : "진행 중 또는 중단된 세션의 스냅샷입니다.", "", "## 전사", ""]
        if snapshot.segments.isEmpty { lines.append("전사 없음. 음원 존재 여부는 아래 목록을 확인하세요.") }
        let timeContext = snapshot.timeContext
        let elapsed = ElapsedTimeline(snapshot: snapshot, policy: .excludingKnownPauses)
        func elapsedLabel(_ position: Int64) -> String {
            let milliseconds = elapsed.elapsedMS(atSessionMS: position)
            return String(format: "%02lld:%02lld:%02lld.%03lld", milliseconds / 3_600_000,
                          (milliseconds / 60_000) % 60, (milliseconds / 1_000) % 60, milliseconds % 1_000)
        }
        lines.append("경과시간은 확인된 정지·이어 녹음 대기 시간을 제외합니다. 기록 좌표는 저장된 위치이며 음원 탐색과 원본 추적에 사용합니다.\n")
        lines.append("절대 시각은 기기의 녹음 시각 앵커 기준입니다. 앵커가 없는 과거 기록·공백은 미확인으로 표시합니다. 원래 기록·전사 ID와 원본 음원 위치는 source-origins.json에 보존합니다.\n")
        for segment in snapshot.segments {
            lines.append("[경과 \(elapsedLabel(segment.startMS))–\(elapsedLabel(segment.endMS))] · 기록 좌표 \(segment.startMS)–\(segment.endMS)ms · \(timeContext.label(atMS: segment.startMS)) · 화자 미확인 · \(segment.state.rawValue) · r\(segment.revision)  \n\(literal(segment.text))\n")
        }
        lines += ["", "## 중요 지점", ""]
        for item in snapshot.bookmarks {
            lines.append("- [경과 \(elapsedLabel(item.positionMS))] · 기록 좌표 \(item.positionMS)ms · \(timeContext.label(atMS: item.positionMS)) · \(literal(item.label)) · id: \(item.id)")
        }
        lines += ["", "## 누락·중단", ""]
        for gap in snapshot.gaps { lines.append("- \(gap.startMS)–\(gap.endMS.map(String.init) ?? "불명")ms · \(gap.kind) · \(gap.certainty) · \(gap.reason)") }
        lines += ["", "## 원본 음원", ""]
        for audio in snapshot.audio { lines.append("- \(audio.relativePath) · \(audio.sha256) · \(audio.integrity)") }
        return lines.joined(separator: "\n") + "\n"
    }
}
