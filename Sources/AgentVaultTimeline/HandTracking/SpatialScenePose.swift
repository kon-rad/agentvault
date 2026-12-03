import Foundation
import simd

/// Scene-local pose independent of ARKit and RealityKit, so bounds and focus are testable.
public struct SpatialScenePose: Sendable {
    public var position: SIMD3<Float>
    public var orientation: simd_quatf
    public var scale: Float

    public init(position: SIMD3<Float> = .zero,
                orientation: simd_quatf = simd_quatf(angle: 0, axis: [0, 1, 0]),
                scale: Float = 1) {
        self.position = position
        self.orientation = orientation
        self.scale = scale
    }

    public func pointInParent(_ localPoint: SIMD3<Float>) -> SIMD3<Float> {
        position + orientation.act(localPoint * scale)
    }
}

/// Limits apply to the manipulated child, independent of room placement or preview scale.
public struct SpatialScenePosePolicy: Sendable {
    public var minimumScale: Float = 0.3
    public var maximumScale: Float = 3
    public var maximumDistance: Float = 6
    public init() {}

    public func constrained(_ proposed: SpatialScenePose, fallback: SpatialScenePose = .init()) -> SpatialScenePose {
        guard proposed.scale.isFinite, proposed.scale > 0,
              proposed.position.x.isFinite, proposed.position.y.isFinite, proposed.position.z.isFinite,
              proposed.orientation.vector.x.isFinite, proposed.orientation.vector.y.isFinite,
              proposed.orientation.vector.z.isFinite, proposed.orientation.vector.w.isFinite,
              simd_length_squared(proposed.orientation.vector).isFinite,
              simd_length_squared(proposed.orientation.vector) > 1e-8,
              simd_length(proposed.position).isFinite else { return fallback }
        var result = proposed
        result.scale = min(max(proposed.scale, minimumScale), maximumScale)
        result.orientation = simd_normalize(proposed.orientation)
        let distance = simd_length(result.position)
        if distance > maximumDistance { result.position *= maximumDistance / distance }
        return result
    }

    /// Keep the chosen point centered when zooming, including after a prior orbit.
    public func focusing(on localPoint: SIMD3<Float>, from current: SpatialScenePose) -> SpatialScenePose {
        let current = constrained(current)
        let scale = min(max(current.scale * 1.5, 1.5), maximumScale)
        return constrained(SpatialScenePose(position: -current.orientation.act(localPoint * scale),
            orientation: current.orientation, scale: scale), fallback: current)
    }
}
