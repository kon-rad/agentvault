import SwiftUI

@main
struct AgentVaultVisionApp: App {
    @StateObject private var state = VisionAppState()
    @State private var immersionStyle: ImmersionStyle = .progressive

    var body: some Scene {
        WindowGroup(id: "main") {
            SpatialShellView(state: state)
                .onChange(of: state.immersionChoice) { _, choice in
                    immersionStyle = choice == .mixed ? .mixed : .progressive
                }
        }
        .defaultSize(width: 1180, height: 780)

        ImmersiveSpace(id: "spatial-vault") {
            ImmersiveVaultView(state: state)
        }
        .immersionStyle(selection: $immersionStyle, in: .mixed, .progressive)
    }
}
