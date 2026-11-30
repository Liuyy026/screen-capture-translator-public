import AppKit
import CryptoKit
import Darwin
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum ChapterExport {
    struct Options {
        let pages: IndexSet
        let folderName: String
        let directory: URL
    }

    struct Enhancement {
        let engine: String
        let target: Int
        let axis: String
        let preset: String

        var preferOriginal: Bool { engine == "off" }
        var settings: [String: Any] {
            ["engine": preferOriginal ? "metalfx" : engine, "target": target, "axis": axis,
             "preset": preferOriginal ? "standard" : preset]
        }
    }

    enum Outcome {
        case completed(directory: URL, omissions: [Int: Int])
        case cancelled
        case changed(page: Int)
        case failed(String)
    }

    struct Omission: Encodable, Identifiable {
        let blockID: String
        let boxNumber: Int
        let reason: String
        var isLayout = false
        var anchor: ExportBoxAnchor?
        private enum CodingKeys: String, CodingKey { case blockID, boxNumber, reason, isLayout }

        var id: String { blockID }
    }

    struct Page: Decodable {
        let page: PageResult
        let reply: ReadingOverlayService.Reply
        let effective_image: String
        var cache: String? = nil
    }

    private struct LocalSettings: Decodable { let directory: String }
    private static let directoryPreference = "chapterExportFolder"

    static func defaultDirectory(project: URL, defaults: UserDefaults) -> URL {
        if let saved = defaults.url(forKey: directoryPreference), saved.isFileURL {
            return saved.standardizedFileURL
        }
        let config = project.appendingPathComponent(".runtime/chapter-export.json")
        if let data = try? Data(contentsOf: config),
           let settings = try? JSONDecoder().decode(LocalSettings.self, from: data),
           settings.directory.hasPrefix("/"), !settings.directory.utf8.contains(0) {
            return URL(fileURLWithPath: settings.directory, isDirectory: true).standardizedFileURL
        }
        return .documentsDirectory
    }

    static func rememberDirectory(_ directory: URL, defaults: UserDefaults) {
        defaults.set(directory, forKey: directoryPreference)
    }

    static func selectedPages(_ input: String, pageCount: Int) throws -> IndexSet {
        let formatError = NativeCoreService.Failure(message: "请输入页码，例如 1、3、5–8。")
        let boundsError = NativeCoreService.Failure(message: "页码须在 1 到 \(pageCount) 之间。")
        let text = input.precomposedStringWithCompatibilityMapping
        let entries = text.split(omittingEmptySubsequences: false) { ",，、".contains($0) }

        func pageNumber(_ part: Substring) throws -> Int {
            let digits = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { throw formatError }
            guard let page = Int(digits), page >= 1, page <= pageCount, page < Int.max else { throw boundsError }
            return page
        }

        var pages = IndexSet()
        for entry in entries {
            let bounds = entry.split(omittingEmptySubsequences: false) { "-–—−－".contains($0) }
            guard bounds.count == 1 || bounds.count == 2 else { throw formatError }
            let start = try pageNumber(bounds[0])
            let end = bounds.count == 2 ? try pageNumber(bounds[1]) : start
            guard start <= end else {
                throw NativeCoreService.Failure(message: "范围的起始页不能大于结束页。")
            }
            pages.insert(integersIn: start..<(end + 1))
        }
        guard !pages.isEmpty else { throw formatError }
        return pages
    }

    static func validatedFolderName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw NativeCoreService.Failure(message: "请输入导出文件夹名称。")
        }
        let forbidden = CharacterSet(charactersIn: "/:").union(.newlines)
        guard name != ".", name != "..",
              !name.unicodeScalars.contains(where: { forbidden.contains($0) || $0.properties.generalCategory == .control }) else {
            throw NativeCoreService.Failure(message: "请输入有效的文件夹名称，名称不能是 . 或 ..，也不能含有斜杠、冒号或换行等控制字符。")
        }
        guard name.utf16.count <= NAME_MAX else {
            throw NativeCoreService.Failure(message: "文件夹名称太长，请缩短后再导出。")
        }
        return name
    }

    static func stage(in directory: URL) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".koma-export-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return staging
    }

    static func finish(_ staging: URL, in directory: URL, folderName: String) throws -> URL {
        let name = try validatedFolderName(folderName)
        var index = 1
        while true {
            let suffix = index == 1 ? "" : " (\(index))"
            var stem = name
            while stem.utf16.count + suffix.utf16.count > NAME_MAX { stem.removeLast() }
            let destination = directory.appendingPathComponent(stem + suffix, isDirectory: true)
            // Reserve the final name as part of the rename so simultaneous exports cannot replace one another.
            let result = renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL))
            if result == 0 { return destination }
            let code = errno
            if code == ENOTSUP {
                do {
                    try FileManager.default.moveItem(at: staging, to: destination)
                    return destination
                } catch let error as CocoaError where error.code == .fileWriteFileExists { }
            } else if code != EEXIST {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: destination.path])
            }
            index += 1
        }
    }

    @MainActor static func write(_ input: Page, to url: URL, styles: [String: ReadingTextStyle] = [:],
                                 sourcePixelScale: Double = 1, sourceYScale: Double? = nil,
                                 expectedOriginalDigest: String? = nil) async throws -> Int {
        let omissions = try await writeWithReport(input, to: url, styles: styles, sourcePixelScale: sourcePixelScale,
                                                  sourceYScale: sourceYScale, expectedOriginalDigest: expectedOriginalDigest)
        return omissions.count
    }

    @MainActor static func writeWithReport(_ input: Page, to url: URL, styles: [String: ReadingTextStyle] = [:],
                                           sourcePixelScale: Double = 1, sourceYScale: Double? = nil,
                                           expectedOriginalDigest: String? = nil) async throws -> [Omission] {
        let page = input.page
        guard input.reply.version == 3, page.width > 0, page.height > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let imageURL = URL(fileURLWithPath: input.effective_image)
        let base = try await Task.detached(priority: .userInitiated) {
            try decodeImage(at: imageURL, expectedDigest: expectedOriginalDigest)
        }.value
        try Task.checkCancellation()
        // When exporting the original, typography also uses the verified, EXIF-oriented pixels.
        let scale = expectedOriginalDigest == nil ? sourcePixelScale : Double(page.width) / Double(base.width)
        let yScale = expectedOriginalDigest == nil ? sourceYScale : Double(page.height) / Double(base.height)
        let plan = try layoutPlan(input, styles: styles, sourcePixelScale: scale, sourceYScale: yScale)
        let presentations = plan.presentations
        let omissions = plan.omissions
        let size = CGSize(width: base.width, height: base.height)
        let layer = presentations.isEmpty ? nil : try renderOverlay(size: size, page: page, presentations: presentations)
        let protected = omissions.compactMap { outputRectangle(page.blocks[$0.boxNumber - 1].box, page: page, size: size) }
        try await Task.detached(priority: .userInitiated) {
            let output = try layer.map { try composite($0, over: base, protecting: protected) } ?? base
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            CGImageDestinationAddImage(destination, output, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        }.value
        return omissions
    }

    // Planning is shared with the review screen. It does not decode the output canvas or render an image.
    private struct LayoutPlan {
        let presentations: [ReadingPresentation]
        let omissions: [Omission]
        let issues: [ChapterLayoutIssue]
    }

    private struct FailedRegion {
        let index: Int
        let members: [String]
        let failure: ReadingLayout.Failure
    }

    private enum OmissionCause {
        case content(String), unsafeInk, layout(ReadingLayout.Failure)

        var explanation: String {
            switch self {
            case .content(let detail): return detail
            case .unsafeInk: return "这处文字无法安全地从底图分离，请核对识别框。"
            case .layout(let failure): return failure.exportExplanation
            }
        }

        var isLayout: Bool {
            if case .content = self { return false }
            return true
        }

        var canAdjustTypography: Bool {
            switch self {
            case .layout(.overflow), .layout(.invalidStyle): return true
            default: return false
            }
        }
    }

    static func layoutIssues(_ input: Page, styles: [String: ReadingTextStyle] = [:],
                             sourcePixelScale: Double = 1, sourceYScale: Double? = nil) throws -> [ChapterLayoutIssue] {
        try layoutPlan(input, styles: styles, sourcePixelScale: sourcePixelScale, sourceYScale: sourceYScale).issues
    }

    private static func layoutPlan(_ input: Page, styles: [String: ReadingTextStyle],
                                   sourcePixelScale: Double, sourceYScale: Double?) throws -> LayoutPlan {
        let page = input.page
        guard input.reply.version == 3, page.width > 0, page.height > 0,
              sourcePixelScale.isFinite, sourcePixelScale > 0,
              sourceYScale.map({ $0.isFinite && $0 > 0 }) ?? true,
              Set(page.blocks.map(\.id)).count == page.blocks.count else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        var failures: [String: FailedRegion] = [:]
        var index = 0
        let presentations = ReadingLayout.presentations(page: page, regions: input.reply.regions,
            styles: styles, sourcePixelScale: sourcePixelScale, sourceYScale: sourceYScale) { region, failure in
            let group = FailedRegion(index: index, members: region.block_ids, failure: failure)
            for id in region.block_ids where failures[id] == nil { failures[id] = group }
            index += 1
        }
        let shown = Set(presentations.flatMap(\.region.block_ids))
        var omissions: [Omission] = []
        var causes: [String: OmissionCause] = [:]
        for (index, block) in page.blocks.enumerated() where !shown.contains(block.id) && !block.keepsOriginal {
            guard let cause = omissionCause(block, preserved: input.reply.preserved?[block.id] != nil,
                                            layoutFailure: failures[block.id]?.failure) else { continue }
            omissions.append(Omission(blockID: block.id, boxNumber: index + 1, reason: cause.explanation,
                                      isLayout: cause.isLayout, anchor: ExportBoxAnchor(block)))
            if cause.isLayout { causes[block.id] = cause }
        }
        let blocks = Dictionary(uniqueKeysWithValues: page.blocks.map { ($0.id, $0) })
        var seen = Set<String>()
        var issues: [ChapterLayoutIssue] = []
        for block in page.blocks {
            guard let cause = causes[block.id], !seen.contains(block.id) else { continue }
            var members = [block.id]
            if case .layout = cause, let group = failures[block.id] {
                // Exclude members that rendered in an alternate region, are kept original,
                // or have a separate translation/ink issue. A failed region is one review item.
                var unique = Set<String>()
                members = group.members.filter { id in
                    guard case .layout? = causes[id], failures[id]?.index == group.index else { return false }
                    return unique.insert(id).inserted
                }
            }
            guard let first = members.first, let primary = blocks[first] else { continue }
            seen.formUnion(members)
            issues.append(ChapterLayoutIssue(blockID: first, memberIDs: members, source: primary.source,
                translation: primary.translation, reason: cause.explanation, canAdjustTypography: cause.canAdjustTypography,
                anchors: members.compactMap { blocks[$0].map(ExportBoxAnchor.init) }))
        }
        try Task.checkCancellation()
        return LayoutPlan(presentations: presentations, omissions: omissions, issues: issues)
    }

    private static func omissionCause(_ block: TextBlock, preserved: Bool, layoutFailure: ReadingLayout.Failure?) -> OmissionCause? {
        if block.source_translation_pending == true {
            return .content("日文已补充，请核对已有译文或重新翻译。")
        }
        guard !block.needsOCRReview, block.overlay != "skip", block.text_kind != "noise" else { return nil }
        if preserved {
            return block.ocr_confirmed == true && block.needsReadingOverlay ? .unsafeInk : nil
        }
        if !block.error.isEmpty { return .content("这处翻译未成功，请重新翻译或手动填写译文。") }
        if block.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .content("这处缺少译文，请补充后再导出。")
        }
        guard block.needsReadingOverlay else { return nil }
        return .layout(layoutFailure ?? .noRegion)
    }

    private static func outputRectangle(_ box: [Double], page: PageResult, size: CGSize) -> CGRect? {
        guard box.count == 4, box.allSatisfy(\.isFinite), box[2] > box[0], box[3] > box[1] else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: page.width, height: page.height)
        let source = CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1]).intersection(canvas)
        guard !source.isEmpty else { return nil }
        let scaleX = size.width / canvas.width
        let scaleY = size.height / canvas.height
        // OCR coordinates start at the top left. The bitmap context starts at the bottom left.
        let x = floor(source.minX * scaleX)
        let right = ceil(source.maxX * scaleX)
        let top = floor(source.minY * scaleY)
        let bottom = ceil(source.maxY * scaleY)
        return CGRect(x: x, y: size.height - bottom, width: right - x, height: bottom - top)
    }

    private static func decodeImage(at url: URL, expectedDigest: String?) throws -> CGImage {
        let source: CGImageSource?
        if let expectedDigest {
            // Hash and decode the same owned bytes even if the path is replaced after Rust replies.
            let changed = NativeCoreService.Failure(message: "导出时原图已变化，请重新核对。", code: "page_revision_changed")
            let handle: FileHandle
            do { handle = try FileHandle(forReadingFrom: url) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw changed
            } catch let error as POSIXError where error.code == .ENOENT {
                throw changed
            }
            defer { try? handle.close() }
            let bytes = try handle.readToEnd() ?? Data()
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest == expectedDigest else { throw changed }
            source = CGImageSourceCreateWithData(bytes as CFData, nil)
        } else {
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        let decodeOptions = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source, let pixels = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let orientation = properties?[kCGImagePropertyOrientation] as? Int, orientation != 1 else { return pixels }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceShouldCacheImmediately: true,
                       kCGImageSourceThumbnailMaxPixelSize: max(pixels.width, pixels.height)] as [CFString: Any]
        guard let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return oriented
    }

    @MainActor private static func renderOverlay(size: CGSize, page: PageResult,
                                                 presentations: [ReadingPresentation]) throws -> CGImage {
        let scale = size.width / Double(page.width)
        let verticalScale = size.height / Double(page.height)
        let content = ReadingPageOverlays(items: presentations, scale: scale, verticalScale: verticalScale)
            .frame(width: size.width, height: size.height, alignment: .topLeading).clipped()
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        guard let result = renderer.cgImage, result.width == Int(size.width), result.height == Int(size.height) else {
            throw NativeCoreService.Failure(message: "无法按实际像素尺寸渲染这页漫画。")
        }
        return result
    }

    private static func composite(_ layer: CGImage, over image: CGImage, protecting boxes: [CGRect]) throws -> CGImage {
        // SwiftUI's working space can shift the colors of the source even outside the overlay.
        let sourceSpace = image.colorSpace
        let colorSpace = sourceSpace?.model == .rgb ? sourceSpace : CGColorSpace(name: CGColorSpace.sRGB)
        let bits = image.bitsPerComponent > 8 ? 16 : 8
        guard let colorSpace,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: bits,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: bounds)
        context.setBlendMode(.normal)
        // Intersect the complements one at a time so overlapping OCR boxes stay protected.
        for box in boxes {
            context.beginPath()
            context.addRect(bounds)
            context.addRect(box)
            context.clip(using: .evenOdd)
        }
        context.draw(layer, in: bounds)
        guard let result = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return result
    }
}
