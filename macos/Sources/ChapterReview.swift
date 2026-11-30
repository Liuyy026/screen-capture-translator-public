import Foundation
import Combine

struct ChapterReviewOCRChange: Decodable, Equatable {
    struct PreviousBlock: Decodable, Equatable, Identifiable {
        let id: String
        let source: String
        let translation: String
        let dialogue_translation: String?
    }
    let kind: String
    let previous: [PreviousBlock]
}

struct ChapterReviewIssue: Decodable {
    let block_id: String
    let source: String
    let translation: String
    let reasons: [String]
    let signature: String
    let confirmed: Bool
    let ocr_change: ChapterReviewOCRChange?
}

struct ChapterReviewPage: Decodable {
    enum Status: String, Decodable {
        case ready, partial, missing, error
        var readable: Bool { self == .ready || self == .partial }
    }
    let image: String
    let mode: String
    let status: Status
    let note: String?
    let revision: String?
    let items: [ChapterReviewIssue]
}

struct ChapterReviewItem: Identifiable {
    struct ID: Hashable {
        let image: URL
        let blockID: String
    }
    let image: URL
    let pageNumber: Int
    let blockID: String
    var issue: ChapterReviewIssue?
    var layout: ChapterLayoutIssue?
    var id: ID { ID(image: image, blockID: blockID) }
    var source: String { issue?.source ?? (layout?.blockID == blockID ? layout?.source : nil) ?? "" }
    var translation: String { issue?.translation ?? (layout?.blockID == blockID ? layout?.translation : nil) ?? "" }
    var needsConfirmation: Bool { issue?.confirmed == false }
    var reasons: [String] {
        (needsConfirmation ? issue?.reasons ?? [] : []) + (layout.map { ["排版未回填 · " + $0.reason] } ?? [])
    }
}

@MainActor final class ChapterReviewSession: ObservableObject {
    @Published private(set) var current: ChapterReviewItem?
    @Published private(set) var items: [ChapterReviewItem] = []
    @Published private(set) var confirmedCount = 0
    @Published private var workingOnCurrent = false
    @Published private(set) var confirmingText = false
    var isLoading: Bool { workingOnCurrent || (isScanning && current == nil && targetNotice == nil) }
    @Published private(set) var isScanning = false
    @Published private(set) var error: String?
    @Published private(set) var targetNotice: String?
    @Published private(set) var layoutFeedback: String?
    @Published private(set) var selectedLayout: ChapterLayoutIssue?
    @Published private(set) var unavailablePages: [String] = []
    @Published private(set) var partialPages: [String] = []
    @Published private(set) var scannedCount = 0
    var totalCount: Int { confirmedCount + items.count }
    var pageCount: Int { files.count }

    private struct PageScan {
        var proof: ChapterReviewPage?
        // nil means unchecked. Only a successful scan may remove an outstanding layout issue.
        var layout: [ChapterLayoutIssue]?
        var proofNote: String?
        var layoutNote: String?
    }
    private var files: [URL] = []
    private var mode = ""
    private var enhancement: ChapterExport.Enhancement?
    private var pages: [URL: PageScan] = [:]
    private var resolvedInSession: Set<ChapterReviewItem.ID> = []
    private var proofGeneration = UUID()
    private var generation = UUID()
    private var scanTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?

    func start(reader: Reader, initialFocus: ChapterReviewItem.ID? = nil, enhancement: ChapterExport.Enhancement? = nil) {
        self.enhancement = enhancement
        resolvedInSession.removeAll()
        current = nil
        scan(reader: reader, preferred: initialFocus, exact: initialFocus != nil)
    }

    func refresh(reader: Reader) {
        scan(reader: reader, preferred: current?.id, exact: false)
    }

    private func scan(reader: Reader, preferred: ChapterReviewItem.ID?, exact: Bool) {
        close()
        if files != reader.files || mode != reader.processingMode { resolvedInSession.removeAll() }
        files = reader.files
        mode = reader.processingMode
        pages.removeAll()
        items = []
        confirmedCount = 0
        unavailablePages = []
        partialPages = []
        scannedCount = 0
        current = nil
        selectedLayout = nil
        layoutFeedback = nil
        error = nil
        targetNotice = nil
        isScanning = true
        let ticket = generation
        // Start on the requested page while the remaining pages are measured.
        var order = files
        if let preferred, let index = order.firstIndex(of: preferred.image) {
            order.remove(at: index)
            order.insert(preferred.image, at: 0)
        }
        scanTask = Task {
            for file in order {
                guard ticket == generation else { return }
                var readGeneration = proofGeneration
                var result = await readPage(file, reader: reader)
                // The page being scanned may share its translation cache with an already open page.
                // A confirmation during layout measurement invalidates the earlier proof snapshot.
                while ticket == generation && readGeneration != proofGeneration {
                    readGeneration = proofGeneration
                    await readProof(file, reader: reader, into: &result)
                }
                guard ticket == generation, matches(reader) else { return }
                pages[file] = result
                scannedCount += 1
                rebuildQueue()
                if exact {
                    if file == preferred?.image, let preferred {
                        if let item = items.first(where: { $0.id == preferred && $0.layout != nil }) {
                            focus(item, reader: reader)
                        } else {
                            let number = (files.firstIndex(of: file) ?? 0) + 1
                            targetNotice = result.layoutNote.map { "第 \(number) 页的排版尚未核实。\($0)" }
                                ?? "重新检查后，第 \(number) 页的框 \(preferred.blockID) 已无此前的排版问题。"
                        }
                    }
                } else if current == nil, let first = items.first(where: { $0.id == preferred }) ?? items.first {
                    focus(first, reader: reader)
                }
            }
            guard ticket == generation else { return }
            isScanning = false
            guard matches(reader) else { error = "章节或翻译方式已改变，请重新检查。"; return }
            rebuildQueue()
            if exact {
                if let preferred, !files.contains(preferred.image) {
                    targetNotice = "原导出页面已不在本章中。"
                }
            } else if current == nil, let first = items.first(where: { $0.id == preferred }) ?? items.first {
                focus(first, reader: reader)
            }
        }
    }

    private func readPage(_ file: URL, reader: Reader) async -> PageScan {
        var result = PageScan()
        await readProof(file, reader: reader, into: &result)
        guard !Task.isCancelled else { return result }
        // Uncached pages have no proof or typesetting to review.
        if result.proof?.status == .missing {
            result.layoutNote = result.proofNote
            return result
        }
        do { result.layout = try await reader.chapterLayoutPage(file, mode: mode, enhancement: enhancement) }
        catch { result.layoutNote = "排版检查未完成：" + error.localizedDescription }
        return result
    }

    private func readProof(_ file: URL, reader: Reader, into result: inout PageScan) async {
        do {
            let page = try await reader.chapterReviewPage(file, mode: mode)
            try validate(page, image: file)
            result.proof = page
            result.proofNote = nil
            if !page.status.readable || page.status == .partial || page.note?.isEmpty == false {
                let fallback = page.status == .missing ? "尚无识别结果" : "仅完成部分文字检查"
                result.proofNote = page.note.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
            }
        } catch {
            result.proof = nil
            result.proofNote = error.localizedDescription
        }
    }

    func focus(_ item: ChapterReviewItem, reader: Reader) {
        guard !workingOnCurrent, !reader.busy, reader.cropSession == nil, matches(reader),
              let pending = items.first(where: { $0.id == item.id }) else { return }
        error = nil
        targetNotice = nil
        layoutFeedback = nil
        current = pending
        selectedLayout = pending.layout
        if reader.selected != pending.image || reader.pageLoadError != nil {
            reader.select(pending.image)
        }
        reader.selectedBlock = pending.blockID
    }

    func isFocused(_ reader: Reader) -> Bool {
        guard let current, matches(reader), !reader.loadingPage, !reader.preparingImage, !reader.busy,
              reader.selected == current.image, reader.selectedBlock == current.blockID,
              reader.displayedPageRevision != nil else { return false }
        return reader.page?.blocks.contains { $0.id == current.blockID } == true
    }

    func advance(reader: Reader) {
        guard !isLoading, let item = current else { return }
        let next = items.drop(while: { $0.id != item.id }).dropFirst().first
            ?? items.first(where: { $0.id != item.id })
        if let next { focus(next, reader: reader) }
        else if item.layout == nil && !item.needsConfirmation {
            current = nil
            selectedLayout = nil
            layoutFeedback = nil
        }
    }

    func recheckEditedPage(reader: Reader) {
        guard let item = current, selectedLayout != nil,
              let revision = reader.displayedPageRevision, pages[item.image]?.proof?.revision != revision else { return }
        recheckLayout(reader: reader)
    }

    func recheckLayout(reader: Reader) {
        guard !isLoading, isFocused(reader), let item = current else { return }
        let ticket = generation
        workingOnCurrent = true
        error = nil
        layoutFeedback = nil
        actionTask = Task {
            defer { if ticket == generation { workingOnCurrent = false } }
            var result = await readPage(item.image, reader: reader)
            guard ticket == generation, matches(reader), current?.id == item.id else { return }
            // Keep the prior text issue available for explicit confirmation after a successful text edit.
            if item.needsConfirmation, let proof = result.proof, proof.status.readable,
               !proof.items.contains(where: { $0.block_id == item.blockID }), let old = item.issue {
                result.proof = ChapterReviewPage(image: proof.image, mode: proof.mode, status: proof.status,
                    note: proof.note, revision: proof.revision, items: proof.items + [old])
            }
            install(result, replacing: item)
        }
    }

    private func install(_ result: PageScan, replacing item: ChapterReviewItem) {
        var saved = result
        let previous = pages[item.image]
        if result.proof?.status.readable != true { saved.proof = previous?.proof }
        if let layout = result.layout {
            let stillPending = Set(layout.flatMap(\.memberIDs))
            for id in (previous?.layout ?? []).flatMap(\.memberIDs) where !stillPending.contains(id) {
                resolvedInSession.insert(.init(image: item.image, blockID: id))
            }
        } else { saved.layout = previous?.layout }
        pages[item.image] = saved
        rebuildQueue()
        current = items.first { $0.id == item.id } ?? ChapterReviewItem(image: item.image,
            pageNumber: item.pageNumber, blockID: item.blockID, issue: nil, layout: nil)
        if let active = current?.layout { selectedLayout = active }
        if let failure = result.layoutNote { layoutFeedback = failure }
        else if selectedLayout != nil {
            layoutFeedback = current?.layout.map { "复查后仍未回填。\($0.reason)" } ?? "复查通过，此框已无排版问题。"
        }
        if result.proof?.status.readable != true { error = result.proofNote }
    }

    func confirmAndAdvance(reader: Reader) {
        guard !isLoading, isFocused(reader), let item = current, item.needsConfirmation,
              let revision = reader.displayedPageRevision,
              let block = reader.page?.blocks.first(where: { $0.id == item.blockID }) else { return }
        let following = items.drop { $0.id != item.id }.dropFirst().map(\.id)
        let ticket = generation
        error = nil
        workingOnCurrent = true
        confirmingText = true
        actionTask = Task {
            defer {
                if ticket == generation {
                    workingOnCurrent = false
                    confirmingText = false
                }
            }
            do {
                var latest = try await reader.chapterReviewPage(item.image, mode: mode)
                guard ticket == generation else { return }
                try validate(latest, image: item.image)
                guard latest.status.readable else { throw ReviewFailure(latest.note ?? "无法读取本页，请重新检查。") }
                guard isFocused(reader), revision == latest.revision, revision == reader.displayedPageRevision else {
                    if reader.selected == item.image { reader.reloadPage() }
                    throw ReviewFailure("页面已更新，已重新读取。请核对当前原文和译文后再确认。")
                }
                if let issue = latest.items.first(where: { $0.block_id == item.blockID }) {
                    guard issue.source == block.source, issue.translation == block.translation,
                          issue.ocr_change == item.issue?.ocr_change,
                          Set(issue.reasons).isSubset(of: Set(item.issue?.reasons ?? [])) else {
                        pages[item.image, default: PageScan()].proof = latest
                        rebuildQueue()
                        current = items.first { $0.id == item.id }
                        reader.reloadPage()
                        throw ReviewFailure("这句对白或疑点已改变，请核对最新内容后再确认。")
                    }
                    if !issue.confirmed {
                        latest = try await reader.chapterReviewPage(item.image, mode: mode, confirming: issue, revision: revision)
                        guard ticket == generation else { return }
                        try validate(latest, image: item.image)
                        guard latest.status.readable,
                              latest.items.contains(where: { $0.block_id == item.blockID && $0.signature == issue.signature && $0.confirmed }) else {
                            throw ReviewFailure("未能核实校对记录，请重新检查。")
                        }
                    }
                }
                guard matches(reader), ticket == generation else { return }
                confirmingText = false
                proofGeneration = UUID()
                resolvedInSession.insert(item.id)
                var result = PageScan(proof: latest)
                do { result.layout = try await reader.chapterLayoutPage(item.image, mode: mode, enhancement: enhancement) }
                catch { result.layoutNote = "排版检查未完成：" + error.localizedDescription }
                guard ticket == generation else { return }
                install(result, replacing: item)
                if let signature = item.issue?.signature {
                    // The same cached page can be present under multiple filenames.
                    let aliases = pages.keys.filter { url in
                        url != item.image && pages[url]?.proof?.items.contains { $0.signature == signature } == true
                    }
                    for alias in aliases {
                        let updated = try await reader.chapterReviewPage(alias, mode: mode)
                        guard ticket == generation else { return }
                        try validate(updated, image: alias)
                        pages[alias]?.proof = updated
                    }
                }
                rebuildQueue()
                guard current?.layout == nil, result.layout != nil else { return }
                current = nil
                selectedLayout = nil
                layoutFeedback = nil
                workingOnCurrent = false
                let next = following.lazy.compactMap { id in self.items.first { $0.id == id } }.first ?? items.first
                if let next { focus(next, reader: reader) }
            } catch {
                guard ticket == generation else { return }
                self.error = error.localizedDescription
                if (error as? NativeCoreService.Failure)?.code == "page_revision_changed", reader.selected == item.image {
                    reader.reloadPage()
                }
            }
        }
    }

    func close() {
        generation = UUID()
        scanTask?.cancel()
        actionTask?.cancel()
        scanTask = nil
        actionTask = nil
        workingOnCurrent = false
        confirmingText = false
        isScanning = false
    }

    private func rebuildQueue() {
        var pending: [ChapterReviewItem] = []
        var confirmed = resolvedInSession
        var unavailable: [String] = []
        var partial: [String] = []
        for (index, file) in files.enumerated() {
            guard let page = pages[file] else { continue }
            let pageNumber = index + 1
            var notes = [page.proofNote].compactMap { $0 }
            if let layoutNote = page.layoutNote, layoutNote != page.proofNote { notes.append(layoutNote) }
            if !notes.isEmpty {
                let note = "第 \(pageNumber) 页 · " + notes.joined(separator: " · ")
                if page.proof?.status.readable != true && page.layout == nil { unavailable.append(note) }
                else { partial.append(note) }
            }
            var rows: [String: ChapterReviewItem] = [:]
            var order: [String] = []
            for issue in page.proof?.items ?? [] {
                let item = ChapterReviewItem(image: file, pageNumber: pageNumber, blockID: issue.block_id, issue: issue)
                if issue.confirmed { confirmed.insert(item.id) }
                else { resolvedInSession.remove(item.id) }
                rows[item.blockID] = item
                order.append(item.blockID)
            }
            for issue in page.layout ?? [] {
                for id in issue.memberIDs {
                    if rows[id] == nil {
                        rows[id] = ChapterReviewItem(image: file, pageNumber: pageNumber, blockID: id)
                        order.append(id)
                    }
                    rows[id]?.layout = issue
                }
            }
            for id in order {
                if let row = rows[id], row.needsConfirmation || row.layout != nil {
                    pending.append(row)
                    confirmed.remove(row.id)
                }
            }
        }
        items = pending
        confirmedCount = confirmed.count
        unavailablePages = unavailable
        partialPages = partial
    }

    private func validate(_ page: ChapterReviewPage, image: URL) throws {
        guard page.image == image.path, page.mode == mode else { throw ReviewFailure("校对结果与当前页面或翻译方式不符。") }
    }

    private func matches(_ reader: Reader) -> Bool { files == reader.files && mode == reader.processingMode }

    private struct ReviewFailure: LocalizedError {
        let errorDescription: String?
        init(_ detail: String) { errorDescription = detail }
    }
}
