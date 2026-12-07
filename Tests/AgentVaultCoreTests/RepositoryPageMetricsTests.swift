import XCTest
@testable import AgentVaultCore

final class RepositoryPageMetricsTests: XCTestCase {
    func testLetterReferenceAndLineCountScaling() {
        XCTAssertEqual(RepositoryPageMetrics.immersiveWidthMeters, 0.2159 / 3, accuracy: 1e-10)
        let page = RepositoryPageMetrics.standardHeight
        XCTAssertEqual(RepositoryPageMetrics.height(lineCount: 60), page, accuracy: 1e-10)
        XCTAssertEqual(RepositoryPageMetrics.height(lineCount: 120), 2 * page, accuracy: 1e-10)
        XCTAssertLessThan(RepositoryPageMetrics.height(lineCount: 10), page)
        XCTAssertLessThan(RepositoryPageMetrics.height(lineCount: 100_000), 4 * page)
        XCTAssertEqual(RepositoryPageMetrics.height(lineCount: nil), page)
        XCTAssertGreaterThanOrEqual(RepositoryPageMetrics.height(lineCount: 0, readableCode: true), page)
    }
}
