import SwiftUI
import AgentVaultCore

struct TranscriptColumnView: View {
    @ObservedObject var state: VisionAppState
    @StateObject private var transcript: TranscriptColumnModel
    @SceneStorage("transcript.fontScale") private var fontScale = 1.0
    @GestureState private var pinchScale = 1.0

    init(state: VisionAppState, sessionKey: String) {
        self.state = state
        _transcript = StateObject(wrappedValue: TranscriptColumnModel(sessionKey: sessionKey))
    }

    private var title: String {
        state.sessions.first(where: { $0.key == transcript.sessionKey })?.displayTitle ?? "Session transcript"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.title3).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Smaller text", systemImage: "textformat.size.smaller") { fontScale = max(0.65, fontScale - 0.15) }
                        .labelStyle(.iconOnly)
                    Text("\(Int(fontScale * 100))%").monospacedDigit()
                    Button("Larger text", systemImage: "textformat.size.larger") { fontScale = min(2.5, fontScale + 0.15) }
                        .labelStyle(.iconOnly)
                    Spacer()
                    Button("Reload", systemImage: "arrow.clockwise") { Task { await state.loadTranscriptColumn(transcript) } }
                        .labelStyle(.iconOnly).disabled(transcript.isLoading)
                }
                HStack {
                    if transcript.isLoading { ProgressView().controlSize(.small) }
                    Text(transcript.status).font(.caption).foregroundStyle(.secondary)
                }
                Text("Move with the window bar. Resize with the corner. Pinch with two hands to zoom text.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(20)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if transcript.events.isEmpty && !transcript.isLoading {
                        ContentUnavailableView("No cached events", systemImage: "text.bubble", description: Text("Connect to your Mac and reload this column."))
                    }
                    ForEach(transcript.events, id: \.key) { event in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(event.kind.capitalized).bold()
                                if let tool = event.toolName { Text(tool) }
                                Spacer()
                                Text("#\(event.seq)").monospacedDigit()
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            Text(event.text ?? "[No text content]")
                                .font(.system(size: 17 * min(max(fontScale * pinchScale, 0.65), 2.5)))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                .padding(20)
            }
            .simultaneousGesture(MagnifyGesture()
                .updating($pinchScale) { value, scale, _ in scale = value.magnification }
                .onEnded { fontScale = min(max(fontScale * $0.magnification, 0.65), 2.5) })
        }
        .frame(minWidth: 420, minHeight: 500)
        .task { await state.loadTranscriptColumn(transcript) }
        .navigationTitle(title)
    }
}
