import Foundation

extension Reader {
    func move(_ offset: Int) {
        guard let selected, let i = files.firstIndex(of: selected), files.indices.contains(i + offset) else { return }
        select(files[i + offset])
    }

    func saveEdit(id: String, source: String, translation: String, completion: ((Bool) -> Void)? = nil) {
        guard let block = page?.blocks.first(where: { $0.id == id }) else {
            completion?(false)
            return
        }
        var edit = ReaderEditDraft(block: block)
        edit.source = source
        edit.translation = translation
        let savedTranslation = edit.savedTranslation
        editBlock(id: id, fields: [
            "source": source, "translation": savedTranslation,
            "edited": !savedTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "error": "", "vision_source": "", "quality_warnings": []],
            status: edit.sourceChanged && savedTranslation.isEmpty ? "日文已修改，旧译文已清除；点击翻译生成新译文" : "修改已保存", completion: completion)
    }

    func setPreserveBubble(_ keep: Bool, id: String) {
        guard let block = page?.blocks.first(where: { $0.id == id }), block.keepsOriginal != keep else { return }
        let status = keep ? "已保留整个对话框" : "已恢复这个对话框的翻译"
        let selected = self.selected
        editBlock(id: id, fields: ["keep_original": keep], status: status) { succeeded in
            guard succeeded, self.selected == selected else { return }
            self.displayMode = 2
            if !keep, let updated = self.page?.blocks.first(where: { $0.id == id }),
               updated.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !updated.error.isEmpty {
                self.message += "，可点击「重新翻译」生成译文"
            }
        }
    }

    func confirmOCR(_ id: String) {
        editBlock(id: id, fields: ["ocr_confirmed": true],
                  status: "已确认为文字，可编辑或重新翻译", completion: nil)
    }

    private func editBlock(id: String, fields: [String: Any], status: String, completion: ((Bool) -> Void)?) {
        guard !busy, !openingFolder, !preparingImage, let cacheURL, let revision = pageRevision else {
            completion?(false)
            return
        }
        let selected = self.selected
        let request = pageRequest
        let layoutImage = self.layoutImage
        busy = true; error = nil; queueTotal = 0; queueDone = 0
        task = Task {
            defer { busy = false; task = nil }
            do {
                var values: [String: Any] = ["cache": cacheURL.path, "block_id": id, "values": fields, "revision": revision]
                if let layoutImage { values["image"] = layoutImage.path }
                let data = try await nativeCore.request("edit", values: values)
                let result = try JSONDecoder().decode(NativeLoadedPage.self, from: data)
                if self.selected == selected, request == pageRequest {
                    applyEditedPage(result)
                    prepareReadingRegions(cache: cacheURL)
                } else if self.selected == selected {
                    // A round trip may have loaded this page before the edit committed.
                    // Ask for the current view's image, cache and revision together.
                    reloadPage()
                }
                message = status
                completion?(true)
            } catch is CancellationError {
                if self.selected == selected { reloadPage() }
                message = "已停止保存"
                completion?(false)
            } catch {
                self.error = "保存失败：\(error.localizedDescription)"
                completion?(false)
            }
        }
    }

    func retryBlock(_ id: String) {
        guard !busy, page?.blocks.contains(where: { $0.id == id && !$0.keepsOriginal && !$0.needsOCRReview }) == true else { return }
        run(operation: "translate", blockID: id)
    }
}
