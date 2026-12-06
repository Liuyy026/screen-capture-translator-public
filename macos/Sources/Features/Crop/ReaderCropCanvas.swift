import AppKit
import SwiftUI

struct ReaderCropZoom {
    enum Mode: Equatable {
        case page, scope, custom(Double)

        var title: String {
            switch self {
            case .page: "整页"
            case .scope: "选区"
            case .custom(let zoom): "\(Int((zoom * 100).rounded()))%"
            }
        }
    }

    let mode: Mode
    private let sessionID: UUID
    private let scopeID: UUID?
    private let requestID: UUID
    static let maximumZoom: Double = 12

    init(session: ReaderCropSession, mode: Mode) {
        self.init(session: session, mode: mode, requestID: UUID())
    }

    private init(session: ReaderCropSession, mode: Mode, requestID: UUID) {
        self.mode = mode
        self.sessionID = session.id
        self.scopeID = session.scopeID
        self.requestID = requestID
    }

    static func current(in session: ReaderCropSession, override: Self?) -> Self {
        if let override, override.sessionID == session.id, override.scopeID == session.scopeID { return override }
        return Self(session: session, mode: session.scope == nil ? .page : .scope,
                    requestID: session.scopeID ?? session.id)
    }

    func viewport(session: ReaderCropSession, image: CGSize, viewport: CGSize)
        -> (layout: ReaderCanvasGeometry.Layout, request: ReaderCropScrollRequest) {
        let pageLayout = ReaderCanvasGeometry.layout(image: image, viewport: viewport, zoom: 1)
        let layout: ReaderCanvasGeometry.Layout
        let target: ReaderCropScrollRequest.Target
        switch mode {
        case .scope:
            guard let scope = session.scope, scope.width > 0, scope.height > 0 else {
                return (pageLayout, ReaderCropScrollRequest(id: requestID, target: .keepCenter))
            }
            // Keep the scope badge and the original art around the selection visible.
            let scale = 0.74 * min(viewport.width * session.canvas.width / (scope.width * pageLayout.image.width),
                                   viewport.height * session.canvas.height / (scope.height * pageLayout.image.height))
            layout = ReaderCanvasGeometry.layout(image: image, viewport: viewport,
                zoom: max(1, scale), maximumZoom: Self.maximumZoom)
            target = .center(CGPoint(x: layout.inset.x + scope.midX * layout.image.width / session.canvas.width,
                                    y: layout.inset.y + scope.midY * layout.image.height / session.canvas.height))
        case .page:
            layout = pageLayout
            target = .center(CGPoint(x: layout.document.width / 2, y: layout.document.height / 2))
        case .custom(let zoom):
            layout = ReaderCanvasGeometry.layout(image: image, viewport: viewport, zoom: zoom, maximumZoom: Self.maximumZoom)
            target = .keepCenter
        }
        return (layout, ReaderCropScrollRequest(id: requestID, target: target))
    }
}

struct ReaderCropCanvas: NSViewRepresentable {
    let session: ReaderCropSession
    let page: PageResult?
    let select: ([Int]) -> Void
    let activate: (UUID) -> Void

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityLabel("在原图上拖动框选，单击琥珀色选区切换")
        view.setAccessibilityIdentifier("crop-selection-surface")
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        let dialogues = (page?.blocks ?? []).enumerated().map { index, block in
            Dialogue(id: block.id, number: index + 1, frames: block.cropSourceRects)
        }
        let numbers = Dictionary(dialogues.map { ($0.id, $0.number) }, uniquingKeysWith: { first, _ in first })
        let strips = session.patches.map { patch in
            let label: String
            if let number = patch.target.flatMap({ numbers[$0] }) { label = "+\(number)" }
            else { label = patch.placement == .new ? "+新" : "+?" }
            return Strip(id: patch.id, box: patch.box, label: label, unresolved: label == "+?")
        }
        view.update(Annotations(id: session.id, canvas: session.canvas,
                                scope: session.scope, scopeTargets: Set(session.scopeTargets),
                                dialogues: dialogues, strips: strips,
                                activeID: session.activeID, activeTarget: session.patches.first { $0.id == session.activeID }?.target,
                                replacingID: session.replacingID, editable: !session.applying && !session.outdated),
                    select: select, activate: activate)
    }

    struct Annotations: Equatable {
        let id: UUID
        let canvas: CGSize
        let scope: CGRect?
        let scopeTargets: Set<String>
        let dialogues: [Dialogue]
        let strips: [Strip]
        let activeID: UUID?
        let activeTarget: String?
        let replacingID: UUID?
        let editable: Bool
    }

    struct Dialogue: Equatable {
        let id: String
        let number: Int
        let frames: [CGRect]
    }

    struct Strip: Equatable {
        let id: UUID
        let box: CGRect
        let label: String
        let unresolved: Bool
    }

    final class Surface: NSView {
        private static let marker = NSColor(ReaderPalette.marker)
        private static let amber = NSColor(srgbRed: 232.0 / 255, green: 163.0 / 255, blue: 61.0 / 255, alpha: 1)
        private static let amberInk = NSColor(srgbRed: 133.0 / 255, green: 76.0 / 255, blue: 12.0 / 255, alpha: 1)
        private static let scopeColor = NSColor(srgbRed: 107.0 / 255, green: 100.0 / 255, blue: 91.0 / 255, alpha: 1)
        private static let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)

        private struct Drag {
            let screenStart: CGPoint
            let pageStart: CGPoint
            var pageEnd: CGPoint
            let stripID: UUID?
            var moved = false
        }

        private struct Badge {
            let frame: CGRect
            let text: String
            let background: NSColor
            let ink: NSColor
            let border: NSColor?
        }

        private struct PresentedStrip {
            let id: UUID
            let box: CGRect
            let badge: Badge
            let active: Bool
            let opacity: CGFloat
        }

        private var annotations: Annotations?
        private var drag: Drag?
        private var select: (([Int]) -> Void)?
        private var activate: ((UUID) -> Void)?
        override var isFlipped: Bool { true }

        func update(_ value: Annotations, select: @escaping ([Int]) -> Void, activate: @escaping (UUID) -> Void) {
            let previous = annotations
            annotations = value
            self.select = select
            self.activate = activate
            if previous?.id != value.id || previous?.replacingID != value.replacingID || !value.editable {
                drag = nil
            }
            if previous?.editable != value.editable { window?.invalidateCursorRects(for: self) }
            if previous != value { needsDisplay = true }
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            super.resetCursorRects()
            if annotations?.editable == true { addCursorRect(visibleRect, cursor: .crosshair) }
        }

        override func mouseDown(with event: NSEvent) {
            guard let annotations, annotations.editable, !event.modifierFlags.contains(.option),
                  annotations.canvas.width > 0, annotations.canvas.height > 0,
                  bounds.width > 0, bounds.height > 0 else { return }
            let point = convert(event.locationInWindow, from: nil)
            let pageStart = pagePoint(point, canvas: annotations.canvas)
            var occupied: [CGRect] = []
            let strips = presentedStrips(annotations, occupied: &occupied)
            let strip = strips.first { $0.badge.frame.contains(point) }
                ?? strips.first { $0.box.insetBy(dx: -2, dy: -2).contains(point) }
            drag = Drag(screenStart: event.locationInWindow, pageStart: pageStart, pageEnd: pageStart, stripID: strip?.id)
        }

        override func mouseDragged(with event: NSEvent) {
            updateDrag(with: event)
        }

        override func mouseUp(with event: NSEvent) {
            updateDrag(with: event)
            guard let drag else { return }
            self.drag = nil
            needsDisplay = true
            if !drag.moved {
                if let id = drag.stripID { activate?(id) }
                return
            }
            guard let canvas = annotations?.canvas,
                  let box = ReaderCropSession.selection(from: drag.pageStart, to: drag.pageEnd,
                                                        displayed: canvas, canvas: canvas) else { return }
            select?(box)
        }

        private func updateDrag(with event: NSEvent) {
            guard let annotations, var drag, bounds.width > 0, bounds.height > 0 else { return }
            let point = event.locationInWindow
            drag.moved = drag.moved || hypot(point.x - drag.screenStart.x, point.y - drag.screenStart.y) >= 3
            drag.pageEnd = pagePoint(convert(point, from: nil), canvas: annotations.canvas)
            self.drag = drag
            if drag.moved { needsDisplay = true }
        }

        private func pagePoint(_ point: CGPoint, canvas: CGSize) -> CGPoint {
            CGPoint(x: min(max(0, point.x), bounds.width) * canvas.width / bounds.width,
                    y: min(max(0, point.y), bounds.height) * canvas.height / bounds.height)
        }

        private func viewFrame(_ box: CGRect, canvas: CGSize) -> CGRect {
            guard canvas.width > 0, canvas.height > 0 else { return .null }
            return CGRect(x: box.minX * bounds.width / canvas.width,
                          y: box.minY * bounds.height / canvas.height,
                          width: box.width * bounds.width / canvas.width,
                          height: box.height * bounds.height / canvas.height)
                .intersection(bounds)
        }

        private func dragRect(_ drag: Drag) -> CGRect {
            CGRect(x: min(drag.pageStart.x, drag.pageEnd.x), y: min(drag.pageStart.y, drag.pageEnd.y),
                   width: abs(drag.pageStart.x - drag.pageEnd.x), height: abs(drag.pageStart.y - drag.pageEnd.y))
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let annotations else { return }
            var occupied: [CGRect] = []
            let strips = presentedStrips(annotations, occupied: &occupied)
            var badges: [Badge] = []
            if let scope = annotations.scope {
                let frame = viewFrame(scope, canvas: annotations.canvas)
                if !frame.isEmpty {
                    outline(frame, ink: Self.scopeColor, fill: Self.scopeColor.withAlphaComponent(0.045), width: 1.5, dash: [5, 4])
                    badges.append(badge("待拆分 · 不会保存", near: frame, background: Self.scopeColor, ink: .white, occupied: &occupied))
                }
            }

            for dialogue in annotations.dialogues {
                let frames = dialogue.frames.map { viewFrame($0, canvas: annotations.canvas) }.filter { !$0.isEmpty }
                guard let anchor = frames.first else { continue }
                let active = dialogue.id == annotations.activeTarget
                let hatched = annotations.scopeTargets.contains(dialogue.id)
                for frame in frames where frame.insetBy(dx: -3, dy: -3).intersects(dirtyRect) {
                    if hatched { hatch(frame, dirtyRect: dirtyRect) }
                    outline(frame, ink: Self.marker, fill: Self.marker.withAlphaComponent(active ? 0.12 : 0.035),
                            width: active ? 2.5 : 1.25)
                }
                let number = "\(dialogue.number)" + (hatched ? " 已有" : "")
                badges.append(badge(number, near: anchor, background: Self.marker, ink: .white, occupied: &occupied))
            }

            for strip in strips.reversed() where strip.box.insetBy(dx: -3, dy: -3).intersects(dirtyRect) {
                outline(strip.box, ink: Self.amber.withAlphaComponent(strip.opacity),
                        fill: Self.amber.withAlphaComponent(strip.active ? 0.19 : 0.10),
                        width: strip.active ? 2.25 : 1.5, dash: [5, 3])
            }
            for item in (badges + strips.reversed().map(\.badge)) where item.frame.intersects(dirtyRect) {
                drawBadge(item)
            }

            if let drag, drag.moved {
                let frame = viewFrame(dragRect(drag), canvas: annotations.canvas)
                if !frame.isEmpty {
                    outline(frame, ink: Self.amber, fill: Self.amber.withAlphaComponent(0.2), width: 2, dash: [5, 3])
                }
            }
        }

        private func presentedStrips(_ value: Annotations, occupied: inout [CGRect]) -> [PresentedStrip] {
            var strips = Array(value.strips.reversed())
            if let index = strips.firstIndex(where: { $0.id == value.activeID }) {
                strips.insert(strips.remove(at: index), at: 0)
            }
            return strips.compactMap { strip in
                let frame = viewFrame(strip.box, canvas: value.canvas)
                guard !frame.isEmpty else { return nil }
                let active = strip.id == value.activeID
                let opacity: CGFloat = active || value.activeID == nil ? 1 : 0.58
                let chip = badge(strip.label, near: frame, trailing: true,
                    background: (strip.unresolved ? NSColor.white : Self.amber).withAlphaComponent(opacity),
                    ink: strip.unresolved ? Self.amberInk : NSColor(srgbRed: 0.17, green: 0.15, blue: 0.13, alpha: 1),
                    border: strip.unresolved ? Self.amber.withAlphaComponent(opacity) : nil, occupied: &occupied)
                return PresentedStrip(id: strip.id, box: frame, badge: chip, active: active, opacity: opacity)
            }
        }

        private func badge(_ text: String, near box: CGRect, trailing: Bool = false, background: NSColor,
                           ink: NSColor, border: NSColor? = nil, occupied: inout [CGRect]) -> Badge {
            let textWidth = ceil((text as NSString).size(withAttributes: [.font: Self.badgeFont]).width)
            let size = CGSize(width: min(bounds.width, textWidth + 8), height: min(bounds.height, 16))
            let anchorX = trailing ? box.maxX - size.width : box.minX
            let anchorY = box.minY - size.height - 2
            let bottom = box.maxY + 2
            func placement(x: CGFloat, y: CGFloat) -> CGRect {
                CGRect(x: min(max(0, x), bounds.width - size.width),
                       y: min(max(0, y), bounds.height - size.height), width: size.width, height: size.height)
            }
            let positions = [placement(x: anchorX, y: anchorY), placement(x: anchorX, y: bottom),
                             placement(x: box.maxX + 2, y: box.minY),
                             placement(x: box.minX - size.width - 2, y: box.minY)]
            let frame = positions.first { candidate in occupied.allSatisfy { !$0.intersects(candidate) } } ?? positions[0]
            occupied.append(frame)
            return Badge(frame: frame, text: text, background: background, ink: ink, border: border)
        }

        private func drawBadge(_ badge: Badge) {
            let outline = NSBezierPath(roundedRect: badge.frame, xRadius: 3, yRadius: 3)
            badge.background.setFill()
            outline.fill()
            if let border = badge.border {
                border.setStroke()
                outline.lineWidth = 1
                outline.stroke()
            }
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.badgeFont, .foregroundColor: badge.ink]
            let text = badge.text as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: badge.frame.midX - size.width / 2, y: badge.frame.midY - size.height / 2),
                      withAttributes: attributes)
        }

        private func outline(_ rect: CGRect, ink: NSColor, fill: NSColor, width: CGFloat, dash: [CGFloat] = []) {
            let path = NSBezierPath(roundedRect: rect, xRadius: min(3, rect.width / 2), yRadius: min(3, rect.height / 2))
            fill.setFill()
            path.fill()
            if !dash.isEmpty { path.setLineDash(dash, count: dash.count, phase: 0) }
            NSColor.white.withAlphaComponent(0.75).setStroke()
            path.lineWidth = width + 1
            path.stroke()
            ink.setStroke()
            path.lineWidth = width
            path.stroke()
        }

        private func hatch(_ rect: CGRect, dirtyRect: CGRect) {
            let visible = rect.intersection(dirtyRect)
            guard !visible.isEmpty else { return }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).addClip()
            let lines = NSBezierPath()
            let spacing: CGFloat = 7
            let first = floor((visible.minX + visible.minY) / spacing) * spacing
            for position in stride(from: first, through: visible.maxX + visible.maxY + spacing, by: spacing) {
                lines.move(to: CGPoint(x: position - visible.minY, y: visible.minY))
                lines.line(to: CGPoint(x: position - visible.maxY, y: visible.maxY))
            }
            Self.marker.withAlphaComponent(0.3).setStroke()
            lines.lineWidth = 1.5
            lines.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}
