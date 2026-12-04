import CoreGraphics
import Foundation
import simd

/// Camera-space Z grows toward the viewer. The origin is a pixel position in the canvas,
/// independent of its width so opening the inspector doesn't move the scene.
public struct RepositoryProjection: Sendable {
    public let horizontal: SIMD3<Double>
    let vertical: SIMD3<Double>
    public let towardViewer: SIMD3<Double>
    let scale: Double
    let origin: CGPoint

    public init(yaw: Double, pitch: Double, scale: Double = 1, origin: CGPoint = .zero) {
        let sy = sin(yaw), cy = cos(yaw), sp = sin(pitch), cp = cos(pitch)
        horizontal = SIMD3(cy, 0, -sy)
        vertical = SIMD3(sy * sp, cp, cy * sp)
        towardViewer = SIMD3(sy * cp, -sp, cy * cp)
        self.scale = scale
        self.origin = origin
    }

    /// Pick a repeatable first view from a bounded sample. Score clutter in world units
    /// before fit scales the canvas; very narrow projected names are hard to read.
    public static func overview(_ plates: [RepositoryTreeLayout.Plate]) -> (yaw: Double, pitch: Double) {
        let fallback = (yaw: 0.1, pitch: 0.28)
        guard !plates.isEmpty else { return fallback }
        let count = min(72, plates.count)
        let sample = (0..<count).map { plates[$0 * plates.count / count] }
        var best = fallback
        var bestCost = Double.infinity
        for step in 0..<9 {
            let yaw = fallback.yaw + Double(step) * .pi / 9
            for pitch in [0.24, 0.48, 0.72] {
                let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
                var cost = Double(count) * (1.5 * max(0, 0.72 - abs(cos(yaw))) + 0.02 * pitch)
                var boxes = [CGRect]()
                for plate in sample {
                    let face: RepositoryProjectedFace
                    if plate.entry.kind == .folder {
                        let fraction = abs(simd_dot(plate.direction, camera.horizontal))
                        let narrow = max(0, 0.7 - fraction)
                        cost += 3 * narrow * narrow
                        let right = readableRight(radial: plate.direction, yaw: yaw)
                        face = camera.face(center: plate.center, right: right, width: plate.width,
                                           height: RepositoryTreeLayout.labelHeight)
                    } else {
                        face = fileLabel(at: plate.center, width: plate.width, height: RepositoryTreeLayout.labelHeight,
                                         rail: camera.horizontal, yaw: yaw, pitch: pitch).projected(by: camera)
                    }
                    let box = face.bounds.insetBy(dx: -3, dy: -3)
                    for other in boxes where box.intersects(other) {
                        let overlap = box.intersection(other)
                        cost += 2 * overlap.width * overlap.height / min(box.width * box.height, other.width * other.height)
                    }
                    boxes.append(box)
                }
                if cost < bestCost {
                    best = (yaw, pitch)
                    bestCost = cost
                }
            }
        }
        return best
    }

    /// Fix each page to its stem in a readable vertical plane at arrangement time.
    /// Clamp the yaw tilt to 25 degrees so even stems along the viewing axis carry legible text.
    static func readableRight(radial: SIMD3<Double>, yaw: Double) -> SIMD3<Double> {
        let across = SIMD3(cos(yaw), 0, -sin(yaw))
        let intoScene = SIMD3(sin(yaw), 0, cos(yaw))
        let side = simd_dot(radial, across) < 0 ? -1.0 : 1.0
        let tilt = simd_dot(radial, intoScene) * side * (25 * Double.pi / 180)
        return across * cos(tilt) + intoScene * sin(tilt)
    }

    /// The lower-left corner touches the file's rail tick. The arranged view sees a true
    /// 45° upward baseline; its world-space basis stays fixed when the user orbits.
    static func fileLabel(at anchor: SIMD3<Double>, width: Double, height: Double, rail: SIMD3<Double>,
                          yaw: Double, pitch: Double) -> RepositoryWorldFace {
        let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
        let railX = simd_dot(rail, camera.horizontal)
        let railY = simd_dot(rail, camera.vertical)
        let sign = railX < 0 ? -1.0 : 1.0
        let angle = atan2(railY * sign, railX * sign) - .pi / 4
        // Lift a unit screen vector into the fixed vertical plane of the arranged rail.
        let worldY = SIMD3<Double>(0, 1 / camera.vertical.y, 0)
        let right = camera.horizontal * cos(angle) + worldY * sin(angle)
        let down = camera.horizontal * -sin(angle) + worldY * cos(angle)
        return RepositoryWorldFace(center: anchor + right * (width / 2) - down * (height / 2),
                                   right: right, down: down, width: width, height: height)
    }

    public func position(_ p: SIMD3<Double>) -> CGPoint {
        CGPoint(x: origin.x + scale * simd_dot(p, horizontal),
                y: origin.y + scale * simd_dot(p, vertical))
    }

    func face(center: SIMD3<Double>, right: SIMD3<Double>, down: SIMD3<Double> = SIMD3(0, 1, 0),
              width: Double, height: Double) -> RepositoryProjectedFace {
        let point = position(center)
        let transform = CGAffineTransform(a: scale * simd_dot(right, horizontal), b: scale * simd_dot(right, vertical),
                                          c: scale * simd_dot(down, horizontal), d: scale * simd_dot(down, vertical),
                                          tx: point.x, ty: point.y)
        return RepositoryProjectedFace(rect: CGRect(x: -width / 2, y: -height / 2, width: width, height: height),
                                       transform: transform)
    }
}

public struct RepositoryWorldFace: Sendable {
    public let center: SIMD3<Double>
    public let right: SIMD3<Double>
    public internal(set) var down = SIMD3<Double>(0, 1, 0)
    public let width: Double
    public let height: Double

    public func projected(by camera: RepositoryProjection) -> RepositoryProjectedFace {
        camera.face(center: center, right: right, down: down, width: width, height: height)
    }
}

public struct RepositoryProjectedFace: Sendable {
    public let rect: CGRect
    public let transform: CGAffineTransform
    public var bounds: CGRect { rect.applying(transform) }
    public var determinant: Double { transform.a * transform.d - transform.b * transform.c }

    /// Double-sided lettering reads left-to-right even after viewing a tilted face from behind.
    public var letteringScale: CGSize {
        let x = transform.a < 0 ? -1.0 : 1.0
        return CGSize(width: x, height: determinant < 0 ? -x : x)
    }

    public func contains(_ point: CGPoint) -> Bool {
        // An edge-on face has zero projected area and cannot own a surface pick.
        guard abs(determinant) > 1e-12, bounds.contains(point) else { return false }
        return rect.contains(point.applying(transform.inverted()))
    }
}
