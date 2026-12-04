import SwiftUI
import RealityKit
import AgentVaultCore
import AgentVaultTimeline

/// Both timeline surfaces bind to this state, so entering immersion or syncing cannot reset it.
struct VisionTimelineControls: View {
    @Bindable var timeline: SpatialTimelineModel
    let reload: () -> Void
    let textChanged: () -> Void
    @State private var showCustom = false
    @State private var start = Date()
    @State private var end = Date()

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Time window").font(.caption)
                ForEach(TimelineWindowPreset.allCases) { preset in
                    Button(presetLabel(preset)) { timeline.applyPreset(preset); reload() }
                        .buttonStyle(.bordered)
                        .tint(!timeline.isCustomWindow && timeline.playback.preset == preset ? .accentColor : .secondary)
                        .fixedSize()
                }
                Spacer(minLength: 0)
            }
            HStack {
                Button("Custom", systemImage: "calendar.badge.clock") {
                    start = Date(timeIntervalSince1970: Double(timeline.playback.windowStart))
                    end = Date(timeIntervalSince1970: Double(timeline.playback.windowEnd))
                    showCustom = true
                }
                .popover(isPresented: $showCustom) {
                    VStack {
                        DatePicker("Start", selection: $start)
                        DatePicker("End", selection: $end)
                        Button("Apply") {
                            timeline.setCustomWindow(start: Int64(start.timeIntervalSince1970), end: Int64(end.timeIntervalSince1970))
                            showCustom = false
                            reload()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .frame(width: 380)
                }
                Button("Latest") {
                    timeline.applyPreset(timeline.playback.preset)
                    reload()
                }
                Toggle("Text View", isOn: $timeline.textViewEnabled)
                    .toggleStyle(.button)
                    .onChange(of: timeline.textViewEnabled) { _, _ in textChanged() }
                Toggle("Subagents", isOn: $timeline.includeSubagents)
                    .onChange(of: timeline.includeSubagents) { _, _ in reload() }
                Spacer()
                if let status = timeline.textViewStatus {
                    Text(status).font(.caption2).foregroundStyle(.secondary)
                }
                Text("\(timeline.visibleSnapshot.sessions.count) sessions · \(timeline.visibleSnapshot.totalEvents) events")
                    .font(.caption.monospacedDigit())
            }
            HStack {
                Text("Flashes:").font(.caption)
                ForEach(TimelineEventCategory.allCases, id: \.self) { category in
                    filterButton(category.label, color: Color(red: Double(category.rgb.x), green: Double(category.rgb.y), blue: Double(category.rgb.z)),
                        selected: timeline.enabledCategories.contains(category)) {
                        if !timeline.enabledCategories.insert(category).inserted { timeline.enabledCategories.remove(category) }
                        textChanged()
                    }
                }
                Spacer()
            }
            ScrollView(.horizontal) {
                HStack {
                    Text("Harnesses").font(.caption)
                    ForEach(timeline.availableHarnesses, id: \.self) { harness in
                        Toggle(HarnessKind(rawValue: harness)?.displayName ?? harness, isOn: Binding(get: { timeline.enabledHarnesses.contains(harness) }, set: {
                            if $0 { timeline.enabledHarnesses.insert(harness) }
                            else { timeline.enabledHarnesses.remove(harness) }
                            textChanged()
                        }))
                        .toggleStyle(.button)
                        .fixedSize()
                    }
                }
            }
            .scrollIndicators(.hidden)
            HStack {
                Button {
                    timeline.playback.togglePlay()
                } label: {
                    Image(systemName: timeline.playback.isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                Picker("Speed", selection: Binding(get: { timeline.playback.speed }, set: { timeline.playback.speed = $0 })) {
                    ForEach(TimelinePlaybackSpeed.allCases) { Text($0.label).tag($0) }
                }
                .frame(width: 110)
                Text(timestamp(timeline.playback.playhead)).font(.caption.monospacedDigit())
                ZStack {
                GeometryReader { geometry in
                    let maximum = max(timeline.sparkline.max() ?? 1, 1)
                    HStack(alignment: .bottom, spacing: 1) {
                        ForEach(Array(timeline.sparkline.enumerated()), id: \.offset) { _, value in
                            Rectangle().fill(Color.accentColor.opacity(0.3))
                                .frame(height: max(2, CGFloat(value) / CGFloat(maximum) * geometry.size.height))
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .allowsHitTesting(false)
                Slider(value: Binding(get: { timeline.playback.normalizedPlayhead }, set: {
                    timeline.playback.pause()
                    timeline.playback.normalizedPlayhead = $0
                }), in: 0...1)
                }
                .frame(height: 28)
                Text(timestamp(Double(timeline.playback.windowEnd))).font(.caption.monospacedDigit())
            }
            HStack {
                Text(timestamp(Double(timeline.playback.windowStart)))
                Spacer()
                if timeline.isLoading {
                    ProgressView().controlSize(.small)
                    Text("Loading time window...")
                } else if let error = timeline.loadError {
                    Text(error).foregroundStyle(.red)
                } else if timeline.snapshot.sessions.isEmpty {
                    Text("No sessions in this window. Try 24h or 7d. Offline events cover the synced 30 days.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func presetLabel(_ preset: TimelineWindowPreset) -> String {
        switch preset {
        case .min15: "15 minutes"
        case .hour1: "1 hour"
        case .hour6: "6 hours"
        case .hour24: "24 hours"
        case .days7: "7 days"
        case .days30: "30 days"
        }
    }

    private func filterButton(_ title: String, color: Color, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title) } icon: { Circle().fill(color).frame(width: 7, height: 7) }
                .font(.caption)
                .opacity(selected ? 1 : 0.4)
        }
        .buttonStyle(.bordered)
        .tint(selected ? color : .secondary)
        .fixedSize()
    }

    private func timestamp(_ value: Double) -> String {
        Date(timeIntervalSince1970: value).formatted(.dateTime.month(.abbreviated).day().hour().minute().second())
    }
}

/// A real interactive timeline in the main window, using the same snapshot as immersion.
struct VisionTimelinePreview: View {
    @Environment(\.openWindow) private var openWindow
    @State private var transcriptOpenTask: Task<Void, Never>?
    @ObservedObject var state: VisionAppState
    @State private var scene = TimelineRealityScene()
    @State private var placement = Entity()
    @StateObject private var interaction = NativeSpatialInteractionController()
    @State private var pendingGeometryUpdate = false

    var body: some View {
        RealityView { content in
            placement.scale = SIMD3<Float>(repeating: 0.25)
            placement.orientation = simd_quatf(angle: 0.35, axis: [1, 0, 0])
            placement.addChild(interaction.root)
            interaction.root.addChild(scene.rootEntity)
            content.add(placement)
            interaction.install(in: content)
            updateGeometry()
        }
        .gesture(SpatialTapGesture().targetedToEntity(where: .has(ArchiveNavigationTarget.self)).onEnded { select($0) })
        .modifier(TargetedArchiveGestures(controller: interaction))
        .overlay(alignment: .bottom) {
            Text(interaction.isManipulating ? "Moving archive" : "Pinch & drag: move · Two hands: zoom & rotate · Double pinch: focus")
                .font(.caption2).padding(6).background(.regularMaterial, in: Capsule())
                .allowsHitTesting(false)
        }
        .onDisappear {
            transcriptOpenTask?.cancel()
            scene.cancelTextRendering()
        }
        .onChange(of: interaction.isManipulating) { _, active in
            if !active && pendingGeometryUpdate { updateGeometry() }
        }
        .onChange(of: state.spatialResetRevision) { _, _ in interaction.reset() }
        .onChange(of: state.timeline.revision) { _, _ in updateGeometry() }
        .onChange(of: state.timeline.enabledCategories) { _, _ in updateGeometry() }
        .onChange(of: state.timeline.textRevision) { _, _ in updateTextPlanes() }
        .onChange(of: state.timeline.enabledHarnesses) { _, _ in updateGeometry() }
        .onChange(of: state.selectedSpatialSession?.key) { _, key in scene.selectSession(key: key) }
        .task {
            while !Task.isCancelled {
                if !state.isImmersiveOpen { _ = state.timeline.playback.advanceFrame() }
                scene.updatePlayhead(normalized: state.timeline.playback.normalizedPlayhead)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func select(_ value: EntityTargetValue<SpatialTapGesture.Value>) {
        guard let component = value.entity.components[TimelineSessionComponent.self] else { return }
        let point = value.convert(value.location3D, from: .local, to: scene.rootEntity)
        let fraction = Double(min(max(point.x / TimelineRealityScene.worldWidthMeters + 0.5, 0), 1))
        let timestamp = state.timeline.playback.windowStart + Int64(fraction * state.timeline.playback.duration)
        state.selectTimelineSession(key: component.sessionKey, near: timestamp)
        scheduleTranscript(component.sessionKey)
        let location = value.convert(value.location3D, from: .local, to: interaction.root)
        if interaction.shouldFocus(target: component.sessionId, point: location) { interaction.focus(on: location) }
    }

    private func scheduleTranscript(_ key: String) {
        transcriptOpenTask?.cancel()
        transcriptOpenTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
            openWindow(id: "session-transcript", value: key)
        }
    }

    private func updateGeometry() {
        guard !interaction.isManipulating else { pendingGeometryUpdate = true; return }
        pendingGeometryUpdate = false
        let snapshot = state.timeline.visibleSnapshot
        let geometryChanged = scene.update(snapshot: snapshot,
            selectedSessionKey: state.selectedSpatialSession?.key,
            enabledCategories: state.timeline.enabledCategories,
            geometryRevision: state.timeline.renderRevision)
        scene.updateTextPlanes(snapshot: snapshot,
                               panels: state.timeline.textPanels, revision: state.timeline.textRevision)
        if geometryChanged { interaction.registerTargets(in: scene.rootEntity) }
    }

    private func updateTextPlanes() {
        guard let snapshot = scene.currentSnapshot else { return }
        scene.updateTextPlanes(snapshot: snapshot,
                               panels: state.timeline.textPanels, revision: state.timeline.textRevision)
    }
}
