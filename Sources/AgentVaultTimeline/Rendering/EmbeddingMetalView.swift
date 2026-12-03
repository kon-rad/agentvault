#if os(macOS)
import AppKit
import MetalKit
import simd

struct EmbeddingGroupCaption: Sendable {
    let title: String
    let center: SIMD3<Float>
}

private final class GroupLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct PassageInstance {
    var position: SIMD4<Float>
    var color: SIMD4<Float>
}

private struct PassageUniforms {
    var matrix: simd_float4x4
    var radiusNDC: SIMD2<Float>
    var hovered: UInt32
    var selected: UInt32
}

private let passageShader = """
#include <metal_stdlib>
using namespace metal;
struct Instance { float4 position; float4 color; };
struct Uniforms { float4x4 matrix; float2 radius; uint hovered; uint selected; };
struct Vertex { float4 position [[position]]; float2 local; float4 color; float highlight; };
vertex Vertex passageVertex(uint v [[vertex_id]], uint i [[instance_id]],
                            constant Uniforms &u [[buffer(0)]], device const Instance *points [[buffer(1)]]) {
    constexpr float2 corners[] = {{-1,-1}, {1,-1}, {-1,1}, {1,1}};
    float4 p = u.matrix * points[i].position;
    // Cull the same clipped centers as the CPU picker (including their protruding rims).
    bool clipped = p.w <= 0 || abs(p.x) > p.w || abs(p.y) > p.w || p.z < 0 || p.z > p.w;
    float2 corner = corners[v];
    p.xy += corner * u.radius * p.w;
    if (clipped) p = float4(2,2,2,1);
    return {p, corner, points[i].color, float(i == u.hovered || i == u.selected)};
}
fragment float4 passageFragment(Vertex p [[stage_in]]) {
    float d = dot(p.local,p.local);
    if (d > 1) discard_fragment();
    return p.highlight > 0 && d > 0.35 ? float4(1) : p.color;
}
struct ConnectionVertex { float4 position [[position]]; };
vertex ConnectionVertex connectionVertex(uint v [[vertex_id]], constant Uniforms &u [[buffer(0)]],
                               device const Instance *points [[buffer(1)]],
                               constant uint *targets [[buffer(2)]]) {
    uint index = (v % 2 == 0) ? u.selected : targets[v / 2];
    return { u.matrix * points[index].position };
}
fragment float4 connectionFragment(constant float4 &color [[buffer(0)]]) {
    return color;
}
"""

@MainActor
final class EmbeddingMetalView: MTKView, MTKViewDelegate {
    var camera = TimelineCamera()
    var onSelect: (([Int64]) -> Void)?
    var onWindowClose: (() -> Void)?
    var selectedID: Int64? { didSet { if oldValue != selectedID { needsDisplay = true } } }
    var neighborIDs: [Int64] = [] { didSet { if oldValue != neighborIDs { needsDisplay = true } } }
    var comparedID: Int64? { didSet { if oldValue != comparedID { needsDisplay = true } } }

    // Indices address this frame's visible instance buffer, including after a filter or sync.
    func visibleNeighborIndices() -> [UInt32] {
        guard let selectedID, indices[selectedID] != nil else { return [] }
        return neighborIDs.compactMap { indices[$0] }
    }

    private var connectionPipeline: MTLRenderPipelineState?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var depthState: MTLDepthStencilState?
    private var instances: MTLBuffer?
    private var points: [EmbeddingCanvasPoint] = []
    private var indices: [Int64: UInt32] = [:]
    private var grid = EmbeddingPickGrid()
    private var gridSize: CGSize = .zero
    private var dirtyGrid = true
    private var firstFitPending = true
    private var hoveredID: Int64?
    private var hoverPoint: CGPoint?
    private var pendingSelect: CGPoint?
    private var tracking: NSTrackingArea?
    private var dragOrigin: CGPoint?
    private var lastDrag: CGPoint?
    private var moved = false
    private let handController = HandCameraController()
    private var closeObserver: NSObjectProtocol?
    private var offscreenColor: MTLTexture?
    private var offscreenDepth: MTLTexture?
    private var groupLabels: [(center: SIMD3<Float>, label: GroupLabel)] = []
    private var failureLabel: NSTextField?

    override init(frame: CGRect, device: MTLDevice?) {
        super.init(frame: frame, device: device)
        camera.distanceLimits = 0.008...100_000
        camera.nearZ = 0.001
        depthStencilPixelFormat = .depth32Float
        clearColor = MTLClearColor(red: 0.036, green: 0.046, blue: 0.064, alpha: 1)
        enableSetNeedsDisplay = true
        isPaused = true
        delegate = self
        do {
            guard let device, let commandQueue = device.makeCommandQueue() else {
                throw RenderError.unavailable
            }
            queue = commandQueue
            let library = try device.makeLibrary(source: passageShader, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "passageVertex")
            desc.fragmentFunction = library.makeFunction(name: "passageFragment")
            desc.colorAttachments[0].pixelFormat = colorPixelFormat
            desc.depthAttachmentPixelFormat = depthStencilPixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
            desc.vertexFunction = library.makeFunction(name: "connectionVertex")
            desc.fragmentFunction = library.makeFunction(name: "connectionFragment")
            connectionPipeline = try device.makeRenderPipelineState(descriptor: desc)
            let depth = MTLDepthStencilDescriptor()
            depth.depthCompareFunction = .lessEqual
            depth.isDepthWriteEnabled = true
            depthState = device.makeDepthStencilState(descriptor: depth)
        } catch { showFailure(error) }
    }
    required init(coder: NSCoder) { fatalError("Use init(frame:device:)") }

    private enum RenderError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Metal is unavailable for this view." }
    }
    private func showFailure(_ error: Error) {
        guard failureLabel == nil else { return }
        let label = NSTextField(wrappingLabelWithString: error.localizedDescription)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     label.centerYAnchor.constraint(equalTo: centerYAnchor)])
        failureLabel = label
    }

    func replacePoints(_ newPoints: [EmbeddingCanvasPoint]) {
        points = newPoints
        indices.removeAll(keepingCapacity: true)
        var colors: [String: SIMD4<Float>] = [:]
        var items: [PassageInstance] = []
        items.reserveCapacity(points.count)
        for (i, p) in points.enumerated() {
            indices[p.id] = UInt32(i)
            let color = colors[p.harness] ?? SIMD4(TimelineHarnessPalette.rgb(for: p.harness), 1)
            colors[p.harness] = color
            items.append(PassageInstance(position: SIMD4(p.position, 1), color: color))
        }
        instances = items.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress, !raw.isEmpty else { return nil }
            return device?.makeBuffer(bytes: ptr, length: raw.count, options: .storageModeShared)
        }
        dirtyGrid = true
        if firstFitPending { fitAll() }
        needsDisplay = true
    }

    func replaceCaptions(_ captions: [EmbeddingGroupCaption]) {
        for entry in groupLabels { entry.label.removeFromSuperview() }
        groupLabels = captions.map { caption in
            let label = GroupLabel(labelWithString: caption.title)
            label.textColor = .white
            label.backgroundColor = NSColor.black.withAlphaComponent(0.72)
            label.drawsBackground = true
            label.font = .systemFont(ofSize: 11, weight: .medium)
            label.sizeToFit()
            addSubview(label)
            return (caption.center, label)
        }
        needsDisplay = true
    }

    private func positionCaptions() {
        guard !groupLabels.isEmpty else { return }
        let projection = matrix
        for (center, label) in groupLabels {
            let clip = projection * SIMD4(center, 1)
            let visible = clip.w > 0 && clip.z >= 0 && clip.z <= clip.w
                && abs(clip.x) <= clip.w && abs(clip.y) <= clip.w
            label.isHidden = !visible
            if visible {
                let x = CGFloat(1 + clip.x / clip.w) * bounds.width / 2
                let y = CGFloat(1 + clip.y / clip.w) * bounds.height / 2
                label.setFrameOrigin(NSPoint(x: x - label.frame.width / 2, y: y + 10))
            }
        }
    }

    func fitAll() {
        guard let first = points.first, bounds.width > 1, bounds.height > 1 else { return }
        var lo = first.position, hi = first.position
        for p in points { lo = simd_min(lo, p.position); hi = simd_max(hi, p.position) }
        camera.target = (lo + hi) / 2
        let radius = max(simd_length(hi - lo) / 2, 0.025)
        let halfAngle = atan(tan(camera.fovY / 2) * min(1, Float(bounds.width / bounds.height)))
        camera.distance = 1.08 * radius / sin(halfAngle)
        firstFitPending = false
        cameraChanged()
    }

    func cameraChanged() {
        camera.farZ = max(600, camera.distance * 4)
        camera.nearZ = max(0.0001, camera.distance / 4096)
        dirtyGrid = true
        needsDisplay = true
    }

    private var matrix: simd_float4x4 {
        camera.viewProjectionMatrix(aspect: Float(bounds.width / max(bounds.height, 1)))
    }

    func pick(at point: CGPoint) -> [Int64] {
        if dirtyGrid || gridSize != bounds.size {
            grid.rebuild(points: points, matrix: matrix, size: bounds.size)
            dirtyGrid = false
            gridSize = bounds.size
        }
        return grid.pick(at: point)
    }

    func draw(in view: MTKView) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        if firstFitPending { fitAll() }
        positionCaptions()
        if let point = pendingSelect {
            pendingSelect = nil
            let hits = pick(at: point)
            hoveredID = hits.first
            onSelect?(hits)
        } else {
            hoveredID = hoverPoint.flatMap { pick(at: $0).first }
        }
        guard let descriptor = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        do {
            let command = try encode(descriptor)
            command.present(drawable)
            command.commit()
        } catch { showFailure(error) }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        dirtyGrid = true
        if firstFitPending { fitAll() }
        needsDisplay = true
    }

    private func encode(_ descriptor: MTLRenderPassDescriptor) throws -> MTLCommandBuffer {
        guard let command = queue?.makeCommandBuffer(), let pipeline, let depthState,
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { throw RenderError.unavailable }
        if let instances, !points.isEmpty {
            let diameter = 2 * EmbeddingPickGrid.radius
            var uniforms = PassageUniforms(matrix: matrix,
                 radiusNDC: SIMD2(diameter / Float(bounds.width), diameter / Float(bounds.height)),
                 hovered: hoveredID.flatMap { indices[$0] } ?? .max,
                 selected: selectedID.flatMap { indices[$0] } ?? .max)
            encoder.setDepthStencilState(depthState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<PassageUniforms>.stride, index: 0)
            encoder.setVertexBuffer(instances, offset: 0, index: 1)
            if uniforms.selected != .max, let connectionPipeline {
                let comparedIndex = comparedID.flatMap { indices[$0] }
                let targets = comparedIndex.map { [$0] } ?? visibleNeighborIndices()
                if !targets.isEmpty {
                    var color = comparedIndex == nil ? SIMD4<Float>(0.34, 0.62, 0.78, 1) : SIMD4<Float>(1, 0.73, 0.28, 1)
                    encoder.setRenderPipelineState(connectionPipeline)
                    targets.withUnsafeBytes { bytes in
                        encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 2)
                    }
                    encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: targets.count * 2)
                }
            }
            encoder.setRenderPipelineState(pipeline)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: points.count)
            // Equal-depth coincident discs share a depth value. Paint their active rim last.
            for index in [uniforms.selected, uniforms.hovered] where index != .max {
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                       instanceCount: 1, baseInstance: Int(index))
            }
        }
        encoder.endEncoding()
        return command
    }

    /// Benchmarks the live instance buffer and pipeline with completed GPU work and no display-link throttling.
    func renderOffscreenAndWait() throws {
        let w = max(1, Int(drawableSize.width)), h = max(1, Int(drawableSize.height))
        if offscreenColor?.width != w || offscreenColor?.height != h {
            func texture(_ format: MTLPixelFormat) -> MTLTexture? {
                let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
                desc.usage = .renderTarget
                desc.storageMode = .private
                return device?.makeTexture(descriptor: desc)
            }
            offscreenColor = texture(colorPixelFormat)
            offscreenDepth = texture(depthStencilPixelFormat)
        }
        guard let offscreenColor, let offscreenDepth else { throw RenderError.unavailable }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = offscreenColor
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clearColor
        pass.depthAttachment.texture = offscreenDepth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        let command = try encode(pass)
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        super.viewWillMove(toWindow: newWindow)
        if let newWindow {
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                object: newWindow, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.onWindowClose?() }
                }
        }
    }

    override var acceptsFirstResponder: Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    private func location(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }
    private func hover(at point: CGPoint?) { hoverPoint = point; needsDisplay = true }
    private func select(at point: CGPoint) { pendingSelect = point; hover(at: point) }

    override func mouseMoved(with event: NSEvent) { hover(at: location(event)) }
    override func mouseExited(with event: NSEvent) { hover(at: nil) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragOrigin = location(event)
        lastDrag = dragOrigin
        moved = false
    }
    override func mouseDragged(with event: NSEvent) {
        drag(event, pan: !event.modifierFlags.intersection([.shift, .option]).isEmpty)
    }
    private func drag(_ event: NSEvent, pan: Bool) {
        let point = location(event)
        guard let origin = dragOrigin, let last = lastDrag else { return }
        moved = moved || hypot(point.x - origin.x, point.y - origin.y) >= 4
        guard moved else { return }
        let dx = Float(point.x - last.x), dy = Float(last.y - point.y)
        if pan { camera.pan(deltaX: dx, deltaY: dy) }
        else { camera.orbit(deltaX: dx, deltaY: dy) }
        lastDrag = point
        hover(at: point)
        cameraChanged()
    }
    override func mouseUp(with event: NSEvent) {
        if let origin = dragOrigin, !moved {
            let end = location(event)
            if hypot(end.x - origin.x, end.y - origin.y) < 4 { select(at: end) }
        }
        dragOrigin = nil
        lastDrag = nil
    }
    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func rightMouseDragged(with event: NSEvent) { drag(event, pan: true) }
    override func rightMouseUp(with event: NSEvent) { dragOrigin = nil; lastDrag = nil }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) {
            camera.pan(deltaX: Float(event.scrollingDeltaX) * 0.8, deltaY: Float(event.scrollingDeltaY) * 0.8)
        } else {
            camera.zoom(delta: Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.18 : 1))
        }
        cameraChanged()
    }
    override func magnify(with event: NSEvent) {
        camera.zoom(delta: Float(event.magnification) * 14)
        cameraChanged()
    }
    override func cancelOperation(_ sender: Any?) { pendingSelect = nil; onSelect?([]) }

    func applyHand(_ frame: HandGestureFrame) {
        func location(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * bounds.width, y: p.y * bounds.height) }
        if handController.moveCamera(frame.action, camera: &camera) { cameraChanged() }
        switch frame.action {
        case .tap(let p), .doubleTap(let p): select(at: location(p))
        default: hover(at: frame.reticlePoint.map(location))
        }
    }
}
#endif
