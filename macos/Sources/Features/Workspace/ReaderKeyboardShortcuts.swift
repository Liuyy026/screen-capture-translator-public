import AppKit
import SwiftUI

/// Listen in the reader's window without moving focus away from the current control.
struct ReaderKeyboardShortcuts: NSViewRepresentable {
    enum Action {
        case page(Int)
        case zoom(Double)
    }

    let handle: (Action) -> Bool

    func makeNSView(context: Context) -> Monitor { Monitor() }

    func updateNSView(_ view: Monitor, context: Context) {
        view.handle = handle
    }

    static func dismantleNSView(_ view: Monitor, coordinator: ()) {
        view.stopMonitoring()
    }

    final class Monitor: NSView {
        var handle: ((Action) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, window.isKeyWindow, event.window === window,
                      window.attachedSheet == nil, NSApp.modalWindow == nil,
                      let action = Self.action(for: event, responder: window.firstResponder),
                      handle?(action) == true else { return event }
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private static func action(for event: NSEvent, responder: NSResponder?) -> Action? {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            if modifiers == .command {
                switch event.charactersIgnoringModifiers {
                case "[": return .page(-1)
                case "]": return .page(1)
                case "=": return .zoom(0.25)
                case "-": return .zoom(-0.25)
                case "0": return .zoom(0)
                default: return nil
                }
            }
            guard modifiers.isEmpty, !(responder is NSText), !(responder is NSTextField),
                  !(responder is NSTextInputClient) else { return nil }
            switch event.specialKey {
            case .leftArrow: return .page(-1)
            case .rightArrow: return .page(1)
            default: return nil
            }
        }
    }
}
