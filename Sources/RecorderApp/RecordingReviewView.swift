import AppKit
import SwiftUI
import RecorderCapture
import RecorderCore

@MainActor struct RecordingReviewView: View {
    @ObservedObject var model: CaptureSessionController
    @ObservedObject var playback: RecordingPlaybackController
    @State private var showingBookmarks = false
    @State private var showingInfo = false
    @State private var confirmingCompression = false
    @State private var searchRequest: UInt64 = 0
    @State private var copyRequest: UInt64 = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 22) {
                sectionTab("전사", selected: !showingBookmarks) { showingBookmarks = false }
                sectionTab("중요 지점 \(model.bookmarks.count)", selected: showingBookmarks) {
                    showingBookmarks = true; searchRequest = 0; copyRequest = 0
                }
                Spacer()
                Button {
                    showingBookmarks = false
                    searchRequest &+= 1
                } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).help("전사 본문 찾기 · ⌘F")
                    .accessibilityLabel("전사 본문 찾기")
                    .keyboardShortcut("f", modifiers: .command)
                Menu {
                    Button("부분 복사", systemImage: "doc.on.doc") {
                        showingBookmarks = false
                        copyRequest &+= 1
                    }.disabled(model.segments.isEmpty)
                    if model.selectedSnapshot != nil {
                        Toggle("기록 정보", isOn: $showingInfo)
                    }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("전사 도구")
            }
            .font(.system(size: 14)).padding(.horizontal, 4)
            Divider()
            if let snapshot = model.selectedSnapshot, snapshot.gaps.contains(where: { $0.kind != "pause" }) {
                Button { showingInfo.toggle() } label: {
                    Label("확인이 필요한 음원 구간이 있습니다", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }.buttonStyle(.plain).padding(.vertical, 8)
            }
            if showingInfo, let snapshot = model.selectedSnapshot {
                recordInfo(snapshot).padding(.vertical, 10)
                Divider()
            }
            if showingBookmarks {
                BookmarkListView(model: model, playback: playback)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 18)
            } else {
                TranscriptPresentation(segments: model.segments, revision: model.segmentsRevision,
                    playback: playback, canUsePlayback: model.canUsePlayback,
                    isLiveTranscript: model.captureState == .recording,
                    timeContext: model.timeContext, timeline: model.elapsedTimeline,
                    searchRequest: searchRequest, copyRequest: copyRequest)
                    .equatable()
                    .id(model.selectedSessionID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            if model.selectedSnapshot != nil, model.captureState != .recording {
                Divider()
                HStack(alignment: .top, spacing: 16) {
                    PlaybackControls(playback: playback, enabled: model.canUsePlayback, timeline: model.elapsedTimeline)
                    if model.compressingAudio {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("음원 용량 줄이는 중…")
                        }.font(.caption).foregroundStyle(.secondary).fixedSize()
                    } else if model.hasCompressibleAudio {
                        Button("음원 용량 줄이기", systemImage: "arrow.down.right.and.arrow.up.left") {
                            confirmingCompression = true
                        }
                        .font(.caption).buttonStyle(.borderless).fixedSize()
                        .accessibilityIdentifier("compress-recording-audio")
                        .disabled(!model.canCompressAudio)
                    }
                }.padding(.top, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .alert("음원 용량을 줄일까요?", isPresented: $confirmingCompression, presenting: model.selectedSessionID) { id in
            Button("취소", role: .cancel) {}
            Button("음원 용량 줄이기", role: .destructive) {
                Task { await model.compressAudio(sessionID: id) }
            }
        } message: { _ in
            Text("음원을 Opus로 손실 압축합니다. 변환된 파일이 WAV 원본을 대체하며 원래 음질로 되돌릴 수 없습니다.")
        }
        .onChange(of: model.selectedSessionID) { _, _ in
            showingBookmarks = false; showingInfo = false
            confirmingCompression = false
            searchRequest = 0; copyRequest = 0
        }
    }

    private func sectionTab(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(selected ? Color.primary : .secondary)
                .padding(.vertical, 14)
                .overlay(alignment: .bottom) {
                    if selected { Capsule().fill(RecorderStyle.accent).frame(height: 3) }
                }
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func recordInfo(_ snapshot: Snapshot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let sources = snapshot.session.sourceSessionIDs {
                    Label("원본 \(sources.count)개를 이어 만든 기록", systemImage: "square.stack.3d.up")
                }
                if snapshot.gaps.isEmpty { Text("확인된 누락·중단 구간이 없습니다.") }
                ForEach(snapshot.gaps, id: \.id) { gap in
                    HStack(alignment: .top) {
                        Label(gap.kind == "pause" ? "일시정지" : gap.kind == "interruption" ? "수집 중단" : "음원 누락",
                              systemImage: gap.kind == "pause" ? "pause.circle" : "exclamationmark.triangle")
                        Spacer()
                        Text(gapLabel(gap)).monospacedDigit()
                    }.foregroundStyle(gap.kind == "pause" ? Color.secondary : .orange)
                }
            }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxHeight: 110)
    }

    private func gapLabel(_ gap: Gap) -> String {
        let start = CaptureSessionController.time(model.displayedPositionMS(gap.startMS))
        if gap.kind == "pause", gap.certainty == "known" {
            return "\(start) · 대기 \(gap.endMS.map { CaptureSessionController.time(max(0, $0 - gap.startMS)) } ?? "중")"
        }
        let end = gap.endMS.map { CaptureSessionController.time(model.displayedPositionMS($0)) } ?? "계속"
        return "\(start) – \(end)"
    }
}

/// Meter ticks cross this boundary using a generation comparison, never all words.
/// Playback, search and copy state update within the transcript independently.
struct TranscriptPresentation: View, Equatable {
    let segments: [TranscriptSegment]
    let revision: UInt64
    let playback: RecordingPlaybackController
    let canUsePlayback: Bool
    let isLiveTranscript: Bool
    let timeContext: RecordingTimeContext?
    let timeline: ElapsedTimeline?
    var searchRequest: UInt64 = 0
    var copyRequest: UInt64 = 0

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.playback === rhs.playback
            && lhs.canUsePlayback == rhs.canUsePlayback && lhs.isLiveTranscript == rhs.isLiveTranscript
            && lhs.timeContext == rhs.timeContext && lhs.timeline == rhs.timeline
            && lhs.searchRequest == rhs.searchRequest && lhs.copyRequest == rhs.copyRequest
    }

    var body: some View {
        TranscriptPanel(segments: segments, playback: playback, canUsePlayback: canUsePlayback,
            isLiveTranscript: isLiveTranscript,
            absoluteTimeLabel: { timeContext?.label(atMS: $0) },
            elapsedPosition: { timeline?.elapsedMS(atSessionMS: $0) ?? max(0, $0) },
            revision: revision, fillsAvailableHeight: true, showsTitle: false,
            searchRequest: searchRequest, copyRequest: copyRequest)
    }
}

/// Cache search results only when the query or transcript revision changes. Searching
/// never mutates the source transcript, its times, or the frozen copy document.
@MainActor final class TranscriptSearchResults: ObservableObject {
    @Published private(set) var matches: [TranscriptSegment] = []
    private var lastQuery: String?
    private var lastRevision: UInt64?
    private(set) var refreshCount = 0

    func refresh(segments: [TranscriptSegment], query: String, revision: UInt64?) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let revision, revision == lastRevision, term == lastQuery { return }
        lastQuery = term; lastRevision = revision
        refreshCount += 1
        matches = term.isEmpty ? [] : segments.filter {
            $0.state != .retracted && $0.text.localizedStandardContains(term)
        }
    }
}

/// User scrolling suspends following; content growth and programmatic scrolling do not.
@MainActor final class TranscriptFollowState: ObservableObject {
    @Published var followsLatest = true
    private var userScrolling = false

    func scrollChanged(to phase: ScrollPhase, atBottom: Bool) {
        switch phase {
        case .tracking, .interacting:
            userScrolling = true
            followsLatest = false
        case .idle where userScrolling:
            userScrolling = false
            followsLatest = atBottom
        default: break
        }
    }
}

@MainActor struct TranscriptPanel: View {
    let segments: [TranscriptSegment]
    @ObservedObject var playback: RecordingPlaybackController
    let canUsePlayback: Bool
    var isLiveTranscript = true
    var absoluteTimeLabel: (Int64) -> String? = { _ in nil }
    var elapsedPosition: (Int64) -> Int64 = { $0 }
    var revision: UInt64? = nil
    // Standalone panels retain the bounded size used by copy/scroll regression tests.
    var fillsAvailableHeight = false
    var showsTitle = true
    var searchRequest: UInt64 = 0
    var copyRequest: UInt64 = 0
    @StateObject var follow = TranscriptFollowState()
    @StateObject var copySession = TranscriptCopySession()
    @StateObject private var search = TranscriptSearchResults()
    @State private var showingSearch = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var scrollPosition = ScrollPosition()

    private struct Update: Equatable {
        let revision: UInt64?
        let segments: [TranscriptSegment]
        let following: Bool
        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.following == rhs.following else { return false }
            if let left = lhs.revision, let right = rhs.revision { return left == right }
            return lhs.revision == rhs.revision && lhs.segments == rhs.segments
        }
    }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var visibleSegments: [TranscriptSegment] { searching ? search.matches : segments }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsTitle || copySession.isActive { panelToolbar.padding(.vertical, 10) }
            if showingSearch && !copySession.isActive { searchBar.padding(.vertical, 10) }
            if copySession.isActive {
                TranscriptCopyPane(session: copySession)
            } else {
                transcriptScroll
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .top)
        .onAppear {
            follow.followsLatest = isLiveTranscript
            refreshSearch()
            if searchRequest > 0 { openSearch() }
            if copyRequest > 0 { beginCopy() }
        }
        .onChange(of: isLiveTranscript) { _, live in follow.followsLatest = live && !searching }
        .onChange(of: searchRequest) { _, request in if request > 0 { openSearch() } }
        .onChange(of: copyRequest) { _, request in if request > 0 { beginCopy() } }
        .onChange(of: query) { _, _ in
            refreshSearch()
            if searching { follow.followsLatest = false }
            scrollPosition.scrollTo(edge: .top)
        }
    }

    private var panelToolbar: some View {
        HStack {
            if showsTitle { Text("전체 전사").font(.headline) }
            Spacer()
            if copySession.isActive {
                Button("복사 닫기", systemImage: "xmark") { copySession.end() }
                    .buttonStyle(.borderless)
            } else {
                Button { openSearch() } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).accessibilityLabel("전사 본문 찾기")
                Button("부분 복사", systemImage: "doc.on.doc", action: beginCopy)
                    .buttonStyle(.borderless).disabled(segments.isEmpty)
            }
        }.font(.caption)
    }

    private var searchBar: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("전사 본문 찾기", text: $query)
                .textFieldStyle(.plain).focused($searchFocused)
                .accessibilityIdentifier("transcript-search-field")
                .onExitCommand { closeSearch() }
            if searching { Text("\(search.matches.count)개 구간").font(.caption).foregroundStyle(.secondary) }
            Button(action: closeSearch) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel("본문 찾기 닫기")
        }.padding(10).background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
    }

    private var transcriptScroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if visibleSegments.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(searching ? "일치하는 문장이 없습니다." : "전사문이 여기에 표시됩니다.")
                            .font(.system(size: 16, weight: .medium))
                        Text(searching ? "다른 단어나 짧은 구절로 찾아보세요." : "녹음을 시작하거나 저장된 기록을 선택하세요.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(.vertical, 36).padding(.horizontal, 12)
                }
                ForEach(visibleSegments, id: \.id) { segment in transcriptRow(segment) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 22).padding(.bottom, 54)
        }
        .scrollPosition($scrollPosition)
        .onScrollPhaseChange { _, phase, context in
            guard !searching else { return }
            let atBottom = context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - 24
            follow.scrollChanged(to: phase, atBottom: atBottom)
        }
        .task(id: Update(revision: revision, segments: segments, following: follow.followsLatest)) {
            refreshSearch()
            guard follow.followsLatest, !searching else { return }
            await Task.yield()
            guard !Task.isCancelled, follow.followsLatest, !searching else { return }
            scrollPosition.scrollTo(edge: .bottom)
        }
        .frame(height: fillsAvailableHeight ? nil : 300)
        .frame(maxHeight: fillsAvailableHeight ? .infinity : nil)
        .overlay(alignment: .bottomTrailing) {
            if !segments.isEmpty && !searching {
                Button {
                    follow.followsLatest = true
                    scrollPosition.scrollTo(edge: .bottom)
                } label: {
                    Label(isLiveTranscript ? "최신으로" : "맨 아래로", systemImage: "arrow.down")
                        .font(.caption).padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                }.buttonStyle(.plain).padding(.trailing, 10).padding(.bottom, 10)
                    .help(isLiveTranscript ? "최신 전사로 이동하고 자동으로 따라갑니다." : "전사의 마지막 부분으로 이동합니다.")
            }
        }
        .accessibilityIdentifier("full-transcript-scroll")
    }

    private func transcriptRow(_ segment: TranscriptSegment) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 22) {
            Button {
                guard canUsePlayback else { return }
                playback.seekAndPlay(toMS: segment.startMS)
            } label: {
                Text(CaptureSessionController.time(elapsedPosition(segment.startMS)))
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
            }.buttonStyle(RecorderReadableButtonStyle()).frame(width: 76, alignment: .leading)
                .help("이 문장의 시점부터 재생")
                .disabled(!canUsePlayback || !playback.canPlay)
            Text(segment.text).font(.system(size: 15)).lineSpacing(6)
                .textSelection(.enabled)
                .foregroundStyle(segment.state == .partial ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 16)
        .background(highlighted(segment) ? Color.accentColor.opacity(0.075) : .clear,
                    in: RoundedRectangle(cornerRadius: 9))
        .contextMenu {
            Button("문장 복사", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(segment.text, forType: .string)
            }
            Button("이 구간 재생", systemImage: "play") { playback.seekAndPlay(toMS: segment.startMS) }
                .disabled(!canUsePlayback || !playback.canPlay)
            Divider()
            Text(segment.state == .partial ? "임시 인식 결과" : "확정된 구간")
            Text("수정 \(segment.revision) · 화자 미확인")
            if let absolute = absoluteTimeLabel(segment.startMS) { Text(absolute) }
        }
    }
    private func highlighted(_ segment: TranscriptSegment) -> Bool {
        playback.isPlaying && playback.positionMS >= segment.startMS && playback.positionMS < segment.endMS
    }
    private func refreshSearch() { search.refresh(segments: segments, query: query, revision: revision) }
    private func openSearch() {
        copySession.end(); showingSearch = true; searchFocused = true
    }
    private func closeSearch() { query = ""; showingSearch = false; searchFocused = false }
    private func beginCopy() {
        follow.followsLatest = false
        copySession.begin(segments: segments, absoluteTimeLabel: absoluteTimeLabel, elapsedPosition: elapsedPosition)
    }
}

@MainActor private struct PlaybackControls: View {
    @ObservedObject var playback: RecordingPlaybackController
    let enabled: Bool
    let timeline: ElapsedTimeline?
    private var displayPosition: Int64 { timeline?.elapsedMS(atSessionMS: playback.positionMS) ?? playback.positionMS }
    private var displayDuration: Int64 { timeline?.elapsedMS(atSessionMS: playback.durationMS) ?? playback.durationMS }
    private func rawPosition(_ displayed: Int64) -> Int64 { timeline?.sessionMS(atElapsedMS: displayed) ?? displayed }
    @State private var scrubbing = false
    @State private var scrubPosition: Double = 0
    @State private var resumeAfterScrub = false
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                Button { playback.seek(toMS: rawPosition(max(0, displayPosition - 10_000))) } label: {
                    Image(systemName: "gobackward.10")
                }.help("10초 뒤로").accessibilityLabel("10초 뒤로")
                Button {
                    if playback.isPlaying { playback.pause() } else { playback.play() }
                } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 17))
                }.help(playback.isPlaying ? "재생 일시정지" : "저장 음원 재생")
                    .accessibilityLabel(playback.isPlaying ? "재생 일시정지" : "재생")
                Button { playback.seek(toMS: rawPosition(min(displayDuration, displayPosition > Int64.max - 10_000 ? Int64.max : displayPosition + 10_000))) } label: {
                    Image(systemName: "goforward.10")
                }.help("10초 앞으로").accessibilityLabel("10초 앞으로")
                Text(CaptureSessionController.time(scrubbing ? Int64(scrubPosition) : displayPosition))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { scrubbing ? scrubPosition : Double(displayPosition) },
                    set: { scrubPosition = $0 }
                ), in: 0...Double(max(1, displayDuration)), onEditingChanged: { editing in
                    guard enabled else { return }
                    if editing {
                        scrubPosition = Double(displayPosition); resumeAfterScrub = playback.isPlaying
                        scrubbing = true; playback.pause()
                    } else {
                        scrubbing = false; playback.seek(toMS: rawPosition(Int64(scrubPosition)))
                        if resumeAfterScrub && playback.positionMS < playback.durationMS { playback.play() }
                    }
                }).accessibilityLabel("재생 위치")
                Text(CaptureSessionController.time(displayDuration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain).disabled(!enabled || !playback.canPlay)
            if let notice = playback.skipNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if let error = playback.errorMessage { Text(error).font(.caption).foregroundStyle(.orange) }
        }
        .onChange(of: enabled) { _, allowed in if !allowed { scrubbing = false; resumeAfterScrub = false } }
    }
}
