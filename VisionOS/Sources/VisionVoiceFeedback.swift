import SwiftUI

struct VisionVoiceFeedback: View {
    @ObservedObject var controller: VisionVoiceController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { controller.toggleRecording() } label: {
                    Label(controller.isRecording ? "Finish speaking" : controller.isStarting ? "Preparing microphone…" : "Voice",
                        systemImage: controller.isRecording ? "stop.circle.fill" : "mic.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.isRecording ? .red : .accentColor)
                .disabled(controller.isProcessing || controller.isStarting)
                if controller.isProcessing { ProgressView().controlSize(.small); Text("Applying command…").font(.caption) }
                if controller.isRecording {
                    ProgressView(value: Double(controller.audioLevel), total: 1).frame(width: 80)
                    Text("Listening").font(.caption)
                }
                if controller.canUndo { Button("Undo") { controller.undoLastCommand() } }
            }
            if !controller.liveTranscript.isEmpty || controller.isRecording {
                Text(controller.liveTranscript.isEmpty ? "Speak a command…" : controller.liveTranscript)
                    .font(.body).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12).background(.blue.opacity(0.16), in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityLabel("Your speech: " + controller.liveTranscript)
            }
            if let status = controller.bannerText, status != controller.liveTranscript {
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 440)
    }
}
