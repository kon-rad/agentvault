import SwiftUI
import RealityKit
import AgentVaultCore
import AgentVaultTimeline

/// Hosts both the 3D Process Timeline (P3) and 3D Embedding Space (P4) inside one
/// Mixed / Progressive `ImmersiveSpace`, driven by ARKit `HandTrackingProvider` (P5)
/// with automatic SwiftUI gesture fallback in Simulator, plus the floating Spatial Control Deck
/// and Voice HUD (P6).
struct ImmersiveVaultView: View {
    @ObservedObject var state: VisionAppState
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @State private var worldRoot = Entity()
    @State private var timelineScene = TimelineRealityScene()
    @State private var embeddingScene = EmbeddingRealityScene()
    private var playback: TimelinePlayback { state.timeline.playback }
    @StateObject private var handTracker = VisionOSHandTracker()

    // Simulator / non-ARKit gesture fallback state
    @State private var dragStartOffset: SIMD3<Float>?
    @State private var pinchStartScale: Float?

    var body: some View {
        RealityView { content, attachments in
            worldRoot.name = "AgentVaultWorldRoot"
            worldRoot.addChild(timelineScene.rootEntity)
            worldRoot.addChild(embeddingScene.rootEntity)
            applyWorldTransform()
            content.add(worldRoot)

            if let deck = attachments.entity(for: "control-deck") {
                deck.position = SIMD3<Float>(0, 0.85, -1.25)
                content.add(deck)
            }
            if let inspector = attachments.entity(for: "inspector-card") {
                inspector.position = SIMD3<Float>(0.95, 1.35, -1.35)
                content.add(inspector)
            }
            if let palmMenu = attachments.entity(for: "palm-menu") {
                palmMenu.position = SIMD3<Float>(-0.35, 1.15, -0.65)
                content.add(palmMenu)
            }
        } update: { content, attachments in
            timelineScene.rootEntity.isEnabled = (state.activeSpatialScene == .timeline)
            embeddingScene.rootEntity.isEnabled = (state.activeSpatialScene == .embeddingSpace)
            applyWorldTransform()

            if let palmMenu = attachments.entity(for: "palm-menu") {
                palmMenu.isEnabled = handTracker.leftPalmMenuActive
                if let wrist = handTracker.leftWristPosition {
                    palmMenu.position = wrist + SIMD3<Float>(0, 0.12, 0)
                }
            }
        } attachments: {
            Attachment(id: "control-deck") {
                spatialControlDeck
            }
            Attachment(id: "inspector-card") {
                spatialInspectorCard
            }
            Attachment(id: "palm-menu") {
                palmQuickActionPill
            }
        }
        // Primary native eye-gaze + pinch selection
        .gesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    handleSpatialTap(value)
                }
        )
        // Automatic Simulator / fallback gestures when ARKit HandTrackingProvider is unavailable
        .simultaneousGesture(
            DragGesture()
                .onChanged { value in
                    guard !handTracker.isTracking else { return }
                    if dragStartOffset == nil { dragStartOffset = state.spatialOffset }
                    let base = dragStartOffset ?? state.spatialOffset
                    state.spatialOffset = SIMD3<Float>(
                        base.x + Float(value.translation.width) * 0.0018,
                        base.y - Float(value.translation.height) * 0.0018,
                        base.z
                    )
                }
                .onEnded { _ in
                    dragStartOffset = nil
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    guard !handTracker.isTracking else { return }
                    if pinchStartScale == nil { pinchStartScale = state.spatialScale }
                    let base = pinchStartScale ?? state.spatialScale
                    state.spatialScale = min(max(base * Float(value.magnification), 0.3), 3.0)
                }
                .onEnded { _ in
                    pinchStartScale = nil
                }
        )
        .onAppear {
            loadSpatialScenes()
            handTracker.start { frame in
                handleHandFrame(frame)
            }
        }
        .onDisappear {
            handTracker.stop()
            playback.pause()
            state.isImmersiveOpen = false
        }
        .onChange(of: state.timeline.revision) { _, _ in updateTimelineGeometry() }
        .onChange(of: state.timeline.enabledCategories) { _, _ in updateTimelineGeometry() }
        .onChange(of: state.timeline.enabledHarnesses) { _, _ in updateTimelineGeometry() }
        .onChange(of: state.selectedSpatialSession?.key) { _, _ in updateTimelineGeometry() }
        .onChange(of: state.syncRevision) { _, _ in
            loadSpatialScenes()
        }
        .onChange(of: state.harnessFilter) { _, _ in
            loadSpatialScenes()
        }
        .onChange(of: state.activeSpatialScene) { _, _ in
            loadSpatialScenes()
        }
        .task {
            // Advance the shared playback clock while the immersive view is active.
            while !Task.isCancelled {
                if playback.isPlaying {
                    _ = playback.advanceFrame()
                }
                timelineScene.updatePlayhead(normalized: playback.normalizedPlayhead)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    // MARK: - Scene Loading & Transform

    private func applyWorldTransform() {
        worldRoot.position = state.spatialOffset
        worldRoot.scale = SIMD3<Float>(repeating: state.spatialScale)
        let qYaw = simd_quatf(angle: state.spatialYaw, axis: [0, 1, 0])
        let qPitch = simd_quatf(angle: state.spatialPitch, axis: [1, 0, 0])
        worldRoot.orientation = qYaw * qPitch
    }

    private func loadSpatialScenes() {
        updateTimelineGeometry()
        let store = EmbeddingSpaceStore(db: state.db)
        Task {
            let overview = try? await Task.detached { try store.overview() }.value
            if let overview { embeddingScene.update(overview: overview) }
        }
    }

    private func updateTimelineGeometry() {
        timelineScene.update(snapshot: state.timeline.visibleSnapshot,
            selectedSessionKey: state.selectedSpatialSession?.key,
            enabledCategories: state.timeline.enabledCategories)
        timelineScene.updatePlayhead(normalized: playback.normalizedPlayhead)
    }

    // MARK: - Selection & Hand Actions

    private func handleSpatialTap(_ value: EntityTargetValue<SpatialTapGesture.Value>) {
        if let comp = value.entity.components[TimelineSessionComponent.self] {
            let point = value.convert(value.location3D, from: .local, to: timelineScene.rootEntity)
            let fraction = Double(min(max(point.x / TimelineRealityScene.worldWidthMeters + 0.5, 0), 1))
            state.selectTimelineSession(key: comp.sessionKey,
                near: playback.windowStart + Int64(fraction * playback.duration))
            if let snap = timelineScene.currentSnapshot {
                timelineScene.update(snapshot: snap, selectedSessionKey: comp.sessionKey, enabledCategories: state.timeline.enabledCategories)
            }
            return
        }

        if state.activeSpatialScene == .embeddingSpace {
            let localPt = value.convert(value.location3D, from: .local, to: embeddingScene.rootEntity)
            if let hit = embeddingScene.nearestPassage(to: localPt) {
                state.selectSpatialPassage(embeddingId: hit.id)
                embeddingScene.highlightSelection(
                    embeddingId: hit.id,
                    neighbors: state.selectedSpatialNeighbors
                )
            }
        }
    }

    private func handleHandFrame(_ frame: SpatialHandFrame) {
        switch frame.action {
        case .pan3D(let delta):
            state.spatialOffset += delta * 1.4
        case .orbit(let dYaw, let dPitch):
            state.spatialYaw += dYaw
            state.spatialPitch = min(max(state.spatialPitch + dPitch, -1.1), 1.1)
        case .twoHandScaleAndOrbit(let scaleFactor, let dYaw):
            state.applySpatialScale(factor: scaleFactor)
            state.spatialYaw += dYaw
        case .doublePinchFocus:
            state.bringCloser()
        case .pinchTap, .none:
            break
        }
    }

    // MARK: - Floating Spatial UI Attachments

    private var spatialControlDeck: some View {
        VStack(spacing: 12) {
        HStack(spacing: 14) {
            Picker("3D Scene", selection: $state.activeSpatialScene) {
                ForEach(SpatialSceneMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 280)


            Divider().frame(height: 22)

            Button {
                state.voiceController.toggleRecording()
            } label: {
                Label(
                    state.voiceController.isRecording ? "Listening..." : "Voice",
                    systemImage: state.voiceController.isRecording ? "waveform.circle.fill" : "mic.fill"
                )
            }
            .buttonStyle(.bordered)
            .tint(state.voiceController.isRecording ? .red : .accentColor)

            if state.voiceController.canUndo {
                Button("Undo") {
                    state.voiceController.undoLastCommand()
                }
                .buttonStyle(.bordered)
            }

            Button {
                state.resetSpatialTransform()
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.bordered)
            .help("Reset 3D room position")

            Button("Exit") {
                Task {
                    await dismissImmersiveSpace()
                    state.isImmersiveOpen = false
                }
            }
            .buttonStyle(.borderedProminent)
        }
        if state.activeSpatialScene == .timeline {
            VisionTimelineControls(timeline: state.timeline) {
                state.reloadTimeline()
            }
            .frame(width: 1050)
        }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .glassBackgroundEffect()
    }

    @ViewBuilder
    private var spatialInspectorCard: some View {
        if let session = state.selectedSpatialSession {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(session.harness.uppercased())
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.tint.opacity(0.2), in: Capsule())
                    Spacer()
                    Button {
                        state.selectedSpatialSession = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                }
                Text(session.displayTitle)
                    .font(.headline)
                    .lineLimit(2)
                Text("\(session.eventCount) events · \(session.totalTokens) tokens · \(session.machine)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let prompt = session.firstPrompt, !prompt.isEmpty {
                    Text(prompt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                }
                if let event = state.selectedTimelineEvent {
                    Text("\(event.category.label) · #\(event.seq) · \(Date(timeIntervalSince1970: Double(event.ts)).formatted(date: .abbreviated, time: .standard))")
                        .font(.caption.monospacedDigit())
                    if let tool = event.toolName { Text(tool).font(.caption.monospaced()) }
                    if let preview = state.selectedTimelinePreview {
                        Text(preview).font(.caption).lineLimit(8)
                    }
                }
                Button("Open Full Transcript in 2D") {
                    state.openTranscript(sessionKey: session.key, seq: state.selectedTimelineEvent?.seq)
                    state.pendingImmersiveTransition = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(18)
            .frame(width: 320)
            .glassBackgroundEffect()
        } else if let passage = state.selectedSpatialPassage {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(passage.harness.uppercased()) · #\(passage.seq)")
                        .font(.caption2.weight(.bold))
                    Spacer()
                    Button {
                        state.selectedSpatialPassage = nil
                        embeddingScene.highlightSelection(embeddingId: nil, neighbors: [])
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                }
                Text(passage.title)
                    .font(.headline)
                    .lineLimit(2)
                if let txt = passage.indexedText {
                    Text(txt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(5)
                }
                if !state.selectedSpatialNeighbors.isEmpty {
                    Text("Top Cosine Neighbors (\(state.selectedSpatialNeighbors.count))")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(state.selectedSpatialNeighbors.prefix(4)) { n in
                        HStack {
                            Text(n.title)
                                .font(.caption2)
                                .lineLimit(1)
                            Spacer()
                            Text(String(format: "%.2f", n.score))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Open Session in 2D") {
                    state.openTranscript(sessionKey: passage.sessionKey)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(18)
            .frame(width: 340)
            .glassBackgroundEffect()
        } else {
            EmptyView()
        }
    }

    private var palmQuickActionPill: some View {
        HStack(spacing: 10) {
            Button {
                state.voiceController.toggleRecording()
            } label: {
                Image(systemName: "mic.fill")
            }
            Button {
                state.activeSpatialScene = state.activeSpatialScene == .timeline ? .embeddingSpace : .timeline
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            Button {
                state.resetSpatialTransform()
            } label: {
                Image(systemName: "scope")
            }
            Button {
                Task {
                    await dismissImmersiveSpace()
                    state.isImmersiveOpen = false
                }
            } label: {
                Image(systemName: "xmark")
            }
        }
        .buttonStyle(.bordered)
        .padding(10)
        .glassBackgroundEffect()
    }
}
