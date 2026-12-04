import AgentVaultCore
import AppKit
import SwiftUI
import simd

/// File pages, folder labels and stems share a single orthographic camera.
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
                .help("Drag to orbit. Shift-drag or scroll the trackpad to pan. Pinch or use the mouse wheel to zoom. Double-click a folder to expand or collapse it. If names overlap after orbiting, use Space branches in this view.")
            HStack(spacing: 6) {
                Button { command = SceneCommand(.fit) } label: { Image(systemName: "viewfinder") }
                    .help("Fit repository")
                    .accessibilityLabel("Fit repository")
                Button("Space branches in this view") { command = SceneCommand(.spaceBranches) }
                    .help("Adjust branch lengths for this angle and fit the whole tree")
                    .accessibilityLabel("Space branches in this view")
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
    enum Action { case fit, spaceBranches, smaller, larger }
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

/// Camera-space Z grows toward the viewer. The origin is a pixel position in the canvas,
/// independent of its width so opening the inspector doesn't move the scene.
struct RepositoryProjection {
    let horizontal: SIMD3<Double>
    let vertical: SIMD3<Double>
    let towardViewer: SIMD3<Double>
    let scale: Double
    let origin: CGPoint

    init(yaw: Double, pitch: Double, scale: Double = 1, origin: CGPoint = .zero) {
        let sy = sin(yaw), cy = cos(yaw), sp = sin(pitch), cp = cos(pitch)
        horizontal = SIMD3(cy, 0, -sy)
        vertical = SIMD3(sy * sp, cp, cy * sp)
        towardViewer = SIMD3(sy * cp, -sp, cy * cp)
        self.scale = scale
        self.origin = origin
    }

    /// Pick a repeatable first view from a bounded sample. Score clutter in world units
    /// before fit scales the canvas; very narrow projected names are hard to read.
    static func overview(_ plates: [RepositoryTreeLayout.Plate]) -> (yaw: Double, pitch: Double) {
        let fallback = (yaw: 0.1, pitch: 0.28)
        guard !plates.isEmpty else { return fallback }
        let count = min(72, plates.count)
        let sample = (0..<count).map { plates[$0 * plates.count / count] }
        var best = fallback
        var bestCost = Double.infinity
        for step in 0..<9 {
            let yaw = fallback.yaw + Double(step) * .pi / 9
            for pitch in [0.24, 0.48, 0.72] {
                let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
                var cost = Double(count) * (1.5 * max(0, 0.72 - abs(cos(yaw))) + 0.02 * pitch)
                var boxes = [CGRect]()
                for plate in sample {
                    let fraction = abs(simd_dot(plate.direction, camera.horizontal))
                    let narrow = max(0, 0.7 - fraction)
                    cost += 3 * narrow * narrow
                    let face = camera.face(center: plate.center, right: plate.direction, width: plate.width,
                                           height: RepositoryTreeLayout.labelHeight)
                    let box = face.bounds.insetBy(dx: -3, dy: -3)
                    for other in boxes where box.intersects(other) {
                        let overlap = box.intersection(other)
                        cost += 2 * overlap.width * overlap.height / min(box.width * box.height, other.width * other.height)
                    }
                    boxes.append(box)
                }
                if cost < bestCost {
                    best = (yaw, pitch)
                    bestCost = cost
                }
            }
        }
        return best
    }

    /// Fix each page to its stem in a readable vertical plane at arrangement time.
    /// Clamp the yaw tilt to 25 degrees so even stems along the viewing axis carry legible text.
    static func readableRight(radial: SIMD3<Double>, yaw: Double) -> SIMD3<Double> {
        let across = SIMD3(cos(yaw), 0, -sin(yaw))
        let intoScene = SIMD3(sin(yaw), 0, cos(yaw))
        let side = simd_dot(radial, across) < 0 ? -1.0 : 1.0
        let tilt = simd_dot(radial, intoScene) * side * (25 * Double.pi / 180)
        return across * cos(tilt) + intoScene * sin(tilt)
    }

    func position(_ p: SIMD3<Double>) -> CGPoint {
        CGPoint(x: origin.x + scale * simd_dot(p, horizontal),
                y: origin.y + scale * simd_dot(p, vertical))
    }

    func face(center: SIMD3<Double>, right: SIMD3<Double>, width: Double, height: Double) -> RepositoryProjectedFace {
        let point = position(center)
        let transform = CGAffineTransform(a: scale * simd_dot(right, horizontal), b: scale * simd_dot(right, vertical),
                                          c: 0, d: scale * vertical.y, tx: point.x, ty: point.y)
        return RepositoryProjectedFace(rect: CGRect(x: -width / 2, y: -height / 2, width: width, height: height),
                                       transform: transform)
    }
}

struct RepositoryProjectedFace {
    let rect: CGRect
    let transform: CGAffineTransform
    var bounds: CGRect { rect.applying(transform) }

    func contains(_ point: CGPoint) -> Bool {
        // An edge-on face has zero projected area and cannot own a surface pick.
        guard abs(transform.a * transform.d) > 1e-12, bounds.contains(point) else { return false }
        return rect.contains(point.applying(transform.inverted()))
    }
}

private final class RepositoryCanvas: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private enum SurfaceKind {
        case root, fileName, folderName, page, unavailable
    }

    private struct Surface {
        let path: String?
        let title: String?
        let kind: SurfaceKind
        let center: SIMD3<Double>
        let right: SIMD3<Double>
        let width: Double
        let height: Double
    }

    private enum Drawing {
        case wire(CGPoint, CGPoint)
        case surface(Int, RepositoryProjectedFace)
    }

    private var rootName = ""
    private var children = [String: [RepositoryEntry]]()
    private var folderPaths = Set<String>()
    private var collapsed = Set<String>()
    private var selected: String?
    private var layoutTree = RepositoryTreeLayout(children: [:], expanded: [], labelWidth: { _ in 80 })
    private var surfaces = [Surface]()
    private var onSelect: ((String) -> Void)?
    private var latestCommand: UUID?
    private var snapshotDate: Date?
    private var sourceID: UUID?
    private var scale = 1.0
    private var yaw = 0.1
    private var pitch = 0.28
    private var arrangementAngle = (yaw: 0.1, pitch: 0.28)
    private var origin = CGPoint.zero
    private var hits: [(face: RepositoryProjectedFace, path: String?)] = []
    private var down = CGPoint.zero
    private var lastDrag = CGPoint.zero
    private var didDrag = false
    private var pendingFit = true

    private static let nameFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    private static let fileColor = NSColor(srgbRed: 0.24, green: 0.40, blue: 0.57, alpha: 0.83)
    private static let folderColor = NSColor(srgbRed: 0.53, green: 0.33, blue: 0.14, alpha: 0.86)
    private static let wireColor = NSColor(srgbRed: 0.43, green: 0.49, blue: 0.57, alpha: 0.70)
    private static let paper = NSColor(srgbRed: 0.74, green: 0.82, blue: 0.88, alpha: 0.64)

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
            folderPaths = Set(snapshot.entries.lazy.filter { $0.kind == .folder }.map(\.path))
            if switched {
                collapsed.removeAll()
                self.selected = nil
                pendingFit = true
            } else {
                collapsed.formIntersection(folderPaths)
            }
            if switched {
                let seed = RepositoryTreeLayout(children: children, expanded: folderPaths, seedOnly: true, labelWidth: Self.labelWidth)
                arrangementAngle = RepositoryProjection.overview(seed.plates)
                (yaw, pitch) = arrangementAngle
            }
            rebuild()
        }
        if self.selected != selected {
            self.selected = selected
            if let selected { reveal(selected) }
            needsDisplay = true
        }
    }

    private static func labelWidth(_ name: String) -> Double {
        max(54, (name as NSString).size(withAttributes: [.font: nameFont]).width + 16)
    }

    private func rebuild() {
        let rootWidth = Self.labelWidth(rootName)
        layoutTree = RepositoryTreeLayout(children: children, expanded: folderPaths.subtracting(collapsed),
                                          rootWidth: rootWidth, yaw: arrangementAngle.yaw, pitch: arrangementAngle.pitch,
                                          labelWidth: Self.labelWidth)
        let height = RepositoryTreeLayout.labelHeight
        let rootRight = SIMD3(cos(arrangementAngle.yaw), 0, -sin(arrangementAngle.yaw))
        surfaces = [Surface(path: nil, title: rootName, kind: .root, center: SIMD3(0, -height / 2, 0),
                            right: rootRight, width: rootWidth, height: height)]
        surfaces.reserveCapacity(layoutTree.plates.count * 2 + 1)
        for plate in layoutTree.plates {
            let right = RepositoryProjection.readableRight(radial: plate.direction, yaw: arrangementAngle.yaw)
            let entry = plate.entry
            let folder = entry.kind == .folder
            let title = folder ? (collapsed.contains(entry.path) ? "▸ " : "▾ ") + entry.name : entry.name
            surfaces.append(Surface(path: entry.path, title: title, kind: folder ? .folderName : .fileName,
                                    center: plate.center, right: right, width: plate.width, height: height))
            if !folder {
                let paperHeight = max(1.2, plate.pageHeight)
                surfaces.append(Surface(path: entry.path, title: nil, kind: entry.lineCount == nil ? .unavailable : .page,
                                        center: plate.center + SIMD3(0, (height + paperHeight) / 2, 0),
                                        right: right, width: RepositoryTreeLayout.pageWidth, height: paperHeight))
            }
        }
        hits.removeAll(keepingCapacity: true)
        needsDisplay = true
    }

    private func reveal(_ path: String) {
        var parent = (path as NSString).deletingLastPathComponent
        var changed = false
        while !parent.isEmpty {
            if collapsed.remove(parent) != nil { changed = true }
            parent = (parent as NSString).deletingLastPathComponent
        }
        if changed { rebuild() }
        if let plate = layoutTree.plates.first(where: { $0.entry.path == path }) {
            pendingFit = false
            let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
            center(on: camera.position(plate.center), scale: max(0.9, scale))
        }
    }

    func apply(_ command: SceneCommand) {
        guard latestCommand != command.id else { return }
        let initial = latestCommand == nil
        latestCommand = command.id
        if initial { return }
        switch command.action {
        case .fit: pendingFit = true; needsDisplay = true
        case .spaceBranches:
            arrangementAngle = (yaw, pitch)
            rebuild()
            pendingFit = true
        case .smaller: zoom(0.72, at: CGPoint(x: bounds.midX, y: bounds.midY))
        case .larger: zoom(1.4, at: CGPoint(x: bounds.midX, y: bounds.midY))
        }
    }

    private func center(on p: CGPoint, scale newScale: Double) {
        scale = newScale
        origin = CGPoint(x: bounds.midX - p.x * scale, y: bounds.midY - p.y * scale)
        needsDisplay = true
    }

    private func zoom(_ amount: Double, at cursor: CGPoint) {
        let newScale = min(24, max(1e-10, scale * amount))
        let ratio = newScale / scale
        origin.x = (origin.x - cursor.x) * ratio + cursor.x
        origin.y = (origin.y - cursor.y) * ratio + cursor.y
        scale = newScale
        needsDisplay = true
    }

    private func fit() {
        let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
        var extent = CGRect.null
        for s in surfaces {
            extent = extent.union(camera.face(center: s.center, right: s.right, width: s.width, height: s.height).bounds)
        }
        for line in layoutTree.lines {
            for p in [camera.position(line.start), camera.position(line.end)] {
                extent = extent.union(CGRect(x: p.x, y: p.y, width: 1, height: 1))
            }
        }
        guard !extent.isNull else { return }
        center(on: CGPoint(x: extent.midX, y: extent.midY),
               scale: min(1.6, max(1, bounds.width - 55) / max(1, extent.width),
                          max(1, bounds.height - 85) / max(1, extent.height)))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor(srgbRed: 0.075, green: 0.085, blue: 0.105, alpha: 1).setFill()
        dirtyRect.fill()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if pendingFit && bounds.width > 5 && bounds.height > 5 {
            pendingFit = false
            fit()
        }
        let camera = RepositoryProjection(yaw: yaw, pitch: pitch, scale: scale, origin: origin)
        var visible: [(depth: Double, drawing: Drawing)] = []
        for line in layoutTree.lines {
            let a = camera.position(line.start), b = camera.position(line.end)
            let box = CGRect(x: min(a.x, b.x) - 1, y: min(a.y, b.y) - 1,
                             width: abs(a.x - b.x) + 2, height: abs(a.y - b.y) + 2)
            if bounds.intersects(box) {
                visible.append((simd_dot((line.start + line.end) / 2, camera.towardViewer), .wire(a, b)))
            }
        }
        for (i, s) in surfaces.enumerated() {
            let face = camera.face(center: s.center, right: s.right, width: s.width, height: s.height)
            if face.bounds.intersects(bounds) {
                visible.append((simd_dot(s.center, camera.towardViewer), .surface(i, face)))
            }
        }
        // Blend transparent primitives in depth order. The same ordered faces drive picking.
        visible.sort { $0.depth < $1.depth }
        hits.removeAll(keepingCapacity: true)
        for item in visible {
            switch item.drawing {
            case let .wire(a, b):
                ctx.setStrokeColor(Self.wireColor.cgColor)
                ctx.setLineWidth(1)
                ctx.move(to: a)
                ctx.addLine(to: b)
                ctx.strokePath()
            case let .surface(i, face):
                draw(surfaces[i], face: face, in: ctx)
                hits.append((face, surfaces[i].path))
            }
        }
    }

    private func draw(_ surface: Surface, face: RepositoryProjectedFace, in ctx: CGContext) {
        // A vertical radial plane projects to a parallelogram. Its letterforms and outline
        // use the same affine map as its fill and hit area. Both sides carry readable type.
        guard abs(face.transform.a * face.transform.d) > 1e-12 else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.concatenate(face.transform)
        let fill: NSColor
        switch surface.kind {
        case .root, .folderName: fill = Self.folderColor
        case .fileName: fill = Self.fileColor
        case .page: fill = Self.paper
        case .unavailable: fill = Self.wireColor
        }
        ctx.setFillColor(fill.cgColor)
        ctx.fill(face.rect)
        if surface.path != nil, surface.path == selected {
            ctx.setStrokeColor(NSColor.systemYellow.cgColor)
            ctx.setLineWidth(1.6)
            ctx.stroke(face.rect)
        }
        if scale >= 0.35, abs(face.transform.a) >= 0.18, let title = surface.title {
            if face.transform.a < 0 { ctx.scaleBy(x: -1, y: 1) }
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.nameFont, .foregroundColor: NSColor.white]
            let text = title as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2), withAttributes: attributes)
        }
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
            origin.x += dx
            origin.y += dy
        } else {
            yaw += dx * 0.008
            pitch = min(1.2, max(-1.2, pitch + dy * 0.006))
        }
        lastDrag = p
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard !didDrag else { return }
        let p = location(event)
        guard let path = hits.last(where: { $0.face.contains(p) })?.path else { return }
        selected = path
        onSelect?(path)
        if event.clickCount == 2, let plate = layoutTree.plates.first(where: { $0.entry.path == path }) {
            if plate.entry.kind == .folder {
                if collapsed.contains(path) { collapsed.remove(path) } else { collapsed.insert(path) }
                rebuild()
            }
            reveal(path)
        }
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas {
            origin.x += event.scrollingDeltaX
            origin.y += event.scrollingDeltaY
            needsDisplay = true
        } else {
            let delta: Double = min(1, max(-1, Double(event.scrollingDeltaY) * 0.08))
            zoom(Foundation.exp(delta), at: location(event))
        }
    }
    override func magnify(with event: NSEvent) { zoom(max(0.01, 1 + event.magnification), at: location(event)) }
}
