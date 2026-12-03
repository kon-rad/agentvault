#if os(visionOS)
import SwiftUI
import RealityKit
import simd

/// One owner for system input. Never interprets unrelated skeletal pinches or button taps.
@MainActor
public final class NativeSpatialInteractionController: ObservableObject {
    @Published public private(set) var isManipulating = false
    public let root = Entity()
    private let policy = SpatialScenePosePolicy()
    private var lastPose = SpatialScenePose()
    private var taps = SpatialTapSequence()
    private var subscriptions: [EventSubscription] = []
    private let grabRail: ModelEntity

    public init() {
        root.name = "NativeArchiveManipulationRoot"
        let material = UnlitMaterial(color: .init(red: 0.32, green: 0.72, blue: 0.94, alpha: 0.8))
        grabRail = ModelEntity(mesh: .generateBox(width: 1.0, height: 0.018, depth: 0.025, cornerRadius: 0.009), materials: [material])
        grabRail.name = "ArchiveGrabRail"
        grabRail.position = [0, -0.17, 0.08]
        grabRail.components.set(CollisionComponent(shapes: [.generateBox(width: 1.05, height: 0.09, depth: 0.09)]))
        grabRail.components.set(InputTargetComponent(allowedInputTypes: .all))
        grabRail.components.set(HoverEffectComponent())
        root.addChild(grabRail)
    }

    public func install(in content: RealityViewContent) {
        subscriptions.forEach { $0.cancel() }
        subscriptions.removeAll()
        if #available(visionOS 26.0, *) {
            let grabShape = ShapeResource.generateBox(width: 1.05, height: 0.09, depth: 0.09)
                .offsetBy(translation: grabRail.position)
            ManipulationComponent.configureEntity(root, collisionShapes: [grabShape])
            var manipulation = root.components[ManipulationComponent.self] ?? ManipulationComponent()
            manipulation.releaseBehavior = .stay
            manipulation.dynamics.inertia = .zero
            // A single hand pans without rolling text. Both hands rotate and scale.
            manipulation.dynamics.primaryRotationBehavior = .none
            manipulation.dynamics.secondaryRotationBehavior = .unconstrained
            manipulation.dynamics.translationBehavior = .unconstrained
            manipulation.dynamics.scalingBehavior = .unconstrained
            root.components.set(manipulation)
            root.components.set(InputTargetComponent(allowedInputTypes: .all))
            subscriptions.append(content.subscribe(to: ManipulationEvents.WillBegin.self, on: root) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.root.stopAllAnimations(recursive: false)
                    self?.isManipulating = true
                }
            })
            subscriptions.append(content.subscribe(to: ManipulationEvents.DidUpdateTransform.self, on: root) { [weak self] _ in
                Task { @MainActor [weak self] in self?.constrainCurrentPose() }
            })
            subscriptions.append(content.subscribe(to: ManipulationEvents.WillEnd.self, on: root) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.constrainCurrentPose()
                    self?.isManipulating = false
                }
            })
        }
        registerTargets(in: root)
    }

    /// Re-register after geometry refreshes replace their collision proxy entities.
    public func registerTargets(in entity: Entity) {
        if #available(visionOS 26.0, *), entity !== root,
           entity.components[InputTargetComponent.self] != nil,
           entity.components[CollisionComponent.self] != nil {
            entity.components.set(ManipulationComponent.HitTarget(redirectedEntity: root))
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

    public func shouldFocus(target: String, point: SIMD3<Float>) -> Bool {
        taps.isDoubleTap(target: target, point: point, timestamp: ProcessInfo.processInfo.systemUptime)
    }

    public func reset() {
        setPose(.init(), animated: true)
        isManipulating = false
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
        subscriptions.forEach { $0.cancel() }
        subscriptions.removeAll()
        isManipulating = false
    }

    private func constrainCurrentPose() {
        // Assign only at a boundary. Rewriting every system frame adds jitter and fights its pivot.
        let proposed = currentPose
        let safe = policy.constrained(proposed, fallback: lastPose)
        lastPose = safe
        let positionValid = proposed.position.x.isFinite && proposed.position.y.isFinite && proposed.position.z.isFinite
        let orientationValid = proposed.orientation.vector.x.isFinite && proposed.orientation.vector.y.isFinite &&
            proposed.orientation.vector.z.isFinite && proposed.orientation.vector.w.isFinite &&
            simd_length_squared(proposed.orientation.vector).isFinite && simd_length_squared(proposed.orientation.vector) > 1e-8
        if !positionValid || !orientationValid || simd_distance(proposed.position, safe.position) > 0.0001 ||
            abs(proposed.scale - safe.scale) > 0.0001 || !proposed.scale.isFinite {
            root.transform = Transform(scale: .init(repeating: safe.scale), rotation: safe.orientation, translation: safe.position)
        }
    }
}

/// Older visionOS and Simulator retain targeted system recognizers, never a global hand detector.
public struct TargetedArchiveGestureFallback: ViewModifier {
    @ObservedObject var controller: NativeSpatialInteractionController
    @State private var dragStart: SpatialScenePose?
    @State private var scaleStart: Float?
    @State private var rotationStart: simd_quatf?

    public init(controller: NativeSpatialInteractionController) { self.controller = controller }

    @ViewBuilder public func body(content: Content) -> some View {
        if #available(visionOS 26.0, *) {
            content
        } else {
            content
                .simultaneousGesture(DragGesture(minimumDistance: 3).targetedToAnyEntity()
                    .onChanged { value in
                        guard controller.owns(value.entity), let parent = controller.root.parent else { return }
                        if dragStart == nil { dragStart = controller.currentPose }
                        guard var pose = dragStart else { return }
                        let delta = value.convert(value.translation3D, from: .local, to: parent)
                        pose.position += delta
                        pose.scale = controller.currentPose.scale
                        pose.orientation = controller.currentPose.orientation
                        controller.setPose(pose)
                    }
                    .onEnded { _ in dragStart = nil })
                .simultaneousGesture(MagnifyGesture().targetedToAnyEntity()
                    .onChanged { value in
                        guard controller.owns(value.entity) else { return }
                        if scaleStart == nil { scaleStart = controller.currentPose.scale }
                        var pose = controller.currentPose
                        pose.scale = (scaleStart ?? pose.scale) * Float(value.magnification)
                        controller.setPose(pose)
                    }
                    .onEnded { _ in scaleStart = nil })
                .simultaneousGesture(RotateGesture3D().targetedToAnyEntity()
                    .onChanged { value in
                        guard controller.owns(value.entity) else { return }
                        if rotationStart == nil { rotationStart = controller.currentPose.orientation }
                        let rotation = value.rotation
                        let axis = SIMD3<Float>(Float(rotation.axis.x), Float(rotation.axis.y), Float(rotation.axis.z))
                        var pose = controller.currentPose
                        pose.orientation = simd_quatf(angle: Float(rotation.angle.radians), axis: axis) * (rotationStart ?? pose.orientation)
                        controller.setPose(pose)
                    }
                    .onEnded { _ in rotationStart = nil })
        }
    }
}
#endif
