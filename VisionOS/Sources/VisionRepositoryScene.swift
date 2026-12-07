import AgentVaultCore
import AgentVaultTimeline
import ARKit
import QuartzCore
import RealityKit
import SwiftUI
import UIKit

/// A windowed RealityKit scene. Direct children are paged for very broad folders;
/// nested branches expand automatically while their complete sibling groups fit.
struct VisionRepositoryScene: View {
    @ObservedObject var scene: RepositoryRealityModel
    let snapshot: RepositorySnapshot
    let rootName: String
    let selectedPath: String?
    let inRoom: Bool
    let isManipulating: Bool
    let visualization: String
    let spacing: Double
    let showCode: Bool
    let client: VaultRemoteClient
    @Binding var scope: String
    @Binding var page: Int
    @Binding var codePage: Int
    @Binding var codePageCount: Int
    @Binding var codeError: String?
    let onSelect: (String) -> Void

    @State private var picked: String?
    @State private var dragStart: SIMD2<Float>?
    @State private var coordinator: RepositoryPreviewCoordinator?
    @State private var previews: [String: String] = [:]
    @State private var previewIdentity: PreviewRequest?
    @State private var previewRevision = 0
    @State private var fullCodePages: [String] = []
    @State private var fullCodeIdentity: FullCodeRequest?
    @PhysicalMetric(from: .meters) private var pointsPerMeter: CGFloat = 1

    private struct Request: Hashable {
        let source: UUID
        let date: Date
        let revision: String?
        let title: String
        let scope: String
        let page: Int
        let visualization: String
        let spacing: Double
        let previewRevision: Int
        let isManipulating: Bool
        let codePage: Int
    }

    private struct PreviewRequest: Hashable {
        let source: UUID
        let date: Date
        let revision: String?
        let mode: String
        let enabled: Bool
        let scope: String
        let page: Int
        let selected: String?
        let nearby: [String]
    }

    private struct FullCodeRequest: Hashable {
        let source: UUID
        let date: Date
        let revision: String?
        let path: String?
        let enabled: Bool
    }

    private var previewRequest: PreviewRequest {
        PreviewRequest(source: snapshot.sourceID, date: snapshot.indexedAt,
                       revision: snapshot.revision, mode: visualization, enabled: showCode,
                       scope: scope, page: page, selected: selectedPath,
                       nearby: inRoom ? scene.nearbyFilePaths : [])
    }

    var body: some View {
        VStack(spacing: 4) {
            if !scope.isEmpty {
                HStack {
                    Button("Up", systemImage: "arrow.up") {
                        scope = RepositoryDirectoryPage.parent(of: scope)
                        page = 0
                    }
                    Text(scope).font(.caption).lineLimit(1).truncationMode(.head)
                    Spacer()
                }
            }
            if inRoom {
                ContentUnavailableView("Repository open in your room", systemImage: "visionpro")
            } else {
                GeometryReader { geometry in
                    RealityView { content in
                        content.add(scene.placement)
                    } update: { _ in
                        scene.setViewport(SIMD2(Float(geometry.size.width / pointsPerMeter),
                                                Float(geometry.size.height / pointsPerMeter)))
                    }
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().targetedToAnyEntity().onEnded { tap in
                        guard !scene.loading else { return }
                        let point = tap.convert(tap.location3D, from: .local, to: scene.tree)
                        if let path = scene.pick(point) {
                            picked = path
                            scene.highlight(path)
                            onSelect(path)
                        }
                    })
                    .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { drag in
                        let start = dragStart ?? scene.angles
                        dragStart = start
                        scene.orbit(start + SIMD2(Float(drag.translation.width) * 0.008,
                                                  Float(drag.translation.height) * 0.008))
                    }.onEnded { _ in dragStart = nil })
                    .overlay {
                        if scene.loading { ProgressView("Building repository tree…") }
                        else if let message = scene.error { Text(message).font(.caption).padding().glassBackgroundEffect() }
                    }
                }
            }
            HStack {
                Button("Fit", systemImage: "viewfinder") { scene.fit() }
                Button { scene.zoom(by: 0.7) } label: { Image(systemName: "minus.magnifyingglass") }
                    .accessibilityLabel("Zoom out")
                Button { scene.zoom(by: 1.4) } label: { Image(systemName: "plus.magnifyingglass") }
                    .accessibilityLabel("Zoom in")
                if showCode && codePageCount > 1 {
                    Button { codePage = max(0, codePage - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(codePage == 0).accessibilityLabel("Previous code page")
                    Text("Code \(codePage + 1) / \(codePageCount)").font(.caption.monospacedDigit())
                    Button { codePage = min(codePageCount - 1, codePage + 1) } label: { Image(systemName: "chevron.right") }
                        .disabled(codePage >= codePageCount - 1).accessibilityLabel("Next code page")
                }
                if let path = selectedPath, scene.isFolder(path), path != scope {
                    Button("Open folder") { scope = path; page = 0 }
                }
                if scene.pages > 1 {
                    Button { page = max(0, page - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(page == 0).accessibilityLabel("Previous entries")
                    Text("\(min(page + 1, scene.pages)) / \(scene.pages)").font(.caption.monospacedDigit())
                    Button { page = min(scene.pages - 1, page + 1) } label: { Image(systemName: "chevron.right") }
                        .disabled(page >= scene.pages - 1).accessibilityLabel("Next entries")
                }
            }
            .controlSize(.small)
            if scene.visibleCount < snapshot.entries.count && !scene.loading {
                Text("\(scene.visibleCount.formatted()) of \(snapshot.entries.count.formatted()) entries · Open a folder or find a path to explore further")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if showCode && scene.visibleFilePaths.count > 16 {
                Text("Code previews are limited to 16 files in this view, including the selected file.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if showCode, let codeError { Text(codeError).font(.caption2).foregroundStyle(.secondary) }
        }
        .task(id: Request(source: snapshot.sourceID, date: snapshot.indexedAt, revision: snapshot.revision, title: rootName, scope: scope, page: page, visualization: visualization, spacing: spacing, previewRevision: previewRevision, isManipulating: isManipulating, codePage: codePage)) {
            guard !isManipulating else { return }
            var visibleCode = previewIdentity == previewRequest ? previews : [:]
            let identity = FullCodeRequest(source: snapshot.sourceID, date: snapshot.indexedAt, revision: snapshot.revision, path: selectedPath, enabled: showCode)
            if fullCodeIdentity == identity, let path = selectedPath, fullCodePages.indices.contains(codePage) {
                visibleCode[path] = fullCodePages[codePage]
            }
            await scene.load(snapshot, title: rootName, scope: scope, page: page, visualization: visualization, spacing: spacing, showCode: showCode, previews: visibleCode)
            guard !Task.isCancelled else { return }
            if let path = selectedPath { scene.highlight(path) }
        }
        .task(id: FullCodeRequest(source: snapshot.sourceID, date: snapshot.indexedAt,
                                  revision: snapshot.revision, path: selectedPath, enabled: showCode)) {
            let identity = FullCodeRequest(source: snapshot.sourceID, date: snapshot.indexedAt, revision: snapshot.revision, path: selectedPath, enabled: showCode)
            fullCodePages = []
            fullCodeIdentity = nil
            codePage = 0
            codePageCount = 0
            codeError = nil
            guard showCode, let path = selectedPath,
                  snapshot.entries.contains(where: { $0.path == path && $0.kind == .file }) else { return }
            do {
                var offset: Int64 = 0
                var version: String?
                var bytes = Data()
                repeat {
                    try Task.checkCancellation()
                    let part = try await client.codeSourceChunk(in: snapshot, path: path, offset: offset, version: version)
                    bytes.append(part.data)
                    version = part.version
                    offset = part.nextOffset
                    if part.eof { break }
                } while true
                try Task.checkCancellation()
                let completeData = bytes
                let worker = Task.detached(priority: .userInitiated) { () throws -> [String] in
                    guard let text = decodeRepositorySource(completeData) else { throw RepositoryIndexError.unavailable("Binary or unsupported text encoding.") }
                    try Task.checkCancellation()
                    return RepositoryCodePages(text).pages
                }
                let pages = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                fullCodePages = pages
                fullCodeIdentity = identity
                codePageCount = pages.count
                previewRevision += 1
            } catch {
                guard !Task.isCancelled else { return }
                codeError = "Full file unavailable. Refresh the index or update the paired Mac."
                previews[path] = codeError ?? "Full file unavailable."
                previewRevision += 1
            }
        }
        .task(id: previewRequest) {
            let identity = previewRequest
            let loader = coordinator ?? RepositoryPreviewCoordinator { snapshot, path in
                try await client.codeFile(in: snapshot, path: path)
            }
            coordinator = loader
            await loader.invalidate()
            guard !Task.isCancelled else { return }
            previews = [:]
            previewIdentity = identity
            previewRevision += 1
            guard showCode else { return }

            // Reconstruct the exact bounded page from this request, rather than reading
            // scene.visibleFilePaths, which can still describe the previous page.
            let requestScope = scope
            let requestPage = page
            let selection = selectedPath
            let nearby = inRoom ? scene.nearbyFilePaths : []
            let worker = Task.detached(priority: .userInitiated) {
                var groups = Dictionary(grouping: snapshot.entries, by: \.parentPath)
                for key in Array(groups.keys) {
                    groups[key]?.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
                }
                let chunk = RepositoryDirectoryPage(index: groups, scope: requestScope, page: requestPage)
                let files = chunk.entries.filter { $0.kind == .file }.map(\.path)
                let fileSet = Set(files)
                let priority = (selection.map { [$0] } ?? []) + nearby + files
                var seen = Set<String>()
                return Array(priority.filter { fileSet.contains($0) && seen.insert($0).inserted }.prefix(16))
            }
            let paths = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            previews = Dictionary(uniqueKeysWithValues: paths.map { ($0, "Loading preview…") })
            previewRevision += 1
            let loaded = await withTaskGroup(of: (String, String)?.self, returning: [String: String].self) { group in
                for path in paths {
                    group.addTask {
                        do {
                            let file = try await loader.preview(in: snapshot, path: path)
                            if let preview = file.preview {
                                let body = preview.text.isEmpty ? "Empty file" : preview.text
                                return (path, preview.truncated ? "[Partial preview]\n" + body : body)
                            }
                            return (path, file.notice ?? "Preview unavailable")
                        } catch { return Task.isCancelled ? nil : (path, "Preview unavailable. Check the Mac connection or refresh the index.") }
                    }
                }
                var result: [String: String] = [:]
                for await item in group { if let (path, text) = item { result[path] = text } }
                return result
            }
            guard !Task.isCancelled else { return }
            previews = loaded
            previewRevision += 1
        }
        .task(id: inRoom && showCode && visualization == "Memory Palace") {
            guard inRoom && showCode && visualization == "Memory Palace", WorldTrackingProvider.isSupported else { return }
            let session = ARKitSession()
            let tracking = WorldTrackingProvider()
            defer { scene.clearViewerPosition() }
            do {
                try await session.run([tracking])
                defer { session.stop() }
                while !Task.isCancelled {
                    if let anchor = tracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                        let p = anchor.originFromAnchorTransform.columns.3
                        scene.updateViewerPosition([p.x, p.y, p.z])
                    } else { scene.clearViewerPosition() }
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                // Tracking can be unavailable in Simulator or after a system interruption.
                // Page order and selected-file priority remain usable in that case.
            }
        }
        .onDisappear {
            if let coordinator { Task { await coordinator.invalidate() } }
        }
        .onChange(of: snapshot.sourceID) { scope = ""; page = 0; picked = nil }
        .onChange(of: selectedPath) {
            guard let path = selectedPath else { scene.highlight(nil); picked = nil; return }
            guard picked != path else { picked = nil; return }
            if inRoom && scene.hasFace(path) { scene.highlight(path); return }
            if !scene.focus(path) {
                if let targetPage = scene.pageContaining(path) {
                    scope = RepositoryDirectoryPage.parent(of: path)
                    page = targetPage
                    scene.focusAfterLoad = path
                }
            }
        }
    }
}

/// Batches all pages and trunk segments, and packs labels into texture atlases. A single
/// static triangle collider gives exact picks on the skewed nameplates and page faces.
@MainActor
final class RepositoryRealityModel: ObservableObject {
    private struct GeometryKey: Equatable {
        let source: UUID
        let indexedAt: Date
        let revision: String?
        let title: String
        let scope: String
        let page: Int
        let visualization: String
        let spacing: Double
        let showCode: Bool
    }
    @Published private(set) var loading = true
    @Published private(set) var error: String?
    @Published private(set) var visibleCount = 0
    @Published private(set) var pages = 1
    @Published private(set) var visibleFilePaths: [String] = []
    @Published private(set) var nearbyFilePaths: [String] = []
    let placement = Entity()
    let tree = Entity()
    private let content = Entity()
    private let selection = Entity()
    private var index: [String: [RepositoryEntry]] = [:]
    private var indexedSource: UUID?
    private var indexedDate: Date?
    private var indexedRevision: String?
    private var geometryKey: GeometryKey?
    private var palacePanels: [RepositoryPalaceLayout.Panel] = []
    private var viewerWorldPosition: SIMD3<Float>?
    private var pendingNearbyPaths: Set<String> = []
    private var pendingNearbySamples = 0
    private var faces: [RepositoryFace3D] = []
    private var bounds = BoundingBox()
    private var viewport = SIMD2<Float>(0.48, 0.32)
    private var immersive = false
    private var naturalPageSize = false
    private var framing = BoundingBox()
    private var zoomFactor: Float = 1
    private(set) var angles = SIMD2<Float>.zero
    var focusAfterLoad: String?

    init() {
        placement.addChild(tree)
        tree.addChild(content)
        tree.addChild(selection)
    }

    func load(_ snapshot: RepositorySnapshot, title: String, scope: String, page: Int, visualization: String, spacing: Double, showCode: Bool, previews: [String: String]) async {
        loading = true
        error = nil
        let key = GeometryKey(source: snapshot.sourceID, indexedAt: snapshot.indexedAt,
                              revision: snapshot.revision, title: title, scope: scope, page: page,
                              visualization: visualization, spacing: spacing, showCode: showCode)
        let geometryChanged = geometryKey != key
        do {
            if indexedSource != snapshot.sourceID || indexedDate != snapshot.indexedAt || indexedRevision != snapshot.revision {
                let worker = Task.detached(priority: .userInitiated) {
                    var groups: [String: [RepositoryEntry]] = [:]
                    for (i, entry) in snapshot.entries.enumerated() {
                        if i.isMultiple(of: 512) { try Task.checkCancellation() }
                        groups[entry.parentPath, default: []].append(entry)
                    }
                    for key in Array(groups.keys) {
                        try Task.checkCancellation()
                        groups[key]?.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
                    }
                    return groups
                }
                let groups = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                index = groups
                indexedSource = snapshot.sourceID
                indexedDate = snapshot.indexedAt
                indexedRevision = snapshot.revision
            }
            let chunk = RepositoryDirectoryPage(index: index, scope: scope, page: page)
            visibleFilePaths = chunk.entries.filter { $0.kind == .file }.map(\.path)
            let name = scope.isEmpty ? title : String(scope.split(separator: "/").last ?? "")
            if visualization == "Memory Palace" {
                let layout = RepositoryPalaceLayout(children: chunk.children, rootName: name, spacing: spacing, readablePages: showCode)
                palacePanels = layout.panels
                let result = try await VisionPalaceRenderer.build(layout: layout, previewText: previews)
                try Task.checkCancellation()
                content.children.removeAll()
                selection.children.removeAll()
                content.addChild(result.group)
                updateNearbyFilePaths()
                faces = result.faces.map(RepositoryFace3D.init)
                bounds = result.group.visualBounds(relativeTo: content)
                visibleCount = chunk.entries.count
                pages = chunk.pages
                if geometryChanged { fit(preferNaturalSize: immersive) } else { updatePose() }
                geometryKey = key
                if let path = focusAfterLoad { _ = focus(path); focusAfterLoad = nil }
                loading = false
                return
            }
            let expanded = Set(chunk.entries.lazy.filter { $0.kind == .folder }.map(\.path))
            let collapsed = expanded.filter { (index[$0]?.isEmpty == false) && chunk.children[$0] == nil }
            let rootWidth = RepositoryTreeLayout.labelWidth(name)
            let seed = RepositoryTreeLayout(children: chunk.children, expanded: expanded.subtracting(collapsed),
                                            rootWidth: rootWidth, seedOnly: true, spacing: spacing, readablePages: showCode)
            let angle = RepositoryProjection.overview(seed.plates)
            let layout = RepositoryTreeLayout(children: chunk.children, expanded: expanded.subtracting(collapsed),
                                              rootWidth: rootWidth, yaw: angle.yaw, pitch: angle.pitch, spacing: spacing, readablePages: showCode)
            let camera = RepositoryProjection(yaw: angle.yaw, pitch: angle.pitch)
            let surfaces = layout.surfaces(rootName: name, rootWidth: rootWidth, collapsed: collapsed,
                                           yaw: angle.yaw, pitch: angle.pitch)
            let geometry = surfaces.map { RepositoryFace3D($0, camera: camera) }
            let group = Entity()
            var lines = RepositoryMeshBatch()
            // A folder's connecting wire crosses its nameplate in world space. Leave an
            // opening at that joint so depth-tested wire triangles cannot strike through text.
            let folderFaces = surfaces.filter { $0.kind == .folderName }
            for segment in layout.lines {
                let a = segment.start, b = segment.end
                let direction = simd_normalize(b - a)
                let radius: Float = segment.fileRailFor == nil ? 0.0008 : 0.0013
                func drawWire(_ from: SIMD3<Double>, _ to: SIMD3<Double>) {
                    lines.addLine(RepositoryFace3D.position(from, in: camera),
                                  RepositoryFace3D.position(to, in: camera), radius: radius)
                }
                if segment.fileRailFor == nil, a.y == b.y,
                   let folder = folderFaces.first(where: {
                       let offset = $0.geometry.center - a
                       let t = simd_dot(offset, direction)
                       return t > 0 && t < simd_length(b - a) && simd_length_squared(offset - t * direction) < 1e-6
                   }) {
                    let face = folder.geometry.projected(by: camera)
                    let local = face.transform.inverted()
                    let center = folder.geometry.center
                    let p = camera.position(center).applying(local)
                    let q = camera.position(center + direction).applying(local)
                    let gap = min((face.rect.width / 2) / max(1e-6, abs(q.x - p.x)),
                                  (face.rect.height / 2) / max(1e-6, abs(q.y - p.y)))
                    drawWire(a, center - direction * min(gap, simd_length(center - a)))
                    drawWire(center + direction * min(gap, simd_length(b - center)), b)
                } else {
                    drawWire(a, b)
                }
            }
            try lines.addModel(to: group, material: UnlitMaterial(color: UIColor(white: 0.72, alpha: 1)))
            var sheets = RepositoryMeshBatch()
            var darkSheets = RepositoryMeshBatch()
            for (surface, face) in zip(surfaces, geometry) where face.title == nil {
                if (surface.kind == .page || surface.kind == .unavailable), let path = face.path, previews[path] != nil { darkSheets.addQuad(face.corners); continue }
                sheets.addQuad(face.corners)
            }
            var paper = UnlitMaterial(color: UIColor(red: 0.70, green: 0.82, blue: 0.92, alpha: 1))
            paper.blending = .transparent(opacity: .init(floatLiteral: 0.70))
            paper.faceCulling = .none
            try sheets.addModel(to: group, material: paper)
            var dark = UnlitMaterial(color: UIColor(white: 0.06, alpha: 1))
            dark.blending = .transparent(opacity: .init(floatLiteral: 0.86))
            dark.faceCulling = .none
            try darkSheets.addModel(to: group, material: dark)
            try RepositoryLabelAtlas.add(geometry.filter { $0.title != nil }, to: group)
            let codeFaces = zip(surfaces, geometry).compactMap { surface, face -> VisionPalaceFace? in
                guard (surface.kind == .page || surface.kind == .unavailable), let path = face.path, previews[path] != nil else { return nil }
                let c = face.corners
                let fraction = min(1, simd_length(c[3] - c[0]) * Float(11.0 / 8.5) / max(0.000001, simd_length(c[1] - c[0])))
                let cropped = [c[0], c[0] + (c[1] - c[0]) * fraction, c[3] + (c[2] - c[3]) * fraction, c[3]]
                return VisionPalaceFace(path: path, title: nil, folder: false, width: face.width, corners: cropped)
            }
            try VisionPalaceRenderer.addCodePanels(codeFaces, previewText: previews, to: group)
            var hitMesh = RepositoryMeshBatch()
            for face in geometry where face.path != nil {
                hitMesh.addQuad(face.corners)
                hitMesh.addQuad(Array(face.corners.reversed()))
            }
            if !hitMesh.positions.isEmpty {
                let shape = try await ShapeResource.generateStaticMesh(positions: hitMesh.positions,
                                                                        faceIndices: hitMesh.indices.map(UInt16.init))
                group.components.set(CollisionComponent(shapes: [shape], mode: .default, filter: .init(group: [], mask: [])))
                group.components.set(InputTargetComponent())
                group.components.set(ArchiveNavigationTarget())
            }
            try Task.checkCancellation()
            content.children.removeAll()
            selection.children.removeAll()
            content.addChild(group)
            faces = geometry
            bounds = group.visualBounds(relativeTo: content)
            visibleCount = chunk.entries.count
            pages = chunk.pages
            if geometryChanged { fit(preferNaturalSize: immersive) } else { updatePose() }
            geometryKey = key
            if let path = focusAfterLoad { _ = focus(path); focusAfterLoad = nil }
            loading = false
        } catch {
            guard !Task.isCancelled else { return }
            content.children.removeAll()
            selection.children.removeAll()
            faces = []
            visibleCount = 0
            pages = 1
            self.error = error.localizedDescription
            loading = false
        }
    }

    func isFolder(_ path: String) -> Bool {
        index[RepositoryDirectoryPage.parent(of: path)]?.contains { $0.path == path && $0.kind == .folder } == true
    }

    /// The device anchor and scene share RealityKit's immersive world coordinates.
    /// Convert the world-space headset position through the actual manipulated tree
    /// transform before comparing it to the shared layout's panel centers.
    func updateViewerPosition(_ worldPosition: SIMD3<Float>) {
        viewerWorldPosition = worldPosition
        updateNearbyFilePaths()
    }

    func clearViewerPosition() {
        viewerWorldPosition = nil
        pendingNearbyPaths = []
        pendingNearbySamples = 0
        if !nearbyFilePaths.isEmpty { nearbyFilePaths = [] }
    }

    private func updateNearbyFilePaths() {
        guard let world = viewerWorldPosition, tree.scene != nil else { return }
        let local = tree.convert(position: world, from: nil)
        let scale = Double(VisionPalaceRenderer.metersPerLayoutUnit)
        let viewer = SIMD3<Double>(Double(local.x), Double(local.y), Double(local.z)) / scale
        let paths = RepositoryPreviewPriority.paths(panels: palacePanels, viewer: viewer)
        let candidates = Set(paths)
        // Ordering within the same group is immaterial. Require a stable changed
        // group across two samples so boundary jitter does not repeatedly cancel
        // in-flight requests or rebuild the scene every second.
        guard candidates != Set(nearbyFilePaths) else {
            pendingNearbyPaths = []
            pendingNearbySamples = 0
            return
        }
        if candidates == pendingNearbyPaths { pendingNearbySamples += 1 }
        else { pendingNearbyPaths = candidates; pendingNearbySamples = 1 }
        if pendingNearbySamples >= 2 {
            nearbyFilePaths = paths
            pendingNearbyPaths = []
            pendingNearbySamples = 0
        }
    }

    func pageContaining(_ path: String) -> Int? {
        index[RepositoryDirectoryPage.parent(of: path)]?.firstIndex { $0.path == path }.map { $0 / RepositoryDirectoryPage.limit }
    }

    func setViewport(_ size: SIMD2<Float>, immersive: Bool = false) {
        guard size.x > 0.02, size.y > 0.02, size != viewport || immersive != self.immersive else { return }
        if immersive != self.immersive { naturalPageSize = immersive }
        self.immersive = immersive
        viewport = size
        updatePose()
    }

    func fit(preferNaturalSize: Bool = false) {
        naturalPageSize = preferNaturalSize
        framing = bounds
        angles = .zero
        zoomFactor = 1
        updatePose()
    }

    func zoom(by factor: Float) {
        zoomFactor = min(24, max(0.15, zoomFactor * factor))
        updatePose()
    }

    func orbit(_ value: SIMD2<Float>) {
        angles = SIMD2(value.x, min(1.3, max(-1.3, value.y)))
        updatePose()
    }

    private func updatePose() {
        let size = framing.extents
        let fitScale = min(viewport.x / max(0.001, size.x), viewport.y / max(0.001, size.y)) * 0.83
        let target = Float(RepositoryPageMetrics.immersiveWidthMeters / (RepositoryPageMetrics.width * 0.001))
        let scale = (immersive && naturalPageSize ? max(fitScale, target) : fitScale) * zoomFactor
        let yaw = simd_quatf(angle: angles.x, axis: [0, 1, 0])
        let pitch = simd_quatf(angle: angles.y, axis: [1, 0, 0])
        placement.orientation = pitch * yaw
        placement.scale = SIMD3(repeating: scale)
        tree.position = -framing.center
    }

    func ownsHitMesh(_ entity: Entity) -> Bool { entity.parent === content }

    func hasFace(_ path: String) -> Bool { faces.contains { $0.path == path } }

    func pick(_ point: SIMD3<Float>) -> String? {
        faces.lazy.filter { $0.path != nil }.compactMap { face in
            face.distanceFromPlane(at: point).map { (face.path!, $0) }
        }.min { $0.1 < $1.1 }?.0
    }

    @discardableResult
    func focus(_ path: String) -> Bool {
        let matching = faces.filter { $0.path == path }
        guard let first = matching.first else { return false }
        framing = BoundingBox(min: first.corners[0], max: first.corners[0])
        for face in matching { for vertex in face.corners { framing.formUnion(vertex) } }
        angles = .zero
        zoomFactor = 0.88
        updatePose()
        highlight(path)
        return true
    }

    func highlight(_ path: String?) {
        selection.children.removeAll()
        guard let path else { return }
        var border = RepositoryMeshBatch()
        for face in faces where face.path == path {
            for i in 0..<4 { border.addLine(face.corners[i], face.corners[(i + 1) % 4], radius: 0.0014) }
        }
        try? border.addModel(to: selection, material: UnlitMaterial(color: .systemYellow))
    }
}

private struct RepositoryFace3D {
    let path: String?
    let title: String?
    let folder: Bool
    let width: Double
    /// Top-left, bottom-left, bottom-right, top-right, in model-space meters.
    let corners: [SIMD3<Float>]

    init(_ face: VisionPalaceFace) {
        path = face.path
        title = face.title
        folder = face.folder
        width = face.width
        corners = face.corners
    }

    static func position(_ point: SIMD3<Double>, in camera: RepositoryProjection) -> SIMD3<Float> {
        let p = camera.position(point)
        return SIMD3(Float(p.x), Float(-p.y), Float(simd_dot(point, camera.towardViewer))) * 0.001
    }

    init(_ surface: RepositorySurface, camera: RepositoryProjection) {
        path = surface.path
        title = surface.title
        folder = surface.kind == .root || surface.kind == .folderName
        width = surface.geometry.width
        let g = surface.geometry
        let across = g.right * (g.width / 2)
        let down = g.down * (g.height / 2)
        corners = [g.center - across - down, g.center - across + down,
                   g.center + across + down, g.center + across - down].map { Self.position($0, in: camera) }
    }

    func distanceFromPlane(at point: SIMD3<Float>) -> Float? {
        let a = corners[3] - corners[0], b = corners[1] - corners[0]
        let v = point - corners[0]
        let aa = simd_dot(a, a), ab = simd_dot(a, b), bb = simd_dot(b, b)
        let av = simd_dot(a, v), bv = simd_dot(b, v)
        let det = aa * bb - ab * ab
        guard det > Float.leastNormalMagnitude else { return nil }
        let u = (av * bb - bv * ab) / det, w = (bv * aa - av * ab) / det
        guard (-0.001...1.001).contains(u), (-0.001...1.001).contains(w) else { return nil }
        return simd_length(v - a * u - b * w)
    }
}

private struct RepositoryMeshBatch {
    var positions = [SIMD3<Float>]()
    var indices = [UInt32]()
    var uv = [SIMD2<Float>]()

    mutating func addQuad(_ points: [SIMD3<Float>], uv coordinates: [SIMD2<Float>] = []) {
        let start = UInt32(positions.count)
        positions += points
        indices += [start, start + 1, start + 2, start, start + 2, start + 3]
        uv += coordinates
    }

    /// A square tube remains visible when a horizontal rail turns edge-on.
    mutating func addLine(_ a: SIMD3<Float>, _ b: SIMD3<Float>, radius: Float) {
        let d = b - a
        guard simd_length_squared(d) > 1e-14 else { return }
        let unit = simd_normalize(d)
        let reference: SIMD3<Float> = abs(unit.y) < 0.8 ? [0, 1, 0] : [1, 0, 0]
        let x = simd_normalize(simd_cross(unit, reference)) * radius
        let y = simd_cross(unit, x)
        let corners = [x + y, -x + y, -x - y, x - y]
        for i in 0..<4 {
            let c = corners[i], e = corners[(i + 1) % 4]
            addQuad([a + c, a + e, b + e, b + c])
        }
    }

    @MainActor
    func addModel(to entity: Entity, material: UnlitMaterial) throws {
        guard !positions.isEmpty else { return }
        var mesh = MeshDescriptor()
        mesh.positions = MeshBuffers.Positions(positions)
        mesh.primitives = .triangles(indices)
        if !uv.isEmpty { mesh.textureCoordinates = MeshBuffers.TextureCoordinates(uv) }
        let model = ModelEntity(mesh: try MeshResource.generate(from: [mesh]), materials: [material])
        entity.addChild(model)
    }
}

@MainActor
private enum RepositoryLabelAtlas {
    private struct Tile {
        let face: RepositoryFace3D
        let rect: CGRect
    }

    static func add(_ faces: [RepositoryFace3D], to entity: Entity) throws {
        let atlasWidth = 2048
        let rowHeight = 44
        var x = 0, y = 0
        var tiles = [Tile]()
        func finish() throws {
            guard !tiles.isEmpty else { return }
            let size = CGSize(width: atlasWidth, height: y + rowHeight)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
                for tile in tiles {
                    let color: UIColor = tile.face.folder
                        ? UIColor(red: 0.52, green: 0.31, blue: 0.12, alpha: 0.94)
                        : UIColor(red: 0.15, green: 0.31, blue: 0.49, alpha: 0.94)
                    renderer.cgContext.setFillColor(color.cgColor)
                    renderer.cgContext.fill(tile.rect.insetBy(dx: -1, dy: -1))
                    let title = (tile.face.title ?? "") as NSString
                    var attributes: [NSAttributedString.Key: Any] = [
                        .font: UIFont.monospacedSystemFont(ofSize: 24, weight: .medium), .foregroundColor: UIColor.white
                    ]
                    var measured = title.size(withAttributes: attributes)
                    if measured.width > tile.rect.width - 8 {
                        let factor = (tile.rect.width - 8) / measured.width
                        attributes[.font] = UIFont.monospacedSystemFont(ofSize: 24 * factor, weight: .medium)
                        measured = title.size(withAttributes: attributes)
                    }
                    title.draw(at: CGPoint(x: tile.rect.midX - measured.width / 2,
                                           y: tile.rect.midY - measured.height / 2), withAttributes: attributes)
                }
            }
            guard let cgImage = image.cgImage else { throw CocoaError(.coderInvalidValue) }
            let texture = try TextureResource.generate(from: cgImage, options: .init(semantic: .color))
            var material = UnlitMaterial()
            material.color = .init(tint: .white, texture: .init(texture))
            material.blending = .transparent(opacity: .init(floatLiteral: 1))
            var mesh = RepositoryMeshBatch()
            for tile in tiles {
                let r = tile.rect
                let l = Float(r.minX / size.width), h = Float(r.maxX / size.width)
                let t = Float(1 - r.minY / size.height), b = Float(1 - r.maxY / size.height)
                let uv: [SIMD2<Float>] = [[l,t], [l,b], [h,b], [h,t]]
                mesh.addQuad(tile.face.corners, uv: uv)
                mesh.addQuad(Array(tile.face.corners.reversed()), uv: uv)
            }
            try mesh.addModel(to: entity, material: material)
            tiles.removeAll(keepingCapacity: true)
            x = 0
            y = 0
        }

        for face in faces {
            let width = min(atlasWidth - 4, max(20, Int(ceil(face.width * 2))))
            if x + width + 4 > atlasWidth { x = 0; y += rowHeight }
            if y + rowHeight > 2048 { try finish() }
            tiles.append(Tile(face: face, rect: CGRect(x: x + 2, y: y + 2, width: width, height: rowHeight - 4)))
            x += width + 4
        }
        try finish()
    }
}
