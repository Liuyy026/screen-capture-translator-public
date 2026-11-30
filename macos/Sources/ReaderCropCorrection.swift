import AppKit

struct ReaderCropCandidate {
    let target: String
    let placement: ReaderCropSession.Placement
}

struct ReaderCropFragment {
    let text: String
    let added: Bool
}

struct ReaderCropPatch: Identifiable {
    let id: UUID
    let box: CGRect
    var source = ""
    var target: String?
    var placement: ReaderCropSession.Placement
    let candidates: [ReaderCropCandidate]
    let overlaps: [String]
    var overlapConfirmed = false
    var loading = false
    var error: String?
    var translationKey: String { target.map { "block:" + $0 } ?? "new:" + id.uuidString }
}

extension TextBlock {
    var cropSourceRects: [CGRect] {
        let parts = (source_boxes ?? []).compactMap(ReaderCropSession.rect)
        if !parts.isEmpty { return parts }
        return ReaderCropSession.rect(box).map { [$0] } ?? []
    }
}

struct ReaderCropSession: Identifiable {
    enum Placement: String { case prepend, append, new }

    let id = UUID()
    let image: URL
    let cache: URL
    let revision: String?
    let original: NSImage
    let canvas: CGSize
    var patches: [ReaderCropPatch] = []
    var activeID: UUID?
    var replacingID: UUID?
    var scope: CGRect?
    var scopeID: UUID?
    var scopeTargets: [String] = []
    var translations: [String: String] = [:]
    var issue: String?
    var applying = false
    var outdated = false

    static func rect(_ edges: [Double]) -> CGRect? {
        guard edges.count == 4, edges.allSatisfy(\.isFinite),
              edges[2] > edges[0], edges[3] > edges[1] else { return nil }
        return CGRect(x: edges[0], y: edges[1], width: edges[2] - edges[0], height: edges[3] - edges[1])
    }

    static func selection(from start: CGPoint, to end: CGPoint, displayed: CGSize, canvas: CGSize) -> [Int]? {
        guard displayed.width > 0, displayed.height > 0, canvas.width > 0, canvas.height > 0 else { return nil }
        let a = min(max(0, min(start.x, end.x)), displayed.width)
        let b = min(max(0, min(start.y, end.y)), displayed.height)
        let c = min(max(0, max(start.x, end.x)), displayed.width)
        let d = min(max(0, max(start.y, end.y)), displayed.height)
        let box = [Int(floor(a * canvas.width / displayed.width)), Int(floor(b * canvas.height / displayed.height)),
                   Int(ceil(c * canvas.width / displayed.width)), Int(ceil(d * canvas.height / displayed.height))]
        return box[2] - box[0] >= 4 && box[3] - box[1] >= 4 ? box : nil
    }

    // Ignore edge contact and small rounding differences. A tiny selected strip
    // inside a large existing frame still needs a review.
    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let common = a.intersection(b)
        guard !common.isNull else { return 0 }
        return (common.width * common.height) / min(a.width * a.height, b.width * b.height)
    }

    func hasDuplicateBox(_ patch: ReaderCropPatch) -> Bool {
        patches.contains { $0.id != patch.id && $0.box == patch.box }
    }

    func patchConflict(_ patch: ReaderCropPatch) -> Bool {
        patches.contains { $0.id != patch.id && Self.overlap($0.box, patch.box) >= 0.20 }
    }

    static func coveredBlocks(_ box: CGRect, blocks: [TextBlock]) -> [TextBlock] {
        blocks.filter { block in block.cropSourceRects.contains { overlap(box, $0) >= 0.20 } }
    }

    static func needsSplit(_ box: CGRect, covered: [TextBlock]) -> Bool {
        // Split an encompassing drag. A narrow strip grazing both neighbours
        // should still be available for OCR and explicit overlap review.
        let enclosed = covered.filter { block in
            block.cropSourceRects.contains { part in
                let inside = part.intersection(box)
                return !inside.isNull && inside.width * inside.height >= 0.50 * part.width * part.height
            }
        }
        if enclosed.count >= 2 { return true }
        guard let single = enclosed.first else { return false }
        let frame = single.cropSourceRects.reduce(CGRect.null) { $0.union($1) }
        let breadth = single.vertical ? box.width : box.height
        let previous = single.vertical ? frame.width : frame.height
        return breadth >= previous * 2 && box.width * box.height >= frame.width * frame.height * 2
    }

    // Distances are measured in strip widths so the suggestions are independent
    // of page resolution and viewport zoom. Keep genuinely close alternatives.
    static func candidates(for box: CGRect, blocks: [TextBlock]) -> [ReaderCropCandidate] {
        let thickness = min(box.width, box.height)
        var ranked: [(score: CGFloat, candidate: ReaderCropCandidate)] = []
        for block in blocks where !block.keepsOriginal {
            var nearest: (CGFloat, Placement)?
            for part in block.cropSourceRects {
                let sharedY = min(box.maxY, part.maxY) - max(box.minY, part.minY)
                let sharedX = min(box.maxX, part.maxX) - max(box.minX, part.minX)
                let gap: CGFloat
                let placement: Placement
                if sharedY >= min(box.height, part.height) * 0.35 {
                    gap = max(0, -sharedX)
                    let before = block.vertical ? box.midX > part.midX : box.midX < part.midX
                    placement = before ? .prepend : .append
                } else if sharedX >= min(box.width, part.width) * 0.35 {
                    gap = max(0, -sharedY)
                    placement = box.midY < part.midY ? .prepend : .append
                } else { continue }
                let score = gap / thickness
                if score <= 1.25, score < (nearest?.0 ?? .infinity) { nearest = (score, placement) }
            }
            if let (score, placement) = nearest {
                ranked.append((score, ReaderCropCandidate(target: block.id, placement: placement)))
            }
        }
        guard let best = ranked.map(\.score).min() else { return [] }
        return ranked.filter { $0.score <= best + 0.65 }.map(\.candidate)
    }

    func preview(block: TextBlock, choosing id: UUID? = nil, candidate: ReaderCropCandidate? = nil) -> [ReaderCropFragment] {
        var result = [ReaderCropFragment(text: block.source, added: false)]
        for patch in patches {
            let proposed = patch.id == id ? candidate : nil
            guard (proposed?.target ?? patch.target) == block.id else { continue }
            let added = ReaderCropFragment(text: patch.source.trimmingCharacters(in: .whitespacesAndNewlines), added: true)
            if (proposed?.placement ?? patch.placement) == .prepend { result.insert(added, at: 0) }
            else { result.append(added) }
        }
        return result
    }

    var selections: [[String: Any]] {
        var rows: [[String: Any]] = []
        var lastByTarget: [String: Int] = [:]
        for patch in patches {
            var row: [String: Any] = ["source": patch.source.trimmingCharacters(in: .whitespacesAndNewlines),
                                      "placement": patch.placement.rawValue,
                                      "box": [Int(patch.box.minX), Int(patch.box.minY), Int(patch.box.maxX), Int(patch.box.maxY)]]
            if let target = patch.target { row["block_id"] = target }
            lastByTarget[patch.translationKey] = rows.count
            rows.append(row)
        }
        for (key, index) in lastByTarget {
            if let text = translations[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                rows[index]["translation"] = text
            }
        }
        return rows
    }
}
