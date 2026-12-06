import SwiftUI
import AppKit
import CryptoKit

@MainActor final class Reader: ObservableObject {
    static let enhancementTargets = [2560, 3840]

    struct PageCacheChange: Equatable {
        enum Kind: String {
            case refresh = "refresh_page_ocr"
            case restore = "restore_page_cache"
        }

        let kind: Kind
        let image: URL
        let cache: URL
        let revision: String
        let mode: String

        var modeName: String { mode == "vision" ? "视觉辅助" : "普通翻译" }
    }

    struct ChapterCacheRefresh: Equatable {
        let folder: String
        let pages: [URL]
        let mode: String

        var modeName: String { mode == "vision" ? "视觉辅助" : "普通翻译" }
    }

    @Published var files: [URL] = [] {
        didSet { chapterCacheGeneration = UUID() }
    }
    private(set) var chapterCacheGeneration = UUID()
    @Published var selected: URL? {
        didSet { if selected != oldValue { blockSelection = .awaitingPage } }
    }
    @Published var page: PageResult? {
        didSet {
            presentationCache = nil
            if let page { reconcileBlockSelection(on: page) }
        }
    }
    @Published var readingRegions: [ReadingRegion]? { didSet { presentationCache = nil } }
    @Published var readingPreserved: [String: String] = [:]
    var presentationCache: [ReadingPresentation]?
    @Published private(set) var typography = ChapterTypography() { didSet { presentationCache = nil } }
    private var typographyURL: URL?
    private(set) var originalPixelSize: CGSize?
    @Published var readingLayoutError: String?
    @Published private(set) var loadingPage = false
    @Published private(set) var hasPageCacheBackup = false
    @Published private(set) var pageLoadError: String?
    @Published private(set) var enhancementWarning: String?
    @Published private(set) var pageProcessingErrors: [URL: String] = [:]
    var readingTask: Task<Void, Never>?
    private(set) var readingRequest = UUID()
    var readingCache: [String: ReadingOverlayService.Reply] = [:]
    @Published var image: NSImage?
    @Published var folderName = "本地漫画"
    @Published var busy = false
    @Published var clearingChapterCache = false
    @Published var preparingImage = false
    @Published var message = "打开漫画文件夹，开始阅读"
    @Published var error: String?
    @Published var cropSession: ReaderCropSession?
    private enum BlockSelection {
        case awaitingPage, cleared, block(String), requested(String), glossary(String, String, [GlossaryAnchor])
    }
    @Published private var blockSelection: BlockSelection = .awaitingPage
    var selectedBlock: String? {
        get {
            switch blockSelection {
            case .block(let id), .requested(let id), .glossary(let id, _, _): return id
            default: return nil
            }
        }
        set { blockSelection = newValue.map(BlockSelection.block) ?? .cleared }
    }

    func clearBlockSelection() {
        guard cropSession == nil else { return }
        selectedBlock = nil
    }

    private func reconcileBlockSelection(on page: PageResult) {
        switch blockSelection {
        case .cleared: return
        case .glossary(let id, let cache, let anchors):
            if cache == editCacheIdentity, !anchors.isEmpty,
               anchors.allSatisfy({ anchor in page.blocks.contains(where: anchor.matches) }) {
                blockSelection = .block(id)
            } else {
                blockSelection = .cleared
                error = "译名核对时的原图、原文或文字框位置已改变，请重新检查。"
            }
        case .requested(let id):
            if page.blocks.contains(where: { $0.id == id }) { blockSelection = .block(id) }
            else {
                blockSelection = .cleared
                error = "本次导出的文字框已变化，请重新检查排版。"
            }
        case .block(let id) where page.blocks.contains(where: { $0.id == id }): return
        default: blockSelection = page.blocks.first.map { .block($0.id) } ?? .awaitingPage
        }
    }
    @Published var displayMode = 1
    @Published var zoom = 1.0
    @Published var model = "qwen3:4b"
    @Published var processingMode = "text" {
        didSet { if processingMode != oldValue { chapterCacheGeneration = UUID() } }
    }
    @Published var srEngine = "off"
    @Published var srTarget = Reader.enhancementTargets[0]
    @Published var srAxis = "long_edge"
    @Published var srPreset = "standard"
    @Published var srStatus = ""
    private var effectiveImage: URL?
    var displaysEnhancedImage: Bool {
        guard let effectiveImage, let selected else { return false }
        return effectiveImage.path != selected.path
    }
    private(set) var layoutImage: URL?
    var srSettings: [String: Any] { ["engine": srEngine, "target": srTarget, "axis": srAxis, "preset": srPreset] }

    @Published var availableModels: [String] = ["qwen3:4b"]
    @Published var connection = TranslationConnection(provider: "ollama", baseURL: TranslationConnection.defaultURL("ollama"), apiKey: "")
    @Published var showConnectionSettings = false
    @Published var connectionError: String?
    @Published var engineReady = false
    @Published private(set) var releasingModel = false
    @Published private(set) var modelReleaseNotice: String?
    @Published private(set) var modelReleaseError: String?
    struct ModelRelease {
        let connection: TranslationConnection
        let model: String
        let explicit: Bool
    }
    private(set) var failedModelRelease: ModelRelease?
    var modelReleaseTask: Task<Void, Never>?
    private var modelReleaseRequest = UUID()
    var shuttingDown = false
    @Published var queueTotal = 0
    @Published var queueDone = 0
    @Published private(set) var exportingChapter = false
    @Published private(set) var lastChapterExport: URL?
    @Published private(set) var lastChapterExportOmissions: [Int: [ChapterExport.Omission]] = [:]
    private var lastExportContext: (files: [URL], source: ExportSource, enhancement: ChapterExport.Enhancement)?
    private var pendingExportReview: (target: ExportReviewTarget, open: () -> Void)?
    var canReviewLastExport: Bool { lastExportContext?.files == files && !busy && !openingFolder && cropSession == nil }

    func lastExportTarget(page: Int, omission: ChapterExport.Omission) -> ExportReviewTarget? {
        guard let context = lastExportContext, context.files == files, files.indices.contains(page - 1) else { return nil }
        return ExportReviewTarget(image: files[page - 1], source: context.source, enhancement: context.enhancement,
                                  blockID: omission.blockID, layout: omission.isLayout, anchor: omission.anchor)
    }

    func showExportTarget(_ target: ExportReviewTarget, whenLoaded: @escaping () -> Void) {
        guard !shuttingDown, !busy, !openingFolder, cropSession == nil, files.contains(target.image) else { return }
        // Reading an existing translation does not require its original model connection.
        processingMode = target.source.rawValue
        srEngine = target.enhancement.engine
        srTarget = target.enhancement.target
        srAxis = target.enhancement.axis
        srPreset = target.enhancement.preset
        select(target.image)
        if let id = target.blockID { blockSelection = .requested(id) }
        pendingExportReview = (target, whenLoaded)
    }
    var task: Task<Void, Never>?
    var cropPreviews: [UUID: Task<Void, Never>] = [:]
    private(set) var pageTask: Task<Void, Never>?
    private(set) var pageRequest = UUID()
    var operationRequest = UUID()
    private(set) var pageRevision: String?
    var displayedPageRevision: String? { pageRevision }
    var modelTimer: Timer?
    private(set) var cacheURL: URL?
    var editCacheIdentity: String? { cacheURL?.path }
    var frameEditIdentity: String? { editCacheIdentity.map { $0 + "|" + (pageRevision ?? "") } }
    var started = false
    @Published private var folderRequest: UUID?
    var openingFolder: Bool { folderRequest != nil }
    var connectionRequest: UUID?
    var sessionKeys: [String: String] = [:]
    let connectionConfigStore: TranslationLocalConfigStore
    var connectionConfigURL: URL { connectionConfigStore.url }
    let defaults: UserDefaults
    var localConfiguration: TranslationLocalConfiguration
    private(set) var configurationLoadError: String?
    var localOllamaProbes: Set<UUID> = []
    let root: URL
    let runtimeRoot: URL?
    var platformRoot: URL { root.appendingPathComponent("macos") }
    var samplesDirectory: URL { root.appendingPathComponent("samples", isDirectory: true) }
    let cacheDir: URL
    private(set) lazy var nativeCore: NativeCoreService = {
        let seed = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/KomaReader/pages")
        return NativeCoreService(root: root, cache: cacheDir,
                                 assets: cacheDir.deletingLastPathComponent().appendingPathComponent("reading-native-v1"),
                                 seed: FileManager.default.fileExists(atPath: seed.path) ? seed : nil,
                                 runtimeRoot: runtimeRoot)
    }()

    lazy var glossary = WorkGlossaryClient(service: nativeCore, defaults: defaults)
    var glossaryChapter: URL? { files.first?.deletingLastPathComponent() }

    func openGlossaryRow(_ row: GlossaryRow) {
        select(row.image)
        blockSelection = .glossary(row.finding.block_id, row.inspection.cache, row.finding.anchors)
    }

    // The candidate bundle identifier already isolates .standard. Foundation
    // rejects using the application's own identifier as an explicit suite.
    init(root: URL? = nil, cacheDir: URL? = nil,
         defaults: UserDefaults = .standard,
         configurationStore: TranslationLocalConfigStore? = nil) {
        let configured = Bundle.main.object(forInfoDictionaryKey: "ProjectRoot") as? String
        let resourceFolder = Bundle.main.object(forInfoDictionaryKey: "KomaRuntimeFolder") as? String
        let bundled = resourceFolder.flatMap { Bundle.main.resourceURL?.appendingPathComponent($0, isDirectory: true) }
        let namespace = (Bundle.main.object(forInfoDictionaryKey: "CacheNamespace") as? String) ?? "KomaReaderRust"
        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/" + namespace)
        self.root = root ?? bundled ?? URL(fileURLWithPath: configured ?? FileManager.default.currentDirectoryPath)
        self.cacheDir = cacheDir ?? support.appendingPathComponent("pages")
        self.runtimeRoot = root == nil && bundled != nil ? support.appendingPathComponent("runtime") : nil
        self.defaults = defaults
        self.connectionConfigStore = configurationStore ?? TranslationLocalConfigStore(url: self.cacheDir.deletingLastPathComponent().appendingPathComponent("config.json"))
        if configurationStore == nil, !defaults.bool(forKey: "stableReaderSettingsImported") {
            // The candidate has its own preferences; only import reading
            // position/mode once, without updating the stable application's domain.
            if let stable = UserDefaults(suiteName: "local.koma.reader") {
                for key in ["folder", "lastPage", "processingMode"] where defaults.object(forKey: key) == nil {
                    if let value = stable.object(forKey: key) { defaults.set(value, forKey: key) }
                }
            }
            defaults.set(true, forKey: "stableReaderSettingsImported")
        }
        self.localConfiguration = TranslationLocalConfiguration.migrating(defaults: defaults)
        do {
            if let saved = try self.connectionConfigStore.load() {
                localConfiguration = saved
            } else if configurationStore == nil, let stable = try TranslationLocalConfigStore().load(readOnly: true) {
                localConfiguration = stable
                try self.connectionConfigStore.save(localConfiguration)
            } else {
                // Preserve legacy endpoint/model choices, without consulting Keychain.
                try self.connectionConfigStore.save(localConfiguration)
            }
        } catch {
            configurationLoadError = error.localizedDescription
            connectionError = configurationLoadError
        }
        connection = savedConnection(localConfiguration.selectedProvider)
        let preferred = savedModel(provider: connection.provider, baseURL: connection.baseURL)
        model = preferred.isEmpty && connection.provider == "ollama" ? "qwen3:4b" : preferred
        availableModels = model.isEmpty ? [] : [model]
        if connection.provider == "omlx", defaults.string(forKey: "processingMode") == "vision" {
            processingMode = "vision"
        }
    }

    var usesLocalOllama: Bool {
        connection.provider == "ollama" && connection.baseURL == TranslationConnection.defaultURL("ollama")
    }

    func chooseFolder() {
        guard cropSession == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "打开漫画"
        if panel.runModal() == .OK, let url = panel.url { loadFolder(url) }
    }

    private func isBundledSampleDirectory(_ url: URL) -> Bool {
        guard runtimeRoot != nil else { return false }
        return url.resolvingSymlinksInPath().standardizedFileURL.path == samplesDirectory.resolvingSymlinksInPath().standardizedFileURL.path
    }

    func loadFolder(_ url: URL, restore: Bool = false) {
        guard cropSession == nil, !busy else { return }
        let request = UUID()
        folderRequest = request
        message = "正在读取漫画文件夹…"
        Task {
            defer { if request == folderRequest { folderRequest = nil } }
            do {
                let images = try await Task.detached(priority: .userInitiated) {
                    let extensions: Set<String> = ["webp", "png", "jpg", "jpeg", "bmp", "tif", "tiff"]
                    let contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                    return contents.filter { extensions.contains($0.pathExtension.lowercased()) &&
                        ((try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true) }
                        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                }.value
                guard request == folderRequest else { return }
                guard !images.isEmpty else {
                    self.error = "这个文件夹里没有支持的漫画图片。请选择直接包含图片的文件夹。"
                    message = "未打开新文件夹"
                    return
                }
                pageProcessingErrors.removeAll()
                files = images; folderName = url.lastPathComponent
                let bundledSample = isBundledSampleDirectory(url)
                defaults.set(bundledSample ? "samples" : url.path, forKey: "folder")
                let last = defaults.string(forKey: "lastPage").map { bundledSample ? URL(fileURLWithPath: $0).lastPathComponent : $0 }
                let initial = restore ? (images.first { (bundledSample ? $0.lastPathComponent : $0.path) == last } ?? images[0]) : images[0]
                select(initial)
            } catch {
                if request == folderRequest {
                    self.error = "无法打开文件夹：\(error.localizedDescription)"
                    message = "未打开新文件夹"
                }
            }
        }
    }

    func cacheFor(_ url: URL, mode: String? = nil) throws -> URL {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let directory = (mode ?? processingMode) == "vision" ? cacheDir.appendingPathComponent("vision-v1") : cacheDir
        return directory.appendingPathComponent(digest + ".json")
    }

    func select(_ url: URL) {
        guard cropSession == nil else { return }
        effectiveImage = nil; layoutImage = nil
        selected = url; error = nil
        originalPixelSize = ChapterTypography.originalSize(at: url)
        let folder = url.deletingLastPathComponent()
        let bundledSample = isBundledSampleDirectory(folder)
        let styleFile = bundledSample
            ? cacheDir.deletingLastPathComponent().appendingPathComponent("sample-typesetting.json")
            : folder.appendingPathComponent(ChapterTypography.filename)
        if typographyURL != styleFile {
            typographyURL = styleFile
            do { typography = try ChapterTypography.read(from: styleFile) }
            catch {
                typography = ChapterTypography()
                self.error = "无法读取章节排版：\(error.localizedDescription)"
            }
        }
        image = NSImage(contentsOf: url)
        if image == nil { error = "无法解码这张图片：\(url.lastPathComponent)" }
        page = nil; cacheURL = nil; pageRevision = nil
        reloadPage(updateMessage: !busy)
        defaults.set(bundledSample ? url.lastPathComponent : url.path, forKey: "lastPage")
    }

    private func resetReadingRegions() {
        readingTask?.cancel()
        readingRequest = UUID()
        readingRegions = nil; readingPreserved = [:]; readingLayoutError = nil
    }

    func reloadPage(updateMessage: Bool = false, useOriginalImage: Bool = false,
                    retryChangedRevision: Bool = true, preserveError: Bool = false) {
        guard cropSession == nil, !clearingChapterCache else { return }
        pendingExportReview = nil
        pageTask?.cancel()
        pageRequest = UUID()
        resetReadingRegions()
        hasPageCacheBackup = false
        guard let selected else { page = nil; return }
        let request = pageRequest, mode = processingMode
        var enhancement = srSettings
        if useOriginalImage { enhancement["engine"] = "off" }
        loadingPage = true; pageLoadError = nil; enhancementWarning = nil
        preparingImage = !useOriginalImage && srEngine != "off"
        let loadingMessage = "正在读取本页结果…"
        if updateMessage, !busy { message = loadingMessage }
        pageTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if request == pageRequest { loadingPage = false; preparingImage = false }
            }
            do {
                let data = try await nativeCore.request("load_page", values: ["image": selected.path, "mode": mode, "super_resolution": enhancement])
                let result = try JSONDecoder().decode(NativeLoadedPage.self, from: data)
                guard !Task.isCancelled, request == pageRequest, self.selected == selected, processingMode == mode else { return }
                effectiveImage = URL(fileURLWithPath: result.effective_image ?? selected.path)
                layoutImage = URL(fileURLWithPath: result.layout_image ?? result.effective_image ?? selected.path)
                image = effectiveImage.flatMap { NSImage(contentsOf: $0) }
                enhancementWarning = result.enhancement_warning.map { "超分失败，当前显示原图。\($0)" }
                cacheURL = URL(fileURLWithPath: result.cache); pageRevision = result.revision
                updatePageBackup(from: result)
                page = result.page
                if let pending = pendingExportReview {
                    pendingExportReview = nil
                    if let anchor = pending.target.anchor,
                       page?.blocks.first(where: { $0.id == anchor.id }).map(ExportBoxAnchor.init) != anchor {
                        clearBlockSelection()
                        error = "原图中的文字框或原文已经变化，请重新检查后选择对应气泡。"
                    } else if page != nil { pending.open() }
                }
                if page != nil {
                    prepareReadingRegions(cache: cacheURL!, useOriginalImage: useOriginalImage, retryChangedRevision: retryChangedRevision)
                }
                if updateMessage, !busy, message == loadingMessage {
                    if let page {
                        let review = page.blocks.filter(\.needsOCRReview).count
                        message = "已读取本页识别与译文 · \(page.blocks.count - review) 处文字"
                        if review > 0 { message += " · \(review) 处疑似非文字，待核对" }
                    } else { message = "当前翻译方式下尚无本页识别结果" }
                }
            } catch {
                guard !Task.isCancelled, request == pageRequest else { return }
                pendingExportReview = nil
                page = nil; cacheURL = nil; pageRevision = nil; layoutImage = nil
                let detail = "无法读取本页：\(error.localizedDescription)"
                pageLoadError = detail
                if !preserveError || self.error == nil { self.error = detail }
                if updateMessage, !busy, message == loadingMessage { message = "未能读取本页结果" }
            }
        }
    }

    var readingPresentations: [ReadingPresentation] {
        if let presentationCache { return presentationCache }
        guard let page, let readingRegions else { return [] }
        let styles = typographyPageKey.map { typography.styles(for: page, key: $0) } ?? [:]
        let scale = typesettingScale(page)
        let items = ReadingLayout.presentations(page: page, regions: readingRegions, styles: styles,
                                                sourcePixelScale: scale.width, sourceYScale: scale.height)
        presentationCache = items
        return items
    }

    var typographyPageKey: String? {
        guard let selected, let cacheURL else { return nil }
        return ChapterTypography.pageKey(image: selected, cache: cacheURL)
    }

    var chapterTypography: ReadingTextStyle { typography.defaults }

    @discardableResult func saveTypography(_ change: (inout ChapterTypography) -> Void) -> Bool {
        guard !busy, !openingFolder, let typographyURL else { return false }
        do {
            typography = try ChapterTypography.update(at: typographyURL, change: change)
            displayMode = 2
            return true
        } catch {
            self.error = "章节排版未保存：\(error.localizedDescription)"
            return false
        }
    }

    var unreadableOverlayCount: Int {
        guard let page else { return 0 }
        let shown = Set(readingPresentations.flatMap { $0.region.block_ids })
        return page.blocks.filter { $0.needsReadingOverlay && !shown.contains($0.id) && readingPreserved[$0.id] == nil }.count
    }

    var canBeginCrop: Bool {
        !shuttingDown && !busy && !openingFolder && !preparingImage && !loadingPage
            && cacheURL != nil && selected != nil && cropSession == nil
    }

    var chapterCacheRefresh: ChapterCacheRefresh? {
        guard !shuttingDown, !loadingPage, canEnhanceChapter else { return nil }
        return ChapterCacheRefresh(folder: folderName, pages: files, mode: processingMode)
    }

    var canEnhanceChapter: Bool {
        cropSession == nil && !busy && !preparingImage && folderRequest == nil && selected != nil && !files.isEmpty
    }

    var chapterExportEnhancement: ChapterExport.Enhancement {
        .init(engine: srEngine, target: srTarget, axis: srAxis, preset: srPreset)
    }

    // MARK: - Page state

    func applyEditedPage(_ result: NativeLoadedPage) {
        pageTask?.cancel()
        pageRequest = UUID()
        loadingPage = false
        resetReadingRegions()
        pageRevision = result.revision
        page = result.page
    }

    func cancelPageLoading() {
        pageTask?.cancel(); readingTask?.cancel()
        pageRequest = UUID(); readingRequest = UUID(); preparingImage = false; loadingPage = false
    }

    func reloadAfterEnhancementChange() {
        page = nil; cacheURL = nil; pageRevision = nil; effectiveImage = nil; layoutImage = nil
        image = selected.flatMap { NSImage(contentsOf: $0) }
        reloadPage(updateMessage: true)
    }

    func invalidateConnectionAndFolderRequests() {
        folderRequest = nil; connectionRequest = nil
    }

    func updatePageBackup(from result: NativeLoadedPage) {
        hasPageCacheBackup = result.can_restore == true
    }

    func reloadAfterCacheChange(applying update: (page: PageResult, revision: String, restoring: Bool)? = nil) {
        blockSelection = .awaitingPage
        if let update {
            pageRevision = update.revision
            page = update.page
            if update.restoring {
                displayMode = update.page.blocks.contains(where: \.needsReadingOverlay) ? 2 : 1
            }
        }
        reloadPage()
    }

    func reloadAfterChapterCacheClear(clearedImages: [URL], changedModes: Set<ChapterCacheMode>) {
        for image in clearedImages { recordProcessingError(nil, for: image) }
        if let context = lastExportContext, context.files == files,
           let mode = ChapterCacheMode(rawValue: context.source.rawValue), changedModes.contains(mode) {
            lastExportContext = nil
        }
        blockSelection = .awaitingPage
        page = nil; cacheURL = nil; pageRevision = nil
        reloadPage(preserveError: true)
    }

    func recordProcessingError(_ detail: String?, for image: URL) {
        pageProcessingErrors[image] = detail
    }

    // MARK: - Model release state

    func dismissModelReleaseNotice() {
        modelReleaseNotice = nil
    }

    func beginModelRelease(_ request: UUID) {
        modelReleaseRequest = request
        releasingModel = true
        modelReleaseNotice = nil
    }

    func finishModelRelease(_ request: UUID) {
        if request == modelReleaseRequest { releasingModel = false; modelReleaseTask = nil }
    }

    func recordModelRelease(_ target: ModelRelease, released: Bool?) {
        if let released {
            modelReleaseNotice = released ? "已释放「\(target.model)」，下次翻译时会重新加载。" : "「\(target.model)」当前未加载。"
        }
        if failedModelRelease?.connection.identity == target.connection.identity, failedModelRelease?.model == target.model {
            failedModelRelease = nil
            modelReleaseError = nil
        }
    }

    func recordModelReleaseFailure(_ target: ModelRelease, error: Error) {
        failedModelRelease = target
        modelReleaseError = "释放 \(target.connection.name) 模型「\(target.model)」失败：\(error.localizedDescription)"
    }

    // MARK: - Chapter export state

    func beginChapterExport(pageCount: Int) {
        busy = true; exportingChapter = true; error = nil; lastChapterExport = nil
        lastChapterExportOmissions = [:]
        lastExportContext = nil
        queueTotal = pageCount; queueDone = 0
        message = "正在准备导出 \(pageCount) 页漫画…"
    }

    func finishChapterExport() {
        busy = false; exportingChapter = false; task = nil
    }

    func recordChapterExport(_ output: URL, omissions: [Int: [ChapterExport.Omission]],
                             source: ExportSource, enhancement: ChapterExport.Enhancement) {
        lastChapterExport = output
        lastChapterExportOmissions = omissions
        lastExportContext = (files, source, enhancement)
    }
}
