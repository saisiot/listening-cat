import SwiftUI
import RecorderCapture
import RecorderCore

/// Search is intentionally limited to record metadata. Transcript search belongs in the open record.
struct RecordLibrarySection: Identifiable, Equatable {
    let day: Date
    let sessions: [Session]
    var id: Date { day }
}

enum RecordLibraryIndex {
    static func matches(_ session: Session, query: String) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return true }
        let fields = [session.title, session.companyID, session.projectID]
            .filter { $0 != "unclassified" }.joined(separator: " ")
        return terms.allSatisfy { fields.localizedStandardContains($0) }
    }

    static func sections(_ sessions: [Session], query: String, calendar: Calendar = .current) -> [RecordLibrarySection] {
        let matching = sessions.filter { matches($0, query: query) }.sorted {
            ($0.startedAt, $0.id.uuidString) > ($1.startedAt, $1.id.uuidString)
        }
        let grouped = Dictionary(grouping: matching) { calendar.startOfDay(for: $0.startedAt) }
        return grouped.keys.sorted(by: >).map { RecordLibrarySection(day: $0, sessions: grouped[$0] ?? []) }
    }
}

@MainActor struct RecordingsSidebar: View {
    @ObservedObject var model: CaptureSessionController
    var onNewRecording: @MainActor () -> Void = {}
    @Environment(\.openSettings) private var openSettings
    @State private var managing = false
    @State private var showingTrash = false
    @State private var query = ""
    @State private var sections: [RecordLibrarySection] = []
    @State private var selected: Set<UUID> = []
    @State private var confirmingTrash = false
    @State private var mergeRequest: MergeSelection?
    @State private var renameRequest: RecordRenameRequest?
    private struct MergeSelection: Identifiable {
        let id = UUID()
        let sources: [Session]
    }
    private var visible: [Session] { sections.flatMap(\.sessions) }
    private var editable: [Session] { visible.filter { $0.captureState == .ended || $0.captureState == .interrupted } }
    private var canCreate: Bool {
        model.ready && !model.isActive && !model.bookmarkBusy
            && (model.captureState == nil || model.captureState == .ended || model.captureState == .interrupted)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            searchField
            Button {
                guard canCreate else { return }
                showingTrash = false; managing = false; selected = []; query = ""
                model.prepareNewRecording()
                onNewRecording()
            } label: {
                Label("새 녹음", systemImage: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 7)
            }
            .buttonStyle(RecorderPrimaryButtonStyle())
            .disabled(!canCreate)
            .accessibilityIdentifier("new-recording")
            .help(canCreate ? "새 기록을 준비합니다. 아직 녹음을 시작하지 않습니다." : "현재 작업을 마친 뒤 새 녹음을 만들 수 있습니다.")

            libraryHeading
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 15) {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(dayLabel(section.day)).font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary).padding(.horizontal, 9)
                            ForEach(section.sessions, id: \.id) { session in recordRow(session) }
                        }
                    }
                    if sections.isEmpty && !model.ready && model.busy {
                        ProgressView("기록 불러오는 중")
                            .controlSize(.small).font(.caption).padding(9)
                    } else if sections.isEmpty && (model.ready || model.errorMessage == nil) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                 ? (showingTrash ? "휴지통이 비어 있습니다." : "아직 저장된 기록이 없습니다.")
                                 : "일치하는 기록이 없습니다.")
                            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text("이름·업체·프로젝트로 검색해 보세요.")
                            }
                        }.font(.caption).foregroundStyle(.secondary).padding(9)
                    }
                }.padding(.vertical, 3)
            }
            .scrollIndicators(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if managing || showingTrash { managementControls }
            if !model.canManageRecords, model.captureState != nil {
                Text("녹음 종료 후 다른 기록을 선택할 수 있습니다.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button { openSettings() } label: {
                    Label("설정", systemImage: "gearshape").font(.system(size: 13))
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityIdentifier("open-recorder-settings")
                Spacer()
                Button { model.revealStorage() } label: { Image(systemName: "folder") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("저장 폴더 열기").accessibilityLabel("저장 폴더 열기")
            }.padding(.horizontal, 8).padding(.bottom, 4)
        }
        .padding(.horizontal, 16).padding(.top, 22).padding(.bottom, 16)
        .frame(minWidth: 220, idealWidth: 240, maxWidth: 280)
        .background(RecorderStyle.sidebar)
        .onAppear { refreshIndex() }
        // The expensive filter/group operation runs only on library or query changes,
        // not on the recorder's frequent meter and clock notifications.
        .onChange(of: model.sessions) { _, _ in refreshIndex() }
        .onChange(of: model.trashedSessions) { _, _ in refreshIndex() }
        .onChange(of: query) { _, _ in refreshIndex() }
        .onChange(of: showingTrash) { _, value in
            selected = []; managing = value; refreshIndex()
        }
        .alert("기록 \(selected.count)개를 휴지통으로 옮길까요?", isPresented: $confirmingTrash) {
            Button("취소", role: .cancel) {}
            Button("휴지통으로 이동", role: .destructive) {
                let ids = Array(selected); Task { await model.trashRecords(ids) }
            }
        } message: {
            Text("선택한 기록의 음원과 전사가 목록에서 함께 숨겨집니다. 원본 파일과 이력은 보관되며 휴지통에서 복원할 수 있습니다.")
        }
        .sheet(item: $renameRequest) { request in
            RenameRecordSheet(model: model, session: request.session)
        }
        .sheet(item: $mergeRequest) { request in
            MergeRecordsSheet(sources: request.sources) { ids, title in
                mergeRequest = nil
                Task { await model.mergeRecords(ids, title: title) }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("기록 검색", text: $query).textFieldStyle(.plain)
                .accessibilityLabel("기록 이름·업체·프로젝트 검색")
                .accessibilityIdentifier("record-library-search")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.tertiary)
                    .accessibilityLabel("검색 지우기")
            }
        }
        .font(.system(size: 13)).padding(.horizontal, 10).padding(.vertical, 10)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .help("기록 이름·업체·프로젝트를 검색합니다. 전사 본문은 기록을 연 뒤 찾을 수 있습니다.")
    }

    private var libraryHeading: some View {
        HStack(spacing: 6) {
            if showingTrash {
                Button { showingTrash = false } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.plain).disabled(!model.canManageRecords)
                    .accessibilityLabel("기록 목록으로 돌아가기")
            }
            Text(showingTrash ? "휴지통" : "기록")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            if showingTrash { Text("\(model.trashedSessions.count)").font(.caption).foregroundStyle(.tertiary) }
            Spacer()
            if managing && !showingTrash {
                Button("완료") { managing = false; selected = [] }
                    .font(.caption).buttonStyle(.plain).disabled(!model.canManageRecords)
            } else if !showingTrash {
                Menu {
                    Button("기록 관리", systemImage: "checklist") { managing = true; selected = [] }
                        .disabled(!model.canManageRecords)
                    Button("휴지통 (\(model.trashedSessions.count))", systemImage: "trash") { showingTrash = true }
                        .disabled(!model.canManageRecords)
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("기록 관리 및 휴지통").accessibilityLabel("기록 관리 및 휴지통")
            }
        }.padding(.horizontal, 8)
    }

    private func recordRow(_ session: Session) -> some View {
        let current = model.selectedSessionID == session.id && !showingTrash
        let state = current ? (model.captureState ?? session.captureState) : session.captureState
        let canEdit = session.captureState == .ended || session.captureState == .interrupted
        let duration = current && state == .recording ? model.displayedElapsedMS : model.recordedDuration(for: session.id)
        return HStack(alignment: .top, spacing: 6) {
            if managing || showingTrash {
                Toggle("\(session.title) 선택", isOn: Binding(
                    get: { selected.contains(session.id) },
                    set: { if $0 { selected.insert(session.id) } else { selected.remove(session.id) } }
                )).labelsHidden().controlSize(.small)
                    .disabled(!model.canManageRecords || !canEdit)
            }
            Button {
                if managing || showingTrash {
                    if selected.contains(session.id) { selected.remove(session.id) }
                    else { selected.insert(session.id) }
                } else { Task { await model.selectSession(session) } }
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        if state == .recording && current {
                            Circle().fill(.red).frame(width: 7, height: 7)
                                .accessibilityLabel("녹음 중")
                        }
                        Text(session.title).font(.system(size: 13, weight: current ? .semibold : .medium))
                            .lineLimit(2).foregroundStyle(.primary)
                    }
                    HStack(spacing: 4) {
                        if state == .recording || state == .paused || state == .interrupted {
                            Text(stateLabel(state))
                                .foregroundStyle(state == .interrupted ? Color.orange : .secondary)
                            Text("·")
                        }
                        Text(duration.map { CaptureSessionController.time($0) } ?? "길이 확인 중")
                            .monospacedDigit().accessibilityIdentifier("record-duration-\(session.id.uuidString)")
                        if let format = model.recordingAudioFormats[session.id] {
                            Text("·")
                            audioFormatLabel(format)
                        }
                        if session.sourceSessionIDs != nil { Image(systemName: "square.stack").help("합친 기록") }
                    }.font(.system(size: 11)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(RecorderReadableButtonStyle())
                .disabled(!model.canManageRecords || ((managing || showingTrash) && !canEdit))
            if !managing && !showingTrash {
                Button { renameRequest = RecordRenameRequest(session: session) } label: {
                    Image(systemName: "pencil").font(.system(size: 10))
                }.buttonStyle(.plain).foregroundStyle(.tertiary)
                    .help("이름 변경").accessibilityLabel("이름 변경")
                    .disabled(!model.canManageRecords || !canEdit)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 12)
        .background(current ? RecorderStyle.accent.opacity(0.095) : .clear, in: RoundedRectangle(cornerRadius: 9))
        .contextMenu {
            if !showingTrash {
                Button("이름 변경…") { renameRequest = RecordRenameRequest(session: session) }
                    .disabled(!model.canManageRecords || !canEdit)
            }
        }
    }

    private func audioFormatLabel(_ format: RecordingAudioFormat) -> some View {
        let label: String
        let description: String
        switch format {
        case .opus: (label, description) = ("Opus", "Opus 압축 음원")
        case .wav: (label, description) = ("WAV", "WAV 무손실 음원")
        case .mixed: (label, description) = ("혼합", "Opus + WAV")
        }
        return Text(label).help(description).accessibilityLabel(description)
    }

    private var managementControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(selected.count)개 선택").font(.caption)
                Spacer()
                Button(selected.count == editable.count && !selected.isEmpty ? "선택 해제" : "전체 선택") {
                    selected = selected.count == editable.count ? [] : Set(editable.map(\.id))
                }.font(.caption).buttonStyle(.plain).disabled(!model.canManageRecords)
            }
            if showingTrash {
                Button("선택 기록 복원", systemImage: "arrow.uturn.backward") {
                    let ids = Array(selected); Task { await model.restoreRecords(ids) }
                }.disabled(selected.isEmpty || !model.canManageRecords)
                Text("원본은 이 Mac에 보관됩니다. 영구 삭제하지 않습니다.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                HStack {
                    Button("삭제", systemImage: "trash") { confirmingTrash = true }
                        .disabled(selected.isEmpty || !model.canManageRecords)
                    Button("합치기", systemImage: "square.stack.3d.up") {
                        let sources = model.sessions.filter { selected.contains($0.id) }.sorted {
                            ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString)
                        }
                        mergeRequest = MergeSelection(sources: sources)
                    }.disabled(selected.count < 2 || !model.canManageRecords)
                }
            }
        }.padding(.horizontal, 4)
    }

    private func refreshIndex() {
        sections = RecordLibraryIndex.sections(showingTrash ? model.trashedSessions : model.sessions, query: query)
        selected.formIntersection(Set(visible.map(\.id)))
    }
    private func dayLabel(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "오늘" }
        if Calendar.current.isDateInYesterday(day) { return "어제" }
        return day.formatted(.dateTime.month(.wide).day())
    }
    private func stateLabel(_ state: CaptureState) -> String {
        switch state {
        case .recording: model.ready ? "녹음 중" : "복구 확인 중"
        case .paused: model.ready ? "일시정지" : "복구 확인 중"
        case .interrupted: "중단됨"
        case .ended: "종료"
        }
    }
}

@MainActor private struct MergeRecordsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var sources: [Session]
    @State private var title = "합친 기록"
    var merge: @MainActor ([UUID], String) -> Void
    private var sameClassification: Bool {
        guard let first = sources.first else { return false }
        return sources.allSatisfy { $0.companyID == first.companyID && $0.projectID == first.projectID }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("기록 합치기").font(.title2.bold())
            Text("아래 순서대로 음원과 전사를 이어 새 기록을 만듭니다. 원본은 유지됩니다.")
                .foregroundStyle(.secondary)
            TextField("새 기록 제목", text: $title).textFieldStyle(.roundedBorder)
            List(Array(sources.enumerated()), id: \.element.id) { index, session in
                HStack {
                    Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.title)
                        Text(session.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { sources.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }
                        .help("위로 이동").disabled(index == 0)
                    Button { sources.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down") }
                        .help("아래로 이동").disabled(index == sources.count - 1)
                }.padding(.vertical, 4)
            }.frame(height: 230)
            if !sameClassification {
                Label("업체·프로젝트 분류가 같은 기록끼리 합칠 수 있습니다.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Text("음원 사본을 만들기 때문에 저장 공간을 추가로 사용합니다.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("새 기록 만들기") { merge(sources.map(\.id), title.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(sources.count < 2 || !sameClassification || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 510)
    }
}

struct RecordRenameRequest: Identifiable {
    let session: Session
    var id: UUID { session.id }
}

/// Keep edits local until the user saves; a failed save leaves the sheet open.
@MainActor struct RenameRecordSheet: View {
    @ObservedObject var model: CaptureSessionController
    let session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var saving = false
    @State private var failure: String?
    @FocusState private var titleFocused: Bool

    init(model: CaptureSessionController, session: Session) {
        self.model = model
        self.session = session
        _title = State(initialValue: session.title)
    }
    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("이름 변경").font(.title2.bold())
            Text("기록 이름").font(.callout)
            TextField("기록 이름", text: $title)
                .textFieldStyle(.roundedBorder).focused($titleFocused)
                .accessibilityIdentifier("rename-record-title")
                .disabled(saving)
            if trimmedTitle.isEmpty {
                Text("이름을 입력해 주세요.").font(.caption).foregroundStyle(.secondary)
            }
            if let failure { Text(failure).foregroundStyle(.orange).textSelection(.enabled) }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("저장") {
                    saving = true
                    failure = nil
                    Task {
                        if await model.renameRecord(session.id, title: trimmedTitle) { dismiss() }
                        else { failure = model.errorMessage ?? "지금은 이름을 변경할 수 없습니다. 녹음 상태를 확인해 주세요." }
                        saving = false
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(saving || !model.canManageRecords || trimmedTitle.isEmpty || trimmedTitle == session.title)
            }
        }.padding(24).frame(width: 420)
            .interactiveDismissDisabled(saving)
            .onAppear { titleFocused = true }
    }
}
