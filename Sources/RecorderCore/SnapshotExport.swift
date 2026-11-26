import Foundation
import Darwin

public struct SnapshotPointer: Codable, Sendable {
    public let schemaVersion: Int
    public let sessionID: UUID
    public let versionID: String
    public let cursor: ChangeCursor
    public let directory: String
    public let sha256: [String: String]
    // Absent in older pointers. An empty array records an intentional current-only publication.
    let retainedDirectories: [String]?
}

private enum SnapshotFile: String, CaseIterable {
    case session = "session.json"
    case transcript = "transcript.json"
    case bookmarks = "bookmarks.json"
    case timeAnchors = "time-anchors.json"
    case sourceOrigins = "source-origins.json"
    case changes = "changes.jsonl"
    case markdown = "transcript.md"
}

private struct SnapshotGeneration {
    let url: URL
    let sequence: Int64

    init?(_ url: URL) {
        let name = url.lastPathComponent
        let id = String(name.suffix(36))
        let prefix = name.dropLast(36)
        guard UUID(uuidString: id)?.uuidString == id, prefix.last == "-",
              let sequence = Int64(prefix.dropLast()), sequence >= 0, "\(sequence)-" == prefix,
              Self.isDirectory(url) else { return nil }
        self.url = url
        self.sequence = sequence
    }

    static func name(in path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "snapshots", !parts[1].isEmpty,
              parts[1] != ".", parts[1] != ".." else { return nil }
        return String(parts[1])
    }

    static func isDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink == false
    }

    static func isRegularFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink == false
    }

    var creationDate: Date? { try? url.resourceValues(forKeys: [.creationDateKey]).creationDate }

    func ownedFiles() throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        guard files.allSatisfy({ SnapshotFile(rawValue: $0.lastPathComponent) != nil && Self.isRegularFile($0) }) else {
            throw RecorderError.invalid("Unexpected files in a snapshot generation")
        }
        return files
    }

    var isComplete: Bool { (try? ownedFiles().count) == SnapshotFile.allCases.count }

    func remove() throws {
        for file in try ownedFiles() {
            guard unlink(file.path) == 0 else { throw RecorderError.database("Cannot remove expired snapshot file: \(errno)") }
        }
        guard rmdir(url.path) == 0 else { throw RecorderError.database("Cannot remove expired snapshot directory: \(errno)") }
    }
}

extension RecorderStore {
    /// Each immutable generation is completed before current.json is atomically replaced.
    /// A reader pins current.json for each attempt and retries from the pointer if the generation expires.
    @discardableResult public func exportSnapshot(_ sessionID: UUID) throws -> URL {
        try exportSnapshot(sessionID, keepPrevious: true)
    }

    // Audio path replacement must retire previous exports before removing their source files.
    @discardableResult func exportSnapshot(_ sessionID: UUID, keepPrevious: Bool) throws -> URL {
        try locked {
            let value = try snapshot(sessionID)
            let changes = try value.events.map { try JSONCodec.string($0) }.joined(separator: "\n") + "\n"
            let files: [SnapshotFile: Data] = [
                .session: try JSONCodec.encode(value.session),
                .transcript: try JSONCodec.encode(value),
                .bookmarks: try JSONCodec.encode(value.bookmarks),
                .timeAnchors: try JSONCodec.encode(value.timeContext),
                .sourceOrigins: try JSONCodec.encode(sourceManifest(value)),
                .changes: Data(changes.utf8),
                .markdown: Data(markdown(value).utf8),
            ]
            let read = root.appendingPathComponent("read", isDirectory: true)
            let base = read.appendingPathComponent(sessionID.uuidString, isDirectory: true)
            let snapshots = base.appendingPathComponent("snapshots", isDirectory: true)
            for container in [read, base, snapshots] {
                try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                guard SnapshotGeneration.isDirectory(container) else {
                    throw RecorderError.invalid("Invalid read snapshot directory")
                }
            }
            let current = base.appendingPathComponent("current.json")
            let previous = keepPrevious ? snapshotPointer(at: current, sessionID: sessionID, snapshots: snapshots)?.directory : nil
            let name = "\(value.cursor.sequence)-\(UUID().uuidString)"
            let directory = snapshots.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            for (file, data) in files { try DurableFile.write(data, to: directory.appendingPathComponent(file.rawValue)) }
            try DurableFile.syncDirectory(directory)
            try DurableFile.syncDirectory(snapshots)
            let hashes = Dictionary(uniqueKeysWithValues: files.map { ($0.key.rawValue, WaveFile.sha256($0.value)) })
            let pointer = SnapshotPointer(schemaVersion: 1, sessionID: sessionID, versionID: value.versionID,
                                          cursor: value.cursor, directory: "snapshots/\(name)", sha256: hashes,
                                          retainedDirectories: previous.map { [$0] } ?? [])
            try DurableFile.atomic(try JSONCodec.encode(pointer), to: current)
            if keepPrevious {
                try? pruneSnapshots(in: snapshots, keeping: pointer, strict: false)
            } else {
                try pruneSnapshots(in: snapshots, keeping: pointer, strict: true)
            }
            return current
        }
    }

    /// Cleans up superseded generations from existing stores without changing the published pointer.
    public func pruneReadSnapshots() {
        locked {
            let read = root.appendingPathComponent("read", isDirectory: true)
            guard SnapshotGeneration.isDirectory(read),
                  let bases = try? FileManager.default.contentsOfDirectory(at: read, includingPropertiesForKeys: nil) else { return }
            for base in bases {
                guard let sessionID = UUID(uuidString: base.lastPathComponent), sessionID.uuidString == base.lastPathComponent,
                      SnapshotGeneration.isDirectory(base) else { continue }
                let snapshots = base.appendingPathComponent("snapshots", isDirectory: true)
                guard SnapshotGeneration.isDirectory(snapshots),
                      let pointer = snapshotPointer(at: base.appendingPathComponent("current.json"), sessionID: sessionID,
                                                    snapshots: snapshots) else { continue }
                try? pruneSnapshots(in: snapshots, keeping: pointer, strict: false)
            }
        }
    }

    private func snapshotPointer(at url: URL, sessionID: UUID, snapshots: URL) -> SnapshotPointer? {
        guard SnapshotGeneration.isRegularFile(url), let data = try? Data(contentsOf: url),
              let pointer = try? JSONCodec.decode(SnapshotPointer.self, from: data),
              pointer.schemaVersion == 1, pointer.sessionID == sessionID, pointer.cursor.sessionID == sessionID,
              let name = SnapshotGeneration.name(in: pointer.directory),
              let generation = SnapshotGeneration(snapshots.appendingPathComponent(name)),
              generation.sequence == pointer.cursor.sequence, generation.isComplete else { return nil }
        return pointer
    }

    private func pruneSnapshots(in snapshots: URL, keeping pointer: SnapshotPointer, strict: Bool) throws {
        let entries = try FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)
        let generations = entries.compactMap(SnapshotGeneration.init)
        guard let currentName = SnapshotGeneration.name(in: pointer.directory),
              let current = generations.first(where: { $0.url.lastPathComponent == currentName }), current.isComplete else {
            throw RecorderError.invalid("Cannot prune snapshots without a complete current generation")
        }
        var previousName = pointer.retainedDirectories?.first.flatMap(SnapshotGeneration.name(in:))
        if pointer.retainedDirectories == nil, let publishedAt = current.creationDate {
            // Older pointers did not identify their predecessor. Use the newest complete generation created before current.
            previousName = generations.compactMap { candidate -> (name: String, created: Date)? in
                guard candidate.sequence <= current.sequence, let created = candidate.creationDate,
                      created < publishedAt, candidate.isComplete else { return nil }
                return (candidate.url.lastPathComponent, created)
            }.max { ($0.created, $0.name) < ($1.created, $1.name) }?.name
        }
        var changed = false
        for generation in generations where generation.url.lastPathComponent != currentName && generation.url.lastPathComponent != previousName {
            do {
                try generation.remove()
                changed = true
            } catch {
                if strict { throw error }
            }
        }
        if strict || changed { try DurableFile.syncDirectory(snapshots) }
    }

    /// Saves the same Markdown shown in snapshot exports to a user-chosen standalone file.
    /// Atomic replacement preserves an existing destination if generation or writing fails.
    public func exportMarkdown(_ sessionID: UUID, to destination: URL) throws {
        try writeMarkdown(to: destination) { markdown(try snapshot(sessionID)) }
    }

    /// Renders the current transcript around each active bookmark in the recording.
    public func bookmarkMarkdown(_ sessionID: UUID) throws -> String {
        let value = try snapshot(sessionID)
        guard !value.session.isTrashed else { throw RecorderError.invalid("휴지통의 기록입니다.") }
        let bookmarks = value.bookmarks
        guard !bookmarks.isEmpty else { throw RecorderError.invalid("내보낼 중요 지점이 없습니다.") }

        let timeline = ElapsedTimeline(snapshot: value, policy: .excludingKnownPauses)
        let segments = value.segments.compactMap { segment -> (start: Int64, end: Int64, segment: TranscriptSegment)? in
            guard segment.state != .retracted, !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let start = timeline.elapsedMS(atSessionMS: segment.startMS)
            let end = timeline.elapsedMS(atSessionMS: segment.endMS)
            // Skip intervals wholly inside a collapsed pause. Keep instantaneous entries.
            guard end > start || segment.startMS == segment.endMS else { return nil }
            return (start, end, segment)
        }.sorted { ($0.start, $0.end, $0.segment.orderKey) < ($1.start, $1.end, $1.segment.orderKey) }

        var lines = ["# 중요 지점 전사", "", "**녹음** \(markdownInline(value.session.title))", "",
                     "각 중요 지점의 2분 전부터 1분 후까지를 경과 시간으로 표시합니다. 구간 경계에 걸친 문장은 전체를 싣습니다."]
        for mark in bookmarks {
            let position = timeline.elapsedMS(atSessionMS: mark.positionMS)
            let lower = max(0, position - 120_000)
            let upper = position + min(60_000, max(0, timeline.durationMS - position))
            lines += ["", "## \(elapsedTimestamp(position)) · \(markdownInline(mark.label))", "",
                      "**전사 구간** \(elapsedTimestamp(lower))–\(elapsedTimestamp(upper))", ""]
            let matches = segments.filter { row in
                guard lower < upper, row.start < upper else { return false }
                return row.end > lower || (row.start == row.end && row.start == lower)
            }
            if matches.isEmpty {
                lines.append("이 범위에 저장된 전사문이 없습니다.")
            }
            for row in matches {
                let interval = "\(elapsedTimestamp(row.start))–\(elapsedTimestamp(row.end))"
                let state = row.segment.state == .partial ? " (임시)" : ""
                lines.append("- **\(interval)**\(state) \(markdownInline(row.segment.text))")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func exportBookmarkMarkdown(_ sessionID: UUID, to destination: URL) throws {
        try writeMarkdown(to: destination) { try bookmarkMarkdown(sessionID) }
    }

    private func writeMarkdown(to destination: URL, document: () throws -> String) throws {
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
        try DurableFile.atomic(Data(try document().utf8), to: target)
    }

    private func markdownInline(_ text: String) -> String {
        literal(text.split(whereSeparator: \.isNewline).joined(separator: " "))
    }

    // Escape user text so exported recordings do not introduce active HTML or fake headings.
    private func literal(_ text: String) -> String {
        var output = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        for character in ["\\", "`", "*", "_", "[", "]", "#", "!"] { output = output.replacingOccurrences(of: character, with: "\\" + character) }
        return output.replacingOccurrences(of: "\n", with: "  \n")
    }

    private func elapsedTimestamp(_ milliseconds: Int64) -> String {
        String(format: "%02lld:%02lld:%02lld.%03lld", milliseconds / 3_600_000,
               (milliseconds / 60_000) % 60, (milliseconds / 1_000) % 60, milliseconds % 1_000)
    }

    private func markdown(_ snapshot: Snapshot) -> String {
        let s = snapshot.session
        var lines = ["# \(literal(s.title))", "", "- 세션: \(s.id)", "- 종류: \(literal(s.kind))", "- 업체: \(literal(s.companyID))", "- 프로젝트: \(literal(s.projectID))", "- 회차: \(s.round)", "- 기록 생성 UTC: \(ISO8601DateFormatter().string(from: s.startedAt))", "- 시간대: \(s.timezone)", "- 녹음 상태: \(s.captureState.rawValue)", "- 전사 상태: \(s.transcriptionState)", "- 중앙 저장: \(s.centralState)", "- 확인된 녹음 길이: \(snapshot.recordedDurationMS)ms", "- 마지막 확인 음원 위치: \(snapshot.lastDurableEndMS)ms", "- 버전: \(snapshot.versionID)", "- 포함 이벤트: 1...\(snapshot.cursor.sequence)", "", s.captureState == .ended ? "종료된 세션의 스냅샷입니다. 전사 완료 여부는 별도입니다." : "진행 중 또는 중단된 세션의 스냅샷입니다.", "", "## 전사", ""]
        if snapshot.segments.isEmpty { lines.append("전사 없음. 음원 존재 여부는 아래 목록을 확인하세요.") }
        let timeContext = snapshot.timeContext
        let elapsed = ElapsedTimeline(snapshot: snapshot, policy: .excludingKnownPauses)
        func elapsedLabel(_ position: Int64) -> String {
            elapsedTimestamp(elapsed.elapsedMS(atSessionMS: position))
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
