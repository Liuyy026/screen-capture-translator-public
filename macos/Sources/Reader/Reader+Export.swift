import Foundation

extension Reader {
    func defaultChapterExportOptions() -> ChapterExport.Options {
        ChapterExport.Options(pages: IndexSet(integersIn: 1..<(files.count + 1)),
                              folderName: (try? ChapterExport.validatedFolderName(folderName)) ?? "漫画",
                              directory: ChapterExport.defaultDirectory(project: runtimeRoot ?? root, defaults: defaults))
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

        beginChapterExport(pageCount: pages.count)
        task = Task {
            defer { finishChapterExport() }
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
                recordChapterExport(output, omissions: omissions,
                                                  source: reviewed?.selection.source ?? ExportSource(rawValue: mode) ?? .text,
                                                  enhancement: enhancement)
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
}
