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
        chooseMarkdownExportDestination(title: "전사록 내보내기",
                                        message: "전체 전사와 시간 표시를 Markdown(.md) 파일로 저장합니다.",
                                        suggestedName: model.title) { destination in
            Task { @MainActor in _ = await model.exportTranscript(sessionID: id, to: destination) }
        }
    }
}

@MainActor func chooseMarkdownExportDestination(title: String, message: String, suggestedName: String,
                                                onSave: @escaping @MainActor (URL) -> Void) {
    let panel = NSSavePanel()
    panel.title = title
    panel.message = message
    panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    let name = suggestedName.components(separatedBy: CharacterSet(charactersIn: "/:\n\r")).joined(separator: "_")
    panel.nameFieldStringValue = "\(name.isEmpty ? "전사록" : name).md"
    let completion: (NSApplication.ModalResponse) -> Void = { response in
        guard response == .OK, let destination = panel.url else { return }
        onSave(destination)
    }
    if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
    else { panel.begin(completionHandler: completion) }
}
