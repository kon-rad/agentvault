import SwiftUI
import AgentVaultCore

struct VoiceControlButton: View {
    @ObservedObject var controller: VoiceController
    @State private var showHistoryPopover = false
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 6) {
            Button {
                controller.toggleRecording()
            } label: {
                HStack(spacing: 6) {
                    ZStack {
                        if controller.phase.isRecording {
                            Circle()
                                .stroke(Color.red.opacity(pulse ? 0.15 : 0.75), lineWidth: 2)
                                .frame(width: pulse ? 24 : 16, height: pulse ? 24 : 16)
                                .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
                        }
                        Image(systemName: iconName)
                            .foregroundStyle(iconColor)
                            .symbolEffect(.pulse, isActive: isPulsingIcon)
                    }
                    .frame(width: 18, height: 18)

                    Text(buttonLabel)
                        .font(.callout.weight(.medium))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(backgroundTint, in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(borderTint, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Voice Control · Click or ⌘⇧V to turn continuous listening on or off")
            .accessibilityValue(controller.isVoiceEnabled ? "On" : "Off")
            .onChange(of: controller.phase.isRecording) { _, recording in
                pulse = recording
            }

            Button {
                controller.refreshHistory()
                showHistoryPopover.toggle()
            } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Recent voice commands")
            .popover(isPresented: $showHistoryPopover) {
                VoiceHistoryPopover(records: controller.recentInteractions)
            }
        }
    }

    private var iconName: String {
        switch controller.phase {
        case .idle: return "mic"
        case .recording: return "mic.fill"
        case .transcribing: return "waveform"
        case .thinking: return "sparkles"
        case .applied: return "checkmark.circle.fill"
        case .clarification: return "questionmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var buttonLabel: String {
        if controller.isVoiceEnabled { return "Voice On" }
        if controller.isStartingRecording { return "Starting..." }
        switch controller.phase {
        case .idle: return "Voice Off"
        case .recording: return "Listening..."
        case .transcribing: return "Transcribing..."
        case .thinking: return "Thinking..."
        case .applied: return "Done"
        case .clarification: return "Clarify"
        case .failed: return "Voice Error"
        }
    }

    private var iconColor: Color {
        switch controller.phase {
        case .idle: return .primary
        case .recording: return .red
        case .transcribing: return .cyan
        case .thinking: return .indigo
        case .applied: return .green
        case .clarification: return .orange
        case .failed: return .red
        }
    }

    private var backgroundTint: Color {
        switch controller.phase {
        case .idle: return Color.primary.opacity(0.06)
        case .recording: return Color.red.opacity(0.16)
        case .transcribing: return Color.cyan.opacity(0.16)
        case .thinking: return Color.indigo.opacity(0.16)
        case .applied: return Color.green.opacity(0.16)
        case .clarification: return Color.orange.opacity(0.16)
        case .failed: return Color.red.opacity(0.14)
        }
    }

    private var borderTint: Color {
        switch controller.phase {
        case .idle: return Color.primary.opacity(0.12)
        case .recording: return Color.red.opacity(0.55)
        case .transcribing: return Color.cyan.opacity(0.55)
        case .thinking: return Color.indigo.opacity(0.55)
        case .applied: return Color.green.opacity(0.55)
        case .clarification: return Color.orange.opacity(0.55)
        case .failed: return Color.red.opacity(0.55)
        }
    }

    private var isPulsingIcon: Bool {
        switch controller.phase {
        case .transcribing, .thinking: return true
        default: return false
        }
    }
}

// MARK: - Feedback Within the Visualization

struct VoiceFeedbackOverlay: View {
    @ObservedObject var controller: VoiceController
    let onOpenSettings: () -> Void
    @State private var showJSONPopover = false

    var body: some View {
        Group {
            switch controller.displayPhase {
            case .idle:
                EmptyView()

            case .recording(let level, let partial):
                recordingPill(level: level, partial: partial)

            case .transcribing:
                transcribingPill

            case .thinking(let transcript):
                thinkingPill(transcript: transcript)

            case .applied(let summary, let opsCount, _, let rawJson):
                appliedToast(summary: summary, opsCount: opsCount, rawJson: rawJson)

            case .clarification(let message, let transcript):
                clarificationToast(message: message, transcript: transcript)

            case .failed(let error):
                failedToast(error: error)
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: controller.displayPhase)
    }

    private func recordingPill(level: Float, partial: String) -> some View {
        HStack(spacing: 12) {
            VoiceWaveformBars(level: level, color: .red)
                .frame(width: 28, height: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(partial.isEmpty ? "Listening... speak a command" : "\"\(partial)\"")
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .frame(maxWidth: 380, alignment: .leading)
                Text(controller.isVoiceEnabled
                     ? "Pause to send · Stays on for your next command · Esc to turn off"
                     : "Release ⌥Space or pause to finish · Esc to cancel")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Button(controller.isVoiceEnabled ? "Turn Off" : "Send") {
                if controller.isVoiceEnabled { controller.cancelRecording() }
                else { controller.stopAndProcess() }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)

            Button {
                controller.cancelRecording()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.red.opacity(0.45), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.18), radius: 12, y: 4)
    }

    private var transcribingPill: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .tint(.cyan)
            Image(systemName: "waveform")
                .foregroundStyle(.cyan)
            Text("Transcribing speech...")
                .font(.callout.weight(.medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.cyan.opacity(0.45), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 10, y: 4)
    }

    private func thinkingPill(transcript: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .tint(.indigo)
            VStack(alignment: .leading, spacing: 2) {
                Text("Thinking...")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.indigo)
                Text("\"\(transcript)\"")
                    .font(.callout)
                    .lineLimit(2)
                    .frame(maxWidth: 420, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.indigo.opacity(0.45), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 10, y: 4)
    }

    private func appliedToast(summary: String, opsCount: Int, rawJson: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(summary)
                .font(.callout.weight(.medium))
                .lineLimit(2)

            if controller.canUndo {
                Button("Undo") {
                    controller.undoLastCommand()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let rawJson, !rawJson.isEmpty {
                Button("JSON") {
                    showJSONPopover.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .popover(isPresented: $showJSONPopover) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Voice Command JSON (\(opsCount) ops)")
                            .font(.headline)
                        ScrollView {
                            Text(rawJson)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(width: 420, height: 220)
                    }
                    .padding(14)
                }
            }

            Button {
                controller.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.green.opacity(0.45), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 10, y: 4)
    }

    private func clarificationToast(message: String, transcript: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "questionmark.circle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(message)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                if let transcript, !transcript.isEmpty {
                    Text("Heard: \"\(transcript)\"")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Button("Try Again") {
                controller.dismissBanner()
                if !controller.phase.isRecording && !controller.isStartingRecording {
                    controller.cancelRecording()
                    controller.toggleRecording()
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)

            Button {
                controller.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.orange.opacity(0.45), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 10, y: 4)
    }

    private func failedToast(error: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(error)
                .font(.caption.weight(.medium))
                .lineLimit(3)
                .frame(maxWidth: 380, alignment: .leading)

            Button("Settings") {
                controller.dismissBanner()
                onOpenSettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Retry") {
                controller.dismissBanner()
                if !controller.phase.isRecording && !controller.isStartingRecording {
                    controller.cancelRecording()
                    controller.toggleRecording()
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)

            Button {
                controller.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.red.opacity(0.45), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 10, y: 4)
    }
}

// MARK: - Live 5-Bar RMS Waveform

struct VoiceWaveformBars: View {
    let level: Float
    let color: Color

    private let weights: [CGFloat] = [0.45, 0.85, 1.0, 0.78, 0.5]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<5, id: \.self) { idx in
                let clamped = CGFloat(min(max(level, 0.08), 1.0))
                let height = max(3, 18 * clamped * weights[idx])
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(color)
                    .frame(width: 3, height: height)
                    .animation(.easeOut(duration: 0.07), value: level)
            }
        }
    }
}

// MARK: - Recent Voice History Popover

private struct VoiceHistoryPopover: View {
    let records: [VoiceInteractionRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Voice Command History", systemImage: "waveform.and.mic")
                    .font(.headline)
                Spacer()
                Text("\(records.count) turns")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if records.isEmpty {
                Text("No voice commands logged yet. Click Voice or hold ⌥Space to try one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(records) { rec in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(rec.executionStatus)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(statusColor(rec.executionStatus).opacity(0.16), in: Capsule())
                                        .foregroundStyle(statusColor(rec.executionStatus))
                                    Text("\(rec.sttLatencyMs)ms STT · \(rec.llmLatencyMs)ms LLM")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(Date(timeIntervalSince1970: TimeInterval(rec.createdAt)), style: .relative)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                if !rec.correctedTranscript.isEmpty {
                                    Text("\"\(rec.correctedTranscript)\"")
                                        .font(.caption.weight(.medium))
                                        .lineLimit(2)
                                }
                                if let summary = rec.appliedSummary, !summary.isEmpty {
                                    Text(summary)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                } else if let err = rec.errorMessage, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(2)
                                }
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 340)
            }
        }
        .padding(14)
        .frame(width: 420)
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "applied": return .green
        case "clarification": return .orange
        case "undone": return .secondary
        default: return .red
        }
    }
}
