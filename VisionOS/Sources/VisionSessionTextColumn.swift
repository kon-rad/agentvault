import SwiftUI
import AgentVaultCore
import AgentVaultTimeline

/// A single movable spatial transcript column for the selected timeline session.
struct VisionSessionTextColumn: View {
    @ObservedObject var state: VisionAppState
    let sessionKey: String
    let onClose: () -> Void
    let onMove: (Float, Float, Float) -> Void

    @StateObject private var transcript: TranscriptColumnModel
    @State private var expandedEvents: Set<String> = []
    @State private var previousDrag = CGSize.zero

    init(state: VisionAppState, sessionKey: String,
         onClose: @escaping () -> Void,
         onMove: @escaping (Float, Float, Float) -> Void) {
        self.state = state
        self.sessionKey = sessionKey
        self.onClose = onClose
        self.onMove = onMove
        _transcript = StateObject(wrappedValue: TranscriptColumnModel(sessionKey: sessionKey))
    }

    private var session: SessionRecord? { state.selectedSpatialSession }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session?.displayTitle ?? "Session transcript")
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(session?.harness ?? "Agent") · \(session?.machine ?? "") · \(transcript.events.count) messages · \(session?.totalTokens ?? 0) tokens")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close", systemImage: "xmark") { onClose() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
            }
            HStack(spacing: 12) {
                Label("3D: grab blue rail above · two hands to tilt", systemImage: "hand.point.up.left.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.blue.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.blue, lineWidth: 2))
                    .contentShape(Rectangle())
                    .hoverEffect(.highlight)
                    .gesture(DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            let dx = value.translation.width - previousDrag.width
                            let dy = value.translation.height - previousDrag.height
                            onMove(Float(dx) * 0.001, Float(-dy) * 0.001, 0)
                            previousDrag = value.translation
                        }
                        .onEnded { _ in previousDrag = .zero })
                Button("Move left", systemImage: "arrow.left") { onMove(-0.12, 0, 0) }
                    .labelStyle(.iconOnly)
                Button("Move right", systemImage: "arrow.right") { onMove(0.12, 0, 0) }
                    .labelStyle(.iconOnly)
                Button("Move up", systemImage: "arrow.up") { onMove(0, 0.12, 0) }
                    .labelStyle(.iconOnly)
                Button("Move down", systemImage: "arrow.down") { onMove(0, -0.12, 0) }
                    .labelStyle(.iconOnly)
                Button("Nearer", systemImage: "plus.magnifyingglass") { onMove(0, 0, 0.12) }
                    .labelStyle(.iconOnly)
                Button("Farther", systemImage: "minus.magnifyingglass") { onMove(0, 0, -0.12) }
                    .labelStyle(.iconOnly)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if transcript.isLoading { ProgressView(transcript.status) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(transcript.events, id: \.key) { event in
                        if event.kind == "user" || event.kind == "assistant" {
                            eventCard(event)
                        } else {
                            DisclosureGroup(isExpanded: Binding(
                                get: { expandedEvents.contains(event.key) },
                                set: { isOpen in
                                    if isOpen { expandedEvents.insert(event.key) }
                                    else { expandedEvents.remove(event.key) }
                                }
                            )) {
                                Text(event.text ?? "[No text content]")
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 8)
                            } label: {
                                eventHeader(event)
                            }
                            .padding(12)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12)
                                .stroke(eventColor(event), lineWidth: 2))
                        }
                    }
                }
            }
            .frame(maxHeight: 900)
            .scrollIndicators(.hidden)
        }
        .padding(18)
        .frame(width: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.35), lineWidth: 1))
        .task(id: sessionKey) { await state.loadTranscriptColumn(transcript) }
    }

    private func eventCard(_ event: EventRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            eventHeader(event)
            Text(event.text ?? "[No text content]")
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .stroke(eventColor(event), lineWidth: 2))
    }

    private func eventColor(_ event: EventRecord) -> Color {
        let rgb = TimelineEventCategory.classify(kind: event.kind, isError: event.isError).rgb
        return Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }

    private func eventHeader(_ event: EventRecord) -> some View {
        HStack {
            Text(event.kind.capitalized).fontWeight(.semibold)
            if let tool = event.toolName { Text(tool) }
            Spacer()
            Text(Date(timeIntervalSince1970: Double(event.ts)), style: .time)
            Text("#\(event.seq)").monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
