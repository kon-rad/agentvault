import Foundation
import CoreGraphics

/// Bridges `HandGestureFrame` actions to `TimelineCamera` and `TimelineMetalRenderer`
/// (pan, orbit, zoom, hover picking, pinch-tap select, and double-pinch focus).
@MainActor
public final class HandCameraController {
    /// Gain multipliers tuned for `TimelineCamera` (`worldLengthX = 84`, `distance` in `[2.2, 220]`).
    public var panGain: Float = 760.0
    public var orbitGain: Float = 520.0
    public var zoomGain: Float = 32.0
    public var twoHandOrbitGain: Float = 260.0

    public init() {}

    #if os(macOS)
    /// Applies one `HandGestureFrame` to the renderer's camera and selection state.
    public func apply(
        frame: HandGestureFrame,
        to renderer: TimelineMetalRenderer,
        viewportSize: CGSize,
        onHover: (TimelineSelection?) -> Void,
        onSelect: (TimelineSelection?) -> Void,
        onDoubleTap: (TimelineSelection) -> Void
    ) {
        let aspect = viewportSize.height > 1
            ? Float(viewportSize.width / viewportSize.height)
            : 16.0 / 9.0

        if moveCamera(frame.action, camera: &renderer.camera) {
            renderer.onCameraChanged?()
            renderer.invalidateDisplay()
            return
        }

        switch frame.action {
        case .idle:
            break

        case .hover(let pt, _):
            let ndc = Self.ndc(fromNormalizedTopLeft: pt)
            let hit = renderer.pick(ndcX: ndc.x, ndcY: ndc.y, aspect: aspect)
            if renderer.hoveredSessionKey != hit?.sessionKey {
                renderer.hoveredSessionKey = hit?.sessionKey
                renderer.invalidateDisplay()
            }
            onHover(hit)

        case .tap(let pt):
            let ndc = Self.ndc(fromNormalizedTopLeft: pt)
            let hit = renderer.pick(ndcX: ndc.x, ndcY: ndc.y, aspect: aspect)
            renderer.selectedSessionKey = hit?.sessionKey
            renderer.invalidateDisplay()
            onSelect(hit)

        case .doubleTap(let pt):
            let ndc = Self.ndc(fromNormalizedTopLeft: pt)
            if let hit = renderer.pick(ndcX: ndc.x, ndcY: ndc.y, aspect: aspect) {
                renderer.selectedSessionKey = hit.sessionKey
                renderer.focusOnSession(hit.sessionKey)
                renderer.onCameraChanged?()
                renderer.invalidateDisplay()
                onDoubleTap(hit)
            }

        case .pan, .orbit, .twoHandTransform:
            break
        }
    }
    #endif

    /// Motion dispatch shared by ribbon and passage canvases.
    func moveCamera(_ action: HandGestureAction, camera: inout TimelineCamera) -> Bool {
        switch action {
        case .idle, .hover, .tap, .doubleTap:
            return false
        case .pan(let dx, let dy):
            // Normalized top-left dy > 0 means hand moved downward; flip Y to match macOS AppKit drag convention.
            camera.pan(deltaX: Float(dx) * panGain, deltaY: -Float(dy) * panGain)
            return true

        case .orbit(let dx, let dy):
            camera.orbit(deltaX: Float(dx) * orbitGain, deltaY: Float(dy) * orbitGain)
            return true

        case .twoHandTransform(let zoomDelta, let orbitDX, let orbitDY, _):
            if abs(zoomDelta) > 1e-4 {
                camera.zoom(delta: Float(zoomDelta) * zoomGain)
            }
            if abs(orbitDX) > 1e-4 || abs(orbitDY) > 1e-4 {
                camera.orbit(
                    deltaX: Float(orbitDX) * twoHandOrbitGain,
                    deltaY: Float(orbitDY) * twoHandOrbitGain
                )
            }
            return true
        }
    }

    /// Converts top-left normalized `[0, 1] x [0, 1]` coordinates into Metal NDC `[-1, 1] x [-1, 1]`.
    public static func ndc(fromNormalizedTopLeft pt: CGPoint) -> (x: Float, y: Float) {
        let nx = Float(pt.x * 2.0 - 1.0)
        let ny = Float((1.0 - pt.y) * 2.0 - 1.0)
        return (nx, ny)
    }
}
