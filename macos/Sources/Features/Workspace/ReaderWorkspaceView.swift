import SwiftUI
import AppKit

private typealias ViewState<Value> = SwiftUI.State<Value>

@MainActor struct ContentView: View {
    @ObservedObject var reader: Reader
    let startsServices: Bool
    @StateObject private var workspace: ReaderWorkspaceState
    @StateObject private var imagePan = ImagePanController()
    @AppStorage("reader.inspectorWidth") private var preferredInspectorWidth = 356.0
    @ViewState private var inspectorDrag: InspectorDrag?
    @ViewState private var showsChapterTypography = false
    @ViewState private var showsChapterReview = false
    @ViewState private var showsWorkGlossary = false
    @ViewState private var pendingExportTarget: ExportReviewTarget?
    @ViewState private var reviewTarget: ExportReviewTarget?
    @ViewState private var frameFitWarning: String?
    @ViewState private var cropZoom: ReaderCropZoom?
    @ViewState private var pageCachePrompt: PageCachePrompt?
    @ViewState private var inspectingChapterCache = false
    @ViewState private var chapterCacheRelease: ChapterCacheRelease?

    private struct ChapterCacheRelease: Identifiable {
        let id = UUID()
        let target: Reader.ChapterCacheTarget
        let report: NativeChapterCacheReport
    }

    private struct InspectorDrag {
        let initialWidth: CGFloat
        var translation: CGFloat = 0
    }

    private enum PageCachePrompt {
        case unsavedDrafts
        case unsavedChapterDrafts
        case unsavedReviewDraft
        case confirm(Reader.PageCacheChange)
        case confirmChapter(Reader.ChapterCacheRefresh)

        var title: String {
            switch self {
            case .unsavedDrafts, .unsavedReviewDraft, .unsavedChapterDrafts: "先处理未保存的修改"
            case .confirm(let change): change.kind == .refresh ? "重新识别本页？" : "恢复上一版缓存？"
            case .confirmChapter: "重新识别整章？"
            }
        }

        var detail: String {
            switch self {
            case .unsavedDrafts:
                return "当前页有未保存的对白修改。请先保存或撤销，再操作缓存。"
            case .unsavedChapterDrafts:
                return "本章有未保存的对白修改。请先保存或撤销这些修改，再释放识别缓存。"
            case .unsavedReviewDraft:
                return "进入整章校对会跳到有疑点的对白。请先在对白栏保存或撤销当前页的草稿。"
            case .confirmChapter(let refresh):
                return "检查「\(refresh.folder)」的 \(refresh.pages.count) 页，重新识别已有\(refresh.modeName)缓存的页面。原文与位置都对应的框沿用译文。新增、拆分、合并或原文变化的框会列入「整章校对」。没有可用缓存或有未保存修改的页面会跳过。相同图片共用结果，旧版可逐页恢复。"
            case .confirm(let change):
                let file = "「\(change.image.lastPathComponent)」"
                if change.kind == .restore {
                    return "将恢复\(file)在\(change.modeName)模式下的上一版缓存。当前识别结果、译文和已保存的手动修改也会备份。"
                }
                return "将重新识别\(file)中的日文，更新本页的\(change.modeName)缓存。原文与位置都对应的框沿用译文。有变化的框会列入「整章校对」。旧版可以恢复，内容相同的图片副本共用结果。"
            }
        }
    }

    private static let inspectorDividerWidth: CGFloat = 9

    init(reader: Reader, startsServices: Bool = true, workspace: ReaderWorkspaceState? = nil) {
        self.reader = reader
        self.startsServices = startsServices
        _workspace = StateObject(wrappedValue: workspace ?? ReaderWorkspaceState())
    }

    private var working: Bool { reader.busy || reader.preparingImage }
    private var cropping: Bool { reader.cropSession != nil }
    private var pageNumber: String {
        guard let selected = reader.selected, let index = reader.files.firstIndex(of: selected) else { return "0 / 0" }
        return "\(index + 1) / \(reader.files.count)"
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                readerSplit(windowWidth: geometry.size.width)
            }
            Divider().overlay(ReaderPalette.separator)
            bottomBar
        }
        .foregroundStyle(ReaderPalette.text).background(ReaderPalette.bar).tint(ReaderPalette.accent)
        .background { ReaderKeyboardShortcuts(handle: handleShortcut) }
        .navigationTitle(reader.folderName)
        .navigationSubtitle(reader.selected?.lastPathComponent ?? "Koma · 本地漫画翻译")
        .toolbar { readerToolbar }
        .frame(minWidth: 840, minHeight: 660)
        .sheet(isPresented: $reader.showConnectionSettings) { TranslationSettingsView(reader: reader).tint(ReaderPalette.accent) }
        .sheet(isPresented: $workspace.showsExportOptions, onDismiss: {
            guard let target = pendingExportTarget else { return }
            pendingExportTarget = nil
            openExportTarget(target)
        }) {
            ReaderExportOptionsView(reader: reader) { pendingExportTarget = $0 }
        }
        .sheet(isPresented: $showsChapterTypography) { ReaderChapterTypographyEditor(reader: reader) }
        .sheet(item: $chapterCacheRelease) { release in
            ReaderChapterCacheReleaseView(target: release.target, report: release.report) { modes, clearDisplay in
                chapterCacheRelease = nil
                guard workspace.unsavedDraftCaches.isDisjoint(with: release.report.cachePaths) else {
                    pageCachePrompt = .unsavedChapterDrafts
                    return
                }
                reader.clearChapterCache(release.target, inspection: release.report, modes: modes,
                                         clearDisplay: clearDisplay, protectedCaches: workspace.unsavedDraftCaches,
                                         didClearCache: workspace.resetDrafts(in:))
            }
        }
        .sheet(isPresented: $showsWorkGlossary) {
            if let chapter = reader.glossaryChapter {
                ReaderGlossaryView(reader: reader, workspace: workspace, chapter: chapter)
            }
        }
        .sheet(isPresented: $showsChapterReview) {
            ReaderChapterReviewView(reader: reader, workspace: workspace,
                                    initialFocus: reviewTarget.flatMap { target in
                                        target.blockID.map { ChapterReviewItem.ID(image: target.image, blockID: $0) }
                                    }, initialEnhancement: reviewTarget?.enhancement)
        }
        .alert(pageCachePrompt?.title ?? "", isPresented: Binding(
            get: { pageCachePrompt != nil },
            set: { if !$0 { pageCachePrompt = nil } }
        ), presenting: pageCachePrompt) { prompt in
            switch prompt {
            case .unsavedDrafts, .unsavedReviewDraft, .unsavedChapterDrafts:
                Button("好", role: .cancel) {}
            case .confirm(let change):
                Button("取消", role: .cancel) {}
                Button(change.kind == .refresh ? "重新识别" : "恢复", role: .destructive) {
                    guard !workspace.hasUnsavedDrafts(in: change.cache.path) else {
                        reader.error = "当前页有未保存的对白修改。请先保存或撤销，再操作缓存。"
                        return
                    }
                    reader.changePageCache(change) { workspace.resetDrafts(in: change.cache.path) }
                }
            case .confirmChapter(let refresh):
                Button("取消", role: .cancel) {}
                Button("重新识别整章", role: .destructive) {
                    reader.refreshChapterCache(refresh, protectedCaches: workspace.unsavedDraftCaches) {
                        workspace.resetDrafts(in: $0)
                    }
                }
            }
        } message: { prompt in
            Text(prompt.detail)
        }
        .task { if startsServices { reader.startup() } }
        .onReceive(reader.$page) { page in
            guard let page else { return }
            if let cache = reader.editCacheIdentity { workspace.reconcile(cache: cache, page: page) }
        }
        .onChange(of: reader.selected) { _, _ in workspace.showsPages = false }
        .onChange(of: workspace.showsInspector) { _, isShown in
            if !isShown { inspectorDrag = nil }
        }
        .onChange(of: reader.cropSession?.id) { _, _ in
            inspectorDrag = nil
            cropZoom = nil
            workspace.showsPages = false
        }
    }

    private func clampedInspectorWidth(_ width: CGFloat, windowWidth: CGFloat) -> CGFloat {
        let minimum: CGFloat = 250
        // Leave space for the normal reading controls even at the minimum window size.
        let maximum = max(minimum, min(580, windowWidth - 560 - Self.inspectorDividerWidth))
        return min(maximum, max(minimum, width))
    }

    private func readerSplit(windowWidth: CGFloat) -> some View {
        let proposedWidth = inspectorDrag.map { $0.initialWidth - $0.translation } ?? CGFloat(preferredInspectorWidth)
        let width = clampedInspectorWidth(proposedWidth, windowWidth: windowWidth)
        return HStack(spacing: 0) {
            Group {
                if let image = reader.image {
                    ReaderCanvasView(reader: reader, controller: imagePan, image: reader.cropSession?.original ?? image,
                                     showsSelection: workspace.showsInspector, cropZoom: cropZoom,
                                     frameFitWarning: $frameFitWarning, select: selectBlock, setCropZoom: setCropZoom)
                } else {
                    welcome.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ReaderPalette.canvas)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if !cropping {
                    ReaderCanvasNoticeBar(reader: reader, workspace: workspace, frameFitWarning: $frameFitWarning)
                }
            }
            if workspace.showsInspector || cropping {
                Rectangle().fill(inspectorDrag == nil ? ReaderPalette.separator : ReaderPalette.accent)
                    .frame(width: 1)
                    .frame(width: Self.inspectorDividerWidth)
                    .frame(maxHeight: .infinity)
                    .overlay {
                        ReaderInspectorDivider { drag in
                            switch drag {
                            case .began:
                                inspectorDrag = InspectorDrag(initialWidth: width)
                            case .changed(let translation):
                                inspectorDrag?.translation = translation
                            case .ended(let translation):
                                if let inspectorDrag, translation != 0 {
                                    let finalWidth = clampedInspectorWidth(inspectorDrag.initialWidth - translation,
                                                                             windowWidth: windowWidth)
                                    if finalWidth != inspectorDrag.initialWidth {
                                        preferredInspectorWidth = Double(finalWidth)
                                    }
                                }
                                inspectorDrag = nil
                            }
                        }
                    }
                Group {
                    if cropping {
                        ReaderCropReviewView(reader: reader, workspace: workspace)
                    } else {
                        ReaderInspectorView(reader: reader, workspace: workspace)
                    }
                }.frame(width: width)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ToolbarContentBuilder private var readerToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { reader.chooseFolder() } label: { Label("打开文件夹", systemImage: "folder") }
                .disabled(reader.busy || cropping).accessibilityIdentifier("open-folder")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { workspace.showsProcessingSettings.toggle() } label: {
                Label("处理设置", systemImage: "slider.horizontal.3")
            }.disabled(reader.busy || cropping).accessibilityIdentifier("processing-settings")
                .popover(isPresented: $workspace.showsProcessingSettings) {
                    ReaderProcessingSettingsView(reader: reader, openConnection: {
                        workspace.showsProcessingSettings = false
                        reader.showConnectionSettings = true
                    }, enhanceChapter: {
                        workspace.showsProcessingSettings = false
                        reader.enhanceChapter()
                    })
                }
            Button(action: reader.beginCrop) {
                Label("补字", systemImage: "viewfinder").labelStyle(.titleAndIcon)
            }.disabled(!reader.canBeginCrop || cropping).accessibilityIdentifier("start-crop-ocr")
                .help("圈选补识别：在原图上框出漏掉的日文")
            Button(action: startChapterReview) {
                Label("整章校对", systemImage: "checklist").labelStyle(.titleAndIcon)
            }
            .disabled(reader.files.isEmpty || working || reader.loadingPage || reader.openingFolder || cropping)
            .accessibilityIdentifier("chapter-review")
            .help("逐处对照原图核对本章有疑点的对白")
            Button { workspace.showsExportOptions = true } label: {
                Label("导出漫画", systemImage: "square.and.arrow.up").labelStyle(.titleAndIcon)
            }.disabled(!reader.canEnhanceChapter || cropping).accessibilityIdentifier("export-chapter")
                .help("选择要导出的页面、文件夹名称和保存位置。")
        }
        translationToolbarItem
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Section("本页") {
                    Button("圈选补识别", systemImage: "viewfinder", action: reader.beginCrop)
                        .disabled(!reader.canBeginCrop)
                    Button("只识别本页日文", systemImage: "text.viewfinder") { reader.run(operation: "ocr") }
                    Button("重新识别本页…", systemImage: "arrow.clockwise") { promptForPageCacheChange(.refresh) }
                        .disabled(reader.pageCacheChange(.refresh) == nil)
                        .accessibilityIdentifier("refresh-page-ocr")
                    if reader.hasPageCacheBackup {
                        Button("恢复上一版缓存…", systemImage: "arrow.uturn.backward") { promptForPageCacheChange(.restore) }
                            .disabled(reader.pageCacheChange(.restore) == nil)
                            .accessibilityIdentifier("restore-page-cache")
                    }
                }
                Section("整章") {
                    Button("翻译整个文件夹", systemImage: "character.bubble") { reader.run(batch: true) }
                        .disabled(!reader.engineReady)
                    Button("整章超分", systemImage: "sparkles") { reader.enhanceChapter() }
                        .disabled(!reader.canEnhanceChapter || cropping)
                        .accessibilityIdentifier("enhance-chapter")
                    Button("重新识别整章…", systemImage: "arrow.triangle.2.circlepath") {
                        if let refresh = reader.chapterCacheRefresh { pageCachePrompt = .confirmChapter(refresh) }
                    }.disabled(reader.chapterCacheRefresh == nil)
                        .accessibilityIdentifier("refresh-chapter-ocr")
                }
                Section("本作与排版") {
                    Button("本作译名…", systemImage: "character.book.closed") { showsWorkGlossary = true }
                        .accessibilityIdentifier("work-glossary")
                    Button("章节排版默认…", systemImage: "textformat.size") { showsChapterTypography = true }
                        .disabled(reader.selected == nil)
                        .accessibilityIdentifier("chapter-typography")
                }
                Section {
                    Button(role: .destructive, action: inspectChapterCacheForRelease) {
                        Label("释放本章识别缓存…", systemImage: "trash")
                    }
                    .disabled(reader.chapterCacheTarget == nil || inspectingChapterCache)
                    .accessibilityIdentifier("clear-chapter-cache")
                }
            } label: { Image(systemName: "ellipsis") }
                .disabled(reader.selected == nil || working || reader.openingFolder || cropping)
                .help("更多处理操作").accessibilityIdentifier("more-processing")
        }
    }

    private func promptForPageCacheChange(_ kind: Reader.PageCacheChange.Kind) {
        guard let change = reader.pageCacheChange(kind) else { return }
        pageCachePrompt = workspace.hasUnsavedDrafts(in: change.cache.path) ? .unsavedDrafts : .confirm(change)
    }

    private func inspectChapterCacheForRelease() {
        guard let target = reader.chapterCacheTarget, !inspectingChapterCache else { return }
        if let cache = reader.editCacheIdentity, workspace.hasUnsavedDrafts(in: cache) {
            pageCachePrompt = .unsavedChapterDrafts
            return
        }
        inspectingChapterCache = true
        let previousMessage = reader.message
        let inspectingMessage = "正在检查「\(target.folder)」的识别缓存…"
        reader.message = inspectingMessage
        Task {
            defer {
                inspectingChapterCache = false
                if reader.message == inspectingMessage { reader.message = previousMessage }
            }
            do {
                let report = try await reader.inspectChapterCache(target)
                guard reader.chapterCacheTarget == target else { return }
                guard workspace.unsavedDraftCaches.isDisjoint(with: report.cachePaths) else {
                    pageCachePrompt = .unsavedChapterDrafts
                    return
                }
                chapterCacheRelease = ChapterCacheRelease(target: target, report: report)
            } catch {
                if reader.chapterCacheTarget == target { reader.error = "无法检查本章缓存：\(error.localizedDescription)" }
            }
        }
    }

    private func canLeaveDialogue() -> Bool {
        if let cache = reader.editCacheIdentity, workspace.hasUnsavedDrafts(in: cache) {
            if let block = reader.page?.blocks.first(where: { block in
                let draft = workspace.draft(for: ReaderDraftKey(cache: cache, blockID: block.id), block: block)
                return draft.changed && draft.phase != .saved
            }) {
                selectBlock(block.id)
                pageCachePrompt = .unsavedReviewDraft
                return false
            }
        }
        return true
    }

    private func openExportTarget(_ target: ExportReviewTarget) {
        guard reader.files.contains(target.image), !reader.busy, !reader.openingFolder, !cropping, canLeaveDialogue() else { return }
        workspace.showsInspector = true
        reader.showExportTarget(target) {
            if target.layout {
                reviewTarget = target
                showsChapterReview = true
            }
        }
    }

    private func startChapterReview() {
        guard canLeaveDialogue() else { return }
        reviewTarget = nil
        workspace.showsInspector = true
        showsChapterReview = true
    }

    @ToolbarContentBuilder private var translationToolbarItem: some ToolbarContent {
        if #available(macOS 26.0, *) {
            // The button owns its capsule; a second shared capsule clips its edges.
            ToolbarItem(placement: .primaryAction) { translationButton }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) { translationButton }
        }
    }

    private var translationButton: some View {
        Group {
            if working && !cropping {
                Button { reader.cancel() } label: {
                    Label(reader.exportingChapter ? "停止导出" : "停止处理", systemImage: "stop.fill").frame(width: 102)
                }.disabled(reader.clearingChapterCache).accessibilityIdentifier("stop-processing")
            } else {
                Button { reader.run() } label: {
                    Label("识别并翻译", systemImage: "character.bubble").frame(width: 102)
                }.disabled(reader.selected == nil || !reader.engineReady || reader.openingFolder || cropping)
                    .accessibilityIdentifier("translate-page")
            }
        }.labelStyle(.titleAndIcon).buttonStyle(ReaderToolbarPrimaryButtonStyle())
    }

    private func setCropZoom(_ mode: ReaderCropZoom.Mode) {
        guard let session = reader.cropSession else { return }
        cropZoom = ReaderCropZoom(session: session, mode: mode)
    }

    @ViewBuilder private var bottomBar: some View {
        if let session = reader.cropSession {
            cropControls(session)
        } else {
            readingControls
        }
    }

    private func cropControls(_ session: ReaderCropSession) -> some View {
        let mode = ReaderCropZoom.current(in: session, override: cropZoom).mode
        let hint: String
        if session.replacingID != nil {
            hint = "重新框住要识别的文字"
        } else if session.scope != nil {
            hint = "拖动框出漏掉的一列 · 斜线标出已有对白框"
        } else if session.patches.count > 1 {
            hint = "单击琥珀色选区，可切换到对应卡片"
        } else {
            hint = "拖动框住漏掉的一列 · 细框是已有对白框"
        }
        return HStack(spacing: 8) {
            Label("补字模式", systemImage: "viewfinder")
                .fontWeight(.semibold)
            Text(hint).foregroundStyle(ReaderPalette.secondary)
                .lineLimit(1).help(hint)
            Spacer(minLength: 4)
            Menu {
                Button("显示整页") { setCropZoom(.page) }
                if session.scope != nil {
                    Button("放大到选区") { setCropZoom(.scope) }
                }
                Divider()
                ForEach([1.5, 2, 3, 4, 6, 8, 12], id: \.self) { zoom in
                    Button("\(Int(zoom * 100))%") { setCropZoom(.custom(zoom)) }
                }
            } label: {
                Text(mode.title)
            }.frame(width: 105).accessibilityIdentifier("crop-zoom")
                .help("滚动可移动画面，也可按住 Option 拖动")
        }.font(.system(size: 11)).controlSize(.small)
            .padding(.horizontal, 12).frame(height: 40)
            .background(ReaderPalette.bar)
    }

    private var blocksReadingShortcuts: Bool {
        cropping || reader.showConnectionSettings || workspace.showsExportOptions || showsChapterTypography
            || showsWorkGlossary || showsChapterReview || pageCachePrompt != nil || chapterCacheRelease != nil || workspace.showsPages
            || workspace.showsProcessingSettings || workspace.showsDiagnostics || workspace.showsExportOmissions
    }

    private func canMovePage(_ offset: Int) -> Bool {
        guard let selected = reader.selected, let index = reader.files.firstIndex(of: selected) else { return false }
        return reader.files.indices.contains(index + offset)
    }

    private func handleShortcut(_ shortcut: ReaderKeyboardShortcuts.Action) -> Bool {
        guard !blocksReadingShortcuts else { return false }
        switch shortcut {
        case .page(let offset):
            guard canMovePage(offset) else { return false }
            reader.move(offset)
        case .zoom(let step):
            guard reader.image != nil else { return false }
            let range = ReaderCanvasGeometry.readingZoomRange
            reader.zoom = step == 0 ? 1 : min(range.upperBound, max(range.lowerBound, reader.zoom + step))
        }
        return true
    }

    private static func zoomTitle(_ zoom: Double) -> String {
        abs(zoom - 1) < 0.005 ? "适合窗口" : "\(Int((zoom * 100).rounded()))%"
    }

    private var readingControls: some View {
        HStack(spacing: 10) {
            Picker("显示", selection: $reader.displayMode) {
                Text(reader.srEngine == "off" ? "原图" : "增强原文").tag(0)
                Text("文字框").tag(1)
                Text("中文").tag(2)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 176)
                .accessibilityIdentifier("display-mode")
            HStack(spacing: 5) {
                Button { reader.move(-1) } label: { Image(systemName: "chevron.left") }
                    .disabled(!canMovePage(-1))
                    .help("上一页（← 或 ⌘[）").accessibilityIdentifier("previous-page")
                Button { workspace.showsPages.toggle() } label: {
                    HStack(spacing: 5) {
                        Text(pageNumber).monospacedDigit()
                        Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold))
                    }.frame(minWidth: 56, minHeight: 22)
                }.buttonStyle(ReaderControlButtonStyle(selected: workspace.showsPages))
                    .disabled(reader.files.isEmpty).accessibilityIdentifier("page-picker")
                    .help("展开章节缩略图")
                    .popover(isPresented: $workspace.showsPages, arrowEdge: .bottom) {
                        ReaderPagePicker(reader: reader) { url in
                            reader.select(url); workspace.showsPages = false
                        }
                    }
                Button { reader.move(1) } label: { Image(systemName: "chevron.right") }
                    .disabled(!canMovePage(1))
                    .help("下一页（→ 或 ⌘]）").accessibilityIdentifier("next-page")
            }.buttonStyle(ReaderControlButtonStyle()).font(.system(size: 12))
            Menu {
                ForEach(Array(stride(from: 0.5, through: 3.0, by: 0.25)), id: \.self) { zoom in
                    Toggle(Self.zoomTitle(zoom), isOn: Binding(
                        get: { abs(reader.zoom - zoom) < 0.005 },
                        set: { _ in reader.zoom = zoom }
                    ))
                }
            } label: {
                Text(Self.zoomTitle(reader.zoom))
            }.frame(width: 92).disabled(reader.image == nil)
                .accessibilityIdentifier("reader-zoom")
                .help("画面缩放（⌘= 放大，⌘- 缩小，⌘0 适合窗口）")
            Spacer(minLength: 8)
            ReaderStatusCluster(reader: reader, workspace: workspace,
                                showDialogue: selectBlock, openExportTarget: openExportTarget)
            Button { workspace.showsInspector.toggle() } label: {
                Label("对白", systemImage: "sidebar.right").font(.system(size: 12))
                    .padding(.horizontal, 7).padding(.vertical, 5)
                    .background(workspace.showsInspector ? ReaderPalette.selection : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("toggle-inspector")
                .help(workspace.showsInspector ? "收起对白对照" : "展开对白对照")
        }.padding(.horizontal, 12).frame(height: 40).controlSize(.small)
            .background(ReaderPalette.bar)
    }

    private var welcome: some View {
        VStack(spacing: 18) {
            Image(systemName: "text.viewfinder").font(.system(size: 48, weight: .ultraLight))
                .foregroundStyle(ReaderPalette.accent)
            Text("打开漫画，开始阅读").font(.system(size: 24, weight: .semibold))
            Text("支持 WebP、PNG、JPG。\n识别日文，翻译并回填到漫画页。")
                .multilineTextAlignment(.center).foregroundStyle(ReaderPalette.secondary)
            Button("打开漫画文件夹") { reader.chooseFolder() }.buttonStyle(ReaderPrimaryButtonStyle())
            Button("先试试内置测试页") { reader.loadFolder(reader.samplesDirectory) }
                .buttonStyle(.link)
        }.padding(24)
    }

    private func selectBlock(_ id: String) {
        reader.selectedBlock = id
        workspace.showsInspector = true
    }
}
