import AppKit

extension Reader {
    func typographyOverride(for block: TextBlock) -> ReadingTextStyle {
        guard let page, let key = typographyPageKey else { return ReadingTextStyle() }
        return typography.override(for: block, on: page, key: key)
    }

    func resolvedTypography(for block: TextBlock) -> ReadingTextStyle {
        guard let page, let key = typographyPageKey else { return chapterTypography }
        return typography.resolved(for: block, on: page, key: key)
    }

    func actualTypeset(for block: TextBlock) -> ReadingTypeset? {
        readingPresentations.first { $0.region.block_ids.contains(block.id) }?.layout(for: block.id)
    }

    func typesettingScale(_ page: PageResult) -> CGSize {
        guard let size = originalPixelSize else { return CGSize(width: 1, height: 1) }
        return CGSize(width: Double(page.width) / size.width, height: Double(page.height) / size.height)
    }

    func editingFrame(for block: TextBlock, in region: ReadingRegion, page: PageResult) -> CGRect? {
        let scale = typesettingScale(page)
        if let value = typographyOverride(for: block).textFrame {
            return value.applying(CGAffineTransform(scaleX: scale.width, y: scale.height))
        }
        if let slot = ReadingLayout.memberSlot(for: block.id, region: region) { return slot }
        if let run = readingPresentations.first(where: { $0.id == region.id })?.runs.first(where: { $0.blockIDs.contains(block.id) }) {
            let layout: ReadingTypeset?
            if run.blockIDs.count == 1 { layout = run.layout }
            else {
                let members = run.blockIDs.compactMap { id in page.blocks.first { $0.id == id } }
                layout = ReadingRun.paragraphs(of: run.layout, members: members)?.first { $0.blockIDs == [block.id] }?.layout
            }
            if let layout {
                let visible = layout.bounds.insetBy(dx: -layout.fontSize * 0.4, dy: -layout.fontSize * 0.4)
                return region.block_ids.count == 1 ? (region.rectangle ?? visible).union(visible) : visible
            }
        }
        if region.block_ids.count == 1 { return region.rectangle }
        guard block.box.count == 4, block.box.allSatisfy(\.isFinite) else { return nil }
        return CGRect(x: block.box[0], y: block.box[1], width: block.box[2] - block.box[0], height: block.box[3] - block.box[1])
    }

    private func originalFrame(_ frame: CGRect, page: PageResult) -> CGRect {
        let scale = typesettingScale(page)
        return frame.applying(CGAffineTransform(scaleX: 1 / scale.width, y: 1 / scale.height))
    }

    func previewFrame(_ frame: CGRect, for block: TextBlock, in region: ReadingRegion) -> ReadingPresentation? {
        guard let page, let key = typographyPageKey else { return nil }
        var styles = typography.styles(for: page, key: key)
        styles[block.id, default: ReadingTextStyle()].textFrame = originalFrame(frame, page: page)
        let scale = typesettingScale(page)
        return ReadingLayout.presentations(page: page, regions: [region], styles: styles,
                                          sourcePixelScale: scale.width, sourceYScale: scale.height).first
    }

    // Several individually overflowing translations can share a single repair. Allow
    // fixing them one by one, but never show that repair until all members actually fit.
    func canStageFrame(_ frame: CGRect, for block: TextBlock, sharing region: ReadingRegion) -> Bool {
        var member = region
        member.block_ids = [block.id]
        member.member_slots = nil
        return previewFrame(frame, for: block, in: member) != nil
    }

    @discardableResult func setTextFrame(_ frame: CGRect?, for block: TextBlock) -> Bool {
        guard let page, let key = typographyPageKey,
              page.blocks.contains(where: { $0.id == block.id && $0.box == block.box }) else { return false }
        let value = frame.map { originalFrame($0, page: page) }
        guard typographyOverride(for: block).textFrame != value else { return true }
        return saveTypography {
            var override = $0.override(for: block, on: page, key: key)
            override.textFrame = value
            $0.set(override, for: block, on: page, key: key)
        }
    }

    func setTypographyOverride(_ style: ReadingTextStyle, for block: TextBlock) {
        guard let page, let key = typographyPageKey, typographyOverride(for: block) != style,
              page.blocks.contains(where: { $0.id == block.id && $0.box == block.box }) else { return }
        saveTypography { $0.set(style, for: block, on: page, key: key) }
    }

    func resetTypographyOverride(for block: TextBlock) {
        setTypographyOverride(ReadingTextStyle(textFrame: typographyOverride(for: block).textFrame), for: block)
    }

    @discardableResult func setChapterTypography(_ style: ReadingTextStyle) -> Bool {
        guard chapterTypography != style else { return true }
        return saveTypography { $0.defaults = style }
    }

    func reflowCurrentPageTypography() {
        guard !busy, !openingFolder, page != nil, readingRegions != nil else { return }
        presentationCache = nil
        displayMode = 2
        let missing = unreadableOverlayCount
        message = missing == 0 ? "已按现有译文重排本页" : "已重排本页 · \(missing) 处无法回填，已保留原图"
    }

    func prepareReadingRegions(cache: URL, useOriginalImage: Bool = false, retryChangedRevision: Bool = true) {
        guard let layoutImage, let revision = pageRevision else { return }
        let key = cache.path + ":" + revision
        if let saved = readingCache[key] { readingRegions = saved.regions; readingPreserved = saved.preserved ?? [:]; return }
        let request = readingRequest, selected = self.selected
        readingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let regions = try await ReadingOverlayService.load(service: nativeCore, image: layoutImage, cache: cache, revision: revision)
                guard !Task.isCancelled, request == readingRequest else { return }
                if readingCache.count >= 16 { readingCache.removeAll() }
                readingCache[key] = regions
                readingRegions = regions.regions
                readingPreserved = regions.preserved ?? [:]
            } catch {
                guard !Task.isCancelled, request == readingRequest, selected == self.selected, revision == pageRevision else { return }
                if retryChangedRevision, (error as? NativeCoreService.Failure)?.code == "page_revision_changed" {
                    // A new checkpoint landed between the page and overlay requests.
                    reloadPage(useOriginalImage: useOriginalImage, retryChangedRevision: false)
                    return
                }
                readingLayoutError = "回填失败：\(error.localizedDescription)"
            }
        }
    }
}
