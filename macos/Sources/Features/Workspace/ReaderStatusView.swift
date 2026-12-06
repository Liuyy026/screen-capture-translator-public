import SwiftUI
import AppKit

private typealias StatusState<Value> = SwiftUI.State<Value>

/// Floating, dismissible notice strip pinned to the bottom edge of the canvas so
/// errors and Chinese-overlay hints never push the bottom bar into multiple rows.
struct ReaderCanvasNoticeBar: View {
    @ObservedObject var reader: Reader
    @ObservedObject var workspace: ReaderWorkspaceState
    @Binding var frameFitWarning: String?
    @StatusState private var dismissedError: String?
    @StatusState private var dismissedNotice: String?

    private var activeError: String? {
        guard let error = reader.error ?? reader.enhancementWarning, !error.isEmpty else { return nil }
        return error == dismissedError ? nil : error
    }

    private var layoutNotice: String? {
        guard reader.cropSession == nil, reader.displayMode == 2, reader.page != nil else { return nil }
        if let error = reader.readingLayoutError { return error }
        if reader.readingRegions == nil { return "正在整理中文排版…" }
        var notes: [String] = []
        if reader.unreadableOverlayCount > 0 { notes.append("\(reader.unreadableOverlayCount) 处译文暂未回填") }
        let review = Set((reader.page?.blocks ?? []).filter(\.needsOCRReview).map(\.id))
        if !review.isEmpty { notes.append("\(review.count) 处待核对") }
        let pending = Set((reader.page?.blocks ?? []).filter { !$0.keepsOriginal && $0.source_translation_pending == true }.map(\.id))
        if !pending.isEmpty { notes.append("\(pending.count) 处待重译") }
        let markers = reader.readingPreserved.keys.filter { !review.contains($0) && !pending.contains($0) }.count
        if markers > 0 { notes.append("\(markers) 处保留原图") }
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }

    private var layoutNoticeDetail: String? {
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

    private var visibleNotice: String? {
        guard let notice = layoutNotice, notice != dismissedNotice else { return nil }
        return notice
    }

    var body: some View {
        VStack(spacing: 6) {
            if let error = frameFitWarning ?? activeError {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ReaderPalette.warningText)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(ReaderPalette.warningText)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .help(error)
                    Button {
                        if frameFitWarning != nil { frameFitWarning = nil }
                        else { dismissedError = error }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ReaderPalette.warningText.opacity(0.8))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("收起提示")
                    .accessibilityLabel("收起错误提示")
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(ReaderPalette.warningSurface.opacity(0.96), in: Capsule())
                .overlay(Capsule().strokeBorder(ReaderPalette.warningBorder, lineWidth: 1))
                .shadow(color: .black.opacity(0.10), radius: 8, x: 0, y: 3)
                .accessibilityIdentifier("reader-error")
            }
            if let notice = visibleNotice {
                HStack(spacing: 8) {
                    Circle()
                        .fill(ReaderPalette.statusIdle)
                        .frame(width: 6, height: 6)
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(ReaderPalette.text)
                        .lineLimit(1)
                        .help(layoutNoticeDetail ?? notice)
                    if reader.selected != nil && reader.cropSession == nil {
                        Button("查看诊断 ›") { workspace.showsDiagnostics = true }
                            .buttonStyle(.link)
                            .font(.caption.weight(.medium))
                    }
                    Button { dismissedNotice = notice } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ReaderPalette.secondary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("收起提示")
                    .accessibilityLabel("收起排版提示")
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(ReaderPalette.bar.opacity(0.96), in: Capsule())
                .overlay(Capsule().strokeBorder(ReaderPalette.separator, lineWidth: 1))
                .shadow(color: .black.opacity(0.10), radius: 8, x: 0, y: 3)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .onChange(of: reader.selected) { _, _ in dismissedNotice = nil }
        .onChange(of: reader.error) { _, value in
            if value != dismissedError { dismissedError = nil }
        }
        .onChange(of: reader.enhancementWarning) { _, value in
            if value != dismissedError { dismissedError = nil }
        }
    }
}

/// Compact status, export-link, and page-diagnostics cluster embedded inside the
/// single-row bottom bar.
struct ReaderStatusCluster: View {
    @ObservedObject var reader: Reader
    @ObservedObject var workspace: ReaderWorkspaceState
    let showDialogue: (String) -> Void
    let openExportTarget: (ExportReviewTarget) -> Void

    private var diagnosticsEnabled: Bool {
        reader.selected != nil && reader.cropSession == nil
    }

    private var statusHelp: String {
        let connection = reader.connection.name + (reader.engineReady ? " 已连接" : " 未连接")
        if reader.message.isEmpty { return connection }
        return "\(reader.message)\n\(connection)"
    }

    var body: some View {
        HStack(spacing: 8) {
            if let export = reader.lastChapterExport {
                if !reader.lastChapterExportOmissions.isEmpty {
                    Button("未回填详情") { workspace.showsExportOmissions.toggle() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                        .accessibilityIdentifier("export-omissions-details")
                        .popover(isPresented: $workspace.showsExportOmissions, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("导出未回填详情").font(.headline)
                                Text(export.lastPathComponent).font(.caption).foregroundStyle(ReaderPalette.secondary)
                                ExportOmissionsView(omissions: reader.lastChapterExportOmissions,
                                    jump: reader.canReviewLastExport ? { number, omission in
                                        guard let target = reader.lastExportTarget(page: number, omission: omission) else { return }
                                        workspace.showsExportOmissions = false
                                        openExportTarget(target)
                                    } : nil)
                            }.padding(16).frame(width: 410, height: 285)
                            .background(ReaderPalette.bar).foregroundStyle(ReaderPalette.text)
                        }
                }
                Button { NSWorkspace.shared.activateFileViewerSelecting([export]) } label: {
                    Label("在访达显示", systemImage: "folder")
                        .font(.system(size: 11))
                }
                .buttonStyle(.link)
                .help("在访达显示：" + export.path)
            }

            Button { workspace.showsDiagnostics.toggle() } label: {
                HStack(spacing: 6) {
                    if reader.busy || reader.loadingPage {
                        ProgressView().controlSize(.mini)
                        Text(reader.message)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 180, alignment: .leading)
                        if reader.busy && reader.queueTotal > 1 {
                            Text("\(reader.queueDone)/\(reader.queueTotal)").monospacedDigit()
                        }
                    } else {
                        Circle()
                            .fill(reader.engineReady ? ReaderPalette.statusReady : ReaderPalette.statusIdle)
                            .frame(width: 6, height: 6)
                        Text(reader.connection.name)
                            .foregroundStyle(ReaderPalette.text)
                        if let blocks = reader.page?.blocks.count {
                            Text("· \(blocks) 处")
                                .monospacedDigit()
                                .foregroundStyle(ReaderPalette.secondary)
                        } else if !reader.engineReady {
                            Text("未连接")
                                .foregroundStyle(ReaderPalette.secondary)
                        }
                        if diagnosticsEnabled {
                            Text("诊断")
                                .foregroundStyle(ReaderPalette.accent)
                                .fontWeight(.medium)
                        }
                    }
                }
                .font(.system(size: 11))
                .padding(.horizontal, 10)
                .frame(minHeight: 26)
                .background(workspace.showsDiagnostics ? ReaderPalette.selection : ReaderPalette.control,
                            in: Capsule())
                .overlay(Capsule().strokeBorder(ReaderPalette.separator, lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .disabled(!diagnosticsEnabled)
            .help(statusHelp)
            .accessibilityLabel("本页诊断")
            .accessibilityIdentifier("page-diagnostics")
            .popover(isPresented: $workspace.showsDiagnostics, arrowEdge: .bottom) {
                ReaderDiagnosticsView(reader: reader) { id in
                    workspace.showsDiagnostics = false
                    showDialogue(id)
                }
            }
        }
        .onChange(of: reader.lastChapterExport) { _, _ in workspace.showsExportOmissions = false }
    }
}
