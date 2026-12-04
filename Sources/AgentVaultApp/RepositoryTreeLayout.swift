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
    static let pageWidth = 20.0
    static let minimumArm = 78.0
    static let labelHeight = 20.0

    // Linear for the first two Letter-sized pages. Larger files approach a four-page
    // visual ceiling while their exact physical line count remains in the inspector.
    static func pageHeight(_ count: Int?) -> Double {
        let reference = pageWidth * 11 / 8.5
        let pages = Double(max(0, count ?? 0)) / 60
        guard pages > 2 else { return reference * pages }
        return reference * (2 + 2 * ((pages - 2) / pages))
    }

    init(children: [String: [RepositoryEntry]], expanded: Set<String>, rootWidth: Double = 100,
         yaw: Double = 0.1, pitch: Double = 0.28, seedOnly: Bool = false, labelWidth: (String) -> Double) {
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

        let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
        var drawing = ProjectedPacking()
        let root = camera.face(center: Point(0, -Self.labelHeight / 2, 0), right: camera.horizontal,
                               width: rootWidth, height: Self.labelHeight).bounds
        drawing.reserve(root)
        var space = Occupancy()
        var pending = [(path: "", axis: Point.zero, angle: 0.0)]
        while let directory = pending.popLast() {
            let items = children[directory.path] ?? []
            let axis = directory.axis
            let half = max(0, Double(items.count - 1)) * Self.rowPitch / 2
            let firstY = directory.path.isEmpty ? axis.y + Self.rowPitch : axis.y - half
            let topY = directory.path.isEmpty ? axis.y : firstY - Self.rowPitch / 2
            let bottomY = firstY + 2 * half + Self.rowPitch / 2
            let trunk = Segment(start: Point(axis.x, topY, axis.z), end: Point(axis.x, bottomY, axis.z))
            lines.append(trunk)
            if !seedOnly { drawing.reserveWire(from: camera.position(trunk.start), to: camera.position(trunk.end)) }

            for (i, entry) in items.enumerated() {
                let folder = entry.kind == .folder
                let angle = directory.angle + Double(i) * .pi / 7
                let joint = Point(axis.x, firstY + Double(i) * Self.rowPitch, axis.z)
                let width = labelWidth(entry.name) + (folder ? 16 : 0)
                let height = folder ? 0 : Self.pageHeight(entry.lineCount)
                let descendants = sizes[entry.path] ?? 0
                let forkRadius = descendants == 0 ? 0 : 24 + 5 * log2(1 + Double(descendants))
                let extensionLength = folder ? width / 2 + 50 + forkRadius * 0.75 : 0
                let startDistance = Self.minimumArm + width / 2
                var best: (cost: Double, angle: Double, center: Point, tip: Point, direction: Point,
                           boxes: [Occupancy.Box], screenBounds: CGRect)?
                // Keep the spiral bearing when clear. Nearby bearings give a short lateral
                // escape when an arm points into the camera or across a wall of labels.
                for offset in [0.0, Double.pi / 9, -Double.pi / 9] {
                    let bearing = angle + offset
                    let direction = Point(cos(bearing), 0, sin(bearing))
                    let ray = camera.position(direction)
                    guard abs(ray.x) > 0.14 else { continue }
                    let right = RepositoryProjection.readableRight(radial: direction, yaw: yaw)
                    let label = camera.face(center: joint, right: right, width: width, height: Self.labelHeight).bounds
                    let pageHeight = max(1.2, height)
                    let page = camera.face(center: joint + Point(0, (Self.labelHeight + pageHeight) / 2, 0),
                                           right: right, width: Self.pageWidth, height: pageHeight).bounds
                    let face = (folder ? label : label.union(page)).insetBy(dx: -4, dy: -4)
                    var distance = startDistance
                    var attempts = 0
                    while true {
                        let rect = face.offsetBy(dx: ray.x * distance, dy: ray.y * distance)
                        let exit = seedOnly ? 0 : drawing.escapeDistance(rect, along: ray)
                        if exit == 0 {
                            let center = joint + direction * distance
                            let tip = center + direction * extensionLength
                            let boxes = Occupancy.footprint(center: center, direction: right, width: width,
                                                            height: height, tip: tip, forkRadius: forkRadius)
                            if seedOnly || space.score(boxes) == 0 || attempts >= 16 {
                                let crossingCost = seedOnly ? 0 : drawing.wirePenalty(face: rect, start: camera.position(joint),
                                                                       end: camera.position(tip))
                                let cost = distance + (offset == 0 ? 0 : 30) + crossingCost
                                if cost < (best?.cost ?? .infinity) {
                                    best = (cost, bearing, center, tip, direction, boxes, rect)
                                }
                                break
                            }
                        }
                        attempts += 1
                        if attempts >= 16 {
                            // Beyond the outer edge every previously placed face is clear.
                            // This jump bounds local probing even in a dense collinear run.
                            distance += max(32, ProjectedPacking.exit(rect, from: drawing.extent, along: ray) + 2)
                        } else {
                            distance += max(32, exit + 2)
                        }
                    }
                    if let best, best.cost <= startDistance + 1 { break }
                }
                // Among the three bearings at least one has a horizontal component > sin(20°)/2.
                guard let chosen = best else { continue }
                let tip = chosen.tip
                if !seedOnly {
                    drawing.reserve(chosen.screenBounds)
                    drawing.reserveWire(from: camera.position(joint), to: camera.position(tip))
                    space.reserve(chosen.boxes)
                }
                plates.append(Plate(entry: entry, center: chosen.center, direction: chosen.direction, width: width, pageHeight: height))
                lines.append(Segment(start: joint, end: tip))
                if folder {
                    if expanded.contains(entry.path) {
                        pending.append((entry.path, tip, chosen.angle + .pi / 24))
                    } else {
                        lines.append(Segment(start: tip - Point(0, 8, 0), end: tip + Point(0, 8, 0)))
                    }
                }
            }
        }
    }

    /// Unscaled arranged-view bounds are a conservative enclosure of each name and
    /// its attached page. The exact intersection test follows a sparse grid lookup.
    private struct ProjectedPacking {
        typealias Cell = SIMD2<Int>
        var extent = CGRect.null
        private var bins = [Cell: [CGRect]]()
        private var wires = Set<Cell>()

        private func cell(_ p: CGPoint, size: Double = 96) -> Cell {
            Cell(Int(floor(p.x / size)), Int(floor(p.y / size)))
        }

        mutating func reserve(_ rect: CGRect) {
            let lo = cell(CGPoint(x: rect.minX, y: rect.minY)), hi = cell(CGPoint(x: rect.maxX, y: rect.maxY))
            for x in lo.x...hi.x {
                for y in lo.y...hi.y { bins[Cell(x, y), default: []].append(rect) }
            }
            extent = extent.union(rect)
        }

        static func exit(_ rect: CGRect, from obstacle: CGRect, along ray: CGPoint) -> Double {
            guard obstacle.intersects(rect) else { return 0 }
            let x = ray.x > 0 ? (obstacle.maxX - rect.minX) / ray.x : (obstacle.minX - rect.maxX) / ray.x
            let y: Double
            if abs(ray.y) < 1e-8 { y = .infinity }
            else { y = ray.y > 0 ? (obstacle.maxY - rect.minY) / ray.y : (obstacle.minY - rect.maxY) / ray.y }
            return max(0.01, min(x, y))
        }

        func escapeDistance(_ rect: CGRect, along ray: CGPoint) -> Double {
            let lo = cell(CGPoint(x: rect.minX, y: rect.minY)), hi = cell(CGPoint(x: rect.maxX, y: rect.maxY))
            var jump = 0.0
            for x in lo.x...hi.x {
                for y in lo.y...hi.y {
                    for other in bins[Cell(x, y)] ?? [] { jump = max(jump, Self.exit(rect, from: other, along: ray)) }
                }
            }
            return jump
        }

        // Wires can meet or cross in this drawing. Discourage routes crossing existing
        // labels, and placements directly on already reserved wire corridors.
        private static func samples(from a: CGPoint, to b: CGPoint, visit: (CGPoint) -> Void) {
            let dx = b.x - a.x, dy = b.y - a.y
            let n = min(24, max(2, Int(ceil(hypot(dx, dy) / 24))))
            for i in 1..<n {
                let f = Double(i) / Double(n)
                visit(CGPoint(x: a.x + dx * f, y: a.y + dy * f))
            }
        }

        mutating func reserveWire(from a: CGPoint, to b: CGPoint) {
            Self.samples(from: a, to: b) { wires.insert(cell($0, size: 24)) }
        }

        func wirePenalty(face: CGRect, start: CGPoint, end: CGPoint) -> Double {
            var cost = wires.contains(cell(CGPoint(x: face.midX, y: face.midY), size: 24)) ? 60.0 : 0
            Self.samples(from: start, to: end) { p in
                if bins[cell(p)]?.contains(where: { $0.contains(p) }) == true { cost += 20 }
            }
            return cost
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
