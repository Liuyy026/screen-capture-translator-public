import SwiftUI
import AppKit

@MainActor final class KomaAppDelegate: NSObject, NSApplicationDelegate {
    var reader: Reader?
    private var terminationPending = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let reader else { return .terminateNow }
        if !terminationPending {
            terminationPending = true
            reader.shutdownAndWait {
                // Quit may have entered AppKit's nested modal loop while
                // handling a main-queue callback. Reply in that loop directly.
                RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                    MainActor.assumeIsolated { sender.reply(toApplicationShouldTerminate: true) }
                }
            }
        }
        return .terminateLater
    }
}

#if !KOMA_REVIEW_HARNESS
@main struct KomaReaderApp: App {
    @NSApplicationDelegateAdaptor(KomaAppDelegate.self) private var appDelegate
    @StateObject private var reader = Reader()
    var body: some Scene {
        WindowGroup("Koma · 本地漫画翻译") {
            ContentView(reader: reader).tint(ReaderPalette.accent)
                .onAppear { appDelegate.reader = reader }
        }
            .defaultSize(width: 1280, height: 850)
            .commands {
                CommandGroup(after: .appSettings) {
                    Button("翻译接口设置…") { reader.showConnectionSettings = true }
                        .keyboardShortcut(",").disabled(reader.busy || reader.cropSession != nil)
                }
                CommandGroup(replacing: .newItem) {
                    Button("打开漫画文件夹…") { reader.chooseFolder() }.keyboardShortcut("o").disabled(reader.busy || reader.cropSession != nil)
                }
            }
    }
}
#endif
