#if os(visionOS)
import SwiftUI
import RealityKit
import simd

/// Only archive collision proxies match the navigation recognizers; controls never do.
public struct ArchiveNavigationTarget: Component, Sendable { public init() {} }

@MainActor
public final class NativeSpatialInteractionController: ObservableObject {
    public enum GestureKind: Hashable { case drag, magnify, rotate }
    @Published public private(set) var isManipulating = false
    @Published public private(set) var resetRevision = 0
    public let root = Entity()
    private let policy = SpatialScenePosePolicy()
    private var lastPose = SpatialScenePose()
    private var taps = SpatialTapSequence()
    private var activeGestures: Set<GestureKind> = []

    public init() {
        root.name = "NativeArchiveManipulationRoot"
        let material = UnlitMaterial(color: .init(red: 0.32, green: 0.72, blue: 0.94, alpha: 0.8))
        let rail = ModelEntity(mesh: .generateBox(width: 1.0, height: 0.018, depth: 0.025, cornerRadius: 0.009), materials: [material])
        rail.name = "ArchiveGrabRail"
        rail.position = [0, -0.17, 0.08]
        rail.components.set(CollisionComponent(shapes: [.generateBox(width: 1.05, height: 0.09, depth: 0.09)]))
        rail.components.set(InputTargetComponent(allowedInputTypes: .all))
        rail.components.set(HoverEffectComponent())
        root.addChild(rail)
    }

    public func install(in content: RealityViewContent) { registerTargets(in: root) }

    public func registerTargets(in entity: Entity) {
        if entity.components[InputTargetComponent.self] != nil,
           entity.components[CollisionComponent.self] != nil {
            entity.components.set(ArchiveNavigationTarget())
        }
        for child in entity.children { registerTargets(in: child) }
    }

    public func owns(_ entity: Entity) -> Bool {
        var candidate: Entity? = entity
        while let current = candidate {
            if current === root { return true }
            candidate = current.parent
        }
        return false
    }

    public func begin(_ kind: GestureKind) {
        guard activeGestures.insert(kind).inserted else { return }
        root.stopAllAnimations(recursive: false)
        isManipulating = true
        #if DEBUG
        print("Archive gesture began: \(kind)")
        #endif
    }

    public func end(_ kind: GestureKind) {
        guard activeGestures.remove(kind) != nil else { return }
        isManipulating = !activeGestures.isEmpty
        #if DEBUG
        print("Archive gesture ended: \(kind)")
        #endif
    }

    public func shouldFocus(target: String, point: SIMD3<Float>) -> Bool {
        taps.isDoubleTap(target: target, point: point, timestamp: ProcessInfo.processInfo.systemUptime)
    }

    public func reset() {
        resetRevision += 1
        stop()
        setPose(.init(), animated: true)
    }

    public func focus(on localPoint: SIMD3<Float>) {
        setPose(policy.focusing(on: localPoint, from: currentPose), animated: true)
    }

    public var currentPose: SpatialScenePose {
        SpatialScenePose(position: root.position, orientation: root.orientation, scale: root.scale.x)
    }

    public func setPose(_ pose: SpatialScenePose, animated: Bool = false) {
        let safe = policy.constrained(pose, fallback: lastPose)
        lastPose = safe
        let transform = Transform(scale: .init(repeating: safe.scale), rotation: safe.orientation, translation: safe.position)
        if animated {
            root.move(to: transform, relativeTo: root.parent, duration: 0.22, timingFunction: .easeInOut)
        } else {
            root.transform = transform
        }
    }

    public func stop() {
        activeGestures.removeAll()
        isManipulating = false
    }
}

/// Standard system recognizers, scoped to archive targets, with cumulative gesture baselines.
/// Each component updates independently so simultaneous pan/zoom/rotate cannot overwrite one another.
public struct TargetedArchiveGestures: ViewModifier {
    @ObservedObject var controller: NativeSpatialInteractionController
    @State private var dragStart: SpatialScenePose?
    @State private var scaleStart: Float?
    @State private var rotationStart: simd_quatf?
    @GestureState private var dragging = false
    @GestureState private var magnifying = false
    @GestureState private var rotating = false

    public init(controller: NativeSpatialInteractionController) { self.controller = controller }

    public func body(content: Content) -> some View {
        content
            .simultaneousGesture(DragGesture(minimumDistance: 3)
                .targetedToEntity(where: .has(ArchiveNavigationTarget.self))
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                    guard controller.owns(value.entity), let parent = controller.root.parent else { return }
                    controller.begin(.drag)
                    if dragStart == nil { dragStart = controller.currentPose }
                    guard var pose = dragStart else { return }
                    pose.position += value.convert(value.translation3D, from: .local, to: parent)
                    pose.scale = controller.currentPose.scale
                    pose.orientation = controller.currentPose.orientation
                    controller.setPose(pose)
                }
                .onEnded { _ in dragStart = nil; controller.end(.drag) })
            .simultaneousGesture(MagnifyGesture()
                .targetedToEntity(where: .has(ArchiveNavigationTarget.self))
                .updating($magnifying) { _, active, _ in active = true }
                .onChanged { value in
                    guard controller.owns(value.entity) else { return }
                    controller.begin(.magnify)
                    if scaleStart == nil { scaleStart = controller.currentPose.scale }
                    var pose = controller.currentPose
                    pose.scale = (scaleStart ?? pose.scale) * Float(value.magnification)
                    controller.setPose(pose)
                }
                .onEnded { _ in scaleStart = nil; controller.end(.magnify) })
            .simultaneousGesture(RotateGesture3D()
                .targetedToEntity(where: .has(ArchiveNavigationTarget.self))
                .updating($rotating) { _, active, _ in active = true }
                .onChanged { value in
                    guard controller.owns(value.entity) else { return }
                    controller.begin(.rotate)
                    if rotationStart == nil { rotationStart = controller.currentPose.orientation }
                    let rotation = value.rotation
                    // SwiftUI and RealityKit use opposite X/Z rotation axes (Apple sample).
                    let axis = SIMD3<Float>(-Float(rotation.axis.x), Float(rotation.axis.y), -Float(rotation.axis.z))
                    let worldDelta = simd_quatf(angle: Float(rotation.angle.radians), axis: axis)
                    let parentRotation = controller.root.parent?.orientation(relativeTo: nil) ?? simd_quatf(angle: 0, axis: [0, 1, 0])
                    let localDelta = parentRotation.inverse * worldDelta * parentRotation
                    var pose = controller.currentPose
                    pose.orientation = localDelta * (rotationStart ?? pose.orientation)
                    controller.setPose(pose)
                }
                .onEnded { _ in rotationStart = nil; controller.end(.rotate) })
            .onChange(of: dragging) { _, active in if !active { dragStart = nil; controller.end(.drag) } }
            .onChange(of: magnifying) { _, active in if !active { scaleStart = nil; controller.end(.magnify) } }
            .onChange(of: rotating) { _, active in if !active { rotationStart = nil; controller.end(.rotate) } }
            .onChange(of: controller.resetRevision) { _, _ in
                dragStart = nil; scaleStart = nil; rotationStart = nil
            }
    }
}
#endif
