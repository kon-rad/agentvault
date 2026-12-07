import AgentVaultCore
import AppKit
import SceneKit
import SwiftUI

/// The repository as a memory palace: one room per folder along the x-axis, files hanging
/// inside as rectangles sized by line count. Orbit, pan and zoom use the standard trackpad
/// gestures; the control panel can switch the rectangles from filenames to real source text.
struct RepositoryPalaceView: View {
    let snapshot: RepositorySnapshot
    let source: RepositorySource
    let rootName: String
    let selectedPath: String?
    @Binding var spacing: Double
    let showCode: Bool
    let selectedCode: String?
    let onSelect: (String) -> Void

    @State private var fitToken = 0

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            PalaceCanvas(snapshot: snapshot, source: source, rootName: rootName, selectedPath: selectedPath,
                         spacing: spacing, showCode: showCode, selectedCode: selectedCode, fitToken: fitToken, onSelect: onSelect)
                .help("Drag to orbit. Two-finger scroll or shift-drag to pan. Pinch or use the mouse wheel to zoom. Click a rectangle to inspect the file.")
            HStack(spacing: 10) {
                Button { fitToken += 1 } label: { Image(systemName: "viewfinder") }
                    .help("Fit the palace")
                    .accessibilityLabel("Fit the palace")
                SpacingSlider(spacing: $spacing)
            }
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(10)
        }
    }
}

/// Stretches the distance between folders in either visualization.
struct SpacingSlider: View {
    @Binding var spacing: Double
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.left.and.right").foregroundStyle(.secondary)
            Slider(value: $spacing, in: 0.5...4)
                .frame(width: 130)
                .accessibilityLabel("Folder spacing")
            Text(String(format: "%.1f×", spacing)).monospacedDigit().font(.caption).frame(width: 34, alignment: .leading)
        }
        .help("Space between folders")
    }
}

private struct PalaceCanvas: NSViewRepresentable {
    let snapshot: RepositorySnapshot
    let source: RepositorySource
    let rootName: String
    let selectedPath: String?
    let spacing: Double
    let showCode: Bool
    let selectedCode: String?
    let fitToken: Int
    let onSelect: (String) -> Void

    func makeCoordinator() -> PalaceCoordinator { PalaceCoordinator() }

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView()
        context.coordinator.attach(view)
        view.setAccessibilityLabel("3D memory palace of the repository")
        view.setAccessibilityHelp("Use Find Path to select any file or folder by name.")
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        context.coordinator.configure(snapshot: snapshot, source: source, rootName: rootName, selected: selectedPath,
                                      spacing: spacing, showCode: showCode, selectedCode: selectedCode, fitToken: fitToken, onSelect: onSelect)
    }

    static func dismantleNSView(_ view: SCNView, coordinator: PalaceCoordinator) { coordinator.detach() }
}

@MainActor
final class PalaceCoordinator: NSObject {
    private enum Face { case plain, named, code }
    private final class PanelState {
        let panel: RepositoryPalaceLayout.Panel
        let node: SCNNode
        let front: SCNMaterial, back: SCNMaterial
        var face = Face.plain
        init(panel: RepositoryPalaceLayout.Panel, node: SCNNode, front: SCNMaterial, back: SCNMaterial) {
            self.panel = panel; self.node = node; self.front = front; self.back = back
        }
    }
    private enum CodeState { case loading, ready(String), failed }

    private static let nameRange = 90.0 * RepositoryPageMetrics.width / 5.0
    private static let codeRange = 55.0 * RepositoryPageMetrics.width / 5.0
    private static let pixelsPerUnit = 640.0 / RepositoryPageMetrics.width

    private weak var view: SCNView?
    private let scene = SCNScene()
    private let content = SCNNode()
    private let cameraNode = SCNNode()
    private let highlight = SCNNode()
    private var panels = [String: PanelState]()
    private var rooms = [String: (center: SIMD3<Double>, size: SIMD3<Double>)]()
    private var labels = [SCNNode]()
    private var clickedPath: String?
    private var code = [String: CodeState]()
    private var timer: Timer?
    private var source: RepositorySource?
    private var snapshot: RepositorySnapshot?
    private var rootName = ""
    private var spacing = 1.0
    private var showCode = false
    private var selected: String?
    private var selectedCode: String?
    private var fitToken = 0
    private var bounds: (min: SIMD3<Double>, max: SIMD3<Double>) = (.zero, .zero)
    private var onSelect: ((String) -> Void)?

    func attach(_ view: SCNView) {
        self.view = view
        view.scene = scene
        view.backgroundColor = NSColor(srgbRed: 0.04, green: 0.05, blue: 0.075, alpha: 1)
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        view.antialiasingMode = .multisampling4X
        view.isJitteringEnabled = false
        let camera = SCNCamera()
        camera.zNear = 0.5
        camera.zFar = 20_000
        camera.fieldOfView = 55
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)
        scene.rootNode.addChildNode(content)
        view.pointOfView = cameraNode
        let plane = SCNPlane(width: 1, height: 1)
        let material = SCNMaterial()
        material.diffuse.contents = NSColor.systemYellow
        material.lightingModel = .constant
        material.isDoubleSided = true
        plane.materials = [material]
        highlight.geometry = plane
        highlight.isHidden = true
        let click = NSClickGestureRecognizer(target: self, action: #selector(clicked(_:)))
        view.addGestureRecognizer(click)
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func detach() { timer?.invalidate(); timer = nil }

    func configure(snapshot: RepositorySnapshot, source: RepositorySource, rootName: String, selected: String?,
                   spacing: Double, showCode: Bool, selectedCode: String?, fitToken: Int, onSelect: @escaping (String) -> Void) {
        self.onSelect = onSelect
        self.source = source
        let switched = self.snapshot?.sourceID != snapshot.sourceID
        let newSnapshot = switched || self.snapshot?.indexedAt != snapshot.indexedAt || self.snapshot?.revision != snapshot.revision
        if newSnapshot { code.removeAll() }
        let modeChanged = self.showCode != showCode
        self.showCode = showCode
        if newSnapshot || self.rootName != rootName || self.spacing != spacing || modeChanged {
            self.snapshot = snapshot
            self.rootName = rootName
            self.spacing = spacing
            rebuild()
            if switched || !didFit { fit(preferPageSize: true) }
        }

        if self.fitToken != fitToken { self.fitToken = fitToken; fit() }
        if self.selected != selected {
            self.selected = selected
            updateHighlight()
            // A selection that did not come from a click here (Find Path) flies the camera to it.
            if let selected, selected != clickedPath { focus(selected) }
            clickedPath = nil
        }
        if self.selectedCode != selectedCode || newSnapshot || modeChanged {
            self.selectedCode = selectedCode
            if showCode, let selected, let selectedCode, let state = panels[selected] { apply(code: selectedCode, to: state) }
        }
    }

    private var didFit = false

    // MARK: Scene construction

    private func rebuild() {
        guard let snapshot else { return }
        for node in content.childNodes { node.removeFromParentNode() }
        panels.removeAll(keepingCapacity: true)
        rooms.removeAll(keepingCapacity: true)
        labels.removeAll(keepingCapacity: true)
        highlight.removeFromParentNode()
        let layout = RepositoryPalaceLayout(children: Dictionary(grouping: snapshot.entries, by: \.parentPath),
                                            rootName: rootName, spacing: spacing, readablePages: showCode)
        bounds = layout.bounds

        var floorEdges = [(SCNVector3, SCNVector3)]()
        for room in layout.rooms {
            let c = room.center, s = room.size
            rooms[room.path] = (c, s)
            let node = SCNNode()
            node.name = "room:" + room.path
            node.position = vector(c)
            let floor = SCNPlane(width: s.x, height: s.z)
            floor.materials = [Self.material(NSColor(srgbRed: 0.25, green: 0.4, blue: 0.62, alpha: 0.22))]
            let floorNode = SCNNode(geometry: floor)
            floorNode.name = node.name
            floorNode.eulerAngles.x = -.pi / 2
            node.addChildNode(floorNode)
            content.addChildNode(node)
            let hx = s.x / 2, hz = s.z / 2, h = s.y
            let corners = [(-hx, -hz), (hx, -hz), (hx, hz), (-hx, hz)]
            for i in 0..<4 {
                let a = corners[i], b = corners[(i + 1) % 4]
                for y in [0.0, h] {
                    floorEdges.append((vector(c + .init(a.0, y, a.1)), vector(c + .init(b.0, y, b.1))))
                }
                floorEdges.append((vector(c + .init(a.0, 0, a.1)), vector(c + .init(a.0, h, a.1))))
            }
            let title = room.fileCount == 0 ? room.name : "\(room.name) · \(room.fileCount)"
            let label = labelNode(title, name: node.name!, height: 2.6,
                                  fill: NSColor(srgbRed: 0.53, green: 0.33, blue: 0.14, alpha: 0.9))
            label.position = vector(c + .init(0, s.y + 3, 0))
            content.addChildNode(label)
            labels.append(label)
        }
        if let edges = Self.lines(floorEdges, color: NSColor(srgbRed: 0.45, green: 0.6, blue: 0.85, alpha: 0.75)) {
            content.addChildNode(SCNNode(geometry: edges))
        }
        let link = layout.links.map { (vector($0.start), vector($0.end)) }
        if let geometry = Self.lines(link, color: NSColor(srgbRed: 0.95, green: 0.65, blue: 0.3, alpha: 0.95)) {
            content.addChildNode(SCNNode(geometry: geometry))
        }

        for panel in layout.panels {
            let group = SCNNode()
            group.name = "file:" + panel.entry.path
            group.position = vector(panel.center)
            let frontMaterial = Self.material(Self.plainColor), backMaterial = Self.material(Self.plainColor)
            let frontGeometry = SCNPlane(width: panel.width, height: panel.height)
            frontGeometry.materials = [frontMaterial]
            let front = SCNNode(geometry: frontGeometry)
            front.position.z = 0.03
            let backGeometry = SCNPlane(width: panel.width, height: panel.height)
            backGeometry.materials = [backMaterial]
            let back = SCNNode(geometry: backGeometry)
            back.position.z = -0.03
            back.eulerAngles.y = .pi
            group.addChildNode(front)
            group.addChildNode(back)
            content.addChildNode(group)
            panels[panel.entry.path] = PanelState(panel: panel, node: group, front: frontMaterial, back: backMaterial)
        }
        updateHighlight()
    }

    private func fit(preferPageSize: Bool = false) {
        guard let view, bounds.max != bounds.min else { return }
        didFit = true
        let low = bounds.min, high = bounds.max
        var center = (low + high) / 2
        let span = max(high.x - low.x, high.z - low.z, high.y - low.y)
        // Look down the length of the tree from above and slightly in front.
        var distance = span * 0.75 + 30
        if preferPageSize, distance > RepositoryPageMetrics.width * 5, let root = rooms[""] {
            distance = RepositoryPageMetrics.width * 5
            center = root.center + SIMD3(0, root.size.y / 2, 0)
        }
        cameraNode.position = vector(center + .init(-distance * 0.15, distance * 0.95, distance * 0.7))
        cameraNode.look(at: vector(center))
        view.pointOfView = cameraNode
        view.defaultCameraController.target = vector(center)
        view.defaultCameraController.clearRoll()
    }

    /// Fly in front of a file or room, close enough to read it.
    func focus(_ path: String) {
        guard let view else { return }
        let target: SIMD3<Double>, reach: Double
        if let state = panels[path] {
            let p = state.node.worldPosition
            target = SIMD3(Double(p.x), Double(p.y), Double(p.z))
            reach = max(14, state.panel.height * 1.6)
        } else if let room = rooms[path] {
            target = room.center + SIMD3(0, room.size.y / 2, 0)
            reach = max(room.size.x, room.size.z) * 1.1 + 12
        } else { return }
        cameraNode.position = vector(target + SIMD3(-reach * 0.1, reach * 0.55, reach))
        cameraNode.look(at: vector(target))
        view.pointOfView = cameraNode
        view.defaultCameraController.target = vector(target)
        view.defaultCameraController.clearRoll()
    }

    private func updateHighlight() {
        highlight.removeFromParentNode()
        guard let selected, let state = panels[selected] else { return }
        if let plane = highlight.geometry as? SCNPlane {
            plane.width = state.panel.width + 0.5
            plane.height = state.panel.height + 0.5
        }
        highlight.isHidden = false
        state.node.addChildNode(highlight)
    }

    // MARK: Picking

    @objc private func clicked(_ gesture: NSClickGestureRecognizer) {
        guard let view else { return }
        let hits = view.hitTest(gesture.location(in: view), options: [.searchMode: SCNHitTestSearchMode.all.rawValue])
        for hit in hits {
            var node: SCNNode? = hit.node
            while let current = node {
                if let name = current.name, let colon = name.firstIndex(of: ":") {
                    let path = String(name[name.index(after: colon)...])
                    if !path.isEmpty { clickedPath = path; onSelect?(path); return }
                    break
                }
                node = current.parent
            }
        }
    }

    // MARK: Level of detail and code loading

    private func tick() {
        guard let view, let eye = view.pointOfView?.worldPosition, let snapshot else { return }
        // Keep room names legible from far away without growing them when close.
        for label in labels {
            let p = label.worldPosition
            let d = Double(hypot(hypot(p.x - eye.x, p.y - eye.y), p.z - eye.z))
            let scale = min(14, max(1, d / (45 * RepositoryPageMetrics.width / 5)))
            label.scale = SCNVector3(scale, scale, 1)
        }
        var wantCode = [(distance: Double, state: PanelState)]()
        for state in panels.values {
            let p = state.node.worldPosition
            let d = Double(hypot(hypot(p.x - eye.x, p.y - eye.y), p.z - eye.z))
            if d > Self.nameRange { continue }
            if showCode, d < Self.codeRange, state.panel.entry.kind == .file {
                if state.panel.entry.path == selected, let selectedCode {
                    if state.face != .code { apply(code: selectedCode, to: state) }
                    continue
                }
                if case .ready(let text)? = code[state.panel.entry.path] {
                    if state.face != .code { apply(code: text, to: state) }
                    continue
                }
                if code[state.panel.entry.path] == nil { wantCode.append((d, state)) }
                if state.face == .plain { applyName(to: state) }
            } else if state.face == .plain {
                applyName(to: state)
            }
        }
        guard showCode, let source else { return }
        let running = code.values.filter { if case .loading = $0 { return true } else { return false } }.count
        for (_, state) in wantCode.sorted(by: { $0.distance < $1.distance }).prefix(max(0, 4 - running)) {
            load(state.panel.entry, source: source, snapshot: snapshot)
        }
    }

    private func load(_ entry: RepositoryEntry, source: RepositorySource, snapshot: RepositorySnapshot) {
        code[entry.path] = .loading
        let date = snapshot.indexedAt, sourceID = snapshot.sourceID, revision = snapshot.revision
        Task { [weak self] in
            let text: String?
            do {
                if source.kind == .local {
                    text = try await Task.detached(priority: .utility) { try RepositoryIndex.previewLocal(entry, in: source).text }.value
                } else {
                    text = try await GitHubRepository.preview(source, snapshot: snapshot, entry: entry).text
                }
            } catch { text = nil }
            guard let self, self.snapshot?.indexedAt == date, self.snapshot?.sourceID == sourceID,
                  self.snapshot?.revision == revision else { return }
            self.code[entry.path] = text.map { .ready($0) } ?? .failed
            if let text, self.showCode, let state = self.panels[entry.path] {
                self.apply(code: entry.path == self.selected ? (self.selectedCode ?? text) : text, to: state)
            }
        }
    }

    private func apply(code text: String, to state: PanelState) {
        state.face = .code
        let panel = state.panel
        let image = Self.image(width: panel.width, height: panel.height) { rect in
            NSColor(srgbRed: 0.04, green: 0.06, blue: 0.1, alpha: 0.82).setFill()
            rect.fill()
            let header: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold),
                                                         .foregroundColor: NSColor(srgbRed: 0.6, green: 0.8, blue: 1, alpha: 1)]
            let body: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 10.2, weight: .regular),
                                                       .foregroundColor: NSColor(white: 0.92, alpha: 1)]
            (state.panel.entry.name as NSString).draw(at: CGPoint(x: 5, y: 3), withAttributes: header)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byCharWrapping
            paragraph.defaultTabInterval = 49
            var attributes = body
            attributes[.paragraphStyle] = paragraph
            let pages = RepositoryCodePages(text).pages
            let visible = (pages.count > 1 ? "[Select file to read all pages]\n" : "") + pages[0]
            (visible as NSString).draw(in: rect.insetBy(dx: 5, dy: 20), withAttributes: attributes)
        }
        state.front.diffuse.contents = image
        state.back.diffuse.contents = image
    }

    private func applyName(to state: PanelState) {
        state.face = .named
        let panel = state.panel
        let lines = panel.entry.lineCount.map { "\($0.formatted()) \($0 == 1 ? "line" : "lines")" } ?? "size unknown"
        let image = Self.image(width: panel.width, height: panel.height) { rect in
            Self.plainColor.setFill()
            rect.fill()
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingMiddle
            let title: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                        .foregroundColor: NSColor.white, .paragraphStyle: paragraph]
            let sub: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11),
                                                      .foregroundColor: NSColor(white: 0.85, alpha: 1), .paragraphStyle: paragraph]
            (panel.entry.name as NSString).draw(in: CGRect(x: 4, y: 3, width: rect.width - 8, height: 18), withAttributes: title)
            if rect.height > 40 { (lines as NSString).draw(in: CGRect(x: 4, y: 22, width: rect.width - 8, height: 16), withAttributes: sub) }
        }
        state.front.diffuse.contents = image
        state.back.diffuse.contents = image
    }

    // MARK: Helpers

    private static let plainColor = NSColor(srgbRed: 0.24, green: 0.40, blue: 0.57, alpha: 0.72)

    private func vector(_ p: SIMD3<Double>) -> SCNVector3 { SCNVector3(p.x, p.y, p.z) }

    private static func material(_ color: NSColor) -> SCNMaterial {
        let material = SCNMaterial()
        material.diffuse.contents = color
        material.diffuse.mipFilter = .linear
        material.lightingModel = .constant
        material.isDoubleSided = false
        material.writesToDepthBuffer = color.alphaComponent > 0.95
        return material
    }

    /// Each unit is a fixed number of pixels so text keeps a consistent size across panels.
    private static func image(width: Double, height: Double, draw: (CGRect) -> Void) -> CGImage? {
        render(size: CGSize(width: max(8, (width * pixelsPerUnit).rounded()), height: max(8, (height * pixelsPerUnit).rounded())), draw: draw)
    }

    /// Draw with AppKit text in a top-left-origin bitmap.
    private static func render(size: CGSize, draw: (CGRect) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        draw(CGRect(origin: .zero, size: size))
        NSGraphicsContext.current = previous
        return context.makeImage()
    }

    private func labelNode(_ text: String, name: String, height: Double, fill: NSColor) -> SCNNode {
        let font = NSFont.systemFont(ofSize: 28, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let measured = (text as NSString).size(withAttributes: attributes)
        let size = CGSize(width: (min(900, measured.width + 40)).rounded(.up), height: 48)
        let image = Self.render(size: size) { rect in
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
            (text as NSString).draw(in: CGRect(x: 20, y: (rect.height - measured.height) / 2, width: rect.width - 40, height: measured.height),
                                    withAttributes: attributes)
        }
        let plane = SCNPlane(width: height * size.width / size.height, height: height)
        let material = SCNMaterial()
        material.diffuse.contents = image
        material.diffuse.mipFilter = .linear
        material.lightingModel = .constant
        material.isDoubleSided = true
        plane.materials = [material]
        let node = SCNNode(geometry: plane)
        node.name = name
        let billboard = SCNBillboardConstraint()
        billboard.freeAxes = .Y
        node.constraints = [billboard]
        return node
    }

    private static func lines(_ segments: [(SCNVector3, SCNVector3)], color: NSColor) -> SCNGeometry? {
        guard !segments.isEmpty else { return nil }
        var vertices = [SCNVector3]()
        vertices.reserveCapacity(segments.count * 2)
        for (a, b) in segments { vertices.append(a); vertices.append(b) }
        let indices = (0..<Int32(vertices.count)).map { $0 }
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)],
                                   elements: [SCNGeometryElement(indices: indices, primitiveType: .line)])
        let material = SCNMaterial()
        material.diffuse.contents = color
        material.lightingModel = .constant
        geometry.materials = [material]
        return geometry
    }
}
