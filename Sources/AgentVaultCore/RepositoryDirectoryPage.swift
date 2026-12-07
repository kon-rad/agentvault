import Foundation

/// A bounded view of a repository. Immediate children are paged; complete nested
/// sibling groups are included only when they fit in the remaining budget.
public struct RepositoryDirectoryPage: Sendable {
    public static let limit = 512
    public let children: [String: [RepositoryEntry]]
    public let entries: [RepositoryEntry]
    public let pages: Int

    public static func parent(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    public init(index: [String: [RepositoryEntry]], scope: String, page: Int) {
        let immediate = index[scope] ?? []
        pages = max(1, (immediate.count + Self.limit - 1) / Self.limit)
        let start = min(max(0, page), pages - 1) * Self.limit
        let roots = Array(immediate[start..<min(start + Self.limit, immediate.count)])
        var groups = ["": roots]
        var visible = roots
        var cursor = 0
        while cursor < visible.count {
            let entry = visible[cursor]
            cursor += 1
            guard entry.kind == .folder, let nested = index[entry.path],
                  nested.count <= Self.limit - visible.count else { continue }
            groups[entry.path] = nested
            visible.append(contentsOf: nested)
        }
        children = groups
        entries = visible
    }

    /// Resolve a path using the same ordered sibling groups used for rendering.
    public static func location(of path: String, in index: [String: [RepositoryEntry]]) -> (scope: String, page: Int)? {
        let scope = parent(of: path)
        guard let offset = index[scope]?.firstIndex(where: { $0.path == path }) else { return nil }
        return (scope, offset / limit)
    }
}
