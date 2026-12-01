import SwiftUI
import AgentVaultCore

struct SearchView: View {
    @ObservedObject var state: AppState
    @State private var debounceTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            // Query & Mode Bar
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search sessions (hybrid semantic + exact)...", text: $state.searchQuery)
                        .textFieldStyle(.plain)
                        .onSubmit {
                            debounceTask?.cancel()
                            Task { await state.runSearch() }
                        }
                    if !state.searchQuery.isEmpty {
                        Button {
                            state.searchQuery = ""
                            state.searchHits = []
                            state.searchFallbackNote = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.15), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 7))

                Picker("Mode", selection: $state.searchMode) {
                    Text("Hybrid").tag(SearchMode.hybrid)
                    Text("Exact").tag(SearchMode.exact)
                    Text("Semantic").tag(SearchMode.semantic)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 230)
                .onChange(of: state.searchMode) { _, _ in
                    Task { await state.runSearch() }
                }

                Button("Search") {
                    debounceTask?.cancel()
                    Task { await state.runSearch() }
                }
                .keyboardShortcut(.return, modifiers: [])
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // Filter Chips
            HStack(spacing: 10) {
                Picker("Project", selection: $state.searchProjectFilter) {
                    Text("All Projects").tag("all")
                    ForEach(state.availableProjects, id: \.self) { proj in
                        Text(URL(fileURLWithPath: proj).lastPathComponent).tag(proj)
                    }
                }
                .frame(maxWidth: 165)

                Picker("Kind", selection: $state.searchKindFilter) {
                    Text("All Turns").tag("all")
                    Text("User").tag("user")
                    Text("Assistant").tag("assistant")
                    Text("Tool Call").tag("tool_call")
                    Text("Tool Result").tag("tool_result")
                    Text("Thinking").tag("thinking")
                }
                .frame(maxWidth: 140)

                Picker("Range", selection: $state.searchDateRange) {
                    ForEach(DashboardRange.allCases) { r in
                        Text(r.rawValue).tag(r)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 190)

                Spacer()

                if !state.searchHits.isEmpty {
                    Text("\(state.searchHits.count) results")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            if let note = state.searchFallbackNote {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(note)
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.1))
            }

            Divider()

            if state.searchHits.isEmpty {
                ContentUnavailableView(
                    state.searchQuery.isEmpty ? "Search Your Agent Vault" : "No Matching Turns",
                    systemImage: "magnifyingglass",
                    description: Text(
                        state.searchQuery.isEmpty
                            ? "Type a concept for semantic search or a symbol/error for exact FTS5 search."
                            : "Try switching between Hybrid, Exact, and Semantic modes or clearing filters."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(state.searchHits) { hit in
                    Button {
                        state.openChat(sessionKey: hit.sessionKey, scrollToSeq: hit.seq)
                    } label: {
                        searchHitRow(hit)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .onChange(of: state.searchQuery) { _, _ in
            debounceTask?.cancel()
            debounceTask = Task {
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled {
                    await state.runSearch()
                }
            }
        }
        .onChange(of: state.searchProjectFilter) { _, _ in Task { await state.runSearch() } }
        .onChange(of: state.searchKindFilter) { _, _ in Task { await state.runSearch() } }
        .onChange(of: state.searchDateRange) { _, _ in Task { await state.runSearch() } }
    }

    private func searchHitRow(_ hit: SearchHit) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(hit.sessionTitle)
                    .font(.headline)
                    .lineLimit(1)

                Text(hit.kind)
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary)
                    .clipShape(Capsule())

                Spacer()

                Text(matchBadgeLabel(hit))
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.12))
                    .foregroundStyle(Color.accentColor)
                    .clipShape(Capsule())

                HarnessBadge(harness: hit.harness)
            }

            highlightedSnippet(hit.snippet)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(3)

            HStack(spacing: 12) {
                if let proj = hit.projectRoot, !proj.isEmpty {
                    Label(URL(fileURLWithPath: proj).lastPathComponent, systemImage: "folder")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("seq #\(hit.seq)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer()
                Text(Date(timeIntervalSince1970: TimeInterval(hit.ts)), style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }

    private func matchBadgeLabel(_ hit: SearchHit) -> String {
        switch hit.matchSource {
        case "semantic":
            return String(format: "Cosine %.2f", hit.score)
        case "hybrid":
            return String(format: "Hybrid · %.3f", hit.score)
        default:
            return String(format: "Exact · %.2f", hit.score)
        }
    }

    /// Highlights `[term]` markers emitted by FTS5 `snippet()`.
    private func highlightedSnippet(_ raw: String) -> Text {
        var attr = AttributedString()
        var remaining = raw[...]
        while let open = remaining.firstIndex(of: "["),
              let close = remaining[open...].firstIndex(of: "]"),
              open < close {
            let before = String(remaining[..<open])
            if !before.isEmpty {
                attr.append(AttributedString(before))
            }
            let inner = String(remaining[remaining.index(after: open)..<close])
            if inner.hasPrefix("REDACTED:") {
                var red = AttributedString("[\(inner)]")
                red.foregroundColor = .orange
                attr.append(red)
            } else {
                var hi = AttributedString(inner)
                hi.foregroundColor = .primary
                hi.font = .callout.weight(.semibold)
                hi.backgroundColor = Color.yellow.opacity(0.28)
                attr.append(hi)
            }
            remaining = remaining[remaining.index(after: close)...]
        }
        if !remaining.isEmpty {
            attr.append(AttributedString(String(remaining)))
        }
        return Text(attr)
    }
}
