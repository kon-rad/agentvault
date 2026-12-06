import Foundation
import simd

/// Memory-palace layout of an indexed repository. Each folder is a room of constant height.
/// Depth runs along +x: every room at one depth shares a column, and a room's children sit
/// in the next column, spread along z around the parent so no two subtrees overlap.
/// A room's files hang from its ceiling as a grid of rectangles whose height follows the
/// physical line count. Y is up. Units are scene units, not points.
public struct RepositoryPalaceLayout: Sendable {
    public typealias Point = SIMD3<Double>

    public struct Panel: Sendable {
        public let entry: RepositoryEntry
        /// Centre of the rectangle. Its normal is +z and it is double-sided.
        public let center: Point
        public let width: Double
        public let height: Double
        /// How many source lines fit on the face at the code line height.
        public var visibleLines: Int { max(1, Int(height / RepositoryPalaceLayout.codeLineHeight)) }
    }

    public struct Room: Sendable {
        public let path: String
        public let name: String
        public let depth: Int
        /// Centre of the floor.
        public let center: Point
        public let size: Point
        public let fileCount: Int
    }

    public struct Link: Sendable {
        public let parent: String
        public let child: String
        public let start: Point
        public let end: Point
    }

    public private(set) var rooms: [Room] = []
    public private(set) var panels: [Panel] = []
    public private(set) var links: [Link] = []

    public static let roomHeight = 22.0
    public static let panelWidth = 5.0
    public static let cellPitch = 7.5
    public static let codeLineHeight = 0.22
    public static let baseGap = 10.0
    static let minimumRoom = 16.0
    static let margin = 3.0
    static let ceilingInset = 1.0

    /// 0.22 units per line to 60 lines (one page), then a smooth approach to the ceiling cap.
    public static func panelHeight(_ lines: Int?) -> Double {
        let cap = roomHeight - 4
        let page = 60 * codeLineHeight
        let count = Double(max(0, lines ?? 0))
        guard count > 60 else { return max(1.2, count * codeLineHeight) }
        return page + (cap - page) * (1 - 60 / count)
    }

    public init(children: [String: [RepositoryEntry]], rootName: String, spacing: Double = 1) {
        let gap = Self.baseGap * min(6, max(0.5, spacing))
        struct Node {
            var path: String, name: String, depth: Int
            var files: [RepositoryEntry], folders: [String]
            var size: Point
            var span = 0.0
            var z = 0.0
        }
        var nodes = [Node]()
        var index = [String: Int]()

        // Breadth-first so a parent always precedes its children.
        var queue = [("", rootName, 0)]
        var head = 0
        while head < queue.count {
            let (path, name, depth) = queue[head]; head += 1
            let items = children[path] ?? []
            let files = items.filter { $0.kind != .folder }.sorted(by: RepositoryTreeLayout.fileOrder)
            let folders = items.filter { $0.kind == .folder }.sorted(by: RepositoryTreeLayout.fileOrder)
            let columns = max(1, Int(Double(files.count).squareRoot().rounded(.up)))
            let rows = max(1, Int((Double(files.count) / Double(columns)).rounded(.up)))
            let size = Point(max(Self.minimumRoom, Double(rows) * Self.cellPitch + 2 * Self.margin),
                             Self.roomHeight,
                             max(Self.minimumRoom, Double(columns) * Self.cellPitch + 2 * Self.margin))
            index[path] = nodes.count
            nodes.append(Node(path: path, name: name, depth: depth, files: files,
                              folders: folders.map(\.path), size: size))
            for folder in folders { queue.append((folder.path, folder.name, depth + 1)) }
        }

        // Column x positions: one shared x per depth, wide enough for its widest room.
        var columnWidth = [Double]()
        for node in nodes {
            if node.depth == columnWidth.count { columnWidth.append(0) }
            columnWidth[node.depth] = max(columnWidth[node.depth], node.size.x)
        }
        var columnX = [Double]()
        var cursor = 0.0
        for (depth, width) in columnWidth.enumerated() {
            cursor += depth == 0 ? width / 2 : columnWidth[depth - 1] / 2 + gap + width / 2
            columnX.append(cursor)
        }

        // Subtree extent along z, children first (reverse BFS order).
        for i in nodes.indices.reversed() {
            let kids = nodes[i].folders.compactMap { index[$0] }.map { nodes[$0].span }
            let stacked = kids.reduce(0, +) + Double(max(0, kids.count - 1)) * gap
            nodes[i].span = max(nodes[i].size.z, stacked)
        }
        // Centre each child run on its parent.
        nodes[0].z = 0
        for i in nodes.indices {
            let kids = nodes[i].folders.compactMap { index[$0] }
            let stacked = kids.map { nodes[$0].span }.reduce(0, +) + Double(max(0, kids.count - 1)) * gap
            var z = nodes[i].z - stacked / 2
            for k in kids {
                nodes[k].z = z + nodes[k].span / 2
                z += nodes[k].span + gap
            }
        }

        for node in nodes {
            let floor = Point(columnX[node.depth], 0, node.z)
            rooms.append(Room(path: node.path, name: node.name, depth: node.depth, center: floor,
                              size: node.size, fileCount: node.files.count))
            let columns = max(1, Int(Double(node.files.count).squareRoot().rounded(.up)))
            let rows = max(1, Int((Double(node.files.count) / Double(columns)).rounded(.up)))
            for (i, file) in node.files.enumerated() {
                // Alphabetical order runs along z within a row, then to the next row along x.
                let row = i / columns, column = i % columns
                let x = floor.x - Double(rows - 1) * Self.cellPitch / 2 + Double(row) * Self.cellPitch
                let z = floor.z - Double(columns - 1) * Self.cellPitch / 2 + Double(column) * Self.cellPitch
                let height = Self.panelHeight(file.lineCount)
                let top = Self.roomHeight - Self.ceilingInset
                panels.append(Panel(entry: file, center: Point(x, top - height / 2, z),
                                    width: Self.panelWidth, height: height))
            }
            for child in node.folders.compactMap({ index[$0] }) {
                let c = nodes[child]
                links.append(Link(parent: node.path, child: c.path,
                                  start: Point(floor.x + node.size.x / 2, Self.roomHeight / 2, floor.z),
                                  end: Point(columnX[c.depth] - c.size.x / 2, Self.roomHeight / 2, c.z)))
            }
        }
    }

    /// Axis-aligned bounds of every room, as (min, max).
    public var bounds: (min: Point, max: Point) {
        var low = Point(repeating: .infinity), high = Point(repeating: -.infinity)
        for room in rooms {
            low = simd_min(low, room.center - Point(room.size.x / 2, 0, room.size.z / 2))
            high = simd_max(high, room.center + Point(room.size.x / 2, room.size.y, room.size.z / 2))
        }
        return rooms.isEmpty ? (.zero, .zero) : (low, high)
    }
}
