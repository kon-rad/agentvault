import Foundation
import CoreGraphics

/// Handedness reported by Vision (adjusted for mirrored front-camera view).
public enum HandChirality: String, Sendable, Hashable {
    case left
    case right
    case unknown

    public var shortLabel: String {
        switch self {
        case .left: return "L"
        case .right: return "R"
        case .unknown: return "?"
        }
    }
}

/// Lifecycle state of a thumb-index pinch gesture.
public enum PinchPhase: String, Sendable, Hashable {
    case open
    case approaching
    case pinched
}

/// Normalized 2D joint point in top-left, horizontally mirrored screen coordinates `[0, 1] x [0, 1]`.
public struct HandJointPoint: Sendable, Hashable {
    public let x: Double
    public let y: Double
    public let confidence: Float

    public init(x: Double, y: Double, confidence: Float = 1.0) {
        self.x = x
        self.y = y
        self.confidence = confidence
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }

    public func distance(to other: HandJointPoint) -> Double {
        hypot(x - other.x, y - other.y)
    }
}

/// Joint keys retained for pinch detection and PIP skeleton rendering.
public enum HandJointKey: String, CaseIterable, Sendable, Hashable {
    case wrist
    case thumbCMC, thumbMP, thumbIP, thumbTip
    case indexMCP, indexPIP, indexDIP, indexTip
    case middleMCP, middlePIP, middleDIP, middleTip
    case ringMCP, ringPIP, ringDIP, ringTip
    case littleMCP, littlePIP, littleDIP, littleTip

    /// Bone pairs for drawing a clean hand skeleton in the PIP overlay.
    public static let boneConnections: [(HandJointKey, HandJointKey)] = [
        (.wrist, .thumbCMC), (.thumbCMC, .thumbMP), (.thumbMP, .thumbIP), (.thumbIP, .thumbTip),
        (.wrist, .indexMCP), (.indexMCP, .indexPIP), (.indexPIP, .indexDIP), (.indexDIP, .indexTip),
        (.wrist, .middleMCP), (.middleMCP, .middlePIP), (.middlePIP, .middleDIP), (.middleDIP, .middleTip),
        (.wrist, .ringMCP), (.ringMCP, .ringPIP), (.ringPIP, .ringDIP), (.ringDIP, .ringTip),
        (.wrist, .littleMCP), (.littleMCP, .littlePIP), (.littlePIP, .littleDIP), (.littleDIP, .littleTip),
        (.indexMCP, .middleMCP), (.middleMCP, .ringMCP), (.ringMCP, .littleMCP)
    ]
}

/// Single detected hand observation (platform-agnostic; feeds both PIP overlay and gesture recognizer).
public struct RawTrackedHand: Sendable, Hashable {
    public let chirality: HandChirality
    public let joints: [HandJointKey: HandJointPoint]

    public init(chirality: HandChirality, joints: [HandJointKey: HandJointPoint]) {
        self.chirality = chirality
        self.joints = joints
    }

    public var thumbTip: HandJointPoint? { joints[.thumbTip] }
    public var indexTip: HandJointPoint? { joints[.indexTip] }
    public var wrist: HandJointPoint? { joints[.wrist] }
    public var middleMCP: HandJointPoint? { joints[.middleMCP] }

    /// Scale-invariant palm length used to normalize thumb-index distance regardless of distance from camera.
    public var palmScale: Double {
        if let w = wrist, let m = middleMCP {
            return max(w.distance(to: m), 0.04)
        }
        if let i = joints[.indexMCP], let l = joints[.littleMCP] {
            return max(i.distance(to: l) * 1.25, 0.04)
        }
        return 0.14
    }

    /// Raw thumb-to-index distance normalized by `palmScale`.
    public var rawPinchRatio: Double? {
        guard let t = thumbTip, let i = indexTip else { return nil }
        return t.distance(to: i) / palmScale
    }

    /// Midpoint between thumb tip and index tip in mirrored `[0, 1] x [0, 1]` space.
    public var rawPinchMidpoint: CGPoint? {
        guard let t = thumbTip, let i = indexTip else { return nil }
        return CGPoint(x: (t.x + i.x) * 0.5, y: (t.y + i.y) * 0.5)
    }
}

/// Smoothed, stateful hand representation emitted to the UI and camera controller.
public struct TrackedHandState: Sendable, Hashable, Identifiable {
    public let id: String
    public let chirality: HandChirality
    public let joints: [HandJointKey: HandJointPoint]
    public let pinchPhase: PinchPhase
    public let pinchRatio: Double
    /// Smoothed pinch midpoint in mirrored `[0, 1] x [0, 1]` space (top-left origin).
    public let pinchPoint: CGPoint

    public init(
        id: String,
        chirality: HandChirality,
        joints: [HandJointKey: HandJointPoint],
        pinchPhase: PinchPhase,
        pinchRatio: Double,
        pinchPoint: CGPoint
    ) {
        self.id = id
        self.chirality = chirality
        self.joints = joints
        self.pinchPhase = pinchPhase
        self.pinchRatio = pinchRatio
        self.pinchPoint = pinchPoint
    }

    public var isPinching: Bool { pinchPhase == .pinched }
}

/// High-level spatial action derived from 1-hand or 2-hand pinch tracking.
public enum HandGestureAction: Sendable, Equatable {
    case idle
    case hover(normalizedPoint: CGPoint, chirality: HandChirality)
    case tap(normalizedPoint: CGPoint)
    case doubleTap(normalizedPoint: CGPoint)
    case pan(deltaX: Double, deltaY: Double)
    case orbit(deltaX: Double, deltaY: Double)
    case twoHandTransform(zoomDelta: Double, orbitDeltaX: Double, orbitDeltaY: Double, spanDistance: Double)

    public var statusLabel: String {
        switch self {
        case .idle: return "No Hand"
        case .hover(_, let ch):
            switch ch {
            case .right: return "R Ready (Pan)"
            case .left: return "L Ready (Orbit)"
            case .unknown: return "Hand Ready"
            }
        case .tap: return "Pinch Select"
        case .doubleTap: return "Pinch Focus"
        case .pan: return "R Pinch: Pan"
        case .orbit: return "L Pinch: Orbit"
        case .twoHandTransform: return "2-Hand: Zoom & Orbit"
        }
    }

    public var isActiveManipulation: Bool {
        switch self {
        case .pan, .orbit, .twoHandTransform, .tap, .doubleTap:
            return true
        case .idle, .hover:
            return false
        }
    }
}

/// Complete frame snapshot emitted by `PinchGestureRecognizer` on each camera frame.
public struct HandGestureFrame: Sendable {
    public let timestamp: Double
    public let hands: [TrackedHandState]
    public let action: HandGestureAction
    /// Normalized cursor position `[0, 1] x [0, 1]` for the 3D canvas spatial reticle (nil when no hand visible).
    public let reticlePoint: CGPoint?
    public let reticlePinched: Bool
    /// Normalized endpoints when 2 hands are pinching simultaneously (for drawing the zoom tether bar).
    public let twoHandPinchPair: (CGPoint, CGPoint)?
    public let twoHandZoomIndicator: Double?

    public init(
        timestamp: Double,
        hands: [TrackedHandState],
        action: HandGestureAction,
        reticlePoint: CGPoint?,
        reticlePinched: Bool,
        twoHandPinchPair: (CGPoint, CGPoint)? = nil,
        twoHandZoomIndicator: Double? = nil
    ) {
        self.timestamp = timestamp
        self.hands = hands
        self.action = action
        self.reticlePoint = reticlePoint
        self.reticlePinched = reticlePinched
        self.twoHandPinchPair = twoHandPinchPair
        self.twoHandZoomIndicator = twoHandZoomIndicator
    }

    public static let empty = HandGestureFrame(
        timestamp: 0,
        hands: [],
        action: .idle,
        reticlePoint: nil,
        reticlePinched: false
    )
}

/// Tuning constants for pinch recognition and smoothing.
public struct HandTrackingConfig: Sendable {
    /// Ratio below which a pinch engages (relative to palm scale).
    public var pinchEngageRatio: Double = 0.28
    /// Ratio above which a pinch releases (hysteresis band prevents flicker).
    public var pinchReleaseRatio: Double = 0.42
    /// Ratio below which the PIP shows the "approaching pinch" amber cue.
    public var pinchApproachRatio: Double = 0.52
    /// Consecutive frames required to confirm pinch engage/release.
    public var hysteresisFrames: Int = 2
    /// Minimum normalized movement before a pinch becomes a drag instead of a tap.
    public var dragDeadZone: Double = 0.022
    /// Maximum pinch duration (seconds) to count as a tap/click.
    public var maxTapDuration: Double = 0.30
    /// Maximum interval (seconds) between two taps to trigger double-tap focus.
    public var doubleTapWindow: Double = 0.48
    /// Active margin inset on all 4 edges of the webcam frame so arms stay comfortable.
    public var activeWorkspaceMargin: Double = 0.10
    /// Grace period (seconds) to hold state during brief 1–3 frame tracking dropouts.
    public var trackingLossGracePeriod: Double = 0.14
    /// Minimum landmark confidence accepted from Vision.
    public var minLandmarkConfidence: Float = 0.35

    public init() {}
}

/// Camera session lifecycle & permission state surfaced to SwiftUI.
public enum HandCameraAvailability: Sendable, Equatable {
    case off
    case requestingPermission
    case running
    case permissionDenied
    case unavailable(String)
}
