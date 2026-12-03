#if os(macOS)
import SwiftUI
import AgentVaultCore

/// Complete 3D Process Timeline page for AgentVault.
/// Reusable from macOS `AgentVaultApp` (and designed so its data/playback layer ports directly to visionOS).
public struct TimelinePageView: View {
    private let store: TimelineStore
    private let harnessFilter: String
    private let onOpenTranscript: (String, Int?) -> Void
    @ObservedObject private var commandBus: TimelineCommandBus

    @State private var playback: TimelinePlayback
    @State private var renderer: TimelineMetalRenderer?
    @State private var snapshot: TimelineSnapshot = .empty
    @State private var sparkline: [Int] = []
    @State private var enabledCategories: Set<TimelineEventCategory> = Set(TimelineEventCategory.allCases)
    @State private var enabledHarnesses: Set<String> = Set(HarnessKind.allCases.map(\.rawValue))
    @State private var includeSubagents: Bool = true
    @State private var hoveredSelection: TimelineSelection?
    @State private var selectedSelection: TimelineSelection?
    @State private var isLoading: Bool = false
    @State private var loadError: String?
    @State private var dataMaxTs: Int64 = Int64(Date().timeIntervalSince1970)
    @State private var showCustomWindowPopover: Bool = false
    @State private var customStartDate: Date = Date().addingTimeInterval(-6 * 3600)
    @State private var customEndDate: Date = Date()
    @State private var cameraVersion: Int = 0
    @StateObject private var handTracker = VisionHandTracker()
    @State private var handCameraController = HandCameraController()
    @State private var handControlEnabled: Bool = false
    @State private var canvasViewportSize: CGSize = CGSize(width: 1200, height: 700)

    public init(
        db: VaultDatabase,
        harnessFilter: String = "all",
        commandBus: TimelineCommandBus? = nil,
        onOpenTranscript: @escaping (String, Int?) -> Void
    ) {
        let st = TimelineStore(db: db)
        let now = Int64(Date().timeIntervalSince1970)
        self.store = st
        self.harnessFilter = harnessFilter
        self.onOpenTranscript = onOpenTranscript
        self._commandBus = ObservedObject(wrappedValue: commandBus ?? TimelineCommandBus())
        let pb = TimelinePlayback(windowStart: now - 6 * 3600, windowEnd: now)
        _playback = State(initialValue: pb)
        _renderer = State(initialValue: TimelineMetalRenderer(store: st, playback: pb))
    }

    public var body: some View {
        VStack(spacing: 0) {
            topControlBar
            Divider()
            legendBar
            Divider()

            ZStack(alignment: .topLeading) {
                if let renderer {
                    TimelineCanvasView(
                        renderer: renderer,
                        onHover: { sel in hoveredSelection = sel },
                        onSelect: { sel in selectedSelection = sel },
                        onDoubleClick: { sel in
                            selectedSelection = sel
                            cameraVersion &+= 1
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { canvasViewportSize = geo.size }
                                .onChange(of: geo.size) { _, newSize in canvasViewportSize = newSize }
                        }
                    )

                    axisLabelsOverlay(renderer: renderer)
                        .allowsHitTesting(false)

                    if handControlEnabled {
                        spatialReticleOverlay
                            .allowsHitTesting(false)
                    }
                } else {
                    ContentUnavailableView(
                        "Metal Unavailable",
                        systemImage: "exclamationmark.triangle",
                        description: Text("A Metal-capable GPU is required to render the 3D process timeline.")
                    )
                }

                // Top-left live HUD & camera hint
                VStack(alignment: .leading, spacing: 6) {
                    if isLoading {
                        Label("Loading time window...", systemImage: "hourglass")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    } else if let loadError {
                        Label(loadError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    } else if snapshot.sessions.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No sessions in this time window")
                                .font(.caption.weight(.semibold))
                            Text("Try a wider window preset (24h / 7d) or custom range.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }

                    if let hover = hoveredSelection {
                        hoverBadge(hover)
                    }
                }
                .padding(12)

                // Top-right selected session quick inspector
                if let selected = selectedSelection {
                    VStack {
                        HStack {
                            Spacer()
                            selectionInspector(selected)
                        }
                        Spacer()
                    }
                    .padding(12)
                }

                // Bottom-left navigation hint
                VStack {
                    Spacer()
                    HStack {
                        Text(handControlEnabled
                             ? "R Pinch+Drag: Pan  •  L Pinch+Drag: Orbit  •  2-Hand Spread: Zoom  •  Pinch Tap: Select"
                             : "Drag: Orbit  •  Shift/Right-Drag: Pan  •  Scroll/Pinch: Zoom  •  Double-Click: Focus Ribbon")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.68))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.45), in: Capsule())
                        Spacer()
                    }
                }
                .padding(10)
                .allowsHitTesting(false)

                // Bottom-right webcam hand-tracking PIP overlay
                if handControlEnabled {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            HandPreviewPIPView(tracker: handTracker) {
                                setHandControlEnabled(false)
                            }
                        }
                    }
                    .padding(12)
                }
            }

            .anchorPreference(key: VisualizationBoundsPreference.self, value: .bounds) { $0 }

            Divider()
            playbackBar
        }
        .task {
            await initializeAndLoad()
            await drainCommandBus()
        }
        .onChange(of: commandBus.revision) { _, _ in
            Task { await drainCommandBus() }
        }
        .onDisappear {
            if handControlEnabled {
                setHandControlEnabled(false)
            }
        }
        .onChange(of: harnessFilter) { _, _ in
            Task { await reloadSnapshot(resetCamera: false) }
        }
        .onChange(of: includeSubagents) { _, _ in
            Task { await reloadSnapshot(resetCamera: false) }
        }
    }

    // MARK: - Top Control Bar

    private var topControlBar: some View {
        HStack(spacing: 12) {
            Picker("Window", selection: Binding(
                get: { playback.preset },
                set: { newPreset in
                    playback.applyPreset(newPreset, anchoredToEnd: dataMaxTs)
                    customStartDate = Date(timeIntervalSince1970: TimeInterval(playback.windowStart))
                    customEndDate = Date(timeIntervalSince1970: TimeInterval(playback.windowEnd))
                    Task { await reloadSnapshot(resetCamera: true) }
                }
            )) {
                ForEach(TimelineWindowPreset.allCases) { p in
                    Text(p.rawValue).tag(p)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 285)

            Button {
                customStartDate = Date(timeIntervalSince1970: TimeInterval(playback.windowStart))
                customEndDate = Date(timeIntervalSince1970: TimeInterval(playback.windowEnd))
                showCustomWindowPopover.toggle()
            } label: {
                Label("Custom Window", systemImage: "calendar.badge.clock")
                    .font(.caption.weight(.medium))
            }
            .popover(isPresented: $showCustomWindowPopover) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Custom Time Window")
                        .font(.headline)
                    DatePicker("Start", selection: $customStartDate)
                    DatePicker("End", selection: $customEndDate)
                    HStack {
                        Spacer()
                        Button("Apply") {
                            let s = Int64(customStartDate.timeIntervalSince1970)
                            let e = max(Int64(customEndDate.timeIntervalSince1970), s + 60)
                            playback.setWindow(start: s, end: e)
                            playback.seek(to: Double(s))
                            showCustomWindowPopover = false
                            Task { await reloadSnapshot(resetCamera: true) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(14)
                .frame(width: 300)
            }

            Toggle("Subagents", isOn: $includeSubagents)
                .toggleStyle(.checkbox)
                .font(.caption)

            Spacer()

            HStack(spacing: 10) {
                Label("\(snapshot.sessions.count) sessions", systemImage: "square.stack.3d.up")
                Label("\(snapshot.totalEvents) events", systemImage: "waveform.path.ecg")
                if !snapshot.tethers.isEmpty {
                    Label("\(snapshot.tethers.count) tethers", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            Button {
                setHandControlEnabled(!handControlEnabled)
            } label: {
                Label(
                    handControlEnabled ? "Hands On" : "Hands",
                    systemImage: handControlEnabled ? "hand.raised.fingers.spread.fill" : "hand.raised.fingers.spread"
                )
                .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .tint(handControlEnabled ? .green : .secondary)
            .help("Toggle Vision Pro–style webcam hand-tracking navigation")

            Button {
                renderer?.camera.resetOverview(minZ: snapshot.minZ, maxZ: snapshot.maxZ)
                cameraVersion &+= 1
            } label: {
                Label("Reset View", systemImage: "arrow.counterclockwise")
                    .font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Event & Harness Legend Bar

    private var legendBar: some View {
        HStack(spacing: 8) {
            Text("Flashes:")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach([TimelineEventCategory.toolCall, .error, .user, .assistant, .thinking], id: \.self) { cat in
                let isOn = enabledCategories.contains(cat)
                let c = Color(red: Double(cat.rgb.x), green: Double(cat.rgb.y), blue: Double(cat.rgb.z))
                Button {
                    if isOn {
                        enabledCategories.remove(cat)
                    } else {
                        enabledCategories.insert(cat)
                    }
                    renderer?.updateCategoryFilter(enabledCategories)
                } label: {
                    HStack(spacing: 4) {
                        Circle().fill(c).frame(width: 7, height: 7)
                        Text(cat.label).font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(isOn ? c.opacity(0.18) : Color.secondary.opacity(0.08), in: Capsule())
                    .overlay(Capsule().stroke(isOn ? c.opacity(0.6) : Color.clear, lineWidth: 0.75))
                    .opacity(isOn ? 1.0 : 0.45)
                }
                .buttonStyle(.plain)
            }

            Divider().frame(height: 14)

            Text("Harnesses:")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(HarnessKind.allCases, id: \.self) { h in
                let isOn = enabledHarnesses.contains(h.rawValue)
                let rgb = TimelineHarnessPalette.rgb(for: h.rawValue)
                let c = Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
                Button {
                    if isOn {
                        enabledHarnesses.remove(h.rawValue)
                    } else {
                        enabledHarnesses.insert(h.rawValue)
                    }
                    renderer?.updateHarnessFilter(enabledHarnesses)
                } label: {
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 10, height: 4)
                        Text(h.displayName).font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(isOn ? c.opacity(0.18) : Color.secondary.opacity(0.08), in: Capsule())
                    .overlay(Capsule().stroke(isOn ? c.opacity(0.6) : Color.clear, lineWidth: 0.75))
                    .opacity(isOn ? 1.0 : 0.45)
                }
                .buttonStyle(.plain)
            }

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }

    // MARK: - Playback & Scrubber Bar

    private var playbackBar: some View {
        HStack(spacing: 12) {
            Button {
                playback.togglePlay()
            } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.space, modifiers: [])

            Picker("Speed", selection: $playback.speed) {
                ForEach(TimelinePlaybackSpeed.allCases) { spd in
                    Text(spd.label).tag(spd)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 185)

            Text(formatTimestamp(Int64(playback.playhead)))
                .font(.caption.monospacedDigit().weight(.semibold))
                .frame(width: 132, alignment: .leading)

            // Density sparkline + scrubber
            ZStack(alignment: .leading) {
                GeometryReader { geo in
                    let maxBin = max(sparkline.max() ?? 1, 1)
                    HStack(alignment: .bottom, spacing: 1) {
                        ForEach(Array(sparkline.enumerated()), id: \.offset) { _, val in
                            let h = max(2, CGFloat(val) / CGFloat(maxBin) * (geo.size.height - 4))
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.accentColor.opacity(0.35))
                                .frame(height: h)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

                    // Playhead marker on sparkline
                    let px = CGFloat(playback.normalizedPlayhead) * geo.size.width
                    Rectangle()
                        .fill(Color.cyan)
                        .frame(width: 2, height: geo.size.height)
                        .offset(x: px)
                }
                .frame(height: 26)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            // Use normalized x against an approximate width via GeometryReader below
                            playback.pause()
                            _ = value
                        }
                )

                Slider(
                    value: Binding(
                        get: { playback.normalizedPlayhead },
                        set: { playback.normalizedPlayhead = $0 }
                    ),
                    in: 0...1
                )
                .opacity(0.85)
            }
            .frame(height: 28)

            Text(formatTimestamp(playback.windowEnd))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 118, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Overlays

    private func hoverBadge(_ sel: TimelineSelection) -> some View {
        let hRgb = TimelineHarnessPalette.rgb(for: sel.harness)
        let hCol = Color(red: Double(hRgb.x), green: Double(hRgb.y), blue: Double(hRgb.z))
        return HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(hCol).frame(width: 4, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(TimelineHarnessPalette.displayName(for: sel.harness))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(hCol)
                    Text(sel.sessionTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(formatTimestamp(sel.eventTs))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let cat = sel.category {
                        let eCol = Color(red: Double(cat.rgb.x), green: Double(cat.rgb.y), blue: Double(cat.rgb.z))
                        Text(cat.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(eCol)
                    }
                    if let tool = sel.toolName, !tool.isEmpty {
                        Text(tool)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: 420, alignment: .leading)
    }

    private func selectionInspector(_ sel: TimelineSelection) -> some View {
        let hRgb = TimelineHarnessPalette.rgb(for: sel.harness)
        let hCol = Color(red: Double(hRgb.x), green: Double(hRgb.y), blue: Double(hRgb.z))
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle().fill(hCol).frame(width: 8, height: 8)
                Text(TimelineHarnessPalette.displayName(for: sel.harness))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(hCol)
                Spacer()
                Button {
                    selectedSelection = nil
                    renderer?.selectedSessionKey = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Text(sel.sessionTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)

            Text("Time: \(formatTimestamp(sel.eventTs))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button {
                    renderer?.focusOnSession(sel.sessionKey)
                } label: {
                    Label("Zoom In", systemImage: "plus.magnifyingglass")
                        .font(.caption)
                }
                .buttonStyle(.bordered)

                Button {
                    onOpenTranscript(sel.sessionKey, sel.eventSeq)
                } label: {
                    Label("Open Transcript", systemImage: "doc.text")
                        .font(.caption)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Projected 3D Axis & Time-Tick Labels

    @ViewBuilder
    private func axisLabelsOverlay(renderer: TimelineMetalRenderer) -> some View {
        let _ = cameraVersion // Re-evaluate projection when camera moves
        GeometryReader { geo in
            let size = geo.size
            let halfX = renderer.worldLengthX * 0.5
            let maxZ = max(snapshot.maxZ + 2.5, 6.0)
            let spanSeconds = max(snapshot.windowEnd - snapshot.windowStart, 1)

            ZStack {
                // X-axis label (Time) at the right tip of the center spine
                if let pX = renderer.camera.project(SIMD3<Float>(halfX + 2.2, 0.2, 0), viewportSize: size) {
                    axisTag("X  TIME →", color: .cyan)
                        .position(pX)
                }

                // Y-axis label (Event / Message Size) at the top of the green origin post
                if let pY = renderer.camera.project(SIMD3<Float>(-halfX, renderer.ribbonHeightY + 1.5, 0), viewportSize: size) {
                    axisTag("Y  MSG SIZE ↑", color: .green)
                        .position(pY)
                }

                // Z-axis label (Sessions) at the positive Z end
                if let pZ = renderer.camera.project(SIMD3<Float>(-halfX, 0.25, maxZ + 1.8), viewportSize: size) {
                    axisTag("Z  SESSIONS (Lanes)", color: .orange)
                        .position(pZ)
                }

                // Timestamp tick labels along the X-axis center spine (z = 0)
                ForEach(0...6, id: \.self) { i in
                    let frac = Double(i) / 6.0
                    let x = -halfX + Float(frac) * renderer.worldLengthX
                    let ts = snapshot.windowStart + Int64(frac * Double(spanSeconds))
                    if let pt = renderer.camera.project(SIMD3<Float>(x, -0.35, 0), viewportSize: size),
                       pt.x > 24 && pt.x < size.width - 24 && pt.y > 20 && pt.y < size.height - 24 {
                        Text(formatAxisTick(ts, spanSeconds: spanSeconds))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.cyan.opacity(0.88))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                            .position(pt)
                    }
                }
            }
        }
    }

    private func axisTag(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.black.opacity(0.72), in: Capsule())
            .overlay(Capsule().stroke(color.opacity(0.65), lineWidth: 0.75))
    }

    private func formatAxisTick(_ ts: Int64, spanSeconds: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ts))
        let f = DateFormatter()
        f.dateFormat = spanSeconds > 86400 ? "MMM d HH:mm" : "HH:mm"
        return f.string(from: d)
    }

    // MARK: - Hand Tracking Spatial Reticle & Wiring

    @ViewBuilder
    private var spatialReticleOverlay: some View {
        let frame = handTracker.latestFrame
        if let normPt = frame.reticlePoint {
            GeometryReader { geo in
                let x = normPt.x * geo.size.width
                let y = normPt.y * geo.size.height
                let isPinched = frame.reticlePinched
                let primaryChirality = frame.hands.first?.chirality ?? .right
                let accent: Color = isPinched
                    ? .green
                    : (primaryChirality == .left ? .orange : .cyan)

                ZStack {
                    // Outer halo ring
                    Circle()
                        .stroke(accent.opacity(isPinched ? 0.95 : 0.72), lineWidth: isPinched ? 2.5 : 1.5)
                        .frame(width: isPinched ? 18 : 30, height: isPinched ? 18 : 30)
                        .shadow(color: accent.opacity(0.6), radius: isPinched ? 8 : 4)

                    // Center dot
                    Circle()
                        .fill(accent)
                        .frame(width: isPinched ? 8 : 5, height: isPinched ? 8 : 5)

                    // Subtle handedness tag next to reticle when open
                    if !isPinched && frame.hands.count == 1 {
                        Text(primaryChirality == .left ? "L" : "R")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(accent)
                            .offset(x: 18, y: -14)
                    }
                }
                .position(x: x, y: y)
                .animation(.easeOut(duration: 0.06), value: isPinched)
            }
        }
    }

    private func setHandControlEnabled(_ enabled: Bool) {
        handControlEnabled = enabled
        if enabled {
            handTracker.onFrame = { frame in
                guard let renderer else { return }
                handCameraController.apply(
                    frame: frame,
                    to: renderer,
                    viewportSize: canvasViewportSize,
                    onHover: { sel in hoveredSelection = sel },
                    onSelect: { sel in selectedSelection = sel },
                    onDoubleTap: { sel in
                        selectedSelection = sel
                        cameraVersion &+= 1
                    }
                )
            }
            handTracker.start()
        } else {
            handTracker.onFrame = nil
            handTracker.stop()
        }
    }

    // MARK: - Data Loading

    private func initializeAndLoad() async {
        renderer?.onCameraChanged = {
            cameraVersion &+= 1
        }
        let st = self.store
        let bounds = await Task.detached(priority: .userInitiated) {
            try? st.fetchTimeBounds()
        }.value

        if let bounds {
            dataMaxTs = bounds.maxTs
            playback.applyPreset(playback.preset, anchoredToEnd: bounds.maxTs)
            customStartDate = Date(timeIntervalSince1970: TimeInterval(playback.windowStart))
            customEndDate = Date(timeIntervalSince1970: TimeInterval(playback.windowEnd))
        }
        await reloadSnapshot(resetCamera: true)
    }

    private func reloadSnapshot(resetCamera: Bool) async {
        isLoading = true
        loadError = nil
        let st = self.store
        let start = playback.windowStart
        let end = playback.windowEnd
        let incSub = includeSubagents

        do {
            let (snap, bins) = try await Task.detached(priority: .userInitiated) {
                let s = try st.fetchSnapshot(
                    start: start,
                    end: end,
                    harness: nil,
                    includeSubagents: incSub
                )
                let b = try st.fetchDensitySparkline(
                    start: start,
                    end: end,
                    bins: 120,
                    harness: nil
                )
                return (s, b)
            }.value

            snapshot = snap
            sparkline = bins
            renderer?.updateSnapshot(snap, resetCamera: resetCamera)
            cameraVersion &+= 1
        } catch {
            loadError = "Failed to load timeline: \(error.localizedDescription)"
        }
        isLoading = false
    }

    private func formatTimestamp(_ ts: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ts))
        let f = DateFormatter()
        f.dateFormat = "MMM d, HH:mm:ss"
        return f.string(from: d)
    }

    // MARK: - Voice Command Bus Handling

    private func drainCommandBus() async {
        let commands = commandBus.drain()
        guard !commands.isEmpty else { return }

        var needsReload = false
        var shouldResetCamera = false

        for cmd in commands {
            switch cmd {
            case .setPreset(let preset):
                playback.applyPreset(preset, anchoredToEnd: dataMaxTs)
                customStartDate = Date(timeIntervalSince1970: TimeInterval(playback.windowStart))
                customEndDate = Date(timeIntervalSince1970: TimeInterval(playback.windowEnd))
                needsReload = true
                shouldResetCamera = true

            case .setCustomRange(let startTs, let endTs):
                let safeEnd = max(endTs, startTs + 60)
                playback.setWindow(start: startTs, end: safeEnd)
                playback.seek(to: Double(startTs))
                customStartDate = Date(timeIntervalSince1970: TimeInterval(startTs))
                customEndDate = Date(timeIntervalSince1970: TimeInterval(safeEnd))
                needsReload = true
                shouldResetCamera = true

            case .setHarnesses(let harnesses):
                if harnesses.isEmpty {
                    enabledHarnesses = Set(HarnessKind.allCases.map(\.rawValue))
                } else {
                    enabledHarnesses = Set(harnesses)
                }
                renderer?.updateHarnessFilter(enabledHarnesses)

            case .setCategories(let categories):
                if categories.isEmpty {
                    enabledCategories = Set(TimelineEventCategory.allCases)
                } else {
                    enabledCategories = Set(categories)
                }
                renderer?.updateCategoryFilter(enabledCategories)

            case .setSubagents(let enabled):
                includeSubagents = enabled
                needsReload = true

            case .playback(let action, let speed):
                if let speed {
                    playback.speed = speed
                }
                switch action {
                case "play": playback.play()
                case "pause": playback.pause()
                case "toggle": playback.togglePlay()
                case "reset":
                    playback.pause()
                    playback.seek(to: Double(playback.windowStart))
                default: break
                }

            case .camera(let action):
                switch action {
                case "reset":
                    renderer?.camera.resetOverview(minZ: snapshot.minZ, maxZ: snapshot.maxZ)
                    cameraVersion &+= 1
                case "zoom_in":
                    renderer?.camera.zoom(delta: 4.5)
                    cameraVersion &+= 1
                case "zoom_out":
                    renderer?.camera.zoom(delta: -4.5)
                    cameraVersion &+= 1
                case "focus_latest":
                    if let latest = snapshot.sessions.max(by: { $0.endedAt < $1.endedAt }) {
                        renderer?.focusOnSession(latest.key)
                        cameraVersion &+= 1
                    }
                default: break
                }

            case .setHandControl(let enabled):
                setHandControlEnabled(enabled)

            case .resetFilters:
                enabledHarnesses = Set(HarnessKind.allCases.map(\.rawValue))
                enabledCategories = Set(TimelineEventCategory.allCases)
                includeSubagents = true
                renderer?.updateHarnessFilter(enabledHarnesses)
                renderer?.updateCategoryFilter(enabledCategories)
                renderer?.camera.resetOverview(minZ: snapshot.minZ, maxZ: snapshot.maxZ)
                cameraVersion &+= 1
                needsReload = true
            }
        }

        if needsReload {
            await reloadSnapshot(resetCamera: shouldResetCamera)
        }
    }
}
#endif
