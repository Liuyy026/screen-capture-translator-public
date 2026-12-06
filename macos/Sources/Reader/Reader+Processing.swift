import Foundation

extension Reader {
    func changeEnhancement() {
        guard cropSession == nil else { return }
        if srEngine == "metalfx" { srPreset = "standard" }
        error = nil; srStatus = ""
        reloadAfterEnhancementChange()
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
                    if stillViewingPage() { updatePageBackup(from: result) }
                    message = restoring ? "「\(filename)」的上一版缓存与当前结果一致"
                        : "已重新识别「\(filename)」，结果与当前缓存一致"
                    if let counts = result.reconciliation { message += " · " + counts.summary }
                    return
                }
                didCommit()
                recordProcessingError(nil, for: change.image)
                if stillViewingPage() {
                    reloadAfterCacheChange(applying: (updatedPage, revision, restoring))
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

    func enhanceChapter() {
        guard canEnhanceChapter else { return }
        if srEngine == "off" {
            srEngine = "metalfx"
            srPreset = "standard"
            srStatus = ""
        }
        runQueue(files, operation: "enhance")
    }

    private func runQueue(_ urls: [URL], operation: String, options: [String: Any] = [:],
                          didReplaceCache: ((String) -> Void)? = nil) {
        guard cropSession == nil else { return }
        let enhancing = operation == "enhance"
        let refreshing = operation == "refresh_chapter_ocr"
        if !enhancing && !refreshing {
            for url in urls { recordProcessingError(nil, for: url) }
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
                    recordProcessingError(nil, for: url)
                    let cache = result["cache"] as? String
                    if let cache { didReplaceCache?(cache) }
                    let sameCache = cache.map { $0 == editCacheIdentity } ?? false
                    if !shuttingDown, selected == url || sameCache {
                        reloadAfterCacheChange()
                    }
                case "failed":
                    if let detail = result["error"] as? String { recordProcessingError(detail, for: url) }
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
                if translating { dismissModelReleaseNotice() }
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
                                recordProcessingError(text, for: url)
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
                    if !enhancing, urls.count == 1, let url = urls.first { recordProcessingError(detail, for: url) }
                    self.error = detail
                    message = refreshing ? "整章重新识别未完成 · \(chapterRefreshSummary(refreshPages))"
                        : "处理未完成；已保存的结果保留，可重试"
                }
            }
        }
    }

    func cancel() {
        guard !clearingChapterCache else { return }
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
        cancelPageLoading()
    }
}
