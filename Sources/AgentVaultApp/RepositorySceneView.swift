import AgentVaultCore
import AppKit
import SwiftUI
import simd

/// Screen-facing plates sit on a world-space tree. The orthographic camera preserves their
/// proportions and keeps names readable when looking at the back of a branch.
struct RepositorySceneView: View {
    let snapshot: RepositorySnapshot
    let rootName: String
    let selectedPath: String?
    let onSelect: (String) -> Void

    @State private var command = SceneCommand()

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            TreeCanvas(snapshot: snapshot, rootName: rootName, selectedPath: selectedPath,
                       command: command, onSelect: onSelect)
                .help("Drag to orbit. Shift-drag or scroll the trackpad to pan. Pinch or use the mouse wheel to zoom. Double-click a folder to expand or collapse it.")
            HStack(spacing: 6) {
                Button { command = SceneCommand(.fit) } label: { Image(systemName: "viewfinder") }
                    .help("Fit repository")
                    .accessibilityLabel("Fit repository")
                Button { command = SceneCommand(.smaller) } label: { Image(systemName: "minus.magnifyingglass") }
                    .accessibilityLabel("Zoom out")
                Button { command = SceneCommand(.larger) } label: { Image(systemName: "plus.magnifyingglass") }
                    .accessibilityLabel("Zoom in")
            }
            .padding(6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(10)
        }
    }
}

private struct SceneCommand {
    enum Action { case fit, smaller, larger }
    let id = UUID()
    var action: Action = .fit
    init(_ action: Action = .fit) { self.action = action }
}

private struct TreeCanvas: NSViewRepresentable {
    let snapshot: RepositorySnapshot
    let rootName: String
    let selectedPath: String?
    let command: SceneCommand
    let onSelect: (String) -> Void

    func makeNSView(context: Context) -> RepositoryCanvas {
        let view = RepositoryCanvas()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel("3D repository tree")
        view.setAccessibilityHelp("Use Find Path to select any file or folder by name.")
        return view
    }
    func updateNSView(_ view: RepositoryCanvas, context: Context) {
        view.update(snapshot, rootName: rootName, selected: selectedPath, onSelect: onSelect)
        view.apply(command)
    }
}

struct RepositoryTreeLayout {
    typealias Point = SIMD3<Double>
    struct Plate {
        var entry: RepositoryEntry
        var center: Point
        var width: Double
        var pageHeight: Double
    }
    struct Segment { var start: Point; var end: Point }
    var plates: [Plate] = []
    var lines: [Segment] = []
    static let pageWidth = 68.0
    static let labelHeight = 20.0
    // Sixty physical lines fill one US Letter page. Keep width fixed across the tree.
    static func pageHeight(_ count: Int?) -> Double {
        guard let count else { return 0 }
        return pageWidth * 11 / 8.5 * Double(count) / 60
    }

    init(children: [String: [RepositoryEntry]], expanded: Set<String>, labelWidth: (String) -> Double) {
        // A depth-first stack avoids overflowing the call stack on long paths. Accumulating
        // vertical extents in reverse traversal puts each sibling in its own reading band.
        var preorder = [String]()
        var stack = [""]
        while let path = stack.popLast() {
            preorder.append(path)
            for entry in children[path] ?? [] where entry.kind == .folder && expanded.contains(entry.path) {
                stack.append(entry.path)
            }
        }
        var heights = [String: Double]()
        func band(_ e: RepositoryEntry) -> Double {
            if e.kind == .folder { return max(48, heights[e.path] ?? 0) }
            return 40 + Self.pageHeight(e.lineCount)
        }
        for path in preorder.reversed() {
            heights[path] = max(24, (children[path] ?? []).reduce(0) { $0 + band($1) })
        }
        var pending = [(path: "", axis: Point.zero, baseAngle: 0.0)]
        while let directory = pending.popLast() {
            let axis = directory.axis
            let items = children[directory.path] ?? []
            let extent = heights[directory.path] ?? 24
            let top = directory.path.isEmpty ? axis.y + 20 : axis.y - extent / 2
            var y = top
            lines.append(Segment(start: Point(axis.x, directory.path.isEmpty ? axis.y : top, axis.z),
                                 end: Point(axis.x, top + extent, axis.z)))
            for (i, entry) in items.enumerated() {
                let folder = entry.kind == .folder
                let height = band(entry)
                let joint = Point(axis.x, y + (folder ? height / 2 : 14), axis.z)
                let angle = directory.baseAngle + Double(i) * .pi / 7
                let direction = Point(cos(angle), 0, sin(angle))
                let width = labelWidth(entry.name) + (folder ? 16 : 0)
                let center = joint + direction * (90 + width / 2)
                plates.append(Plate(entry: entry, center: center, width: width,
                                    pageHeight: folder ? 0 : Self.pageHeight(entry.lineCount)))
                let tip = folder ? center + direction * (width / 2 + 55) : center
                lines.append(Segment(start: joint, end: tip))
                if folder {
                    if expanded.contains(entry.path) {
                        pending.append((entry.path, tip, angle + .pi / 24))
                    } else {
                        lines.append(Segment(start: tip - Point(0, 8, 0), end: tip + Point(0, 8, 0)))
                    }
                }
                y += height
            }
        }
    }
}

private final class RepositoryCanvas: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    private var rootName = ""
    private var children = [String: [RepositoryEntry]]()
    private var expanded = Set<String>()
    private var selected: String?
    private var layoutTree = RepositoryTreeLayout(children: [:], expanded: [], labelWidth: { _ in 80 })
    private var onSelect: ((String) -> Void)?
    private var latestCommand: UUID?
    private var snapshotDate: Date?
    private var sourceID: UUID?
    private var scale = 1.0
    private var yaw = 0.1
    private var pitch = 0.28
    private var pan = CGPoint.zero
    private var hits: [(CGRect, String)] = []
    private var down = CGPoint.zero
    private var lastDrag = CGPoint.zero
    private var didDrag = false
    private var pendingFit = true
    private var initialFraming = true

    private static let nameFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    private static let fileColor = NSColor(srgbRed: 0.19, green: 0.31, blue: 0.45, alpha: 1)
    private static let folderColor = NSColor(srgbRed: 0.45, green: 0.29, blue: 0.13, alpha: 1)
    private static let wireColor = NSColor(srgbRed: 0.43, green: 0.49, blue: 0.57, alpha: 0.85)
    private static let paper = NSColor(srgbRed: 0.74, green: 0.82, blue: 0.88, alpha: 1)

    func update(_ snapshot: RepositorySnapshot, rootName: String, selected: String?, onSelect: @escaping (String) -> Void) {
        self.onSelect = onSelect
        if sourceID != snapshot.sourceID || snapshotDate != snapshot.indexedAt || self.rootName != rootName {
            let switched = sourceID != snapshot.sourceID
            sourceID = snapshot.sourceID
            snapshotDate = snapshot.indexedAt
            self.rootName = rootName
            children = Dictionary(grouping: snapshot.entries, by: \.parentPath)
            for key in Array(children.keys) {
                children[key]?.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
            }
            if switched {
                expanded = snapshot.entries.count <= 120
                    ? Set(snapshot.entries.filter { $0.kind == .folder }.map(\.path)) : []
                self.selected = nil
                pendingFit = true
                initialFraming = true
            }
            rebuild()
        }
        if self.selected != selected {
            self.selected = selected
            if let selected { reveal(selected) }
            needsDisplay = true
        }
    }

    private func rebuild() {
        layoutTree = RepositoryTreeLayout(children: children, expanded: expanded) { name in
            max(54, (name as NSString).size(withAttributes: [.font: Self.nameFont]).width + 16)
        }
        hits = []
        needsDisplay = true
    }

    private func reveal(_ path: String) {
        var parent = (path as NSString).deletingLastPathComponent
        var changed = false
        while !parent.isEmpty {
            changed = expanded.insert(parent).inserted || changed
            parent = (parent as NSString).deletingLastPathComponent
        }
        if changed { rebuild() }
        if let plate = layoutTree.plates.first(where: { $0.entry.path == path }) {
            center(on: project(plate.center), scale: max(0.9, scale))
        }
    }

    func apply(_ command: SceneCommand) {
        guard latestCommand != command.id else { return }
        let initial = latestCommand == nil
        latestCommand = command.id
        if initial { return }
        switch command.action {
        case .fit: initialFraming = false; pendingFit = true; needsDisplay = true
        case .smaller: zoom(0.72, at: CGPoint(x: bounds.midX, y: bounds.midY))
        case .larger: zoom(1.4, at: CGPoint(x: bounds.midX, y: bounds.midY))
        }
    }

    private func project(_ p: SIMD3<Double>) -> CGPoint {
        let depth = p.x * sin(yaw) + p.z * cos(yaw)
        return CGPoint(x: p.x * cos(yaw) - p.z * sin(yaw), y: p.y * cos(pitch) + depth * sin(pitch))
    }
    private func screen(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x * scale + pan.x + bounds.midX, y: p.y * scale + pan.y + bounds.midY)
    }
    private func center(on p: CGPoint, scale newScale: Double) {
        scale = newScale
        pan = CGPoint(x: -p.x * scale, y: -p.y * scale)
        needsDisplay = true
    }
    private func zoom(_ amount: Double, at cursor: CGPoint) {
        let newScale = min(24, max(1e-10, scale * amount))
        let ratio = newScale / scale
        pan.x = (pan.x - cursor.x + bounds.midX) * ratio + cursor.x - bounds.midX
        pan.y = (pan.y - cursor.y + bounds.midY) * ratio + cursor.y - bounds.midY
        scale = newScale
        needsDisplay = true
    }
    private func fit() {
        var extent = CGRect(x: -60, y: -15, width: 120, height: 30)
        for plate in layoutTree.plates {
            let p = project(plate.center)
            extent = extent.union(CGRect(x: p.x - plate.width / 2, y: p.y - 10,
                                         width: plate.width, height: 22 + plate.pageHeight))
        }
        for line in layoutTree.lines {
            for p in [line.start, line.end].map(project) {
                extent = extent.union(CGRect(x: p.x, y: p.y, width: 1, height: 1))
            }
        }
        center(on: CGPoint(x: extent.midX, y: extent.midY),
               scale: min(1.6, max(1, bounds.width - 55) / extent.width, max(1, bounds.height - 85) / extent.height))
    }
    private func page(_ plate: RepositoryTreeLayout.Plate, below label: CGRect) -> CGRect {
        let w = RepositoryTreeLayout.pageWidth * scale
        return CGRect(x: label.midX - w / 2, y: label.maxY, width: w, height: max(1, plate.pageHeight * scale))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor(srgbRed: 0.075, green: 0.085, blue: 0.105, alpha: 1).setFill()
        dirtyRect.fill()
        if pendingFit && bounds.width > 5 && bounds.height > 5 {
            pendingFit = false
            fit()
            if initialFraming && scale < 0.45 {
                // Open tall repositories at their first readable rows. Fit still frames every branch.
                scale = 0.95
                pan = CGPoint(x: 0, y: 48 - bounds.midY)
            }
            initialFraming = false
        }
        let rods = NSBezierPath()
        for line in layoutTree.lines {
            rods.move(to: screen(project(line.start)))
            rods.line(to: screen(project(line.end)))
        }
        Self.wireColor.setStroke()
        rods.lineWidth = 1
        rods.stroke()

        struct Visible {
            let plate: RepositoryTreeLayout.Plate
            let label: CGRect
            let page: CGRect
            let depth: Double
        }
        var visible = [Visible]()
        for plate in layoutTree.plates {
            let p = screen(project(plate.center))
            let w = max(2, plate.width * scale), h = max(2, RepositoryTreeLayout.labelHeight * scale)
            let label = CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h)
            let sheet = page(plate, below: label)
            guard label.intersects(bounds) || sheet.intersects(bounds) else { continue }
            let point = plate.center
            let depth = (point.x * sin(yaw) + point.z * cos(yaw)) * cos(pitch) - point.y * sin(pitch)
            visible.append(Visible(plate: plate, label: label, page: sheet, depth: depth))
        }
        hits.removeAll(keepingCapacity: true)
        visible.sort { $0.depth < $1.depth }
        for item in visible {
            let e = item.plate.entry
            if e.kind != .folder {
                if e.lineCount != nil {
                    Self.paper.setFill()
                    item.page.fill()
                } else {
                    Self.wireColor.setStroke()
                    NSBezierPath.strokeLine(from: CGPoint(x: item.page.minX, y: item.page.minY + 2),
                                            to: CGPoint(x: item.page.maxX, y: item.page.minY + 2))
                }
                hits.append((item.page.insetBy(dx: -2, dy: -2), e.path))
            }
        }
        // Nameplates are annotations. A page in the foreground must not erase a folder name.
        for item in visible {
            let e = item.plate.entry
            let color = e.kind == .folder ? Self.folderColor : Self.fileColor
            color.setFill()
            item.label.fill()
            if e.path == selected {
                NSColor.systemYellow.setStroke()
                let border = NSBezierPath(rect: item.label.insetBy(dx: -1, dy: -1))
                border.lineWidth = 2
                border.stroke()
            }
            if scale >= 0.40 {
                let title = e.kind == .folder ? (expanded.contains(e.path) ? "▾ " : "▸ ") + e.name : e.name
                drawName(title, at: item.label, size: 12 * scale)
            }
            hits.append((item.label.insetBy(dx: -2, dy: -2), e.path))
        }
        let root = screen(project(.zero))
        let rootFont = min(22, max(11, 14 * scale))
        let rootWidth = (rootName as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: rootFont, weight: .medium)]).width + 16
        let rootBox = CGRect(x: root.x - rootWidth / 2, y: root.y - rootFont - 9, width: rootWidth, height: rootFont + 9)
        Self.folderColor.setFill()
        rootBox.fill()
        drawName(rootName, at: rootBox, size: rootFont)
    }

    private func drawName(_ name: String, at rect: CGRect, size: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .medium), .foregroundColor: NSColor.white
        ]
        let text = name as NSString
        let measured = text.size(withAttributes: attributes)
        text.draw(at: CGPoint(x: rect.midX - measured.width / 2, y: rect.midY - measured.height / 2), withAttributes: attributes)
    }

    private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        down = location(event)
        lastDrag = down
        didDrag = false
    }
    override func mouseDragged(with event: NSEvent) {
        let p = location(event)
        if !didDrag && hypot(p.x - down.x, p.y - down.y) < 3 { return }
        didDrag = true
        let dx = p.x - lastDrag.x, dy = p.y - lastDrag.y
        if event.modifierFlags.contains(.shift) {
            pan.x += dx
            pan.y += dy
        } else {
            // Orbit the selected plate, or the root when there is no selection.
            let pivot = layoutTree.plates.first { $0.entry.path == selected }?.center ?? .zero
            let before = project(pivot)
            yaw += dx * 0.008
            pitch = min(1.2, max(-1.2, pitch + dy * 0.006))
            let after = project(pivot)
            pan.x += (before.x - after.x) * scale
            pan.y += (before.y - after.y) * scale
        }
        lastDrag = p
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        guard !didDrag else { return }
        let p = location(event)
        guard let path = hits.last(where: { $0.0.contains(p) })?.1 else { return }
        selected = path
        onSelect?(path)
        if event.clickCount == 2, let plate = layoutTree.plates.first(where: { $0.entry.path == path }) {
            if plate.entry.kind == .folder {
                if !expanded.insert(path).inserted { expanded.remove(path) }
                rebuild()
            }
            reveal(path)
        }
        needsDisplay = true
    }
    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas {
            pan.x += event.scrollingDeltaX
            pan.y += event.scrollingDeltaY
            needsDisplay = true
        } else {
            let delta: Double = min(1, max(-1, Double(event.scrollingDeltaY) * 0.08))
            zoom(Foundation.exp(delta), at: location(event))
        }
    }
    override func magnify(with event: NSEvent) { zoom(max(0.01, 1 + event.magnification), at: location(event)) }
}
