#if os(macOS)
import SwiftUI
import MetalKit

/// Owns one camera, capture session and pointer for the lifetime of a map visit.
struct EmbeddingCanvasView: View {
    let points: [EmbeddingCanvasPoint]
    let revision: Int
    let fitRequest: Int
    let captions: [EmbeddingGroupCaption]
    let selectedID: Int64?
    let neighborIDs: [Int64]
    let comparedID: Int64?
    let handsEnabled: Bool
    let onDisableHands: () -> Void
    let onSelect: ([Int64]) -> Void
    @StateObject private var tracker = VisionHandTracker()

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomTrailing) {
                PassageSurface(points: points, revision: revision, fitRequest: fitRequest, captions: captions, selectedID: selectedID,
                               neighborIDs: neighborIDs, comparedID: comparedID, tracker: tracker, handsEnabled: handsEnabled, onDisableHands: onDisableHands,
                               onSelect: onSelect)
                    .accessibilityLabel("Three-dimensional passage map")
                if handsEnabled {
                    if let pointer = tracker.latestFrame.reticlePoint {
                        Circle().strokeBorder(tracker.latestFrame.reticlePinched ? Color.green : .white, lineWidth: 2)
                            .frame(width: 24, height: 24)
                            .shadow(color: .black, radius: 1)
                            .position(x: pointer.x * geometry.size.width, y: pointer.y * geometry.size.height)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    HandPreviewPIPView(tracker: tracker, onClose: onDisableHands)
                        .padding(10)
                }
            }
        }
        .onChange(of: handsEnabled, initial: true) { _, enabled in
            if enabled { tracker.start() } else { stop() }
        }
        .onDisappear { stop() }
    }
    private func stop() {
        tracker.onFrame = nil
        tracker.stop()
    }
}

private struct PassageSurface: NSViewRepresentable {
    let points: [EmbeddingCanvasPoint]
    let revision: Int
    let fitRequest: Int
    let captions: [EmbeddingGroupCaption]
    let selectedID: Int64?
    let neighborIDs: [Int64]
    let comparedID: Int64?
    let tracker: VisionHandTracker
    let handsEnabled: Bool
    let onDisableHands: () -> Void
    let onSelect: ([Int64]) -> Void

    final class Coordinator {
        var revision: Int?
        var fit: Int?
        var handsEnabled = false
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> EmbeddingMetalView {
        EmbeddingMetalView(frame: .zero, device: MTLCreateSystemDefaultDevice())
    }
    func updateNSView(_ view: EmbeddingMetalView, context: Context) {
        view.onSelect = onSelect
        view.onWindowClose = {
            tracker.onFrame = nil
            tracker.stop()
            if handsEnabled { onDisableHands() }
        }
        view.selectedID = selectedID
        view.neighborIDs = neighborIDs
        view.comparedID = comparedID
        if context.coordinator.revision != revision {
            context.coordinator.revision = revision
            view.replacePoints(points)
            view.replaceCaptions(captions)
        }
        if let previous = context.coordinator.fit, previous != fitRequest { view.fitAll() }
        context.coordinator.fit = fitRequest
        if context.coordinator.handsEnabled != handsEnabled {
            context.coordinator.handsEnabled = handsEnabled
            if handsEnabled { tracker.onFrame = { [weak view] in view?.applyHand($0) } }
            else { tracker.onFrame = nil; view.applyHand(.empty) }
        }
    }
}
#endif
