#if os(visionOS)
import Foundation
import ARKit
import simd

/// Streams live ARKit `HandTrackingProvider` 3D skeletons in visionOS `ImmersiveSpace`
/// into `SpatialHandGestureRecognizer`. Automatically reports `isSupported == false` in
/// visionOS Simulator so SwiftUI `DragGesture`/`MagnifyGesture`/`RotateGesture3D` fallbacks take over.
@MainActor
public final class VisionOSHandTracker: ObservableObject {
    @Published public private(set) var isTracking = false
    @Published public private(set) var isARKitSupported: Bool = HandTrackingProvider.isSupported
    @Published public private(set) var leftPalmMenuActive = false
    @Published public private(set) var leftWristPosition: SIMD3<Float>?

    private let session = ARKitSession()
    private let handProvider = HandTrackingProvider()
    private let recognizer = SpatialHandGestureRecognizer()
    private var trackingTask: Task<Void, Never>?
    private var latestLeft: SpatialHandObservation?
    private var latestRight: SpatialHandObservation?

    public init() {}

    public func start(onFrame: @escaping @MainActor (SpatialHandFrame) -> Void) {
        stop()
        guard HandTrackingProvider.isSupported else {
            isARKitSupported = false
            isTracking = false
            return
        }
        isARKitSupported = true
        trackingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.session.run([self.handProvider])
                self.isTracking = true
                for await update in self.handProvider.anchorUpdates {
                    if Task.isCancelled { break }
                    self.ingest(anchor: update.anchor)
                    let obs = [self.latestLeft, self.latestRight].compactMap { $0 }
                    let frame = self.recognizer.process(
                        observations: obs,
                        timestamp: CFAbsoluteTimeGetCurrent()
                    )
                    self.leftPalmMenuActive = frame.leftPalmMenuActive
                    self.leftWristPosition = frame.leftWristPosition
                    onFrame(frame)
                }
            } catch {
                self.isTracking = false
            }
        }
    }

    public func stop() {
        trackingTask?.cancel()
        trackingTask = nil
        session.stop()
        recognizer.reset()
        latestLeft = nil
        latestRight = nil
        isTracking = false
        leftPalmMenuActive = false
    }

    private func ingest(anchor: HandAnchor) {
        let chirality: HandChirality = anchor.chirality == .left ? .left : .right
        guard anchor.isTracked, let skeleton = anchor.handSkeleton else {
            if chirality == .left { latestLeft = nil } else { latestRight = nil }
            return
        }

        func worldPos(_ jointName: HandSkeleton.JointName) -> SIMD3<Float>? {
            let joint = skeleton.joint(jointName)
            guard joint.isTracked else { return nil }
            let m = anchor.originFromAnchorTransform * joint.anchorFromJointTransform
            return SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        }

        guard let thumb = worldPos(.thumbTip),
              let index = worldPos(.indexFingerTip),
              let wrist = worldPos(.wrist),
              let middleMCP = worldPos(.middleFingerMetacarpal) else {
            return
        }

        // Approximate palm normal from wrist -> middleMCP and indexMCP -> littleMCP
        var palmNormal: SIMD3<Float>?
        if let idxMCP = worldPos(.indexFingerMetacarpal),
           let litMCP = worldPos(.littleFingerMetacarpal) {
            let up = middleMCP - wrist
            let across = chirality == .left ? (idxMCP - litMCP) : (litMCP - idxMCP)
            let cross = simd_cross(up, across)
            if simd_length_squared(cross) > 1e-6 {
                palmNormal = simd_normalize(cross)
            }
        }

        let obs = SpatialHandObservation(
            chirality: chirality,
            thumbTip: thumb,
            indexTip: index,
            wrist: wrist,
            middleMCP: middleMCP,
            palmNormal: palmNormal
        )
        if chirality == .left { latestLeft = obs } else { latestRight = obs }
    }
}
#endif
