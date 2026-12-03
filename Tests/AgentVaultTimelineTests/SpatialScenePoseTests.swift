import XCTest
import simd
@testable import AgentVaultTimeline

final class SpatialScenePoseTests: XCTestCase {
    func testMalformedTrackingCannotReplaceAUsablePose() {
        let policy = SpatialScenePosePolicy()
        let previous = SpatialScenePose(position: [0.4, 0.2, -0.3], scale: 1.2)
        for malformed in [
            SpatialScenePose(position: [.nan, 0, 0]),
            SpatialScenePose(position: [.infinity, 0, 0]),
            SpatialScenePose(orientation: simd_quatf(vector: .zero)),
            SpatialScenePose(orientation: simd_quatf(vector: [.nan, 0, 0, 1])),
            SpatialScenePose(scale: .infinity),
            SpatialScenePose(scale: -1)
        ] {
            let safe = policy.constrained(malformed, fallback: previous)
            XCTAssertEqual(safe.position, previous.position)
            XCTAssertEqual(safe.scale, previous.scale)
        }
    }

    func testScaleAndTravelStayBoundedWithoutResettingOrientation() {
        let policy = SpatialScenePosePolicy()
        let rotation = simd_quatf(angle: .pi / 3, axis: [0, 1, 0])
        let large = policy.constrained(.init(position: [0, 0, -100], orientation: rotation, scale: 100))
        XCTAssertEqual(large.scale, 3)
        XCTAssertEqual(large.position.z, -6, accuracy: 0.001)
        XCTAssertEqual(large.orientation.angle, rotation.angle, accuracy: 0.001)
        let small = policy.constrained(.init(scale: 0.001))
        XCTAssertEqual(small.scale, 0.3)
    }

    func testFocusCentersTheSelectedPointAfterRotationAndZoom() {
        let policy = SpatialScenePosePolicy()
        let original = SpatialScenePose(position: [0.3, 0.1, -0.4],
            orientation: simd_quatf(angle: .pi / 4, axis: [0, 1, 0]), scale: 1.2)
        let selected = SIMD3<Float>(0.7, 0.1, -0.6)
        let focused = policy.focusing(on: selected, from: original)
        XCTAssertEqual(focused.scale, 1.8, accuracy: 0.001)
        XCTAssertLessThan(simd_length(focused.pointInParent(selected)), 0.0001)
        XCTAssertEqual(focused.orientation.angle, original.orientation.angle, accuracy: 0.001)
    }

    func testUnchangedSystemPoseSurvivesRepeatedRefreshChecks() {
        let policy = SpatialScenePosePolicy()
        let original = SpatialScenePose(position: [0.2, -0.1, 0.3],
            orientation: simd_quatf(angle: 0.5, axis: [0, 1, 0]), scale: 1.7)
        var pose = original
        for _ in 0..<200 { pose = policy.constrained(pose, fallback: original) }
        XCTAssertEqual(pose.position, original.position)
        XCTAssertEqual(pose.scale, original.scale)
        XCTAssertEqual(pose.orientation.angle, original.orientation.angle, accuracy: 0.0001)
    }
    func testNativeTapsFocusOnlyTheSameTargetWithinTimeAndDistance() {
        var taps = SpatialTapSequence()
        XCTAssertFalse(taps.isDoubleTap(target: "a", point: .zero, timestamp: 1))
        XCTAssertTrue(taps.isDoubleTap(target: "a", point: [0.01, 0, 0], timestamp: 1.2))
        XCTAssertFalse(taps.isDoubleTap(target: "a", point: .zero, timestamp: 1.3))
        XCTAssertFalse(taps.isDoubleTap(target: "b", point: .zero, timestamp: 1.4))
        XCTAssertFalse(taps.isDoubleTap(target: "b", point: [0.5, 0, 0], timestamp: 1.5))
        XCTAssertFalse(taps.isDoubleTap(target: "b", point: [0.5, 0, 0], timestamp: 2.1))
        XCTAssertFalse(taps.isDoubleTap(target: "b", point: [.nan, 0, 0], timestamp: 2.2))
        XCTAssertFalse(taps.isDoubleTap(target: "b", point: .zero, timestamp: 2.3))
    }

}
