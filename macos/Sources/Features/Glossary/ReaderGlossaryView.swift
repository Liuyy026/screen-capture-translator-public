import SwiftUI

private typealias ReaderGlossaryViewState<Value> = SwiftUI.State<Value>

private enum GlossarySheet: Identifiable {
    case add, edit(GlossaryTerm), correct(GlossaryRow)
    var id: [String] {
        switch self {
        case .add: return ["add"]
        case .edit(let term): return ["edit", term.source]
        case .correct(let row): return ["correct"] + row.id
        }
    }
}

struct ReaderGlossaryView: View {
    @ObservedObject var reader: Reader
    @ObservedObject var workspace: ReaderWorkspaceState
    let chapter: URL
    @Environment(\.dismiss) private var dismiss
    @ReaderGlossaryViewState private var review = false
    @ReaderGlossaryViewState private var book: GlossaryBook?
    @ReaderGlossaryViewState private var sheet: GlossarySheet?
    @ReaderGlossaryViewState private var removing: GlossaryTerm?
    @ReaderGlossaryViewState private var problem: String?
    @ReaderGlossaryViewState private var rows: [GlossaryRow] = []
    @ReaderGlossaryViewState private var pageNotes: [String] = []
    @ReaderGlossaryViewState private var checked = 0
    @ReaderGlossaryViewState private var compared = 0
    @ReaderGlossaryViewState private var failures = 0
    @ReaderGlossaryViewState private var scanning = false
    @ReaderGlossaryViewState private var refreshing = UUID()
    @ReaderGlossaryViewState private var kept: Set<String> = []
    @ReaderGlossaryViewState private var showKept = false

    private var modeName: String { reader.processingMode == "vision" ? "视觉辅助" : "普通翻译" }
    private var visibleRows: [GlossaryRow] { rows.filter { showKept || !kept.contains($0.decisionKey) } }
    private var keptCount: Int { rows.filter { kept.contains($0.decisionKey) }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本作译名").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(ReaderControlButtonStyle())
                    .keyboardShortcut(.cancelAction).accessibilityIdentifier("glossary-done")
            }
            Picker("本作译名", selection: $review) {
                Text("译名表").tag(false)
                Text("核对旧译文").tag(true)
            }.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("glossary-tabs")
            if let problem { ReaderWarningBanner(text: problem) }
            if let book {
                if review { reviewPane(book) } else { termsPane(book) }
            } else if problem == nil { ProgressView() }
            else { Button("重新读取") { refreshing = UUID() }.buttonStyle(ReaderControlButtonStyle()) }
            Spacer(minLength: 0)
        }.padding(20).frame(minWidth: 620, idealWidth: 680, minHeight: 460, idealHeight: 535)
        .foregroundStyle(ReaderPalette.text)
        .background(ReaderPalette.bar)
        .tint(ReaderPalette.accent)
        .task { kept = reader.glossary.keptDecisions() }
        .task(id: refreshing) {
            scanning = review
            do {
                let current = try await reader.glossary.list(chapter: chapter)
                try Task.checkCancellation()
                book = current
                problem = nil
                if review && !current.entries.isEmpty { await scan() }
                else { scanning = false }
            } catch {
                guard !Task.isCancelled else { return }
                book = nil
                scanning = false
                problem = error.localizedDescription
            }
        }
        .onChange(of: review) { _, _ in refreshing = UUID() }
        .sheet(item: $sheet) { selected in
            switch selected {
            case .add:
                GlossaryTermEditor(client: reader.glossary, chapter: chapter, didSave: updatedBook)
            case .edit(let term):
                GlossaryTermEditor(client: reader.glossary, chapter: chapter, editing: term, didSave: updatedBook)
            case .correct(let row):
                GlossaryCorrectionEditor(client: reader.glossary, row: row) {
                    if reader.editCacheIdentity == row.inspection.cache { reader.reloadPage() }
                    refreshing = UUID()
                }
            }
        }
        .alert("移除这条译名？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { term in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                guard let book else { return }
                Task {
                    do { updatedBook(try await reader.glossary.remove(chapter: chapter, work: book.work, term: term)) }
                    catch { problem = error.localizedDescription }
                }
            }
        } message: { term in Text("「\(term.source)」对应的「\(term.target)」将从本作译名表移除。") }
    }

    private func updatedBook(_ value: GlossaryBook) {
        book = value
        problem = nil
        rows = []
        refreshing = UUID()
    }

    private func termsPane(_ book: GlossaryBook) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(book.exists ? "作品文件夹" : "首次保存时可选择作品文件夹").font(.subheadline)
                Spacer()
                Button { refreshing = UUID() } label: { Label("刷新译名表", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .buttonStyle(ReaderControlButtonStyle())
                    .help("刷新译名表")
                Button("添加译名…") { sheet = .add }
                    .buttonStyle(ReaderControlButtonStyle())
                    .accessibilityIdentifier("glossary-add")
            }
            Text(book.work).font(.caption).foregroundStyle(ReaderPalette.secondary).textSelection(.enabled)
            if book.entries.isEmpty {
                ContentUnavailableView("还没有本作译名", systemImage: "text.book.closed",
                    description: Text("在校对好的对白下点「记为本作译名」，或在这里添加人名和称呼。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ReaderPalette.inspector, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderPalette.separator))
            } else {
                List(book.entries) { term in
                    HStack {
                        Text(term.source).textSelection(.enabled)
                        Image(systemName: "arrow.right").foregroundStyle(ReaderPalette.secondary).accessibilityHidden(true)
                        Text(term.target).textSelection(.enabled)
                        Spacer()
                        Button("编辑") { sheet = .edit(term) }
                        Button("移除") { removing = term }
                    }.buttonStyle(.borderless).padding(.vertical, 4)
                        .listRowBackground(Color.clear)
                }
                .scrollContentBackground(.hidden)
                .background(ReaderPalette.inspector, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderPalette.separator))
            }
        }
    }

    @ViewBuilder private func reviewPane(_ book: GlossaryBook) -> some View {
        if book.entries.isEmpty {
            Text("先添加一条译名，再核对本章已有的翻译。").foregroundStyle(ReaderPalette.secondary)
            Button("重新读取译名表") { refreshing = UUID() }.buttonStyle(ReaderControlButtonStyle())
        } else {
            HStack {
                Text("\(reader.folderName) · \(modeName) · \(checked)/\(reader.files.count) 页").font(.callout)
                Spacer()
                Button("重新检查") { refreshing = UUID() }
                    .buttonStyle(ReaderControlButtonStyle()).disabled(scanning)
            }
            if scanning || checked < reader.files.count {
                ProgressView(value: Double(checked), total: Double(max(reader.files.count, 1)))
            } else {
                Text("有可核对译文 \(compared) 页 · 无可核对译文 \(checked - compared - failures) 页 · 检查失败 \(failures) 页")
                    .font(.caption).foregroundStyle(ReaderPalette.secondary)
                HStack {
                    Text("待核对 \(rows.count - keptCount) 句").font(.headline)
                    Spacer()
                    Toggle("显示已保留（\(keptCount)）", isOn: $showKept).toggleStyle(.checkbox)
                        .accessibilityIdentifier("glossary-show-kept")
                }
                if !pageNotes.isEmpty {
                    DisclosureGroup("页面提示（\(pageNotes.count)）") {
                        ScrollView { Text(pageNotes.joined(separator: "\n")).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(maxHeight: 75).font(.caption).foregroundStyle(ReaderPalette.secondary)
                    }
                }
                if compared == 0 {
                    Text(failures == checked ? "本次未能检查任何页面。请查看页面提示后重试。" : "本次没有可核对的已译对白。")
                        .foregroundStyle(ReaderPalette.secondary)
                } else if visibleRows.isEmpty {
                    Text("已核对的译文中没有待处理的项目。").foregroundStyle(ReaderPalette.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(visibleRows) { row in
                                reviewRow(row)
                                Divider().overlay(ReaderPalette.separator)
                            }
                        }.padding(12)
                    }
                    .background(ReaderPalette.inspector, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderPalette.separator))
                }
            }
        }
    }

    private func reviewRow(_ row: GlossaryRow) -> some View {
        let retained = kept.contains(row.decisionKey)
        let hasDraft = workspace.hasUnsavedDrafts(in: row.inspection.cache)
        return VStack(alignment: .leading, spacing: 5) {
            Text("第 \(row.pageNumber) 页 · \(row.image.lastPathComponent) · 框 \(row.finding.block_id)")
                .font(.caption).foregroundStyle(ReaderPalette.secondary)
            Text(row.finding.source).textSelection(.enabled)
            Text(row.finding.translation).fontWeight(.medium).textSelection(.enabled)
            Text(row.finding.terms.map { "\($0.source) → \($0.target)" }.joined(separator: "，"))
                .font(.callout).foregroundStyle(ReaderPalette.secondary).textSelection(.enabled)
            HStack {
                if retained {
                    Button("重新列入") { kept = reader.glossary.keep(false, row: row) }
                } else {
                    Button("保留现译") { kept = reader.glossary.keep(true, row: row) }
                        .accessibilityIdentifier("glossary-keep")
                    if !row.whole && row.inspection.revision != nil {
                        Button("修改这句…") { sheet = .correct(row) }.disabled(hasDraft)
                            .accessibilityIdentifier("glossary-correct")
                    } else {
                        Button(row.whole ? "定位整段" : "打开此页") {
                            workspace.showsInspector = true
                            reader.openGlossaryRow(row)
                            dismiss()
                        }
                            .disabled(reader.editCacheIdentity.map(workspace.hasUnsavedDrafts(in:)) == true)
                    }
                }
                if hasDraft { Text("请先保存或撤销本页的对白草稿。").font(.caption).foregroundStyle(ReaderPalette.secondary) }
            }.controlSize(.small)
            if row.whole {
                Text("旧缓存只保存了整段译文。需要逐框修改时，可定位此页，运行「识别并翻译」后再检查。")
                    .font(.caption).foregroundStyle(ReaderPalette.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func scan() async {
        scanning = true
        checked = 0
        compared = 0
        failures = 0
        rows = []
        pageNotes = []
        let files = reader.files, mode = reader.processingMode, enhancement = reader.srSettings
        var results: [GlossaryRow] = [], notes: [String] = []
        for (index, image) in files.enumerated() {
            do {
                try Task.checkCancellation()
                let reply = try await reader.glossary.scan(image: image, mode: mode, enhancement: enhancement)
                try Task.checkCancellation()
                if reply.compared { compared += 1 }
                results += reply.items.map { GlossaryRow(image: image, pageNumber: index + 1,
                                                         mode: mode, inspection: reply, finding: $0) }
                results += (reply.whole_items ?? []).map { GlossaryRow(image: image, pageNumber: index + 1,
                                                                      mode: mode, inspection: reply, finding: $0, whole: true) }
                if let note = reply.note { notes.append("第 \(index + 1) 页 · " + note) }
            } catch {
                if Task.isCancelled { return }
                failures += 1
                notes.append("第 \(index + 1) 页检查失败 · " + error.localizedDescription)
            }
            checked = index + 1
        }
        rows = results
        pageNotes = notes
        scanning = false
    }
}

private struct GlossaryCorrectionEditor: View {
    let client: WorkGlossaryClient
    let row: GlossaryRow
    let didSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editorFocused: Bool
    @ReaderGlossaryViewState private var text = ""
    @ReaderGlossaryViewState private var saving = false
    @ReaderGlossaryViewState private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("修改第 \(row.pageNumber) 页 · 框 \(row.finding.block_id)").font(.title2.bold())
            Text(row.finding.source).textSelection(.enabled)
            Text(row.finding.terms.map { "\($0.source) → \($0.target)" }.joined(separator: "，"))
                .foregroundStyle(ReaderPalette.secondary).textSelection(.enabled)
            Text("修改后的整句译文").font(.headline)
            TextEditor(text: $text)
                .scrollContentBackground(.hidden)
                .font(.body)
                .padding(.horizontal, 4).padding(.vertical, 6)
                .frame(height: 80)
                .focused($editorFocused)
                .readerFieldSurface(focused: editorFocused)
                .accessibilityIdentifier("glossary-replacement")
            Text("相同图片共用本模式的页面缓存。").font(.caption).foregroundStyle(ReaderPalette.secondary)
            if let problem { ReaderWarningBanner(text: problem) }
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(ReaderControlButtonStyle())
                    .keyboardShortcut(.cancelAction).disabled(saving)
                Button("只修改这句") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            try await client.apply(row, replacement: text)
                            didSave()
                            dismiss()
                        } catch { problem = error.localizedDescription + "。可取消并重新检查。" }
                    }
                }
                .buttonStyle(ReaderPrimaryButtonStyle())
                .disabled(saving || text == row.finding.translation || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("glossary-apply")
            }
        }.padding(20).frame(width: 500)
        .foregroundStyle(ReaderPalette.text)
        .background(ReaderPalette.bar)
        .tint(ReaderPalette.accent)
        .onAppear { text = row.finding.translation }
        .interactiveDismissDisabled(saving)
    }
}
