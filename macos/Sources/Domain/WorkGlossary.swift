import Foundation
import CryptoKit

struct GlossaryTerm: Codable, Identifiable, Hashable {
    let source: String
    let target: String
    var id: String { source }
    var parameters: [String: String] { ["source": source, "target": target] }
}

struct GlossaryBook: Decodable {
    let chapter: String
    let work: String
    let exists: Bool
    let entries: [GlossaryTerm]
}

struct GlossaryAnchor: Decodable {
    let id: String
    let source: String
    let box: [Double]?

    func matches(_ block: TextBlock) -> Bool {
        box != nil && block.id == id && block.source == source && block.box == box
    }
}

struct GlossaryFinding: Decodable {
    let block_id: String
    let source: String
    let translation: String
    let terms: [GlossaryTerm]
    let anchors: [GlossaryAnchor]
}

struct GlossaryInspection: Decodable {
    let work: String
    let cache: String
    let revision: String?
    let items: [GlossaryFinding]
    let whole_items: [GlossaryFinding]?
    let note: String?
    let compared: Bool
}

struct GlossaryRow: Identifiable {
    let image: URL
    let pageNumber: Int
    let mode: String
    let inspection: GlossaryInspection
    let finding: GlossaryFinding
    var whole = false
    var id: [String] { [image.path, mode, finding.block_id, whole ? "dialogue" : "block"] }

    // A choice applies only while the work, dialogue and suggested mappings still agree.
    var decisionKey: String {
        var fields = [inspection.work, mode, URL(fileURLWithPath: inspection.cache).lastPathComponent,
                      finding.block_id, finding.source, finding.translation]
            + finding.terms.sorted { $0.source < $1.source }.flatMap { [$0.source, $0.target] }
        if whole { fields.append("whole_only") }
        for anchor in finding.anchors {
            fields += [anchor.id, anchor.source]
            if let box = anchor.box {
                fields += box.map { String($0.bitPattern) }
            } else { fields.append(inspection.revision ?? "") }
        }
        let data = (try? JSONEncoder().encode(fields)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor final class WorkGlossaryClient {
    let service: NativeCoreService
    let defaults: UserDefaults
    init(service: NativeCoreService, defaults: UserDefaults) {
        self.service = service
        self.defaults = defaults
    }

    func list(chapter: URL) async throws -> GlossaryBook {
        let data = try await service.request("glossary_list", values: ["chapter": chapter.path])
        return try JSONDecoder().decode(GlossaryBook.self, from: data)
    }

    func save(chapter: URL, work: String, term: GlossaryTerm, expected: String?) async throws -> GlossaryBook {
        let data = try await service.request("glossary_save", values: [
            "chapter": chapter.path, "work": work, "source": term.source, "target": term.target,
            "expected_target": expected as Any? ?? NSNull()])
        return try JSONDecoder().decode(GlossaryBook.self, from: data)
    }

    func remove(chapter: URL, work: String, term: GlossaryTerm) async throws -> GlossaryBook {
        let data = try await service.request("glossary_remove", values: [
            "chapter": chapter.path, "work": work, "source": term.source, "expected_target": term.target])
        return try JSONDecoder().decode(GlossaryBook.self, from: data)
    }

    func scan(image: URL, mode: String, enhancement: [String: Any]) async throws -> GlossaryInspection {
        let data = try await service.request("glossary_scan_page", values: [
            "image": image.path, "mode": mode, "super_resolution": enhancement])
        return try JSONDecoder().decode(GlossaryInspection.self, from: data)
    }

    func apply(_ row: GlossaryRow, replacement: String) async throws {
        guard let revision = row.inspection.revision else { throw CocoaError(.fileWriteUnknown) }
        _ = try await service.request("glossary_apply", values: [
            "image": row.image.path, "mode": row.mode, "work": row.inspection.work,
            "cache": row.inspection.cache, "revision": revision, "block_id": row.finding.block_id,
            "source": row.finding.source, "translation": row.finding.translation,
            "terms": row.finding.terms.map(\.parameters), "replacement": replacement])
    }

    func keptDecisions() -> Set<String> {
        Set(defaults.stringArray(forKey: "workGlossary.kept") ?? [])
    }

    func keep(_ value: Bool, row: GlossaryRow) -> Set<String> {
        var keys = keptDecisions()
        if value { keys.insert(row.decisionKey) } else { keys.remove(row.decisionKey) }
        defaults.set(Array(keys), forKey: "workGlossary.kept")
        return keys
    }
}
