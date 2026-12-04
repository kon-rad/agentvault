import AgentVaultCore
import SwiftUI

private struct SavedHost: Codable {
    let endpoint: TerminalEndpoint
    var id: String?
    var lastSeen: Date?
    var grants: [String]?
}

@MainActor
final class TerminalDirectory: ObservableObject {
    static let shared = TerminalDirectory()
    private let storage = "AgentVault.TerminalHosts.v1"
    @Published private var hosts: [SavedHost]
    init() {
        hosts = UserDefaults.standard.data(forKey: storage).flatMap { try? JSONDecoder().decode([SavedHost].self, from: $0) } ?? []
        #if os(macOS)
        if !hosts.contains(where: { $0.endpoint == .local }) { hosts.insert(.init(endpoint: .local), at: 0) }
        #endif
    }
    var endpoints: [TerminalEndpoint] { hosts.map(\.endpoint) }
    func endpoint(for id: String) -> TerminalEndpoint? { hosts.first { $0.id == id }?.endpoint }
    fileprivate func record(_ endpoint: TerminalEndpoint) -> SavedHost? { hosts.first { $0.endpoint == endpoint } }
    func allows(_ grant: String, on endpoint: TerminalEndpoint) -> Bool {
        record(endpoint)?.grants?.contains(grant) ?? (endpoint == .local)
    }
    func save(_ endpoint: TerminalEndpoint, id: String?, grants: [String]? = nil) {
        let host = SavedHost(endpoint: endpoint, id: id, lastSeen: .now, grants: grants ?? record(endpoint)?.grants)
        if let index = hosts.firstIndex(where: { $0.endpoint == endpoint }) { hosts[index] = host }
        else { hosts.append(host) }
        if let bytes = try? JSONEncoder().encode(hosts) { UserDefaults.standard.set(bytes, forKey: storage) }
    }
}

public struct TerminalPickerView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var directory = TerminalDirectory.shared
    @State private var pairing = false
    @State private var refresh = 0

    private let suggestedAddress: String
    public init(suggestedAddress: String = "") { self.suggestedAddress = suggestedAddress }
    public var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Terminals").font(.title)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }
                Button("Pair Mac", systemImage: "plus") { pairing = true }
            }.padding()
            if directory.endpoints.isEmpty {
                ContentUnavailableView("Pair a Mac", systemImage: "terminal", description: Text("Enter the address and pairing details from the terminal host."))
            } else {
                List {
                    ForEach(directory.endpoints, id: \.self) { endpoint in
                        TerminalHostSection(endpoint: endpoint, refresh: refresh) { key in
                            openWindow(id: "live-terminal", value: key)
                        }
                    }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 340)
        .sheet(isPresented: $pairing) { TerminalPairingView(suggestedAddress: suggestedAddress) }
    }
}

private struct TerminalHostSection: View {
    let endpoint: TerminalEndpoint
    let refresh: Int
    let open: (TerminalWindowKey) -> Void
    @ObservedObject private var directory = TerminalDirectory.shared
    @State private var sessions: [TerminalSession] = []
    @State private var online = false
    @State private var status = ""
    @State private var agentsVisible = false
    @State private var busy = false
    @State private var pendingShell: TerminalRequest?

    var body: some View {
        Section {
            HStack {
                Text(endpoint.title).font(.headline)
                Spacer()
                if endpoint == .local {
                    Button(pendingShell == nil ? "New Shell" : "Recover Launch") {
                        busy = true
                        Task { await newShell() }
                    }
                    .disabled(!online || busy)
                }
                Button("New Agent") { agentsVisible = true }
                    .disabled(!online || !directory.allows("launch", on: endpoint))
            }
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            if sessions.isEmpty && online { Text("No managed sessions").foregroundStyle(.secondary) }
            ForEach(sessions) { session in
                Button {
                    open(session.key)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(session.title)
                            Text("\(endpoint.title) · \(session.status) · \(session.controller ?? "No controller")").font(.caption)
                        }
                        Spacer()
                        Text(Date(timeIntervalSince1970: session.lastActivity), style: .relative).font(.caption)
                        #if os(visionOS)
                        Label("Open beside timeline", systemImage: "macwindow.badge.plus").font(.caption)
                        #else
                        Image(systemName: "macwindow.badge.plus")
                        #endif
                    }.contentShape(Rectangle())
                }
                .accessibilityHint("Open beside timeline")
                .disabled(!online)
            }
        }
        .task(id: refresh) {
            while !Task.isCancelled {
                await load()
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        .sheet(isPresented: $agentsVisible, onDismiss: { Task { await load() } }) {
            TerminalAgentPicker(endpoint: endpoint, open: open)
        }
    }

    private func load() async {
        let expected = directory.record(endpoint)?.id
        do {
            let (id, rows, grants) = try await endpoint.withConnection { connection in
                let id = try await connection.identify(expected: expected)
                guard let rows = try await connection.exchange(.init("list")).sessions else { throw TerminalFailure("Invalid session list") }
                return (id, rows, await Array(connection.grants))
            }
            try Task.checkCancellation()
            directory.save(endpoint, id: id, grants: grants)
            sessions = rows
            if !online || status.hasPrefix("Unavailable") { status = "" }
            online = true
        } catch {
            guard !Task.isCancelled else { return }
            let seen = directory.record(endpoint)?.lastSeen.map { " · Last seen " + $0.formatted() } ?? ""
            status = "Unavailable · \(error.localizedDescription)\(seen)"
            online = false
        }
    }

    private func newShell() async {
        defer { busy = false }
        var request = pendingShell ?? TerminalRequest("new")
        if request.requestId == nil { request.requestId = UUID().uuidString }
        pendingShell = request
        do {
            let key = try await launch(request, on: endpoint, expected: directory.record(endpoint)?.id)
            pendingShell = nil
            open(key)
            await load()
        } catch {
            if (error as? TerminalFailure)?.code != nil { pendingShell = nil }
            status = error.localizedDescription
        }
    }
}

private func launch(_ request: TerminalRequest, on endpoint: TerminalEndpoint, expected: String?) async throws -> TerminalWindowKey {
    try await endpoint.withConnection { connection in
        let id = try await connection.identify(expected: expected)
        let reply = try await connection.exchange(request)
        guard let session = reply.session, session.hostId == id else { throw TerminalFailure("Host returned an invalid session") }
        return session.key
    }
}

private struct TerminalAgentPicker: View {
    let endpoint: TerminalEndpoint
    let open: (TerminalWindowKey) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: TerminalReply?
    @State private var selection: String?
    @State private var message = ""
    @State private var busy = false
    @State private var pending: TerminalRequest?

    var body: some View {
        VStack(alignment: .leading) {
            Text("New Agent on \(endpoint.title)").font(.title2)
            List(catalog?.agents ?? []) { agent in
                Button {
                    selection = agent.name
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(agent.name).bold()
                            Text([agent.role, agent.runtimeLabel, agent.model.flatMap { $0.isEmpty ? nil : $0 } ?? "Harness default"].joined(separator: " · ")).font(.caption)
                            if let reason = agent.unavailableReason { Text(reason).font(.caption) }
                        }
                        Spacer()
                        if selection == agent.name { Image(systemName: "checkmark") }
                    }.contentShape(Rectangle())
                }.disabled(!agent.available || busy || pending != nil)
            }
            if !message.isEmpty { Text(message) }
            HStack {
                Button("Close") { dismiss() }
                Spacer()
                Button(pending == nil ? "Launch on \(endpoint.title)" : "Recover Launch") {
                    busy = true
                    Task { await submit() }
                }.disabled(selection == nil || busy)
            }
        }
        .padding().frame(minWidth: 410, minHeight: 400)
        .task { await reload() }
        .interactiveDismissDisabled(busy)
    }

    private func reload() async {
        do {
            let expected = TerminalDirectory.shared.record(endpoint)?.id
            catalog = try await endpoint.withConnection { connection in
                _ = try await connection.identify(expected: expected)
                return try await connection.exchange(.init("catalog"))
            }
        } catch { message = error.localizedDescription }
    }

    private func submit() async {
        defer { busy = false }
        var request = pending ?? TerminalRequest("new")
        if pending == nil {
            request.agent = selection
            request.revision = catalog?.revision
            request.vaultId = catalog?.vaultId
            request.hostId = catalog?.hostId
            request.requestId = UUID().uuidString
            pending = request
        }
        do {
            let key = try await launch(request, on: endpoint, expected: request.hostId)
            open(key)
            dismiss()
        } catch {
            message = error.localizedDescription
            if let failure = error as? TerminalFailure, let code = failure.code {
                pending = nil
                if code == "catalog_changed" { selection = nil; await reload() }
            }
        }
    }
}

private struct TerminalPairingView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    init(suggestedAddress: String) { _address = State(initialValue: suggestedAddress) }
    @State private var port = "54739"
    @State private var fingerprint = ""
    @State private var challenge = ""
    @State private var device = ""
    @State private var control = false
    @State private var launch = false
    @State private var busy = false
    @State private var message = ""
    var body: some View {
        Form {
            Text("Pair terminal host").font(.title2)
            TextField("Host address", text: $address)
            TextField("Port", text: $port)
            TextField("Certificate fingerprint", text: $fingerprint)
            SecureField("Pairing challenge", text: $challenge)
            TextField("Name of this device", text: $device)
            Toggle("Request control", isOn: $control)
            Toggle("Request launch", isOn: $launch)
            if !message.isEmpty { Text(message).textSelection(.enabled) }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Pair") {
                    guard let number = UInt16(port) else { return }
                    let host = TerminalPairedHost(address: address, port: number, fingerprint: fingerprint)
                    let grants = ["view"] + (control ? ["control"] : []) + (launch ? ["launch"] : [])
                    busy = true
                    message = "Approve this device on \(address)."
                    Task {
                        do {
                            let key = try LiveTerminalConnection.deviceFingerprint()
                            message = "Approve this device on \(address). Compare its key fingerprint: \(key)"
                            try await LiveTerminalConnection.pair(host, challenge: challenge, deviceName: device, grants: grants)
                            let endpoint = TerminalEndpoint.paired(host)
                            let id = try await endpoint.withConnection { try await $0.identify() }
                            TerminalDirectory.shared.save(endpoint, id: id, grants: grants)
                            dismiss()
                        } catch { message = error.localizedDescription }
                        busy = false
                    }
                }.disabled(address.isEmpty || UInt16(port) == nil || fingerprint.isEmpty || challenge.isEmpty || device.isEmpty)
            }
        }
        .padding().frame(minWidth: 420).disabled(busy).interactiveDismissDisabled(busy)
    }
}
