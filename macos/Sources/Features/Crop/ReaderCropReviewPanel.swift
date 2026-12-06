import AppKit
import SwiftUI

private typealias CropPanelState<Value> = SwiftUI.State<Value>

struct ReaderCropReviewView: View {
    @ObservedObject var reader: Reader
    @ObservedObject var workspace: ReaderWorkspaceState

    var body: some View {
        if let session = reader.cropSession {
            ReaderCropReviewPanel(reader: reader, workspace: workspace, session: session).id(session.id)
        }
    }
}

private struct ReaderCropReviewPanel: View {
    @ObservedObject var reader: Reader
    @ObservedObject var workspace: ReaderWorkspaceState
    let session: ReaderCropSession
    @FocusState private var cropSourceFocused: Bool
    @CropPanelState private var openTranslations: Set<String> = []

    private var blocks: [TextBlock] { reader.page?.blocks ?? [] }
    private var targetIDs: Set<String> { Set(session.patches.compactMap(\.target)) }
    private var newPatches: [ReaderCropPatch] { session.patches.filter { $0.placement == .new } }
    private var reviewingOverlap: Bool {
        session.patches.contains { needsOverlapReview($0) && !$0.overlapConfirmed }
    }
    private var unresolved: Bool {
        session.patches.contains { $0.target == nil && $0.placement != .new }
    }
    private var locked: Bool { session.applying || session.outdated }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(ReaderPalette.separator)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let issue = session.issue { notice(issue) }
                        if session.scope != nil && !session.patches.isEmpty {
                            Text("本页已框 \(session.patches.count) 处。还漏了字，可继续在左侧框选。")
                                .font(.caption).foregroundStyle(ReaderPalette.secondary)
                        }
                        ForEach(session.patches) { patch in
                            if patch.id == session.activeID {
                                expandedCard(patch).id(patch.id)
                            } else {
                                compactCard(patch).id(patch.id)
                            }
                        }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: session.activeID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }.frame(maxHeight: .infinity)
            Divider().overlay(ReaderPalette.separator)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ReaderPalette.inspector)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("crop-review-panel")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("补字").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if !session.applying {
                    Text("Esc 退出").font(.caption2).foregroundStyle(ReaderPalette.secondary)
                        .accessibilityHidden(true)
                }
            }
            if session.scope != nil {
                Text("这一圈包含已识别的\(dialogueGroup(Set(session.scopeTargets)))。在左侧放大图里逐列框出漏字，原来的整圈不会保存。")
                    .foregroundStyle(CropReviewPalette.ink)
            } else {
                Text("在原图上框住一列或一行漏字，可连续补多处。")
                    .foregroundStyle(ReaderPalette.secondary)
            }
        }.font(.caption).padding(12)
    }

    private func compactCard(_ patch: ReaderCropPatch) -> some View {
        Button { reader.activateCrop(patch.id) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    badge(patch)
                    Text(compactDestination(patch)).font(.system(size: 12, weight: .medium)).foregroundStyle(ReaderPalette.text)
                    Spacer(minLength: 0)
                    if patch.loading {
                        ProgressView().controlSize(.small).accessibilityLabel("正在识别")
                    } else if isUnresolved(patch) || needsOverlapReview(patch) && !patch.overlapConfirmed || patch.error != nil {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(CropReviewPalette.ink)
                    }
                    Image(systemName: "chevron.down").font(.caption2).foregroundStyle(ReaderPalette.secondary)
                }
                if !patch.loading && !patch.source.isEmpty {
                    sentence(preview(patch)).font(.callout).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(ReaderPalette.inspector, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderPalette.separator, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
            .disabled(session.applying)
            .accessibilityHint("展开并在原图中高亮这处补字")
            .accessibilityIdentifier("crop-compact-\(patch.id.uuidString)")
    }

    private func expandedCard(_ patch: ReaderCropPatch) -> some View {
        let reselecting = session.replacingID == patch.id
        let reselectTitle = reselecting ? "保留原选区" : "重选这处范围"
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                badge(patch)
                targetMenu(patch)
                Spacer(minLength: 0)
                Button {
                    if reselecting { reader.activateCrop(patch.id) }
                    else { reader.reselectCrop(patch.id) }
                } label: {
                    Label(reselectTitle, systemImage: reselecting ? "arrow.uturn.backward" : "viewfinder").labelStyle(.iconOnly)
                }.help(reselectTitle).accessibilityIdentifier("crop-reselect")
                Button { reader.removeCrop(patch.id) } label: {
                    Label("移除这处补字", systemImage: "xmark").labelStyle(.iconOnly)
                }.help("移除这处补字").accessibilityIdentifier("crop-remove")
            }.controlSize(.small).disabled(locked)

            if session.scope == nil {
                let targets = block(patch.target).map { [$0] } ?? candidateBlocks(patch)
                ReaderCropMiniature(image: session.original, canvasSize: session.canvas, patchBox: patch.box,
                                    targetBoxes: targets.flatMap(\.cropSourceRects), patchLabel: badgeText(patch),
                                    targetLabel: targets.count == 1 ? number(targets[0].id) : nil)
            }
            if patch.loading {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("正在识别选区日文…").font(.callout)
                }.foregroundStyle(ReaderPalette.secondary)
            } else {
                if let error = patch.error { recognitionError(error, patch: patch) }
                sourceField(patch)
                overlapReview(patch)
                if isUnresolved(patch) {
                    choices(patch)
                } else {
                    result(patch)
                    translation(patch)
                }
            }
        }.padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ReaderPalette.selection, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isUnresolved(patch) ? CropReviewPalette.amber.opacity(0.7) : ReaderPalette.fieldBorder,
                                  lineWidth: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("crop-active-\(patch.id.uuidString)")
    }

    private func targetMenu(_ patch: ReaderCropPatch) -> some View {
        Menu {
            Button { choose(nil, placement: .new, for: patch.id) } label: {
                if patch.placement == .new { Label("新增对白", systemImage: "checkmark") }
                else { Text("新增对白") }
            }
            if blocks.contains(where: { !$0.keepsOriginal }) { Divider() }
            ForEach(blocks.filter { !$0.keepsOriginal }) { block in
                let title = "对白 \(number(block.id))　\(block.source.replacingOccurrences(of: "\n", with: " ").prefix(18))"
                Button {
                    let proposed = patch.candidates.first { $0.target == block.id }?.placement ?? .prepend
                    choose(block.id, placement: patch.target == block.id ? patch.placement : proposed, for: patch.id)
                } label: {
                    if patch.target == block.id { Label(title, systemImage: "checkmark") }
                    else { Text(title) }
                }
            }
        } label: {
            Text(menuTitle(patch)).lineLimit(1)
        }.menuStyle(.borderedButton)
            .accessibilityLabel("补到哪条对白")
            .accessibilityValue(destination(patch))
            .accessibilityIdentifier("crop-target")
    }

    private func sourceField(_ patch: ReaderCropPatch) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            fieldLabel("这次补的日文")
            TextField("这次补的日文", text: Binding(get: {
                reader.cropSession?.patches.first { $0.id == patch.id }?.source ?? patch.source
            }, set: { text in
                update(patch.id) { $0.source = text }
            }), axis: .vertical)
            .labelsHidden()
            .textFieldStyle(.plain)
            .lineLimit(1...4)
            .font(.body)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .focused($cropSourceFocused)
            .readerFieldSurface(focused: cropSourceFocused && !session.applying)
            .disabled(session.applying)
            .accessibilityIdentifier("crop-source")
        }
    }

    private func recognitionError(_ error: String, patch: ReaderCropPatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            notice(error)
            Button("重新识别") { reader.retryCrop(patch.id) }
                .controlSize(.small).disabled(locked)
                .accessibilityIdentifier("crop-retry")
        }
    }

    @ViewBuilder private func overlapReview(_ patch: ReaderCropPatch) -> some View {
        if session.hasDuplicateBox(patch) {
            notice("这处和另一选区完全重合。请移除其中一处或重选范围。")
        } else if needsOverlapReview(patch) {
            let conflicts = session.patchConflict(patch)
            let dialogue = dialogueGroup(Set(patch.overlaps))
            let existing = "这处仍与\(dialogue)的文字范围重叠。"
            notice(patch.overlaps.isEmpty ? "这处与另一处补字范围重叠。" :
                   (conflicts ? "\(existing)另一处补字也与这处重叠。" : existing))
            Toggle("已核对，选区日文没有重复", isOn: Binding(get: {
                reader.cropSession?.patches.first { $0.id == patch.id }?.overlapConfirmed ?? false
            }, set: { confirmed in
                update(patch.id) { $0.overlapConfirmed = confirmed }
            })).font(.caption).disabled(locked)
                .accessibilityIdentifier("crop-confirm-overlap")
        }
    }

    private func choices(_ patch: ReaderCropPatch) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel("补到哪条对白？")
            if patch.candidates.isEmpty {
                Text("请从上方菜单选择对白，或新增一条对白。")
                    .font(.caption).foregroundStyle(ReaderPalette.secondary)
            }
            ForEach(Array(patch.candidates.enumerated()), id: \.offset) { index, candidate in
                candidateOption(candidate, at: index, patch: patch)
            }
        }
    }

    private func candidateOption(_ candidate: ReaderCropCandidate, at index: Int, patch: ReaderCropPatch) -> some View {
        let compared = Set(patch.candidates.map(\.target) + session.scopeTargets).union(targetIDs)
        let title = "补到对白 \(number(candidate.target)) \(candidate.placement == .append ? "末尾" : "开头")"
        return Button { choose(candidate.target, placement: candidate.placement, for: patch.id) } label: {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "circle").foregroundStyle(ReaderPalette.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 12, weight: .semibold))
                    ForEach(blocks.filter { compared.contains($0.id) }) { block in
                        let parts = session.preview(block: block, choosing: patch.id, candidate: candidate)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(number(block.id)).font(.caption.monospacedDigit()).foregroundStyle(ReaderPalette.secondary)
                            sentence(parts).font(.callout).fixedSize(horizontal: false, vertical: true)
                            if !parts.contains(where: \.added) {
                                Text("维持原文").font(.caption2).foregroundStyle(ReaderPalette.secondary)
                            }
                        }.accessibilityElement(children: .combine)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(7)
                .background(ReaderPalette.inspector, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(ReaderPalette.separator, lineWidth: 1) }
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain)
            .disabled(locked)
            .accessibilityHint("采用此方案并更新保存预览")
            .accessibilityIdentifier("crop-choice-\(index)")
    }

    private func result(_ patch: ReaderCropPatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            fieldLabel("保存后的整句")
            sentence(preview(patch)).font(.body).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("crop-result")
            if let target = block(patch.target) {
                HStack(spacing: 5) {
                    Text(patch.placement == .prepend ? "新补的字放在原文前" : "新补的字放在原文后")
                        .foregroundStyle(ReaderPalette.secondary)
                    Button(patch.placement == .prepend ? "换到原文后" : "换到原文前") {
                        choose(target.id, placement: patch.placement == .prepend ? .append : .prepend, for: patch.id)
                    }.buttonStyle(.link).disabled(locked).accessibilityIdentifier("crop-swap-order")
                }.font(.caption)
                if hasDraft(target) {
                    notice("这条对白有未保存的编辑。可改选其他对白，或退出补字后先保存编辑。")
                }
            }
        }
    }

    private func translation(_ patch: ReaderCropPatch) -> some View {
        let key = patch.translationKey
        let supplied = hasTranslation(key)
        let expanded = openTranslations.contains(key) || supplied
        let existing = block(patch.target)?.translation ?? ""
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                fieldLabel(expanded ? "完整中文译文（可选）" : "译文")
                Spacer(minLength: 3)
                if !expanded {
                    Button("同时填写新译文…") { openTranslations.insert(key) }
                        .buttonStyle(.link).font(.caption).disabled(session.applying)
                        .accessibilityIdentifier("crop-open-translation")
                }
            }
            if !existing.isEmpty {
                Text(existing).font(.callout).textSelection(.enabled)
                    .foregroundStyle(expanded ? ReaderPalette.secondary : ReaderPalette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("已有译文，\(existing)")
            }
            if expanded {
                TextField("填写整句中文译文", text: Binding(get: {
                    reader.cropSession?.translations[key] ?? ""
                }, set: { text in
                    guard reader.cropSession?.id == session.id else { return }
                    reader.cropSession?.translations[key] = text.isEmpty ? nil : text
                }), axis: .vertical)
                .labelsHidden().textFieldStyle(.roundedBorder).lineLimit(1...4)
                .disabled(session.applying).accessibilityIdentifier("crop-translation")
            }
            if !supplied {
                Text(existing.isEmpty ? "保存后待翻译" : "保存后待核对")
                    .font(.caption2.weight(.medium)).foregroundStyle(CropReviewPalette.ink)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(CropReviewPalette.wash, in: Capsule())
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(footerText).font(.caption).foregroundStyle(ReaderPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    cancelButton
                    Spacer(minLength: 0)
                    saveButton(fullWidth: false).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 7) {
                    cancelButton
                    saveButton(fullWidth: true)
                }
            }
        }.padding(12)
    }

    private var cancelButton: some View {
        Button(session.outdated ? "关闭并重新载入" : "取消", action: reader.dismissCropReview)
            .keyboardShortcut(.cancelAction).disabled(session.applying)
            .accessibilityIdentifier("crop-cancel")
    }

    private func saveButton(fullWidth: Bool) -> some View {
        Button { reader.saveCrop(workspace: workspace) } label: {
            Text(saveTitle).multilineTextAlignment(.center)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .fixedSize(horizontal: false, vertical: true)
        }.buttonStyle(ReaderPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            .disabled(!reader.canSaveCrop(workspace: workspace))
            .accessibilityIdentifier("crop-apply")
    }

    private var footerText: String {
        if session.applying { return "正在保存补字…" }
        if session.outdated { return "可先复制这里的日文或译文，重新载入后再补字。" }
        if session.replacingID != nil { return "请在原图上重新框出这处漏字。" }
        if session.patches.isEmpty {
            return session.scope == nil ? "框选漏字并核对日文后即可保存。" : "请先在放大图里框出一列漏字。"
        }
        if session.patches.contains(where: \.loading) { return "选区识别完成后可继续核对。" }
        if session.patches.contains(where: { session.hasDuplicateBox($0) }) { return "请先移除或重选重复选区。" }
        if unresolved { return "请先确定每处补字要保存到哪条对白。" }
        if reviewingOverlap { return "请先核对重叠选区里的日文。" }
        if session.patches.contains(where: { $0.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return "请为每处选区填写日文。"
        }
        if blocks.contains(where: { targetIDs.contains($0.id) && hasDraft($0) }) {
            return "有目标对白尚未保存编辑，请改选目标或先保存编辑。"
        }
        let untranslatedTargetIDs = Set(session.patches.filter { !hasTranslation($0.translationKey) }.compactMap(\.target))
        let pending = Set(blocks.filter { untranslatedTargetIDs.contains($0.id) && !$0.translation.isEmpty }.map(\.id))
        let missingExisting = blocks.contains { untranslatedTargetIDs.contains($0.id) && $0.translation.isEmpty }
        let missingNew = newPatches.contains { !hasTranslation($0.translationKey) }
        var summary = "\(session.patches.count) 处补字。"
        if !pending.isEmpty { summary += "\(dialogueGroup(pending))的旧译文将保留，保存后待核对。" }
        if missingExisting || missingNew { summary += "未填写的译文可在保存后翻译。" }
        return summary
    }

    private var saveTitle: String {
        if session.patches.isEmpty || unresolved || session.patches.contains(where: \.loading) { return "保存" }
        let new = newPatches.count == 1 ? "新对白" : "\(newPatches.count) 条新对白"
        if targetIDs.isEmpty { return "保存为\(new)" }
        return "保存到\(dialogueGroup(targetIDs))" + (newPatches.isEmpty ? "" : "和\(new)")
    }

    private func needsOverlapReview(_ patch: ReaderCropPatch) -> Bool {
        !patch.overlaps.isEmpty || session.patchConflict(patch)
    }

    private func isUnresolved(_ patch: ReaderCropPatch) -> Bool {
        patch.target == nil && patch.placement != .new
    }

    private func choose(_ target: String?, placement: ReaderCropSession.Placement, for id: UUID) {
        update(id) { patch in
            patch.target = target
            patch.placement = placement
        }
    }

    private func update(_ id: UUID, _ change: (inout ReaderCropPatch) -> Void) {
        guard var current = reader.cropSession, current.id == session.id,
              let index = current.patches.firstIndex(where: { $0.id == id }) else { return }
        change(&current.patches[index])
        reader.cropSession = current
    }

    private func hasDraft(_ block: TextBlock) -> Bool {
        workspace.draft(for: ReaderDraftKey(cache: session.cache.path, blockID: block.id), block: block).changed
    }

    private func hasTranslation(_ key: String) -> Bool {
        !(session.translations[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func dialogueGroup(_ ids: Set<String>) -> String {
        let display = blocks.filter { ids.contains($0.id) }.map { number($0.id) }
        return display.isEmpty ? "对白" : "对白 " + display.joined(separator: "、")
    }

    private func number(_ id: String) -> String {
        guard let index = blocks.firstIndex(where: { $0.id == id }) else { return id }
        return String(format: "%02d", index + 1)
    }

    private func block(_ id: String?) -> TextBlock? {
        guard let id else { return nil }
        return blocks.first { $0.id == id }
    }

    private func candidateBlocks(_ patch: ReaderCropPatch) -> [TextBlock] {
        let ids = Set(patch.candidates.map(\.target))
        return blocks.filter { ids.contains($0.id) }
    }

    private func preview(_ patch: ReaderCropPatch) -> [ReaderCropFragment] {
        if let target = block(patch.target) { return session.preview(block: target) }
        return [ReaderCropFragment(text: patch.source.trimmingCharacters(in: .whitespacesAndNewlines), added: true)]
    }

    private func destination(_ patch: ReaderCropPatch) -> String {
        if let target = patch.target { return "补到对白 \(number(target))" }
        return patch.placement == .new ? "新增对白" : "选择去向"
    }

    private func compactDestination(_ patch: ReaderCropPatch) -> String {
        guard session.scope != nil, patch.target != nil else { return destination(patch) }
        return destination(patch) + (patch.placement == .append ? "末尾" : "开头")
    }

    private func menuTitle(_ patch: ReaderCropPatch) -> String {
        guard let target = block(patch.target) else { return destination(patch) }
        let excerpt = target.source.replacingOccurrences(of: "\n", with: " ").prefix(12)
        return "对白 \(number(target.id))　\(excerpt)"
    }

    private func badgeText(_ patch: ReaderCropPatch) -> String {
        if let target = patch.target { return "+\(number(target))" }
        return patch.placement == .new ? "+新" : "+?"
    }

    private func badge(_ patch: ReaderCropPatch) -> some View {
        let unresolved = isUnresolved(patch)
        return Text(badgeText(patch)).font(.caption.weight(.bold).monospacedDigit())
            .foregroundStyle(unresolved ? CropReviewPalette.ink : CropReviewPalette.onAmber)
            .padding(.horizontal, 5).padding(.vertical, 3)
            .background(unresolved ? CropReviewPalette.wash : CropReviewPalette.amber, in: RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).font(.caption).foregroundStyle(ReaderPalette.secondary)
    }

    private func notice(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.caption).foregroundStyle(CropReviewPalette.ink).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func sentence(_ parts: [ReaderCropFragment]) -> Text {
        var styled = AttributedString()
        for part in parts {
            var text = AttributedString(part.text)
            if part.added {
                text.foregroundColor = CropReviewPalette.ink
                text.backgroundColor = CropReviewPalette.wash
                text.underlineStyle = .single
            }
            styled.append(text)
        }
        return Text(styled)
    }
}

private enum CropReviewPalette {
    static let amber = Color(red: 232 / 255, green: 163 / 255, blue: 61 / 255)
    static let onAmber = Color(red: 43 / 255, green: 39 / 255, blue: 34 / 255)
    static let ink = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 243 / 255, green: 200 / 255, blue: 119 / 255, alpha: 1)
        }
        return NSColor(srgbRed: 116 / 255, green: 67 / 255, blue: 11 / 255, alpha: 1)
    })
    static let wash = amber.opacity(0.20)
}

private struct ReaderCropMiniature: View {
    let image: NSImage
    let canvasSize: CGSize
    let patchBox: CGRect
    let targetBoxes: [CGRect]
    let patchLabel: String
    let targetLabel: String?

    var body: some View {
        Canvas { context, size in
            let union = targetBoxes.reduce(patchBox) { $0.union($1) }
            let padding = max(12, min(union.width, union.height) * 0.16)
            let scale = min((size.width - 16) / (union.width + padding * 2),
                            (size.height - 26) / (union.height + padding * 2))
            guard scale.isFinite && scale > 0 else { return }
            let offset = CGPoint(x: size.width / 2 - union.midX * scale, y: size.height / 2 + 4 - union.midY * scale)
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: offset.x, ty: offset.y)
            context.draw(Image(nsImage: image), in: CGRect(origin: .zero, size: canvasSize).applying(transform))
            for box in targetBoxes {
                let path = Path(roundedRect: box.applying(transform), cornerRadius: 2)
                context.fill(path, with: .color(ReaderPalette.marker.opacity(0.09)))
                context.stroke(path, with: .color(.white.opacity(0.74)), lineWidth: 3)
                context.stroke(path, with: .color(ReaderPalette.marker), lineWidth: 1.5)
            }
            let patch = patchBox.applying(transform)
            let path = Path(roundedRect: patch, cornerRadius: 2)
            context.fill(path, with: .color(CropReviewPalette.wash))
            let dash = StrokeStyle(lineWidth: 1.6, dash: [4, 3])
            context.stroke(path, with: .color(.black.opacity(0.48)), style: StrokeStyle(lineWidth: 3, dash: dash.dash))
            context.stroke(path, with: .color(CropReviewPalette.amber), style: dash)
            if let targetLabel, let first = targetBoxes.first {
                let target = targetBoxes.dropFirst().reduce(first) { $0.union($1) }.applying(transform)
                drawTag(targetLabel, at: CGPoint(x: target.minX, y: target.minY), size: size,
                        textColor: .white, background: ReaderPalette.marker, in: context)
            }
            drawTag(patchLabel, at: CGPoint(x: patch.maxX - 23, y: patch.minY), size: size,
                    textColor: CropReviewPalette.onAmber, background: CropReviewPalette.amber, in: context)
        }
        .frame(height: 175)
        .background(ReaderPalette.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.15), lineWidth: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(targetBoxes.isEmpty ? "原图局部，琥珀色虚线框标出这次的选区" :
                            "原图局部，琥珀色虚线框标出这次的选区，褐色框标出已有的文字")
        .accessibilityIdentifier("crop-local-preview")
    }

    private func drawTag(_ label: String, at point: CGPoint, size: CGSize, textColor: Color,
                         background: Color, in context: GraphicsContext) {
        let text = context.resolve(Text(label).font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundStyle(textColor))
        let measured = text.measure(in: size)
        let width = measured.width + 8
        let height = measured.height + 3
        let rect = CGRect(x: max(2, min(size.width - width - 2, point.x)), y: max(2, point.y - height - 2),
                          width: width, height: height)
        context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(background))
        context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
    }
}
