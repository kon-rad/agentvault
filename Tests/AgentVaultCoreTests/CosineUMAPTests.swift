import XCTest
import simd
@testable import AgentVaultCore

final class CosineUMAPTests: XCTestCase {
    func testGraphUsesAllDimensionsAndResolvesEqualScoresByID() throws {
        let ids: [Int64] = [40, 30, 20, 10, 50]
        let graph = try CosineUMAP.nearestNeighbors(unitVectors: [
            0, 0, 0, 1,
            0, 0, 0, 1,
            0, 0, 1, 0,
            0, 0, 1, 0,
            0, 0, 0, -1
        ], dimensions: 4, ids: ids)
        XCTAssertEqual(graph[0].map { ids[$0.index] }, [30, 10, 20, 50])
        XCTAssertEqual(graph[0].map(\.score), [1, 0, 0, -1])
        XCTAssertEqual(graph[4].map { ids[$0.index] }, [10, 20, 30, 40])
        let tied = try CosineUMAP.nearestNeighbors(unitVectors: Array(repeating: 1, count: 22),
                                                  dimensions: 1, ids: Array((1...22).reversed()).map(Int64.init))
        XCTAssertEqual(tied[0].map(\.index), Array((7...21).reversed()))
    }

    func testSingletonAndEmptyGroupHaveNoEdges() throws {
        let empty = try CosineUMAP.fit(unitVectors: [], dimensions: 4, ids: [])
        let singleton = try CosineUMAP.fit(unitVectors: [0, 1], dimensions: 2, ids: [42])
        XCTAssertTrue(empty.positions.isEmpty)
        XCTAssertTrue(empty.neighbors.isEmpty)
        XCTAssertEqual(singleton.positions, [.zero])
        XCTAssertTrue(singleton.neighbors[0].isEmpty)
    }

    func testLayoutSeparatesDisconnectedNeighborhoodsAndIsRepeatable() throws {
        // Two 16-node components (15 neighbors each). Each component describes
        // the same direction and there is no edge between the directions.
        let rows: [Float] = (0..<32).flatMap { $0 < 16 ? [Float(1), 0] : [0, 1] }
        let ids = (0..<32).map(Int64.init)
        let fit = try CosineUMAP.fit(unitVectors: rows, dimensions: 2, ids: ids)
        XCTAssertEqual(fit.positions, try CosineUMAP.fit(unitVectors: rows, dimensions: 2, ids: ids).positions)
        for index in ids.indices {
            let point = fit.positions[index]
            XCTAssertLessThanOrEqual(simd_length(point), 1.000001)
            let closest = ids.indices.filter { $0 != index }.min {
                simd_distance_squared(point, fit.positions[$0]) < simd_distance_squared(point, fit.positions[$1])
            }
            XCTAssertEqual(try XCTUnwrap(closest) / 16, index / 16)
            XCTAssertTrue(fit.neighbors[index].allSatisfy { $0.index / 16 == index / 16 })
        }
    }
}
