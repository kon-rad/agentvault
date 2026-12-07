import AgentVaultCore
import AgentVaultTimeline
import RealityKit
import UIKit
import simd

/// A pickable rectangular surface in the same local coordinate space as `group`.
struct VisionPalaceFace {
    let path: String?
    let title: String?
    let folder: Bool
    let width: Double
    /// Top-left, bottom-left, bottom-right, top-right.
    let corners: [SIMD3<Float>]
}

/// Converts the shared palace layout into one batched RealityKit scene. Layout units are
/// converted to meters exactly once; framing and hit testing use the resulting vertices.
@MainActor
enum VisionPalaceRenderer {
    static let metersPerLayoutUnit: Float = 0.001

    static func addCodePanels(_ faces: [VisionPalaceFace], previewText: [String: String], to group: Entity) throws {
        let items = faces.compactMap { face -> (VisionPalaceFace, String)? in
            guard let path = face.path, let text = previewText[path] else { return nil }
            return (face, text)
        }
        try PalaceCodePanels.add(Array(items.prefix(16)), to: group)
    }

    struct Result {
        let group: Entity
        let faces: [VisionPalaceFace]
    }

    /// `previewText` holds already generation-checked display text or a status per
    /// path. At most 16 panels use code textures per scene to bound GPU memory;
    /// callers should prioritize nearby visible panels.
    static func build(layout: RepositoryPalaceLayout, previewText: [String: String] = [:]) async throws -> Result {
        func point(_ p: SIMD3<Double>) -> SIMD3<Float> {
            SIMD3(Float(p.x), Float(p.y), Float(p.z)) * metersPerLayoutUnit
        }
        func face(path: String?, title: String?, folder: Bool, center: SIMD3<Double>, width: Double, height: Double) -> VisionPalaceFace {
            let halfW = SIMD3<Double>(width / 2, 0, 0)
            let halfH = SIMD3<Double>(0, height / 2, 0)
            return VisionPalaceFace(path: path, title: title, folder: folder, width: width,
                                    corners: [center - halfW + halfH, center - halfW - halfH,
                                              center + halfW - halfH, center + halfW + halfH].map(point))
        }
        let group = Entity()
        var floors = PalaceMesh()
        var edges = PalaceMesh()
        var panels = PalaceMesh()
        var codeBackground = PalaceMesh()
        var pickFaces = [VisionPalaceFace]()
        var labelFaces = [VisionPalaceFace]()
        var codeFaces = [(VisionPalaceFace, String)]()
        for room in layout.rooms {
            try Task.checkCancellation()
            let c = room.center, hx = room.size.x / 2, hz = room.size.z / 2
            let corners: [SIMD3<Double>] = [c + [-hx, 0, -hz], c + [-hx, 0, hz],
                                            c + [hx, 0, hz], c + [hx, 0, -hz]]
            floors.quad(corners.map(point))
            floors.quad(corners.reversed().map(point))
            for y in [0.0, room.size.y] {
                for i in 0..<4 {
                    edges.line(point(corners[i] + [0, y, 0]), point(corners[(i + 1) % 4] + [0, y, 0]), radius: 0.00055)
                }
            }
            for corner in corners {
                edges.line(point(corner), point(corner + [0, room.size.y, 0]), radius: 0.00055)
            }
            // The root has no indexed path, so it is decorative rather than selectable.
            let roomLabel = face(path: room.path.isEmpty ? nil : room.path, title: room.name, folder: true,
                                 center: c + [0, room.size.y - 1.2, -hz],
                                 width: max(5, min(room.size.x - 1, Double(room.name.count) * 0.7 + 2)), height: 2)
            labelFaces.append(roomLabel)
            if roomLabel.path != nil { pickFaces.append(roomLabel) }
        }
        for link in layout.links { edges.line(point(link.start), point(link.end), radius: 0.00065) }
        for panel in layout.panels {
            try Task.checkCancellation()
            let sheet = face(path: panel.entry.path, title: nil, folder: false, center: panel.center,
                             width: panel.width, height: panel.height)
            if previewText[panel.entry.path] == nil || codeFaces.count >= 16 {
                panels.quad(sheet.corners)
                panels.quad(Array(sheet.corners.reversed()))
            }
            pickFaces.append(sheet)
            // Text remains on a separate shallow nameplate at the top of each panel.
            let labelHeight = min(1.0, panel.height)
            let label = face(path: nil, title: panel.entry.name, folder: false,
                             center: panel.center + [0, (panel.height - labelHeight) / 2, 0.015],
                             width: panel.width, height: labelHeight)
            if let code = previewText[panel.entry.path], codeFaces.count < 16 {
                codeBackground.quad(sheet.corners)
                codeBackground.quad(Array(sheet.corners.reversed()))
                let displayHeight = min(panel.height, RepositoryPageMetrics.standardHeight)
                let display = face(path: nil, title: nil, folder: false,
                                   center: panel.center + [0, (panel.height - displayHeight) / 2, 0.03],
                                   width: panel.width, height: displayHeight)
                codeFaces.append((display, code))
            } else {
                labelFaces.append(label)
            }
        }
        try floors.add(to: group, color: UIColor(red: 0.15, green: 0.19, blue: 0.24, alpha: 1))
        try edges.add(to: group, color: UIColor(red: 0.68, green: 0.58, blue: 0.42, alpha: 1))
        try panels.add(to: group, color: UIColor(red: 0.70, green: 0.82, blue: 0.92, alpha: 1))
        var dark = UnlitMaterial(color: UIColor(white: 0.06, alpha: 1))
        dark.blending = .transparent(opacity: .init(floatLiteral: 0.86))
        dark.faceCulling = .none
        try codeBackground.add(to: group, material: dark)
        try PalaceLabels.add(labelFaces, to: group)
        try PalaceCodePanels.add(codeFaces, to: group)
        var hits = PalaceMesh()
        for face in pickFaces {
            hits.quad(face.corners)
            hits.quad(Array(face.corners.reversed()))
        }
        if !hits.positions.isEmpty {
            let shape = try await ShapeResource.generateStaticMesh(positions: hits.positions,
                                                                   faceIndices: hits.indices.map(UInt16.init))
            group.components.set(CollisionComponent(shapes: [shape], mode: .default,
                                                     filter: .init(group: [], mask: [])))
            group.components.set(InputTargetComponent())
            group.components.set(ArchiveNavigationTarget())
        }
        try Task.checkCancellation()
        return Result(group: group, faces: pickFaces)
    }
}

private struct PalaceMesh {
    var positions = [SIMD3<Float>]()
    var indices = [UInt32]()
    var uv = [SIMD2<Float>]()

    mutating func quad(_ corners: [SIMD3<Float>], uv coordinates: [SIMD2<Float>] = []) {
        let n = UInt32(positions.count)
        positions.append(contentsOf: corners)
        indices.append(contentsOf: [n, n + 1, n + 2, n, n + 2, n + 3])
        uv.append(contentsOf: coordinates)
    }

    mutating func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>, radius: Float) {
        let d = b - a
        guard simd_length_squared(d) > 1e-14 else { return }
        let unit = simd_normalize(d)
        let reference: SIMD3<Float> = abs(unit.y) < 0.8 ? [0, 1, 0] : [1, 0, 0]
        let x = simd_normalize(simd_cross(unit, reference)) * radius
        let y = simd_cross(unit, x)
        let corners = [x + y, -x + y, -x - y, x - y]
        for i in 0..<4 { quad([a + corners[i], a + corners[(i + 1) % 4], b + corners[(i + 1) % 4], b + corners[i]]) }
    }

    @MainActor func add(to group: Entity, color: UIColor) throws {
        var material = UnlitMaterial(color: color)
        material.faceCulling = .none
        try add(to: group, material: material)
    }

    @MainActor func add(to group: Entity, material: UnlitMaterial) throws {
        guard !positions.isEmpty else { return }
        var descriptor = MeshDescriptor()
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.primitives = .triangles(indices)
        if !uv.isEmpty { descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(uv) }
        group.addChild(ModelEntity(mesh: try MeshResource.generate(from: [descriptor]), materials: [material]))
    }
}

@MainActor
private enum PalaceLabels {
    static func add(_ faces: [VisionPalaceFace], to group: Entity) throws {
        // Fixed-size tiles bound texture allocation and avoid a texture per panel.
        let columns = 4, rows = 32, tileWidth = 256, tileHeight = 32
        let capacity = columns * rows
        for start in stride(from: 0, to: faces.count, by: capacity) {
            let chunk = Array(faces[start..<min(start + capacity, faces.count)])
            let size = CGSize(width: columns * tileWidth, height: rows * tileHeight)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                for (i, face) in chunk.enumerated() {
                    let rect = CGRect(x: (i % columns) * tileWidth, y: (i / columns) * tileHeight,
                                      width: tileWidth, height: tileHeight)
                    let color: UIColor = face.folder ? UIColor(red: 0.52, green: 0.31, blue: 0.12, alpha: 1)
                        : UIColor(red: 0.15, green: 0.31, blue: 0.49, alpha: 1)
                    context.cgContext.setFillColor(color.cgColor)
                    context.cgContext.fill(rect)
                    let title = (face.title ?? "") as NSString
                    var attributes: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 16, weight: .medium), .foregroundColor: UIColor.white]
                    var measured = title.size(withAttributes: attributes)
                    if measured.width > rect.width - 12 {
                        attributes[.font] = UIFont.monospacedSystemFont(ofSize: 16 * (rect.width - 12) / measured.width, weight: .medium)
                        measured = title.size(withAttributes: attributes)
                    }
                    title.draw(at: CGPoint(x: rect.midX - measured.width / 2, y: rect.midY - measured.height / 2), withAttributes: attributes)
                }
            }
            guard let cgImage = image.cgImage else { throw CocoaError(.coderInvalidValue) }
            let texture = try TextureResource.generate(from: cgImage, options: .init(semantic: .color))
            var material = UnlitMaterial()
            material.color = .init(tint: .white, texture: .init(texture))
            material.faceCulling = .none
            var mesh = PalaceMesh()
            for (i, face) in chunk.enumerated() {
                let l = Float(i % columns) / Float(columns), r = Float(i % columns + 1) / Float(columns)
                let t = 1 - Float(i / columns) / Float(rows), b = 1 - Float(i / columns + 1) / Float(rows)
                let coordinates: [SIMD2<Float>] = [[l,t], [l,b], [r,b], [r,t]]
                mesh.quad(face.corners, uv: coordinates)
                mesh.quad(Array(face.corners.reversed()), uv: Array(coordinates.reversed()))
            }
            try mesh.add(to: group, material: material)
        }
    }
}

/// One bounded atlas per scene; each tile displays one source page.
@MainActor
private enum PalaceCodePanels {
    static func add(_ faces: [(VisionPalaceFace, String)], to group: Entity) throws {
        guard !faces.isEmpty else { return }
        let columns = 4, rows = 4, tileWidth = 384, tileHeight = 496
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: columns * tileWidth, height: rows * tileHeight), format: format).image { context in
            for (index, (_, code)) in faces.enumerated() {
                let rect = CGRect(x: (index % columns) * tileWidth, y: (index / columns) * tileHeight, width: tileWidth, height: tileHeight)
                context.cgContext.setFillColor(UIColor(red: 0.04, green: 0.06, blue: 0.1, alpha: 0.86).cgColor)
                context.cgContext.fill(rect)
                context.cgContext.saveGState()
                context.cgContext.clip(to: rect.insetBy(dx: 5, dy: 5))
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byCharWrapping
                paragraph.defaultTabInterval = 36
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 7.5, weight: .regular),
                    .foregroundColor: UIColor(white: 0.95, alpha: 1),
                    .paragraphStyle: paragraph
                ]
                let pages = RepositoryCodePages(code).pages
                let visible = (pages.count > 1 ? "[Select file to read all pages]\n" : "") + pages[0]
                (visible as NSString).draw(in: rect.insetBy(dx: 5, dy: 5), withAttributes: attributes)
                context.cgContext.restoreGState()
            }
        }
        guard let cgImage = image.cgImage else { throw CocoaError(.coderInvalidValue) }
        let texture = try TextureResource.generate(from: cgImage, options: .init(semantic: .color))
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(texture))
        material.faceCulling = .none
        material.blending = .transparent(opacity: .init(floatLiteral: 1))
        var mesh = PalaceMesh()
        for (index, (face, _)) in faces.enumerated() {
            let l = Float(index % columns) / Float(columns), r = Float(index % columns + 1) / Float(columns)
            let t = 1 - Float(index / columns) / Float(rows), b = 1 - Float(index / columns + 1) / Float(rows)
            let uv: [SIMD2<Float>] = [[l,t], [l,b], [r,b], [r,t]]
            mesh.quad(face.corners, uv: uv)
            mesh.quad(Array(face.corners.reversed()), uv: Array(uv.reversed()))
        }
        try mesh.add(to: group, material: material)
    }
}
