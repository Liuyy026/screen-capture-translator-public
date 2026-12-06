import AppKit
import SwiftUI

/// NSScrollView owns the position; the controller only stores an active drag's
/// starting offset, so scrolling and mouse panning always share one position.
@MainActor final class ImagePanController: ObservableObject {
    private weak var scrollView: NSScrollView?
    private var dragOrigin: NSPoint?

    func attach(to scrollView: NSScrollView?) {
        guard self.scrollView !== scrollView else { return }
        endDrag()
        self.scrollView = scrollView
    }

    func detach(from scrollView: NSScrollView?) {
        if self.scrollView === scrollView { attach(to: nil) }
    }

    func drag(translation: CGSize) {
        guard let scrollView else { return }
        let clip = scrollView.contentView
        let start = dragOrigin ?? clip.bounds.origin
        dragOrigin = start
        let yDirection: CGFloat = clip.isFlipped ? 1 : -1
        var target = clip.bounds
        target.origin = NSPoint(x: start.x - translation.width,
                                y: start.y - translation.height * yDirection)
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scrollView.reflectScrolledClipView(clip)
        NSCursor.closedHand.set()
    }

    func endDrag(cursor: NSCursor = .openHand) {
        if dragOrigin != nil { cursor.set() }
        dragOrigin = nil
    }
}

struct ReaderCropScrollRequest {
    enum Target { case center(CGPoint), keepCenter }
    let id: UUID
    let target: Target
}

/// Own the image's native scroll container rather than probing SwiftUI's
/// private scroll-view hierarchy, which can change during zoom and page updates.
struct PannableImageScrollView<Content: View>: NSViewRepresentable {
    let controller: ImagePanController
    let documentSize: CGSize
    let pageID: URL?
    let imageFrame: CGRect
    let zoom: Double
    let cropSessionID: UUID?
    let cropScrollRequest: ReaderCropScrollRequest?
    let setZoom: (Double) -> Void
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ImageScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.allowsMagnification = false // SwiftUI lays out the image and overlays at the requested zoom.
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        let host = NSHostingView(rootView: AnyView(content()))
        host.sizingOptions = []
        scroll.documentView = host
        context.coordinator.host = host
        context.coordinator.controller = controller
        let pan = NSPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.panned(_:)))
        pan.buttonMask = 1
        pan.delaysPrimaryMouseButtonEvents = false
        pan.delegate = context.coordinator
        scroll.addGestureRecognizer(pan)
        let pinch = NSMagnificationGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.magnified(_:)))
        pinch.delegate = context.coordinator
        scroll.addGestureRecognizer(pinch)
        controller.attach(to: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.controller = controller
        controller.attach(to: scroll)
        guard let host = coordinator.host else { return }
        let clip = scroll.contentView
        let changedPage = coordinator.pageID != pageID
        let changedMode = coordinator.cropSessionID != cropSessionID
        if changedPage || changedMode {
            coordinator.pinchStart = nil
            coordinator.pendingPinch = nil
        }
        coordinator.zoom = zoom
        coordinator.setZoom = setZoom
        let previousImageFrame = coordinator.imageFrame
        let oldCenter = coordinator.documentPoint(
            host.convert(CGPoint(x: clip.bounds.midX, y: clip.bounds.midY), from: clip), in: host
        )
        // The last gesture event can arrive before SwiftUI applies its layout.
        // Consume its viewport offset only with the corresponding zoom update.
        let pinch = coordinator.pendingPinch.flatMap { $0.zoom == zoom ? $0 : nil }
        let preservedAnchor = pinch.map {
            CGPoint(x: imageFrame.minX + $0.unitPoint.x * imageFrame.width,
                    y: imageFrame.minY + $0.unitPoint.y * imageFrame.height)
        } ?? mappedPoint(from: oldCenter, oldFrame: previousImageFrame)
        if pinch != nil { coordinator.pendingPinch = nil }
        if changedMode {
            controller.endDrag()
            if cropSessionID != nil {
                coordinator.readingPosition = changedPage ? nil :
                    (origin: clip.bounds.origin, center: oldCenter, imageFrame: previousImageFrame)
            }
            coordinator.cropSessionID = cropSessionID
            coordinator.cropRequestID = nil
            (scroll as? ImageScrollView)?.usesCropCursor = cropSessionID != nil
            scroll.window?.invalidateCursorRects(for: scroll)
        }
        let size = CGSize(width: max(scroll.contentSize.width, documentSize.width),
                          height: max(scroll.contentSize.height, documentSize.height))
        host.rootView = AnyView(content().frame(width: size.width, height: size.height, alignment: .topLeading))
        host.setFrameSize(size)
        scroll.layoutSubtreeIfNeeded()
        var desired = clip.bounds
        if changedPage {
            controller.endDrag()
            coordinator.pageID = pageID
            coordinator.readingPosition = nil
            desired.origin = .zero
        }
        let anchor: CGPoint?
        if let request = cropScrollRequest {
            if coordinator.cropRequestID != request.id {
                coordinator.cropRequestID = request.id
                controller.endDrag()
                switch request.target {
                case .center(let point): anchor = point
                case .keepCenter: anchor = preservedAnchor
                }
            } else if previousImageFrame != imageFrame {
                anchor = preservedAnchor
            } else {
                anchor = nil
            }
        } else if changedMode, let restore = coordinator.readingPosition {
            coordinator.readingPosition = nil
            if restore.imageFrame == imageFrame {
                desired.origin = restore.origin
                anchor = nil
            } else {
                anchor = mappedPoint(from: restore.center, oldFrame: restore.imageFrame)
            }
        } else if !changedPage, previousImageFrame != imageFrame {
            anchor = preservedAnchor
        } else {
            anchor = nil
        }
        if let anchor {
            let point = clip.convert(coordinator.documentPoint(anchor, in: host), from: host)
            let offset = pinch?.offset ?? CGPoint(x: desired.width / 2, y: desired.height / 2)
            desired.origin = CGPoint(x: point.x - offset.x, y: point.y - offset.y)
        }
        coordinator.imageFrame = imageFrame
        clip.scroll(to: clip.constrainBoundsRect(desired).origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func mappedPoint(from point: CGPoint, oldFrame: CGRect) -> CGPoint {
        guard oldFrame.width > 0, oldFrame.height > 0 else {
            return CGPoint(x: imageFrame.midX, y: imageFrame.midY)
        }
        let x = (point.x - oldFrame.minX) / oldFrame.width
        let y = (point.y - oldFrame.minY) / oldFrame.height
        return CGPoint(x: imageFrame.minX + x * imageFrame.width, y: imageFrame.minY + y * imageFrame.height)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.controller?.detach(from: scroll)
    }

    @MainActor final class Coordinator: NSObject, NSGestureRecognizerDelegate {
        var host: NSHostingView<AnyView>?
        weak var controller: ImagePanController?
        var pageID: URL?
        var cropSessionID: UUID?
        var cropRequestID: UUID?
        var zoom = 1.0
        var setZoom: ((Double) -> Void)?
        var pinchStart: (zoom: Double, unitPoint: CGPoint)?
        var pendingPinch: (zoom: Double, unitPoint: CGPoint, offset: CGPoint)?
        var imageFrame = CGRect.zero
        var readingPosition: (origin: CGPoint, center: CGPoint, imageFrame: CGRect)?

        /// Conversion between SwiftUI's top-leading layout and the hosting view's local axes.
        func documentPoint(_ point: CGPoint, in host: NSView) -> CGPoint {
            guard !host.isFlipped else { return point }
            return CGPoint(x: point.x, y: host.bounds.maxY - point.y)
        }

        @objc func magnified(_ recognizer: NSMagnificationGestureRecognizer) {
            guard let clip = (recognizer.view as? NSScrollView)?.contentView, let host,
                  imageFrame.width > 0, imageFrame.height > 0 else { return }
            let point = recognizer.location(in: clip)
            switch recognizer.state {
            case .began:
                let anchor = documentPoint(host.convert(point, from: clip), in: host)
                let unitPoint = CGPoint(x: (anchor.x - imageFrame.minX) / imageFrame.width,
                                        y: (anchor.y - imageFrame.minY) / imageFrame.height)
                pinchStart = (pendingPinch?.zoom ?? zoom, unitPoint)
                controller?.endDrag()
            case .changed, .ended: break
            default:
                pinchStart = nil
                return
            }
            guard let start = pinchStart else { return }
            let range = ReaderCanvasGeometry.readingZoomRange
            let maximum = cropSessionID == nil ? range.upperBound : ReaderCropZoom.maximumZoom
            let value = min(maximum, max(range.lowerBound, start.zoom * (1 + recognizer.magnification)))
            if value != (pendingPinch?.zoom ?? zoom) {
                pendingPinch = (value, start.unitPoint, CGPoint(x: point.x - clip.bounds.minX, y: point.y - clip.bounds.minY))
                setZoom?(value)
            }
            if recognizer.state == .ended { pinchStart = nil }
        }

        @objc func panned(_ recognizer: NSPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            switch recognizer.state {
            case .began, .changed, .ended:
                let delta = recognizer.translation(in: view)
                controller?.drag(translation: CGSize(width: delta.x,
                    height: view.isFlipped ? delta.y : -delta.y))
                if recognizer.state == .ended { controller?.endDrag(cursor: cropSessionID == nil ? .openHand : .crosshair) }
            case .cancelled, .failed:
                controller?.endDrag(cursor: cropSessionID == nil ? .openHand : .crosshair)
            default: break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer) -> Bool {
            let magnifies = gestureRecognizer is NSMagnificationGestureRecognizer || otherGestureRecognizer is NSMagnificationGestureRecognizer
            let pans = gestureRecognizer is NSPanGestureRecognizer || otherGestureRecognizer is NSPanGestureRecognizer
            return !(magnifies && pans)
        }

        func gestureRecognizer(_ recognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
            if recognizer is NSMagnificationGestureRecognizer { return NSEvent.pressedMouseButtons & 1 == 0 }
            if cropSessionID != nil { return event.modifierFlags.contains(.option) }
            guard let scroll = recognizer.view, let parent = scroll.superview,
                  let surface = scroll.hitTest(parent.convert(event.locationInWindow, from: nil)) as? ReaderTextFrameEditor.Surface
            else { return true }
            return !surface.reservesMouseDrag
        }
    }

    private final class ImageScrollView: NSScrollView {
        var usesCropCursor = false

        override func resetCursorRects() {
            super.resetCursorRects()
            if !usesCropCursor { addCursorRect(contentView.frame, cursor: .openHand) }
        }
    }
}
