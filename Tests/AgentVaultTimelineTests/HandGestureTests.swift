import XCTest
import CoreGraphics
@testable import AgentVaultTimeline

final class HandGestureTests: XCTestCase {

    // MARK: - Helper to build synthetic hand landmarks

    private func makeHand(
        chirality: HandChirality,
        center: CGPoint,
        palmScale: Double = 0.16,
        pinchRatio: Double = 0.80
    ) -> RawTrackedHand {
        let halfPinch = (pinchRatio * palmScale) * 0.5
        let wrist = HandJointPoint(x: center.x, y: center.y + palmScale)
        let middleMCP = HandJointPoint(x: center.x, y: center.y)
        let thumbTip = HandJointPoint(x: center.x - halfPinch, y: center.y)
        let indexTip = HandJointPoint(x: center.x + halfPinch, y: center.y)
        return RawTrackedHand(
            chirality: chirality,
            joints: [
                .wrist: wrist,
                .middleMCP: middleMCP,
                .thumbTip: thumbTip,
                .indexTip: indexTip
            ]
        )
    }

    // MARK: - 1-Euro Filter

    func testOneEuroFilterDampensStaticJitterAndTracksFastMotion() {
        var filter = OneEuroFilter(minCutoff: 1.0, beta: 0.02)
        // Static jitter around 0.50 (+/- 0.02)
        var maxDeviation = 0.0
        for i in 0..<20 {
            let noisy = 0.50 + (i % 2 == 0 ? 0.02 : -0.02)
            let out = filter.filter(noisy, timestamp: Double(i) * (1.0 / 30.0))
            if i >= 4 {
                maxDeviation = max(maxDeviation, abs(out - 0.50))
            }
        }
        XCTAssertLessThan(maxDeviation, 0.012, "1-Euro filter should suppress high-frequency static jitter")

        // Fast ramp to 0.90 should converge quickly
        var latest = 0.50
        for i in 20..<35 {
            latest = filter.filter(0.90, timestamp: Double(i) * (1.0 / 30.0))
        }
        XCTAssertGreaterThan(latest, 0.82, "1-Euro filter should track fast steps with low lag")
    }

    // MARK: - Scale-Invariant Pinch + Hysteresis

    func testScaleInvariantPinchAndHysteresis() {
        let recognizer = PinchGestureRecognizer()

        // Far hand (palmScale = 0.08) and close hand (palmScale = 0.24) should both engage at ratio 0.20
        for palmScale in [0.08, 0.24] {
            recognizer.reset()
            let t0 = 10.0
            let hOpen = makeHand(chirality: .right, center: CGPoint(x: 0.5, y: 0.5), palmScale: palmScale, pinchRatio: 0.70)
            let f0 = recognizer.process(rawHands: [hOpen], timestamp: t0)
            XCTAssertFalse(f0.reticlePinched)

            // 1st frame below engage threshold -> approaching (hysteresis = 2 frames)
            let hPinch = makeHand(chirality: .right, center: CGPoint(x: 0.5, y: 0.5), palmScale: palmScale, pinchRatio: 0.15)
            _ = recognizer.process(rawHands: [hPinch], timestamp: t0 + 0.033)
            let f2 = recognizer.process(rawHands: [hPinch], timestamp: t0 + 0.066)
            let f3 = recognizer.process(rawHands: [hPinch], timestamp: t0 + 0.099)
            XCTAssertTrue(f2.reticlePinched || f3.reticlePinched, "Pinch should engage at palmScale=\(palmScale)")

            // Mid-band ratio (0.35, between engage 0.28 and release 0.42) should STAY pinched (no flicker)
            let hMid = makeHand(chirality: .right, center: CGPoint(x: 0.5, y: 0.5), palmScale: palmScale, pinchRatio: 0.35)
            let fMid = recognizer.process(rawHands: [hMid], timestamp: t0 + 0.132)
            XCTAssertTrue(fMid.reticlePinched, "Hysteresis band should hold pinch steady without flicker")
        }
    }

    // MARK: - Right Hand Pan vs Left Hand Orbit

    func testRightHandPinchDragPansAndLeftHandPinchDragOrbits() {
        let recognizer = PinchGestureRecognizer()
        var t = 1.0

        // Engage right-hand pinch and drag right
        for step in 0..<8 {
            let x = 0.50 + Double(step) * 0.02
            let h = makeHand(chirality: .right, center: CGPoint(x: x, y: 0.5), pinchRatio: 0.14)
            let frame = recognizer.process(rawHands: [h], timestamp: t)
            t += 0.033
            if step == 7 {
                if case .pan(let dx, _) = frame.action {
                    XCTAssertGreaterThan(dx, 0.0, "Right-hand pinch drag should emit positive pan dx")
                } else {
                    XCTFail("Expected .pan for right-hand drag, got \(frame.action)")
                }
            }
        }

        // Now reset and test left-hand pinch drag -> orbit
        recognizer.reset()
        t = 5.0
        for step in 0..<8 {
            let x = 0.50 + Double(step) * 0.02
            let h = makeHand(chirality: .left, center: CGPoint(x: x, y: 0.5), pinchRatio: 0.14)
            let frame = recognizer.process(rawHands: [h], timestamp: t)
            t += 0.033
            if step == 7 {
                if case .orbit(let dx, _) = frame.action {
                    XCTAssertGreaterThan(dx, 0.0, "Left-hand pinch drag should emit orbit")
                } else {
                    XCTFail("Expected .orbit for left-hand drag, got \(frame.action)")
                }
            }
        }
    }

    // MARK: - Two-Hand Spread Zoom

    func testTwoHandPinchSpreadEmitsZoom() {
        let recognizer = PinchGestureRecognizer()
        var t = 2.0
        var sawPositiveZoom = false

        for step in 0..<10 {
            let spread = 0.12 + Double(step) * 0.02
            let leftH = makeHand(chirality: .left, center: CGPoint(x: 0.5 - spread, y: 0.5), pinchRatio: 0.12)
            let rightH = makeHand(chirality: .right, center: CGPoint(x: 0.5 + spread, y: 0.5), pinchRatio: 0.12)
            let frame = recognizer.process(rawHands: [leftH, rightH], timestamp: t)
            t += 0.033

            if case .twoHandTransform(let zoomDelta, _, _, _) = frame.action, zoomDelta > 0.005 {
                sawPositiveZoom = true
                XCTAssertNotNil(frame.twoHandPinchPair)
            }
        }
        XCTAssertTrue(sawPositiveZoom, "Spreading two pinched hands apart should emit positive zoom delta")
    }

    // MARK: - Pinch Tap Select

    func testQuickPinchTapEmitsSelect() {
        let recognizer = PinchGestureRecognizer()
        let pt = CGPoint(x: 0.5, y: 0.5)
        var t = 1.0

        // Engage pinch for 3 frames (~99 ms) without moving
        for _ in 0..<4 {
            _ = recognizer.process(rawHands: [makeHand(chirality: .right, center: pt, pinchRatio: 0.12)], timestamp: t)
            t += 0.033
        }

        // Release pinch cleanly
        var sawTap = false
        for _ in 0..<4 {
            let frame = recognizer.process(rawHands: [makeHand(chirality: .right, center: pt, pinchRatio: 0.90)], timestamp: t)
            t += 0.033
            if case .tap = frame.action {
                sawTap = true
            }
        }
        XCTAssertTrue(sawTap, "Quick stationary pinch + release should emit .tap")
    }

    func testInterruptedAndTwoHandPinchReleasesDoNotSelect() {
        for interruptWithLoss in [true, false] {
            let recognizer = PinchGestureRecognizer()
            var t = 0.0
            let right = CGPoint(x: 0.7, y: 0.5), left = CGPoint(x: 0.3, y: 0.5)
            for _ in 0..<4 {
                var hands = [makeHand(chirality: .right, center: right, pinchRatio: 0.12)]
                if !interruptWithLoss { hands.append(makeHand(chirality: .left, center: left, pinchRatio: 0.12)) }
                _ = recognizer.process(rawHands: hands, timestamp: t)
                t += 0.033
            }
            if interruptWithLoss {
                let lost = recognizer.process(rawHands: [], timestamp: t)
                XCTAssertNil(lost.reticlePoint)
                t += 0.033
            }
            for _ in 0..<5 {
                let frame = recognizer.process(rawHands: [makeHand(chirality: .right, center: right, pinchRatio: 0.9),
                                                          makeHand(chirality: .left, center: left, pinchRatio: 0.9)], timestamp: t)
                switch frame.action {
                case .tap, .doubleTap: XCTFail("Release selected after an interrupted or two-hand pinch")
                default: break
                }
                t += 0.033
            }
        }
    }
}
