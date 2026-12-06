struct OCRReconciliation: Decodable {
    let retained: Int
    let needs_review: Int

    var summary: String {
        "沿用 \(retained) 框译文" + (needs_review > 0 ? " · \(needs_review) 框识别变化，请打开「整章校对」" : "")
    }
}

struct NativeLoadedPage: Decodable {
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

enum ChapterCacheMode: String, CaseIterable, Hashable {
    case text
    case vision

    var name: String { self == .text ? "普通翻译" : "视觉辅助" }
}

struct NativeChapterCacheReport: Decodable {
    struct Page: Decodable {
        struct ModeCache: Decodable {
            let cache: String
            let cached: Bool
            let history: Bool
            let seeded: Bool
            let display: Bool

            var hasStoredResult: Bool { cached || history }
        }

        let image: String
        let text: ModeCache
        let vision: ModeCache
        let mask: Bool
        let sourceHash: String?

        enum CodingKeys: String, CodingKey {
            case image, text, vision, mask
            case sourceHash = "source_hash"
        }

        func cache(for mode: ChapterCacheMode) -> ModeCache { mode == .text ? text : vision }
    }

    let pages: [Page]
    let errors: [String]

    var cachePaths: Set<String> { cachePaths(for: Set(ChapterCacheMode.allCases)) }

    func cachePaths(for modes: Set<ChapterCacheMode>) -> Set<String> {
        Set(pages.flatMap { page in modes.map { page.cache(for: $0).cache } }.filter { !$0.isEmpty })
    }

    func cachedPageCount(_ mode: ChapterCacheMode) -> Int {
        pages.count { $0.cache(for: mode).cached }
    }

    func hasArtifacts(_ mode: ChapterCacheMode) -> Bool {
        pages.contains { $0.cache(for: mode).hasStoredResult }
    }

    func affectedPageCount(modes: Set<ChapterCacheMode>, clearDisplay: Bool) -> Int {
        pages.count { page in
            (clearDisplay && page.mask) || modes.contains { mode in
                let entry = page.cache(for: mode)
                return entry.hasStoredResult || entry.seeded || (clearDisplay && entry.display)
            }
        }
    }
}

struct NativeChapterCacheClear: Decodable {
    let removedPages: Int
    let removedEntries: Int
    let affectedCachePaths: [String]
    let summary: NativeChapterCacheReport
    let errors: [String]

    enum CodingKeys: String, CodingKey {
        case removedPages = "removed_pages"
        case removedEntries = "removed_entries"
        case affectedCachePaths = "affected_cache_paths"
        case summary, errors
    }
}
