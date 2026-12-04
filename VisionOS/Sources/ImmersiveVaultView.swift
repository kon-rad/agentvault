import SwiftUI
import RealityKit
import AgentVaultCore
import AgentVaultTimeline

private struct SessionColumnGrabTarget: Component, Sendable {}

/// Room-scale archive with gaze-targeted system manipulation and stable floating controls.
struct ImmersiveVaultView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var state: VisionAppState
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @State private var worldRoot = Entity()
    @State private var timelineScene = TimelineRealityScene()
    @State private var embeddingScene = EmbeddingRealityScene()
    private var playback: TimelinePlayback { state.timeline.playback }
    @StateObject private var interaction = NativeSpatialInteractionController()
    @State private var pendingGeometryUpdate = false
    @State private var columnOffset = SIMD3<Float>.zero
    @State private var columnRotation = simd_quatf(angle: .pi / 12, axis: [0, 1, 0])
    @State private var columnDragStart: SIMD3<Float>?
    @State private var columnRotationStart: simd_quatf?

    var body: some View {
        RealityView { content, attachments in
            worldRoot.name = "AgentVaultWorldRoot"
            worldRoot.addChild(interaction.root)
            interaction.root.addChild(timelineScene.rootEntity)
            interaction.root.addChild(embeddingScene.rootEntity)
            timelineScene.rootEntity.isEnabled = (state.activeSpatialScene == .timeline)
            embeddingScene.rootEntity.isEnabled = (state.activeSpatialScene == .embeddingSpace)
            applyWorldTransform()
            content.add(worldRoot)
            interaction.install(in: content)

            if let deck = attachments.entity(for: "control-deck") {
                deck.position = SIMD3<Float>(0, 0.85, -1.25)
                content.add(deck)
            }
            if let inspector = attachments.entity(for: "inspector-card") {
                inspector.position = SIMD3<Float>(0.95, 1.35, -1.35)
                content.add(inspector)
            }
            if let column = attachments.entity(for: "session-text-column") {
                worldRoot.addChild(column)
                let rail = ModelEntity(mesh: .generateBox(width: 0.5, height: 0.025, depth: 0.035),
                                       materials: [UnlitMaterial(color: .init(red: 0.25, green: 0.68, blue: 1, alpha: 1))])
                rail.name = "SessionColumn3DGrabRail"
                rail.components.set(CollisionComponent(shapes: [.generateBox(width: 0.54, height: 0.08, depth: 0.09)]))
                rail.components.set(InputTargetComponent(allowedInputTypes: .all))
                rail.components.set(HoverEffectComponent())
                rail.components.set(SessionColumnGrabTarget())
                column.addChild(rail)
                column.isEnabled = false
            }
        } update: { content, attachments in
            timelineScene.rootEntity.isEnabled = (state.activeSpatialScene == .timeline)
            embeddingScene.rootEntity.isEnabled = (state.activeSpatialScene == .embeddingSpace)
            applyWorldTransform()
            if let column = attachments.entity(for: "session-text-column") {
                if state.activeSpatialScene == .timeline,
                   state.timeline.textViewEnabled,
                   let session = state.selectedSpatialSession {
                    if column.parent == nil { worldRoot.addChild(column) }
                    column.isEnabled = true
                    let anchor = timelineScene.ribbonPositions[session.key] ?? SIMD3<Float>(0, 0, 0)
                    let height = column.visualBounds(relativeTo: column).extents.y
                    column.findEntity(named: "SessionColumn3DGrabRail")?.position = [0, 0.55, 0.025]
                    column.position = [anchor.x - 0.35 + columnOffset.x,
                                       TimelineRealityScene.ribbonHeightMeters - height * 0.5 + columnOffset.y,
                                       max(anchor.z + 0.75, 0.35) + columnOffset.z]
                    column.orientation = columnRotation
                } else {
                    column.isEnabled = false
                }
            }

        } attachments: {
            Attachment(id: "control-deck") {
                spatialControlDeck
            }
            Attachment(id: "inspector-card") {
                spatialInspectorCard
            }
            Attachment(id: "session-text-column") {
                if state.activeSpatialScene == .timeline,
                   state.timeline.textViewEnabled,
                   let session = state.selectedSpatialSession {
                    VisionSessionTextColumn(state: state, sessionKey: session.key,
                        onClose: { state.selectedSpatialSession = nil },
                        onMove: { x, y, z in columnOffset += SIMD3<Float>(x, y, z) })
                        .id(session.key)
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }
        }
        .gesture(SpatialTapGesture().targetedToEntity(where: .has(ArchiveNavigationTarget.self)).onEnded { handleSpatialTap($0) })
        .simultaneousGesture(DragGesture(minimumDistance: 3)
            .targetedToEntity(where: .has(SessionColumnGrabTarget.self))
            .onChanged { value in
                if columnDragStart == nil { columnDragStart = columnOffset }
                let movement = value.convert(value.translation3D, from: .local, to: worldRoot)
                columnOffset = (columnDragStart ?? .zero) + movement
            }
            .onEnded { _ in columnDragStart = nil })
        .simultaneousGesture(RotateGesture3D()
            .targetedToEntity(where: .has(SessionColumnGrabTarget.self))
            .onChanged { value in
                if columnRotationStart == nil { columnRotationStart = columnRotation }
                let rotation = value.rotation
                let axis = SIMD3<Float>(-Float(rotation.axis.x), Float(rotation.axis.y), -Float(rotation.axis.z))
                let worldDelta = simd_quatf(angle: Float(rotation.angle.radians), axis: axis)
                let parentRotation = worldRoot.orientation(relativeTo: nil)
                columnRotation = parentRotation.inverse * worldDelta * parentRotation * (columnRotationStart ?? columnRotation)
            }
            .onEnded { _ in columnRotationStart = nil })
        .modifier(TargetedArchiveGestures(controller: interaction))
        .onChange(of: interaction.isManipulating) { _, active in
            if !active && pendingGeometryUpdate { updateTimelineGeometry() }
        }
        .onChange(of: state.spatialResetRevision) { _, _ in interaction.reset() }
        .onAppear {
            loadSpatialScenes()
        }
        .onDisappear {
            timelineScene.cancelTextRendering()
            interaction.stop()
            playback.pause()
            state.isImmersiveOpen = false
        }
        .onChange(of: state.timeline.revision) { _, _ in updateTimelineGeometry() }
        .onChange(of: state.timeline.enabledCategories) { _, _ in updateTimelineGeometry() }
        .onChange(of: playback.normalizedPlayhead) { _, value in
            timelineScene.updatePlayhead(normalized: value)
        }
        .onChange(of: state.timeline.enabledHarnesses) { _, _ in updateTimelineGeometry() }
        .onChange(of: state.selectedSpatialSession?.key) { _, key in
            columnOffset = .zero
            columnRotation = simd_quatf(angle: .pi / 12, axis: [0, 1, 0])
            columnDragStart = nil
            columnRotationStart = nil
            timelineScene.selectSession(key: key)
        }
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
                    try? await Task.sleep(for: .milliseconds(33))
                } else {
                    try? await Task.sleep(for: .milliseconds(100))
                }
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
        if state.activeSpatialScene == .timeline {
            updateTimelineGeometry()
            return
        }
        let store = EmbeddingSpaceStore(db: state.db)
        Task {
            let overview = try? await Task.detached { try store.overview() }.value
            if let overview {
                embeddingScene.update(overview: overview)
                interaction.registerTargets(in: embeddingScene.rootEntity)
            }
        }
    }

    private func updateTimelineGeometry() {
        guard state.activeSpatialScene == .timeline, !interaction.isManipulating else {
            pendingGeometryUpdate = true
            return
        }
        pendingGeometryUpdate = false
        let snapshot = state.timeline.visibleSnapshot
        let geometryChanged = timelineScene.update(snapshot: snapshot,
            selectedSessionKey: state.selectedSpatialSession?.key,
            enabledCategories: state.timeline.enabledCategories,
            geometryRevision: state.timeline.renderRevision)
        timelineScene.updatePlayhead(normalized: playback.normalizedPlayhead)
        if geometryChanged { interaction.registerTargets(in: timelineScene.rootEntity) }
    }

    // MARK: - Selection & Hand Actions

    private func handleSpatialTap(_ value: EntityTargetValue<SpatialTapGesture.Value>) {
        if let comp = value.entity.components[TimelineSessionComponent.self] {
            let point = value.convert(value.location3D, from: .local, to: timelineScene.rootEntity)
            let fraction = Double(min(max(point.x / TimelineRealityScene.worldWidthMeters + 0.5, 0), 1))
            state.selectTimelineSession(key: comp.sessionKey,
                near: playback.windowStart + Int64(fraction * playback.duration))
            state.timeline.textViewEnabled = true
            let location = value.convert(value.location3D, from: .local, to: interaction.root)
            if interaction.shouldFocus(target: comp.sessionId, point: location) { interaction.focus(on: location) }
            return
        }

        if state.activeSpatialScene == .embeddingSpace {
            let localPt = value.convert(value.location3D, from: .local, to: embeddingScene.rootEntity)
            if let hit = embeddingScene.nearestPassage(to: localPt) {
                state.selectSpatialPassage(embeddingId: hit.id)
                let location = value.convert(value.location3D, from: .local, to: interaction.root)
                if interaction.shouldFocus(target: "passage-\(hit.id)", point: location) { interaction.focus(on: location) }
                embeddingScene.highlightSelection(
                    embeddingId: hit.id,
                    neighbors: state.selectedSpatialNeighbors
                )
            }
        }
    }

    // MARK: - Floating Spatial UI Attachments

    private var spatialControlDeck: some View {
        VStack(spacing: 12) {
        Text(interaction.isManipulating ? "Moving archive" : "Pinch & drag to move · Two hands to zoom & rotate · Double pinch to focus")
            .font(.caption)
            .foregroundStyle(interaction.isManipulating ? .green : .secondary)
        HStack(spacing: 14) {
            Picker("3D Scene", selection: $state.activeSpatialScene) {
                ForEach(SpatialSceneMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 280)


            Divider().frame(height: 22)

            VisionVoiceFeedback(controller: state.voiceController)

            Button {
                state.resetSpatialTransform()
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.bordered)
            .help("Reset 3D room position")

            Button("Terminals", systemImage: "terminal") { openWindow(id: "terminal-picker") }

            Button("Exit") {
                Task {
                    await dismissImmersiveSpace()
                    state.isImmersiveOpen = false
                }
            }
            .buttonStyle(.borderedProminent)
        }
        if state.activeSpatialScene == .timeline {
            VisionTimelineControls(timeline: state.timeline, reload: {
                state.reloadTimeline()
            }, textChanged: {})
            .frame(width: 1320)
        }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .glassBackgroundEffect()
    }

    @ViewBuilder
    private var spatialInspectorCard: some View {
        if let session = state.selectedSpatialSession, !state.timeline.textViewEnabled {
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
                    openWindow(id: "session-transcript", value: session.key)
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
                    openWindow(id: "session-transcript", value: passage.sessionKey)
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

}
