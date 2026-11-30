import AppKit

extension Reader {
    func beginCrop() {
        guard canBeginCrop, let selected, let cacheURL, let original = NSImage(contentsOf: selected),
              let canvas = page.map({ CGSize(width: $0.width, height: $0.height) }) ?? ChapterTypography.originalSize(at: selected) else { return }
        cropSession = ReaderCropSession(image: selected, cache: cacheURL, revision: pageRevision,
                                        original: original, canvas: canvas)
        error = nil
    }

    func cancelCrop() {
        guard let session = cropSession, !session.applying else { return }
        for preview in cropPreviews.values { preview.cancel() }
        cropPreviews.removeAll()
        cropSession = nil
    }

    func dismissCropReview() {
        let reload = cropSession?.outdated == true
        cancelCrop()
        if reload { reloadPage(updateMessage: true) }
    }

    func activateCrop(_ id: UUID) {
        guard cropSession?.applying == false else { return }
        cropSession?.activeID = id
        cropSession?.replacingID = nil
    }

    func removeCrop(_ id: UUID) {
        guard var session = cropSession, !session.applying else { return }
        cropPreviews.removeValue(forKey: id)?.cancel()
        session.patches.removeAll { $0.id == id }
        if session.activeID == id { session.activeID = session.patches.last?.id }
        if session.replacingID == id { session.replacingID = nil }
        session.issue = nil
        cropSession = session
    }

    func reselectCrop(_ id: UUID) {
        guard var session = cropSession, !session.applying, !session.outdated else { return }
        session.activeID = id
        session.replacingID = id
        session.issue = nil
        cropSession = session
    }

    func selectCrop(_ box: [Int]) {
        guard var session = cropSession, !session.applying, !session.outdated,
              let rect = ReaderCropSession.rect(box.map(Double.init)) else { return }
        let blocks = page?.blocks ?? []
        let covered = ReaderCropSession.coveredBlocks(rect, blocks: blocks)
        if ReaderCropSession.needsSplit(rect, covered: covered) {
            session.scope = rect
            session.scopeTargets = covered.map(\.id)
            session.scopeID = UUID()
            session.issue = nil
            cropSession = session
            return
        }

        let candidates = ReaderCropSession.candidates(for: rect, blocks: blocks)
        let suggested = candidates.count == 1 ? candidates.first : nil
        let id = session.replacingID ?? UUID()
        let patch = ReaderCropPatch(id: id, box: rect, target: suggested?.target,
                                    placement: suggested?.placement ?? (candidates.isEmpty ? .new : .prepend),
                                    candidates: candidates, overlaps: covered.map(\.id))
        if let index = session.patches.firstIndex(where: { $0.id == id }) {
            session.patches[index] = patch
        } else {
            session.patches.append(patch)
        }
        // An earlier confirmation concerned other geometry. Recheck both sides
        // when a fresh rectangle crosses a staged selection.
        for index in session.patches.indices where session.patches[index].id != id
            && ReaderCropSession.overlap(rect, session.patches[index].box) >= 0.20 {
            session.patches[index].overlapConfirmed = false
        }
        session.activeID = id
        session.replacingID = nil
        session.issue = nil
        cropSession = session
        retryCrop(id)
    }

    private func cropRequest(_ session: ReaderCropSession) -> [String: Any] {
        var values: [String: Any] = ["image": session.image.path, "cache": session.cache.path]
        if let revision = session.revision { values["revision"] = revision }
        return values
    }

    func retryCrop(_ id: UUID) {
        guard let session = cropSession, !session.outdated, !session.applying,
              let index = session.patches.firstIndex(where: { $0.id == id }) else { return }
        let rect = session.patches[index].box
        let box = [Int(rect.minX), Int(rect.minY), Int(rect.maxX), Int(rect.maxY)]
        var values = cropRequest(session)
        values["box"] = box
        cropPreviews[id]?.cancel()
        cropSession?.patches[index].loading = true
        cropSession?.patches[index].error = nil
        cropPreviews[id] = Task {
            defer { if !Task.isCancelled { cropPreviews.removeValue(forKey: id) } }
            do {
                struct Preview: Decodable { let source: String; let box: [Int]; let revision: String? }
                let data = try await nativeCore.request("ocr_crop_preview", values: values)
                let result = try JSONDecoder().decode(Preview.self, from: data)
                guard !Task.isCancelled, cropSession?.id == session.id,
                      let current = cropSession?.patches.firstIndex(where: { $0.id == id }) else { return }
                cropSession?.patches[current].loading = false
                guard result.revision == session.revision, result.box == box else {
                    cropSession?.outdated = true
                    cropSession?.issue = "识别结果与选区版本不一致，请重新载入本页。"
                    return
                }
                cropSession?.patches[current].source = result.source
            } catch {
                guard !Task.isCancelled, cropSession?.id == session.id,
                      let current = cropSession?.patches.firstIndex(where: { $0.id == id }) else { return }
                cropSession?.patches[current].loading = false
                if (error as? NativeCoreService.Failure)?.code == "page_revision_changed" {
                    cropSession?.outdated = true
                    cropSession?.issue = "本页已有其他修改。可以先复制补字草稿，再关闭并重新载入。"
                } else {
                    cropSession?.patches[current].error = "识别失败，可重试、重框或手动输入日文。"
                }
            }
        }
    }

    func canSaveCrop(workspace: ReaderWorkspaceState) -> Bool {
        guard !busy, let session = cropSession, !session.applying, !session.outdated, !session.patches.isEmpty,
              session.replacingID == nil, selected == session.image, cacheURL == session.cache,
              pageRevision == session.revision else { return false }
        return session.patches.allSatisfy { patch in
            guard !patch.loading, !patch.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !session.hasDuplicateBox(patch),
                  (patch.overlaps.isEmpty && !session.patchConflict(patch)) || patch.overlapConfirmed else { return false }
            if patch.placement == .new { return patch.target == nil }
            guard let block = page?.blocks.first(where: { $0.id == patch.target && !$0.keepsOriginal }) else { return false }
            let key = ReaderDraftKey(cache: session.cache.path, blockID: block.id)
            return !workspace.draft(for: key, block: block).changed
        }
    }

    func saveCrop(workspace: ReaderWorkspaceState) {
        guard canSaveCrop(workspace: workspace), let session = cropSession else { return }
        var values = cropRequest(session)
        values["selections"] = session.selections
        cropSession?.issue = nil
        cropSession?.applying = true
        busy = true
        task = Task {
            defer { busy = false; task = nil }
            do {
                let data = try await nativeCore.request("ocr_crop_apply_batch", values: values)
                let result = try JSONDecoder().decode(NativeLoadedPage.self, from: data)
                cropSession = nil
                guard selected == session.image, cacheURL == session.cache else { return }
                if let id = result.block_id { selectedBlock = id }
                applyEditedPage(result)
                displayMode = session.selections.allSatisfy { $0["translation"] == nil } ? 1 : 2
                prepareReadingRegions(cache: session.cache)
                message = "已保存 " + String(session.patches.count) + " 处补字"
            } catch {
                cropSession?.applying = false
                if (error as? NativeCoreService.Failure)?.code == "page_revision_changed" {
                    cropSession?.outdated = true
                    cropSession?.issue = "本页已有其他修改。可以先复制补字草稿，再关闭并重新载入。"
                } else {
                    cropSession?.issue = "保存失败：" + error.localizedDescription
                }
            }
        }
    }
}
