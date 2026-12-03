import SwiftUI
import RealityKit
import AgentVaultCore
import AgentVaultTimeline

/// Both timeline surfaces bind to this state, so entering immersion or syncing cannot reset it.
struct VisionTimelineControls: View {
    @Bindable var timeline: SpatialTimelineModel
    let reload: () -> Void
    @State private var showCustom = false
    @State private var start = Date()
    @State private var end = Date()

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Picker("Window", selection: Binding(get: { timeline.isCustomWindow ? "custom" : timeline.playback.preset.rawValue }, set: {
                    if let preset = TimelineWindowPreset(rawValue: $0) { timeline.applyPreset(preset); reload() }
                })) {
                    ForEach(TimelineWindowPreset.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    if timeline.isCustomWindow { Text("Custom").tag("custom") }
                }
                .pickerStyle(.segmented)
                .frame(width: 300)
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
                Toggle("Subagents", isOn: $timeline.includeSubagents)
                    .onChange(of: timeline.includeSubagents) { _, _ in reload() }
                Spacer()
                Text("\(timeline.visibleSnapshot.sessions.count) sessions · \(timeline.visibleSnapshot.totalEvents) events")
                    .font(.caption.monospacedDigit())
            }
            HStack {
                Text("Flashes:").font(.caption)
                ForEach(TimelineEventCategory.allCases, id: \.self) { category in
                    filterButton(category.label, color: Color(red: Double(category.rgb.x), green: Double(category.rgb.y), blue: Double(category.rgb.z)),
                        selected: timeline.enabledCategories.contains(category)) {
                        if !timeline.enabledCategories.insert(category).inserted { timeline.enabledCategories.remove(category) }
                    }
                }
                Spacer()
                Menu("Harnesses") {
                    ForEach(HarnessKind.allCases, id: \.self) { harness in
                        Toggle(harness.displayName, isOn: Binding(get: { timeline.enabledHarnesses.contains(harness.rawValue) }, set: {
                            if $0 { timeline.enabledHarnesses.insert(harness.rawValue) }
                            else { timeline.enabledHarnesses.remove(harness.rawValue) }
                        }))
                    }
                }
            }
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

    private func filterButton(_ title: String, color: Color, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title) } icon: { Circle().fill(color).frame(width: 7, height: 7) }
                .font(.caption)
                .opacity(selected ? 1 : 0.4)
        }
        .buttonStyle(.bordered)
        .tint(selected ? color : .secondary)
        .controlSize(.small)
    }

    private func timestamp(_ value: Double) -> String {
        Date(timeIntervalSince1970: value).formatted(.dateTime.month(.abbreviated).day().hour().minute().second())
    }
}

/// A real interactive timeline in the main window, using the same snapshot as immersion.
struct VisionTimelinePreview: View {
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
        .gesture(
            SpatialTapGesture(count: 2).targetedToAnyEntity()
                .onEnded { select($0, focus: true) }
                .exclusively(before: SpatialTapGesture().targetedToAnyEntity()
                    .onEnded { select($0, focus: false) })
        )
        .modifier(TargetedArchiveGestureFallback(controller: interaction))
        .overlay(alignment: .bottom) {
            Text(interaction.isManipulating ? "Moving archive" : "Pinch & drag: move · Two hands: zoom & rotate · Double pinch: focus")
                .font(.caption2).padding(6).background(.regularMaterial, in: Capsule())
                .allowsHitTesting(false)
        }
        .onChange(of: interaction.isManipulating) { _, active in
            if !active && pendingGeometryUpdate { updateGeometry() }
        }
        .onChange(of: state.spatialResetRevision) { _, _ in interaction.reset() }
        .onChange(of: state.timeline.revision) { _, _ in updateGeometry() }
        .onChange(of: state.timeline.enabledCategories) { _, _ in updateGeometry() }
        .onChange(of: state.timeline.enabledHarnesses) { _, _ in updateGeometry() }
        .onChange(of: state.selectedSpatialSession?.key) { _, _ in updateGeometry() }
        .task {
            while !Task.isCancelled {
                if !state.isImmersiveOpen { _ = state.timeline.playback.advanceFrame() }
                scene.updatePlayhead(normalized: state.timeline.playback.normalizedPlayhead)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func select(_ value: EntityTargetValue<SpatialTapGesture.Value>, focus: Bool) {
        guard let component = value.entity.components[TimelineSessionComponent.self] else { return }
        let point = value.convert(value.location3D, from: .local, to: scene.rootEntity)
        let fraction = Double(min(max(point.x / TimelineRealityScene.worldWidthMeters + 0.5, 0), 1))
        let timestamp = state.timeline.playback.windowStart + Int64(fraction * state.timeline.playback.duration)
        state.selectTimelineSession(key: component.sessionKey, near: timestamp)
        if focus { interaction.focus(on: value.convert(value.location3D, from: .local, to: interaction.root)) }
    }

    private func updateGeometry() {
        guard !interaction.isManipulating else { pendingGeometryUpdate = true; return }
        pendingGeometryUpdate = false
        scene.update(snapshot: state.timeline.visibleSnapshot,
            selectedSessionKey: state.selectedSpatialSession?.key,
            enabledCategories: state.timeline.enabledCategories)
        interaction.registerTargets(in: scene.rootEntity)
    }
}
