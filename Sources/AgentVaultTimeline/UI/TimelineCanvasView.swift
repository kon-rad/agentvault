#if os(macOS)
import SwiftUI
import MetalKit
import AppKit

/// Interactive MTKView subclass handling orbit, pan, trackpad zoom, hover picking, and click/double-click.
@MainActor
final class InteractiveTimelineMTKView: MTKView {
    weak var renderer: TimelineMetalRenderer?
    var onHover: ((TimelineSelection?) -> Void)?
    var onSelect: ((TimelineSelection?) -> Void)?
    var onDoubleClick: ((TimelineSelection) -> Void)?

    private var lastDragPoint: NSPoint?
    private var trackingAreaRef: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func ndc(from event: NSEvent) -> (x: Float, y: Float, aspect: Float) {
        let pt = convert(event.locationInWindow, from: nil)
        let w = max(bounds.width, 1)
        let h = max(bounds.height, 1)
        let nx = Float((pt.x / w) * 2.0 - 1.0)
        let ny = Float((pt.y / h) * 2.0 - 1.0)
        return (nx, ny, Float(w / h))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        lastDragPoint = convert(event.locationInWindow, from: nil)

        if event.clickCount == 2 {
            let coords = ndc(from: event)
            if let hit = renderer?.pick(ndcX: coords.x, ndcY: coords.y, aspect: coords.aspect) {
                renderer?.focusOnSession(hit.sessionKey)
                onDoubleClick?(hit)
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        if event.clickCount == 1, let start = lastDragPoint {
            let end = convert(event.locationInWindow, from: nil)
            let dist = hypot(end.x - start.x, end.y - start.y)
            if dist < 4.0 {
                let coords = ndc(from: event)
                let hit = renderer?.pick(ndcX: coords.x, ndcY: coords.y, aspect: coords.aspect)
                renderer?.selectedSessionKey = hit?.sessionKey
                onSelect?(hit)
                needsDisplay = true
            }
        }
        lastDragPoint = nil
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        defer { lastDragPoint = pt }
        guard let last = lastDragPoint, let renderer else { return }
        let dx = Float(pt.x - last.x)
        let dy = Float(pt.y - last.y)

        if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) {
            renderer.camera.pan(deltaX: dx, deltaY: dy)
        } else {
            renderer.camera.orbit(deltaX: dx, deltaY: dy)
        }
        renderer.onCameraChanged?()
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        lastDragPoint = convert(event.locationInWindow, from: nil)
    }

    override func rightMouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        defer { lastDragPoint = pt }
        guard let last = lastDragPoint, let renderer else { return }
        renderer.camera.pan(deltaX: Float(pt.x - last.x), deltaY: Float(pt.y - last.y))
        renderer.onCameraChanged?()
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard let renderer else { return }
        if event.modifierFlags.contains(.option) {
            renderer.camera.pan(deltaX: Float(event.scrollingDeltaX) * 0.8, deltaY: Float(event.scrollingDeltaY) * 0.8)
        } else {
            let delta = Float(event.scrollingDeltaY)
            renderer.camera.zoom(delta: delta * (event.hasPreciseScrollingDeltas ? 0.18 : 1.0))
        }
        renderer.onCameraChanged?()
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        guard let renderer else { return }
        renderer.camera.zoom(delta: Float(event.magnification) * 14.0)
        renderer.onCameraChanged?()
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        guard let renderer else { return }
        let coords = ndc(from: event)
        let hit = renderer.pick(ndcX: coords.x, ndcY: coords.y, aspect: coords.aspect)
        if renderer.hoveredSessionKey != hit?.sessionKey {
            renderer.hoveredSessionKey = hit?.sessionKey
            needsDisplay = true
        }
        onHover?(hit)
    }
}

/// SwiftUI bridge for the Metal 3D timeline canvas.
struct TimelineCanvasView: NSViewRepresentable {
    let renderer: TimelineMetalRenderer
    let onHover: (TimelineSelection?) -> Void
    let onSelect: (TimelineSelection?) -> Void
    let onDoubleClick: (TimelineSelection) -> Void

    func makeNSView(context: Context) -> InteractiveTimelineMTKView {
        let view = InteractiveTimelineMTKView(frame: .zero, device: renderer.device)
        view.renderer = renderer
        view.onHover = onHover
        view.onSelect = onSelect
        view.onDoubleClick = onDoubleClick
        renderer.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: InteractiveTimelineMTKView, context: Context) {
        nsView.onHover = onHover
        nsView.onSelect = onSelect
        nsView.onDoubleClick = onDoubleClick
    }
}
#endif
