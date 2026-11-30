import Foundation
import CoreGraphics
import ImageIO

struct OCRReview: Codable {
    var status: String
    var reason: String
}

struct TextBlock: Codable, Identifiable {
    var id: String
    var box: [Double]
    var source: String
    var translation: String
    var error: String
    var retranslation_error: String?
    var source_translation_pending: Bool?
    var source_boxes: [[Double]]?
    var typography_anchor: [Double]?
    var typography_anchor_id: String?
    var vertical: Bool
    var edited: Bool
    var vision_source: String?
    var quality_warnings: [String]?
    var keep_original: Bool?
    var overlay: String?
    var text_kind: String?
    var ocr_review: OCRReview?
    var ocr_confirmed: Bool?

    var translationIssue: String? {
        if !error.isEmpty { return error }
        if let reason = retranslation_error, !reason.isEmpty { return "重译未完成，已保留旧译文。\(reason)" }
        if source_translation_pending == true { return "日文已补充，请核对已有译文或重新翻译后回填。" }
        return nil
    }

    var keepsOriginal: Bool { keep_original == true }
    var needsOCRReview: Bool { !keepsOriginal && ocr_review?.status == "suspect" && ocr_confirmed != true && !edited }

    var needsReadingOverlay: Bool {
        guard !keepsOriginal, !needsOCRReview, source_translation_pending != true else { return false }
        let original = source.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        let translated = translation.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        return !translated.isEmpty && error.isEmpty && original != translated
    }
}

struct PageResult: Codable {
    var version: Int
    var width: Int
    var height: Int
    var blocks: [TextBlock]
    var model: String
    var ocr: String
    var overlay_regions: [ReadingRegion]?
}

struct ReadingRegion: Codable, Identifiable {
    var id: String
    var block_ids: [String]
    var points: [[Double]]
    var text_box: [Double]
    var erase_points: [[[Double]]]?
    var fill_color: [Double]
    var vertical: Bool
    var overlay: String?
    var background_png: String?
    var background_box: [Double]?
    var dark_background: Bool?
    var member_slots: [String: [Double]]?

    var decodedBackground: CGImage? {
        guard let encoded = background_png, let box = background_box,
              box.count == 4, box.allSatisfy(\.isFinite),
              let data = Data(base64Encoded: encoded),
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              Double(image.width) == box[2] - box[0], Double(image.height) == box[3] - box[1] else { return nil }
        return image
    }

    var hasUsableErasePolygons: Bool {
        guard let masks = erase_points else { return true }  // Older flat fills use the region contour.
        return !masks.isEmpty && masks.allSatisfy { points in
            guard points.count >= 3, points.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }) else { return false }
            var twiceArea = 0.0
            var previous = points[points.count - 1]
            for point in points {
                twiceArea += previous[0] * point[1] - point[0] * previous[1]
                previous = point
            }
            return twiceArea.isFinite && twiceArea != 0
        }
    }

    var rectangle: CGRect? {
        guard text_box.count == 4, text_box.allSatisfy(\.isFinite),
              text_box[2] > text_box[0], text_box[3] > text_box[1] else { return nil }
        return CGRect(x: text_box[0], y: text_box[1], width: text_box[2] - text_box[0], height: text_box[3] - text_box[1])
    }
}

enum ReadingTextDirection: String, Codable, CaseIterable {
    case automatic, horizontal, vertical
}

enum ReadingTextAlignment: String, Codable, CaseIterable {
    case leading, center, trailing
}

struct ReadingTextStyle: Codable, Equatable {
    var fontName: String? = nil
    var fontSize: Double? = nil
    var direction: ReadingTextDirection? = nil
    var lineSpacing: Double? = nil
    var alignment: ReadingTextAlignment? = nil
    // Only the per-dialogue override uses this rectangle, in the original image's pixels.
    var textFrame: CGRect? = nil

    static let fontSizeRange = 6.0...160.0
    static let lineSpacingRange = 1.0...3.0
}
