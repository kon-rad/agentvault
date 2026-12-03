#if os(visionOS)
import Foundation
import RealityKit
import SwiftUI
import simd
import AgentVaultCore

/// Custom RealityKit component identifying a session ribbon hit-box entity.
public struct TimelineSessionComponent: Component, Sendable {
    public let sessionKey: String
    public let sessionId: String
    public let title: String
    public let harness: String

    public init(sessionKey: String, sessionId: String, title: String, harness: String) {
        self.sessionKey = sessionKey
        self.sessionId = sessionId
        self.title = title
        self.harness = harness
    }
}

/// Builds room-scale RealityKit geometry (`LowLevelMesh` + collision proxies + playhead)
/// for the 3D Process Timeline on Apple Vision Pro.
@MainActor
public final class TimelineRealityScene {
    public static let worldWidthMeters: Float = 2.8
    public static let ribbonHeightMeters: Float = 0.22
    public static let laneScaleMeters: Float = 0.045

    public let rootEntity = Entity()
    public let ribbonsEntity = Entity()
    public let playheadEntity: ModelEntity
    public private(set) var currentSnapshot: TimelineSnapshot?
    public private(set) var ribbonPositions: [String: SIMD3<Float>] = [:]

    private struct Vertex {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
        var uv: SIMD2<Float>
    }

    public init() {
        rootEntity.name = "TimelineSceneRoot"
        ribbonsEntity.name = "TimelineRibbons"
        rootEntity.addChild(ribbonsEntity)

        // Glowing vertical playhead bar
        let barMesh = MeshResource.generateBox(width: 0.006, height: 0.34, depth: 1.4, cornerRadius: 0.002)
        var barMat = UnlitMaterial(color: .init(red: 0.35, green: 0.85, blue: 1.0, alpha: 0.72))
        barMat.blending = .transparent(opacity: .init(floatLiteral: 0.72))
        let playhead = ModelEntity(mesh: barMesh, materials: [barMat])
        playhead.name = "TimelinePlayhead"
        self.playheadEntity = playhead
        rootEntity.addChild(playhead)
    }

    public func update(snapshot: TimelineSnapshot, selectedSessionKey: String?) {
        self.currentSnapshot = snapshot
        ribbonsEntity.children.removeAll()
        ribbonPositions.removeAll()

        let span = max(Double(snapshot.windowEnd - snapshot.windowStart), 1.0)
        let halfW = Self.worldWidthMeters * 0.5

        // Group sessions by harness for batched LowLevelMesh per harness color (at most 6 draw calls!)
        var verticesByHarness: [String: [Vertex]] = [:]
        var indicesByHarness: [String: [UInt32]] = [:]

        // Event flash bars grouped by category (at most 6 draw calls!)
        var eventVertsByCat: [TimelineEventCategory: [Vertex]] = [:]
        var eventIdxByCat: [TimelineEventCategory: [UInt32]] = [:]

        for session in snapshot.sessions {
            let x0Norm = Float(min(max(Double(session.startedAt - snapshot.windowStart) / span, 0), 1))
            let x1Norm = Float(min(max(Double(session.endedAt - snapshot.windowStart) / span, 0), 1))
            let x0 = x0Norm * Self.worldWidthMeters - halfW
            let x1 = max(x1Norm * Self.worldWidthMeters - halfW, x0 + 0.025)
            let width = x1 - x0
            let midX = (x0 + x1) * 0.5
            let zPos = -session.zPosition * Self.laneScaleMeters
            let y0: Float = 0
            let y1: Float = Self.ribbonHeightMeters

            ribbonPositions[session.key] = SIMD3<Float>(midX, y1 * 0.5, zPos)

            // Append ribbon quad (front + back) into harness batch
            var verts = verticesByHarness[session.harness] ?? []
            var idxs = indicesByHarness[session.harness] ?? []
            let base = UInt32(verts.count)
            verts.append(contentsOf: [
                Vertex(position: [x0, y0, zPos], normal: [0, 0, 1], uv: [0, 0]),
                Vertex(position: [x1, y0, zPos], normal: [0, 0, 1], uv: [1, 0]),
                Vertex(position: [x1, y1, zPos], normal: [0, 0, 1], uv: [1, 1]),
                Vertex(position: [x0, y1, zPos], normal: [0, 0, 1], uv: [0, 1])
            ])
            idxs.append(contentsOf: [
                base, base + 1, base + 2, base, base + 2, base + 3,
                base, base + 2, base + 1, base, base + 3, base + 2
            ])
            verticesByHarness[session.harness] = verts
            indicesByHarness[session.harness] = idxs

            // Append event flash bars (sampled if very dense)
            let step = max(1, session.events.count / 120)
            for idx in stride(from: 0, to: session.events.count, by: step) {
                let ev = session.events[idx]
                let exNorm = Float(min(max(Double(ev.ts - snapshot.windowStart) / span, 0), 1))
                let ex = exNorm * Self.worldWidthMeters - halfW
                let bw: Float = 0.004
                let bh = min(max(Float(log10(Double(max(ev.textLength, 10)))) * 0.055, 0.04), Self.ribbonHeightMeters * 0.92)
                let ez = zPos + 0.002

                var eVerts = eventVertsByCat[ev.category] ?? []
                var eIdxs = eventIdxByCat[ev.category] ?? []
                let eBase = UInt32(eVerts.count)
                eVerts.append(contentsOf: [
                    Vertex(position: [ex - bw, 0.005, ez], normal: [0, 0, 1], uv: [0, 0]),
                    Vertex(position: [ex + bw, 0.005, ez], normal: [0, 0, 1], uv: [1, 0]),
                    Vertex(position: [ex + bw, 0.005 + bh, ez], normal: [0, 0, 1], uv: [1, 1]),
                    Vertex(position: [ex - bw, 0.005 + bh, ez], normal: [0, 0, 1], uv: [0, 1])
                ])
                eIdxs.append(contentsOf: [eBase, eBase + 1, eBase + 2, eBase, eBase + 2, eBase + 3])
                eventVertsByCat[ev.category] = eVerts
                eventIdxByCat[ev.category] = eIdxs
            }

            // Native visionOS gaze hover + SpatialTapGesture proxy collider per ribbon
            let hitBox = Entity()
            hitBox.name = "ribbon:\(session.key)"
            hitBox.position = SIMD3<Float>(midX, y1 * 0.5, zPos)
            hitBox.components.set(CollisionComponent(shapes: [.generateBox(width: width, height: y1, depth: 0.015)]))
            hitBox.components.set(InputTargetComponent(allowedInputTypes: .all))
            hitBox.components.set(HoverEffectComponent())
            hitBox.components.set(TimelineSessionComponent(
                sessionKey: session.key,
                sessionId: session.id,
                title: session.title,
                harness: session.harness
            ))
            ribbonsEntity.addChild(hitBox)

            // Highlight outline for currently selected session
            if session.key == selectedSessionKey {
                let borderMesh = MeshResource.generateBox(width: width + 0.014, height: y1 + 0.014, depth: 0.004)
                var mat = UnlitMaterial(color: .white)
                mat.blending = .transparent(opacity: .init(floatLiteral: 0.35))
                let highlight = ModelEntity(mesh: borderMesh, materials: [mat])
                highlight.position = SIMD3<Float>(midX, y1 * 0.5, zPos - 0.003)
                ribbonsEntity.addChild(highlight)
            }
        }

        // Materialize batched LowLevelMeshes for harness ribbons
        for (harness, verts) in verticesByHarness {
            guard let idxs = indicesByHarness[harness], !verts.isEmpty,
                  let mesh = Self.buildLowLevelMesh(vertices: verts, indices: idxs) else { continue }
            let rgb = TimelineHarnessPalette.rgb(for: harness)
            var mat = UnlitMaterial(
                color: .init(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 0.48)
            )
            mat.blending = .transparent(opacity: .init(floatLiteral: 0.48))
            let model = ModelEntity(mesh: mesh, materials: [mat])
            model.name = "HarnessRibbons-\(harness)"
            ribbonsEntity.addChild(model)
        }

        // Materialize batched LowLevelMeshes for event flash bars
        for (cat, verts) in eventVertsByCat {
            guard let idxs = eventIdxByCat[cat], !verts.isEmpty,
                  let mesh = Self.buildLowLevelMesh(vertices: verts, indices: idxs) else { continue }
            let rgb = cat.rgb
            let mat = UnlitMaterial(color: .init(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 0.92))
            let model = ModelEntity(mesh: mesh, materials: [mat])
            model.name = "EventBars-\(cat.label)"
            ribbonsEntity.addChild(model)
        }
    }

    /// Updates the glowing playhead bar X position smoothly at 90 Hz.
    public func updatePlayhead(normalized: Double) {
        let clamped = Float(min(max(normalized, 0.0), 1.0))
        let x = clamped * Self.worldWidthMeters - Self.worldWidthMeters * 0.5
        playheadEntity.position = SIMD3<Float>(x, Self.ribbonHeightMeters * 0.5, 0)
    }

    private static func buildLowLevelMesh(vertices: [Vertex], indices: [UInt32]) -> MeshResource? {
        guard !vertices.isEmpty, !indices.isEmpty else { return nil }
        var desc = LowLevelMesh.Descriptor()
        desc.vertexCapacity = vertices.count
        desc.indexCapacity = indices.count
        desc.indexType = .uint32
        desc.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.position)!),
            .init(semantic: .normal, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.normal)!),
            .init(semantic: .uv0, format: .float2, offset: MemoryLayout<Vertex>.offset(of: \.uv)!)
        ]
        desc.vertexLayouts = [.init(bufferIndex: 0, bufferStride: MemoryLayout<Vertex>.stride)]

        guard let llMesh = try? LowLevelMesh(descriptor: desc) else { return nil }
        llMesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            let dst = raw.bindMemory(to: Vertex.self)
            for i in 0..<vertices.count {
                dst[i] = vertices[i]
            }
        }
        llMesh.withUnsafeMutableIndices { raw in
            let dst = raw.bindMemory(to: UInt32.self)
            for i in 0..<indices.count {
                dst[i] = indices[i]
            }
        }

        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for v in vertices {
            minB = simd_min(minB, v.position)
            maxB = simd_max(maxB, v.position)
        }
        llMesh.parts.replaceAll([
            LowLevelMesh.Part(
                indexCount: indices.count,
                topology: .triangle,
                bounds: BoundingBox(min: minB, max: maxB)
            )
        ])
        return try? MeshResource(from: llMesh)
    }
}
#endif
