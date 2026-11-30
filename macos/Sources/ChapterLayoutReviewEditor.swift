import SwiftUI

private typealias LayoutEditorState<Value> = SwiftUI.State<Value>

@MainActor struct ChapterLayoutReviewEditor: View {
    @ObservedObject var reader: Reader
    let block: TextBlock
    let issue: ChapterLayoutIssue
    let feedback: String?
    let isPending: Bool
    let isDisabled: Bool
    let recheck: () -> Void
    @LayoutEditorState private var saveError: String?

    private var region: ReadingRegion? {
        reader.readingRegions?.first { $0.block_ids.contains(block.id) && $0.rectangle != nil }
    }

    private var frame: CGRect? {
        guard let page = reader.page, let region,
              let frame = reader.editingFrame(for: block, in: region, page: page) else { return nil }
        let clipped = frame.intersection(CGRect(x: 0, y: 0, width: page.width, height: page.height))
        return clipped.isEmpty || clipped.isNull ? nil : clipped
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("导出排版", systemImage: "textformat.size").font(.callout.weight(.semibold))
                Spacer()
                Button("复查此框", action: recheck).buttonStyle(.link)
                    .accessibilityIdentifier("chapter-review-layout-recheck")
            }
            if let feedback {
                Text(feedback).font(.callout).textSelection(.enabled)
                    .accessibilityIdentifier("chapter-review-layout-result")
            } else if isPending {
                Text(issue.reason).font(.callout).textSelection(.enabled)
            }
            if issue.memberIDs.count > 1 && isPending {
                Text("这一区域有 \(issue.memberIDs.count) 个框未回填，修改后会一起复查。")
                    .font(.caption).foregroundStyle(ReaderPalette.secondary)
            }
            if issue.canAdjustTypography {
                HStack(spacing: 8) {
                    Button("加宽排字框") { widen() }
                        .disabled(!canWiden)
                        .help("将当前框加宽 25%，限制在本页范围内")
                        .accessibilityIdentifier("chapter-review-layout-widen")
                    Button("缩小字号") { shrinkFont() }
                        .disabled(nextFontSize == nil || block.keepsOriginal)
                        .accessibilityIdentifier("chapter-review-layout-shrink")
                    let size = reader.resolvedTypography(for: block).fontSize
                    Text(size.map { $0.formatted(.number.precision(.fractionLength(0...1))) + " px" } ?? "自动字号")
                        .font(.caption).foregroundStyle(ReaderPalette.secondary)
                }
                if isPending && region == nil {
                    Text(reader.readingLayoutError ?? (reader.readingRegions == nil ? "正在读取排字框…" : "当前页面没有可调宽的安全区域。"))
                        .font(.caption).foregroundStyle(ReaderPalette.secondary)
                }
            }
            if let saveError {
                Text(saveError).font(.callout).foregroundStyle(ReaderPalette.secondary).textSelection(.enabled)
            }
        }.padding(12).disabled(isDisabled)
    }

    private var canWiden: Bool {
        guard let page = reader.page, let frame else { return false }
        return !block.keepsOriginal && frame.width < Double(page.width) - 0.5
    }

    private func widen() {
        guard canWiden, let page = reader.page, let frame else { return }
        let pageWidth = Double(page.width)
        let width = min(pageWidth, max(frame.width + 2, frame.width * 1.25))
        let x = min(max(0, frame.midX - width / 2), pageWidth - width)
        let proposed = CGRect(x: x, y: frame.minY, width: width, height: frame.height)
        guard reader.setTextFrame(proposed, for: block) else {
            saveError = reader.error ?? "排字框未能保存。请重新读取页面。"
            return
        }
        saveError = nil
        recheck()
    }

    private var nextFontSize: Double? {
        guard let page = reader.page, let image = reader.selected else { return nil }
        let current = reader.resolvedTypography(for: block).fontSize ?? reader.actualTypeset(for: block)?.sourceFontSize
        // An overflowing automatic layout already tried its minimum. Start below that size.
        let sourceSize = current ?? {
            let scale = ChapterTypography.pixelScale(for: page, originalWidth: ChapterTypography.originalSize(at: image).map { Double($0.width) })
            let preferred = max(18, min(36, Double(page.width) * 0.023))
            return max(12, preferred * 0.5) / scale
        }()
        let limits = ReadingTextStyle.fontSizeRange
        guard sourceSize > limits.lowerBound else { return nil }
        return min(limits.upperBound, max(limits.lowerBound, floor(sourceSize * 0.85)))
    }

    private func shrinkFont() {
        guard let size = nextFontSize else { return }
        var style = reader.typographyOverride(for: block)
        style.fontSize = size
        reader.setTypographyOverride(style, for: block)
        guard reader.typographyOverride(for: block).fontSize == size else {
            saveError = reader.error ?? "字号未能保存。请重新读取页面。"
            return
        }
        saveError = nil
        recheck()
    }
}
