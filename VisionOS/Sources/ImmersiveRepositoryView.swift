import AgentVaultTimeline
import RealityKit
import SwiftUI

@MainActor
final class RepositoryRoomSession: ObservableObject {
    let scene = RepositoryRealityModel()
    var name = ""
    @Published var selection: String?
    @Published var scope = ""
    @Published var page = 0
    @Published var visualization = UserDefaults.standard.string(forKey: "code.visualization") ?? "Spiral Tree" {
        didSet { UserDefaults.standard.set(visualization, forKey: "code.visualization") }
    }
    @Published var spacing = UserDefaults.standard.object(forKey: "code.spacing") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(spacing, forKey: "code.spacing") }
    }
    @Published var showCode = false
}

struct ImmersiveRepositoryView: View {
    @ObservedObject var state: VisionAppState
    @Environment(\.dismissImmersiveSpace) private var dismiss

    var body: some View {
        if let room = state.codeRoom {
            RepositoryRoomContent(room: room)
                .id(ObjectIdentifier(room))
        } else {
            VStack {
                Text("Choose a repository in Code")
                Button("Exit immersive space") { Task { await dismiss() } }
            }.padding().glassBackgroundEffect()
        }
    }
}

private struct RepositoryRoomContent: View {
    @ObservedObject var room: RepositoryRoomSession
    @StateObject private var interaction = NativeSpatialInteractionController()
    @Environment(\.dismissImmersiveSpace) private var dismiss

    var body: some View {
        RealityView { content, attachments in
            let origin = Entity()
            origin.position = [0, 1.35, -1.9]
            origin.addChild(interaction.root)
            interaction.root.addChild(room.scene.placement)
            room.scene.setViewport([1.35, 0.9])
            room.scene.fit()
            content.add(origin)
            interaction.install(in: content)
            if let deck = attachments.entity(for: "controls") {
                deck.position = [0, 0.82, -1.4]
                content.add(deck)
            }
        } attachments: {
            Attachment(id: "controls") {
                VStack(spacing: 10) {
                    Text(room.name).font(.headline)
                    if let selection = room.selection { Text(selection).font(.caption).lineLimit(1) }
                    Text("Pinch and drag to move · Pinch with both hands to scale and rotate")
                        .font(.caption)
                    HStack {
                        Picker("Visualization", selection: $room.visualization) {
                            Text("Spiral Tree").tag("Spiral Tree")
                            Text("Memory Palace").tag("Memory Palace")
                        }
                        Slider(value: $room.spacing, in: 0.5...4) { Text("Folder spacing") }
                            .frame(width: 180)
                        if room.visualization == "Memory Palace" {
                            Toggle("Show code", isOn: $room.showCode)
                        }
                        Button("Recenter", systemImage: "viewfinder") {
                            interaction.reset()
                            room.scene.fit()
                        }
                        Button("Exit immersive space") { Task { await dismiss() } }
                    }
                }.padding().glassBackgroundEffect()
            }
        }
        .modifier(TargetedArchiveGestures(controller: interaction))
        .simultaneousGesture(SpatialTapGesture().targetedToEntity(where: .has(ArchiveNavigationTarget.self)).onEnded { tap in
            guard interaction.owns(tap.entity), room.scene.ownsHitMesh(tap.entity) else { return }
            let point = tap.convert(tap.location3D, from: .local, to: room.scene.tree)
            guard let path = room.scene.pick(point) else { return }
            room.selection = path
            room.scene.highlight(path)
            let local = tap.convert(tap.location3D, from: .local, to: interaction.root)
            if interaction.shouldFocus(target: path, point: local) { interaction.focus(on: local) }
        })
        .onDisappear { interaction.stop() }
    }
}
