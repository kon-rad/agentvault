import AgentVaultCore
import AgentVaultTimeline
import RealityKit
import SwiftUI

@MainActor
final class RepositoryRoomSession: ObservableObject {
    let scene = RepositoryRealityModel()
    let interaction = NativeSpatialInteractionController()
    var name = ""
    @Published var selection: String?
    @Published var snapshot: RepositorySnapshot?
    var client: VaultRemoteClient?
    var sourceKind: RepositorySource.Kind = .local
    @Published var scope = ""
    @Published var page = 0
    @Published var visualization = UserDefaults.standard.string(forKey: "code.visualization") ?? "Spiral Tree" {
        didSet { UserDefaults.standard.set(visualization, forKey: "code.visualization") }
    }
    @Published var spacing = UserDefaults.standard.object(forKey: "code.spacing") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(spacing, forKey: "code.spacing") }
    }
    @Published var showCode = false
    @Published var codePage = 0
    @Published var codePageCount = 0
    @Published var codeError: String?
    @Published var isManipulating = false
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
    @ObservedObject private var interaction: NativeSpatialInteractionController
    @Environment(\.dismissImmersiveSpace) private var dismiss

    init(room: RepositoryRoomSession) {
        self.room = room
        self.interaction = room.interaction
    }

    var body: some View {
        RealityView { content, attachments in
            let origin = Entity()
            origin.position = [0, 1.35, -1.9]
            origin.addChild(interaction.root)
            interaction.root.addChild(room.scene.placement)
            room.scene.setViewport([1.35, 0.9], immersive: true)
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
                    if let codeError = room.codeError { Text(codeError).font(.caption) }
                    Text("Pinch and drag to move · Pinch with both hands to scale and rotate")
                        .font(.caption)
                    HStack {
                        if !room.scope.isEmpty {
                            Button("Up", systemImage: "arrow.up") {
                                room.scope = RepositoryDirectoryPage.parent(of: room.scope)
                                room.page = 0
                            }
                        }
                        if let path = room.selection, room.scene.isFolder(path), path != room.scope {
                            Button("Open folder") { room.scope = path; room.page = 0 }
                        }
                        if room.scene.pages > 1 {
                            Button("Previous page", systemImage: "chevron.left") { room.page = max(0, room.page - 1) }
                                .disabled(room.page == 0).labelStyle(.iconOnly)
                            Text("\(room.page + 1) / \(room.scene.pages)").font(.caption.monospacedDigit())
                            Button("Next page", systemImage: "chevron.right") { room.page = min(room.scene.pages - 1, room.page + 1) }
                                .disabled(room.page >= room.scene.pages - 1).labelStyle(.iconOnly)
                        }
                    }
                    HStack {
                        Picker("Visualization", selection: $room.visualization) {
                            Text("Spiral Tree").tag("Spiral Tree")
                            Text("Memory Palace").tag("Memory Palace")
                        }
                        Slider(value: $room.spacing, in: 0.5...4) { Text("Folder spacing") }
                            .frame(width: 180)
                        Toggle("Show code", isOn: $room.showCode)
                        if room.showCode && room.codePageCount > 1 {
                            Button("Previous code page", systemImage: "chevron.left") { room.codePage = max(0, room.codePage - 1) }
                                .disabled(room.codePage == 0).labelStyle(.iconOnly)
                            Text("\(room.codePage + 1) / \(room.codePageCount)").font(.caption.monospacedDigit())
                            Button("Next code page", systemImage: "chevron.right") { room.codePage = min(room.codePageCount - 1, room.codePage + 1) }
                                .disabled(room.codePage >= room.codePageCount - 1).labelStyle(.iconOnly)
                        }
                        Button("Recenter", systemImage: "viewfinder") {
                            interaction.reset()
                            room.scene.fit()
                        }
                        Button("Exit immersive space") { Task { await dismiss() } }
                    }
                    if let client = room.client, let snapshot = room.snapshot,
                       let path = room.selection,
                       let entry = snapshot.entries.first(where: { $0.path == path }) {
                        VisionCodeInspector(client: client, snapshot: snapshot, entry: entry, kind: room.sourceKind) {
                            room.selection = nil
                        }
                        .id(ImmersiveInspectorIdentity(source: snapshot.sourceID, indexedAt: snapshot.indexedAt, revision: snapshot.revision, path: path))
                        .frame(width: 440, height: 300)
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
        .onChange(of: interaction.isManipulating) { _, active in
            room.isManipulating = active
        }
        .onDisappear {
            room.isManipulating = false
            interaction.stop()
            // A RealityKit entity has one parent. Do not remove it if the window
            // has already reclaimed it during system-driven dismissal.
            if room.scene.placement.parent === interaction.root {
                room.scene.placement.removeFromParent()
            }
        }
    }
}

private struct ImmersiveInspectorIdentity: Hashable {
    let source: UUID
    let indexedAt: Date
    let revision: String?
    let path: String
}
