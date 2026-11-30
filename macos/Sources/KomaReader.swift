import SwiftUI
import AppKit
import CryptoKit

private struct OCRReconciliation: Decodable {
    let retained: Int
    let needs_review: Int

    var summary: String {
        "沿用 \(retained) 框译文" + (needs_review > 0 ? " · \(needs_review) 框识别变化，请打开「整章校对」" : "")
    }
}

private struct NativeLoadedPage: Decodable {
    var cache: String
    var page: PageResult?
    var revision: String?
    var effective_image: String?
    var layout_image: String?
    var enhancement_warning: String?
    var block_id: String?
    var can_restore: Bool?
    var changed: Bool?
    var reconciliation: OCRReconciliation?
}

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

    @Published var files: [URL] = []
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
    private var presentationCache: [ReadingPresentation]?
    @Published private var typography = ChapterTypography() { didSet { presentationCache = nil } }
    private var typographyURL: URL?
    private var originalPixelSize: CGSize?
    @Published var readingLayoutError: String?
    @Published private(set) var loadingPage = false
    @Published private(set) var hasPageCacheBackup = false
    @Published private(set) var pageLoadError: String?
    @Published private(set) var enhancementWarning: String?
    @Published private(set) var pageProcessingErrors: [URL: String] = [:]
    private var readingTask: Task<Void, Never>?
    private var readingRequest = UUID()
    private var readingCache: [String: ReadingOverlayService.Reply] = [:]
    @Published var image: NSImage?
    @Published var folderName = "本地漫画"
    @Published var busy = false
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
    @Published var processingMode = "text"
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
    private var layoutImage: URL?
    var srSettings: [String: Any] { ["engine": srEngine, "target": srTarget, "axis": srAxis, "preset": srPreset] }
    func changeEnhancement() {
        guard cropSession == nil else { return }
        if srEngine == "metalfx" { srPreset = "standard" }
        error = nil; srStatus = ""
        page = nil; cacheURL = nil; pageRevision = nil; effectiveImage = nil; layoutImage = nil
        image = selected.flatMap { NSImage(contentsOf: $0) }
        reloadPage(updateMessage: true)
        Task {
            struct Backend: Decodable { var engine: String; var available: Bool; var presets: [String]; var reason: String }
            struct Capabilities: Decodable { var backends: [Backend] }
            do {
                let data = try await nativeCore.request("sr_capabilities")
                let backends = try JSONDecoder().decode(Capabilities.self, from: data).backends
                let names = ["metalfx": "MetalFX", "realcugan": "Real-CUGAN"]
                let presets = ["standard": "标准", "conservative": "保守", "denoise": "降噪"]
                srStatus = backends.map { backend in
                    let name = names[backend.engine] ?? backend.engine
                    return name + (backend.available
                        ? "：可用（" + backend.presets.map { presets[$0] ?? $0 }.joined(separator: "、") + "）"
                        : "：尚未准备，请检查本地增强组件")
                }.joined(separator: "\n")
            } catch { srStatus = error.localizedDescription }
        }
    }
    @Published var availableModels: [String] = ["qwen3:4b"]
    @Published var connection = TranslationConnection(provider: "ollama", baseURL: TranslationConnection.defaultURL("ollama"), apiKey: "")
    @Published var showConnectionSettings = false
    @Published var connectionError: String?
    @Published var engineReady = false
    @Published private(set) var releasingModel = false
    @Published private(set) var modelReleaseNotice: String?
    @Published private(set) var modelReleaseError: String?
    private struct ModelRelease {
        let connection: TranslationConnection
        let model: String
        let explicit: Bool
    }
    private var failedModelRelease: ModelRelease?
    private var modelReleaseTask: Task<Void, Never>?
    private var modelReleaseRequest = UUID()
    private var shuttingDown = false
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
    private var task: Task<Void, Never>?
    private var cropPreviews: [UUID: Task<Void, Never>] = [:]
    private var pageTask: Task<Void, Never>?
    private var pageRequest = UUID()
    private var operationRequest = UUID()
    private var pageRevision: String?
    var displayedPageRevision: String? { pageRevision }
    private var modelTimer: Timer?
    private var cacheURL: URL?
    var editCacheIdentity: String? { cacheURL?.path }
    var frameEditIdentity: String? { editCacheIdentity.map { $0 + "|" + (pageRevision ?? "") } }
    private var started = false
    @Published private var folderRequest: UUID?
    var openingFolder: Bool { folderRequest != nil }
    private var connectionRequest: UUID?
    private var sessionKeys: [String: String] = [:]
    private let connectionConfigStore: TranslationLocalConfigStore
    var connectionConfigURL: URL { connectionConfigStore.url }
    private let defaults: UserDefaults
    private var localConfiguration: TranslationLocalConfiguration
    private(set) var configurationLoadError: String?
    private var localOllamaProbes: Set<UUID> = []
    let root: URL
    private let runtimeRoot: URL?
    var platformRoot: URL { root.appendingPathComponent("macos") }
    var samplesDirectory: URL { root.appendingPathComponent("samples", isDirectory: true) }
    let cacheDir: URL
    private lazy var nativeCore: NativeCoreService = {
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

    func chapterReviewPage(_ image: URL, mode: String, confirming item: ChapterReviewIssue? = nil,
                           revision: String? = nil) async throws -> ChapterReviewPage {
        var values: [String: Any] = ["image": image.path, "mode": mode, "super_resolution": srSettings]
        if let item {
            values["block_id"] = item.block_id
            values["signature"] = item.signature
            if let revision { values["expected_revision"] = revision }
        }
        let data = try await nativeCore.request(item == nil ? "proofread_page" : "confirm_proofread_item", values: values)
        return try JSONDecoder().decode(ChapterReviewPage.self, from: data)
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

    func savedConnection(_ provider: String) -> TranslationConnection {
        var config = localConfiguration.savedConnection(provider)?.connection
            ?? TranslationConnection(provider: provider, baseURL: TranslationConnection.defaultURL(provider), apiKey: "")
        if let cached = sessionKeys[config.identity] { config.apiKey = cached }
        return config
    }

    func hasRememberedKey(_ config: TranslationConnection) -> Bool {
        guard let saved = localConfiguration.savedConnection(config.provider),
              saved.connection.identity == config.identity else { return false }
        return !saved.apiKey.isEmpty
    }

    func savedModel(provider: String, baseURL: String) -> String {
        guard let saved = localConfiguration.savedConnection(provider), saved.baseURL == baseURL else { return "" }
        return saved.model
    }

    private func persistModel(_ value: String) throws {
        if let configurationLoadError { throw ConnectionError(configurationLoadError) }
        let updated = localConfiguration.updatingModel(value, for: connection)
        guard updated != localConfiguration else { return }
        try connectionConfigStore.save(updated)
        localConfiguration = updated
    }

    func chooseModel(_ value: String) {
        guard !shuttingDown, !busy, availableModels.contains(value), value != model else { return }
        do {
            try persistModel(value)
            releaseModelIfChanging(to: connection, model: value)
            model = value
            defaults.set(value, forKey: "translationModel." + connection.identity)
        } catch { connectionError = error.localizedDescription }
    }

    private func releaseModelIfChanging(to next: TranslationConnection, model nextModel: String) {
        guard connection.identity != next.identity || model != nextModel else { return }
        modelReleaseNotice = nil
        guard !model.isEmpty else { return }
        enqueueModelRelease(ModelRelease(connection: connection, model: model, explicit: false))
    }

    func releaseCurrentModel() {
        guard !shuttingDown, !busy, !releasingModel, !model.isEmpty else { return }
        enqueueModelRelease(ModelRelease(connection: connection, model: model, explicit: true))
    }

    func retryModelRelease() {
        guard !shuttingDown, !busy, !releasingModel, let failedModelRelease else { return }
        enqueueModelRelease(failedModelRelease)
    }

    private func enqueueModelRelease(_ target: ModelRelease) {
        let previous = modelReleaseTask
        let request = UUID()
        modelReleaseRequest = request
        releasingModel = true
        modelReleaseNotice = nil
        let config = target.connection
        let values: [String: Any] = ["provider": config.provider, "base_url": config.baseURL,
                                     "key": config.apiKey, "model": target.model]
        // Explicit actions are admitted only while idle. Submit now so even
        // an immediate Quit reaches Rust after this request.
        let explicitReply = target.explicit ? nativeCore.submitExplicitUnload(values) : nil
        modelReleaseTask = Task {
            await previous?.value
            defer {
                if request == modelReleaseRequest { releasingModel = false; modelReleaseTask = nil }
            }
            do {
                if let explicitReply {
                    struct Reply: Decodable { let released: Bool }
                    var iterator = explicitReply.makeAsyncIterator()
                    guard let data = try await iterator.next() else { throw CancellationError() }
                    let released = try JSONDecoder().decode(Reply.self, from: data).released
                    modelReleaseNotice = released ? "已释放「\(target.model)」，下次翻译时会重新加载。" : "「\(target.model)」当前未加载。"
                } else {
                    _ = try await nativeCore.requestIfRunning("unload_model", values: values)
                }
                if failedModelRelease?.connection.identity == config.identity, failedModelRelease?.model == target.model {
                    failedModelRelease = nil
                    modelReleaseError = nil
                }
            } catch {
                failedModelRelease = target
                modelReleaseError = "释放 \(config.name) 模型「\(target.model)」失败：\(error.localizedDescription)"
            }
        }
    }

    func chooseProcessingMode(_ value: String) {
        guard cropSession == nil, !busy, ["text", "vision"].contains(value), value != "vision" || connection.provider == "omlx" else { return }
        processingMode = value
        defaults.set(value, forKey: "processingMode")
        if value == "vision", availableModels.contains("Qwen3.8-27B-Uncensored-MLX-4bit") {
            chooseModel("Qwen3.8-27B-Uncensored-MLX-4bit")
        }
        if let selected { select(selected) }
    }

    func applyConnection(_ config: TranslationConnection, model: String, models: [String], rememberKey: Bool) throws {
        guard cropSession == nil, !shuttingDown, !busy else { throw ConnectionError("请等待当前任务结束后再切换接口。") }
        guard models.contains(model) else { throw ConnectionError("请先获取并选择一个模型。") }
        if let configurationLoadError { throw ConnectionError(configurationLoadError) }
        let config = try config.normalized()
        let updated = try localConfiguration.applying(config, model: model, rememberKey: rememberKey)
        try connectionConfigStore.save(updated)
        releaseModelIfChanging(to: config, model: model)
        localConfiguration = updated
        sessionKeys[config.identity] = config.apiKey
        connectionRequest = nil
        connection = config
        availableModels = models
        self.model = model
        connectionError = nil
        engineReady = true
        defaults.set(config.provider, forKey: "translationProvider")
        defaults.set(config.baseURL, forKey: "translationURL." + config.provider)
        defaults.set(model, forKey: "translationModel." + config.identity)
        if config.provider != "omlx", processingMode == "vision" { chooseProcessingMode("text") }
        message = "已连接 " + config.name + " · " + model
        releaseUnusedLocalOllama()
    }

    func startup() {
        guard !started else { return }
        started = true
        startEngine()
        modelTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in _ = await self?.refreshModels() }
        }
        if let folder = defaults.string(forKey: "folder") {
            // Older releases stored the full path to the copy of Koma.app that was last opened.
            let sampleSuffix = ".app/Contents/Resources/" + root.lastPathComponent + "/samples"
            let bundledSample = runtimeRoot != nil && (folder == "samples" || folder.hasSuffix(sampleSuffix))
            let url = bundledSample ? samplesDirectory : URL(fileURLWithPath: folder)
            loadFolder(url, restore: true)
        }
    }

    func discoverModels(_ config: TranslationConnection, allowLocalStart: Bool,
                        requireCurrentConnection: Bool = false) async throws -> [String] {
        let probe = UUID()
        let mayStartLocal = allowLocalStart && config.provider == "ollama" && config.apiKey.isEmpty
            && config.baseURL == TranslationConnection.defaultURL("ollama")
        if mayStartLocal { localOllamaProbes.insert(probe) }
        var completed = false
        defer {
            localOllamaProbes.remove(probe)
            if mayStartLocal && (!completed || Task.isCancelled) { releaseUnusedLocalOllama() }
        }
        guard !requireCurrentConnection || config == connection else { throw CancellationError() }
        let ids = try await nativeModels(config, allowLocalStart: allowLocalStart)
        try Task.checkCancellation()
        guard !requireCurrentConnection || config == connection else { throw CancellationError() }
        completed = true
        return ids
    }

    func releaseUnusedLocalOllama() {
        guard !usesLocalOllama, !shuttingDown else { return }
        let release = modelReleaseTask
        Task {
            await release?.value
            guard !shuttingDown, !usesLocalOllama, localOllamaProbes.isEmpty else { return }
            _ = try? await nativeCore.requestIfRunning("release_engine")
        }
    }

    private var usesLocalOllama: Bool {
        connection.provider == "ollama" && connection.baseURL == TranslationConnection.defaultURL("ollama")
    }

    private func nativeModels(_ connection: TranslationConnection, allowLocalStart: Bool = false) async throws -> [String] {
        struct Models: Decodable { var models: [String] }
        let data = try await nativeCore.request("models", values: ["provider": connection.provider,
            "base_url": connection.baseURL, "key": connection.apiKey, "allow_local_start": allowLocalStart])
        return try JSONDecoder().decode(Models.self, from: data).models
    }

    func startEngine() {
        Task { _ = await refreshModels(allowLocalStart: true) }
    }

    func refreshModels(allowLocalStart: Bool = false) async -> Bool {
        guard configurationLoadError == nil else {
            connectionError = configurationLoadError
            engineReady = false
            return false
        }
        guard !shuttingDown, !busy, connectionRequest == nil else { return engineReady }
        let snapshot = connection
        let request = UUID()
        connectionRequest = request
        defer { if request == connectionRequest { connectionRequest = nil } }
        do {
            let models = try await discoverModels(snapshot, allowLocalStart: allowLocalStart, requireCurrentConnection: true)
            guard request == connectionRequest, snapshot == connection, !busy else { return false }
            let selectedModel = models.contains(model) ? model : (models.first ?? "")
            if !selectedModel.isEmpty { try persistModel(selectedModel) }
            releaseModelIfChanging(to: connection, model: selectedModel)
            availableModels = models
            model = selectedModel
            if !model.isEmpty { defaults.set(model, forKey: "translationModel." + connection.identity) }
            engineReady = !models.isEmpty
            connectionError = models.isEmpty ? "连接成功，但服务没有返回可用模型。" : nil
            return engineReady
        } catch {
            guard request == connectionRequest, snapshot == connection, !busy else { return false }
            engineReady = false
            connectionError = error.localizedDescription
            return false
        }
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

    func reloadPage(updateMessage: Bool = false, useOriginalImage: Bool = false, retryChangedRevision: Bool = true) {
        guard cropSession == nil else { return }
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
                hasPageCacheBackup = result.can_restore == true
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
                self.error = detail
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

    private var typographyPageKey: String? {
        guard let selected, let cacheURL else { return nil }
        return ChapterTypography.pageKey(image: selected, cache: cacheURL)
    }

    var chapterTypography: ReadingTextStyle { typography.defaults }

    func typographyOverride(for block: TextBlock) -> ReadingTextStyle {
        guard let page, let key = typographyPageKey else { return ReadingTextStyle() }
        return typography.override(for: block, on: page, key: key)
    }

    func resolvedTypography(for block: TextBlock) -> ReadingTextStyle {
        guard let page, let key = typographyPageKey else { return chapterTypography }
        return typography.resolved(for: block, on: page, key: key)
    }

    func actualTypeset(for block: TextBlock) -> ReadingTypeset? {
        readingPresentations.first { $0.region.block_ids.contains(block.id) }?.layout(for: block.id)
    }

    private func typesettingScale(_ page: PageResult) -> CGSize {
        guard let size = originalPixelSize else { return CGSize(width: 1, height: 1) }
        return CGSize(width: Double(page.width) / size.width, height: Double(page.height) / size.height)
    }

    func editingFrame(for block: TextBlock, in region: ReadingRegion, page: PageResult) -> CGRect? {
        let scale = typesettingScale(page)
        if let value = typographyOverride(for: block).textFrame {
            return value.applying(CGAffineTransform(scaleX: scale.width, y: scale.height))
        }
        if let slot = ReadingLayout.memberSlot(for: block.id, region: region) { return slot }
        if let run = readingPresentations.first(where: { $0.id == region.id })?.runs.first(where: { $0.blockIDs.contains(block.id) }) {
            let layout: ReadingTypeset?
            if run.blockIDs.count == 1 { layout = run.layout }
            else {
                let members = run.blockIDs.compactMap { id in page.blocks.first { $0.id == id } }
                layout = ReadingRun.paragraphs(of: run.layout, members: members)?.first { $0.blockIDs == [block.id] }?.layout
            }
            if let layout {
                let visible = layout.bounds.insetBy(dx: -layout.fontSize * 0.4, dy: -layout.fontSize * 0.4)
                return region.block_ids.count == 1 ? (region.rectangle ?? visible).union(visible) : visible
            }
        }
        if region.block_ids.count == 1 { return region.rectangle }
        guard block.box.count == 4, block.box.allSatisfy(\.isFinite) else { return nil }
        return CGRect(x: block.box[0], y: block.box[1], width: block.box[2] - block.box[0], height: block.box[3] - block.box[1])
    }

    private func originalFrame(_ frame: CGRect, page: PageResult) -> CGRect {
        let scale = typesettingScale(page)
        return frame.applying(CGAffineTransform(scaleX: 1 / scale.width, y: 1 / scale.height))
    }

    func previewFrame(_ frame: CGRect, for block: TextBlock, in region: ReadingRegion) -> ReadingPresentation? {
        guard let page, let key = typographyPageKey else { return nil }
        var styles = typography.styles(for: page, key: key)
        styles[block.id, default: ReadingTextStyle()].textFrame = originalFrame(frame, page: page)
        let scale = typesettingScale(page)
        return ReadingLayout.presentations(page: page, regions: [region], styles: styles,
                                          sourcePixelScale: scale.width, sourceYScale: scale.height).first
    }

    // Several individually overflowing translations can share a single repair. Allow
    // fixing them one by one, but never show that repair until all members actually fit.
    func canStageFrame(_ frame: CGRect, for block: TextBlock, sharing region: ReadingRegion) -> Bool {
        var member = region
        member.block_ids = [block.id]
        member.member_slots = nil
        return previewFrame(frame, for: block, in: member) != nil
    }

    @discardableResult func setTextFrame(_ frame: CGRect?, for block: TextBlock) -> Bool {
        guard let page, let key = typographyPageKey,
              page.blocks.contains(where: { $0.id == block.id && $0.box == block.box }) else { return false }
        let value = frame.map { originalFrame($0, page: page) }
        guard typographyOverride(for: block).textFrame != value else { return true }
        return saveTypography {
            var override = $0.override(for: block, on: page, key: key)
            override.textFrame = value
            $0.set(override, for: block, on: page, key: key)
        }
    }

    func setTypographyOverride(_ style: ReadingTextStyle, for block: TextBlock) {
        guard let page, let key = typographyPageKey, typographyOverride(for: block) != style,
              page.blocks.contains(where: { $0.id == block.id && $0.box == block.box }) else { return }
        saveTypography { $0.set(style, for: block, on: page, key: key) }
    }

    func resetTypographyOverride(for block: TextBlock) {
        setTypographyOverride(ReadingTextStyle(textFrame: typographyOverride(for: block).textFrame), for: block)
    }

    @discardableResult func setChapterTypography(_ style: ReadingTextStyle) -> Bool {
        guard chapterTypography != style else { return true }
        return saveTypography { $0.defaults = style }
    }

    @discardableResult private func saveTypography(_ change: (inout ChapterTypography) -> Void) -> Bool {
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

    func reflowCurrentPageTypography() {
        guard !busy, !openingFolder, page != nil, readingRegions != nil else { return }
        presentationCache = nil
        displayMode = 2
        let missing = unreadableOverlayCount
        message = missing == 0 ? "已按现有译文重排本页" : "已重排本页 · \(missing) 处无法回填，已保留原图"
    }

    var unreadableOverlayCount: Int {
        guard let page else { return 0 }
        let shown = Set(readingPresentations.flatMap { $0.region.block_ids })
        return page.blocks.filter { $0.needsReadingOverlay && !shown.contains($0.id) && readingPreserved[$0.id] == nil }.count
    }

    private func prepareReadingRegions(cache: URL, useOriginalImage: Bool = false, retryChangedRevision: Bool = true) {
        guard let layoutImage, let revision = pageRevision else { return }
        let key = cache.path + ":" + revision
        if let saved = readingCache[key] { readingRegions = saved.regions; readingPreserved = saved.preserved ?? [:]; return }
        let request = readingRequest, selected = self.selected
        readingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let regions = try await ReadingOverlayService.load(service: nativeCore, image: layoutImage, cache: cache, revision: revision)
                guard !Task.isCancelled, request == readingRequest else { return }
                if readingCache.count >= 16 { readingCache.removeAll() }
                readingCache[key] = regions
                readingRegions = regions.regions
                readingPreserved = regions.preserved ?? [:]
            } catch {
                guard !Task.isCancelled, request == readingRequest, selected == self.selected, revision == pageRevision else { return }
                if retryChangedRevision, (error as? NativeCoreService.Failure)?.code == "page_revision_changed" {
                    // A new checkpoint landed between the page and overlay requests.
                    reloadPage(useOriginalImage: useOriginalImage, retryChangedRevision: false)
                    return
                }
                readingLayoutError = "回填失败：\(error.localizedDescription)"
            }
        }
    }

    func move(_ offset: Int) {
        guard let selected, let i = files.firstIndex(of: selected), files.indices.contains(i + offset) else { return }
        select(files[i + offset])
    }

    func saveEdit(id: String, source: String, translation: String, completion: ((Bool) -> Void)? = nil) {
        guard let block = page?.blocks.first(where: { $0.id == id }) else {
            completion?(false)
            return
        }
        var edit = ReaderEditDraft(block: block)
        edit.source = source
        edit.translation = translation
        let savedTranslation = edit.savedTranslation
        editBlock(id: id, fields: [
            "source": source, "translation": savedTranslation,
            "edited": !savedTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "error": "", "vision_source": "", "quality_warnings": []],
            status: edit.sourceChanged && savedTranslation.isEmpty ? "日文已修改，旧译文已清除；点击翻译生成新译文" : "修改已保存", completion: completion)
    }

    func setPreserveBubble(_ keep: Bool, id: String) {
        guard let block = page?.blocks.first(where: { $0.id == id }), block.keepsOriginal != keep else { return }
        let status = keep ? "已保留整个对话框" : "已恢复这个对话框的翻译"
        let selected = self.selected
        editBlock(id: id, fields: ["keep_original": keep], status: status) { succeeded in
            guard succeeded, self.selected == selected else { return }
            self.displayMode = 2
            if !keep, let updated = self.page?.blocks.first(where: { $0.id == id }),
               updated.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !updated.error.isEmpty {
                self.message += "，可点击「重新翻译」生成译文"
            }
        }
    }

    func confirmOCR(_ id: String) {
        editBlock(id: id, fields: ["ocr_confirmed": true],
                  status: "已确认为文字，可编辑或重新翻译", completion: nil)
    }

    private func editBlock(id: String, fields: [String: Any], status: String, completion: ((Bool) -> Void)?) {
        guard !busy, !openingFolder, !preparingImage, let cacheURL, let revision = pageRevision else {
            completion?(false)
            return
        }
        let selected = self.selected
        let request = pageRequest
        let layoutImage = self.layoutImage
        busy = true; error = nil; queueTotal = 0; queueDone = 0
        task = Task {
            defer { busy = false; task = nil }
            do {
                var values: [String: Any] = ["cache": cacheURL.path, "block_id": id, "values": fields, "revision": revision]
                if let layoutImage { values["image"] = layoutImage.path }
                let data = try await nativeCore.request("edit", values: values)
                let result = try JSONDecoder().decode(NativeLoadedPage.self, from: data)
                if self.selected == selected, request == pageRequest {
                    pageTask?.cancel()
                    pageRequest = UUID()
                    loadingPage = false
                    resetReadingRegions()
                    pageRevision = result.revision
                    page = result.page
                    prepareReadingRegions(cache: cacheURL)
                } else if self.selected == selected {
                    // A round trip may have loaded this page before the edit committed.
                    // Ask for the current view's image, cache and revision together.
                    reloadPage()
                }
                message = status
                completion?(true)
            } catch is CancellationError {
                if self.selected == selected { reloadPage() }
                message = "已停止保存"
                completion?(false)
            } catch {
                self.error = "保存失败：\(error.localizedDescription)"
                completion?(false)
            }
        }
    }

    var canBeginCrop: Bool {
        !shuttingDown && !busy && !openingFolder && !preparingImage && !loadingPage
            && cacheURL != nil && selected != nil && cropSession == nil
    }

    func beginCrop() {
        guard canBeginCrop, let selected, let cacheURL, let original = NSImage(contentsOf: selected),
              let canvas = page.map({ CGSize(width: $0.width, height: $0.height) }) ?? ChapterTypography.originalSize(at: selected) else { return }
        cropSession = ReaderCropSession(image: selected, cache: cacheURL, revision: pageRevision,
                                        original: original, canvas: canvas)
        error = nil
    }

    func cancelCrop() {
        guard let session = cropSession, !session.applying else { return }
        for preview in cropPreviews.values { preview.cancel() }
        cropPreviews.removeAll()
        cropSession = nil
    }

    func dismissCropReview() {
        let reload = cropSession?.outdated == true
        cancelCrop()
        if reload { reloadPage(updateMessage: true) }
    }

    func activateCrop(_ id: UUID) {
        guard cropSession?.applying == false else { return }
        cropSession?.activeID = id
        cropSession?.replacingID = nil
    }

    func removeCrop(_ id: UUID) {
        guard var session = cropSession, !session.applying else { return }
        cropPreviews.removeValue(forKey: id)?.cancel()
        session.patches.removeAll { $0.id == id }
        if session.activeID == id { session.activeID = session.patches.last?.id }
        if session.replacingID == id { session.replacingID = nil }
        session.issue = nil
        cropSession = session
    }

    func reselectCrop(_ id: UUID) {
        guard var session = cropSession, !session.applying, !session.outdated else { return }
        session.activeID = id
        session.replacingID = id
        session.issue = nil
        cropSession = session
    }

    func selectCrop(_ box: [Int]) {
        guard var session = cropSession, !session.applying, !session.outdated,
              let rect = ReaderCropSession.rect(box.map(Double.init)) else { return }
        let blocks = page?.blocks ?? []
        let covered = ReaderCropSession.coveredBlocks(rect, blocks: blocks)
        if ReaderCropSession.needsSplit(rect, covered: covered) {
            session.scope = rect
            session.scopeTargets = covered.map(\.id)
            session.scopeID = UUID()
            session.issue = nil
            cropSession = session
            return
        }

        let candidates = ReaderCropSession.candidates(for: rect, blocks: blocks)
        let suggested = candidates.count == 1 ? candidates.first : nil
        let id = session.replacingID ?? UUID()
        let patch = ReaderCropPatch(id: id, box: rect, target: suggested?.target,
                                    placement: suggested?.placement ?? (candidates.isEmpty ? .new : .prepend),
                                    candidates: candidates, overlaps: covered.map(\.id))
        if let index = session.patches.firstIndex(where: { $0.id == id }) {
            session.patches[index] = patch
        } else {
            session.patches.append(patch)
        }
        // An earlier confirmation concerned other geometry. Recheck both sides
        // when a fresh rectangle crosses a staged selection.
        for index in session.patches.indices where session.patches[index].id != id
            && ReaderCropSession.overlap(rect, session.patches[index].box) >= 0.20 {
            session.patches[index].overlapConfirmed = false
        }
        session.activeID = id
        session.replacingID = nil
        session.issue = nil
        cropSession = session
        retryCrop(id)
    }

    private func cropRequest(_ session: ReaderCropSession) -> [String: Any] {
        var values: [String: Any] = ["image": session.image.path, "cache": session.cache.path]
        if let revision = session.revision { values["revision"] = revision }
        return values
    }

    func retryCrop(_ id: UUID) {
        guard let session = cropSession, !session.outdated, !session.applying,
              let index = session.patches.firstIndex(where: { $0.id == id }) else { return }
        let rect = session.patches[index].box
        let box = [Int(rect.minX), Int(rect.minY), Int(rect.maxX), Int(rect.maxY)]
        var values = cropRequest(session)
        values["box"] = box
        cropPreviews[id]?.cancel()
        cropSession?.patches[index].loading = true
        cropSession?.patches[index].error = nil
        cropPreviews[id] = Task {
            defer { if !Task.isCancelled { cropPreviews.removeValue(forKey: id) } }
            do {
                struct Preview: Decodable { let source: String; let box: [Int]; let revision: String? }
                let data = try await nativeCore.request("ocr_crop_preview", values: values)
                let result = try JSONDecoder().decode(Preview.self, from: data)
                guard !Task.isCancelled, cropSession?.id == session.id,
                      let current = cropSession?.patches.firstIndex(where: { $0.id == id }) else { return }
                cropSession?.patches[current].loading = false
                guard result.revision == session.revision, result.box == box else {
                    cropSession?.outdated = true
                    cropSession?.issue = "识别结果与选区版本不一致，请重新载入本页。"
                    return
                }
                cropSession?.patches[current].source = result.source
            } catch {
                guard !Task.isCancelled, cropSession?.id == session.id,
                      let current = cropSession?.patches.firstIndex(where: { $0.id == id }) else { return }
                cropSession?.patches[current].loading = false
                if (error as? NativeCoreService.Failure)?.code == "page_revision_changed" {
                    cropSession?.outdated = true
                    cropSession?.issue = "本页已有其他修改。可以先复制补字草稿，再关闭并重新载入。"
                } else {
                    cropSession?.patches[current].error = "识别失败，可重试、重框或手动输入日文。"
                }
            }
        }
    }

    func canSaveCrop(workspace: ReaderWorkspaceState) -> Bool {
        guard !busy, let session = cropSession, !session.applying, !session.outdated, !session.patches.isEmpty,
              session.replacingID == nil, selected == session.image, cacheURL == session.cache,
              pageRevision == session.revision else { return false }
        return session.patches.allSatisfy { patch in
            guard !patch.loading, !patch.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !session.hasDuplicateBox(patch),
                  (patch.overlaps.isEmpty && !session.patchConflict(patch)) || patch.overlapConfirmed else { return false }
            if patch.placement == .new { return patch.target == nil }
            guard let block = page?.blocks.first(where: { $0.id == patch.target && !$0.keepsOriginal }) else { return false }
            let key = ReaderDraftKey(cache: session.cache.path, blockID: block.id)
            return !workspace.draft(for: key, block: block).changed
        }
    }

    func saveCrop(workspace: ReaderWorkspaceState) {
        guard canSaveCrop(workspace: workspace), let session = cropSession else { return }
        var values = cropRequest(session)
        values["selections"] = session.selections
        cropSession?.issue = nil
        cropSession?.applying = true
        busy = true
        task = Task {
            defer { busy = false; task = nil }
            do {
                let data = try await nativeCore.request("ocr_crop_apply_batch", values: values)
                let result = try JSONDecoder().decode(NativeLoadedPage.self, from: data)
                cropSession = nil
                guard selected == session.image, cacheURL == session.cache else { return }
                if let id = result.block_id { selectedBlock = id }
                pageTask?.cancel()
                pageRequest = UUID()
                loadingPage = false
                resetReadingRegions()
                pageRevision = result.revision
                page = result.page
                displayMode = session.selections.allSatisfy { $0["translation"] == nil } ? 1 : 2
                prepareReadingRegions(cache: session.cache)
                message = "已保存 " + String(session.patches.count) + " 处补字"
            } catch {
                cropSession?.applying = false
                if (error as? NativeCoreService.Failure)?.code == "page_revision_changed" {
                    cropSession?.outdated = true
                    cropSession?.issue = "本页已有其他修改。可以先复制补字草稿，再关闭并重新载入。"
                } else {
                    cropSession?.issue = "保存失败：" + error.localizedDescription
                }
            }
        }
    }

    func retryBlock(_ id: String) {
        guard !busy, page?.blocks.contains(where: { $0.id == id && !$0.keepsOriginal && !$0.needsOCRReview }) == true else { return }
        run(operation: "translate", blockID: id)
    }

    func pageCacheChange(_ kind: PageCacheChange.Kind) -> PageCacheChange? {
        guard !shuttingDown, !busy, !openingFolder, !preparingImage, !loadingPage,
              cropSession == nil, page != nil, let selected, let cacheURL, let pageRevision,
              kind == .refresh || hasPageCacheBackup else { return nil }
        return PageCacheChange(kind: kind, image: selected, cache: cacheURL,
                               revision: pageRevision, mode: processingMode)
    }

    func changePageCache(_ change: PageCacheChange, didCommit: @escaping () -> Void) {
        guard pageCacheChange(change.kind) == change else {
            error = "本页或处理状态已变化，请重新打开菜单。"
            return
        }
        let restoring = change.kind == .restore
        let filename = change.image.lastPathComponent
        var values: [String: Any] = [
            "image": change.image.path, "cache": change.cache.path, "revision": change.revision, "mode": change.mode
        ]
        if !restoring { values["super_resolution"] = srSettings }
        busy = true; error = nil; queueTotal = 0; queueDone = 0
        message = restoring ? "正在恢复「\(filename)」的缓存…" : "正在重新识别「\(filename)」的日文…"
        task = Task {
            defer { busy = false; task = nil }
            @MainActor func stillViewingPage() -> Bool {
                !shuttingDown && selected == change.image && processingMode == change.mode
            }
            do {
                let data = try await nativeCore.request(change.kind.rawValue, values: values)
                let result = try JSONDecoder().decode(NativeLoadedPage.self, from: data)
                guard let updatedPage = result.page, let revision = result.revision,
                      URL(fileURLWithPath: result.cache) == change.cache else {
                    throw NativeCoreService.Failure(message: "处理服务返回了无效的页面结果。")
                }
                if result.changed == false {
                    if stillViewingPage() { hasPageCacheBackup = result.can_restore == true }
                    message = restoring ? "「\(filename)」的上一版缓存与当前结果一致"
                        : "已重新识别「\(filename)」，结果与当前缓存一致"
                    if let counts = result.reconciliation { message += " · " + counts.summary }
                    return
                }
                didCommit()
                pageProcessingErrors.removeValue(forKey: change.image)
                if stillViewingPage() {
                    blockSelection = .awaitingPage
                    pageRevision = revision
                    page = updatedPage
                    if restoring {
                        displayMode = updatedPage.blocks.contains(where: \.needsReadingOverlay) ? 2 : 1
                    }
                    reloadPage()
                }
                message = restoring ? "已恢复「\(filename)」的缓存，恢复前的结果已备份"
                    : "已重新识别「\(filename)」，可恢复上一版"
                if let counts = result.reconciliation { message += " · " + counts.summary }
            } catch is CancellationError {
                if stillViewingPage() { reloadPage() }
                message = "已停止处理「\(filename)」的缓存"
            } catch {
                if stillViewingPage() { reloadPage() }
                let action = restoring ? "恢复缓存失败" : "重新识别失败"
                self.error = "「\(filename)」\(action)：\(error.localizedDescription)"
                message = action
            }
        }
    }

    var chapterCacheRefresh: ChapterCacheRefresh? {
        guard !shuttingDown, !loadingPage, canEnhanceChapter else { return nil }
        return ChapterCacheRefresh(folder: folderName, pages: files, mode: processingMode)
    }

    func refreshChapterCache(_ refresh: ChapterCacheRefresh, protectedCaches: Set<String>,
                             didReplaceCache: @escaping (String) -> Void) {
        guard chapterCacheRefresh == refresh else {
            error = "文件夹或处理状态已变化，请重新打开菜单。"
            return
        }
        runQueue(refresh.pages, operation: "refresh_chapter_ocr", options: [
            "mode": refresh.mode, "protected_caches": protectedCaches.sorted()
        ], didReplaceCache: didReplaceCache)
    }

    private func chapterRefreshSummary(_ pages: [[String: Any]]) -> String {
        let statuses = pages.compactMap { $0["status"] as? String }
        let count = { (status: String) in statuses.count { $0 == status } }
        let changed = count("changed")
        let skipped = count("skipped")
        let protected = pages.count { $0["reason"] as? String == "unsaved_draft" }
        let uncached = pages.count { $0["reason"] as? String == "no_cache" }
        var parts = ["已更新 \(changed) 页"]
        if count("unchanged") > 0 { parts.append("\(count("unchanged")) 页结果一致") }
        let counts = pages.compactMap { $0["reconciliation"] as? [String: Int] }
        if !counts.isEmpty {
            let total = counts.reduce(OCRReconciliation(retained: 0, needs_review: 0)) { sum, row in
                OCRReconciliation(retained: sum.retained + (row["retained"] ?? 0),
                                  needs_review: sum.needs_review + (row["needs_review"] ?? 0))
            }
            parts.append(total.summary)
        }
        if skipped > 0 { parts.append("跳过 \(skipped) 页") }
        if protected > 0 { parts.append("\(protected) 页有未保存的对白修改") }
        if uncached > 0 { parts.append("\(uncached) 页没有旧缓存") }
        if count("duplicate") > 0 { parts.append("\(count("duplicate")) 页共用已检查的缓存") }
        if count("failed") > 0 { parts.append("\(count("failed")) 页失败") }
        return parts.joined(separator: " · ")
    }

    func run(operation: String = "both", batch: Bool = false, blockID: String? = nil) {
        guard cropSession == nil, !shuttingDown, !busy, !openingFolder, !preparingImage, let selected else { return }
        let jobConnection = connection
        if processingMode == "vision", operation != "ocr", jobConnection.provider != "omlx" {
            error = "重译这份视觉译文需要在接口设置中选择 oMLX 图像模型。"
            return
        }
        var options: [String: Any] = ["mode": processingMode, "model": model, "provider": jobConnection.provider,
            "base_url": jobConnection.baseURL, "key": jobConnection.apiKey]
        if batch { options["chapter"] = true }
        if let blockID {
            guard !batch, let cacheURL, let pageRevision else {
                error = "请重新载入本页，再选择要重译的对白。"
                reloadPage()
                return
            }
            options["block_id"] = blockID
            options["retry"] = true
            options["cache"] = cacheURL.path
            options["revision"] = pageRevision
        }
        defaults.set(model, forKey: "translationModel." + jobConnection.identity)
        runQueue(batch ? files : [selected], operation: operation, options: options)
    }

    var canEnhanceChapter: Bool {
        cropSession == nil && !busy && !preparingImage && folderRequest == nil && selected != nil && !files.isEmpty
    }

    func enhanceChapter() {
        guard canEnhanceChapter else { return }
        if srEngine == "off" {
            srEngine = "metalfx"
            srPreset = "standard"
            srStatus = ""
        }
        runQueue(files, operation: "enhance")
    }

    func defaultChapterExportOptions() -> ChapterExport.Options {
        ChapterExport.Options(pages: IndexSet(integersIn: 1..<(files.count + 1)),
                              folderName: (try? ChapterExport.validatedFolderName(folderName)) ?? "漫画",
                              directory: ChapterExport.defaultDirectory(project: runtimeRoot ?? root, defaults: defaults))
    }

    var chapterExportEnhancement: ChapterExport.Enhancement {
        .init(engine: srEngine, target: srTarget, axis: srAxis, preset: srPreset)
    }

    func checkChapterExportPage(_ image: URL, source: ExportSource,
                                enhancement: ChapterExport.Enhancement, allowModelWork: Bool = false) async throws -> ExportPageCheck {
        guard let data = try await nativeCore.requestIfRunning("export_preflight", values: [
            "image": image.path, "mode": source.rawValue, "super_resolution": enhancement.settings
        ]) else {
            throw NativeCoreService.Failure(message: "页面服务尚未运行。请返回阅读器重新载入一页后再检查，或在这里仍尝试导出。")
        }
        var check = try JSONDecoder().decode(ExportPageCheck.self, from: data)
        if check.status == .ready {
            do {
                check.layoutIssues = try await chapterLayoutPage(image, mode: source.rawValue,
                    enhancement: enhancement, expectedFingerprint: check.fingerprint, allowModelWork: allowModelWork)
            } catch {
                try Task.checkCancellation()
                check.layoutError = error.localizedDescription
            }
        }
        return check
    }

    func chapterLayoutPage(_ image: URL, mode: String, enhancement: ChapterExport.Enhancement? = nil,
                           expectedFingerprint: String? = nil, allowModelWork: Bool = true) async throws -> [ChapterLayoutIssue] {
        try await ChapterLayoutReview.inspect(image, mode: mode, enhancement: enhancement ?? chapterExportEnhancement,
                                              typography: typography, service: nativeCore, expectedFingerprint: expectedFingerprint,
                                              allowModelWork: allowModelWork)
    }

    func exportChapter(_ options: ChapterExport.Options, reviewed: ExportReview? = nil,
                       enhancement: ChapterExport.Enhancement? = nil,
                       completion: ((ChapterExport.Outcome) -> Void)? = nil) {
        guard canEnhanceChapter else {
            completion?(.failed("请等待当前处理完成后再导出。"))
            return
        }
        func reject(_ reason: String) {
            error = reason
            completion?(.failed(reason))
        }
        guard let first = options.pages.first, let last = options.pages.last, first >= 1, last <= files.count else {
            reject("请选择第 1 页到第 \(files.count) 页之间要导出的页码。")
            return
        }
        guard options.directory.isFileURL, !options.directory.path.isEmpty,
              !options.directory.path.utf8.contains(0) else {
            reject("请选择导出文件的保存位置。")
            return
        }
        let exportFolderName: String
        do { exportFolderName = try ChapterExport.validatedFolderName(options.folderName) }
        catch { reject(error.localizedDescription); return }
        if let reviewed, reviewed.selection.pages != options.pages || !reviewed.missing.isEmpty {
            reject("所选页面与检查结果不一致，请重新检查。")
            return
        }
        let directory = options.directory.standardizedFileURL
        let isCustomDirectory = directory.path != ChapterExport.defaultDirectory(project: runtimeRoot ?? root, defaults: defaults).path
        let pages = options.pages.map { (number: $0, file: files[$0 - 1]) }
        let exportTypography = typography
        let digits = max(3, String(files.count).count)
        let mode = reviewed?.selection.source.rawValue ?? processingMode
        let enhancement = enhancement ?? chapterExportEnhancement
        let fingerprints = reviewed?.fingerprints ?? [:]

        busy = true; exportingChapter = true; error = nil; lastChapterExport = nil
        lastChapterExportOmissions = [:]
        lastExportContext = nil
        queueTotal = pages.count; queueDone = 0
        message = "正在准备导出 \(pages.count) 页漫画…"
        task = Task {
            defer { busy = false; exportingChapter = false; task = nil }
            var currentPage: (number: Int, file: URL)?
            do {
                try Task.checkCancellation()
                let staging = try ChapterExport.stage(in: directory)
                defer { try? FileManager.default.removeItem(at: staging) }
                let exportID = UUID().uuidString
                defer {
                    // A cancelled export must still release its last enhanced image.
                    Task { try? await nativeCore.request("release_export", values: ["export_id": exportID]) }
                }
                var omissions: [Int: [ChapterExport.Omission]] = [:]
                for (index, entry) in pages.enumerated() {
                    try Task.checkCancellation()
                    let input = entry.file
                    let pageNumber = entry.number
                    currentPage = entry
                    message = "正在导出第 \(pageNumber) 页（\(input.lastPathComponent)）…"
                    var values: [String: Any] = ["image": input.path, "mode": mode, "super_resolution": enhancement.settings,
                                                 "prefer_original": enhancement.preferOriginal, "export_id": exportID]
                    if let expected = fingerprints[pageNumber] { values["expected_fingerprint"] = expected }
                    let data = try await nativeCore.request("chapter_export_page", values: values)
                    try Task.checkCancellation()
                    let page = try JSONDecoder().decode(ChapterExport.Page.self, from: data)
                    let number = String(pageNumber)
                    let name = String(repeating: "0", count: digits - number.count) + number + ".png"
                    let returnedCache = page.cache.map { URL(fileURLWithPath: $0) }
                    let verifyOriginal = fingerprints[pageNumber] != nil &&
                        URL(fileURLWithPath: page.effective_image).standardizedFileURL == input.standardizedFileURL
                    if verifyOriginal && returnedCache == nil { throw CocoaError(.fileReadCorruptFile) }
                    let cache = try returnedCache ?? cacheFor(input, mode: mode)
                    let originalDigest = verifyOriginal ? cache.deletingPathExtension().lastPathComponent : nil
                    let key = ChapterTypography.pageKey(image: input, cache: cache)
                    let styles = exportTypography.styles(for: page.page, key: key)
                    let size = verifyOriginal ? nil : ChapterTypography.originalSize(at: input)
                    let scale = ChapterTypography.pixelScale(for: page.page, originalWidth: size.map { Double($0.width) })
                    let omitted = try await ChapterExport.writeWithReport(
                        page, to: staging.appendingPathComponent(name), styles: styles, sourcePixelScale: scale,
                        sourceYScale: size.map { Double(page.page.height) / $0.height }, expectedOriginalDigest: originalDigest
                    )
                    try Task.checkCancellation()
                    if !omitted.isEmpty { omissions[pageNumber] = omitted }
                    queueDone = index + 1
                }
                try Task.checkCancellation()
                currentPage = nil
                let output = try ChapterExport.finish(staging, in: directory, folderName: exportFolderName)
                lastChapterExport = output
                lastChapterExportOmissions = omissions
                lastExportContext = (files, reviewed?.selection.source ?? ExportSource(rawValue: mode) ?? .text, enhancement)
                if isCustomDirectory { ChapterExport.rememberDirectory(directory, defaults: defaults) }
                message = "已导出 \(pages.count) 张 PNG"
                let omissionCounts = omissions.mapValues(\.count)
                if !omissions.isEmpty {
                    message += " · \(omissions.count) 页共 \(omissionCounts.values.reduce(0, +)) 个文字框未回填"
                }
                completion?(.completed(directory: output, omissions: omissionCounts))
            } catch is CancellationError {
                message = "已取消导出"
                completion?(.cancelled)
            } catch let failure as NativeCoreService.Failure where failure.code == "page_revision_changed" {
                if let currentPage {
                    message = "第 \(currentPage.number) 页结果已变化，请重新核对后导出。"
                    completion?(.changed(page: currentPage.number))
                }
            } catch {
                let pageName = currentPage.map { "第 \($0.number) 页「\($0.file.lastPathComponent)」" } ?? ""
                let reason = "\(pageName)导出失败：\(error.localizedDescription)"
                self.error = reason
                message = "导出未完成"
                completion?(.failed(reason))
            }
        }
    }

    private func runQueue(_ urls: [URL], operation: String, options: [String: Any] = [:],
                          didReplaceCache: ((String) -> Void)? = nil) {
        guard cropSession == nil else { return }
        let enhancing = operation == "enhance"
        let refreshing = operation == "refresh_chapter_ocr"
        if !enhancing && !refreshing {
            for url in urls { pageProcessingErrors.removeValue(forKey: url) }
        }
        let translating = operation == "both" || operation == "translate"
        let precedingRelease = translating ? modelReleaseTask : nil
        var values = options
        let images = urls.map(\.path)
        values["images"] = images
        if !refreshing { values["operation"] = operation }
        values["super_resolution"] = srSettings
        if options["mode"] as? String == "vision", operation == "both" || operation == "translate" {
            let requested = Set(images)
            var previousImages: [String: String] = [:]
            // The chapter starts with a cover. Its image is never used as context.
            for (previous, current) in zip(files.dropFirst(), files.dropFirst(2)) where requested.contains(current.path) {
                previousImages[current.path] = previous.path
            }
            if !previousImages.isEmpty { values["previous_images"] = previousImages }
        }
        busy = true; error = nil; queueTotal = urls.count; queueDone = 0
        if enhancing { message = "正在准备整章超分…" }
        if refreshing { message = "正在检查整章的旧缓存…" }
        if precedingRelease != nil { message = "正在等待上一个模型释放…" }
        let request = UUID(); operationRequest = request
        task = Task { [self] in
            var startedImages = Set<String>()
            var phaseCaption: String?
            var refreshPages: [[String: Any]] = []
            var finishedRefreshImages = Set<String>()
            var receivedSummary = false

            @MainActor func recordRefresh(_ result: [String: Any]) {
                guard let path = result["image"] as? String, finishedRefreshImages.insert(path).inserted else { return }
                refreshPages.append(result)
                let url = URL(fileURLWithPath: path)
                switch result["status"] as? String {
                case "changed":
                    pageProcessingErrors.removeValue(forKey: url)
                    let cache = result["cache"] as? String
                    if let cache { didReplaceCache?(cache) }
                    let sameCache = cache.map { $0 == editCacheIdentity } ?? false
                    if !shuttingDown, selected == url || sameCache {
                        blockSelection = .awaitingPage
                        reloadPage()
                    }
                case "failed":
                    if let detail = result["error"] as? String { pageProcessingErrors[url] = detail }
                default: break
                }
            }

            defer {
                // No newer processing task can start while this one owns busy.
                busy = false; task = nil
                if Task.isCancelled {
                    message = refreshing ? "已停止整章重新识别 · \(chapterRefreshSummary(refreshPages))"
                        : "已停止；已完成的结果已保存"
                }
                if !shuttingDown {
                    if refreshing {
                        // A stop can arrive between the last cache write and its page event.
                        if !receivedSummary, let selected, urls.contains(selected) { reloadPage() }
                    } else if !enhancing,
                              request == operationRequest || selected.map({ startedImages.contains($0.path) }) == true {
                        reloadPage()
                    }
                }
            }
            do {
                await precedingRelease?.value
                try Task.checkCancellation()
                if translating { modelReleaseNotice = nil }
                let data = try await nativeCore.request(refreshing ? operation : "process", values: values) { [weak self] event in
                    // Rust announces a page before writing its cache. Checkpoints can
                    // arrive after Stop, or be dropped while the event channel is full.
                    if event["event"] as? String == "page_started", let path = event["image"] as? String {
                        startedImages.insert(path)
                    }
                    if refreshing, event["event"] as? String == "page_finished",
                       let page = event["page"] as? [String: Any] { recordRefresh(page) }
                    guard let self, request == operationRequest else { return }
                    switch event["event"] as? String {
                    case "chapter_phase":
                        if let start = event["index"] as? Int, let count = event["count"] as? Int {
                            let action = event["phase"] as? String == "ocr" ? "识别" : "翻译"
                            phaseCaption = "正在\(action)第 \(start + 1)–\(start + count) 页"
                            message = phaseCaption ?? ""
                        }
                    case "page_retrying":
                        if let path = event["image"] as? String {
                            message = "正在自动重试「\(URL(fileURLWithPath: path).lastPathComponent)」…"
                        }
                    case "progress":
                        if let text = event["message"] as? String {
                            message = phaseCaption.map { "\($0) · \(text)" } ?? text
                        }
                    case "page_started":
                        if let path = event["image"] as? String {
                            let action = refreshing ? "重新识别" : (enhancing ? "超分" : "处理")
                            message = "正在\(action) \(URL(fileURLWithPath: path).lastPathComponent)…"
                        }
                    case "page_finished":
                        queueDone = event["done"] as? Int ?? queueDone
                        if refreshing { break }
                        if let result = event["page"] as? [String: Any] {
                            if !enhancing, let text = result["error"] as? String,
                               let path = result["image"] as? String {
                                let url = URL(fileURLWithPath: path)
                                pageProcessingErrors[url] = text
                                if url == self.selected { self.error = text }
                            }
                            if result["image"] as? String == self.selected?.path,
                               !enhancing || result["ok"] as? Bool == true { reloadPage() }
                        }
                    default: break
                    }
                }
                try Task.checkCancellation()
                guard request == operationRequest else { return }
                let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard let pages = result?["pages"] as? [[String: Any]] else {
                    throw NativeCoreService.Failure(message: "处理服务返回了无效的页面结果。")
                }
                receivedSummary = true
                queueDone = pages.count
                if refreshing {
                    pages.forEach(recordRefresh)
                    if let first = pages.first(where: { $0["status"] as? String == "failed" }),
                       let path = first["image"] as? String, let detail = first["error"] as? String {
                        self.error = "「\(URL(fileURLWithPath: path).lastPathComponent)」重新识别失败 · \(detail)"
                    }
                    message = "整章重新识别结束 · \(chapterRefreshSummary(pages))"
                } else if enhancing {
                    let failures = pages.filter { $0["ok"] as? Bool != true }
                    let skipped = pages.filter { ($0["result"] as? [String: Any])?["skipped"] as? Bool == true }.count
                    let enhanced = pages.count - failures.count - skipped
                    let summary = "\(enhanced) 页增强就绪 · \(skipped) 页已达目标"
                    if let first = failures.first, let path = first["image"] as? String, let detail = first["error"] as? String {
                        self.error = "「\(URL(fileURLWithPath: path).lastPathComponent)」超分失败 · \(detail)"
                    }
                    message = failures.isEmpty ? "整章超分完成 · \(summary)" : "整章超分结束 · \(summary) · \(failures.count) 页失败"
                } else {
                    let failures = pages.reduce(0) { total, page in
                        total + ((page["ok"] as? Bool == true) ? ((page["result"] as? [String: Any])?["issues"] as? Int ?? 0) : 1)
                    }
                    message = failures > 0 ? "处理结束，有 \(failures) 处问题；请查看提示后重试" : "处理完成 · \(queueDone) 页 · 结果已保存到本机"
                    let retried = pages.filter { $0["retried"] as? Bool == true }.count
                    if retried > 0 { message += " · \(retried) 页经过自动重试" }
                }
            } catch is CancellationError {
                if request == operationRequest {
                    message = refreshing ? "已停止整章重新识别 · \(chapterRefreshSummary(refreshPages))"
                        : "已停止；已完成的结果已保存"
                }
            }
            catch {
                if request == operationRequest {
                    let detail = error.localizedDescription
                    if !enhancing, urls.count == 1, let url = urls.first { pageProcessingErrors[url] = detail }
                    self.error = detail
                    message = refreshing ? "整章重新识别未完成 · \(chapterRefreshSummary(refreshPages))"
                        : "处理未完成；已保存的结果保留，可重试"
                }
            }
        }
    }

    func cancel() {
        if cropSession != nil { cancelCrop(); return }
        if exportingChapter {
            message = "正在停止导出…"
            task?.cancel()
            return
        }
        if busy {
            message = "正在停止处理…"
            operationRequest = UUID()
            task?.cancel()
            // Page navigation and its overlay load belong to the reader, not the queued job.
            return
        }
        if preparingImage {
            message = "已停止前置增强；当前页使用原图"
            reloadPage(useOriginalImage: true)
            return
        }
        pageTask?.cancel(); readingTask?.cancel()
        pageRequest = UUID(); readingRequest = UUID(); preparingImage = false; loadingPage = false
    }
    private func prepareForShutdown() {
        shuttingDown = true
        for preview in cropPreviews.values { preview.cancel() }
        cropPreviews.removeAll()
        folderRequest = nil; connectionRequest = nil
        pageTask?.cancel(); readingTask?.cancel(); task?.cancel(); modelTimer?.invalidate()
    }

    func shutdown() {
        prepareForShutdown()
        nativeCore.shutdown()
    }

    func shutdownAndWait(_ completion: @escaping @Sendable () -> Void) {
        prepareForShutdown()
        nativeCore.shutdownAndWait(completion)
    }

    func shutdownAndWait() async {
        await withCheckedContinuation { done in shutdownAndWait { done.resume() } }
    }

}

@MainActor final class KomaAppDelegate: NSObject, NSApplicationDelegate {
    var reader: Reader?
    private var terminationPending = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let reader else { return .terminateNow }
        if !terminationPending {
            terminationPending = true
            reader.shutdownAndWait {
                // Quit may have entered AppKit's nested modal loop while
                // handling a main-queue callback. Reply in that loop directly.
                RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                    MainActor.assumeIsolated { sender.reply(toApplicationShouldTerminate: true) }
                }
            }
        }
        return .terminateLater
    }
}

#if !KOMA_REVIEW_HARNESS
@main struct KomaReaderApp: App {
    @NSApplicationDelegateAdaptor(KomaAppDelegate.self) private var appDelegate
    @StateObject private var reader = Reader()
    var body: some Scene {
        WindowGroup("Koma · 本地漫画翻译") {
            ContentView(reader: reader).tint(ReaderPalette.accent)
                .onAppear { appDelegate.reader = reader }
        }
            .defaultSize(width: 1280, height: 850)
            .commands {
                CommandGroup(after: .appSettings) {
                    Button("翻译接口设置…") { reader.showConnectionSettings = true }
                        .keyboardShortcut(",").disabled(reader.busy || reader.cropSession != nil)
                }
                CommandGroup(replacing: .newItem) {
                    Button("打开漫画文件夹…") { reader.chooseFolder() }.keyboardShortcut("o").disabled(reader.busy || reader.cropSession != nil)
                }
            }
    }
}
#endif
