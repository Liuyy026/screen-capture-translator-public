import Foundation

extension Reader {
    struct ChapterCacheTarget: Equatable {
        let folder: String
        let pages: [URL]
        let mode: ChapterCacheMode
        fileprivate let generation: UUID
    }

    var chapterCacheTarget: ChapterCacheTarget? {
        guard !shuttingDown, !loadingPage, canEnhanceChapter,
              let mode = ChapterCacheMode(rawValue: processingMode) else { return nil }
        return ChapterCacheTarget(folder: folderName, pages: files, mode: mode, generation: chapterCacheGeneration)
    }

    func inspectChapterCache(_ target: ChapterCacheTarget) async throws -> NativeChapterCacheReport {
        guard chapterCacheTarget == target else {
            throw NativeCoreService.Failure(message: "章节或处理状态已变化，请重新打开缓存清理。")
        }
        let images = target.pages.map(\.path)
        let data = try await nativeCore.request("inspect_chapter_cache", values: ["pages": images])
        let report = try JSONDecoder().decode(NativeChapterCacheReport.self, from: data)
        try Task.checkCancellation()
        guard chapterCacheTarget == target else {
            throw NativeCoreService.Failure(message: "章节或处理状态已变化，请重新打开缓存清理。")
        }
        if !report.errors.isEmpty {
            throw NativeCoreService.Failure(message: report.errors.joined(separator: "\n"))
        }
        guard isCompleteChapterCacheReport(report, images: images) else {
            throw NativeCoreService.Failure(message: "处理服务返回了不完整的章节缓存检查结果。")
        }
        return report
    }

    @discardableResult
    func clearChapterCache(_ target: ChapterCacheTarget, inspection: NativeChapterCacheReport,
                           modes: Set<ChapterCacheMode>, clearDisplay: Bool, protectedCaches: Set<String>,
                           didClearCache: @escaping (String) -> Void) -> Bool {
        guard chapterCacheTarget == target, modes.contains(target.mode) else {
            error = "章节或处理状态已变化，请重新打开缓存清理。"
            return false
        }
        let images = target.pages.map(\.path)
        guard inspection.errors.isEmpty, isCompleteChapterCacheReport(inspection, images: images) else {
            error = "未能完整检查整章的缓存，不能清理。请重新检查。"
            return false
        }
        guard protectedCaches.isDisjoint(with: inspection.cachePaths) else {
            error = "本章有未保存的对白修改。请先保存或撤销，再清理缓存。"
            return false
        }

        let selectedCaches = inspection.cachePaths(for: modes)
        let values: [String: Any] = [
            "pages": images, "modes": modes.map(\.rawValue).sorted(),
            "clear_display": clearDisplay, "expected_hashes": inspection.pages.compactMap(\.sourceHash)
        ]
        clearingChapterCache = true; busy = true; error = nil; queueTotal = 0; queueDone = 0
        message = "正在清理「\(target.folder)」的缓存…"
        cancelPageLoading()
        task = Task {
            var clearedImages: [URL] = []
            var changedModes = modes
            defer {
                readingCache.removeAll()
                clearingChapterCache = false; busy = false; task = nil
                if isChapterCacheTargetCurrent(target) {
                    reloadAfterChapterCacheClear(clearedImages: clearedImages, changedModes: changedModes)
                }
            }

            do {
                let data = try await nativeCore.request("clear_chapter_cache", values: values)
                let result = try JSONDecoder().decode(NativeChapterCacheClear.self, from: data)
                let changed = Set(result.affectedCachePaths)
                guard changed.isSubset(of: selectedCaches), result.summary.pages.map(\.image) == images else {
                    throw NativeCoreService.Failure(message: "处理服务返回了不完整的章节缓存清理结果。")
                }
                changed.sorted().forEach(didClearCache)
                changedModes = Set(modes.filter { !changed.isDisjoint(with: inspection.cachePaths(for: [$0])) })
                let failures = result.errors + result.summary.errors.filter { !result.errors.contains($0) }
                clearedImages = zip(target.pages, inspection.pages).compactMap { image, report in
                    let changedPage = modes.contains { changed.contains(report.cache(for: $0).cache) }
                    return failures.isEmpty || changedPage ? image : nil
                }
                guard isChapterCacheTargetCurrent(target) else { return }
                let summary = "已释放「\(target.folder)」的 \(result.removedPages) 页识别缓存 · 删除 \(result.removedEntries) 个缓存文件"
                if failures.isEmpty {
                    message = summary
                } else {
                    message = summary + " · 部分缓存清理失败"
                    error = failures.joined(separator: "\n")
                }
            } catch {
                guard isChapterCacheTargetCurrent(target) else { return }
                message = "无法确认整章缓存的清理结果"
                self.error = "清理缓存出错：\(error.localizedDescription)"
            }
        }
        return true
    }

    private func isChapterCacheTargetCurrent(_ target: ChapterCacheTarget) -> Bool {
        !shuttingDown && target.generation == chapterCacheGeneration && target.folder == folderName
    }

    private func isCompleteChapterCacheReport(_ report: NativeChapterCacheReport, images: [String]) -> Bool {
        report.pages.map(\.image) == images && report.pages.allSatisfy { page in
            page.sourceHash != nil && page.text.cache.hasPrefix("/") && page.vision.cache.hasPrefix("/")
        }
    }
}
