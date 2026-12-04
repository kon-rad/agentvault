import AgentVaultCore
import Foundation
import simd

struct RepositoryTreeLayout {
    typealias Point = SIMD3<Double>

    struct Plate {
        let entry: RepositoryEntry
        let center: Point
        let direction: Point
        let width: Double
        let pageHeight: Double
    }

    struct Segment { let start: Point; let end: Point }

    var plates: [Plate] = []
    var lines: [Segment] = []
    static let rowPitch = 36.0
    static let pageWidth = 14.0
    static let labelHeight = 20.0

    // Linear for the first two Letter-sized pages. Larger files approach a four-page
    // visual ceiling while their exact physical line count remains in the inspector.
    static func pageHeight(_ count: Int?) -> Double {
        let reference = pageWidth * 11 / 8.5
        let pages = Double(max(0, count ?? 0)) / 60
        guard pages > 2 else { return reference * pages }
        return reference * (2 + 2 * ((pages - 2) / pages))
    }

    init(children: [String: [RepositoryEntry]], expanded: Set<String>, labelWidth: (String) -> Double) {
        // Estimate the space needed at an expanded fork, including its grandchildren.
        // Saturating this estimate keeps one very deep subtree from stretching the whole tree.
        var traversal = [""]
        var index = 0
        while index < traversal.count {
            let items = children[traversal[index]] ?? []
            traversal.append(contentsOf: items.lazy.filter { $0.kind == .folder && expanded.contains($0.path) }.map(\.path))
            index += 1
        }
        var sizes = [String: Int]()
        for directory in traversal.reversed() {
            let items = children[directory] ?? []
            sizes[directory] = items.reduce(min(256, items.count)) { min(256, $0 + (sizes[$1.path] ?? 0)) }
        }

        var space = Occupancy()
        var pending = [(path: "", axis: Point.zero, angle: 0.0)]
        while let directory = pending.popLast() {
            let items = children[directory.path] ?? []
            let axis = directory.axis
            let half = max(0, Double(items.count - 1)) * Self.rowPitch / 2
            let firstY = directory.path.isEmpty ? axis.y + Self.rowPitch : axis.y - half
            let topY = directory.path.isEmpty ? axis.y : firstY - Self.rowPitch / 2
            let bottomY = firstY + 2 * half + Self.rowPitch / 2
            lines.append(Segment(start: Point(axis.x, topY, axis.z), end: Point(axis.x, bottomY, axis.z)))

            for (i, entry) in items.enumerated() {
                let folder = entry.kind == .folder
                let angle = directory.angle + Double(i) * .pi / 7
                let direction = Point(cos(angle), 0, sin(angle))
                let joint = Point(axis.x, firstY + Double(i) * Self.rowPitch, axis.z)
                let width = labelWidth(entry.name) + (folder ? 16 : 0)
                let height = folder ? 0 : Self.pageHeight(entry.lineCount)
                let descendants = sizes[entry.path] ?? 0
                let forkRadius = descendants == 0 ? 0 : 24 + 5 * log2(1 + Double(descendants))
                let extensionLength = folder ? width / 2 + 30 + forkRadius / 2 : 0
                let startDistance = 48 + width / 2
                let step = max(24, min(64, width / 2))

                // Walk outward along this fixed azimuth. Prefer the first clear slot; in
                // a dense region use the least occupied of eight finite candidates.
                var bestScore = Int.max
                var center = joint
                var tip = joint
                var bestBoxes = [Occupancy.Box]()
                for candidate in 0..<8 {
                    let position = joint + direction * (startDistance + Double(candidate) * step)
                    let terminal = position + direction * extensionLength
                    let boxes = Occupancy.footprint(center: position, direction: direction, width: width,
                                                     height: height, tip: terminal, forkRadius: forkRadius)
                    let score = space.score(boxes)
                    if score < bestScore {
                        bestScore = score
                        center = position
                        tip = terminal
                        bestBoxes = boxes
                    }
                    if score == 0 { break }
                }
                space.reserve(bestBoxes)
                plates.append(Plate(entry: entry, center: center, direction: direction, width: width, pageHeight: height))
                lines.append(Segment(start: joint, end: tip))
                if folder {
                    if expanded.contains(entry.path) {
                        pending.append((entry.path, tip, angle + .pi / 24))
                    } else {
                        lines.append(Segment(start: tip - Point(0, 8, 0), end: tip + Point(0, 8, 0)))
                    }
                }
            }
        }
    }

    /// A coarse world-space grid handles crowded cousins as well as siblings, without
    /// comparing every leaf against the entire repository. Long labels are sampled over
    /// their central 320 units to bound the cost per candidate.
    private struct Occupancy {
        struct Box { let min: Point; let max: Point }
        typealias Cell = SIMD3<Int>
        var used = Set<Cell>()

        static func footprint(center: Point, direction: Point, width: Double, height: Double,
                              tip: Point, forkRadius: Double) -> [Box] {
            let radius = min(160, width / 2)
            let horizontal = Point(abs(direction.x) * radius + 3, 0, abs(direction.z) * radius + 3)
            let label = Box(min: center - horizontal - Point(0, labelHeight / 2, 0),
                            max: center + horizontal + Point(0, labelHeight / 2, 0))
            var boxes = [label]
            if height > 0 {
                let page = Point(abs(direction.x) * pageWidth / 2 + 2, 0, abs(direction.z) * pageWidth / 2 + 2)
                let attachment = center + Point(0, labelHeight / 2, 0)
                boxes.append(Box(min: attachment - page, max: attachment + page + Point(0, height, 0)))
            }
            if forkRadius > 0 {
                let extent = Point(forkRadius, rowPitch, forkRadius)
                boxes.append(Box(min: tip - extent, max: tip + extent))
            }
            return boxes
        }

        private static func cells(in box: Box, visit: (Cell) -> Void) {
            let size = 28.0
            let low = Cell(floor(box.min / size)), high = Cell(floor(box.max / size))
            for x in low.x...high.x {
                for y in low.y...high.y {
                    for z in low.z...high.z { visit(Cell(x, y, z)) }
                }
            }
        }

        func score(_ boxes: [Box]) -> Int {
            var score = 0
            for box in boxes {
                Self.cells(in: box) { if used.contains($0) { score += 1 } }
            }
            return score
        }

        mutating func reserve(_ boxes: [Box]) {
            for box in boxes { Self.cells(in: box) { used.insert($0) } }
        }
    }
}
