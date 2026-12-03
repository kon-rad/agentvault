#if os(macOS)
import Foundation
import Metal
import MetalKit
import simd
import AgentVaultCore

// MARK: - GPU Struct Layouts (Must match TimelineShaderSource exactly)

private struct GPUFrameUniforms {
    var viewProj: simd_float4x4
    var cameraPos: SIMD3<Float>
    var playheadX: Float
    var ribbonHeight: Float
    var timeNow: Float
    var playheadActive: Float
    var flashDecay: Float
}

private struct GPULineVertex {
    var position: SIMD3<Float>
    var color: SIMD4<Float>
}

private struct GPURibbonUniform {
    var xStart: Float
    var xEnd: Float
    var zPos: Float
    var height: Float
    var harnessColor: SIMD4<Float>
    var hasTexture: Float
    var isSelected: Float
    var isHovered: Float
    var pad: Float = 0
}

private struct GPUEventInstance {
    var xPos: Float
    var zPos: Float
    var halfWidth: Float
    var heightFrac: Float
    var color: SIMD4<Float>
    var yOffset: Float
    var sideSign: Float
    var pad0: Float = 0
    var pad1: Float = 0
}

private struct GPUPlaneVertex {
    var position: SIMD3<Float>
    var uv: SIMD2<Float>
}

/// High-performance Metal 3D renderer for the AgentVault horizontal time-spanning ribbon wall.
/// - Zero-compute playback: updates only `playheadX` uniform per frame.
/// - Instanced event flashes: 1 draw call for all events across all sessions.
/// - Tier-2 zoom text: lazy CoreText LRU textures for the closest ribbons only.
@MainActor
public final class TimelineMetalRenderer: NSObject, MTKViewDelegate {
    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue

    private var linePipeline: MTLRenderPipelineState!
    private var ribbonPipeline: MTLRenderPipelineState!
    private var eventPipeline: MTLRenderPipelineState!
    private var planePipeline: MTLRenderPipelineState!
    private var depthStencilReadWrite: MTLDepthStencilState!
    private var depthStencilReadOnly: MTLDepthStencilState!
    private var samplerState: MTLSamplerState!
    private var fallbackTexture: MTLTexture!

    // Scene geometry constants
    public let worldLengthX: Float = 84.0
    public let ribbonHeightY: Float = 3.2

    // Live state
    public var camera = TimelineCamera()
    public var playback: TimelinePlayback
    public private(set) var snapshot: TimelineSnapshot = .empty
    public var enabledCategories: Set<TimelineEventCategory> = Set(TimelineEventCategory.allCases)
    public var enabledHarnesses: Set<String> = Set(HarnessKind.allCases.map(\.rawValue))
    public var hoveredSessionKey: String?
    public var selectedSessionKey: String?
    public var onCameraChanged: (() -> Void)?

    private let tileCache: TranscriptTileCache
    private weak var boundView: MTKView?

    // Static GPU buffers rebuilt only when `snapshot` or category filter changes (never during playback!)
    private var lineBuffer: MTLBuffer?
    private var lineVertexCount: Int = 0
    private var eventBuffer: MTLBuffer?
    private var eventInstanceCount: Int = 0

    // Cached session world bounds for fast ray-plane picking & Tier-2 LOD distance checks
    private struct RibbonBounds {
        let session: TimelineSession
        let xStart: Float
        let xEnd: Float
        let zPos: Float
    }
    private var ribbonBounds: [RibbonBounds] = []

    public init?(store: TimelineStore, playback: TimelinePlayback) {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            return nil
        }
        self.device = dev
        self.commandQueue = queue
        self.playback = playback

        var readyHook: (() -> Void)?
        self.tileCache = TranscriptTileCache(device: dev, store: store, maxTiles: 24) {
            readyHook?()
        }
        super.init()
        readyHook = { [weak self] in
            self?.boundView?.needsDisplay = true
        }
        setupPipelines()
    }

    public func attach(to view: MTKView) {
        self.boundView = view
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColor(red: 0.035, green: 0.042, blue: 0.062, alpha: 1.0)
        view.preferredFramesPerSecond = 60
        view.delegate = self
    }

    public func invalidateDisplay() {
        boundView?.needsDisplay = true
    }

    public func updateSnapshot(_ newSnapshot: TimelineSnapshot, resetCamera: Bool = false) {
        self.snapshot = newSnapshot
        tileCache.clear()
        rebuildStaticBuffers()
        if resetCamera {
            camera.resetOverview(minZ: newSnapshot.minZ, maxZ: newSnapshot.maxZ)
        }
        boundView?.needsDisplay = true
    }

    public func updateCategoryFilter(_ categories: Set<TimelineEventCategory>) {
        self.enabledCategories = categories
        rebuildEventBuffer()
        boundView?.needsDisplay = true
    }

    public func updateHarnessFilter(_ harnesses: Set<String>) {
        self.enabledHarnesses = harnesses
        rebuildStaticBuffers()
        boundView?.needsDisplay = true
    }

    public func focusOnSession(_ sessionKey: String) {
        guard let rb = ribbonBounds.first(where: { $0.session.key == sessionKey }) else { return }
        let midX = (rb.xStart + rb.xEnd) * 0.5
        let spanX = max(rb.xEnd - rb.xStart, 2.0)
        camera.focus(x: midX, y: ribbonHeightY * 0.5, z: rb.zPos, distance: min(max(spanX * 0.9, 5.5), 16.0))
        selectedSessionKey = sessionKey
        boundView?.needsDisplay = true
    }

    public func worldX(for timestamp: Double) -> Float {
        let span = max(1.0, Double(snapshot.windowEnd - snapshot.windowStart))
        let norm = (timestamp - Double(snapshot.windowStart)) / span
        return Float(norm) * worldLengthX - worldLengthX * 0.5
    }

    public func timestamp(for worldX: Float) -> Int64 {
        let span = max(1.0, Double(snapshot.windowEnd - snapshot.windowStart))
        let norm = Double((worldX + worldLengthX * 0.5) / worldLengthX)
        return snapshot.windowStart + Int64(norm * span)
    }

    // MARK: - Ray-Plane Hit Testing

    public func pick(ndcX: Float, ndcY: Float, aspect: Float) -> TimelineSelection? {
        let ray = camera.ray(ndcX: ndcX, ndcY: ndcY, aspect: aspect)
        var bestT: Float = .greatestFiniteMagnitude
        var bestRibbon: RibbonBounds?
        var bestHitX: Float = 0

        for rb in ribbonBounds {
            // Intersect ray with plane z = rb.zPos
            let denom = ray.direction.z
            if abs(denom) < 1e-5 { continue }
            let t = (rb.zPos - ray.origin.z) / denom
            if t <= 0 || t >= bestT { continue }
            let hit = ray.origin + ray.direction * t
            if hit.x >= rb.xStart - 0.15 && hit.x <= rb.xEnd + 0.15 && hit.y >= 0 && hit.y <= ribbonHeightY {
                bestT = t
                bestRibbon = rb
                bestHitX = hit.x
            }
        }

        guard let rb = bestRibbon else { return nil }
        let hitTs = timestamp(for: bestHitX)

        // Find nearest event in this session to `hitTs`
        var nearestEv: TimelineEvent?
        var nearestDist: Int64 = .max
        for ev in rb.session.events where enabledCategories.contains(ev.category) {
            let d = abs(ev.ts - hitTs)
            if d < nearestDist {
                nearestDist = d
                nearestEv = ev
            }
        }

        return TimelineSelection(
            sessionKey: rb.session.key,
            sessionTitle: rb.session.title,
            harness: rb.session.harness,
            eventSeq: nearestEv?.seq,
            eventTs: nearestEv?.ts ?? hitTs,
            category: nearestEv?.category,
            toolName: nearestEv?.toolName,
            snippet: nil
        )
    }

    // MARK: - Pipeline Setup

    private func setupPipelines() {
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: TimelineShaderSource.msl, options: nil)
        } catch {
            fatalError("AgentVaultTimeline: Failed to compile Metal shaders: \(error)")
        }

        func makeAlphaPipeline(vertex: String, fragment: String) -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: vertex)
            desc.fragmentFunction = library.makeFunction(name: fragment)
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            desc.depthAttachmentPixelFormat = .depth32Float
            return try! device.makeRenderPipelineState(descriptor: desc)
        }

        linePipeline = makeAlphaPipeline(vertex: "line_vertex", fragment: "line_fragment")
        ribbonPipeline = makeAlphaPipeline(vertex: "ribbon_vertex", fragment: "ribbon_fragment")
        eventPipeline = makeAlphaPipeline(vertex: "event_vertex", fragment: "event_fragment")
        planePipeline = makeAlphaPipeline(vertex: "plane_vertex", fragment: "plane_fragment")

        let dRW = MTLDepthStencilDescriptor()
        dRW.depthCompareFunction = .lessEqual
        dRW.isDepthWriteEnabled = true
        depthStencilReadWrite = device.makeDepthStencilState(descriptor: dRW)

        let dRO = MTLDepthStencilDescriptor()
        dRO.depthCompareFunction = .lessEqual
        dRO.isDepthWriteEnabled = false
        depthStencilReadOnly = device.makeDepthStencilState(descriptor: dRO)

        let samp = MTLSamplerDescriptor()
        samp.minFilter = .linear
        samp.magFilter = .linear
        samp.sAddressMode = .clampToEdge
        samp.tAddressMode = .clampToEdge
        samplerState = device.makeSamplerState(descriptor: samp)

        // 1x1 transparent fallback texture when a ribbon is in Macro/Meso LOD
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        td.usage = [.shaderRead]
        fallbackTexture = device.makeTexture(descriptor: td)
        var zero: UInt32 = 0
        fallbackTexture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 4)
    }

    // MARK: - Static Geometry Builders

    private func rebuildStaticBuffers() {
        let visibleSessions = snapshot.sessions.filter { s in
            enabledHarnesses.contains(s.harness) || !HarnessKind.allCases.map(\.rawValue).contains(s.harness)
        }
        let visibleKeys = Set(visibleSessions.map(\.key))
        ribbonBounds = visibleSessions.map { s in
            let x0 = worldX(for: Double(max(s.startedAt, snapshot.windowStart)))
            let rawX1 = worldX(for: Double(min(s.endedAt, snapshot.windowEnd)))
            let x1 = max(rawX1, x0 + 0.35) // Minimum visible sliver for very short sessions
            return RibbonBounds(session: s, xStart: x0, xEnd: x1, zPos: s.zPosition)
        }

        // Build ground grid, center X-axis time spine, tick marks, and Z-axis subagent tethers
        var lines: [GPULineVertex] = []
        let halfX = worldLengthX * 0.5
        let minZ = min(snapshot.minZ - 4.0, -8.0)
        let maxZ = max(snapshot.maxZ + 4.0, 8.0)

        // Center X-axis time spine (bright cyan)
        let spineColor = SIMD4<Float>(0.35, 0.85, 1.0, 0.96)
        lines.append(GPULineVertex(position: SIMD3<Float>(-halfX, 0.02, 0), color: spineColor))
        lines.append(GPULineVertex(position: SIMD3<Float>(halfX, 0.02, 0), color: spineColor))

        // Y-axis vertical reference post at left origin (-halfX, 0..ribbonHeight+1.2, 0) (bright green)
        let yAxisColor = SIMD4<Float>(0.35, 0.95, 0.55, 0.92)
        lines.append(GPULineVertex(position: SIMD3<Float>(-halfX, 0.0, 0), color: yAxisColor))
        lines.append(GPULineVertex(position: SIMD3<Float>(-halfX, ribbonHeightY + 1.2, 0), color: yAxisColor))

        // Z-axis session lane axis at left origin (-halfX, 0.02, minZ..maxZ) (warm amber)
        let zAxisColor = SIMD4<Float>(1.0, 0.72, 0.28, 0.92)
        lines.append(GPULineVertex(position: SIMD3<Float>(-halfX, 0.02, minZ), color: zAxisColor))
        lines.append(GPULineVertex(position: SIMD3<Float>(-halfX, 0.02, maxZ), color: zAxisColor))

        // Time tick marks across Z (12 major divisions)
        let tickCount = 12
        let gridColor = SIMD4<Float>(0.22, 0.27, 0.36, 0.28)
        let tickColor = SIMD4<Float>(0.48, 0.72, 0.92, 0.55)
        for i in 0...tickCount {
            let x = -halfX + Float(i) / Float(tickCount) * worldLengthX
            lines.append(GPULineVertex(position: SIMD3<Float>(x, 0.0, minZ), color: gridColor))
            lines.append(GPULineVertex(position: SIMD3<Float>(x, 0.0, maxZ), color: gridColor))
            // Center spine tick
            lines.append(GPULineVertex(position: SIMD3<Float>(x, 0.02, -0.45), color: tickColor))
            lines.append(GPULineVertex(position: SIMD3<Float>(x, 0.02, 0.45), color: tickColor))
        }

        // Z-axis lane guide rails
        let distinctZs = Set(snapshot.sessions.map(\.zPosition))
        let laneGuideColor = SIMD4<Float>(0.24, 0.28, 0.38, 0.22)
        for z in distinctZs {
            lines.append(GPULineVertex(position: SIMD3<Float>(-halfX, 0.0, z), color: laneGuideColor))
            lines.append(GPULineVertex(position: SIMD3<Float>(halfX, 0.0, z), color: laneGuideColor))
        }

        // Subagent Z-axis tethers connecting parentZ <-> childZ at spawnTs
        for tether in snapshot.tethers where visibleKeys.contains(tether.parentKey) && visibleKeys.contains(tether.childKey) {
            let x = worldX(for: Double(tether.spawnTs))
            let rgb = TimelineHarnessPalette.rgb(for: tether.harness)
            let tCol = SIMD4<Float>(min(rgb.x * 1.25, 1), min(rgb.y * 1.25, 1), min(rgb.z * 1.25, 1), 0.95)
            let yBeam: Float = 0.28
            // Horizontal Z-bridge
            lines.append(GPULineVertex(position: SIMD3<Float>(x, yBeam, tether.parentZ), color: tCol))
            lines.append(GPULineVertex(position: SIMD3<Float>(x, yBeam, tether.childZ), color: tCol))
            // Vertical anchor ticks at parent & child
            lines.append(GPULineVertex(position: SIMD3<Float>(x, 0.0, tether.parentZ), color: tCol))
            lines.append(GPULineVertex(position: SIMD3<Float>(x, yBeam + 0.35, tether.parentZ), color: tCol))
            lines.append(GPULineVertex(position: SIMD3<Float>(x, 0.0, tether.childZ), color: tCol))
            lines.append(GPULineVertex(position: SIMD3<Float>(x, yBeam + 0.35, tether.childZ), color: tCol))
        }

        lineVertexCount = lines.count
        if !lines.isEmpty {
            lineBuffer = device.makeBuffer(
                bytes: lines,
                length: MemoryLayout<GPULineVertex>.stride * lines.count,
                options: .storageModeShared
            )
        } else {
            lineBuffer = nil
        }

        rebuildEventBuffer()
    }

    private func rebuildEventBuffer() {
        var instances: [GPUEventInstance] = []
        instances.reserveCapacity(snapshot.totalEvents * 2)

        for rb in ribbonBounds {
            let s = rb.session
            let evs = s.events
            guard !evs.isEmpty else { continue }

            // Deterministic sub-second stagger when multiple events share the same integer second
            var lastTs: Int64 = -1
            var sameSecCount = 0

            for ev in evs {
                guard enabledCategories.contains(ev.category) else { continue }
                if ev.ts == lastTs {
                    sameSecCount += 1
                } else {
                    lastTs = ev.ts
                    sameSecCount = 0
                }
                let staggeredTs = Double(ev.ts) + Double(sameSecCount) * 0.08
                let x = min(max(worldX(for: staggeredTs), rb.xStart + 0.05), rb.xEnd - 0.05)
                let rgb = ev.category.rgb
                let col = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 1.0)
                let lenFactor = min(max(Float(log10(Double(max(ev.textLength, 10)))) / 4.2, 0.25), 1.0)
                let hw: Float = ev.category == .error ? 0.075 : 0.048

                // Front face & back face so ribbons look vibrant from any orbit angle
                instances.append(GPUEventInstance(
                    xPos: x,
                    zPos: rb.zPos,
                    halfWidth: hw,
                    heightFrac: lenFactor,
                    color: col,
                    yOffset: 0.0,
                    sideSign: 1.0
                ))
                instances.append(GPUEventInstance(
                    xPos: x,
                    zPos: rb.zPos,
                    halfWidth: hw,
                    heightFrac: lenFactor,
                    color: col,
                    yOffset: 0.0,
                    sideSign: -1.0
                ))
            }
        }

        eventInstanceCount = instances.count
        if !instances.isEmpty {
            eventBuffer = device.makeBuffer(
                bytes: instances,
                length: MemoryLayout<GPUEventInstance>.stride * instances.count,
                options: .storageModeShared
            )
        } else {
            eventBuffer = nil
        }
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        let currentTs = playback.advanceFrame()
        let playheadX = worldX(for: currentTs)
        let aspect = Float(max(view.drawableSize.width, 1) / max(view.drawableSize.height, 1))
        let vp = camera.viewProjectionMatrix(aspect: aspect)
        let camPos = camera.position

        var uniforms = GPUFrameUniforms(
            viewProj: vp,
            cameraPos: camPos,
            playheadX: playheadX,
            ribbonHeight: ribbonHeightY,
            timeNow: Float(CFAbsoluteTimeGetCurrent().truncatingRemainder(dividingBy: 10000)),
            playheadActive: playback.isPlaying ? 1.0 : 0.6,
            flashDecay: 1.85
        )

        // Pass 1: Grid, X-axis center spine, and Z-axis subagent tethers
        if let lineBuffer, lineVertexCount > 0 {
            enc.setRenderPipelineState(linePipeline)
            enc.setDepthStencilState(depthStencilReadWrite)
            enc.setVertexBuffer(lineBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<GPUFrameUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: lineVertexCount)
        }

        // Sort back-to-front for clean alpha blending
        var sortedByDepth: [(RibbonBounds, Float)] = ribbonBounds.map { rb in
            let mid = SIMD3<Float>((rb.xStart + rb.xEnd) * 0.5, ribbonHeightY * 0.5, rb.zPos)
            return (rb, length(camPos - mid))
        }
        sortedByDepth.sort { $0.1 > $1.1 }

        // Pass 2: Horizontal time-spanning ribbon walls with harness borders (no text — vertical event bars only)
        enc.setRenderPipelineState(ribbonPipeline)
        enc.setDepthStencilState(depthStencilReadWrite)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<GPUFrameUniforms>.stride, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<GPUFrameUniforms>.stride, index: 0)
        enc.setFragmentSamplerState(samplerState, index: 0)
        enc.setFragmentTexture(fallbackTexture, index: 0)

        for (rb, _) in sortedByDepth {
            let rgb = TimelineHarnessPalette.rgb(for: rb.session.harness)
            var ru = GPURibbonUniform(
                xStart: rb.xStart,
                xEnd: rb.xEnd,
                zPos: rb.zPos,
                height: ribbonHeightY,
                harnessColor: SIMD4<Float>(rgb.x, rgb.y, rgb.z, 1.0),
                hasTexture: 0.0,
                isSelected: rb.session.key == selectedSessionKey ? 1.0 : 0.0,
                isHovered: rb.session.key == hoveredSessionKey ? 1.0 : 0.0
            )
            enc.setVertexBytes(&ru, length: MemoryLayout<GPURibbonUniform>.stride, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        // Pass 3: Instanced Event Flash Stripes (1 draw call for all events!)
        if let eventBuffer, eventInstanceCount > 0 {
            enc.setRenderPipelineState(eventPipeline)
            enc.setDepthStencilState(depthStencilReadOnly)
            enc.setVertexBuffer(eventBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<GPUFrameUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: eventInstanceCount)
        }

        // Pass 4: Translucent Playhead Sweep Plane at x = playheadX
        let minZ = min(snapshot.minZ - 3.0, -6.0)
        let maxZ = max(snapshot.maxZ + 3.0, 6.0)
        let planeTop = ribbonHeightY + 0.65
        var planeVerts: [GPUPlaneVertex] = [
            GPUPlaneVertex(position: SIMD3<Float>(playheadX, 0, minZ), uv: SIMD2<Float>(0, 0)),
            GPUPlaneVertex(position: SIMD3<Float>(playheadX, 0, maxZ), uv: SIMD2<Float>(1, 0)),
            GPUPlaneVertex(position: SIMD3<Float>(playheadX, planeTop, maxZ), uv: SIMD2<Float>(1, 1)),
            GPUPlaneVertex(position: SIMD3<Float>(playheadX, 0, minZ), uv: SIMD2<Float>(0, 0)),
            GPUPlaneVertex(position: SIMD3<Float>(playheadX, planeTop, maxZ), uv: SIMD2<Float>(1, 1)),
            GPUPlaneVertex(position: SIMD3<Float>(playheadX, planeTop, minZ), uv: SIMD2<Float>(0, 1))
        ]
        enc.setRenderPipelineState(planePipeline)
        enc.setDepthStencilState(depthStencilReadOnly)
        enc.setVertexBytes(&planeVerts, length: MemoryLayout<GPUPlaneVertex>.stride * planeVerts.count, index: 0)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<GPUFrameUniforms>.stride, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

        enc.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
#endif
