import AgentVaultCore
import SwiftUI

/// The store orders these matches by cosine similarity in the original vector space.
struct PassageNeighborsView: View {
    let matches: [EmbeddingSpaceNeighbor]?
    @Binding var otherSessionsOnly: Bool
    let showTools: Bool
    let onSelect: (Int64) -> Void
    let error: String?
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Similar passages").font(.headline)
                Spacer()
                #if os(macOS)
                Toggle("Other sessions", isOn: $otherSessionsOnly)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                #else
                Toggle("Other sessions", isOn: $otherSessionsOnly)
                    .toggleStyle(.button)
                    .font(.caption)
                #endif
            }
            if let error {
                Text(error).foregroundStyle(.secondary)
                Button("Retry matches", action: onRetry)
            } else if let matches {
                if matches.isEmpty {
                    Text("No matching passages in this model group with these filters.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(otherSessionsOnly || !showTools ? "Visible matches ranked by cosine similarity" : "Graph neighbors ranked by cosine similarity")
                        .font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(matches) { neighbor in
                                Button {
                                    onSelect(neighbor.id)
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: neighbor.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                            Text(TimelineHarnessPalette.displayName(for: neighbor.harness))
                                                .font(.caption2).foregroundStyle(.secondary)
                                            if let excerpt = Self.excerpt(neighbor.indexedText) {
                                                Text(verbatim: excerpt).font(.caption).lineLimit(2)
                                            }
                                        }
                                        Spacer(minLength: 4)
                                        Text(neighbor.score.formatted(.number.precision(.fractionLength(3))))
                                            .font(.caption.monospacedDigit())
                                            .accessibilityLabel("Cosine similarity \(neighbor.score.formatted(.number.precision(.fractionLength(3))))")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Read this passage and explore its neighbors")
                                Divider()
                            }
                        }
                    }
                    .frame(maxHeight: 175)
                }
            } else {
                ProgressView("Finding similar passages…").controlSize(.small)
            }
        }
    }

    static func excerpt(_ text: String?) -> String? {
        guard let text else { return nil }
        let body: Substring
        if text.hasPrefix("Project: "), let separator = text.range(of: "\n\n"),
           text[..<separator.lowerBound].contains("\nRole: ") {
            body = text[separator.upperBound...]
        } else {
            body = text[...]
        }
        return String(body.prefix(260))
    }
}
