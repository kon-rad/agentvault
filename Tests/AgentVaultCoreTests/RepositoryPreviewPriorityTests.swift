import XCTest
@testable import AgentVaultCore

final class RepositoryPreviewPriorityTests: XCTestCase {
    func testRanksActualPanelGeometryAndPreservesSelection() {
        let files = (0..<25).map { RepositoryEntry(path: "File\($0).swift", kind: .file, lineCount: 20) }
        let layout = RepositoryPalaceLayout(children: ["": files], rootName: "repo")
        let nearest = layout.panels.last!
        let paths = RepositoryPreviewPriority.paths(panels: layout.panels, viewer: nearest.center, limit: 4)
        XCTAssertEqual(paths.first, nearest.entry.path)
        XCTAssertEqual(paths.count, 4)
        let selected = layout.panels.first!.entry.path
        let selectedPaths = RepositoryPreviewPriority.paths(panels: layout.panels, viewer: nearest.center, selected: selected, limit: 4)
        XCTAssertEqual(selectedPaths.first, selected)
        XCTAssertTrue(selectedPaths.contains(nearest.entry.path))
        XCTAssertEqual(Set(selectedPaths).count, selectedPaths.count)
        XCTAssertTrue(RepositoryPreviewPriority.paths(panels: layout.panels, viewer: .zero, limit: 0).isEmpty)
    }
}
