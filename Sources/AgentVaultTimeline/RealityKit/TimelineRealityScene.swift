#if os(visionOS)
import Foundation
import RealityKit
import SwiftUI
import UIKit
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
    public let textPlanesEntity = Entity()
    private let selectionEntity = Entity()
    public let playheadEntity: ModelEntity
    public private(set) var currentSnapshot: TimelineSnapshot?
    public private(set) var ribbonPositions: [String: SIMD3<Float>] = [:]
    private var sessionBoxes: [String: [(position: SIMD3<Float>, width: Float)]] = [:]
    private var lastGeometryRevision: Int?
    private var lastTextRevision: Int?
    private var textRenderTask: Task<Void, Never>?
    private var lastSelectionKey: String?
    private static let maxEventMarkers = 12_000
    private static let maxInteractiveRibbons = 512

    private struct Vertex {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
        var uv: SIMD2<Float>
    }

    public init() {
        rootEntity.name = "TimelineSceneRoot"
        ribbonsEntity.name = "TimelineRibbons"
        rootEntity.addChild(ribbonsEntity)
        rootEntity.addChild(textPlanesEntity)
        rootEntity.addChild(selectionEntity)

        // Glowing vertical playhead bar
        let barMesh = MeshResource.generateBox(width: 0.006, height: 0.34, depth: 1.4, cornerRadius: 0.002)
        var barMat = UnlitMaterial(color: .init(red: 0.35, green: 0.85, blue: 1.0, alpha: 0.72))
        barMat.blending = .transparent(opacity: .init(floatLiteral: 0.72))
        let playhead = ModelEntity(mesh: barMesh, materials: [barMat])
        playhead.name = "TimelinePlayhead"
        self.playheadEntity = playhead
        rootEntity.addChild(playhead)
    }

    @discardableResult
    public func update(snapshot: TimelineSnapshot, selectedSessionKey: String?,
                       enabledCategories: Set<TimelineEventCategory> = Set(TimelineEventCategory.allCases),
                       geometryRevision: Int) -> Bool {
        guard lastGeometryRevision != geometryRevision else {
            selectSession(key: selectedSessionKey)
            return false
        }
        lastGeometryRevision = geometryRevision
        lastTextRevision = nil
        textRenderTask?.cancel()
        self.currentSnapshot = snapshot
        ribbonsEntity.children.removeAll()
        ribbonPositions.removeAll()
        sessionBoxes.removeAll()

        let span = max(Double(snapshot.windowEnd - snapshot.windowStart), 1.0)
        let halfW = Self.worldWidthMeters * 0.5
        let markerStride = max(1, (snapshot.totalEvents + Self.maxEventMarkers - 1) / Self.maxEventMarkers)
        let hitTargetStride = max(1, (snapshot.sessions.count + Self.maxInteractiveRibbons - 1) / Self.maxInteractiveRibbons)

        // Group sessions by harness for batched LowLevelMesh per harness color (at most 6 draw calls!)
        var verticesByHarness: [String: [Vertex]] = [:]
        var indicesByHarness: [String: [UInt32]] = [:]

        // Event flash bars grouped by category (at most 6 draw calls!)
        var eventVertsByCat: [TimelineEventCategory: [Vertex]] = [:]
        var eventIdxByCat: [TimelineEventCategory: [UInt32]] = [:]

        for (sessionIndex, session) in snapshot.sessions.enumerated() {
            let x0Norm = Float(min(max(Double(session.startedAt - snapshot.windowStart) / span, 0), 1))
            let x1Norm = Float(min(max(Double(session.endedAt - snapshot.windowStart) / span, 0), 1))
            let x0 = x0Norm * Self.worldWidthMeters - halfW
            let x1 = max(x1Norm * Self.worldWidthMeters - halfW, x0 + 0.025)
            let width = x1 - x0
            let midX = (x0 + x1) * 0.5
            let zPos = laneDepth(session.zPosition, snapshot: snapshot)
            let y0: Float = 0
            let y1: Float = Self.ribbonHeightMeters

            ribbonPositions[session.key] = SIMD3<Float>(midX, y1 * 0.5, zPos)
            sessionBoxes[session.key, default: []].append((SIMD3<Float>(midX, y1 * 0.5, zPos), width))

            // Append ribbon quad (front + back) into harness batch
            let base = UInt32(verticesByHarness[session.harness]?.count ?? 0)
            verticesByHarness[session.harness, default: []].append(contentsOf: [
                Vertex(position: [x0, y0, zPos], normal: [0, 0, 1], uv: [0, 0]),
                Vertex(position: [x1, y0, zPos], normal: [0, 0, 1], uv: [1, 0]),
                Vertex(position: [x1, y1, zPos], normal: [0, 0, 1], uv: [1, 1]),
                Vertex(position: [x0, y1, zPos], normal: [0, 0, 1], uv: [0, 1])
            ])
            indicesByHarness[session.harness, default: []].append(contentsOf: [
                base, base + 1, base + 2, base, base + 2, base + 3,
                base, base + 2, base + 1, base, base + 3, base + 2
            ])

            // Render every enabled event, using original text lengths from the replica.
            var eligibleIndex = 0
            for ev in session.events {
                guard enabledCategories.contains(ev.category) else { continue }
                let shouldDraw = eligibleIndex.isMultiple(of: markerStride)
                eligibleIndex += 1
                guard shouldDraw else { continue }
                let exNorm = Float(min(max(Double(ev.ts - snapshot.windowStart) / span, 0), 1))
                let ex = exNorm * Self.worldWidthMeters - halfW
                let bw: Float = 0.004
                let bh = min(max(Float(log10(Double(max(ev.textLength, 10)))) * 0.055, 0.04), Self.ribbonHeightMeters * 0.92)
                let ez = zPos + 0.002

                let eBase = UInt32(eventVertsByCat[ev.category]?.count ?? 0)
                eventVertsByCat[ev.category, default: []].append(contentsOf: [
                    Vertex(position: [ex - bw, 0.005, ez], normal: [0, 0, 1], uv: [0, 0]),
                    Vertex(position: [ex + bw, 0.005, ez], normal: [0, 0, 1], uv: [1, 0]),
                    Vertex(position: [ex + bw, 0.005 + bh, ez], normal: [0, 0, 1], uv: [1, 1]),
                    Vertex(position: [ex - bw, 0.005 + bh, ez], normal: [0, 0, 1], uv: [0, 1])
                ])
                eventIdxByCat[ev.category, default: []].append(contentsOf: [eBase, eBase + 1, eBase + 2, eBase, eBase + 2, eBase + 3])
            }

            // Keep the physics scene bounded at long ranges. The session list remains complete.
            if sessionIndex.isMultiple(of: hitTargetStride) {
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
            }

        }

        // Parent/child links use the same packed tethers as the desktop store.
        for tether in snapshot.tethers {
            let x = Float(Double(tether.spawnTs - snapshot.windowStart) / span) * Self.worldWidthMeters - halfW
            let parentZ = laneDepth(tether.parentZ, snapshot: snapshot)
            let childZ = laneDepth(tether.childZ, snapshot: snapshot)
            let mesh = MeshResource.generateBox(width: 0.004, height: 0.004, depth: max(abs(childZ - parentZ), 0.004))
            let link = ModelEntity(mesh: mesh, materials: [UnlitMaterial(color: .white.withAlphaComponent(0.5))])
            link.position = [x, Self.ribbonHeightMeters * 0.5, (parentZ + childZ) * 0.5]
            ribbonsEntity.addChild(link)
        }

        // Visible axis endpoints make the spatial scale meaningful without opening the deck.
        for (timestamp, x) in [(snapshot.windowStart, -halfW), (snapshot.windowEnd, halfW)] {
            let title = Date(timeIntervalSince1970: Double(timestamp)).formatted(.dateTime.month().day().hour().minute())
            let mesh = MeshResource.generateText(title, extrusionDepth: 0.0001, font: .systemFont(ofSize: 0.035))
            let label = ModelEntity(mesh: mesh, materials: [UnlitMaterial(color: .white)])
            label.position = [x, -0.07, 0.02]
            ribbonsEntity.addChild(label)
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
        lastSelectionKey = nil
        selectSession(key: selectedSessionKey)
        return true
    }

    public func selectSession(key sessionKey: String?) {
        guard sessionKey != lastSelectionKey else { return }
        lastSelectionKey = sessionKey
        selectionEntity.children.removeAll()
        guard let sessionKey, let boxes = sessionBoxes[sessionKey] else { return }
        for box in boxes {
            let mesh = MeshResource.generateBox(width: box.width + 0.014,
                                                height: Self.ribbonHeightMeters + 0.014, depth: 0.004)
            var material = UnlitMaterial(color: .white)
            material.blending = .transparent(opacity: .init(floatLiteral: 0.35))
            let highlight = ModelEntity(mesh: mesh, materials: [material])
            highlight.position = box.position + SIMD3<Float>(0, 0, -0.003)
            selectionEntity.addChild(highlight)
        }
    }

    public func cancelTextRendering() {
        textRenderTask?.cancel()
        textRenderTask = nil
        lastTextRevision = nil
    }

    /// Renders a bounded set of complete-text planes perpendicular to the ribbons.
    public func updateTextPlanes(snapshot: TimelineSnapshot, panels: [TimelineTextPanel], revision: Int) {
        guard lastTextRevision != revision else { return }
        lastTextRevision = revision
        textRenderTask?.cancel()
        textPlanesEntity.children.removeAll()
        guard !panels.isEmpty else { return }
        let span = max(Double(snapshot.windowEnd - snapshot.windowStart), 1.0)
        let width: Float = 0.54
        let font = UIFont.systemFont(ofSize: 0.022)
        let textWidth = CGFloat(width - 0.04)
        var textJobs: [(plane: Entity, content: String, y: Float, height: CGFloat)] = []

        let laneBySession = Dictionary(snapshot.sessions.map { ($0.key, $0.zPosition) },
                                       uniquingKeysWith: { first, _ in first })
        for panel in panels {
            guard let lane = laneBySession[panel.sessionKey] else { continue }
            let x = Float(min(max(Double(panel.ts - snapshot.windowStart) / span, 0), 1))
                * Self.worldWidthMeters - Self.worldWidthMeters * 0.5
            let content = "\(panel.category.label) #\(panel.seq)\(panel.toolName.map { " · \($0)" } ?? "")\n\(panel.text)"
            var chunks: [(content: String, height: CGFloat)] = []
            var remaining = content[...]
            while !remaining.isEmpty {
                let end = remaining.index(remaining.startIndex, offsetBy: 1_024, limitedBy: remaining.endIndex)
                    ?? remaining.endIndex
                let chunk = String(remaining[..<end])
                remaining = remaining[end...]
                let bounds = (chunk as NSString).boundingRect(
                    with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: font], context: nil)
                chunks.append((chunk, bounds.height + 0.015))
            }
            let height = Float(max(chunks.reduce(0) { $0 + $1.height } + 0.08, 0.14))
            let rgb = panel.category.rgb
            let borderColor = UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
            let plane = Entity()
            plane.name = "text:\(panel.id)"
            plane.position = [x, Self.ribbonHeightMeters, laneDepth(lane, snapshot: snapshot)]
            plane.orientation = simd_quatf(angle: .pi / 2, axis: [0, 1, 0])

            let background = ModelEntity(
                mesh: .generateBox(width: width, height: height, depth: 0.002),
                materials: [UnlitMaterial(color: UIColor(white: 0.035, alpha: 0.95))])
            background.position = [width * 0.5, -height * 0.5, -0.002]
            plane.addChild(background)

            let edgeThickness: Float = 0.003
            for (edgeWidth, edgeHeight, edgeX, edgeY) in [
                (width, edgeThickness, width * 0.5, -edgeThickness * 0.5),
                (width, edgeThickness, width * 0.5, -height + edgeThickness * 0.5),
                (edgeThickness, height, edgeThickness * 0.5, -height * 0.5),
                (edgeThickness, height, width - edgeThickness * 0.5, -height * 0.5)
            ] {
                let edge = ModelEntity(mesh: .generateBox(width: edgeWidth, height: edgeHeight, depth: 0.004),
                                       materials: [UnlitMaterial(color: borderColor)])
                edge.position = [edgeX, edgeY, 0.001]
                plane.addChild(edge)
            }

            var y: Float = -0.04
            for chunk in chunks {
                textJobs.append((plane, chunk.content, y, chunk.height))
                y -= Float(chunk.height)
            }
            textPlanesEntity.addChild(plane)
        }
        textRenderTask = Task { @MainActor in
            for job in textJobs {
                guard !Task.isCancelled else { return }
                let text = ModelEntity(
                    mesh: .generateText(job.content, extrusionDepth: 0.0001, font: font,
                                        containerFrame: CGRect(x: 0, y: 0, width: textWidth, height: job.height),
                                        alignment: .left, lineBreakMode: .byWordWrapping),
                    materials: [UnlitMaterial(color: .white)])
                text.position = [0.02, job.y, 0.004]
                job.plane.addChild(text)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// Updates the glowing playhead position from the shared playback clock.
    public func updatePlayhead(normalized: Double) {
        let clamped = Float(min(max(normalized, 0.0), 1.0))
        let x = clamped * Self.worldWidthMeters - Self.worldWidthMeters * 0.5
        playheadEntity.position = SIMD3<Float>(x, Self.ribbonHeightMeters * 0.5, 0)
    }

    /// Fit every packed lane into a reachable room depth, including large archives.
    private func laneDepth(_ position: Float, snapshot: TimelineSnapshot) -> Float {
        let span = max(snapshot.maxZ - snapshot.minZ, 1)
        return -(position - snapshot.minZ) / span * 1.2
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
