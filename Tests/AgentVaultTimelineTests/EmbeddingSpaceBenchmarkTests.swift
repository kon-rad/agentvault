import AgentVaultCore
import AVFoundation
import Darwin
import MetalKit
import XCTest
@testable import AgentVaultTimeline

/// Opt in with AV_SPACE_BENCH_DB pointing at a disposable, migrated archive.
/// AV_SPACE_BENCH_ORBIT=1 includes a 30-second Metal run. AV_SPACE_BENCH_HANDS=1
/// adds real camera/Vision inference when the invoking app has camera permission.
final class EmbeddingSpaceBenchmarkTests: XCTestCase {
    @MainActor
    func testReleaseOverviewAndOrbit() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try XCTUnwrapOrSkip(env["AV_SPACE_BENCH_DB"])
        guard URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
                != URL(fileURLWithPath: VaultDatabase.defaultDatabasePath()).standardizedFileURL.resolvingSymlinksInPath(),
              FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Supply a disposable archive copy.")
        }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let start = CACurrentMediaTime()
        let baselineRSS = peakRSS()
        let database = try VaultDatabase(path: path)
        let store = EmbeddingSpaceStore(db: database)
        let overview = try await Task.detached { try store.overview() }.value
        let dataSeconds = CACurrentMediaTime() - start
        let size = CGSize(width: 1200, height: 720)
        let view = EmbeddingMetalView(frame: CGRect(origin: .zero, size: size), device: device)
        view.drawableSize = CGSize(width: size.width * 2, height: size.height * 2)
        let points = overview.points.map { EmbeddingCanvasPoint(id: $0.id, position: $0.position, harness: $0.harness) }
        view.replacePoints(points)
        view.fitAll()
        try view.renderOffscreenAndWait()
        let firstFrame = CACurrentMediaTime() - start
        print("AVBENCH rows=\(points.count) sessions=\(overview.totalSessions) data_s=\(dataSeconds) first_frame_s=\(firstFrame) additional_peak_MiB=\(Double(peakRSS()-baselineRSS)/1048576)")
        guard env["AV_SPACE_BENCH_ORBIT"] == "1" else { return }

        let hands = env["AV_SPACE_BENCH_HANDS"] == "1"
        let tracker = hands ? VisionHandTracker() : nil
        var visionFrames = 0
        if let tracker {
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                throw XCTSkip("Live camera permission is required for the Hands run.")
            }
            tracker.onFrame = { _ in visionFrames += 1 }
            tracker.start()
        }
        defer { tracker?.stop() }
        var frames: [Double] = []
        var detailTimes: [Double] = []
        let orbitStart = CACurrentMediaTime()
        while CACurrentMediaTime() - orbitStart < 30 {
            let frameStart = CACurrentMediaTime()
            view.camera.orbit(deltaX: 0.6, deltaY: 0)
            view.cameraChanged()
            let candidate = points[(frames.count * 997) % points.count]
            let cursor = view.camera.project(candidate.position, viewportSize: size) ?? CGPoint(x: 600, y: 360)
            let hits = view.pick(at: cursor)
            try autoreleasepool { try view.renderOffscreenAndWait() }
            frames.append((CACurrentMediaTime() - frameStart) * 1000)
            if frames.count % 17 == 1, let id = hits.first {
                let pickStart = CACurrentMediaTime()
                _ = view.pick(at: cursor)
                let detail = try await Task.detached { try store.detail(id: id) }.value
                XCTAssertNotNil(detail)
                detailTimes.append((CACurrentMediaTime() - pickStart) * 1000)
            }
            // Allow real camera callbacks onto the main actor between iterations.
            await Task.yield()
        }
        XCTAssertFalse(detailTimes.isEmpty)
        if hands { XCTAssertGreaterThan(visionFrames, 0) }
        print("AVBENCH hands=\(hands) vision_frames=\(visionFrames) frames=\(frames.count) frame_p95_ms=\(p95(frames)) pick_detail_p95_ms=\(p95(detailTimes)) additional_peak_MiB=\(Double(peakRSS()-baselineRSS)/1048576)")
    }

    private func XCTUnwrapOrSkip(_ path: String?) throws -> String {
        guard let path else { throw XCTSkip("Opt-in release benchmark") }
        return path
    }

    private func p95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return .nan }
        return values.sorted()[Int(ceil(Double(values.count) * 0.95)) - 1]
    }

    private func peakRSS() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int(usage.ru_maxrss)
    }
}
