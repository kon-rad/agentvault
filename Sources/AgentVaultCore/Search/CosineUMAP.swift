import Accelerate
import Foundation
import simd

/// Builds exact directed cosine neighbors and optimizes a three-dimensional UMAP
/// layout of their fuzzy union. Input rows are validated, normalized vectors
/// from one model/dimension group, in stable archive order.
enum CosineUMAP {
    static let neighborCount = 15

    struct Neighbor: Equatable, Sendable {
        let index: Int
        let score: Float
    }

    struct Result: Sendable {
        let neighbors: [[Neighbor]]
        let positions: [SIMD3<Float>]
    }

    enum FitError: LocalizedError {
        case invalidShape
        var errorDescription: String? { "The vector matrix has an invalid shape." }
    }

    static func fit(unitVectors: [Float], dimensions: Int, ids: [Int64]) throws -> Result {
        let neighbors = try nearestNeighbors(unitVectors: unitVectors, dimensions: dimensions, ids: ids)
        let positions = try layout(neighbors)
        return Result(neighbors: neighbors, positions: positions)
    }

    /// The scratch matrix contains a slab of query rows, never the full archive
    /// squared. SGEMM scores unit vectors; the retained edges carry that score
    /// even after UMAP rescales their distances into membership strengths.
    static func nearestNeighbors(unitVectors: [Float], dimensions: Int, ids: [Int64]) throws -> [[Neighbor]] {
        try Task.checkCancellation()
        let count = ids.count
        guard dimensions > 0, dimensions <= Int(Int32.max), count <= Int(Int32.max),
              unitVectors.count.isMultiple(of: dimensions), unitVectors.count / dimensions == count else {
            throw FitError.invalidShape
        }
        let k = min(neighborCount, count - 1)
        guard k > 0 else { return Array(repeating: [], count: count) }
        let blockHeight = min(128, count, max(1, 1_048_576 / count))
        var scores = [Float](repeating: 0, count: blockHeight * count)
        var result: [[Neighbor]] = []
        result.reserveCapacity(count)
        try unitVectors.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            for start in stride(from: 0, to: count, by: blockHeight) {
                try Task.checkCancellation()
                let height = min(blockHeight, count - start)
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(height), Int32(count),
                            Int32(dimensions), 1, base + start * dimensions, Int32(dimensions),
                            base, Int32(dimensions), 0, &scores, Int32(count))
                for row in 0..<height {
                    let query = start + row
                    var best = [Neighbor]()
                    best.reserveCapacity(k)
                    var cutoff = -Float.infinity
                    let offset = row * count
                    for candidate in 0..<count where candidate != query {
                        let score = min(1, max(-1, scores[offset + candidate]))
                        if score < cutoff { continue }
                        if best.count == k {
                            let last = best[k - 1]
                            if score < last.score || (score == last.score && ids[candidate] >= ids[last.index]) {
                                continue
                            }
                            best.removeLast()
                        }
                        var slot = best.count
                        while slot > 0 {
                            let previous = best[slot - 1]
                            if previous.score > score || (previous.score == score && ids[previous.index] < ids[candidate]) {
                                break
                            }
                            slot -= 1
                        }
                        best.insert(Neighbor(index: candidate, score: score), at: slot)
                        if best.count == k { cutoff = best[k - 1].score }
                    }
                    result.append(best)
                }
            }
        }
        return result
    }

    /// Smooth kNN distance with local_connectivity=1: choose the bandwidth per
    /// point so its membership strengths have total mass near log2(k + 1), counting the implicit self slot.
    private static func memberships(_ row: [Neighbor]) -> [Float] {
        let distances = row.map { max(0, 1 - $0.score) }
        let rho = distances.first(where: { $0 > 0 }) ?? 0
        let adjusted = distances.map { max(0, $0 - rho) }
        let target = log2f(Float(row.count + 1)) // equivalent neighborhood with self in slot zero
        let floorSigma = max(Float.ulpOfOne, 0.001 * distances.reduce(0, +) / Float(row.count))
        func mass(_ sigma: Float) -> Float {
            adjusted.reduce(0) { $0 + expf(-$1 / sigma) }
        }
        var low = floorSigma
        var high: Float = 1
        while mass(high) < target && high < 1e6 { high *= 2 }
        for _ in 0..<24 {
            let mid = (low + high) * 0.5
            if mass(mid) > target { high = mid } else { low = mid }
        }
        return adjusted.map { expf(-$0 / high) }
    }

    private struct Edge {
        let left: Int
        let right: Int
        let interval: Float
        var nextEpoch: Float
    }

    private static func fuzzyGraph(_ neighbors: [[Neighbor]], epochs: Int) throws -> [Edge] {
        var weights: [[Float]] = []
        weights.reserveCapacity(neighbors.count)
        for (index, row) in neighbors.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            weights.append(memberships(row))
        }
        var edges: [Edge] = []
        // A pair receives p + q - pq, including one-way links with q = 0.
        for (left, row) in neighbors.enumerated() {
            if left.isMultiple(of: 256) { try Task.checkCancellation() }
            for (slot, link) in row.enumerated() {
                let right = link.index
                let reverse = neighbors[right].firstIndex { $0.index == left }
                if left > right, reverse != nil { continue }
                let p = weights[left][slot]
                let q = reverse.map { weights[right][$0] } ?? 0
                let strength = min(1, p + q - p * q)
                guard strength >= 1 / Float(epochs) else { continue }
                let interval = 1 / strength
                edges.append(Edge(left: left, right: right, interval: interval, nextEpoch: interval))
            }
        }
        return edges
    }

    // A private seeded generator keeps archive layouts reproducible without
    // depending on the Swift standard library's random sampling implementation.
    private struct Generator {
        var state: UInt64 = 0x66A5_C7B9_10DE_4F23
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var x = state
            x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
            x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
            return x ^ (x >> 31)
        }
        mutating func coordinate() -> Float {
            Float(next() >> 40) * (20 / 16_777_216) - 10
        }
    }

    private static func layout(_ neighbors: [[Neighbor]]) throws -> [SIMD3<Float>] {
        let count = neighbors.count
        guard count > 1 else { return Array(repeating: .zero, count: count) }
        let epochs = count > 10_000 ? 200 : 300
        var edges = try fuzzyGraph(neighbors, epochs: epochs)
        var random = Generator()
        var positions = (0..<count).map { _ in
            SIMD3(random.coordinate(), random.coordinate(), random.coordinate())
        }
        // Euclidean UMAP low-dimensional kernel q=1/(1+a*d^(2b)).
        // Parameters for spread=1 and min_dist=0.1; five negative samples per edge visit.
        let a: Float = 1.5769435, b: Float = 0.8950609
        let bound = SIMD3<Float>(repeating: 4)
        for epoch in 1...epochs {
            try Task.checkCancellation()
            let alpha = 1 - Float(epoch - 1) / Float(epochs)
            for e in edges.indices where edges[e].nextEpoch <= Float(epoch) {
                if e.isMultiple(of: 2048) { try Task.checkCancellation() }
                edges[e].nextEpoch += edges[e].interval
                let left = edges[e].left, right = edges[e].right
                let delta = positions[left] - positions[right]
                let distance = simd_length_squared(delta)
                if distance > 0 {
                    let power = powf(distance, b)
                    let gradient = -2 * b * a * power / (distance * (1 + a * power))
                    let step = alpha * simd_clamp(gradient * delta, -bound, bound)
                    positions[left] += step
                    positions[right] -= step
                }
                for _ in 0..<5 {
                    let head = random.next() & 1 == 0 ? left : right
                    let negative = Int(random.next() % UInt64(count))
                    if negative == head { continue }
                    let direction = positions[head] - positions[negative]
                    let d2 = simd_length_squared(direction)
                    let gradient = 2 * b / ((0.001 + d2) * (1 + a * powf(d2, b)))
                    positions[head] += alpha * simd_clamp(gradient * direction, -bound, bound)
                }
            }
        }
        // Only a uniform similarity transform, so all within-group distance
        // rankings survive placement into the renderer's bounded world.
        let center = positions.reduce(.zero, +) / Float(count)
        var radius: Float = 0
        for i in positions.indices {
            positions[i] -= center
            radius = max(radius, simd_length(positions[i]))
        }
        if radius > 0 {
            for i in positions.indices { positions[i] /= radius }
        }
        return positions
    }
}
