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
            RepositoryTreeLayout.Plate(entry: RepositoryEntry(path: "folder-\(i)", kind: .folder),
                                       center: SIMD3<Double>(0, Double(i) * 45, 0), direction: SIMD3(0, 0, 1),
                                       width: 80, pageHeight: 12)
        }
        let best = RepositoryProjection.overview(plates)
        let camera = RepositoryProjection(yaw: best.yaw, pitch: best.pitch)
        XCTAssertGreaterThan(abs(simd_dot(plates[0].direction, camera.horizontal)), 0.5)
        XCTAssertEqual(best.yaw, RepositoryProjection.overview(plates).yaw)
        XCTAssertEqual(best.pitch, RepositoryProjection.overview(plates).pitch)
    }

    func testArrangedFacesStayReadableAndRigidThroughOrbit() {
        for angle in [0.0, 1.1] {
            let camera = RepositoryProjection(yaw: angle, pitch: 0.48)
            let leaf = SIMD3(sin(angle), 0, cos(angle))
            let right = RepositoryProjection.readableRight(radial: leaf, yaw: angle)
            let center = leaf * 60
            let face = camera.face(center: center, right: right, width: 100, height: 20)
            XCTAssertGreaterThanOrEqual(face.bounds.width, 90)
            XCTAssertEqual(face.transform.tx, camera.position(center).x, accuracy: 1e-8)
            let orbited = RepositoryProjection(yaw: angle + 0.7, pitch: 0.48)
            let rotatedFace = orbited.face(center: center, right: right, width: 100, height: 20)
            let edge = CGPoint(x: 50, y: 0).applying(rotatedFace.transform)
            XCTAssertEqual(edge.x, orbited.position(center + right * 50).x, accuracy: 1e-8)
            XCTAssertEqual(edge.y, orbited.position(center + right * 50).y, accuracy: 1e-8)
            let respacedRight = RepositoryProjection.readableRight(radial: leaf, yaw: angle + 0.7)
            let respaced = orbited.face(center: center, right: respacedRight, width: 100, height: 20)
            XCTAssertGreaterThanOrEqual(respaced.bounds.width, 90)
        }
    }

    func testFileNameRises45DegreesFromThePageAnchorAndPicksItsActualPolygon() {
        for (yaw, pitch) in [(0.4, 0.24), (-0.7, 0.72), (1.7, 1.0)] {
            let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
            let anchor = SIMD3<Double>(70, 34, 88)
            let label = RepositoryProjection.fileLabel(at: anchor, width: 690, height: 20,
                                                       rail: camera.horizontal, yaw: yaw, pitch: pitch)
            let face = label.projected(by: camera)
            let start = CGPoint(x: face.rect.minX, y: face.rect.maxY).applying(face.transform)
            XCTAssertEqual(start.x, camera.position(anchor).x, accuracy: 1e-8)
            XCTAssertEqual(start.y, camera.position(anchor).y, accuracy: 1e-8)
            XCTAssertEqual(atan2(face.transform.b, face.transform.a), -.pi / 4, accuracy: 1e-8)
            XCTAssertEqual(hypot(face.transform.a, face.transform.b), 1, accuracy: 1e-8)
            XCTAssertLessThanOrEqual(face.bounds.maxY, start.y + 1e-8)
            let page = camera.face(center: anchor + SIMD3(0, 15, 0), right: camera.horizontal, width: 20, height: 30)
            XCTAssertEqual(page.bounds.minY, start.y, accuracy: 1e-8)
            XCTAssertTrue(face.contains(CGPoint.zero.applying(face.transform)))
            let emptyCorner = CGPoint(x: face.bounds.minX + 1, y: face.bounds.minY + 1)
            XCTAssertTrue(face.bounds.contains(emptyCorner))
            XCTAssertFalse(face.contains(emptyCorner))
            let rear = label.projected(by: RepositoryProjection(yaw: yaw + .pi, pitch: pitch))
            XCTAssertLessThan(rear.determinant, 0)
            XCTAssertGreaterThan(rear.determinant * rear.letteringScale.width * rear.letteringScale.height, 0)
            XCTAssertGreaterThanOrEqual(rear.transform.a * rear.letteringScale.width, 0)
        }
    }

    func testTiltedPickingHandlesSingularBasisAndVerticalLettering() {
        let local = CGRect(x: -50, y: -10, width: 100, height: 20)
        let degenerate = RepositoryProjectedFace(rect: local, transform: CGAffineTransform(a: 1, b: 1, c: 2, d: 2, tx: 0, ty: 0))
        XCTAssertFalse(degenerate.contains(.zero))
        let rotated = RepositoryProjectedFace(rect: local, transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0))
        XCTAssertTrue(rotated.contains(.zero))
        XCTAssertFalse(rotated.contains(CGPoint(x: 30, y: 0)))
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
