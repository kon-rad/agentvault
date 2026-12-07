import AgentVaultCore
import AppKit
import SwiftUI
import simd

/// File pages, folder labels and stems share a single orthographic camera.
struct RepositorySceneView: View {
    let snapshot: RepositorySnapshot
    let rootName: String
    let selectedPath: String?
    @Binding var spacing: Double
    let showCode: Bool
    let selectedCode: String?
    let previews: [String: String]
    let onSelect: (String) -> Void

    @State private var command = SceneCommand()

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            TreeCanvas(snapshot: snapshot, rootName: rootName, selectedPath: selectedPath,
                       spacing: spacing, showCode: showCode, selectedCode: selectedCode, previews: previews, command: command, onSelect: onSelect)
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
                SpacingSlider(spacing: $spacing)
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
    let spacing: Double
    let showCode: Bool
    let selectedCode: String?
    let previews: [String: String]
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
        view.update(snapshot, rootName: rootName, selected: selectedPath, spacing: spacing, showCode: showCode, selectedCode: selectedCode, previews: previews, onSelect: onSelect)
        view.apply(command)
    }
}

private final class RepositoryCanvas: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private enum Drawing {
        case wire(CGPoint, CGPoint)
        case surface(Int, RepositoryProjectedFace)
    }

    private var rootName = ""
    private var children = [String: [RepositoryEntry]]()
    private var folderPaths = Set<String>()
    private var collapsed = Set<String>()
    private var selected: String?
    private var showCode = false
    private var selectedCode: String?
    private var previews: [String: String] = [:]
    private var layoutTree = RepositoryTreeLayout(children: [:], expanded: [], labelWidth: { _ in 80 })
    private var surfaces = [RepositorySurface]()
    private var onSelect: ((String) -> Void)?
    private var latestCommand: UUID?
    private var snapshotDate: Date?
    private var sourceID: UUID?
    private var scale = 1.0
    private var spacing = 1.0
    private var yaw = 0.1
    private var pitch = 0.28
    private var arrangementAngle = (yaw: 0.1, pitch: 0.28)
    private var origin = CGPoint.zero
    private var hits: [(face: RepositoryProjectedFace, path: String?)] = []
    private var down = CGPoint.zero
    private var lastDrag = CGPoint.zero
    private var didDrag = false
    private var pendingFit = true
    private var initialPageScale = true
    private var focusPath: String?
    private var lastFocusSize: CGSize?

    private static let nameFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    private static let fileColor = NSColor(srgbRed: 0.24, green: 0.40, blue: 0.57, alpha: 0.83)
    private static let folderColor = NSColor(srgbRed: 0.53, green: 0.33, blue: 0.14, alpha: 0.86)
    private static let wireColor = NSColor(srgbRed: 0.43, green: 0.49, blue: 0.57, alpha: 0.70)
    private static let paper = NSColor(srgbRed: 0.74, green: 0.82, blue: 0.88, alpha: 0.64)

    func update(_ snapshot: RepositorySnapshot, rootName: String, selected: String?, spacing: Double, showCode: Bool, selectedCode: String?, previews: [String: String], onSelect: @escaping (String) -> Void) {
        self.onSelect = onSelect
        if self.previews != previews { self.previews = previews; needsDisplay = true }
        let modeChanged = self.showCode != showCode
        if modeChanged || self.selectedCode != selectedCode {
            self.showCode = showCode
            self.selectedCode = selectedCode
            needsDisplay = true
        }
        if modeChanged && sourceID == snapshot.sourceID { rebuild() }
        let spacingChanged = self.spacing != spacing
        self.spacing = spacing
        if spacingChanged && sourceID == snapshot.sourceID && snapshotDate == snapshot.indexedAt && self.rootName == rootName {
            rebuild()
            pendingFit = true
        }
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
                initialPageScale = true
                collapsed.removeAll()
                self.selected = nil
                focusPath = nil
                pendingFit = true
            } else {
                collapsed.formIntersection(folderPaths)
            }
            if switched {
                let seed = RepositoryTreeLayout(children: children, expanded: folderPaths, seedOnly: true)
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

    private func rebuild() {
        let rootWidth = RepositoryTreeLayout.labelWidth(rootName)
        layoutTree = RepositoryTreeLayout(children: children, expanded: folderPaths.subtracting(collapsed),
                                          rootWidth: rootWidth, yaw: arrangementAngle.yaw, pitch: arrangementAngle.pitch, spacing: spacing, readablePages: showCode)
        surfaces = layoutTree.surfaces(rootName: rootName, rootWidth: rootWidth, collapsed: collapsed,
                                       yaw: arrangementAngle.yaw, pitch: arrangementAngle.pitch)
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
        focusPath = path
        lastFocusSize = nil
        pendingFit = false
        needsDisplay = true
    }

    func apply(_ command: SceneCommand) {
        guard latestCommand != command.id else { return }
        let initial = latestCommand == nil
        latestCommand = command.id
        if initial { return }
        focusPath = nil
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
        focusPath = nil
        let newScale = min(24, max(1e-10, scale * amount))
        let ratio = newScale / scale
        origin.x = (origin.x - cursor.x) * ratio + cursor.x
        origin.y = (origin.y - cursor.y) * ratio + cursor.y
        scale = newScale
        needsDisplay = true
    }

    private func fit(path: String? = nil) {
        let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
        var extent = CGRect.null
        for s in surfaces where path == nil || s.path == path {
            extent = extent.union(s.geometry.projected(by: camera).bounds)
        }
        if path == nil {
            for line in layoutTree.lines {
                for p in [camera.position(line.start), camera.position(line.end)] {
                    extent = extent.union(CGRect(x: p.x, y: p.y, width: 1, height: 1))
                }
            }
        }
        guard !extent.isNull else { return }
        center(on: CGPoint(x: extent.midX, y: extent.midY),
               scale: min(path == nil ? 1.6 : max(1.25, scale), max(1, bounds.width - 55) / max(1, extent.width),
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
            if initialPageScale, let plate = layoutTree.plates.first(where: { $0.entry.kind != .folder }) {
                let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
                center(on: camera.position(plate.center), scale: max(scale, 200.0 / RepositoryPageMetrics.width))
            }
            initialPageScale = false
        } else if let focusPath, bounds.size != lastFocusSize, bounds.width > 5, bounds.height > 5 {
            // SwiftUI may finish laying out the inspector after processing Find Path. Frame
            // the complete label and page against the actual remaining canvas bounds.
            lastFocusSize = bounds.size
            fit(path: focusPath)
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
            let face = s.geometry.projected(by: camera)
            if face.bounds.intersects(bounds) {
                visible.append((simd_dot(s.geometry.center, camera.towardViewer), .surface(i, face)))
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

    private func draw(_ surface: RepositorySurface, face: RepositoryProjectedFace, in ctx: CGContext) {
        // A vertical radial plane projects to a parallelogram. Its letterforms and outline
        // use the same affine map as its fill and hit area. Both sides carry readable type.
        guard abs(face.determinant) > 1e-12 else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.concatenate(face.transform)
        let panelCode = surface.path.flatMap { path -> String? in
            guard showCode else { return nil }
            if path == selected, let selectedCode { return selectedCode }
            return previews[path]
        }
        let fill: NSColor
        switch surface.kind {
        case .root, .folderName: fill = Self.folderColor
        case .fileName: fill = Self.fileColor
        case .page:
            fill = panelCode != nil
                ? NSColor(srgbRed: 0.04, green: 0.06, blue: 0.1, alpha: 0.86) : Self.paper
        case .unavailable:
            fill = panelCode != nil ? NSColor(srgbRed: 0.04, green: 0.06, blue: 0.1, alpha: 0.86) : Self.wireColor
        }
        ctx.setFillColor(fill.cgColor)
        ctx.fill(face.rect)
        if (surface.kind == .page || surface.kind == .unavailable), let panelCode {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byCharWrapping
            paragraph.defaultTabInterval = 5.0
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 1.0, weight: .regular),
                .foregroundColor: NSColor.white,
                .paragraphStyle: paragraph
            ]
            ctx.saveGState()
            ctx.clip(to: face.rect)
            (panelCode as NSString).draw(in: face.rect.insetBy(dx: 0.5, dy: 0.5), withAttributes: attributes)
            ctx.restoreGState()
        }
        if surface.path != nil, surface.path == selected {
            ctx.setStrokeColor(NSColor.systemYellow.cgColor)
            ctx.setLineWidth(1.6)
            ctx.stroke(face.rect)
        }
        let showTitle = scale >= 0.35 || (surface.path != nil && selected == surface.path)
        if showTitle, abs(face.determinant) > 0.08 * scale * scale, let title = surface.title {
            let lettering = face.letteringScale
            ctx.scaleBy(x: lettering.width, y: lettering.height)
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.nameFont, .foregroundColor: NSColor.white]
            let text = title as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2), withAttributes: attributes)
        }
    }

    private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        focusPath = nil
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
        focusPath = nil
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
