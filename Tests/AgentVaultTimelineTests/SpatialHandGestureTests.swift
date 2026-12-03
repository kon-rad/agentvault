import Foundation
import Testing
import simd
@testable import AgentVaultTimeline

@Suite("VisionOS 3D Spatial Hand Gestures (P5)")
struct SpatialHandGestureTests {
    private func makeHand(
        chirality: HandChirality,
        center: SIMD3<Float>,
        pinched: Bool,
        palmNormal: SIMD3<Float>? = nil
    ) -> SpatialHandObservation {
        let wrist = center + SIMD3<Float>(0, -0.09, 0)
        let middleMCP = center
        let gap: Float = pinched ? 0.012 : 0.065
        let thumbTip = center + SIMD3<Float>(-gap * 0.5, 0.04, 0)
        let indexTip = center + SIMD3<Float>(gap * 0.5, 0.04, 0)
        return SpatialHandObservation(
            chirality: chirality,
            thumbTip: thumbTip,
            indexTip: indexTip,
            wrist: wrist,
            middleMCP: middleMCP,
            palmNormal: palmNormal
        )
    }

    @Test("Right-hand pinch + drag emits 3D pan delta")
    func rightPinchPan3D() {
        let rec = SpatialHandGestureRecognizer()
        // Engage pinch (2 hysteresis frames)
        _ = rec.process(observations: [makeHand(chirality: .right, center: [0, 1.2, -0.4], pinched: true)], timestamp: 1.00)
        _ = rec.process(observations: [makeHand(chirality: .right, center: [0, 1.2, -0.4], pinched: true)], timestamp: 1.02)
        // Cross dead zone
        _ = rec.process(observations: [makeHand(chirality: .right, center: [0.05, 1.2, -0.4], pinched: true)], timestamp: 1.04)
        // Drag further
        let frame = rec.process(observations: [makeHand(chirality: .right, center: [0.12, 1.24, -0.35], pinched: true)], timestamp: 1.06)

        if case .pan3D(let delta) = frame.action {
            #expect(delta.x > 0.05)
            #expect(delta.y > 0.02)
            #expect(delta.z > 0.03)
        } else {
            Issue.record("Expected .pan3D, got \(frame.action)")
        }
    }

    @Test("Left-hand pinch + drag emits orbit yaw and pitch")
    func leftPinchOrbit() {
        let rec = SpatialHandGestureRecognizer()
        _ = rec.process(observations: [makeHand(chirality: .left, center: [-0.2, 1.2, -0.4], pinched: true)], timestamp: 2.00)
        _ = rec.process(observations: [makeHand(chirality: .left, center: [-0.2, 1.2, -0.4], pinched: true)], timestamp: 2.02)
        _ = rec.process(observations: [makeHand(chirality: .left, center: [-0.15, 1.2, -0.4], pinched: true)], timestamp: 2.04)
        let frame = rec.process(observations: [makeHand(chirality: .left, center: [-0.05, 1.25, -0.4], pinched: true)], timestamp: 2.06)

        if case .orbit(let yaw, let pitch) = frame.action {
            #expect(yaw > 0.1)
            #expect(pitch < -0.05)
        } else {
            Issue.record("Expected .orbit, got \(frame.action)")
        }
    }

    @Test("Two-hand pinch spread emits scale > 1.0")
    func twoHandSpreadScalesUp() {
        let rec = SpatialHandGestureRecognizer()
        let l1 = makeHand(chirality: .left, center: [-0.15, 1.2, -0.4], pinched: true)
        let r1 = makeHand(chirality: .right, center: [0.15, 1.2, -0.4], pinched: true)
        _ = rec.process(observations: [l1, r1], timestamp: 3.00)
        _ = rec.process(observations: [l1, r1], timestamp: 3.02)

        let l2 = makeHand(chirality: .left, center: [-0.22, 1.2, -0.4], pinched: true)
        let r2 = makeHand(chirality: .right, center: [0.22, 1.2, -0.4], pinched: true)
        let frame = rec.process(observations: [l2, r2], timestamp: 3.05)

        if case .twoHandScaleAndOrbit(let scaleFactor, _) = frame.action {
            #expect(scaleFactor > 1.05)
        } else {
            Issue.record("Expected .twoHandScaleAndOrbit, got \(frame.action)")
        }
    }

    @Test("Left palm-up hold activates quick-action menu after 0.35s")
    func leftPalmUpActivatesMenu() {
        let rec = SpatialHandGestureRecognizer()
        let palmUp = makeHand(chirality: .left, center: [-0.2, 1.1, -0.35], pinched: false, palmNormal: [0, 1, 0])
        let f1 = rec.process(observations: [palmUp], timestamp: 5.00)
        #expect(!f1.leftPalmMenuActive)
        let f2 = rec.process(observations: [palmUp], timestamp: 5.40)
        #expect(f2.leftPalmMenuActive)
    }
}
