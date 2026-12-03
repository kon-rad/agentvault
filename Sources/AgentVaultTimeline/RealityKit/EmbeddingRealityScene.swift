#if os(visionOS)
import Foundation
import RealityKit
import SwiftUI
import simd
import AgentVaultCore

/// Renders the 3D UMAP Embedding Space passage constellation and cosine-neighbor beams
/// inside RealityKit (`LowLevelMesh`, 1 draw call per harness) at 90 Hz on Apple Vision Pro.
@MainActor
public final class EmbeddingRealityScene {
    public static let constellationExtent: SIMD3<Float> = SIMD3<Float>(1.6, 1.1, 1.6)
    public static let pointRadius: Float = 0.0085

    public let rootEntity = Entity()
    private let pointsEntity = Entity()
    private let edgesEntity = Entity()
    private let highlightEntity: ModelEntity
    private let hitBoxEntity = Entity()

    public private(set) var normalizedPositions: [Int64: SIMD3<Float>] = [:]
    public private(set) var points: [EmbeddingSpacePoint] = []

    private struct Vertex {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
    }

    public init() {
        rootEntity.name = "EmbeddingSpaceRoot"
        pointsEntity.name = "EmbeddingPoints"
        edgesEntity.name = "NeighborEdges"
        rootEntity.addChild(pointsEntity)
        rootEntity.addChild(edgesEntity)

        let haloMesh = MeshResource.generateSphere(radius: Self.pointRadius * 2.2)
        let haloMat = UnlitMaterial(color: .white)
        let halo = ModelEntity(mesh: haloMesh, materials: [haloMat])
        halo.isEnabled = false
        self.highlightEntity = halo
        rootEntity.addChild(halo)

        // Coarse spatial tap volume covering the constellation so SpatialTapGesture returns 3D hit locations
        hitBoxEntity.name = "EmbeddingConstellationHitVolume"
        hitBoxEntity.components.set(CollisionComponent(shapes: [
            .generateBox(width: Self.constellationExtent.x, height: Self.constellationExtent.y, depth: Self.constellationExtent.z)
        ]))
        hitBoxEntity.components.set(InputTargetComponent(allowedInputTypes: .all))
        rootEntity.addChild(hitBoxEntity)
    }

    public func update(overview: EmbeddingSpaceOverview) {
        pointsEntity.children.removeAll()
        edgesEntity.children.removeAll()
        normalizedPositions.removeAll()
        self.points = overview.points
        highlightEntity.isEnabled = false

        guard !overview.points.isEmpty else { return }

        // Compute bounding box to normalize into comfortable room-scale 1.6m x 1.1m x 1.6m volume
        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for pt in overview.points {
            minP = simd_min(minP, pt.position)
            maxP = simd_max(maxP, pt.position)
        }
        let center = (minP + maxP) * 0.5
        let span = simd_max(maxP - minP, SIMD3<Float>(repeating: 0.001))
        let maxAxis = max(span.x, max(span.y, span.z))
        let uniformScale = min(Self.constellationExtent.x, Self.constellationExtent.y) / maxAxis

        // Group octahedra by harness (1 LowLevelMesh per harness = max 6 draw calls for 100k+ points)
        var vertsByHarness: [String: [Vertex]] = [:]
        var idxByHarness: [String: [UInt32]] = [:]

        let r = Self.pointRadius
        let octOffsets: [SIMD3<Float>] = [
            [0, r, 0], [r, 0, 0], [0, 0, r], [-r, 0, 0], [0, 0, -r], [0, -r, 0]
        ]
        let octNormals: [SIMD3<Float>] = [
            [0, 1, 0], [1, 0, 0], [0, 0, 1], [-1, 0, 0], [0, 0, -1], [0, -1, 0]
        ]
        let octTris: [UInt32] = [
            0, 1, 2,  0, 2, 3,  0, 3, 4,  0, 4, 1,
            5, 2, 1,  5, 3, 2,  5, 4, 3,  5, 1, 4
        ]

        // Cap rendered points if huge to stay comfortably within Vision Pro memory budget
        let step = max(1, overview.points.count / 40_000)
        for i in stride(from: 0, to: overview.points.count, by: step) {
            let pt = overview.points[i]
            let pos = (pt.position - center) * uniformScale
            normalizedPositions[pt.id] = pos

            var verts = vertsByHarness[pt.harness] ?? []
            var idxs = idxByHarness[pt.harness] ?? []
            let base = UInt32(verts.count)
            for k in 0..<6 {
                verts.append(Vertex(position: pos + octOffsets[k], normal: octNormals[k]))
            }
            for t in octTris {
                idxs.append(base + t)
            }
            vertsByHarness[pt.harness] = verts
            idxByHarness[pt.harness] = idxs
        }

        for (harness, verts) in vertsByHarness {
            guard let idxs = idxByHarness[harness], !verts.isEmpty,
                  let mesh = Self.buildMesh(vertices: verts, indices: idxs) else { continue }
            let rgb = TimelineHarnessPalette.rgb(for: harness)
            let mat = UnlitMaterial(color: .init(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 0.94))
            let model = ModelEntity(mesh: mesh, materials: [mat])
            model.name = "EmbeddingHarness-\(harness)"
            pointsEntity.addChild(model)
        }
    }

    /// Picks the nearest passage to a 3D point in `rootEntity` local coordinates.
    public func nearestPassage(to localPoint: SIMD3<Float>, maxDistance: Float = 0.22) -> EmbeddingSpacePoint? {
        var best: EmbeddingSpacePoint?
        var bestDistSq = maxDistance * maxDistance
        for pt in points {
            guard let pos = normalizedPositions[pt.id] else { continue }
            let dSq = simd_distance_squared(pos, localPoint)
            if dSq < bestDistSq {
                bestDistSq = dSq
                best = pt
            }
        }
        return best
    }

    /// Highlights a selected passage and draws glowing thin beams to its exact cosine neighbors.
    public func highlightSelection(embeddingId: Int64?, neighbors: [EmbeddingSpaceNeighbor]) {
        edgesEntity.children.removeAll()
        guard let embeddingId, let origin = normalizedPositions[embeddingId] else {
            highlightEntity.isEnabled = false
            return
        }

        highlightEntity.position = origin
        highlightEntity.isEnabled = true

        var verts: [Vertex] = []
        var idxs: [UInt32] = []
        let thickness: Float = 0.0022

        for neighbor in neighbors {
            guard let target = normalizedPositions[neighbor.id] else { continue }
            let dir = target - origin
            let len = simd_length(dir)
            guard len > 0.001 else { continue }
            let nDir = dir / len
            let up = abs(nDir.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            let side = simd_normalize(simd_cross(nDir, up)) * thickness

            let base = UInt32(verts.count)
            verts.append(contentsOf: [
                Vertex(position: origin - side, normal: up),
                Vertex(position: origin + side, normal: up),
                Vertex(position: target + side, normal: up),
                Vertex(position: target - side, normal: up)
            ])
            idxs.append(contentsOf: [
                base, base + 1, base + 2, base, base + 2, base + 3,
                base, base + 2, base + 1, base, base + 3, base + 2
            ])
        }

        if let mesh = Self.buildMesh(vertices: verts, indices: idxs) {
            var mat = UnlitMaterial(color: .init(red: 0.45, green: 0.90, blue: 1.0, alpha: 0.85))
            mat.blending = .transparent(opacity: .init(floatLiteral: 0.85))
            let beamModel = ModelEntity(mesh: mesh, materials: [mat])
            beamModel.name = "CosineNeighborBeams"
            edgesEntity.addChild(beamModel)
        }
    }

    private static func buildMesh(vertices: [Vertex], indices: [UInt32]) -> MeshResource? {
        guard !vertices.isEmpty, !indices.isEmpty else { return nil }
        var desc = LowLevelMesh.Descriptor()
        desc.vertexCapacity = vertices.count
        desc.indexCapacity = indices.count
        desc.indexType = .uint32
        desc.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.position)!),
            .init(semantic: .normal, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.normal)!)
        ]
        desc.vertexLayouts = [.init(bufferIndex: 0, bufferStride: MemoryLayout<Vertex>.stride)]

        guard let llMesh = try? LowLevelMesh(descriptor: desc) else { return nil }
        llMesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            let dst = raw.bindMemory(to: Vertex.self)
            for i in 0..<vertices.count { dst[i] = vertices[i] }
        }
        llMesh.withUnsafeMutableIndices { raw in
            let dst = raw.bindMemory(to: UInt32.self)
            for i in 0..<indices.count { dst[i] = indices[i] }
        }
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for v in vertices {
            minB = simd_min(minB, v.position)
            maxB = simd_max(maxB, v.position)
        }
        llMesh.parts.replaceAll([
            LowLevelMesh.Part(indexCount: indices.count, topology: .triangle, bounds: BoundingBox(min: minB, max: maxB))
        ])
        return try? MeshResource(from: llMesh)
    }
}
#endif
