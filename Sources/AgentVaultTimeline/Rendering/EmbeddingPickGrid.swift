import Foundation
import simd

struct EmbeddingCanvasPoint: Sendable {
    let id: Int64
    let position: SIMD3<Float>
    let harness: String
}

/// Logical-pixel grid in the same viewport and clip space as the Metal disc shader.
struct EmbeddingPickGrid {
    static let radius: Float = 3
    private static let cell: Float = 12
    private struct Entry {
        let center: SIMD2<Float>
        let depth: Float
        let id: Int64
        let next: Int
    }
    private var columns = 0
    private var rows = 0
    private var heads: [Int] = []
    private var entries: [Entry] = []

    mutating func rebuild(points: [EmbeddingCanvasPoint], matrix: simd_float4x4, size: CGSize) {
        let width = Float(size.width), height = Float(size.height)
        columns = max(1, Int(ceil(width / Self.cell)))
        rows = max(1, Int(ceil(height / Self.cell)))
        heads = Array(repeating: -1, count: rows * columns)
        entries.removeAll(keepingCapacity: true)
        entries.reserveCapacity(points.count)
        for point in points {
            let clip = matrix * SIMD4(point.position, 1)
            guard clip.w > 0, clip.z >= 0, clip.z <= clip.w,
                  abs(clip.x) <= clip.w, abs(clip.y) <= clip.w else { continue }
            let center = SIMD2((1 + clip.x / clip.w) * width / 2, (1 - clip.y / clip.w) * height / 2)
            let col = min(Int(center.x / Self.cell), columns - 1)
            let row = min(Int(center.y / Self.cell), rows - 1)
            let slot = row * columns + col
            entries.append(Entry(center: center, depth: clip.z / clip.w, id: point.id, next: heads[slot]))
            heads[slot] = entries.count - 1
        }
    }

    private func neighbors(_ center: SIMD2<Float>, radius: Float, _ visit: (Entry) -> Void) {
        let x0 = max(0, Int(floor((center.x - radius) / Self.cell)))
        let x1 = min(columns - 1, Int(floor((center.x + radius) / Self.cell)))
        let y0 = max(0, Int(floor((center.y - radius) / Self.cell)))
        let y1 = min(rows - 1, Int(floor((center.y + radius) / Self.cell)))
        guard x0 <= x1, y0 <= y1 else { return }
        for y in y0...y1 {
            for x in x0...x1 {
                var i = heads[y * columns + x]
                while i >= 0 {
                    let entry = entries[i]
                    if simd_distance_squared(entry.center, center) <= radius * radius { visit(entry) }
                    i = entry.next
                }
            }
        }
    }

    func pick(at point: CGPoint) -> [Int64] {
        let cursor = SIMD2(Float(point.x), Float(point.y))
        // Every disc that can cover a candidate is within 8 + radius of
        // the pointer. Read those grid cells once, then test front to back.
        var local: [Entry] = []
        neighbors(cursor, radius: 8 + Self.radius) { local.append($0) }
        local.sort { ($0.depth, $0.id) < ($1.depth, $1.id) }
        var candidates = local.filter { simd_distance_squared($0.center, cursor) <= 64 }
        candidates.sort {
            let a = simd_distance_squared($0.center, cursor)
            let b = simd_distance_squared($1.center, cursor)
            if a != b { return a < b }
            return ($0.depth, $0.id) < ($1.depth, $1.id)
        }
        let coincidentSquared: Float = 0.0001
        for hit in candidates {
            var hidden = false
            for other in local {
                if other.id == hit.id { break }
                let distance = simd_distance_squared(other.center, hit.center)
                if distance < coincidentSquared || (other.depth < hit.depth && distance <= Self.radius * Self.radius) {
                    hidden = true
                    break
                }
            }
            if !hidden {
                return local.compactMap {
                    simd_distance_squared($0.center, hit.center) < coincidentSquared ? $0.id : nil
                }
            }
        }
        return []
    }
}
