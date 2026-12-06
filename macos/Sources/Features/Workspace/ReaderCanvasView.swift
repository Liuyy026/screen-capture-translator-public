import SwiftUI
import AppKit

private typealias ViewState<Value> = SwiftUI.State<Value>

struct ReaderCanvasView: View {
    @ObservedObject var reader: Reader
    @ObservedObject var controller: ImagePanController
    let image: NSImage
    let showsSelection: Bool
    let cropZoom: ReaderCropZoom?
    @Binding var frameFitWarning: String?
    let select: (String) -> Void
    let setCropZoom: (ReaderCropZoom.Mode) -> Void
    @ViewState private var framePreview: FramePreview?

    private struct FramePreview {
        let identity: String
        let blockID: String
        let frame: CGRect
        let presentation: ReadingPresentation?
    }

    var body: some View {
        GeometryReader { geometry in
            let session = reader.cropSession
            let cropView = session.map {
                ReaderCropZoom.current(in: $0, override: cropZoom)
                    .viewport(session: $0, image: image.size, viewport: geometry.size)
            }
            let layout = cropView?.layout
                ?? ReaderCanvasGeometry.layout(image: image.size, viewport: geometry.size, zoom: reader.zoom)
            let imageFrame = CGRect(origin: layout.inset, size: layout.image)
            PannableImageScrollView(controller: controller, documentSize: layout.document, pageID: reader.selected,
                                    imageFrame: imageFrame, zoom: layout.zoom, cropSessionID: session?.id,
                                    cropScrollRequest: cropView?.request, setZoom: { zoom in
                if session != nil { setCropZoom(.custom(zoom)) }
                else { reader.zoom = zoom }
            }) {
                ZStack(alignment: .topLeading) {
                    if session == nil {
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture(count: 2, coordinateSpace: .local) { point in
                                clearSelection(at: point, layout: layout)
                            }
                    }
                    imageWithOverlays(size: layout.image)
                        .overlay {
                            if let session {
                                ReaderCropCanvas(session: session, page: reader.page,
                                                 select: reader.selectCrop, activate: reader.activateCrop)
                            }
                        }
                        .offset(x: layout.inset.x, y: layout.inset.y)
                }.frame(width: layout.document.width, height: layout.document.height, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .help(session == nil
                          ? "双指捏合缩放，放大后可按住鼠标左键拖动图片。单击文字框定位对白，双击空白处取消选中。"
                          : "拖动框选，单击琥珀色选区切换。双指捏合缩放，滚动或按住 Option 拖动可移动画面。")
            }.onChange(of: reader.zoom) { _, _ in controller.endDrag(); framePreview = nil }
                .onChange(of: reader.frameEditIdentity) { _, _ in resetFrameEdit() }
                .onChange(of: reader.selectedBlock) { _, _ in frameFitWarning = nil }
                .onChange(of: reader.displayMode) { _, _ in resetFrameEdit() }
                .onChange(of: reader.cropSession?.id) { _, _ in resetFrameEdit() }
                .onDisappear { resetFrameEdit() }
                .overlay(alignment: .topLeading) {
                    if let session, session.scope != nil {
                        cropScopeControls(mode: ReaderCropZoom.current(in: session, override: cropZoom).mode)
                            .padding(12)
                    }
                }
        }.background(ReaderPalette.canvas).accessibilityElement(children: .contain)
            .accessibilityIdentifier("reader-canvas")
    }

    private func resetFrameEdit() {
        framePreview = nil
        frameFitWarning = nil
    }

    private func cropScopeControls(mode: ReaderCropZoom.Mode) -> some View {
        HStack(spacing: 8) {
            Button(mode == .page ? "放大到选区" : "显示整页") {
                setCropZoom(mode == .page ? .scope : .page)
            }.buttonStyle(ReaderControlButtonStyle())
                .accessibilityIdentifier(mode == .page ? "crop-focus-scope" : "crop-show-page")
            if mode == .scope {
                Text("已放大到你圈的范围")
                    .foregroundStyle(ReaderPalette.secondary)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(ReaderPalette.bar, in: Capsule())
                    .allowsHitTesting(false)
            }
        }.font(.system(size: 11))
    }

    private func clearSelection(at point: CGPoint, layout: ReaderCanvasGeometry.Layout) {
        let imagePoint = CGPoint(x: point.x - layout.inset.x, y: point.y - layout.inset.y)
        if CGRect(origin: .zero, size: layout.image).contains(imagePoint), let page = reader.page,
           page.blocks.contains(where: {
               ReaderCanvasGeometry.blockFrame($0, page: page, size: layout.image)?.contains(imagePoint) == true
           }) { return }
        reader.clearBlockSelection()
    }

    private func imageWithOverlays(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Image(nsImage: image).resizable().frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
            if reader.cropSession == nil, reader.displayMode != 0, let page = reader.page, page.width > 0, page.height > 0 {
                if reader.displayMode == 2 {
                    ReadingPageOverlays(items: displayedPresentations, scale: size.width / Double(page.width),
                                        verticalScale: size.height / Double(page.height),
                                        selectRegion: { item in
                                            if let id = item.region.block_ids.first { select(id) }
                                        })
                }
                let markers = ReaderBlockMarker.layout(page: page, size: size, boxMode: reader.displayMode == 1)
                ForEach(markers) { marker in region(marker) }
                ForEach(markers) { marker in
                    if let badge = marker.badge {
                        Text(verbatim: String(marker.number))
                            .font(Font(ReaderBlockMarker.font))
                            .lineLimit(1).fixedSize()
                            .foregroundStyle(.white)
                            .frame(width: badge.width, height: badge.height)
                            .background(ReaderPalette.marker, in: RoundedRectangle(cornerRadius: 3))
                            .offset(x: badge.minX, y: badge.minY)
                    }
                }.allowsHitTesting(false).accessibilityHidden(true)
                if reader.displayMode == 2, let identity = reader.frameEditIdentity, let regions = reader.readingRegions {
                    textEditor(page: page, regions: regions, identity: identity, size: size)
                }
            }
        }.frame(width: size.width, height: size.height)
    }

    private var displayedPresentations: [ReadingPresentation] {
        var items = reader.readingPresentations
        guard let preview = framePreview, preview.identity == reader.frameEditIdentity, let item = preview.presentation else { return items }
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
        return items
    }

    private func textEditor(page: PageResult, regions: [ReadingRegion], identity: String, size: CGSize) -> some View {
        let pageSize = CGSize(width: page.width, height: page.height)
        let bounds = CGRect(origin: .zero, size: pageSize)
        let targets = page.blocks.compactMap { block -> ReaderTextFrameEditor.Target? in
            guard block.needsReadingOverlay, let region = regions.first(where: { $0.block_ids.contains(block.id) }),
                  let rect = reader.editingFrame(for: block, in: region, page: page) else { return nil }
            let frame = rect.intersection(bounds)
            return frame.isEmpty ? nil : ReaderTextFrameEditor.Target(id: block.id, frame: frame)
        }
        return ReaderTextFrameEditor(targets: targets, pageSize: pageSize,
            identity: identity + "/\(size.width)x\(size.height)", selectedID: reader.selectedBlock,
            editable: showsSelection && !reader.busy && !reader.loadingPage && !reader.openingFolder,
            invalidPreview: framePreview != nil && framePreview?.presentation == nil,
            select: { select($0) }, update: { id, frame, commit in
                guard reader.frameEditIdentity == identity, !reader.busy, reader.cropSession == nil,
                      let block = page.blocks.first(where: { $0.id == id }),
                      let region = regions.first(where: { $0.block_ids.contains(id) }) else { framePreview = nil; return }
                let preview: FramePreview
                if let existing = framePreview, existing.blockID == id, existing.frame == frame, existing.identity == identity {
                    preview = existing
                } else {
                    preview = FramePreview(identity: identity, blockID: id, frame: frame,
                                           presentation: reader.previewFrame(frame, for: block, in: region))
                }
                if commit {
                    resetFrameEdit()
                    if preview.presentation != nil { reader.setTextFrame(frame, for: block) }
                    else if region.block_ids.count > 1, !reader.readingPresentations.contains(where: { $0.id == region.id }),
                            reader.canStageFrame(frame, for: block, sharing: region) {
                        if reader.setTextFrame(frame, for: block) {
                            reader.message = "已保存这条对白的位置。调整同框其余对白后可一起回填。"
                        }
                    } else { frameFitWarning = "排字框未保存。请拉宽框、缩小字号或检查同框对白。" }
                } else { framePreview = preview }
            }, cancel: { framePreview = nil })
            .frame(width: size.width, height: size.height)
            .accessibilityRepresentation {
                ForEach(targets, id: \.id) { target in
                    if let index = page.blocks.firstIndex(where: { $0.id == target.id }) {
                        Button("对白 \(index + 1)，\(page.blocks[index].translation)") { select(target.id) }
                            .accessibilityIdentifier("comic-translation-" + target.id)
                    }
                }
            }
    }

    private func region(_ marker: ReaderBlockMarker) -> some View {
        let block = marker.block
        let active = showsSelection && reader.selectedBlock == block.id
        let summary = block.needsOCRReview ? (block.ocr_review?.reason ?? "疑似非文字，请核对原图") : (block.keepsOriginal || block.translation.isEmpty ? block.source : block.translation)
        return ZStack(alignment: .topLeading) {
            Color.clear
            if marker.badge != nil {
                RoundedRectangle(cornerRadius: 3).fill(ReaderPalette.marker.opacity(active ? 0.12 : 0.035))
                RoundedRectangle(cornerRadius: 3).strokeBorder(block.error.isEmpty ? ReaderPalette.marker : Color.orange,
                                                             lineWidth: active ? 2 : 1)
            }
        }.frame(width: marker.frame.width, height: marker.frame.height).contentShape(Rectangle())
            .onTapGesture { select(block.id) }
            .help([summary, "文字框编号 " + block.id].filter { !$0.isEmpty }.joined(separator: "\n"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("定位对白 \(marker.number)").accessibilityIdentifier("comic-block-" + block.id)
            .accessibilityAddTraits(.isButton).accessibilityAction { select(block.id) }
            .offset(x: marker.frame.minX, y: marker.frame.minY)
    }
}
