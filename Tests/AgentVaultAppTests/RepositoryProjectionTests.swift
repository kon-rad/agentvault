import AgentVaultCore
import AppKit
import simd
import XCTest
@testable import AgentVaultApp

final class RepositoryProjectionTests: XCTestCase {
    func testNamesPagesAndTheirAttachmentShareWorldCoordinatesThroughOrbit() {
        let center = SIMD3<Double>(40, -20, 70)
        let right = simd_normalize(SIMD3<Double>(2, 0, -3))
        let up = SIMD3<Double>(0, 1, 0)
        for yaw in [0.0, 0.7, 2.2, .pi] {
            let camera = RepositoryProjection(yaw: yaw, pitch: 0.48, scale: 1.6, origin: CGPoint(x: 250, y: 140))
            let label = camera.face(center: center, right: right, width: 80, height: 20)
            let pageCenter = center + up * 25
            let page = camera.face(center: pageCenter, right: right, width: 22, height: 30)
            for x in [-11.0, 0, 11.0] {
                let joint = camera.position(center + up * 10 + right * x)
                let labelEdge = CGPoint(x: x, y: 10).applying(label.transform)
                let pageTop = CGPoint(x: x, y: -15).applying(page.transform)
                XCTAssertEqual(labelEdge.x, joint.x, accuracy: 1e-8)
                XCTAssertEqual(labelEdge.y, joint.y, accuracy: 1e-8)
                XCTAssertEqual(pageTop.x, joint.x, accuracy: 1e-8)
                XCTAssertEqual(pageTop.y, joint.y, accuracy: 1e-8)
            }
        }
    }

    func testFirstViewOpensEdgeOnLabelsAndIsDeterministic() {
        let plates = (0..<8).map { i in
            RepositoryTreeLayout.Plate(entry: RepositoryEntry(path: "leaf-\(i)", kind: .file),
                                       center: SIMD3<Double>(0, Double(i) * 45, 0), direction: SIMD3(0, 0, 1),
                                       width: 80, pageHeight: 12)
        }
        let best = RepositoryProjection.overview(plates)
        let camera = RepositoryProjection(yaw: best.yaw, pitch: best.pitch)
        XCTAssertGreaterThan(abs(simd_dot(plates[0].direction, camera.horizontal)), 0.5)
        XCTAssertEqual(best.yaw, RepositoryProjection.overview(plates).yaw)
        XCTAssertEqual(best.pitch, RepositoryProjection.overview(plates).pitch)
    }

    func testHitUsesInclinedFaceAndRejectsBoundingBoxCornersAndEdgeOnSurface() {
        let camera = RepositoryProjection(yaw: 0, pitch: 0.6)
        let face = camera.face(center: .zero, right: simd_normalize(SIMD3(1, 0, 1)), width: 80, height: 20)
        XCTAssertTrue(face.contains(CGPoint.zero))
        let outside = CGPoint(x: face.bounds.minX + 1, y: face.bounds.maxY - 1)
        XCTAssertTrue(face.bounds.contains(outside))
        XCTAssertFalse(face.contains(outside))
        let edge = camera.face(center: .zero, right: SIMD3(0, 0, 1), width: 80, height: 20)
        XCTAssertFalse(edge.contains(.zero))
    }
}
