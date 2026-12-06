import SwiftUI

private typealias ReleaseViewState<Value> = SwiftUI.State<Value>

@MainActor struct ReaderChapterCacheReleaseView: View {
    let target: Reader.ChapterCacheTarget
    let report: NativeChapterCacheReport
    let release: (Set<ChapterCacheMode>, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @ReleaseViewState private var clearDisplay = true
    @ReleaseViewState private var includeOtherMode = false

    private var otherMode: ChapterCacheMode { target.mode == .text ? .vision : .text }
    private var modes: Set<ChapterCacheMode> {
        includeOtherMode ? [target.mode, otherMode] : [target.mode]
    }

    var body: some View {
        let count = report.affectedPageCount(modes: modes, clearDisplay: clearDisplay)
        let importablePages = report.pages.filter { page in
            modes.contains { page.cache(for: $0).seeded }
        }.count
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "trash").font(.title2).foregroundStyle(.red)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("释放「\(target.folder)」的识别缓存？").font(.title3.bold())
                    Text("范围为整章，共 \(target.pages.count) 页。")
                        .foregroundStyle(ReaderPalette.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                ForEach(ChapterCacheMode.allCases, id: \.self) { mode in
                    HStack {
                        Text(mode.name)
                        Spacer()
                        Text("已缓存 \(report.cachedPageCount(mode)) / \(target.pages.count) 页")
                            .monospacedDigit()
                    }
                }
                Divider()
                Label("清除当前模式（\(target.mode.name)）的识别、译文和上一版备份", systemImage: "lock.fill")
                Toggle("同时清除对应页面的中文回填显示缓存", isOn: $clearDisplay)
                if report.hasArtifacts(otherMode) {
                    Toggle("同时清除\(otherMode.name)的识别、译文和上一版备份", isOn: $includeOtherMode)
                }
                if importablePages > 0 {
                    Text("所选范围中有 \(importablePages) 页可从旧版缓存或普通译文载入。释放后将停止为这些页面自动导入旧结果。")
                        .font(.callout).foregroundStyle(ReaderPalette.secondary)
                }
            }
            .toggleStyle(.checkbox)
            .padding(14)
            .background(ReaderPalette.inspector, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderPalette.separator))

            Text("仅清理所选缓存，原始漫画图片、超分大图及本作译名词表都会保留。内容完全相同的图片副本共用的缓存条目也会释放。已保存的对白修改会随所选译文一起清除，释放后无法通过「恢复上一版缓存」撤销。")
                .font(.callout).foregroundStyle(ReaderPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if count == 0 {
                    Text("所选范围没有可释放的缓存。").font(.callout)
                        .foregroundStyle(ReaderPalette.secondary)
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("释放缓存（\(count) 页）", role: .destructive) { release(modes, clearDisplay) }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(count == 0)
                    .accessibilityIdentifier("confirm-clear-chapter-cache")
            }
        }
        .padding(24).frame(width: 480)
        .foregroundStyle(ReaderPalette.text)
        .tint(ReaderPalette.accent)
        .background(ReaderPalette.bar)
        .onExitCommand { dismiss() }
    }
}
