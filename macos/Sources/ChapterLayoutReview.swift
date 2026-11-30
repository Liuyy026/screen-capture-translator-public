import CryptoKit
import Foundation
import ImageIO

struct ExportBoxAnchor: Equatable {
    let id: String
    let source: String
    let box: [Double]

    init(_ block: TextBlock) {
        id = block.id
        source = block.source
        box = block.box
    }
}

struct ChapterLayoutIssue: Equatable {
    let blockID: String
    let memberIDs: [String]
    let source: String
    let translation: String
    let reason: String
    let canAdjustTypography: Bool
    var anchors: [ExportBoxAnchor] = []
}

enum ChapterLayoutReview {
    @MainActor static func inspect(_ image: URL, mode: String, enhancement: ChapterExport.Enhancement,
                                   typography: ChapterTypography, service: NativeCoreService,
                                   expectedFingerprint: String? = nil, allowModelWork: Bool = true) async throws -> [ChapterLayoutIssue] {
        var values: [String: Any] = ["image": image.path, "mode": mode, "super_resolution": enhancement.settings,
                                     "allow_model_work": allowModelWork]
        if let expectedFingerprint { values["expected_fingerprint"] = expectedFingerprint }
        let data: Data
        if allowModelWork {
            data = try await service.request("chapter_layout_page", values: values)
        } else {
            guard let response = try await service.requestIfRunning("chapter_layout_page", values: values) else {
                throw NativeCoreService.Failure(message: "页面服务尚未运行，尚未检查排版。")
            }
            data = response
        }
        return try await layout(data, image: image, typography: typography)
    }

    // Large page JSON, patch decoding and font measurement stay off the UI actor.
    private static func layout(_ data: Data, image: URL, typography: ChapterTypography) async throws -> [ChapterLayoutIssue] {
        try Task.checkCancellation()
        let input = try JSONDecoder().decode(ChapterExport.Page.self, from: data)
        guard input.effective_image == image.path, let path = input.cache else { throw CocoaError(.fileReadCorruptFile) }
        let cache = URL(fileURLWithPath: path)
        // A path replacement between the Rust snapshot and this read must not
        // silently supply dimensions from a different original.
        let bytes = try Data(contentsOf: image)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == cache.deletingPathExtension().lastPathComponent else {
            throw NativeCoreService.Failure(message: "原图已更新，请重新检查排版。", code: "page_revision_changed")
        }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let size = ChapterTypography.originalSize(in: source) else { throw CocoaError(.fileReadCorruptFile) }
        let styles = typography.styles(for: input.page, key: ChapterTypography.pageKey(image: image, cache: cache))
        return try ChapterExport.layoutIssues(input, styles: styles,
            sourcePixelScale: ChapterTypography.pixelScale(for: input.page, originalWidth: size.width),
            sourceYScale: Double(input.page.height) / size.height)
    }
}
