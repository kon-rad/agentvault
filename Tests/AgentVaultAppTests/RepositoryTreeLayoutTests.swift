import XCTest
import AgentVaultCore
@testable import AgentVaultApp

final class RepositoryTreeLayoutTests: XCTestCase {
    func testPageDimensionsAndDirectoryJoints() throws {
        let entries = [
            RepositoryEntry(path: ".hidden.swift", kind: .file, lineCount: 60),
            RepositoryEntry(path: "folder", kind: .folder),
            RepositoryEntry(path: "folder/document.txt", kind: .file, lineCount: 120)
        ]
        let groups = Dictionary(grouping: entries, by: \.parentPath)
        let tree = RepositoryTreeLayout(children: groups, expanded: ["folder"], labelWidth: { _ in 90 })
        XCTAssertEqual(tree.plates.map(\.entry.path), entries.map(\.path))
        XCTAssertEqual(tree.plates[0].pageHeight / RepositoryTreeLayout.pageWidth, 11 / 8.5, accuracy: 0.0001)
        XCTAssertEqual(tree.plates[2].pageHeight, tree.plates[0].pageHeight * 2)
        XCTAssertEqual(tree.plates[1].pageHeight, 0)
        let branches = tree.lines.filter { $0.start.y == $0.end.y }
        XCTAssertEqual(branches.count, 3)
        XCTAssertNotEqual(branches[0].end.z, branches[1].end.z)
        let folderTip = branches[1].end
        let childTrunk = try XCTUnwrap(tree.lines.first { $0.start.x == folderTip.x && $0.start.z == folderTip.z })
        XCTAssertEqual(childTrunk.start.x, childTrunk.end.x)
        XCTAssertEqual(childTrunk.start.z, childTrunk.end.z)
        XCTAssertEqual((childTrunk.start.y + childTrunk.end.y) / 2, folderTip.y, accuracy: 0.0001)
        let collapsed = RepositoryTreeLayout(children: groups, expanded: [], labelWidth: { _ in 90 })
        XCTAssertEqual(collapsed.plates.map(\.entry.path), [".hidden.swift", "folder"])
    }
}
