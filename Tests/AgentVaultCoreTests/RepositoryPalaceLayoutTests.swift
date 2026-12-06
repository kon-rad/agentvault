import XCTest
@testable import AgentVaultCore

final class RepositoryPalaceLayoutTests: XCTestCase {
    private func palace(_ entries: [RepositoryEntry], spacing: Double = 1) -> RepositoryPalaceLayout {
        RepositoryPalaceLayout(children: Dictionary(grouping: entries, by: \.parentPath), rootName: "repo", spacing: spacing)
    }

    private var sample: [RepositoryEntry] {
        var entries = [RepositoryEntry(path: "README.md", kind: .file, lineCount: 30),
                       RepositoryEntry(path: "Package.swift", kind: .file, lineCount: 400)]
        for folder in ["Sources", "Tests", "docs"] { entries.append(RepositoryEntry(path: folder, kind: .folder)) }
        for sub in ["Core", "App", "Kit"] {
            entries.append(RepositoryEntry(path: "Sources/\(sub)", kind: .folder))
            entries += (0..<12).map { RepositoryEntry(path: "Sources/\(sub)/File\($0).swift", kind: .file, lineCount: $0 * 90) }
        }
        entries += (0..<5).map { RepositoryEntry(path: "Tests/T\($0).swift", kind: .file, lineCount: 60) }
        entries.append(RepositoryEntry(path: "docs/guide.md", kind: .file, lineCount: 10))
        return entries
    }

    func testEveryFolderIsARoomAndEveryFileHangsInsideItsRoom() {
        let layout = palace(sample)
        XCTAssertEqual(layout.rooms.count, 7)
        XCTAssertEqual(layout.panels.count, sample.filter { $0.kind == .file }.count)
        for panel in layout.panels {
            let room = layout.rooms.first { $0.path == panel.entry.parentPath }!
            XCTAssertEqual(room.name == "repo" ? "" : room.path, panel.entry.parentPath)
            XCTAssertLessThanOrEqual(abs(panel.center.x - room.center.x) + panel.width / 2, room.size.x / 2)
            XCTAssertLessThanOrEqual(abs(panel.center.z - room.center.z) + panel.width / 2, room.size.z / 2)
            XCTAssertLessThanOrEqual(panel.center.y + panel.height / 2, room.size.y)
            XCTAssertGreaterThanOrEqual(panel.center.y - panel.height / 2, 0)
        }
    }

    func testDepthIsTheXAxisAndRoomsNeverOverlap() {
        let layout = palace(sample)
        for room in layout.rooms {
            let same = layout.rooms.filter { $0.depth == room.depth }
            XCTAssertTrue(same.allSatisfy { abs($0.center.x - room.center.x) < 1e-9 }, "One x per layer")
            if room.depth > 0 {
                let parentPath = (room.path as NSString).deletingLastPathComponent
                let parent = layout.rooms.first { $0.path == parentPath }!
                XCTAssertGreaterThan(room.center.x - room.size.x / 2, parent.center.x + parent.size.x / 2)
            }
        }
        for (i, a) in layout.rooms.enumerated() {
            for b in layout.rooms[(i + 1)...] where a.depth == b.depth {
                let gap = abs(a.center.z - b.center.z) - (a.size.z + b.size.z) / 2
                XCTAssertGreaterThan(gap, 0, "\(a.path) and \(b.path) share a layer without touching")
            }
        }
        XCTAssertEqual(layout.links.count, layout.rooms.count - 1)
    }

    func testFilesAreAlphabeticalAndHeightFollowsLineCount() {
        let layout = palace(sample)
        let core = layout.panels.filter { $0.entry.parentPath == "Sources/Core" }
        XCTAssertEqual(core.map(\.entry.name), (0..<12).map { "File\($0).swift" }.sorted { $0.lowercased() < $1.lowercased() })
        XCTAssertLessThan(RepositoryPalaceLayout.panelHeight(10), RepositoryPalaceLayout.panelHeight(60))
        XCTAssertLessThan(RepositoryPalaceLayout.panelHeight(60), RepositoryPalaceLayout.panelHeight(600))
        XCTAssertLessThan(RepositoryPalaceLayout.panelHeight(1_000_000), RepositoryPalaceLayout.roomHeight)
        XCTAssertGreaterThan(RepositoryPalaceLayout.panelHeight(nil), 0)
    }

    func testSpacingWidensTheGapBetweenRooms() {
        func gap(_ spacing: Double) -> Double {
            let l = palace(sample, spacing: spacing)
            let root = l.rooms[0], sources = l.rooms.first { $0.path == "Sources" }!
            return sources.center.x - sources.size.x / 2 - (root.center.x + root.size.x / 2)
        }
        XCTAssertEqual(gap(2) - gap(1), RepositoryPalaceLayout.baseGap, accuracy: 1e-9)
    }

    func testEmptyRepositoryHasOneEmptyRoom() {
        let layout = palace([])
        XCTAssertEqual(layout.rooms.count, 1)
        XCTAssertTrue(layout.panels.isEmpty)
    }
}
