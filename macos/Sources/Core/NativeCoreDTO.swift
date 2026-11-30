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
