import Foundation
import simd

/// Smooth 3D orbit + pan + zoom camera with ray-casting for ribbon hit-testing.
public struct TimelineCamera: Sendable {
    public var target: SIMD3<Float> = SIMD3<Float>(0, 1.6, 0)
    public var distance: Float = 36.0
    var distanceLimits: ClosedRange<Float> = 2.2...220
    public var yaw: Float = 0.0           // radians around Y (0 = looking along -Z toward front of ribbons)
    public var pitch: Float = 0.36        // radians above horizon
    public var fovY: Float = 45.0 * .pi / 180.0
    public var nearZ: Float = 0.1
    public var farZ: Float = 600.0

    public init() {}

    public var position: SIMD3<Float> {
        let cosPitch = cos(pitch)
        let offset = SIMD3<Float>(
            distance * cosPitch * sin(yaw),
            distance * sin(pitch),
            distance * cosPitch * cos(yaw)
        )
        return target + offset
    }

    public mutating func orbit(deltaX: Float, deltaY: Float) {
        yaw -= deltaX * 0.007
        pitch = min(max(pitch + deltaY * 0.007, 0.04), 1.48)
    }

    public mutating func pan(deltaX: Float, deltaY: Float) {
        let scale = max(0.0018 * distance, 0.004)
        let right = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        let forwardXZ = SIMD3<Float>(-sin(yaw), 0, -cos(yaw))
        target -= right * (deltaX * scale)
        target += forwardXZ * (deltaY * scale)
    }

    public mutating func zoom(delta: Float) {
        let factor = exp(-delta * 0.08)
        distance = min(max(distance * factor, distanceLimits.lowerBound), distanceLimits.upperBound)
    }

    public mutating func focus(x: Float, y: Float = 1.6, z: Float, distance: Float = 8.5) {
        self.target = SIMD3<Float>(x, y, z)
        self.distance = distance
        self.yaw = 0.0
        self.pitch = 0.14
    }

    public mutating func resetOverview(minZ: Float, maxZ: Float) {
        let midZ = (minZ + maxZ) * 0.5
        let spanZ = max(maxZ - minZ, 6.0)
        self.target = SIMD3<Float>(0, 1.5, midZ)
        // Frame primarily so X (Time) reads left-to-right across the screen
        self.distance = min(max(spanZ * 0.9 + 34.0, 38.0), 82.0)
        self.yaw = 0.08
        self.pitch = 0.34
    }

    public func viewMatrix() -> simd_float4x4 {
        Self.lookAt(eye: position, center: target, up: SIMD3<Float>(0, 1, 0))
    }

    public func projectionMatrix(aspect: Float) -> simd_float4x4 {
        Self.perspective(fovY: fovY, aspect: max(aspect, 0.1), nearZ: nearZ, farZ: farZ)
    }

    public func viewProjectionMatrix(aspect: Float) -> simd_float4x4 {
        projectionMatrix(aspect: aspect) * viewMatrix()
    }

    /// Generates a world-space ray `(origin, direction)` from normalized screen coordinates `ndc` in `[-1, 1]`.
    public func ray(ndcX: Float, ndcY: Float, aspect: Float) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let invVP = viewProjectionMatrix(aspect: aspect).inverse
        let nearClip = SIMD4<Float>(ndcX, ndcY, 0.0, 1.0)
        let farClip  = SIMD4<Float>(ndcX, ndcY, 1.0, 1.0)
        let nearW = invVP * nearClip
        let farW  = invVP * farClip
        let p0 = SIMD3<Float>(nearW.x, nearW.y, nearW.z) / max(nearW.w, 1e-6)
        let p1 = SIMD3<Float>(farW.x, farW.y, farW.z) / max(farW.w, 1e-6)
        return (origin: p0, direction: normalize(p1 - p0))
    }

    /// Projects a 3D world point to 2D SwiftUI screen coordinates (`origin` top-left). Returns `nil` if behind camera.
    public func project(_ worldPoint: SIMD3<Float>, viewportSize: CGSize) -> CGPoint? {
        guard viewportSize.width > 1, viewportSize.height > 1 else { return nil }
        let aspect = Float(viewportSize.width / viewportSize.height)
        let clip = viewProjectionMatrix(aspect: aspect) * SIMD4<Float>(worldPoint.x, worldPoint.y, worldPoint.z, 1.0)
        guard clip.w > 0.05 else { return nil }
        let ndcX = clip.x / clip.w
        let ndcY = clip.y / clip.w
        let ndcZ = clip.z / clip.w
        guard ndcZ >= 0.0 && ndcZ <= 1.0 else { return nil }
        let sx = (Double(ndcX) * 0.5 + 0.5) * Double(viewportSize.width)
        let sy = (1.0 - (Double(ndcY) * 0.5 + 0.5)) * Double(viewportSize.height)
        return CGPoint(x: sx, y: sy)
    }

    // MARK: - Matrix Helpers (Right-Handed, Metal Z in [0, 1])

    static func lookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = normalize(eye - center)
        let x = normalize(cross(up, z))
        let y = cross(z, x)
        return simd_float4x4(columns: (
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(-dot(x, eye), -dot(y, eye), -dot(z, eye), 1)
        ))
    }

    static func perspective(fovY: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let ys = 1.0 / tan(fovY * 0.5)
        let xs = ys / aspect
        let zs = farZ / (nearZ - farZ)
        return simd_float4x4(columns: (
            SIMD4<Float>(xs, 0, 0, 0),
            SIMD4<Float>(0, ys, 0, 0),
            SIMD4<Float>(0, 0, zs, -1),
            SIMD4<Float>(0, 0, zs * nearZ, 0)
        ))
    }
}
