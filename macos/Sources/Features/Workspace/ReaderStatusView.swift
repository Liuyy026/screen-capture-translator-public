import SwiftUI
import AppKit

private typealias ViewState<Value> = SwiftUI.State<Value>

struct ReaderStatusView: View {
    @ObservedObject var reader: Reader
    let showDialogue: (String) -> Void
    let openExportTarget: (ExportReviewTarget) -> Void
    @ViewState private var showsDiagnostics = false
    @ViewState private var showsExportOmissions = false

    private var layoutNotice: String? {
        guard reader.cropSession == nil, reader.displayMode == 2, reader.page != nil else { return nil }
        if let error = reader.readingLayoutError { return error }
        if reader.readingRegions == nil { return "正在整理中文排版…" }
        var notes: [String] = []
        if reader.unreadableOverlayCount > 0 { notes.append("\(reader.unreadableOverlayCount) 处译文暂未覆盖到图片，可在对白栏阅读。") }
        let review = Set((reader.page?.blocks ?? []).filter(\.needsOCRReview).map(\.id))
        if !review.isEmpty { notes.append("\(review.count) 处疑似非文字已暂停处理，可在「本页诊断」核对。") }
        let pending = Set((reader.page?.blocks ?? []).filter { !$0.keepsOriginal && $0.source_translation_pending == true }.map(\.id))
        if !pending.isEmpty { notes.append("\(pending.count) 处已补充日文，等待核对或重新翻译。") }
        let markers = reader.readingPreserved.keys.filter { !review.contains($0) && !pending.contains($0) }.count
        if markers > 0 { notes.append("\(markers) 处已保留原图，可在对白栏查看原因。") }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().overlay(ReaderPalette.separator)
            if let error = reader.error ?? reader.enhancementWarning {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).textSelection(.enabled).lineLimit(3).help(error)
                }.font(.caption).padding(.horizontal, 12).padding(.top, 8)
                    .accessibilityIdentifier("reader-error")
            }
            if let notice = layoutNotice {
                Text(notice).font(.caption).foregroundStyle(ReaderPalette.secondary)
                    .padding(.horizontal, 12).padding(.top, 6).lineLimit(2).help(notice)
            }
            HStack(spacing: 8) {
                if reader.busy || reader.loadingPage { ProgressView().controlSize(.mini) }
                Text(reader.message).lineLimit(2).help(reader.message)
                if reader.busy && reader.queueTotal > 1 { Text("\(reader.queueDone) / \(reader.queueTotal)").monospacedDigit() }
                if let export = reader.lastChapterExport {
                    if !reader.lastChapterExportOmissions.isEmpty {
                        Button("导出未回填详情") { showsExportOmissions.toggle() }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("export-omissions-details")
                            .popover(isPresented: $showsExportOmissions, arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("导出未回填详情").font(.headline)
                                    Text(export.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                                    ExportOmissionsView(omissions: reader.lastChapterExportOmissions,
                                        jump: reader.canReviewLastExport ? { number, omission in
                                            guard let target = reader.lastExportTarget(page: number, omission: omission) else { return }
                                            showsExportOmissions = false
                                            openExportTarget(target)
                                        } : nil)
                                }.padding(16).frame(width: 410, height: 285)
                                .background(ReaderPalette.bar).foregroundStyle(ReaderPalette.text)
                            }
                    }
                    Button("在访达显示") { NSWorkspace.shared.activateFileViewerSelecting([export]) }
                        .buttonStyle(.link).help(export.path)
                }
                Spacer(minLength: 8)
                Button("本页诊断") { showsDiagnostics.toggle() }
                    .buttonStyle(.link).disabled(reader.selected == nil || reader.cropSession != nil)
                    .accessibilityIdentifier("page-diagnostics")
                    .popover(isPresented: $showsDiagnostics, arrowEdge: .bottom) {
                        ReaderDiagnosticsView(reader: reader) { id in
                            showsDiagnostics = false
                            showDialogue(id)
                        }
                    }
                Image(systemName: reader.engineReady ? "checkmark.circle" : "exclamationmark.circle")
                Text(reader.connection.name + (reader.engineReady ? " 已连接" : " 未连接"))
            }.font(.system(size: 11)).foregroundStyle(ReaderPalette.secondary)
                .padding(.horizontal, 12).padding(.vertical, 7)
        }.background(ReaderPalette.bar)
            .onChange(of: reader.lastChapterExport) { _, _ in showsExportOmissions = false }
    }
}
