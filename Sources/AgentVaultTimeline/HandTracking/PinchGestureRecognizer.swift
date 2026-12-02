import Foundation
import CoreGraphics

/// Pure-Swift stateful gesture recognizer converting raw Vision hand landmarks into
/// Vision Pro–style 3D timeline actions:
/// - Open hand: spatial hover reticle
/// - Pinch tap / double-tap: select / focus ribbon
/// - Right-hand pinch + drag: Pan
/// - Left-hand pinch + drag: Orbit
/// - Two-hand pinch + spread/squeeze/arc: Zoom + Orbit
public final class PinchGestureRecognizer: @unchecked Sendable {
    public var config: HandTrackingConfig

    private struct PerHandTracker {
        var chirality: HandChirality
        var pointFilter = OneEuroPointFilter(minCutoff: 1.2, beta: 0.020)
        var ratioFilter = OneEuroFilter(minCutoff: 3.5, beta: 0.12)
        var phase: PinchPhase = .open
        var engageStreak: Int = 0
        var releaseStreak: Int = 0
        var lastSeenTimestamp: Double = 0
        var lastPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
        var lastRatio: Double = 1.0
        var lastJoints: [HandJointKey: HandJointPoint] = [:]

        // Single-hand pinch drag/tap state
        var pinchStartTime: Double?
        var pinchStartPoint: CGPoint?
        var lastDragPoint: CGPoint?
        var hasExceededDeadZone: Bool = false
    }

    private var trackers: [String: PerHandTracker] = [:]

    // Two-hand transform state
    private var twoHandActive: Bool = false
    private var prevTwoHandDistance: Double?
    private var prevTwoHandMidpoint: CGPoint?
    private var initialTwoHandDistance: Double?

    // Double-tap tracking
    private var lastTapTimestamp: Double?
    private var lastTapPoint: CGPoint?

    public init(config: HandTrackingConfig = HandTrackingConfig()) {
        self.config = config
    }

    public func reset() {
        trackers.removeAll()
        twoHandActive = false
        prevTwoHandDistance = nil
        prevTwoHandMidpoint = nil
        initialTwoHandDistance = nil
        lastTapTimestamp = nil
        lastTapPoint = nil
    }

    /// Process one frame of raw detected hands and emit a smoothed `HandGestureFrame`.
    public func process(rawHands: [RawTrackedHand], timestamp: Double) -> HandGestureFrame {
        var matchedKeys = Set<String>()
        var updatedStates: [TrackedHandState] = []

        // 1. Update each detected hand with 1-Euro filtering + hysteresis pinch state
        for (idx, raw) in rawHands.enumerated() {
            guard let rawMid = raw.rawPinchMidpoint,
                  let rawRatio = raw.rawPinchRatio else {
                continue
            }

            let key = trackerKey(for: raw.chirality, fallbackIndex: idx, alreadyUsed: matchedKeys)
            matchedKeys.insert(key)

            var tracker = trackers[key] ?? PerHandTracker(chirality: raw.chirality)
            tracker.chirality = raw.chirality
            tracker.lastSeenTimestamp = timestamp
            tracker.lastJoints = raw.joints

            let smoothedPoint = tracker.pointFilter.filter(rawMid, timestamp: timestamp)
            let smoothedRatio = tracker.ratioFilter.filter(rawRatio, timestamp: timestamp)
            tracker.lastPoint = smoothedPoint
            tracker.lastRatio = smoothedRatio

            let wasPinching = (tracker.phase == .pinched)
            if wasPinching {
                if smoothedRatio > config.pinchReleaseRatio {
                    tracker.releaseStreak += 1
                    if tracker.releaseStreak >= config.hysteresisFrames {
                        tracker.phase = smoothedRatio < config.pinchApproachRatio ? .approaching : .open
                        tracker.releaseStreak = 0
                        tracker.engageStreak = 0
                    }
                } else {
                    tracker.releaseStreak = 0
                }
            } else {
                if smoothedRatio < config.pinchEngageRatio {
                    tracker.engageStreak += 1
                    if tracker.engageStreak >= config.hysteresisFrames {
                        tracker.phase = .pinched
                        tracker.engageStreak = 0
                        tracker.releaseStreak = 0
                        tracker.pinchStartTime = timestamp
                        tracker.pinchStartPoint = smoothedPoint
                        tracker.lastDragPoint = smoothedPoint
                        tracker.hasExceededDeadZone = false
                    } else {
                        tracker.phase = .approaching
                    }
                } else {
                    tracker.engageStreak = 0
                    tracker.phase = smoothedRatio < config.pinchApproachRatio ? .approaching : .open
                }
            }

            trackers[key] = tracker
            updatedStates.append(
                TrackedHandState(
                    id: key,
                    chirality: tracker.chirality,
                    joints: tracker.lastJoints,
                    pinchPhase: tracker.phase,
                    pinchRatio: smoothedRatio,
                    pinchPoint: smoothedPoint
                )
            )
        }

        // 2. Grace-period retention for briefly occluded hands; prune expired trackers
        var expiredKeys: [String] = []
        for (key, tracker) in trackers where !matchedKeys.contains(key) {
            if timestamp - tracker.lastSeenTimestamp > config.trackingLossGracePeriod {
                expiredKeys.append(key)
            } else if tracker.pinchStartTime != nil {
                // Keep the filters through brief occlusion, but a lost pinch cannot later select.
                trackers[key]?.pinchStartTime = nil
                trackers[key]?.lastDragPoint = nil
            }
        }
        for key in expiredKeys {
            trackers.removeValue(forKey: key)
        }

        // Stable ordering: right hand first (primary pointer), then left, then unknown
        updatedStates.sort { lhs, rhs in
            chiralitySortRank(lhs.chirality) < chiralitySortRank(rhs.chirality)
        }

        // 3. Determine active gesture action (2-hand takes priority over 1-hand)
        let pinchedHands = updatedStates.filter(\.isPinching)

        if pinchedHands.count >= 2 {
            let h1 = pinchedHands[0]
            let h2 = pinchedHands[1]
            let p1 = h1.pinchPoint
            let p2 = h2.pinchPoint
            let dist = max(hypot(Double(p2.x - p1.x), Double(p2.y - p1.y)), 0.02)
            let mid = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)

            // Mark both hands as having exceeded dead zone so releasing them won't fire a tap
            for h in [h1, h2] {
                if var t = trackers[h.id] {
                    t.hasExceededDeadZone = true
                    t.lastDragPoint = h.pinchPoint
                    trackers[h.id] = t
                }
            }

            let action: HandGestureAction
            let zoomRatioIndicator: Double
            if twoHandActive, let prevDist = prevTwoHandDistance, let prevMid = prevTwoHandMidpoint {
                let logZoom = log(dist / max(prevDist, 0.02))
                let orbitDX = Double(mid.x - prevMid.x)
                let orbitDY = Double(mid.y - prevMid.y)
                zoomRatioIndicator = dist / max(initialTwoHandDistance ?? dist, 0.02)
                action = .twoHandTransform(
                    zoomDelta: logZoom,
                    orbitDeltaX: orbitDX,
                    orbitDeltaY: orbitDY,
                    spanDistance: dist
                )
            } else {
                twoHandActive = true
                initialTwoHandDistance = dist
                zoomRatioIndicator = 1.0
                action = .twoHandTransform(zoomDelta: 0, orbitDeltaX: 0, orbitDeltaY: 0, spanDistance: dist)
            }

            prevTwoHandDistance = dist
            prevTwoHandMidpoint = mid

            return HandGestureFrame(
                timestamp: timestamp,
                hands: updatedStates,
                action: action,
                reticlePoint: mapWorkspacePoint(mid),
                reticlePinched: true,
                twoHandPinchPair: (p1, p2),
                twoHandZoomIndicator: zoomRatioIndicator
            )
        }

        // Reset 2-hand state when fewer than 2 hands are pinching
        if twoHandActive {
            twoHandActive = false
            prevTwoHandDistance = nil
            prevTwoHandMidpoint = nil
            initialTwoHandDistance = nil
            // Re-anchor remaining pinched hand so there is no sudden jump when one hand releases
            if let remaining = pinchedHands.first, var t = trackers[remaining.id] {
                t.lastDragPoint = remaining.pinchPoint
                t.hasExceededDeadZone = true
                trackers[remaining.id] = t
            }
        }

        // 4. Check for pinch-release tap / double-tap on any hand that just opened
        for hand in updatedStates where !hand.isPinching {
            if var t = trackers[hand.id], let startTime = t.pinchStartTime, let startPt = t.pinchStartPoint {
                let duration = timestamp - startTime
                let traveled = hypot(Double(hand.pinchPoint.x - startPt.x), Double(hand.pinchPoint.y - startPt.y))
                let wasTap = !t.hasExceededDeadZone && duration <= config.maxTapDuration && traveled < config.dragDeadZone * 1.4

                t.pinchStartTime = nil
                t.pinchStartPoint = nil
                t.lastDragPoint = nil
                t.hasExceededDeadZone = false
                trackers[hand.id] = t

                if wasTap {
                    let mappedPt = mapWorkspacePoint(hand.pinchPoint)
                    if let prevTapTs = lastTapTimestamp,
                       let prevTapPt = lastTapPoint,
                       (timestamp - prevTapTs) <= config.doubleTapWindow,
                       hypot(Double(mappedPt.x - prevTapPt.x), Double(mappedPt.y - prevTapPt.y)) < 0.14 {
                        lastTapTimestamp = nil
                        lastTapPoint = nil
                        return HandGestureFrame(
                            timestamp: timestamp,
                            hands: updatedStates,
                            action: .doubleTap(normalizedPoint: mappedPt),
                            reticlePoint: mappedPt,
                            reticlePinched: false
                        )
                    } else {
                        lastTapTimestamp = timestamp
                        lastTapPoint = mappedPt
                        return HandGestureFrame(
                            timestamp: timestamp,
                            hands: updatedStates,
                            action: .tap(normalizedPoint: mappedPt),
                            reticlePoint: mappedPt,
                            reticlePinched: false
                        )
                    }
                }
            }
        }

        // 5. Single-hand active pinch: Right hand = Pan, Left hand = Orbit (Unknown defaults to Pan)
        if let active = pinchedHands.first, var t = trackers[active.id] {
            let startPt = t.pinchStartPoint ?? active.pinchPoint
            let totalTravel = hypot(
                Double(active.pinchPoint.x - startPt.x),
                Double(active.pinchPoint.y - startPt.y)
            )

            if !t.hasExceededDeadZone && totalTravel >= config.dragDeadZone {
                t.hasExceededDeadZone = true
                t.lastDragPoint = active.pinchPoint
            }

            var action: HandGestureAction = .hover(
                normalizedPoint: mapWorkspacePoint(active.pinchPoint),
                chirality: active.chirality
            )

            if t.hasExceededDeadZone {
                let prev = t.lastDragPoint ?? active.pinchPoint
                let dx = Double(active.pinchPoint.x - prev.x)
                let dy = Double(active.pinchPoint.y - prev.y)
                t.lastDragPoint = active.pinchPoint

                switch active.chirality {
                case .left:
                    action = .orbit(deltaX: dx, deltaY: dy)
                case .right, .unknown:
                    action = .pan(deltaX: dx, deltaY: dy)
                }
            }

            trackers[active.id] = t
            return HandGestureFrame(
                timestamp: timestamp,
                hands: updatedStates,
                action: action,
                reticlePoint: mapWorkspacePoint(active.pinchPoint),
                reticlePinched: true
            )
        }

        // 6. Open hand hover (prefer right hand as primary cursor, else first visible hand)
        if let primary = updatedStates.first {
            let mapped = mapWorkspacePoint(primary.pinchPoint)
            return HandGestureFrame(
                timestamp: timestamp,
                hands: updatedStates,
                action: .hover(normalizedPoint: mapped, chirality: primary.chirality),
                reticlePoint: mapped,
                reticlePinched: false
            )
        }

        return .empty
    }

    /// Maps the central comfortable region `[margin, 1 - margin]` of the webcam to `[0, 1]` on the 3D canvas.
    public func mapWorkspacePoint(_ pt: CGPoint) -> CGPoint {
        let m = min(max(config.activeWorkspaceMargin, 0.0), 0.35)
        let span = max(1.0 - 2.0 * m, 0.2)
        let nx = min(max((Double(pt.x) - m) / span, 0.0), 1.0)
        let ny = min(max((Double(pt.y) - m) / span, 0.0), 1.0)
        return CGPoint(x: nx, y: ny)
    }

    private func trackerKey(for chirality: HandChirality, fallbackIndex: Int, alreadyUsed: Set<String>) -> String {
        let preferred = chirality == .unknown ? "hand-\(fallbackIndex)" : chirality.rawValue
        if !alreadyUsed.contains(preferred) {
            return preferred
        }
        return "\(preferred)-\(fallbackIndex)"
    }

    private func chiralitySortRank(_ c: HandChirality) -> Int {
        switch c {
        case .right: return 0
        case .left: return 1
        case .unknown: return 2
        }
    }
}
