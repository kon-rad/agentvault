import XCTest
import MetalKit
import simd
@testable import AgentVaultTimeline

final class EmbeddingCanvasTests: XCTestCase {
    func testDepthClipHitSlopAndCoincidentOrder() {
        var grid = EmbeddingPickGrid()
        // Identity projection on a 100 x 100 point view: 0.02 NDC = 1 logical point.
        let points: [EmbeddingCanvasPoint] = [
            .init(id: 3, position: SIMD3(0, 0, 0.6), harness: "codex"),
            .init(id: 1, position: SIMD3(0.04, 0, 0.4), harness: "codex"),
            .init(id: 5, position: SIMD3(0.04, 0, 0.8), harness: "codex"),
            .init(id: 2, position: SIMD3(0.04, 0, 0.4), harness: "codex"),
            .init(id: 8, position: SIMD3(0, 0, -1), harness: "codex"),
        ]
        grid.rebuild(points: points, matrix: matrix_identity_float4x4, size: CGSize(width: 100, height: 100))
        XCTAssertEqual(grid.pick(at: CGPoint(x: 50, y: 50)), [1, 2, 5])
        XCTAssertEqual(grid.pick(at: CGPoint(x: 60, y: 50)), [1, 2, 5])
        XCTAssertTrue(grid.pick(at: CGPoint(x: 61, y: 50)).isEmpty)
    }

    func testPointOutsideHitSlopCanOccludeAnInsideCandidate() {
        var grid = EmbeddingPickGrid()
        let points = [
            EmbeddingCanvasPoint(id: 1, position: SIMD3(7.0 / 64, 0, 0.5), harness: "codex"),
            EmbeddingCanvasPoint(id: 2, position: SIMD3(9.0 / 64, 0, 0.2), harness: "codex"),
        ]
        grid.rebuild(points: points, matrix: matrix_identity_float4x4, size: CGSize(width: 128, height: 128))
        XCTAssertEqual(grid.pick(at: CGPoint(x: 64, y: 64)), [])
        XCTAssertEqual(grid.pick(at: CGPoint(x: 65, y: 64)), [2])
    }

    @MainActor
    func testSelectedConnectionsUseOnlyVisibleInstanceIndices() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = EmbeddingMetalView(frame: CGRect(x: 0, y: 0, width: 240, height: 160), device: device)
        let a = EmbeddingCanvasPoint(id: 20, position: .zero, harness: "codex")
        let b = EmbeddingCanvasPoint(id: 40, position: SIMD3(1, 0, 0), harness: "hermes")
        let c = EmbeddingCanvasPoint(id: 80, position: SIMD3(0, 1, 0), harness: "hermes")
        view.replacePoints([a, b, c])
        view.selectedID = a.id
        view.neighborIDs = [b.id, c.id]
        XCTAssertEqual(view.visibleNeighborIndices(), [1, 2])
        try view.renderOffscreenAndWait()
        view.replacePoints([c, a])
        XCTAssertEqual(view.visibleNeighborIndices(), [0])
        view.comparedID = c.id
        try view.renderOffscreenAndWait()
        view.replacePoints([c])
        XCTAssertEqual(view.visibleNeighborIndices(), [])
    }

    @MainActor
    func testMetalHandAndMousePickSamePointAndRefreshKeepsCamera() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        let renderer = EmbeddingMetalView(frame: bounds, device: device)
        window.contentView = renderer
        let point = EmbeddingCanvasPoint(id: 17, position: .zero, harness: "codex")
        renderer.replacePoints([point])
        try renderer.renderOffscreenAndWait()
        var picks: [[Int64]] = []
        renderer.onSelect = { picks.append($0) }
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        renderer.mouseDown(with: try mouse(.leftMouseDown, center))
        renderer.mouseUp(with: try mouse(.leftMouseUp, center))
        renderer.draw(in: renderer)
        let hand = CGPoint(x: 0.5, y: 0.5)
        renderer.applyHand(.init(timestamp: 0, hands: [], action: .tap(normalizedPoint: hand), reticlePoint: hand, reticlePinched: false))
        renderer.draw(in: renderer)
        XCTAssertEqual(picks, [[17], [17]])

        renderer.mouseDown(with: try mouse(.leftMouseDown, center))
        renderer.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: center.x + 9, y: center.y)))
        renderer.mouseDragged(with: try mouse(.leftMouseDragged, center))
        renderer.mouseUp(with: try mouse(.leftMouseUp, center))
        renderer.draw(in: renderer)
        XCTAssertEqual(picks.count, 2, "A drag returning to its origin must not select")

        renderer.applyHand(.init(timestamp: 1, hands: [], action: .pan(deltaX: 0.1, deltaY: 0), reticlePoint: hand, reticlePinched: true))
        XCTAssertNotEqual(renderer.camera.target, .zero)
        let target = renderer.camera.target
        renderer.replacePoints([])
        renderer.replacePoints([point])
        XCTAssertEqual(renderer.camera.target, target)
    }
}
