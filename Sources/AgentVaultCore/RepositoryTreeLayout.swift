import CoreGraphics
import Foundation
import simd

public struct RepositoryTreeLayout: Sendable {
    public typealias Point = SIMD3<Double>

    public struct Plate: Sendable {
        public let entry: RepositoryEntry
        public let center: Point
        public let direction: Point
        public let width: Double
        public let pageHeight: Double
    }

    public struct Segment: Sendable {
        public let start: Point
        public let end: Point
        public internal(set) var fileRailFor: String? = nil
    }

    public private(set) var plates: [Plate] = []
    public private(set) var lines: [Segment] = []
    static let rowPitch = 36.0
    static let pageWidth = RepositoryPageMetrics.width
    static let minimumArm = 78.0
    static let labelHeight = 20.0
    // A 14-unit diagonal nameplate fits on the file pitch without touching
    // the next parallel nameplate; folder labels retain their original height.
    static let fileLabelHeight = 14.0

    /// Files read in alphabetical order, ignoring case, with the full path as a stable tie-break.
    static func fileOrder(_ a: RepositoryEntry, _ b: RepositoryEntry) -> Bool {
        let x = a.name.lowercased().utf8, y = b.name.lowercased().utf8
        if x.elementsEqual(y) { return a.path.utf8.lexicographicallyPrecedes(b.path.utf8) }
        return x.lexicographicallyPrecedes(y)
    }

    static func pageHeight(_ count: Int?) -> Double {
        RepositoryPageMetrics.height(lineCount: count)
    }

    public init(children: [String: [RepositoryEntry]], expanded: Set<String>, rootWidth: Double = 100,
                yaw: Double = 0.1, pitch: Double = 0.28, seedOnly: Bool = false, spacing: Double = 1, readablePages: Bool = false,
                labelWidth: (String) -> Double = RepositoryTreeLayout.labelWidth) {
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

        // The spacing slider stretches the gap between sibling folders and the arm to each child.
        let spacing = min(6, max(0.5, spacing))
        let rowPitch = Self.rowPitch * spacing
        let minimumArm = Self.minimumArm * spacing
        let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
        var drawing = ProjectedPacking()
        let root = camera.face(center: Point(0, -Self.labelHeight / 2, 0), right: camera.horizontal,
                               width: rootWidth, height: Self.labelHeight).bounds
        var space = Occupancy()
        var pending = [(path: "", axis: Point.zero, angle: 0.0)]
        var reservedFileRows = Set<String>()
        var fileBoundsAtOrigin: [String: [CGRect]] = [:]

        // Reserve each expanded child's file row when placing its folder branch.
        // Later siblings must move around that row, rather than pushing the row
        // away from the child axis after the branch has already been fixed.
        func childFileBounds(path: String, axis: Point) -> [CGRect] {
            guard expanded.contains(path) else { return [] }
            let base: [CGRect]
            if let cached = fileBoundsAtOrigin[path] {
                base = cached
            } else {
                let entries = children[path] ?? []
                let files = entries.filter { $0.kind != .folder }.sorted(by: Self.fileOrder)
                let folderCount = entries.filter { $0.kind == .folder }.count
                let joint = Point(0, -Double(folderCount) * rowPitch / 2, 0)
                var bounds = files.enumerated().flatMap { i, entry -> [CGRect] in
                    let anchor = joint + camera.horizontal * (Self.pageWidth / 2 + RepositoryPageMetrics.axisGap + Double(i) * Self.pageWidth)
                    let name = RepositoryProjection.fileLabel(at: anchor, width: labelWidth(entry.name),
                                                               height: Self.fileLabelHeight, rail: camera.horizontal,
                                                               yaw: yaw, pitch: pitch).projected(by: camera).bounds
                    let height = RepositoryPageMetrics.height(lineCount: entry.lineCount, readableCode: readablePages)
                    let page = camera.face(center: anchor + Point(0, height / 2, 0), right: camera.horizontal,
                                           width: Self.pageWidth, height: height).bounds
                    return [name.insetBy(dx: -4, dy: -4), page.insetBy(dx: -4, dy: -4)]
                }
                if !files.isEmpty {
                    let name = path.split(separator: "/").last.map(String.init) ?? path
                    let width = labelWidth(name) + 16
                    let center = joint - camera.horizontal * (width / 2 + RepositoryPageMetrics.axisGap)
                    bounds.append(camera.face(center: center, right: camera.horizontal, width: width, height: Self.labelHeight).bounds.insetBy(dx: -4, dy: -4))
                }
                base = bounds
                fileBoundsAtOrigin[path] = base
            }
            let projected = camera.position(axis)
            return base.map { $0.offsetBy(dx: projected.x, dy: projected.y) }
        }
        while let directory = pending.popLast() {
            let items = children[directory.path] ?? []
            let folders = items.filter { $0.kind == .folder }
            let files = items.filter { $0.kind != .folder }.sorted(by: Self.fileOrder)
            let axis = directory.axis
            let stationCount = folders.count + (files.isEmpty ? 0 : 1)
            let half = Double(max(0, stationCount - 1)) * rowPitch / 2
            // Leave room below the root title for the diagonal filename plates.
            // Without this clearance the packing pass pushes the whole row sideways.
            let titleClearance = (rootWidth / 2 + Self.labelHeight) / max(0.2, abs(cos(pitch)))
            let rootLead = files.isEmpty ? rowPitch : max(2 * rowPitch, 2 * Self.rowPitch, titleClearance)
            let firstY = directory.path.isEmpty ? axis.y + (stationCount == 0 ? 0 : rootLead) : axis.y - half
            let topY = directory.path.isEmpty ? axis.y : firstY - rowPitch / 2
            let bottomY = firstY + 2 * half + rowPitch / 2
            let trunk = Segment(start: Point(axis.x, topY, axis.z), end: Point(axis.x, bottomY, axis.z))
            lines.append(trunk)
            if !seedOnly { drawing.reserveWire(from: camera.position(trunk.start), to: camera.position(trunk.end)) }

            // Place the file row first, next to this directory's own axis. Reserve it
            // before arranging child folders so their branches yield to the row rather
            // than pushing every file far away from its parent.
            if !files.isEmpty {
                let joint = Point(axis.x, firstY, axis.z)
                addFileRail(files, directory: directory.path, joint: joint, camera: camera, yaw: yaw,
                            pitch: pitch, seedOnly: seedOnly, arm: Self.pageWidth / 2 + RepositoryPageMetrics.axisGap,
                            readablePages: readablePages, preReserved: reservedFileRows.contains(directory.path),
                            labelWidth: labelWidth, drawing: &drawing)
            }
            // The diagonal filename bounds can overlap the title's bounding box
            // despite the actual faces being clear. Reserve the title only after
            // placing the root row; the root lead above provides physical clearance.
            if directory.path.isEmpty && !seedOnly {
                drawing.reserve(root)
                if !files.isEmpty {
                    let row = Point(axis.x, firstY, axis.z) - camera.horizontal * (rootWidth / 2 + RepositoryPageMetrics.axisGap)
                    drawing.reserve(camera.face(center: row, right: camera.horizontal, width: rootWidth, height: Self.labelHeight).bounds)
                }
            }

            for (i, entry) in folders.enumerated() {
                let angle = directory.angle + Double(i) * .pi / 7
                let joint = Point(axis.x, firstY + Double(i + (files.isEmpty ? 0 : 1)) * rowPitch, axis.z)
                let width = labelWidth(entry.name) + 16
                let descendants = sizes[entry.path] ?? 0
                let childHasFiles = expanded.contains(entry.path) && (children[entry.path] ?? []).contains { $0.kind != .folder }
                let forkRadius = descendants == 0 ? 0 : 24 + 5 * log2(1 + Double(descendants))
                let extensionLength = width / 2 + 50 * spacing + forkRadius * 0.75
                let startDistance = minimumArm + width / 2
                var best: (cost: Double, angle: Double, center: Point, tip: Point, direction: Point,
                           boxes: [Occupancy.Box], screenBounds: CGRect, childFileBounds: [CGRect])?
                // Keep the spiral bearing when clear. Nearby bearings give a short lateral
                // escape when an arm points into the camera or across a wall of labels.
                for offset in [0.0, Double.pi / 9, -Double.pi / 9, Double.pi, Double.pi + .pi / 9, Double.pi - .pi / 9] {
                    let bearing = angle + offset
                    let direction = Point(cos(bearing), 0, sin(bearing))
                    let ray = camera.position(direction)
                    guard abs(ray.x) > 0.14 else { continue }
                    let right = RepositoryProjection.readableRight(radial: direction, yaw: yaw)
                    let label = camera.face(center: joint, right: right, width: width, height: Self.labelHeight).bounds
                    let face = label.insetBy(dx: -4, dy: -4)
                    // A child row extends to the right of its axis. Put it beyond
                    // the parent label on either side, preserving spiral bearings.
                    let rowExtent = childHasFiles && ray.x < 0
                        ? (childFileBounds(path: entry.path, axis: .zero).map(\.maxX).max() ?? 0) : 0
                    let clearance = face.width / 2 + max(0, rowExtent) + 12
                    let childExtension = childHasFiles ? max(extensionLength, clearance / abs(ray.x)) : extensionLength
                    var distance = startDistance
                    var attempts = 0
                    while true {
                        let rect = face.offsetBy(dx: ray.x * distance, dy: ray.y * distance)
                        let center = joint + direction * distance
                        let tip = center + direction * childExtension
                        let childBounds = seedOnly ? [] : childFileBounds(path: entry.path, axis: tip)
                        let exit = seedOnly ? 0 : max(drawing.escapeDistance(rect, along: ray),
                                                       childBounds.map { drawing.escapeDistance($0, along: ray) }.max() ?? 0)
                        if exit == 0 {
                            let boxes = Occupancy.footprint(center: center, direction: right, width: width,
                                                            tip: tip, forkRadius: forkRadius)
                            if seedOnly || space.score(boxes) == 0 || attempts >= 16 {
                                let crossingCost = seedOnly ? 0 : drawing.wirePenalty(face: rect, start: camera.position(joint),
                                                                       end: camera.position(tip))
                                let cost = distance + (childExtension - extensionLength) * 0.15 + (offset == 0 ? 0 : 30) + crossingCost
                                if cost < (best?.cost ?? .infinity) {
                                    best = (cost, bearing, center, tip, direction, boxes, rect, childBounds)
                                }
                                break
                            }
                        }
                        attempts += 1
                        if attempts >= 16 {
                            // Beyond the outer edge every previously placed face is clear.
                            // This jump bounds local probing even in a dense collinear run.
                            let combined = childBounds.reduce(rect) { $0.union($1) }
                            distance += max(32, ProjectedPacking.exit(combined, from: drawing.extent, along: ray) + 2)
                        } else {
                            distance += max(32, exit + 2)
                        }
                    }
                    if let best, best.cost <= startDistance + 1 { break }
                }
                // The six bearings include both directions along the spiral.
                guard let chosen = best else { continue }
                let tip = chosen.tip
                if !seedOnly {
                    drawing.reserve(chosen.screenBounds)
                    drawing.reserveWire(from: camera.position(joint), to: camera.position(tip))
                    for rect in chosen.childFileBounds { drawing.reserve(rect) }
                    if !chosen.childFileBounds.isEmpty { reservedFileRows.insert(entry.path) }
                    space.reserve(chosen.boxes)
                }
                plates.append(Plate(entry: entry, center: chosen.center, direction: chosen.direction, width: width, pageHeight: 0))
                lines.append(Segment(start: joint, end: tip))
                if expanded.contains(entry.path) {
                    pending.append((entry.path, tip, chosen.angle + .pi / 24))
                } else {
                    lines.append(Segment(start: tip - Point(0, 8, 0), end: tip + Point(0, 8, 0)))
                }
            }

        }
    }

    private struct RailLeaf {
        let entry: RepositoryEntry
        let width: Double
        let height: Double
        let label: CGRect
        let page: CGRect
    }

    private mutating func addFileRail(_ files: [RepositoryEntry], directory: String, joint: Point,
                                      camera: RepositoryProjection, yaw: Double, pitch: Double, seedOnly: Bool, arm: Double, readablePages: Bool, preReserved: Bool,
                                      labelWidth: (String) -> Double, drawing: inout ProjectedPacking) {
        let right = camera.horizontal
        let leaves = files.map { entry in
            let width = labelWidth(entry.name)
            let height = RepositoryPageMetrics.height(lineCount: entry.lineCount, readableCode: readablePages)
            let pageHeight = max(1.2, height)
            let label = RepositoryProjection.fileLabel(at: joint, width: width, height: Self.fileLabelHeight,
                                                       rail: right, yaw: yaw, pitch: pitch).projected(by: camera)
            let page = camera.face(center: joint + Point(0, pageHeight / 2, 0), right: right,
                                   width: Self.pageWidth, height: pageHeight)
            return RailLeaf(entry: entry, width: width, height: height,
                            label: label.bounds.insetBy(dx: -4, dy: -4), page: page.bounds.insetBy(dx: -4, dy: -4))
        }

        // Parallel 45° names can share horizontal extent even when their filenames are very long.
        // A horizontal displacement of thickness/sin(45°) clears both diagonals. The upright
        // pages live on the opposite side of the rail and only require their own width.
        let spacing = Self.pageWidth
        // One unbroken row in alphabetical order: every leaf sits one fixed pitch from its
        // neighbour. Crowding moves the whole row outward together, never a single file, and
        // the row always runs the same way so the order cannot reverse.
        let ray = CGPoint(x: 1, y: 0)
        var start = arm
        if !seedOnly && !preReserved {
            var attempts = 0
            while true {
                var jump = 0.0
                for (i, leaf) in leaves.enumerated() {
                    let dx = start + Double(i) * spacing
                    jump = max(jump, drawing.escapeDistance(leaf.label.offsetBy(dx: dx, dy: 0), along: ray),
                               drawing.escapeDistance(leaf.page.offsetBy(dx: dx, dy: 0), along: ray))
                }
                if jump == 0 { break }
                attempts += 1
                if attempts >= 16 {
                    var union = CGRect.null
                    for (i, leaf) in leaves.enumerated() {
                        union = union.union(leaf.label.union(leaf.page).offsetBy(dx: Double(i) * spacing, dy: 0))
                    }
                    start += ProjectedPacking.exit(union.offsetBy(dx: start, dy: 0), from: drawing.extent, along: ray) + 2
                    break
                }
                start += jump + 2
            }
        }
        let solution = (offsets: leaves.indices.map { start + Double($0) * spacing },
                        reach: start + Double(leaves.count - 1) * spacing + Self.pageWidth / 2 + 4)
        let sign = 1.0
        // Defer all reservations until the rail is packed. Long diagonal names on
        // this rail have overlapping bounding boxes but disjoint faces by construction.
        for (leaf, offset) in zip(leaves, solution.offsets) {
            plates.append(Plate(entry: leaf.entry, center: joint + right * offset, direction: right,
                                width: leaf.width, pageHeight: leaf.height))
            if !seedOnly && !preReserved {
                drawing.reserve(leaf.label.offsetBy(dx: offset, dy: 0))
                drawing.reserve(leaf.page.offsetBy(dx: offset, dy: 0))
            }
        }
        let tip = joint + right * (sign * solution.reach)
        lines.append(Segment(start: joint, end: tip, fileRailFor: directory))
        if !seedOnly { drawing.reserveWire(from: camera.position(joint), to: camera.position(tip)) }
    }

    /// Unscaled arranged-view bounds are a conservative enclosure of each name and
    /// its attached page. The exact intersection test follows a sparse grid lookup.
    private struct ProjectedPacking {
        typealias Cell = SIMD2<Int>
        var extent = CGRect.null
        private var levels = [Level]()
        private var wires = Set<Cell>()

        private static func cell(_ p: CGPoint, size: Double) -> Cell {
            Cell(Int(floor(p.x / size)), Int(floor(p.y / size)))
        }

        // Store each face at a resolution appropriate to its extent. A very long
        // diagonal name may have a huge enclosing rectangle despite using little ink.
        // It occupies at most 25 cells; a large query only visits populated records
        // if enumerating empty fine-grid coordinates would be more expensive.
        private struct Level {
            let size: Double
            var extent = CGRect.null
            var bins = [Cell: [CGRect]]()
            var records = [CGRect]()

            mutating func insert(_ rect: CGRect) {
                let lo = cell(CGPoint(x: rect.minX, y: rect.minY), size: size)
                let hi = cell(CGPoint(x: rect.maxX, y: rect.maxY), size: size)
                for x in lo.x...hi.x {
                    for y in lo.y...hi.y { bins[Cell(x, y), default: []].append(rect) }
                }
                records.append(rect)
                extent = extent.union(rect)
            }

            func nearby(_ rect: CGRect, visit: (CGRect) -> Void) {
                guard rect.intersects(extent) else { return }
                let lo = cell(CGPoint(x: rect.minX, y: rect.minY), size: size)
                let hi = cell(CGPoint(x: rect.maxX, y: rect.maxY), size: size)
                if Double(hi.x - lo.x + 1) * Double(hi.y - lo.y + 1) > Double(records.count) {
                    for other in records where other.intersects(rect) { visit(other) }
                } else {
                    for x in lo.x...hi.x {
                        for y in lo.y...hi.y {
                            for other in bins[Cell(x, y)] ?? [] where other.intersects(rect) { visit(other) }
                        }
                    }
                }
            }
        }

        mutating func reserve(_ rect: CGRect) {
            let level = max(0, Int(ceil(log2(max(1, max(rect.width, rect.height)) / 384))))
            while levels.count <= level { levels.append(Level(size: 96 * pow(2, Double(levels.count)))) }
            levels[level].insert(rect)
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
            var jump = 0.0
            for level in levels {
                level.nearby(rect) { jump = max(jump, Self.exit(rect, from: $0, along: ray)) }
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
            Self.samples(from: a, to: b) { wires.insert(Self.cell($0, size: 24)) }
        }

        func wirePenalty(face: CGRect, start: CGPoint, end: CGPoint) -> Double {
            var cost = wires.contains(Self.cell(CGPoint(x: face.midX, y: face.midY), size: 24)) ? 60.0 : 0
            Self.samples(from: start, to: end) { p in
                if levels.contains(where: { level in
                    level.bins[Self.cell(p, size: level.size)]?.contains(where: { $0.contains(p) }) == true
                }) { cost += 20 }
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

        static func footprint(center: Point, direction: Point, width: Double,
                              tip: Point, forkRadius: Double) -> [Box] {
            let radius = min(160, width / 2)
            let horizontal = Point(abs(direction.x) * radius + 3, 0, abs(direction.z) * radius + 3)
            let label = Box(min: center - horizontal - Point(0, labelHeight / 2, 0),
                            max: center + horizontal + Point(0, labelHeight / 2, 0))
            var boxes = [label]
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
