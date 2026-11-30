import SwiftUI
import ImageIO

private typealias ReviewViewState<Value> = SwiftUI.State<Value>

@MainActor struct ReaderChapterReviewView: View {
    @ObservedObject var reader: Reader
    @ObservedObject var workspace: ReaderWorkspaceState
    var initialFocus: ChapterReviewItem.ID? = nil
    var initialEnhancement: ChapterExport.Enhancement? = nil
    @StateObject private var review = ChapterReviewSession()
    @Environment(\.dismiss) private var dismiss
    @ReviewViewState private var showsQueue = false
    @ReviewViewState private var showsUnavailable = false
    @ReviewViewState private var originalReady: URL?

    private var activeBlock: TextBlock? {
        guard let item = review.current, reader.selected == item.image,
              reader.selectedBlock == item.blockID else { return nil }
        return reader.page?.blocks.first { $0.id == item.blockID }
    }

    private var draftPending: Bool {
        guard let item = review.current, reader.selected == item.image, let cache = reader.editCacheIdentity,
              let draft = workspace.drafts[ReaderDraftKey(cache: cache, blockID: item.blockID)] else { return false }
        return draft.changed && draft.phase != .saved
    }

    private var processing: Bool {
        reader.busy || reader.loadingPage || reader.preparingImage || reader.openingFolder
    }

    private var canNavigate: Bool { !review.isLoading && !processing && !draftPending }
    private var confirming: Bool { review.isLoading && review.current != nil }
    private var canClose: Bool { !reader.busy && !draftPending && !review.confirmingText }
    private var canConfirm: Bool {
        canNavigate && review.isFocused(reader) && originalReady == review.current?.image
    }

    private var focusedRevision: String? {
        guard !draftPending, review.isFocused(reader) else { return nil }
        return reader.displayedPageRevision
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if review.isScanning && review.current == nil && review.targetNotice == nil {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在检查对白和排版…").font(.headline)
                    Text("已检查 \(review.scannedCount) / \(review.pageCount) 页").monospacedDigit()
                        .foregroundStyle(ReaderPalette.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let item = review.current {
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        original(item).frame(maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        editor(item)
                            .frame(width: min(405, max(310, geometry.size.width * 0.44)))
                            .disabled(confirming)
                    }
                }
            } else {
                emptyState
            }
            Divider()
            footer
        }
        .frame(minWidth: 730, idealWidth: 830, minHeight: 475, idealHeight: 540)
        .foregroundStyle(ReaderPalette.text).background(ReaderPalette.bar).tint(ReaderPalette.accent)
        .interactiveDismissDisabled(!canClose)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapter-review-sheet")
        .onAppear { review.start(reader: reader, initialFocus: initialFocus, enhancement: initialEnhancement) }
        .onChange(of: focusedRevision) { _, revision in
            if revision != nil { review.recheckEditedPage(reader: reader) }
        }
        .onDisappear { review.close() }
        .onChange(of: reader.files) { _, _ in dismiss() }
        .onChange(of: reader.processingMode) { _, _ in dismiss() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("整章校对").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(reader.folderName + " · " + (reader.processingMode == "vision" ? "视觉辅助" : "普通翻译"))
                    .font(.callout).lineLimit(1).truncationMode(.middle).foregroundStyle(ReaderPalette.secondary)
            }
            Spacer(minLength: 4)
            if !coverageSummary.isEmpty {
                Button {
                    showsUnavailable.toggle()
                } label: {
                    Label(coverageSummary, systemImage: "exclamationmark.circle")
                }
                .buttonStyle(.borderless).font(.callout)
                .popover(isPresented: $showsUnavailable) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(Array((review.unavailablePages + review.partialPages).enumerated()), id: \.offset) { _, reason in
                                Text(reason).font(.callout).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }.frame(width: 350, height: 210)
                }
            }
            if !review.items.isEmpty {
                Button {
                    showsQueue.toggle()
                } label: {
                    Label("待校对 \(review.items.count) 框", systemImage: "list.bullet").monospacedDigit()
                }.disabled(!canNavigate)
                    .accessibilityIdentifier("chapter-review-queue")
                    .popover(isPresented: $showsQueue) { queue }
            }
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var coverageSummary: String {
        var parts: [String] = []
        if !review.unavailablePages.isEmpty { parts.append("\(review.unavailablePages.count) 页未检查") }
        if !review.partialPages.isEmpty { parts.append("\(review.partialPages.count) 页部分检查") }
        return parts.joined(separator: " · ")
    }

    private var queue: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(review.items) { item in
                        Button {
                            guard canNavigate else { return }
                            showsQueue = false
                            review.focus(item, reader: reader)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                let excerpt = item.source.isEmpty ? item.translation : item.source
                                Text("第 \(item.pageNumber) 页 · 框 " + item.blockID + (excerpt.isEmpty ? "" : " · " + excerpt))
                                    .font(.callout).lineLimit(1)
                                Text(item.reasons.joined(separator: " · "))
                                    .font(.caption).lineLimit(1).foregroundStyle(ReaderPalette.secondary)
                            }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
                                .background(item.id == review.current?.id ? ReaderPalette.selection : .clear,
                                            in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).id(item.id)
                            .accessibilityIdentifier("chapter-review-item-\(item.pageNumber)-\(item.blockID)")
                    }
                }.padding(6)
            }.onAppear { if let id = review.current?.id { proxy.scrollTo(id, anchor: .center) } }
        }.frame(width: 330, height: 270)
    }

    private func original(_ item: ChapterReviewItem) -> some View {
        VStack(spacing: 0) {
            if let block = activeBlock, let page = reader.page {
                ChapterReviewOriginalView(url: item.image, pageNumber: item.pageNumber, block: block,
                                          canvas: CGSize(width: page.width, height: page.height),
                                          originalReady: $originalReady)
            } else {
                VStack(spacing: 8) {
                    if processing {
                        ProgressView().controlSize(.small)
                        Text("正在定位原图…")
                    } else {
                        Image(systemName: "photo")
                        Text("无法定位这个气泡。")
                        Text(item.image.lastPathComponent).font(.caption)
                    }
                }.foregroundStyle(ReaderPalette.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.background(ReaderPalette.canvas)
    }

    private func editor(_ item: ChapterReviewItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    if item.needsConfirmation {
                        Label("入队原因", systemImage: "exclamationmark.circle").font(.callout.weight(.semibold))
                    }
                    ForEach(item.needsConfirmation ? item.issue?.reasons ?? [] : [], id: \.self) { reason in
                        Text(reason).font(.callout).textSelection(.enabled)
                    }
                    if let previous = item.issue?.ocr_change?.previous, !previous.isEmpty {
                        DisclosureGroup("上次识别的对白（\(previous.count)）") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(previous) { block in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("旧框 " + block.id).font(.caption).foregroundStyle(ReaderPalette.secondary)
                                        Text(verbatim: block.source)
                                        if !block.translation.isEmpty {
                                            Text(verbatim: block.translation).fontWeight(.medium)
                                        }
                                        if let whole = block.dialogue_translation, !whole.isEmpty, whole != block.translation,
                                           previous.first(where: { $0.dialogue_translation == whole })?.id == block.id {
                                            Text("旧整段译文　" + whole).fontWeight(.medium)
                                        }
                                    }.textSelection(.enabled)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                        }
                        .font(.callout)
                        .accessibilityIdentifier("chapter-review-previous-ocr")
                        .id(item.id)
                    }
                }.padding(item.needsConfirmation ? 12 : 0).frame(maxWidth: .infinity, alignment: .leading)
                if item.needsConfirmation { Divider() }
                if let block = activeBlock, let cache = reader.editCacheIdentity {
                    if let layout = review.selectedLayout {
                        ChapterLayoutReviewEditor(reader: reader, block: block, issue: layout,
                            feedback: review.layoutFeedback, isPending: item.layout != nil,
                            isDisabled: !canNavigate || !review.isFocused(reader),
                            recheck: { review.recheckLayout(reader: reader) })
                            .id(item.id)
                        Divider()
                    } else if let feedback = review.layoutFeedback {
                        Text(feedback).font(.callout).padding(12)
                    }
                    let key = ReaderDraftKey(cache: cache, blockID: block.id)
                    ReaderSelectedBlockEditor(reader: reader, workspace: workspace, block: block, key: key,
                                              showsTypography: .constant(false), showsTypographyDetails: .constant(false),
                                              isChapterReview: true)
                        .id(key)
                } else if !processing {
                    Text("请重新检查本章，读取最新的文字框。").padding(12)
                }
                if let message = review.error ?? reader.error ?? reader.pageLoadError {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(ReaderPalette.secondary)
                        .textSelection(.enabled).padding(12)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.background(ReaderPalette.inspector)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            if let notice = review.targetNotice {
                Image(systemName: "doc.text.magnifyingglass").font(.largeTitle)
                Text(notice).font(.headline).textSelection(.enabled)
                if !review.items.isEmpty { Text("可在待校对列表中选择其他对白。").font(.callout) }
            } else if let error = review.error {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                Text("未能读取校对结果").font(.headline)
                Text(error).font(.callout).textSelection(.enabled)
            } else if !review.items.isEmpty {
                Image(systemName: "list.bullet").font(.largeTitle)
                Text("还有 \(review.items.count) 个框待校对").font(.headline)
                Text("从右上角的待校对列表选择对白。").font(.callout)
            } else if !review.unavailablePages.isEmpty && review.scannedCount == review.unavailablePages.count {
                Image(systemName: "doc.text.magnifyingglass").font(.largeTitle)
                Text("本章暂无可校对的页面").font(.headline)
                Text("可从右上角查看未检查的页面和原因。").font(.callout)
            } else {
                Image(systemName: "checkmark.circle").font(.largeTitle)
                Text(review.confirmedCount > 0 ? "已检查的疑点已处理完毕" : "已检查的页面没有待校对疑点").font(.headline)
                Text("本章 \(review.pageCount) 页" + (coverageSummary.isEmpty ? "" : " · " + coverageSummary))
                    .font(.callout)
            }
        }.foregroundStyle(ReaderPalette.secondary).padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("已处理 \(review.confirmedCount) / \(review.totalCount) 框")
                    .font(.callout.weight(.medium)).monospacedDigit()
                    .accessibilityIdentifier("chapter-review-progress")
                if draftPending {
                    Text("保存或撤销修改后可继续。").font(.caption)
                } else if confirming {
                    Text("正在核对这处对白和排版…").font(.caption)
                } else if review.isScanning {
                    Text("已检查 \(review.scannedCount) / \(review.pageCount) 页").font(.caption).monospacedDigit()
                } else if reader.busy {
                    Text(reader.message).font(.caption).lineLimit(1).help(reader.message)
                }
            }.foregroundStyle(ReaderPalette.secondary)
            if reader.busy {
                ProgressView().controlSize(.small)
                Button("停止处理") { reader.cancel() }.buttonStyle(.link)
            }
            Spacer(minLength: 4)
            if !review.isLoading && !review.isScanning {
                Button { review.refresh(reader: reader) } label: {
                    Label("重新检查", systemImage: "arrow.clockwise")
                }.accessibilityIdentifier("chapter-review-refresh").disabled(!canNavigate)
            }
            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("chapter-review-close").disabled(!canClose)
            if let item = review.current, item.needsConfirmation {
                Button(item.layout != nil ? "确认译文" : (review.items.count == 1 ? "确认并完成" : "确认并到下一处")) {
                    guard canConfirm else { return }
                    review.confirmAndAdvance(reader: reader)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(ReaderPrimaryButtonStyle())
                .disabled(!canConfirm)
                .accessibilityIdentifier("chapter-review-confirm")
            } else if let item = review.current, item.layout == nil || review.items.contains(where: { $0.id != item.id }) {
                Button(review.items.isEmpty ? "完成" : "下一处") { review.advance(reader: reader) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(ReaderPrimaryButtonStyle()).disabled(!canNavigate)
                    .accessibilityIdentifier("chapter-review-next")
            }
        }.padding(.horizontal, 16).frame(minHeight: 54)
    }
}

private struct ChapterReviewOriginalView: View {
    let url: URL
    let pageNumber: Int
    let block: TextBlock
    let canvas: CGSize
    @Binding var originalReady: URL?
    @ReviewViewState private var bitmap: CGImage?
    @ReviewViewState private var loadedURL: URL?
    @ReviewViewState private var wholePage = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("第 \(pageNumber) 页").font(.callout.weight(.semibold))
                Text(url.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(ReaderPalette.secondary)
                Spacer(minLength: 5)
                Picker("原图范围", selection: $wholePage) {
                    Text("气泡").tag(false)
                    Text("整页").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 98).controlSize(.small)
                    .accessibilityIdentifier("chapter-review-preview-mode")
            }.padding(.horizontal, 12).frame(height: 40).background(ReaderPalette.bar)
            if loadedURL == url {
                if let bitmap {
                    preview(bitmap)
                } else {
                    Text("无法打开这张原图。").foregroundStyle(ReaderPalette.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            originalReady = nil
            let output = await Task.detached(priority: .userInitiated) { Self.readOriginal(url) }.value
            guard !Task.isCancelled else { return }
            bitmap = output
            loadedURL = url
            originalReady = output == nil ? nil : url
        }
        .onChange(of: block.id) { _, _ in wholePage = false }
        .onChange(of: url) { _, _ in wholePage = false }
    }

    nonisolated private static func readOriginal(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private func preview(_ bitmap: CGImage) -> some View {
        let bounds = CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height)
        let scale = CGAffineTransform(scaleX: bounds.width / max(1, canvas.width),
                                      y: bounds.height / max(1, canvas.height))
        let boxes = block.cropSourceRects.map { $0.applying(scale).intersection(bounds) }.filter { !$0.isEmpty }
        let target = boxes.reduce(CGRect.null) { $0.union($1) }
        let margin = target.isNull ? 0 : max(14, max(target.width, target.height) * 0.18)
        let region = wholePage || target.isNull ? bounds : target.insetBy(dx: -margin, dy: -margin).integral.intersection(bounds)
        let cropped = region == bounds ? bitmap : bitmap.cropping(to: region)
        return VStack(spacing: 0) {
            if let cropped {
                GeometryReader { geometry in
                    let fit = min(geometry.size.width / region.width, geometry.size.height / region.height)
                    let size = CGSize(width: region.width * fit, height: region.height * fit)
                    Image(decorative: cropped, scale: 1).resizable().interpolation(.high)
                        .frame(width: size.width, height: size.height)
                        .overlay {
                            Canvas { context, _ in
                                for box in boxes {
                                    let rect = CGRect(x: (box.minX - region.minX) * fit, y: (box.minY - region.minY) * fit,
                                                      width: box.width * fit, height: box.height * fit)
                                    let path = Path(roundedRect: rect.insetBy(dx: -1.5, dy: -1.5), cornerRadius: 2)
                                    context.stroke(path, with: .color(.white.opacity(0.85)), lineWidth: 3)
                                    context.stroke(path, with: .color(ReaderPalette.marker), lineWidth: 1.5)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }.padding(10)
            }
            if target.isNull {
                Text("缺少有效的文字框坐标，已显示整页。").font(.caption).padding(.bottom, 8)
            }
        }.accessibilityElement(children: .ignore)
            .accessibilityLabel("第 \(pageNumber) 页" + (region == bounds ? "整页原图" : "气泡原图局部") + "，文字框 " + block.id)
            .accessibilityIdentifier("chapter-review-original")
    }
}
