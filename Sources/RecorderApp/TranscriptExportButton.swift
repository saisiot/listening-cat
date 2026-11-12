import AppKit
import SwiftUI
import UniformTypeIdentifiers
import RecorderCapture

@MainActor struct TranscriptExportButton: View {
    @ObservedObject var model: CaptureSessionController

    var body: some View {
        Button("내보내기", systemImage: "square.and.arrow.up") { chooseDestination() }
            .disabled(!model.canExportTranscript)
            .help("선택한 기록의 전체 전사록을 Markdown(.md) 파일로 저장합니다.")
            .accessibilityLabel("전사록 내보내기")
            .accessibilityIdentifier("export-transcript")
    }

    private func chooseDestination() {
        guard model.canExportTranscript, let id = model.selectedSessionID else { return }
        let panel = NSSavePanel()
        panel.title = "전사록 내보내기"
        panel.message = "전체 전사와 시간 표시를 Markdown(.md) 파일로 저장합니다."
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let title = model.title.components(separatedBy: CharacterSet(charactersIn: "/:\n\r")).joined(separator: "_")
        panel.nameFieldStringValue = "\(title.isEmpty ? "전사록" : title).md"
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destination = panel.url else { return }
            Task { @MainActor in _ = await model.exportTranscript(sessionID: id, to: destination) }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }
}
