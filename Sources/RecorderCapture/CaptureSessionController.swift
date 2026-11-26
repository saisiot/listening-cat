import AppKit
import AVFoundation
import Combine
import Foundation
import RecorderCore
import Darwin

private final class SpeechSink: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: RecordingWriter?
    func attach(_ writer: RecordingWriter) { lock.lock(); self.writer = writer; lock.unlock() }
    func receive(_ update: LocalSpeechUpdate) { lock.lock(); let writer = writer; lock.unlock(); writer?.receiveTranscript(update) }
}
private final class CaptureFeed: @unchecked Sendable {
    let writer: RecordingWriter
    let speech: RecordingSpeechStream
    private let lock = NSLock()
    private var acceptsSpeech: Bool
    private var acceptsAudio = true
    private let rate: Double
    private let audioError: @Sendable(String)->Void
    private let speechError: @Sendable(String)->Void
    init(writer: RecordingWriter,speech: RecordingSpeechStream,rate: Double,enabled: Bool,audioError: @escaping @Sendable(String)->Void,speechError: @escaping @Sendable(String)->Void) {
        self.writer = writer; self.speech = speech; self.rate = rate; acceptsSpeech = enabled
        self.audioError = audioError; self.speechError = speechError
    }
    func accept(_ frame: CapturedAudioFrame) {
        lock.lock(); defer { lock.unlock() }
        guard acceptsAudio else { return }
        guard writer.offer(frame) else { acceptsAudio = false; writer.markCaptureInterrupted(); audioError("저장 대기가 가득 찼거나 저장이 중단됐습니다."); return }
        if acceptsSpeech && (frame.sampleRate != rate || !speech.offer(samples: frame.samples)) {
            acceptsSpeech = false
            speechError("전사 입력이 중단됐습니다. 음원 녹음은 계속됩니다.")
        }
    }
    var isAcceptingAudio: Bool { lock.withLock { acceptsAudio } }
    func closeAudio() { lock.lock(); acceptsAudio = false; lock.unlock() }
    func disableSpeech() { lock.lock(); acceptsSpeech = false; lock.unlock() }
}

@MainActor public final class CaptureSessionController: ObservableObject {
    @Published public var title = "새 녹음"
    @Published public var companyID = ""
    @Published public var projectID = ""
    @Published public var selectedDeviceID = ""
    @Published public private(set) var whisperModel: WhisperModel = .preferred
    @Published public private(set) var preparingTranscriptionModel = false
    @Published public private(set) var transcriptionEngine: TranscriptionEngine = .whisper
    @Published public private(set) var appleSpeechAvailability: AppleSpeechAvailability = .checking
    public var transcriptionDisplayName: String { transcriptionEngine.displayName(model: whisperModel) }
    public var canChangeTranscriptionEngine: Bool { canManageRecords }
    private var modelPreparationTask: Task<Void, Error>?
    @Published public private(set) var whisperModelInstalled = WhisperModel.preferred.isInstalled
    @Published public var recordingMode: RecordingMode = .microphone
    @Published public var overlayVisible = false
    @Published public private(set) var devices: [AudioInputDevice] = []
    @Published public private(set) var phase = "준비"
    @Published public private(set) var captureState: CaptureState?
    @Published public private(set) var storageText = "녹음 시작 전"
    @Published public private(set) var speechText = "한국어 로컬 전사 대기"
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var busy = true
    @Published public private(set) var preparing = false
    @Published public private(set) var previewing = false
    @Published public private(set) var level: Float = 0
    @Published public private(set) var clipped = false
    @Published public private(set) var microphoneLevel: Float = 0
    @Published public private(set) var systemLevel: Float = 0
    @Published public private(set) var microphoneClipped = false
    @Published public private(set) var systemClipped = false
    @Published public private(set) var elapsedMS: Int64 = 0
    @Published public private(set) var durableMS: Int64 = 0
    @Published public private(set) var segments: [TranscriptSegment] = [] {
        didSet { segmentsRevision &+= 1 }
    }
    public private(set) var segmentsRevision: UInt64 = 0
    @Published public private(set) var finalizingCapture = false
    private var stoppedDisplayMS: Int64?
    @Published public private(set) var bookmarks: [RecordingBookmark] = []
    @Published public private(set) var elapsedTimeline: ElapsedTimeline?
    @Published public private(set) var timeContext: RecordingTimeContext?
    @Published public private(set) var bookmarkBusy = false
    @Published public private(set) var bookmarkMessage: String?
    @Published public private(set) var bookmarkTranscriptMessage: String?
    @Published public private(set) var sessions: [Session] = []
    @Published public private(set) var recordedDurations: [UUID: Int64] = [:]
    @Published public private(set) var recordingAudioFormats: [UUID: RecordingAudioFormat] = [:]
    @Published public private(set) var recordingFileFormat: RecordingFileFormat
    public var compressedAudioSessionIDs: Set<UUID> {
        Set(recordingAudioFormats.compactMap { $0.value == .wav ? nil : $0.key })
    }
    @Published public private(set) var exportingTranscript = false
    @Published public private(set) var compressingAudio = false
    @Published public private(set) var trashedSessions: [Session] = []
    @Published public private(set) var selectedSnapshot: Snapshot?
    @Published public private(set) var managementMessage: String?
    @Published public private(set) var recoveryText = ""
    @Published public private(set) var ready = false
    @Published public private(set) var importStatus: AudioImportStatus?
    private let preferences: UserDefaults
    public let root: URL
    public let playback = RecordingPlaybackController()
    private var store: RecorderStore?
    private var initializationTask: Task<Void, Never>?
    private var libraryReviewTask: Task<Void, Never>?
    private var recoveryReport = RecoveryReport()
    private var shuttingDown = false
    private let input = MicrophoneInput()
    private let onlineInput = OnlineMeetingInput()
    private var currentID: UUID?
    private var originHost: Double = 0
    private var activeToken: UUID?
    private var writer: RecordingWriter?
    private var speech: RecordingSpeechStream?
    private var feed: CaptureFeed?
    private var rate: Double = 0
    private var previewMeter = CaptureMeter()
    private var activity: NSObjectProtocol?
    private var timer: Timer?
    private var sleepObserver: NSObjectProtocol?
    private var currentSegments: [UUID:TranscriptSegment] = [:]
    private var speechFailed = false
    private var previewToken: UUID?
    private var startGeneration: UInt64 = 0
    private var preparationTask: Task<Void, Never>?
    private var importTask: Task<UUID, Error>?
    private var audioCompressionTask: Task<(AudioCompressionResult, Snapshot?, RecordingAudioFormat?), Error>?
    private var importToken: UUID?
    private var importedSessionID: UUID?
    public var canImportAudio: Bool { canManageRecords }
    public var canExportTranscript: Bool { ready && !busy && !exportingTranscript && currentID != nil && !segments.isEmpty }
    public var canShareBookmarkTranscript: Bool {
        ready && !shuttingDown && !busy && !bookmarkBusy && !exportingTranscript && currentID != nil && store != nil && !bookmarks.isEmpty
    }
    public func recordedDuration(for sessionID: UUID) -> Int64? {
        if currentID == sessionID, writer != nil { return durableMS }
        return recordedDurations[sessionID]
    }
    public var isActive: Bool { captureState == .recording || previewing || busy || preparing }
    public var selectedSessionID: UUID? { currentID }
    public var canManageRecords: Bool { ready && !isActive && !bookmarkBusy && captureState != .paused }
    public var canChangeRecordingFileFormat: Bool { !isActive && captureState != .paused && !shuttingDown }
    public var canUsePlayback: Bool { ready && !isActive && currentID != nil }
    public var hasCompressibleAudio: Bool {
        guard captureState == .ended, let snapshot = selectedSnapshot, snapshot.session.id == currentID,
              snapshot.session.captureState == .ended, !snapshot.session.isTrashed else { return false }
        return snapshot.audio.contains(where: \.isAudioCompressionCandidate)
    }
    public var canCompressAudio: Bool { !shuttingDown && canManageRecords && !exportingTranscript && hasCompressibleAudio }
    public var canStart: Bool { ready && !busy && !bookmarkBusy && !preparing && !previewing && captureState == nil }
    public var canResume: Bool {
        ready && !busy && !bookmarkBusy && !preparing && !previewing
            && currentID != nil && !selectedDeviceID.isEmpty
            && (captureState == .paused || captureState == .interrupted || captureState == .ended)
    }
    public var displayedElapsedMS: Int64 {
        if let stoppedDisplayMS { return stoppedDisplayMS }
        guard let elapsedTimeline else { return elapsedMS }
        if captureState == .recording { return elapsedTimeline.elapsedMS(atSessionMS: elapsedMS) }
        return elapsedTimeline.durationMS
    }
    public func displayedPositionMS(_ sessionMS: Int64) -> Int64 {
        elapsedTimeline?.elapsedMS(atSessionMS: sessionMS) ?? max(0, sessionMS)
    }
    public func sessionPositionMS(_ displayedMS: Int64) -> Int64 {
        elapsedTimeline?.sessionMS(atElapsedMS: displayedMS) ?? max(0, displayedMS)
    }
    private func updateElapsedTimeline(_ snapshot: Snapshot) {
        elapsedTimeline = ElapsedTimeline(snapshot: snapshot,
            observedEndMS: snapshot.session.captureState == .paused ? elapsedMS : nil,
            policy: .excludingKnownPauses)
    }
    public var canMarkBookmark: Bool { ready && !busy && !preparing && !previewing && !bookmarkBusy && currentID != nil && store != nil }
    public var caption: String { segments.suffix(3).map { ($0.state == .partial ? "[임시] " : "") + $0.text }.joined(separator: "\n") }
    private static func hostNow() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

    public init(root: URL? = nil, preferences: UserDefaults = .standard) {
        self.preferences = preferences
        self.recordingFileFormat = RecordingFileFormat(rawValue: preferences.string(forKey: "recordingFileFormat") ?? "") ?? .opus
        self.selectedDeviceID = preferences.string(forKey: "preferredMicrophoneDeviceID") ?? ""
        let choice = WhisperModel(rawValue: preferences.string(forKey: "whisperModel") ?? "") ?? .turboQ8
        self.whisperModel = choice; self.whisperModelInstalled = choice.isInstalled
        self.transcriptionEngine = TranscriptionEngine(rawValue: preferences.string(forKey: "transcriptionEngine") ?? "") ?? .whisper
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory,in: .userDomainMask)[0].appendingPathComponent("MyRecorder/data",isDirectory: true)
    }
    public func initialize() async {
        if let initializationTask { await initializationTask.value; return }
        guard !ready, !shuttingDown else { return }
        let task = Task { await openLibrary() }
        initializationTask = task
        await task.value
        initializationTask = nil
    }

    private func openLibrary() async {
        busy = true; errorMessage = nil
        do {
            let root = self.root
            let (openedStore, initialSessions) = try await Task.detached(priority: .userInitiated) {
                let store = try RecorderStore(root: root)
                return (store, try store.listSessions(includeTrashed: true))
            }.value
            try Task.checkCancellation()
            store = openedStore
            showLibrarySessions(initialSessions)

            let unfinished = initialSessions.contains { !$0.isTrashed && ($0.captureState == .recording || $0.captureState == .paused) }
            let (report, durations, recoveredSessions, audioFormats) = try await Task.detached(priority: .userInitiated) {
                let report = unfinished ? try openedStore.recoverInterruptedSessions() : RecoveryReport()
                let recovered = unfinished ? try openedStore.listSessions(includeTrashed: true) : nil
                openedStore.recoverAudioCompressions()
                openedStore.pruneReadSnapshots()
                return (report, try? openedStore.recordedDurations(), recovered, try? openedStore.recordingAudioFormats())
            }.value
            try Task.checkCancellation()
            if let recoveredSessions { showLibrarySessions(recoveredSessions) }
            if let durations { recordedDurations = durations }
            if let audioFormats { recordingAudioFormats = audioFormats }
            showRecoveryReport(report)
            refreshDevices(); ready = true; busy = false
            scheduleLibraryReview(initialSessions, store: openedStore)
            let meterTimer = Timer(timeInterval: 0.05,repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            meterTimer.tolerance = 0.005
            RunLoop.main.add(meterTimer, forMode: .common)
            timer = meterTimer
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification,object: nil,queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.preparationTask?.cancel()
                    self.startGeneration &+= 1
                    self.playback.pause()
                    if self.previewing { self.stopPreview() }
                    else if self.captureState == .recording { await self.stopRun(to: .interrupted,reason: "Mac 절전으로 녹음이 중단됐습니다.") }
                }
            }
        } catch {
            store = nil; busy = false
            if !Task.isCancelled {
                errorMessage = "저장 폴더를 열지 못했거나 중단된 녹음을 복구할 수 없습니다. 다른 실행 중인 녹음 앱이나 디스크 상태를 확인하세요."
            }
        }
    }

    private var canReviewLibrary: Bool { !shuttingDown && canManageRecords && !playback.isPlaying && !exportingTranscript }

    private func scheduleLibraryReview(_ initialSessions: [Session], store: RecorderStore) {
        // Unfinished sessions have already had a full recovery above.
        let ids = initialSessions.reversed().filter {
            !$0.isTrashed && ($0.captureState == .ended || $0.captureState == .interrupted)
        }.map(\.id)
        guard !ids.isEmpty else { return }
        let waitUntilIdle: @Sendable () async throws -> Void = { [weak self] in
            try await Task.sleep(for: .milliseconds(30))
            while let idle = await self?.canReviewLibrary {
                if idle { return }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw CancellationError()
        }
        libraryReviewTask = Task(priority: .background) { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            for id in ids {
                do {
                    let report = try await store.reviewClosedSession(id, beforeBatch: waitUntilIdle)
                    guard report.hasFindings else { continue }
                    self?.showRecoveryReport(report)
                    try await self?.refreshReviewedRecord(id, store: store, waitUntilIdle: waitUntilIdle)
                } catch is CancellationError { return }
                catch {
                    if self?.errorMessage == nil { self?.errorMessage = "일부 저장된 음원 검사를 완료하지 못했습니다." }
                }
            }
        }
    }

    private func showRecoveryReport(_ report: RecoveryReport) {
        guard report.hasFindings else { return }
        recoveryReport.interruptedSessions += report.interruptedSessions
        recoveryReport.importedChunks += report.importedChunks
        recoveryReport.salvagedChunks += report.salvagedChunks
        recoveryReport.damagedChunks += report.damagedChunks
        let r = recoveryReport
        if r.interruptedSessions + r.importedChunks + r.salvagedChunks + r.damagedChunks == 0 {
            recoveryText = "누락 구간이나 확인이 필요한 음원이 있습니다. 기록을 선택해 확인하세요."
        } else {
            recoveryText = "복구 확인: 중단 \(r.interruptedSessions)건, 음원 복구 \(r.importedChunks + r.salvagedChunks)개, 손상 \(r.damagedChunks)개. 기록을 선택해 확인하세요."
        }
    }

    private func refreshReviewedRecord(
        _ id: UUID, store: RecorderStore, waitUntilIdle: @Sendable () async throws -> Void
    ) async throws {
        while true {
            try await waitUntilIdle()
            let selected = currentID == id
            let (duration, snapshot, format) = try await Task.detached(priority: .background) {
                let snapshot = selected ? try store.snapshot(id) : nil
                let format = try store.recordingAudioFormats(sessionID: id)[id]
                return (try snapshot?.recordedDurationMS ?? store.recordedDuration(for: id), snapshot, format)
            }.value
            try Task.checkCancellation()
            guard canReviewLibrary, selected == (currentID == id) else { continue }
            if let snapshot, let shown = selectedSnapshot, snapshot.cursor.sequence > shown.cursor.sequence {
                refreshSelectedAudio(snapshot)
            }
            setAudioFormat(format, for: id)
            recordedDurations[id] = duration
            return
        }
    }
    /// Reserves microphone use for quick dictation without creating a stored session.
    public func acquireDictationInput() -> Bool {
        guard canManageRecords else { return false }
        playback.pause()
        busy = true
        return true
    }
    public func releaseDictationInput() { busy = false }
    /// Only explicit UI selection writes preferences; synthetic UI fixtures never do.
    public func selectInputDevice(_ id: String) {
        guard ready, !isActive, id.isEmpty || devices.contains(where: { $0.id == id }) else { return }
        selectedDeviceID = id
        preferences.set(id, forKey: "preferredMicrophoneDeviceID")
    }
    public func selectRecordingFileFormat(_ format: RecordingFileFormat) {
        guard canChangeRecordingFileFormat, recordingFileFormat != format else { return }
        recordingFileFormat = format
        preferences.set(format.rawValue, forKey: "recordingFileFormat")
    }
    public func refreshDevices() {
        guard captureState != .recording, !previewing else { return }
        do {
            updateAvailableDevices(try MicrophoneInput.devices())
        } catch { errorMessage = "입력 장치 목록을 읽지 못했습니다." }
    }
    internal func updateAvailableDevices(_ available: [AudioInputDevice]) {
        devices = available
        guard !devices.contains(where: { $0.id == selectedDeviceID }) else { return }
        let preferred = preferences.string(forKey: "preferredMicrophoneDeviceID") ?? ""
        // A missing device stays unselected; never silently record from a different microphone.
        selectedDeviceID = devices.contains(where: { $0.id == preferred }) ? preferred : ""
    }
    public func importAudio(from url: URL) async {
        let model = whisperModel; let engine = transcriptionEngine
        await importAudio(from: url, using: { url, store, company, project, update in
            try await AudioFileImport.run(url: url, store: store, companyID: company, projectID: project, model: model, engine: engine, onUpdate: update)
        })
    }
    internal typealias ImportOperation = @Sendable (URL, RecorderStore, String, String, @escaping @Sendable (AudioImportUpdate) -> Void) async throws -> UUID
    internal func importAudio(from url: URL, using operation: @escaping ImportOperation) async {
        guard canImportAudio, let store else { return }
        playback.pause(); busy = true; errorMessage = nil; managementMessage = nil
        let token = UUID(); importToken = token; importedSessionID = nil
        importStatus = AudioImportStatus(filename: url.lastPathComponent, message: "오디오 가져오는 중", fraction: 0, isRunning: true)
        let access = url.startAccessingSecurityScopedResource()
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "오디오 파일 전사")
        defer {
            if access { url.stopAccessingSecurityScopedResource() }
            ProcessInfo.processInfo.endActivity(activity)
            importTask = nil; importToken = nil; busy = false
        }
        let company = companyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let (updates, continuation) = AsyncStream<AudioImportUpdate>.makeStream()
        let delivery = Task { @MainActor [weak self] in
            for await update in updates { self?.receiveImportUpdate(update, token: token) }
        }
        let task = Task.detached(priority: .userInitiated) {
            defer { continuation.finish() }
            return try await operation(url, store,
                company.isEmpty ? "unclassified" : company,
                project.isEmpty ? "unclassified" : project) { update in
                    continuation.yield(update)
                }
        }
        importTask = task
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        // Drain every ordered update, including the session ID, before final UI state.
        await delivery.value
        do {
            let id = try result.get()
            importedSessionID = id
            let snapshot = try await Task.detached { try store.snapshot(id) }.value
            showSnapshot(snapshot)
            importStatus = AudioImportStatus(filename: url.lastPathComponent, message: "전사 완료 · 저장됨", fraction: 1, isRunning: false)
            speechText = snapshot.segments.isEmpty ? "전사 완료 · 인식된 음성 없음" : "파일 전사 완료"
        } catch {
            if let id = importedSessionID, let snapshot = try? store.snapshot(id) { showSnapshot(snapshot) }
            let cancelled = task.isCancelled || error is CancellationError
            importStatus?.message = cancelled ? "가져오기 취소됨" : "가져오기·전사 실패"
            importStatus?.isRunning = false; importStatus?.isCancelling = false
            importStatus?.fraction = min(importStatus?.fraction ?? 0, 0.99)
            phase = cancelled ? "파일 처리 취소" : "파일 처리 실패 · 확인 필요"
            errorMessage = cancelled ? nil : "파일을 처리하지 못했습니다. 지원되는 오디오 파일인지, 저장 공간과 한국어 모델 준비 상태를 확인하세요. 저장된 음원은 기록에 남습니다."
        }
        // Late progress must never replace a completed or failed result.
        importToken = nil
        if let all = try? store.listSessions(includeTrashed: true) { updateLibrary(all) }
    }

    private func receiveImportUpdate(_ update: AudioImportUpdate, token: UUID) {
        guard importToken == token else { return }
        if let id = update.sessionID { importedSessionID = id }
        guard importStatus?.isCancelling != true else { return }
        let message: String
        switch update.stage {
        case .copying: message = "오디오 가져오는 중"
        case .transcribing: message = "한국어 전사 중"
        case .saving: message = "전사록 저장 중"
        case .completed: message = "전사 완료 · 저장됨"
        }
        importStatus = AudioImportStatus(filename: update.filename, message: message,
            fraction: min(0.99, max(0, update.fraction)), isRunning: true)
        phase = message
        if let id = update.sessionID, currentID != id {
            playback.clear(); selectedSnapshot = nil; bookmarks = []; timeContext = nil; elapsedTimeline = nil
            bookmarkTranscriptMessage = nil
            currentID = id; captureState = .ended; title = URL(fileURLWithPath: update.filename).deletingPathExtension().lastPathComponent
            segments = []; currentSegments = [:]; elapsedMS = 0; durableMS = 0
            storageText = "오디오 파일 저장 중"; speechText = "파일 전사 준비"
        }
        if update.stage == .transcribing {
            storageText = "가져온 음원 저장됨"; speechText = "한국어 파일 전사 중"
        }
        for segment in update.segments {
            if segment.state == .retracted { currentSegments.removeValue(forKey: segment.id) }
            else { currentSegments[segment.id] = segment }
        }
        if !update.segments.isEmpty { segments = currentSegments.values.sorted { ($0.startMS, $0.id.uuidString) < ($1.startMS, $1.id.uuidString) } }
    }

    public func cancelAudioImport() {
        guard let importTask else { return }
        importStatus?.isCancelling = true; importStatus?.message = "취소 중 · 저장된 내용 정리"
        importTask.cancel()
    }
    public func selectTranscriptionEngine(_ engine: TranscriptionEngine) {
        guard canChangeTranscriptionEngine else { return }
        transcriptionEngine = engine
        preferences.set(engine.rawValue, forKey: "transcriptionEngine")
        speechText = "다음 전사: \(transcriptionDisplayName)"
    }
    public func refreshAppleSpeechAvailability() async {
        appleSpeechAvailability = await LocalSpeechStream.koreanModelAvailability()
    }
    public func selectWhisperModel(_ model: WhisperModel) {
        guard canChangeTranscriptionEngine else { return }
        whisperModel = model; whisperModelInstalled = model.isInstalled
        preferences.set(model.rawValue, forKey: "whisperModel")
        speechText = "다음 전사: \(transcriptionDisplayName)"
    }
    public func prepareModel() async {
        guard canChangeTranscriptionEngine else { return }
        busy = true; preparingTranscriptionModel = true
        let model = whisperModel; let engine = transcriptionEngine
        let name = transcriptionDisplayName
        speechText = "\(name) 모델 준비 중…"
        let task = Task {
            switch engine {
            case .whisper: try await model.prepare()
            case .appleSpeech: try await LocalSpeechStream.prepareKoreanModel()
            }
        }
        modelPreparationTask = task
        do { try await task.value; speechText = "\(name) 준비 완료" }
        catch is CancellationError { speechText = "모델 준비를 취소했습니다." }
        catch let failure as AppleSpeechFailure { speechText = failure.localizedDescription }
        catch { speechText = "\(name) 준비 실패 · 모델 지원 여부와 연결·저장 공간을 확인하세요." }
        whisperModelInstalled = model.isInstalled
        if engine == .appleSpeech { await refreshAppleSpeechAvailability() }
        preparingTranscriptionModel = false; modelPreparationTask = nil; busy = false
    }
    public func cancelModelPreparation() { modelPreparationTask?.cancel() }
    public func previewInput() async {
        guard !busy, captureState != .recording, let device = devices.first(where: { $0.id == selectedDeviceID }) else { return }
        await runPreparation { await self.beginPreview(device: device) }
    }
    private func beginPreview(device: AudioInputDevice) async {
        playback.pause()
        busy = true; errorMessage = nil; phase = "마이크 권한 확인 중"
        startGeneration &+= 1; let generation = startGeneration
        let token = UUID(); previewToken = token
        guard await MicrophoneInput.requestPermission() else {
            errorMessage = Task.isCancelled ? nil : "마이크 권한을 확인하지 못했습니다. 시스템 설정에서 허용한 뒤 다시 시도하세요."
            phase = Task.isCancelled ? "입력 준비 취소" : "권한 확인 필요"; busy = false; return
        }
        guard startGeneration == generation, !Task.isCancelled else { busy = false; phase = "입력 준비 취소"; return }
        let meter = CaptureMeter(); previewMeter = meter
        do {
            try input.start(device: device,lowLatencyMetering: true,onFrame: { meter.accept($0.samples) },onFailure: { [weak self] message in
                Task { @MainActor in
                    guard let self, self.previewToken == token else { return }
                    self.stopPreview(); self.errorMessage = "입력 확인 중단: \(message)"
                }
            })
            previewing = true; phase = "입력 확인 중 · 저장하지 않음"
        } catch { errorMessage = "입력 시작 실패: \(error.localizedDescription)"; phase = "입력 확인 실패" }
        busy = false
    }
    public func stopPreview() { previewToken = nil; input.stop(); previewing = false; level = 0; clipped = false; phase = captureState?.rawValue ?? "준비" }
    public func start() async {
        guard canStart, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await runPreparation { await self.beginRun(resume: false) }
    }
    public func resume() async {
        guard canResume else { return }
        await runPreparation { await self.beginRun(resume: true) }
    }
    internal func runPreparation(_ operation: @escaping @MainActor () async -> Void) async {
        guard preparationTask == nil else { return }
        preparing = true; busy = true
        defer { preparationTask = nil; preparing = false; busy = false }
        let task = Task { await operation() }
        preparationTask = task
        await task.value
    }
    public func cancelPreparation() {
        guard preparing else { return }
        phase = "준비 취소 중"
        preparationTask?.cancel()
    }
    private func beginRun(resume: Bool) async {
        guard let store, let device = devices.first(where: { $0.id == selectedDeviceID }) else { errorMessage = "입력 장치를 선택하세요."; return }
        playback.pause(); managementMessage = nil; importStatus = nil
        busy = true; errorMessage = nil; phase = "마이크 권한 확인 중"
        startGeneration &+= 1; let generation = startGeneration
        previewToken = nil; speechFailed = false
        guard await MicrophoneInput.requestPermission() else {
            errorMessage = Task.isCancelled ? nil : "마이크 권한을 확인하지 못했습니다."
            phase = Task.isCancelled ? "녹음 준비 취소" : "권한 확인 필요"; busy = false; return
        }
        guard startGeneration == generation, !Task.isCancelled else { busy = false; phase = "녹음 준비 취소"; return }
        let mode = recordingMode
        let engine = transcriptionEngine
        let token = UUID(); let speech = RecordingSpeechStream(engine: engine, model: whisperModel); let sink = SpeechSink()
        var speechReady = false
        do {
            let space = try FileManager.default.attributesOfFileSystem(forPath: root.path)
            guard let free = space[.systemFreeSize] as? NSNumber, free.int64Value >= 64 * 1_024 * 1_024 else { throw RecorderError.database("Low disk capacity") }
            phase = "선택한 마이크 연결 중"
            if mode == .onlineMeeting {
                phase = "Mac 소리 녹음 권한 확인 중"
                rate = try await onlineInput.prepare(device: device)
            } else {
                rate = try input.prepare(device: device)
            }
            guard startGeneration == generation, !Task.isCancelled else { throw CancellationError() }
            phase = "\(speech.name) 준비 중…"
            do {
                try await speech.start(sampleRate: rate,onResult: { sink.receive($0) },onFailure: { [weak self] message in
                    Task { @MainActor in self?.transcriptionFailure(message,token: token) }
                })
                speechReady = true
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                if let failure = error as? AppleSpeechFailure {
                    speechText = "음원만 녹음합니다. \(failure.localizedDescription)"
                } else {
                    speechText = error is AsyncDeadlineError
                        ? "전사 준비 시간 초과 · 음원만 녹음합니다"
                        : "\(speech.name) 준비 실패 · 음원만 녹음합니다 (설정 → 모델에서 준비 상태를 확인하세요)"
                }
            }
            guard startGeneration == generation, !Task.isCancelled else { throw CancellationError() }
            if resume {
                guard let id = currentID else { throw RecorderError.invalid("No session to continue") }
                if captureState != .paused {
                    let report = try await Task.detached(priority: .userInitiated) { try store.recoverPendingAudio(in: id) }.value
                    guard startGeneration == generation, !Task.isCancelled else { throw CancellationError() }
                    showRecoveryReport(report)
                }
                let value = try store.snapshot(id)
                if value.session.captureState == .ended {
                    // Rebuild the host clock from the saved ending, including time while the app was closed.
                    let sinceEnd = max(0, Date().timeIntervalSince(value.session.endedAt ?? Date()))
                    elapsedMS = max(elapsedMS, value.lastCaptureBoundaryMS + Int64(sinceEnd * 1_000))
                    originHost = Self.hostNow() - Double(elapsedMS) / 1_000
                    try store.reopenSession(id, atMS: elapsedMS)
                } else {
                    elapsedMS = max(value.lastCaptureBoundaryMS, max(elapsedMS, Int64(max(0,Self.hostNow() - originHost) * 1_000)))
                    try store.transition(id,to: .recording,atMS: elapsedMS)
                }
            } else {
                let session = try store.createSession(title: title,companyID: companyID.isEmpty ? "unclassified" : companyID,projectID: projectID.isEmpty ? "unclassified" : projectID,
                                                      recordingFileFormat: recordingFileFormat)
                currentID = session.id; originHost = Self.hostNow(); elapsedMS = 0; durableMS = 0
                segments = []; currentSegments = [:]; speechFailed = false
                bookmarks = []; timeContext = nil; bookmarkMessage = nil
                bookmarkTranscriptMessage = nil
            }
            guard let id = currentID else { throw RecorderError.invalid("No session") }
            let recording = try store.snapshot(id)
            updateElapsedTimeline(recording)
            activeToken = token
            let writer = RecordingWriter(store: store,sessionID: id,deviceID: mode.sourceID(microphoneID: device.id),originHostSeconds: originHost,minimumOffsetMS: elapsedMS, transcriptionModel: speechReady && engine == .whisper ? whisperModel : nil,
                transcriptionEngine: speechReady ? engine : nil,
                fileFormat: recording.session.recordingFileFormat ?? .wav,
                onCaptureRun: { [weak self] in Task { @MainActor in await self?.refreshTimeContext(token: token) } },
                onCommit: { [weak self] chunk in Task { @MainActor in self?.didCommit(chunk,token: token) } },
                onOpusFallback: { [weak self] in Task { @MainActor in self?.showOpusFallback(token: token) } },
                onStorageFailure: { [weak self] message in Task { @MainActor in self?.recordingFailure(message,token: token) } },
                onTranscriptFailure: { [weak self] message in Task { @MainActor in self?.transcriptionFailure(message,token: token) } },
                onTranscript: { [weak self] changes in Task { @MainActor in self?.didTranscribe(changes,token: token) } })
            sink.attach(writer)
            let feed = CaptureFeed(writer: writer,speech: speech,rate: rate,enabled: speechReady,
                audioError: { [weak self] message in Task { @MainActor in self?.recordingFailure(message,token: token) } },
                speechError: { [weak self] message in Task { @MainActor in self?.transcriptionFailure(message,token: token) } })
            self.writer = writer; self.speech = speech; self.feed = feed
            if !speechReady { speechFailed = true; writer.markTranscriptionFailed() }
            let onFailure: @Sendable (String) -> Void = { [weak self] message in
                feed.closeAudio(); writer.markCaptureInterrupted()
                Task { @MainActor in self?.recordingFailure(message,token: token) }
            }
            if mode == .onlineMeeting {
                phase = "마이크와 Mac 소리 연결 중"
                try await onlineInput.start(device: device, onFrame: { feed.accept($0) }, onFailure: onFailure)
            } else {
                try input.start(device: device, onFrame: { feed.accept($0) }, onFailure: onFailure)
            }
            guard startGeneration == generation, !Task.isCancelled else { throw CancellationError() }
            guard feed.isAcceptingAudio else { throw RecorderError.invalid("오디오 입력 시작 중 수집이 중단됐습니다.") }
            captureState = .recording; phase = "입력 대기"; storageText = "첫 저장 구간 대기"
            playback.clear(); selectedSnapshot = nil
            if speechReady { speechText = speech.status }
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated,.idleSystemSleepDisabled],reason: "사용자가 시작한 녹음 보존")
        } catch {
            let cancelled = error is CancellationError || Task.isCancelled
            errorMessage = cancelled ? nil : "녹음 시작 실패: \(error.localizedDescription)"
            input.stop(); await onlineInput.stop(); feed?.closeAudio(); await speech.cancel()
            if let writer = self.writer {
                writer.markTranscriptionFailed()
                try? await writer.finishAudio(atMS: max(elapsedMS,Int64(max(0,Self.hostNow() - originHost) * 1_000)),to: .interrupted)
                try? await writer.finishTranscription(processed: false)
            }
            if let id = currentID, let s = try? store.session(id), s.captureState == .recording {
                try? store.transition(id,to: .interrupted,atMS: max(elapsedMS,Int64(max(0,Self.hostNow() - originHost) * 1_000)))
                captureState = .interrupted
            }
            if self.writer != nil { captureState = .interrupted }
            phase = cancelled ? "녹음 준비 취소" : "시작 실패"
            self.writer = nil; self.feed = nil; self.speech = nil; activeToken = nil
        }
        busy = false
    }
    private func refreshTimeContext(token: UUID) async {
        guard activeToken == token, let id = currentID, let store else { return }
        do {
            let context = try await Task.detached { try store.timeContext(sessionID: id) }.value
            guard activeToken == token, currentID == id else { return }
            timeContext = context
        } catch { /* A missing time label must not stop audio capture. Export will report it as unknown. */ }
    }

    /// Capture the click position before awaiting storage, not after a slow write finishes.
    public func addBookmark(label: String = "", atMS: Int64? = nil) async {
        guard canMarkBookmark, let id = currentID, let store else { return }
        let recording = captureState == .recording
        let observed = recording ? max(elapsedMS, Int64(max(0, Self.hostNow() - originHost) * 1_000)) : nil
        let position = atMS ?? observed ?? playback.positionMS
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedLabel = trimmedLabel.isEmpty ? "중요 지점" : trimmedLabel
        await changeBookmarks(sessionID: id, store: store, live: recording) {
            _ = try store.addBookmark(sessionID: id, positionMS: position, label: savedLabel, observedElapsedMS: observed)
        }
    }
    public func removeBookmark(_ bookmarkID: UUID) async {
        guard canMarkBookmark, let id = currentID, let store else { return }
        await changeBookmarks(sessionID: id, store: store, live: captureState == .recording, removing: true) {
            try store.removeBookmark(sessionID: id, bookmarkID: bookmarkID)
        }
    }
    private func changeBookmarks(sessionID: UUID, store: RecorderStore, live: Bool, removing: Bool = false,
                                 operation: @escaping @Sendable () throws -> Void) async {
        bookmarkBusy = true; bookmarkMessage = nil
        bookmarkTranscriptMessage = nil
        defer { bookmarkBusy = false }
        do {
            let result = try await Task.detached {
                try operation()
                let marks = try store.bookmarks(sessionID: sessionID)
                let context = try store.timeContext(sessionID: sessionID)
                var exportFailed = false
                // Live recording persists the event immediately; its normal stop/export captures the new marks.
                if !live { do { _ = try store.exportSnapshot(sessionID) } catch { exportFailed = true } }
                return (marks, context, exportFailed, live ? nil : try store.snapshot(sessionID))
            }.value
            guard currentID == sessionID else { return }
            bookmarks = result.0; timeContext = result.1
            if let snapshot = result.3 { selectedSnapshot = snapshot; updateElapsedTimeline(snapshot) }
            var exportFailed = result.2
            // Stop/export may have raced the event write. Refresh after the event if capture has ended.
            if live && captureState != .recording {
                do {
                    let refreshed = try await Task.detached {
                        let snapshot = try store.snapshot(sessionID)
                        var failed = false
                        do { _ = try store.exportSnapshot(sessionID) } catch { failed = true }
                        return (snapshot, failed)
                    }.value
                    guard currentID == sessionID else { return }
                    selectedSnapshot = refreshed.0
                    updateElapsedTimeline(refreshed.0)
                    bookmarks = refreshed.0.bookmarks
                    timeContext = refreshed.0.timeContext
                    exportFailed = exportFailed || refreshed.1
                } catch { exportFailed = true }
            }
            bookmarkMessage = exportFailed
                ? (removing ? "중요 지점은 제거됐지만 내보내기 갱신에 실패했습니다." : "중요 지점은 저장됐지만 내보내기 갱신에 실패했습니다.")
                : (removing ? "중요 지점을 제거했습니다." : "중요 지점을 저장했습니다.")
        } catch {
            guard currentID == sessionID else { return }
            bookmarkMessage = "중요 지점 \(removing ? "제거" : "저장") 실패: \(error)"
        }
    }

    private func didCommit(_ chunk: AudioChunk,token: UUID) {
        guard activeToken == token else { return }
        if let format = chunk.verifiedAudioFormat {
            setAudioFormat(recordingAudioFormats[chunk.sessionID]?.combining(format) ?? format, for: chunk.sessionID)
        }
        durableMS += chunk.durationMS
        storageText = "현장 저장 확인 \(Self.time(durableMS)) · 마지막 \(Self.time(displayedPositionMS(chunk.sessionStartMS + chunk.durationMS)))"
    }
    private func showOpusFallback(token: UUID) {
        guard activeToken == token else { return }
        errorMessage = "Opus 인코딩에 실패해 이번 녹음 구간을 WAV로 이어서 저장합니다."
    }
    private func didTranscribe(_ changes: [TranscriptSegment],token: UUID) {
        guard activeToken == token else { return }
        for segment in changes {
            if segment.state == .retracted { currentSegments.removeValue(forKey: segment.id) }
            else { currentSegments[segment.id] = segment }
        }
        segments = currentSegments.values.sorted { ($0.startMS,$0.id.uuidString) < ($1.startMS,$1.id.uuidString) }
    }
    private func transcriptionFailure(_ message: String,token: UUID) {
        guard activeToken == token else { return }
        speechFailed = true; speechText = message; feed?.disableSpeech(); writer?.markTranscriptionFailed()
        if let speech { Task { await speech.cancel() } }
    }
    private func recordingFailure(_ message: String,token: UUID) {
        guard activeToken == token else { return }
        input.stop(); feed?.closeAudio(); errorMessage = message; phase = "녹음 오류"
        if !busy { Task { await self.stopRun(to: .interrupted,reason: message) } }
    }
    public func pause() async { guard captureState == .recording, !busy else { return }; await stopRun(to: .paused) }
    public func finish() async {
        guard !busy else { return }
        if writer != nil { await stopRun(to: .ended); return }
        guard let id = currentID, let store, captureState == .paused || captureState == .interrupted else { return }
        busy = true; playback.pause()
        defer { busy = false }
        do {
            elapsedMS = max(elapsedMS,Int64(max(0,Self.hostNow() - originHost) * 1_000))
            let boundary = elapsedMS
            let result = try await Task.detached(priority: .userInitiated) {
                try store.transition(id, to: .ended, atMS: boundary)
                _ = try store.exportSnapshot(id)
                return (try store.snapshot(id), try store.listSessions(includeTrashed: true), try store.recordedDurations())
            }.value
            captureState = .ended; phase = "종료"
            let value = result.0
            updateAudioFormat(value)
            selectedSnapshot = value; updateElapsedTimeline(value); bookmarks = value.bookmarks; timeContext = value.timeContext; playback.load(snapshot: value, root: root)
            updateLibrary(result.1, durations: result.2)
        } catch { errorMessage = "종료 상태를 저장하지 못했습니다." }
    }
    private func stopRun(to state: CaptureState,reason: String? = nil) async {
        guard !busy, let writer else { return }
        busy = true; finalizingCapture = true
        defer { finalizingCapture = false; stoppedDisplayMS = nil; busy = false }
        phase = state == .paused ? "일시정지 요청 · 입력 중단 중" : "녹음 종료 요청 · 입력 중단 중"
        let stoppedAtMS = max(elapsedMS, Int64(max(0, Self.hostNow() - originHost) * 1_000))
        stoppedDisplayMS = displayedPositionMS(stoppedAtMS)
        input.stop(); await onlineInput.stop(); feed?.closeAudio()
        // Capture has stopped. Final audio, recognition and exports can still be draining.
        // Keep busy until they finish so resume cannot overwrite this run's writer.
        captureState = state
        level = 0; clipped = false
        microphoneLevel = 0; systemLevel = 0; microphoneClipped = false; systemClipped = false
        phase = state == .paused ? "일시정지 · 마지막 음원 저장 중" : "입력 중단 · 마지막 음원 저장 중"
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        elapsedMS = stoppedAtMS
        var storageOK = true
        do { try await writer.finishAudio(atMS: elapsedMS,to: state) }
        catch { storageOK = false; errorMessage = "음원 저장을 마무리하지 못했습니다. 재실행 시 복구 대상입니다." }
        phase = state == .paused ? "일시정지 · 남은 전사 마무리 중" : "입력 중단 · 남은 전사 마무리 중"
        if let speech, !speechFailed {
            do { try await speech.finish() }
            catch { speechFailed = true; writer.markTranscriptionFailed(); speechText = "전사 종료 처리 실패 · 저장된 음원은 유지" }
        } else if let speech { await speech.cancel() }
        phase = state == .paused ? "일시정지 · 기록 정리 중" : "입력 중단 · 기록 정리 중"
        do { try await writer.finishTranscription(processed: !speechFailed && storageOK) }
        catch { errorMessage = "읽기 스냅샷 생성 실패. 원본 저장소를 확인하세요." }
        // Reading the full event/transcript history must not block the UI actor.
        let refreshed: (Snapshot, [Session], [UUID: Int64])?
        if let id = currentID, let store {
            refreshed = try? await Task.detached(priority: .userInitiated) {
                (try store.snapshot(id), try store.listSessions(includeTrashed: true), try store.recordedDurations())
            }.value
        } else { refreshed = nil }
        if let (snapshot, all, durations) = refreshed {
            updateLibrary(all, durations: durations)
            updateAudioFormat(snapshot)
            selectedSnapshot = snapshot; updateElapsedTimeline(snapshot); bookmarks = snapshot.bookmarks; timeContext = snapshot.timeContext; playback.load(snapshot: snapshot, root: root)
            durableMS = snapshot.recordedDurationMS; segments = snapshot.segments
            currentSegments = Dictionary(uniqueKeysWithValues: segments.map { ($0.id,$0) })
            captureState = storageOK ? snapshot.session.captureState : .interrupted
            storageText = "현장 저장 확인 \(Self.time(durableMS)) · 누락/중단 표시 \(snapshot.gaps.count)개"
        } else { captureState = storageOK ? state : .interrupted }
        if !speechFailed { speechText = "이번 입력 전사 처리 종료" }
        phase = captureState == .ended ? "종료" : captureState == .paused ? "일시정지" : "중단 · 확인 필요"
        if let reason { errorMessage = reason }
        self.writer = nil; self.feed = nil; self.speech = nil; activeToken = nil; level = 0; clipped = false
        microphoneLevel = 0; systemLevel = 0; microphoneClipped = false; systemClipped = false
    }
    public func prepareNewRecording() {
        guard ready, !isActive, !bookmarkBusy, captureState == .ended || captureState == .interrupted else { return }
        resetSelection()
    }
    private func resetSelection() {
        importStatus = nil; importedSessionID = nil
        playback.clear(); selectedSnapshot = nil
        bookmarks = []; timeContext = nil; elapsedTimeline = nil; bookmarkMessage = nil
        bookmarkTranscriptMessage = nil
        currentID = nil; captureState = nil; title = "새 녹음"; companyID = ""; projectID = ""
        segments = []; currentSegments = [:]; durableMS = 0; elapsedMS = 0; originHost = 0
        speechFailed = false; errorMessage = nil; managementMessage = nil
        phase = "준비"; storageText = "녹음 시작 전"; speechText = "전사 대기"
    }
    public func selectSession(_ session: Session) async {
        guard canManageRecords, !session.isTrashed, let store else { return }
        busy = true; playback.pause(); errorMessage = nil; managementMessage = nil
        defer { busy = false }
        do {
            let result = try await Task.detached { try store.snapshot(session.id) }.value
            showSnapshot(result)
        } catch { errorMessage = "기록을 불러오지 못했습니다." }
    }
    private func updateLibrary(_ all: [Session], durations: [UUID: Int64]? = nil) {
        showLibrarySessions(all)
        if let durations = durations ?? (try? store?.recordedDurations()) { recordedDurations = durations }
    }
    private func showLibrarySessions(_ all: [Session]) {
        sessions = all.filter { !$0.isTrashed }; trashedSessions = all.filter(\.isTrashed)
    }
    private func updateAudioFormat(_ snapshot: Snapshot) {
        var format: RecordingAudioFormat?
        for chunk in snapshot.audio {
            guard let chunkFormat = chunk.verifiedAudioFormat else { continue }
            format = format?.combining(chunkFormat) ?? chunkFormat
            if format == .mixed { break }
        }
        setAudioFormat(format, for: snapshot.session.id)
    }
    private func setAudioFormat(_ format: RecordingAudioFormat?, for id: UUID) {
        if recordingAudioFormats[id] != format { recordingAudioFormats[id] = format }
    }
    private func showSnapshot(_ value: Snapshot) {
        let session = value.session
        updateAudioFormat(value)
        if importToken == nil, importedSessionID != session.id { importStatus = nil }
        selectedSnapshot = value
        bookmarks = value.bookmarks; timeContext = value.timeContext; bookmarkMessage = nil
        bookmarkTranscriptMessage = nil
        currentID = session.id; captureState = session.captureState; title = session.title
        recordingMode = .restored(from: value)
        companyID = session.companyID == "unclassified" ? "" : session.companyID
        projectID = session.projectID == "unclassified" ? "" : session.projectID
        segments = value.segments; currentSegments = Dictionary(uniqueKeysWithValues: segments.map { ($0.id,$0) })
        durableMS = value.recordedDurationMS
        recordedDurations[session.id] = value.recordedDurationMS
        elapsedMS = session.captureState == .ended ? value.lastCaptureBoundaryMS
            : max(value.lastCaptureBoundaryMS, Int64(max(0, Date().timeIntervalSince(session.startedAt)) * 1_000))
        updateElapsedTimeline(value)
        originHost = Self.hostNow() - Double(elapsedMS) / 1_000
        phase = session.captureState == .ended ? "저장된 기록" : "복구된 기록 · 재개 시 새 수집 구간"
        speechText = "전사 상태: \(session.transcriptionState)"; speechFailed = session.transcriptionState == "failed"
        storageText = "확인된 음원 \(Self.time(durableMS)) · 누락/중단 표시 \(value.gaps.count)개"
        playback.load(snapshot: value, root: root)
    }
    private func refreshSelectedAudio(_ snapshot: Snapshot) {
        selectedSnapshot = snapshot
        updateElapsedTimeline(snapshot)
        durableMS = snapshot.recordedDurationMS
        storageText = "확인된 음원 \(Self.time(durableMS)) · 누락/중단 표시 \(snapshot.gaps.count)개"
        playback.load(snapshot: snapshot, root: root, preservingPosition: true)
    }
    public func compressAudio(sessionID: UUID) async {
        guard currentID == sessionID, canCompressAudio, let store else { return }
        busy = true; compressingAudio = true
        playback.pause(); errorMessage = nil; managementMessage = nil
        let task = Task.detached(priority: .utility) {
            let result = try store.compressAudio(sessionID: sessionID)
            let snapshot = try? store.snapshot(sessionID)
            let format = snapshot == nil ? (try? store.recordingAudioFormats(sessionID: sessionID))?[sessionID] : nil
            return (result, snapshot, format)
        }
        audioCompressionTask = task
        defer { audioCompressionTask = nil; compressingAudio = false; busy = false }
        do {
            let (result, snapshot, format) = try await task.value
            guard !shuttingDown else { return }
            if let snapshot { updateAudioFormat(snapshot) }
            else if result.didCompress { setAudioFormat(format, for: sessionID) }
            if let snapshot, result.didCompress || snapshot.cursor.sequence != selectedSnapshot?.cursor.sequence {
                refreshSelectedAudio(snapshot)
                recordedDurations[sessionID] = snapshot.recordedDurationMS
            } else if snapshot == nil, result.didCompress {
                playback.clear()
                selectedSnapshot = nil
                errorMessage = "음원은 변환됐습니다. 재생하려면 목록에서 이 기록을 다시 선택해 주세요."
            }
            if result.didCompress {
                let before = ByteCountFormatter.string(fromByteCount: result.bytesBefore, countStyle: .file)
                let after = ByteCountFormatter.string(fromByteCount: result.bytesAfter, countStyle: .file)
                managementMessage = "음원 용량을 줄였습니다. \(before) → \(after)"
            } else {
                managementMessage = "용량을 줄일 수 있는 음원이 없습니다."
            }
            if result.maintenancePending {
                let notice = "일부 원본 파일 정리 또는 내보내기 사본 갱신이 남아 있습니다."
                errorMessage = errorMessage.map { "\($0) \(notice)" } ?? notice
            }
        } catch {
            if !shuttingDown { errorMessage = "음원 용량을 줄이지 못했습니다. \(error)" }
        }
    }
    /// Metadata-only updates keep the playback position and loaded audio intact.
    @discardableResult public func renameRecord(_ id: UUID, title: String) async -> Bool {
        guard canManageRecords, let store else { return false }
        busy = true; errorMessage = nil; managementMessage = nil
        defer { busy = false }
        do {
            let result = try await Task.detached(priority: .utility) {
                try store.renameSession(id, title: title)
                var exportFailed = false
                do { _ = try store.exportSnapshot(id) } catch { exportFailed = true }
                let refresh = Result { (try store.listSessions(includeTrashed: true), try store.snapshot(id)) }
                return (refresh, exportFailed)
            }.value
            managementMessage = "기록 이름을 변경했습니다."
            switch result.0 {
            case .success(let (all, value)):
                updateLibrary(all)
                if currentID == id {
                    selectedSnapshot = value
                    self.title = value.session.title
                }
            case .failure:
                errorMessage = "이름은 저장됐지만 화면을 갱신하지 못했습니다. 기록을 다시 선택해 주세요."
            }
            if result.1 { errorMessage = "변경은 저장됐지만 내보내기 사본 갱신에 실패했습니다. ‘기록 파일 보기’를 다시 실행하세요." }
            return true
        } catch {
            errorMessage = "이름 변경 실패: \(error)"
            return false
        }
    }
    public func trashRecords(_ ids: [UUID]) async {
        await manageRecords(message: "기록 \(ids.count)개를 휴지통으로 옮겼습니다. 음원과 전사는 보관되어 복원할 수 있습니다.") { store in
            try store.trashSessions(ids); return (nil, ids)
        }
    }
    public func restoreRecords(_ ids: [UUID]) async {
        await manageRecords(message: "기록 \(ids.count)개를 복원했습니다.") { store in
            try store.restoreSessions(ids); return (nil, ids)
        }
    }
    public func mergeRecords(_ ids: [UUID], title: String) async {
        await manageRecords(message: "선택한 순서대로 새 기록을 만들었습니다. 원본 기록은 그대로 남아 있습니다.") { store in
            let merged = try store.mergeSessions(ids, title: title); return (merged.id, [merged.id])
        }
    }
    private func manageRecords(message: String, operation: @escaping @Sendable (RecorderStore) throws -> (UUID?, [UUID])) async {
        guard canManageRecords, let store else { return }
        busy = true; playback.pause(); errorMessage = nil; managementMessage = nil
        defer { busy = false }
        let priorID = currentID
        do {
            let result = try await Task.detached(priority: .utility) {
                let (preferredID, changedIDs) = try operation(store)
                var exportFailed = false
                for id in changedIDs { do { _ = try store.exportSnapshot(id) } catch { exportFailed = true } }
                let all = try store.listSessions(includeTrashed: true)
                let selection = preferredID ?? priorID
                let value = try selection.flatMap { id in
                    all.contains(where: { $0.id == id && !$0.isTrashed }) ? try store.snapshot(id) : nil
                }
                return (all, value, exportFailed)
            }.value
            updateLibrary(result.0)
            if let value = result.1 { showSnapshot(value) }
            else if currentID != nil { resetSelection() }
            managementMessage = message
            if result.2 { errorMessage = "변경은 저장됐지만 내보내기 사본 갱신에 실패했습니다. ‘기록 파일 보기’를 다시 실행하세요." }
        } catch { errorMessage = "기록 변경 실패: \(error)" }
    }
    public func revealStorage() { NSWorkspace.shared.open(root) }
    @discardableResult public func exportTranscript(sessionID: UUID, to destination: URL) async -> Bool {
        guard ready, !busy, !exportingTranscript, let store else { return false }
        exportingTranscript = true; errorMessage = nil
        defer { exportingTranscript = false }
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() } }
        do {
            try await Task.detached(priority: .utility) { try store.exportMarkdown(sessionID, to: destination) }.value
            managementMessage = "전사록을 저장했습니다: \(destination.lastPathComponent)"
            return true
        } catch {
            errorMessage = "전사록을 저장하지 못했습니다. 앱 데이터 폴더 밖의 저장 위치와 쓰기 권한을 확인하세요."
            return false
        }
    }
    @discardableResult public func exportBookmarkTranscript(sessionID: UUID, to destination: URL) async -> Bool {
        guard canShareBookmarkTranscript, currentID == sessionID, let store else { return false }
        exportingTranscript = true
        bookmarkTranscriptMessage = nil
        defer { exportingTranscript = false }
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() } }
        do {
            try await Task.detached(priority: .utility) { try store.exportBookmarkMarkdown(sessionID, to: destination) }.value
            if currentID == sessionID { bookmarkTranscriptMessage = "\(destination.lastPathComponent) 파일로 저장했습니다." }
            return true
        } catch {
            if currentID == sessionID { bookmarkTranscriptMessage = "중요 지점 전사를 저장하지 못했습니다. 저장 위치와 쓰기 권한을 확인하세요." }
            return false
        }
    }
    @discardableResult public func copyBookmarkTranscript(sessionID: UUID, to pasteboard: NSPasteboard = .general) async -> Bool {
        guard canShareBookmarkTranscript, currentID == sessionID, let store else { return false }
        exportingTranscript = true
        bookmarkTranscriptMessage = nil
        defer { exportingTranscript = false }
        do {
            let markdown = try await Task.detached(priority: .utility) { try store.bookmarkMarkdown(sessionID) }.value
            guard !shuttingDown, currentID == sessionID else { return false }
            pasteboard.clearContents()
            let copied = pasteboard.setString(markdown, forType: .string)
            bookmarkTranscriptMessage = copied ? "중요 지점 전사를 클립보드에 복사했습니다." : "클립보드에 복사하지 못했습니다."
            return copied
        } catch {
            if currentID == sessionID { bookmarkTranscriptMessage = "중요 지점 전사를 불러오지 못했습니다." }
            return false
        }
    }
    public func exportCurrent() async {
        guard let id = currentID, let store else { return }
        do {
            let path: URL
            if let writer { path = try await writer.exportCurrent() }
            else { path = try await Task.detached { try store.exportSnapshot(id) }.value }
            NSWorkspace.shared.activateFileViewerSelecting([path])
        } catch { errorMessage = "내보내기 실패. 원본 저장은 별도 상태를 확인하세요." }
    }
    private func tick() {
        guard !finalizingCapture else { return }
        if previewing {
            let value = previewMeter.read()
            if level != value.level { level = value.level }; if clipped != value.clipped { clipped = value.clipped }
        } else if captureState == .recording, let writer {
            let value = writer.meter.read()
            if level != value.level { level = value.level }; if clipped != value.clipped { clipped = value.clipped }
            if recordingMode == .onlineMeeting {
                let mic = onlineInput.microphoneMeter.read(), system = onlineInput.systemMeter.read(maxAge: 0.3)
                if microphoneLevel != mic.level { microphoneLevel = mic.level }; if microphoneClipped != mic.clipped { microphoneClipped = mic.clipped }
                if systemLevel != system.level { systemLevel = system.level }; if systemClipped != system.clipped { systemClipped = system.clipped }
            }
            if !busy {
                let nextPhase = value.capturedFrames > 0 ? (recordingMode == .onlineMeeting ? "온라인 회의 녹음 중" : "녹음 중") : "입력 대기"
                if phase != nextPhase { phase = nextPhase }
            }
            let nextElapsed = max(elapsedMS, Int64(max(0, Self.hostNow() - originHost) * 1_000))
            if nextElapsed / 100 != elapsedMS / 100 { elapsedMS = nextElapsed }
            if let speech, !speechFailed, !busy {
                let nextSpeech = speech.status
                if speechText != nextSpeech { speechText = nextSpeech }
            }
        }
        // Paused wall-clock offsets are computed on resume/finish, not published every tick.
    }
    public func shutdown() async {
        shuttingDown = true
        initializationTask?.cancel()
        libraryReviewTask?.cancel()
        if let initializationTask { await initializationTask.value }
        if let libraryReviewTask { await libraryReviewTask.value; self.libraryReviewTask = nil }
        if let task = modelPreparationTask { task.cancel(); _ = try? await task.value }
        if let audioCompressionTask { _ = try? await audioCompressionTask.value }
        playback.clear()
        if let importTask { importTask.cancel(); _ = try? await importTask.value }
        if let preparationTask { preparationTask.cancel(); await preparationTask.value }
        startGeneration &+= 1
        if previewing { stopPreview() }
        if captureState == .recording { await stopRun(to: .interrupted,reason: "앱 종료로 수집 중단") }
        else if captureState == .paused { await finish() }
        timer?.invalidate(); timer = nil
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver); self.sleepObserver = nil }
    }
    public static func time(_ ms: Int64) -> String { let seconds = max(0,ms) / 1_000; return String(format:"%02lld:%02lld:%02lld",seconds / 3_600,(seconds / 60) % 60,seconds % 60) }

    #if RECORDER_UI_TESTING
    internal func showSyntheticImportStatus(_ status: AudioImportStatus) {
        importStatus = status; busy = status.isRunning; phase = status.message
    }
    /// Store-backed synthetic fixture. Tests supply only a temporary synthetic store; no device is opened.
    internal func useSyntheticStore(_ store: RecorderStore, sessionID: UUID, elapsedMS: Int64) throws {
        self.store = store; ready = true; busy = false
        showSnapshot(try store.snapshot(sessionID))
        self.elapsedMS = elapsedMS
        updateElapsedTimeline(try store.snapshot(sessionID))
        originHost = Self.hostNow() - Double(elapsedMS) / 1_000
    }

    /// In-memory design/regression fixture, excluded from release builds. Never opens audio or a store.
    internal func showInterfacePreview(_ state: CaptureState = .recording, preview: Bool = false) {
        showSyntheticUIState(state, tick: 1)
        previewing = preview
        var lecture = Session(title: "강의 준비 메모"); lecture.captureState = .ended
        var project = Session(title: "프로젝트 회의"); project.captureState = .ended
        var current = Session(title: "11월 컨설팅 회의"); current.captureState = state
        sessions = [lecture, project, current]; currentID = current.id
        title = current.title; elapsedMS = 7_398_000; durableMS = 7_396_000
        recordedDurations = [lecture.id: 2_520_000, project.id: 4_320_000, current.id: durableMS]
        recordingAudioFormats = [lecture.id: .opus, project.id: .wav, current.id: .mixed]
        devices = [AudioInputDevice(id: "synthetic-preview", name: "MacBook 마이크", hardwareID: 0)]
        selectedDeviceID = "synthetic-preview"
        let texts = ["오늘은 시범 적용할 업무와 담당자를 정하겠습니다.",
                     "지난 회의에서 나온 자료부터 확인해 볼까요?",
                     "자주 나오는 질문을 다섯 가지로 분류했습니다.",
                     "그럼 이 질문부터 답변 초안을 만들어 보겠습니다."]
        let starts: [Int64] = [7_112_000, 7_145_000, 7_217_000, 7_390_000]
        segments = texts.enumerated().map { index, text in
            TranscriptSegment(id: UUID(), sessionID: current.id, sourceRunID: current.generation,
                revision: 1, orderKey: Int64(index), startMS: starts[index], endMS: starts[index] + 5_000,
                text: text, state: .final)
        }
        bookmarks = starts.prefix(3).enumerated().map { index, position in
            RecordingBookmark(sessionID: current.id, positionMS: position, label: "중요 지점 \(index + 1)")
        }
        storageText = "현장 저장 확인 02:03:16"
        speechText = "Whisper Large v3 Turbo · 전사 대기 8초"
        errorMessage = nil; recoveryText = ""; level = 0.2
    }

    internal func useSyntheticCapture(_ writer: RecordingWriter) {
        self.writer = writer
        captureState = .recording
    }

    /// Presentation-only fixture for opt-in hosting tests. Not compiled into the app bundle.
    /// Deliberately never initializes the store, permissions, microphone, timer, or speech engine.
    internal func showSyntheticUIState(_ state: CaptureState?, tick: Int) {
        ready = true; busy = tick.isMultiple(of: 7)
        previewing = state == nil && tick.isMultiple(of: 2)
        captureState = state
        title = "합성 화면 시험"; phase = state?.rawValue ?? "준비"
        elapsedMS = Int64(tick * 250); durableMS = max(0, elapsedMS - 2_000)
        level = Float(tick % 10) / 10; clipped = tick.isMultiple(of: 11)
        storageText = "현장 저장 확인 \(Self.time(durableMS))"
        speechText = "합성 전사 표시"; errorMessage = state == .interrupted ? "합성 중단 시험" : nil
        recoveryText = state == .interrupted ? "복구 상태 표시 시험" : ""
        if sessions.isEmpty { sessions = [Session(title: title)] }
        currentID = state == nil ? nil : sessions[0].id
        segments = state == nil ? [] : [TranscriptSegment(
            id: sessions[0].id, sessionID: sessions[0].id, sourceRunID: sessions[0].generation,
            revision: tick + 1, orderKey: 0, startMS: 0, endMS: elapsedMS,
            text: "실제 음원이 없는 화면 시험 \(tick)", state: tick.isMultiple(of: 3) ? .final : .partial)]
        overlayVisible = tick.isMultiple(of: 2)
    }
    #endif
}
