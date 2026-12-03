import Foundation
import simd

/// 3D world-space hand observation (in meters) from ARKit `HandTrackingProvider` on visionOS
/// or synthetic unit tests on macOS.
public struct SpatialHandObservation: Sendable, Equatable {
    public let chirality: HandChirality
    public let thumbTip: SIMD3<Float>
    public let indexTip: SIMD3<Float>
    public let wrist: SIMD3<Float>
    public let middleMCP: SIMD3<Float>
    /// Unit vector pointing out of the palm in world coordinates (optional).
    public let palmNormal: SIMD3<Float>?

    public init(
        chirality: HandChirality,
        thumbTip: SIMD3<Float>,
        indexTip: SIMD3<Float>,
        wrist: SIMD3<Float>,
        middleMCP: SIMD3<Float>,
        palmNormal: SIMD3<Float>? = nil
    ) {
        self.chirality = chirality
        self.thumbTip = thumbTip
        self.indexTip = indexTip
        self.wrist = wrist
        self.middleMCP = middleMCP
        self.palmNormal = palmNormal
    }

    public var palmScale: Float {
        max(simd_distance(wrist, middleMCP), 0.05)
    }

    public var pinchRatio: Float {
        simd_distance(thumbTip, indexTip) / palmScale
    }

    public var pinchMidpoint: SIMD3<Float> {
        (thumbTip + indexTip) * 0.5
    }
}

public enum SpatialHandAction: Sendable, Equatable {
    case none
    case pan3D(delta: SIMD3<Float>)
    case orbit(deltaYaw: Float, deltaPitch: Float)
    case twoHandScaleAndOrbit(scaleFactor: Float, deltaYaw: Float)
    case pinchTap(worldPosition: SIMD3<Float>)
    case doublePinchFocus(worldPosition: SIMD3<Float>)
}

public struct SpatialHandFrame: Sendable, Equatable {
    public let action: SpatialHandAction
    public let leftPalmMenuActive: Bool
    public let leftWristPosition: SIMD3<Float>?
    public let rightPinching: Bool
    public let leftPinching: Bool

    public init(
        action: SpatialHandAction,
        leftPalmMenuActive: Bool,
        leftWristPosition: SIMD3<Float>?,
        rightPinching: Bool,
        leftPinching: Bool
    ) {
        self.action = action
        self.leftPalmMenuActive = leftPalmMenuActive
        self.leftWristPosition = leftWristPosition
        self.rightPinching = rightPinching
        self.leftPinching = leftPinching
    }
}

/// Pure-Swift 3D pinch & palm-up recognizer preserving the exact macOS `PinchGestureRecognizer`
/// grammar in true 3D meter space:
/// - R-pinch drag -> 3D pan
/// - L-pinch drag -> yaw/pitch orbit
/// - 2-hand pinch spread/squeeze/arc -> scale + yaw orbit
/// - Quick pinch tap / double-pinch -> select / focus
/// - Left palm facing up/head for >= 0.35s -> wrist quick-action pill
public final class SpatialHandGestureRecognizer: @unchecked Sendable {
    public struct Config: Sendable {
        public var pinchEngageRatio: Float = 0.28
        public var pinchReleaseRatio: Float = 0.38
        public var hysteresisFrames: Int = 2
        public var deadZoneMeters: Float = 0.015
        public var tapMaxDuration: Double = 0.32
        public var doubleTapWindow: Double = 0.42
        public var orbitSensitivity: Float = 3.2
        public var palmUpHoldSeconds: Double = 0.35

        public init() {}
    }

    public var config: Config

    private struct HandState {
        var isPinching = false
        var engageStreak = 0
        var releaseStreak = 0
        var pinchStartTime: Double?
        var pinchStartPos: SIMD3<Float>?
        var lastDragPos: SIMD3<Float>?
        var exceededDeadZone = false
        var lastPos: SIMD3<Float> = .zero
    }

    private var right = HandState()
    private var left = HandState()
    private var twoHandActive = false
    private var prevSpanDistance: Float?
    private var prevSpanVector: SIMD2<Float>?
    private var lastTapTime: Double?
    private var palmUpStartTime: Double?

    public init(config: Config = Config()) {
        self.config = config
    }

    public func reset() {
        right = HandState()
        left = HandState()
        twoHandActive = false
        prevSpanDistance = nil
        prevSpanVector = nil
        lastTapTime = nil
        palmUpStartTime = nil
    }

    public func process(
        observations: [SpatialHandObservation],
        headForward: SIMD3<Float> = SIMD3<Float>(0, 0, -1),
        timestamp: Double
    ) -> SpatialHandFrame {
        let rightObs = observations.first(where: { $0.chirality == .right })
        let leftObs = observations.first(where: { $0.chirality == .left })

        let rightTap = updateHand(&right, obs: rightObs, timestamp: timestamp)
        let leftTap = updateHand(&left, obs: leftObs, timestamp: timestamp)

        // Left palm-up quick menu detection (palm normal facing upward / toward viewer)
        var palmMenuActive = false
        if let l = leftObs, !left.isPinching, let normal = l.palmNormal {
            let upScore = simd_dot(simd_normalize(normal), SIMD3<Float>(0, 1, 0))
            let towardHead = simd_dot(simd_normalize(normal), -simd_normalize(headForward))
            if max(upScore, towardHead) > 0.7 {
                if palmUpStartTime == nil { palmUpStartTime = timestamp }
                if let start = palmUpStartTime, timestamp - start >= config.palmUpHoldSeconds {
                    palmMenuActive = true
                }
            } else {
                palmUpStartTime = nil
            }
        } else {
            palmUpStartTime = nil
        }

        // Priority 1: Two-hand pinch -> scale + yaw orbit
        if right.isPinching && left.isPinching, let rObs = rightObs, let lObs = leftObs {
            let rPos = rObs.pinchMidpoint
            let lPos = lObs.pinchMidpoint
            let span = max(simd_distance(rPos, lPos), 0.04)
            let vecXZ = SIMD2<Float>(rPos.x - lPos.x, rPos.z - lPos.z)

            var action: SpatialHandAction = .none
            if twoHandActive, let prevSpan = prevSpanDistance, let prevVec = prevSpanVector {
                let scaleFactor = min(max(span / prevSpan, 0.85), 1.18)
                let prevAngle = atan2(prevVec.y, prevVec.x)
                let currAngle = atan2(vecXZ.y, vecXZ.x)
                var dYaw = currAngle - prevAngle
                if dYaw > .pi { dYaw -= 2 * .pi }
                if dYaw < -.pi { dYaw += 2 * .pi }
                action = .twoHandScaleAndOrbit(scaleFactor: scaleFactor, deltaYaw: dYaw)
            }
            twoHandActive = true
            prevSpanDistance = span
            prevSpanVector = vecXZ
            right.exceededDeadZone = true
            left.exceededDeadZone = true
            right.lastDragPos = rPos
            left.lastDragPos = lPos

            return SpatialHandFrame(
                action: action,
                leftPalmMenuActive: false,
                leftWristPosition: leftObs?.wrist,
                rightPinching: true,
                leftPinching: true
            )
        } else {
            twoHandActive = false
            prevSpanDistance = nil
            prevSpanVector = nil
        }

        // Priority 2: Tap / double-tap emitted on pinch release
        if let tapPos = rightTap ?? leftTap {
            let action: SpatialHandAction
            if let last = lastTapTime, timestamp - last <= config.doubleTapWindow {
                action = .doublePinchFocus(worldPosition: tapPos)
                lastTapTime = nil
            } else {
                action = .pinchTap(worldPosition: tapPos)
                lastTapTime = timestamp
            }
            return SpatialHandFrame(
                action: action,
                leftPalmMenuActive: palmMenuActive,
                leftWristPosition: leftObs?.wrist,
                rightPinching: right.isPinching,
                leftPinching: left.isPinching
            )
        }

        // Priority 3: Right-hand pinch + drag -> 3D pan
        if right.isPinching, let rObs = rightObs {
            let pos = rObs.pinchMidpoint
            if let start = right.pinchStartPos, !right.exceededDeadZone {
                if simd_distance(pos, start) >= config.deadZoneMeters {
                    right.exceededDeadZone = true
                    right.lastDragPos = pos
                }
            } else if right.exceededDeadZone, let prev = right.lastDragPos {
                let delta = pos - prev
                right.lastDragPos = pos
                return SpatialHandFrame(
                    action: .pan3D(delta: delta),
                    leftPalmMenuActive: palmMenuActive,
                    leftWristPosition: leftObs?.wrist,
                    rightPinching: true,
                    leftPinching: false
                )
            }
        }

        // Priority 4: Left-hand pinch + drag -> yaw & pitch orbit
        if left.isPinching, let lObs = leftObs {
            let pos = lObs.pinchMidpoint
            if let start = left.pinchStartPos, !left.exceededDeadZone {
                if simd_distance(pos, start) >= config.deadZoneMeters {
                    left.exceededDeadZone = true
                    left.lastDragPos = pos
                }
            } else if left.exceededDeadZone, let prev = left.lastDragPos {
                let delta = pos - prev
                left.lastDragPos = pos
                return SpatialHandFrame(
                    action: .orbit(
                        deltaYaw: delta.x * config.orbitSensitivity,
                        deltaPitch: -delta.y * config.orbitSensitivity
                    ),
                    leftPalmMenuActive: false,
                    leftWristPosition: leftObs?.wrist,
                    rightPinching: false,
                    leftPinching: true
                )
            }
        }

        return SpatialHandFrame(
            action: .none,
            leftPalmMenuActive: palmMenuActive,
            leftWristPosition: leftObs?.wrist,
            rightPinching: right.isPinching,
            leftPinching: left.isPinching
        )
    }

    private func updateHand(
        _ state: inout HandState,
        obs: SpatialHandObservation?,
        timestamp: Double
    ) -> SIMD3<Float>? {
        guard let obs else {
            state.isPinching = false
            state.engageStreak = 0
            state.releaseStreak = 0
            state.pinchStartTime = nil
            state.pinchStartPos = nil
            state.lastDragPos = nil
            state.exceededDeadZone = false
            return nil
        }

        let ratio = obs.pinchRatio
        let mid = obs.pinchMidpoint
        state.lastPos = mid

        if state.isPinching {
            if ratio > config.pinchReleaseRatio {
                state.releaseStreak += 1
                if state.releaseStreak >= config.hysteresisFrames {
                    let wasTap = !state.exceededDeadZone &&
                        (state.pinchStartTime.map { timestamp - $0 <= config.tapMaxDuration } ?? false)
                    let tapPos = state.pinchStartPos ?? mid
                    state.isPinching = false
                    state.releaseStreak = 0
                    state.pinchStartTime = nil
                    state.pinchStartPos = nil
                    state.lastDragPos = nil
                    state.exceededDeadZone = false
                    return wasTap ? tapPos : nil
                }
            } else {
                state.releaseStreak = 0
            }
        } else {
            if ratio < config.pinchEngageRatio {
                state.engageStreak += 1
                if state.engageStreak >= config.hysteresisFrames {
                    state.isPinching = true
                    state.engageStreak = 0
                    state.pinchStartTime = timestamp
                    state.pinchStartPos = mid
                    state.lastDragPos = mid
                    state.exceededDeadZone = false
                }
            } else {
                state.engageStreak = 0
            }
        }
        return nil
    }
}
