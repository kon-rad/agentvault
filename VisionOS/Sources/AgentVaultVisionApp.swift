import AgentVaultTerminalUI
import SwiftUI
import RealityKit
import AgentVaultTimeline

@main
struct AgentVaultVisionApp: App {
    @StateObject private var state = VisionAppState()
    @State private var immersionStyle: ImmersionStyle = .progressive

    init() {
        ArchiveNavigationTarget.registerComponent()
    }

    var body: some SwiftUI.Scene {
        WindowGroup(id: "main") {
            SpatialShellView(state: state)
                .frame(minWidth: 1180, minHeight: 850)
                .onChange(of: state.immersionChoice) { _, choice in
                    immersionStyle = choice == .mixed ? .mixed : .progressive
                }
        }
        .defaultSize(width: 1320, height: 940)

        WindowGroup(id: "session-transcript", for: String.self) { $sessionKey in
            if let sessionKey {
                TranscriptColumnView(state: state, sessionKey: sessionKey)
                    .id(sessionKey)
            }
        }
        .defaultSize(width: 560, height: 900)
        .windowResizability(.contentMinSize)

        WindowGroup("Terminal", id: "live-terminal", for: TerminalWindowKey.self) { $key in
            if let key { LiveTerminalWindow(key: key).id(key) }
        }
        .defaultSize(width: 900, height: 600)

        WindowGroup("Terminals", id: "terminal-picker") { TerminalPickerView(suggestedAddress: state.endpoint?.tailscaleHost ?? state.endpoint?.host ?? "") }
            .defaultSize(width: 620, height: 540)

        ImmersiveSpace(id: "spatial-vault") {
            ZStack {
                if state.activeSpatialScene == .code {
                    ImmersiveRepositoryView(state: state)
                } else {
                    ImmersiveVaultView(state: state)
                }
            }
            .onDisappear { state.isImmersiveOpen = false }
        }
        .immersionStyle(selection: $immersionStyle, in: .mixed, .progressive)
    }
}
