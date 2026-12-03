import SwiftUI
import AgentVaultCore

enum SessionSortOrder: String, CaseIterable, Identifiable {
    case updatedDesc = "Newest"
    case tokensDesc = "Tokens"
    case costDesc = "Cost"
    var id: String { rawValue }
}

struct SessionListView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            Divider()

            if state.sessions.isEmpty {
                ContentUnavailableView(
                    "No Matching Sessions",
                    systemImage: "tray",
                    description: Text("Try clearing one of the active filters or run Sync.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    sessionList
                    if let key = state.revealedSessionKey, let record = state.sessions.first(where: { $0.key == key }) {
                        Divider()
                        sessionDetail(record)
                    }
                }
            }
        }
        .onDisappear { if state.revealedSessionKey != nil { state.closeSessionDetail() } }
    }

    private var sessionList: some View {
        ScrollViewReader { proxy in
            List(state.sessions) { session in
                Button {
                    state.openChat(sessionKey: session.key)
                } label: {
                    sessionRow(session)
                }
                .buttonStyle(.plain)
                .id(session.key)
                .listRowBackground(state.revealedSessionKey == session.key ? Color.accentColor.opacity(0.12) : Color.clear)
            }
            .onChange(of: state.revealedSessionKey, initial: true) { _, key in
                if let key { proxy.scrollTo(key, anchor: .center) }
            }
        }
    }

    private func sessionDetail(_ session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Session details").font(.headline)
                Spacer()
                Button { state.closeSessionDetail() } label: {
                    Image(systemName: "xmark").accessibilityLabel("Close session details")
                }
                .buttonStyle(.borderless)
            }
            Text(session.displayTitle).font(.title3).textSelection(.enabled)
            HarnessBadge(harness: session.harness)
            if let project = session.projectRoot { Text(project).textSelection(.enabled) }
            if let model = session.model { Text(model) }
            Text(Date(timeIntervalSince1970: TimeInterval(session.startedAt)), format: .dateTime)
            Text("\(session.eventCount) events")
            Button("Open transcript") { state.openChat(sessionKey: session.key) }
            Spacer()
        }
        .padding()
        .frame(width: 300)
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            Picker("Machine", selection: $state.machineFilter) {
                Text("All Machines").tag("all")
                ForEach(state.availableMachines, id: \.self) { mach in
                    Text(state.machineDisplayName(for: mach)).tag(mach)
                }
            }
            .frame(maxWidth: 165)

            Picker("Project", selection: $state.projectFilter) {
                Text("All Projects").tag("all")
                ForEach(state.availableProjects, id: \.self) { proj in
                    Text(URL(fileURLWithPath: proj).lastPathComponent).tag(proj)
                }
            }
            .frame(maxWidth: 165)

            Picker("Model", selection: $state.modelFilter) {
                Text("All Models").tag("all")
                ForEach(state.availableModels, id: \.self) { m in
                    Text(m).tag(m)
                }
            }
            .frame(maxWidth: 185)

            Picker("Range", selection: $state.listDateRange) {
                ForEach(DashboardRange.allCases) { r in
                    Text(r.rawValue).tag(r)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 190)

            Toggle("Errors only", isOn: $state.hasErrorsOnly)
                .toggleStyle(.checkbox)
                .font(.caption)

            Toggle("Subagents", isOn: $state.includeSubagents)
                .toggleStyle(.checkbox)
                .font(.caption)

            Spacer()

            Picker("Sort", selection: $state.listSortOrder) {
                ForEach(SessionSortOrder.allCases) { ord in
                    Text(ord.rawValue).tag(ord)
                }
            }
            .frame(width: 115)

            if state.hasActiveListFilters {
                Button("Reset") {
                    state.resetListFilters()
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: state.machineFilter) { _, _ in state.loadSessions() }
        .onChange(of: state.projectFilter) { _, _ in state.loadSessions() }
        .onChange(of: state.modelFilter) { _, _ in state.loadSessions() }
        .onChange(of: state.listDateRange) { _, _ in state.loadSessions() }
        .onChange(of: state.hasErrorsOnly) { _, _ in state.loadSessions() }
        .onChange(of: state.includeSubagents) { _, _ in state.loadSessions() }
        .onChange(of: state.listSortOrder) { _, _ in state.loadSessions() }
    }

    private func sessionRow(_ session: SessionRecord) -> some View {
        let cost = state.estimatedSessionCost(session)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(session.displayTitle)
                    .font(.headline)
                    .lineLimit(1)

                if let pk = session.parentKind {
                    Text(pk)
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary)
                        .clipShape(Capsule())
                }

                Spacer()

                if session.toolErrorCount > 0 {
                    Label("\(session.toolErrorCount) err", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.14))
                        .foregroundStyle(.red)
                        .clipShape(Capsule())
                }

                Text(UIFormat.tokens(session.totalTokens) + " tok")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Capsule())

                MachineBadge(
                    machineId: session.machine,
                    displayName: state.machineDisplayName(for: session.machine)
                )
                .frame(minWidth: 90, alignment: .trailing)

                HarnessBadge(harness: session.harness)
            }

            HStack(spacing: 12) {
                if let proj = session.projectRoot, !proj.isEmpty {
                    Label(URL(fileURLWithPath: proj).lastPathComponent, systemImage: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let branch = session.gitBranch, !branch.isEmpty {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let model = session.model, !model.isEmpty {
                    Text(model)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if session.totalTokens > 0 {
                    Text(cost.formattedPrimary)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(cost.isIncomplete ? .orange : .secondary)
                }
                Text(UIFormat.duration(start: session.startedAt, end: session.endedAt))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(Date(timeIntervalSince1970: TimeInterval(session.endedAt ?? session.startedAt)), style: .relative)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}
