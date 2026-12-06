import SwiftUI
import AppKit

private typealias TermState<Value> = SwiftUI.State<Value>

/// NSTextView provides the selected substring on macOS 14. SwiftUI owns the editable term.
private struct SelectableDialogue: NSViewRepresentable {
    let text: String
    let label: String
    let onSelection: (String) -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var callback: (String) -> Void
        init(_ callback: @escaping (String) -> Void) { self.callback = callback }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let range = view.selectedRange()
            guard range.length > 0, NSMaxRange(range) <= (view.string as NSString).length else { return }
            callback((view.string as NSString).substring(with: range))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onSelection) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 4, height: 4)
        view.font = .systemFont(ofSize: 14)
        view.setAccessibilityLabel(label)
        view.delegate = context.coordinator
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.callback = onSelection
        if let view = scroll.documentView as? NSTextView, view.string != text { view.string = text }
    }
}

struct GlossaryTermEditor: View {
    let client: WorkGlossaryClient
    let chapter: URL
    var dialogue: (String, String)? = nil
    var editing: GlossaryTerm? = nil
    let didSave: (GlossaryBook) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: String?
    @TermState private var book: GlossaryBook?
    @TermState private var scope = ""
    @TermState private var source = ""
    @TermState private var target = ""
    @TermState private var problem: String?
    @TermState private var saving = false

    private var term: GlossaryTerm {
        GlossaryTerm(source: source.trimmingCharacters(in: .whitespacesAndNewlines),
                     target: target.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private var existing: GlossaryTerm? {
        book?.entries.first { $0.source.precomposedStringWithCompatibilityMapping == term.source.precomposedStringWithCompatibilityMapping }
    }
    private var canSave: Bool {
        book != nil && !saving && !term.source.isEmpty && !term.target.isEmpty && existing?.target != term.target
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editing == nil ? "记为本作译名" : "编辑本作译名").font(.title2.bold())
            if let dialogue {
                Text("在对白中划选人名或称呼，也可以直接填写。").foregroundStyle(ReaderPalette.secondary)
                pairedField("日文原词", quote: dialogue.0, text: $source, id: "glossary-source")
                pairedField("本作译名", quote: dialogue.1, text: $target, id: "glossary-target")
            } else {
                pairedField("日文原词", quote: nil, text: $source, id: "glossary-source")
                pairedField("本作译名", quote: nil, text: $target, id: "glossary-target")
            }
            if let book {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("作品文件夹").font(.headline)
                        if !book.exists {
                            Menu("选择范围") {
                                Button("仅本章「" + chapter.lastPathComponent + "」") {
                                    scope = book.chapter
                                }
                                let parent = URL(fileURLWithPath: book.chapter).deletingLastPathComponent()
                                Button("上一级「" + parent.lastPathComponent + "」") { scope = parent.path }
                                    .accessibilityIdentifier("glossary-parent")
                                Button("选择其他上级目录…", action: chooseWork)
                            }.fixedSize().accessibilityIdentifier("glossary-scope")
                        }
                    }
                    Text(scope).font(.caption).foregroundStyle(ReaderPalette.secondary).textSelection(.enabled)
                    if !book.exists {
                        Text("多章共用时，首次保存前请选择包含这些章节的作品文件夹。")
                            .font(.caption).foregroundStyle(ReaderPalette.secondary)
                    }
                }
            }
            if let existing {
                Text(existing.target == term.target ? "已记入这个译名。" : "当前记录为「\(existing.target)」。更新后，后续翻译会参考新译名。")
                    .font(.callout).foregroundStyle(ReaderPalette.secondary)
            }
            if let problem { ReaderWarningBanner(text: problem) }
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(ReaderControlButtonStyle())
                    .keyboardShortcut(.cancelAction).disabled(saving)
                Button(existing == nil ? "记住译名" : "更新译名") { save() }
                    .buttonStyle(ReaderPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction).disabled(!canSave).accessibilityIdentifier("glossary-save")
            }
        }.padding(22).frame(width: 510)
        .foregroundStyle(ReaderPalette.text)
        .background(ReaderPalette.bar)
        .tint(ReaderPalette.accent)
        .interactiveDismissDisabled(saving)
        .task {
            source = editing?.source ?? ""
            target = editing?.target ?? ""
            do {
                let loaded = try await client.list(chapter: chapter)
                book = loaded
                scope = loaded.work
            } catch { problem = error.localizedDescription }
        }
    }

    private func pairedField(_ title: String, quote: String?, text: Binding<String>, id: String) -> some View {
        let fieldDisabled = saving || (id == "glossary-source" && editing != nil)
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            if let quote {
                SelectableDialogue(text: quote, label: title + "所在对白") { text.wrappedValue = $0.components(separatedBy: .newlines).joined() }
                    .frame(height: 48)
                    .background(ReaderPalette.inspector, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ReaderPalette.separator))
            }
            TextField(title, text: text)
                .textFieldStyle(.plain)
                .padding(.horizontal, 9).padding(.vertical, 7)
                .focused($focusedField, equals: id)
                .readerFieldSurface(focused: focusedField == id && !fieldDisabled)
                .opacity(fieldDisabled ? 0.65 : 1)
                .disabled(fieldDisabled).accessibilityIdentifier(id)
        }
    }

    private func chooseWork() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.directoryURL = chapter.deletingLastPathComponent()
        panel.prompt = "使用此文件夹"
        panel.message = "选择本章所在的作品文件夹，其中的章节将共用译名。"
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        let root = selected.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard chapter.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: root) else {
            problem = "请选择当前章节或包含本章的文件夹。"
            return
        }
        scope = selected.resolvingSymlinksInPath().standardizedFileURL.path
        problem = nil
    }

    private func save() {
        guard canSave else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let updated = try await client.save(chapter: chapter, work: scope, term: term,
                                                    expected: editing?.target ?? existing?.target)
                didSave(updated)
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}
