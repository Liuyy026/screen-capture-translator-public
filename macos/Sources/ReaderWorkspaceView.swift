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
    @ViewState private var cropZoom: ReaderCropZoom?
    @ViewState private var pageCachePrompt: PageCachePrompt?

    private struct InspectorDrag {
        let initialWidth: CGFloat
        var translation: CGFloat = 0
    }

    private enum PageCachePrompt {
        case unsavedDrafts
        case unsavedReviewDraft
        case confirm(Reader.PageCacheChange)
        case confirmChapter(Reader.ChapterCacheRefresh)

        var title: String {
            switch self {
            case .unsavedDrafts, .unsavedReviewDraft: "先处理未保存的修改"
            case .confirm(let change): change.kind == .refresh ? "重新识别本页？" : "恢复上一版缓存？"
            case .confirmChapter: "重新识别整章？"
            }
        }

        var detail: String {
            switch self {
            case .unsavedDrafts:
                return "当前页有未保存的对白修改。请先保存或撤销，再操作缓存。"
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
            ReaderStatusView(reader: reader, showDialogue: selectBlock, openExportTarget: openExportTarget)
        }
        .foregroundStyle(ReaderPalette.text).background(ReaderPalette.bar).tint(ReaderPalette.accent)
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
            case .unsavedDrafts, .unsavedReviewDraft:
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
            VStack(spacing: 0) {
                if let image = reader.image {
                    ReaderCanvasView(reader: reader, controller: imagePan, image: reader.cropSession?.original ?? image,
                                     showsSelection: workspace.showsInspector, cropZoom: cropZoom,
                                     select: selectBlock, setCropZoom: setCropZoom)
                } else {
                    welcome.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ReaderPalette.canvas)
                }
                Divider().overlay(ReaderPalette.separator)
                if let session = reader.cropSession {
                    cropControls(session)
                } else {
                    readingControls
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    ReaderProcessingSettingsView(reader: reader) {
                        workspace.showsProcessingSettings = false
                        reader.showConnectionSettings = true
                    }
                }
            Button { reader.enhanceChapter() } label: {
                Label("整章超分", systemImage: "viewfinder").labelStyle(.titleAndIcon)
            }.disabled(!reader.canEnhanceChapter || cropping).accessibilityIdentifier("enhance-chapter")
                .help("按处理设置超分整个文件夹；前置增强关闭时使用 MetalFX。")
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
                Button("圈选补识别", action: reader.beginCrop).disabled(!reader.canBeginCrop)
                Button("只识别本页日文") { reader.run(operation: "ocr") }
                Button("重新识别本页…") { promptForPageCacheChange(.refresh) }
                    .disabled(reader.pageCacheChange(.refresh) == nil)
                    .accessibilityIdentifier("refresh-page-ocr")
                if reader.hasPageCacheBackup {
                    Button("恢复上一版缓存…") { promptForPageCacheChange(.restore) }
                        .disabled(reader.pageCacheChange(.restore) == nil)
                        .accessibilityIdentifier("restore-page-cache")
                }
                Button("重新识别整章…") {
                    if let refresh = reader.chapterCacheRefresh { pageCachePrompt = .confirmChapter(refresh) }
                }.disabled(reader.chapterCacheRefresh == nil)
                    .accessibilityIdentifier("refresh-chapter-ocr")
                Button("翻译整个文件夹") { reader.run(batch: true) }.disabled(!reader.engineReady)
                Button("本作译名…") { showsWorkGlossary = true }
                    .accessibilityIdentifier("work-glossary")
                Button("章节排版默认…") { showsChapterTypography = true }
                    .disabled(reader.selected == nil)
                    .accessibilityIdentifier("chapter-typography")
            } label: { Image(systemName: "ellipsis") }
                .disabled(reader.selected == nil || working || reader.openingFolder || cropping)
                .help("更多处理操作").accessibilityIdentifier("more-processing")
        }
    }

    private func promptForPageCacheChange(_ kind: Reader.PageCacheChange.Kind) {
        guard let change = reader.pageCacheChange(kind) else { return }
        pageCachePrompt = workspace.hasUnsavedDrafts(in: change.cache.path) ? .unsavedDrafts : .confirm(change)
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
                }.accessibilityIdentifier("stop-processing")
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
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(ReaderPalette.bar)
    }

    private var readingControls: some View {
        HStack(spacing: 8) {
            Picker("显示", selection: $reader.displayMode) {
                Text(reader.srEngine == "off" ? "原图" : "增强原文").tag(0)
                Text("文字框").tag(1)
                Text("中文").tag(2)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 186)
                .accessibilityIdentifier("display-mode")
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Button { reader.move(-1) } label: { Image(systemName: "chevron.left") }
                    .disabled(reader.selected == reader.files.first || reader.files.isEmpty)
                    .help("上一页").accessibilityIdentifier("previous-page")
                Button { workspace.showsPages.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(pageNumber).monospacedDigit()
                        Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold))
                    }.frame(minWidth: 58, minHeight: 22)
                }.buttonStyle(ReaderControlButtonStyle(selected: workspace.showsPages))
                    .disabled(reader.files.isEmpty).accessibilityIdentifier("page-picker")
                    .help("展开章节缩略图")
                    .popover(isPresented: $workspace.showsPages, arrowEdge: .bottom) {
                        ReaderPagePicker(reader: reader) { url in
                            reader.select(url); workspace.showsPages = false
                        }
                    }
                Button { reader.move(1) } label: { Image(systemName: "chevron.right") }
                    .disabled(reader.selected == reader.files.last || reader.files.isEmpty)
                    .help("下一页").accessibilityIdentifier("next-page")
            }.buttonStyle(ReaderControlButtonStyle()).font(.system(size: 12))
            Spacer(minLength: 8)
            Picker("画面缩放", selection: $reader.zoom) {
                ForEach(Array(stride(from: 0.5, through: 3.0, by: 0.25)), id: \.self) { zoom in
                    Text(zoom == 1 ? "适合窗口" : "\(Int(zoom * 100))%").tag(zoom)
                }
            }.labelsHidden().frame(width: 102).disabled(reader.image == nil)
                .accessibilityIdentifier("reader-zoom")
            Button { workspace.showsInspector.toggle() } label: {
                Label("对白", systemImage: "sidebar.right").font(.system(size: 12))
                    .padding(.horizontal, 7).padding(.vertical, 5)
                    .background(workspace.showsInspector ? ReaderPalette.selection : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("toggle-inspector")
                .help(workspace.showsInspector ? "收起对白对照" : "展开对白对照")
        }.padding(.horizontal, 12).padding(.vertical, 8).controlSize(.small)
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

private struct ReaderCanvasView: View {
    @ObservedObject var reader: Reader
    @ObservedObject var controller: ImagePanController
    let image: NSImage
    let showsSelection: Bool
    let cropZoom: ReaderCropZoom?
    let select: (String) -> Void
    let setCropZoom: (ReaderCropZoom.Mode) -> Void
    @ViewState private var framePreview: FramePreview?

    private struct FramePreview {
        let identity: String
        let blockID: String
        let frame: CGRect
        let presentation: ReadingPresentation?
    }

    var body: some View {
        GeometryReader { geometry in
            let session = reader.cropSession
            let cropView = session.map {
                ReaderCropZoom.current(in: $0, override: cropZoom)
                    .viewport(session: $0, image: image.size, viewport: geometry.size)
            }
            let layout = cropView?.layout
                ?? ReaderCanvasGeometry.layout(image: image.size, viewport: geometry.size, zoom: reader.zoom)
            let imageFrame = CGRect(origin: layout.inset, size: layout.image)
            PannableImageScrollView(controller: controller, documentSize: layout.document, pageID: reader.selected,
                                    imageFrame: imageFrame, cropSessionID: session?.id, cropScrollRequest: cropView?.request) {
                ZStack(alignment: .topLeading) {
                    if session == nil {
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture(count: 2, coordinateSpace: .local) { point in
                                clearSelection(at: point, layout: layout)
                            }
                    }
                    imageWithOverlays(size: layout.image)
                        .overlay {
                            if let session {
                                ReaderCropCanvas(session: session, page: reader.page,
                                                 select: reader.selectCrop, activate: reader.activateCrop)
                            }
                        }
                        .offset(x: layout.inset.x, y: layout.inset.y)
                }.frame(width: layout.document.width, height: layout.document.height, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .help(session == nil
                          ? "放大后按住鼠标左键拖动图片；单击文字框定位对白，双击空白处取消选中。"
                          : "拖动框选，单击琥珀色选区切换。滚动或按住 Option 拖动可移动画面。")
            }.onChange(of: reader.zoom) { _, _ in controller.endDrag(); framePreview = nil }
                .onChange(of: reader.frameEditIdentity) { _, _ in framePreview = nil }
                .onChange(of: reader.displayMode) { _, _ in framePreview = nil }
                .onChange(of: reader.cropSession?.id) { _, _ in framePreview = nil }
                .overlay(alignment: .topLeading) {
                    if let session, session.scope != nil {
                        cropScopeControls(mode: ReaderCropZoom.current(in: session, override: cropZoom).mode)
                            .padding(12)
                    }
                }
        }.background(ReaderPalette.canvas).accessibilityElement(children: .contain)
            .accessibilityIdentifier("reader-canvas")
    }

    private func cropScopeControls(mode: ReaderCropZoom.Mode) -> some View {
        HStack(spacing: 8) {
            Button(mode == .page ? "放大到选区" : "显示整页") {
                setCropZoom(mode == .page ? .scope : .page)
            }.buttonStyle(ReaderControlButtonStyle())
                .accessibilityIdentifier(mode == .page ? "crop-focus-scope" : "crop-show-page")
            if mode == .scope {
                Text("已放大到你圈的范围")
                    .foregroundStyle(ReaderPalette.secondary)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(ReaderPalette.bar, in: Capsule())
                    .allowsHitTesting(false)
            }
        }.font(.system(size: 11))
    }

    private func clearSelection(at point: CGPoint, layout: ReaderCanvasGeometry.Layout) {
        let imagePoint = CGPoint(x: point.x - layout.inset.x, y: point.y - layout.inset.y)
        if CGRect(origin: .zero, size: layout.image).contains(imagePoint), let page = reader.page,
           page.blocks.contains(where: {
               ReaderCanvasGeometry.blockFrame($0, page: page, size: layout.image)?.contains(imagePoint) == true
           }) { return }
        reader.clearBlockSelection()
    }

    private func imageWithOverlays(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Image(nsImage: image).resizable().frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
            if reader.cropSession == nil, reader.displayMode != 0, let page = reader.page, page.width > 0, page.height > 0 {
                if reader.displayMode == 2 {
                    ReadingPageOverlays(items: displayedPresentations, scale: size.width / Double(page.width),
                                        verticalScale: size.height / Double(page.height),
                                        selectRegion: { item in
                                            if let id = item.region.block_ids.first { select(id) }
                                        })
                }
                let markers = ReaderBlockMarker.layout(page: page, size: size, boxMode: reader.displayMode == 1)
                ForEach(markers) { marker in region(marker) }
                ForEach(markers) { marker in
                    if let badge = marker.badge {
                        Text(verbatim: String(marker.number))
                            .font(Font(ReaderBlockMarker.font))
                            .lineLimit(1).fixedSize()
                            .foregroundStyle(.white)
                            .frame(width: badge.width, height: badge.height)
                            .background(ReaderPalette.marker, in: RoundedRectangle(cornerRadius: 3))
                            .offset(x: badge.minX, y: badge.minY)
                    }
                }.allowsHitTesting(false).accessibilityHidden(true)
                if reader.displayMode == 2, let identity = reader.frameEditIdentity, let regions = reader.readingRegions {
                    textEditor(page: page, regions: regions, identity: identity, size: size)
                }
            }
        }.frame(width: size.width, height: size.height)
    }

    private var displayedPresentations: [ReadingPresentation] {
        var items = reader.readingPresentations
        guard let preview = framePreview, preview.identity == reader.frameEditIdentity, let item = preview.presentation else { return items }
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
        return items
    }

    private func textEditor(page: PageResult, regions: [ReadingRegion], identity: String, size: CGSize) -> some View {
        let pageSize = CGSize(width: page.width, height: page.height)
        let bounds = CGRect(origin: .zero, size: pageSize)
        let targets = page.blocks.compactMap { block -> ReaderTextFrameEditor.Target? in
            guard block.needsReadingOverlay, let region = regions.first(where: { $0.block_ids.contains(block.id) }),
                  let rect = reader.editingFrame(for: block, in: region, page: page) else { return nil }
            let frame = rect.intersection(bounds)
            return frame.isEmpty ? nil : ReaderTextFrameEditor.Target(id: block.id, frame: frame)
        }
        return ReaderTextFrameEditor(targets: targets, pageSize: pageSize,
            identity: identity + "/\(size.width)x\(size.height)", selectedID: reader.selectedBlock,
            editable: showsSelection && !reader.busy && !reader.loadingPage && !reader.openingFolder,
            invalidPreview: framePreview != nil && framePreview?.presentation == nil,
            select: { select($0) }, update: { id, frame, commit in
                guard reader.frameEditIdentity == identity, !reader.busy, reader.cropSession == nil,
                      let block = page.blocks.first(where: { $0.id == id }),
                      let region = regions.first(where: { $0.block_ids.contains(id) }) else { framePreview = nil; return }
                let preview: FramePreview
                if let existing = framePreview, existing.blockID == id, existing.frame == frame, existing.identity == identity {
                    preview = existing
                } else {
                    preview = FramePreview(identity: identity, blockID: id, frame: frame,
                                           presentation: reader.previewFrame(frame, for: block, in: region))
                }
                if commit {
                    framePreview = nil
                    if preview.presentation != nil { reader.setTextFrame(frame, for: block) }
                    else if region.block_ids.count > 1, !reader.readingPresentations.contains(where: { $0.id == region.id }),
                            reader.canStageFrame(frame, for: block, sharing: region) {
                        if reader.setTextFrame(frame, for: block) {
                            reader.message = "已保存这条对白的位置。调整同框其余对白后可一起回填。"
                        }
                    } else { reader.message = "排字框未保存。请拉宽框、缩小字号或检查同框对白。" }
                } else { framePreview = preview }
            }, cancel: { framePreview = nil })
            .frame(width: size.width, height: size.height)
            .accessibilityRepresentation {
                ForEach(targets, id: \.id) { target in
                    if let index = page.blocks.firstIndex(where: { $0.id == target.id }) {
                        Button("对白 \(index + 1)，\(page.blocks[index].translation)") { select(target.id) }
                            .accessibilityIdentifier("comic-translation-" + target.id)
                    }
                }
            }
    }

    private func region(_ marker: ReaderBlockMarker) -> some View {
        let block = marker.block
        let active = showsSelection && reader.selectedBlock == block.id
        let summary = block.needsOCRReview ? (block.ocr_review?.reason ?? "疑似非文字，请核对原图") : (block.keepsOriginal || block.translation.isEmpty ? block.source : block.translation)
        return ZStack(alignment: .topLeading) {
            Color.clear
            if marker.badge != nil {
                RoundedRectangle(cornerRadius: 3).fill(ReaderPalette.marker.opacity(active ? 0.12 : 0.035))
                RoundedRectangle(cornerRadius: 3).strokeBorder(block.error.isEmpty ? ReaderPalette.marker : Color.orange,
                                                             lineWidth: active ? 2 : 1)
            }
        }.frame(width: marker.frame.width, height: marker.frame.height).contentShape(Rectangle())
            .onTapGesture { select(block.id) }
            .help([summary, "文字框编号 " + block.id].filter { !$0.isEmpty }.joined(separator: "\n"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("定位对白 \(marker.number)").accessibilityIdentifier("comic-block-" + block.id)
            .accessibilityAddTraits(.isButton).accessibilityAction { select(block.id) }
            .offset(x: marker.frame.minX, y: marker.frame.minY)
    }
}

private struct ReaderStatusView: View {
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
