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

    func testLeafPitchIsIndependentOfPageHeightAndFolderSize() throws {
        let entries = [
            RepositoryEntry(path: "first", kind: .file, lineCount: 1),
            RepositoryEntry(path: "large", kind: .file, lineCount: 4_000_000),
            RepositoryEntry(path: "parent", kind: .folder),
            RepositoryEntry(path: "tail", kind: .file, lineCount: 0),
            RepositoryEntry(path: "parent/a", kind: .file),
            RepositoryEntry(path: "parent/b", kind: .folder),
            RepositoryEntry(path: "parent/c", kind: .file),
            RepositoryEntry(path: "parent/b/file", kind: .file),
        ]
        let tree = RepositoryTreeLayout(children: Dictionary(grouping: entries, by: \.parentPath),
                                        expanded: ["parent", "parent/b"], labelWidth: { _ in 64 })
        let byPath = Dictionary(uniqueKeysWithValues: tree.plates.map { ($0.entry.path, $0) })
        XCTAssertEqual(byPath.count, entries.count)
        for paths in [["first", "large", "parent", "tail"], ["parent/a", "parent/b", "parent/c"]] {
            for (upper, lower) in zip(paths, paths.dropFirst()) {
                let delta = try XCTUnwrap(byPath[lower]).center.y - XCTUnwrap(byPath[upper]).center.y
                XCTAssertEqual(delta, RepositoryTreeLayout.rowPitch, accuracy: 1e-9)
            }
        }
        XCTAssertEqual(byPath["parent/b/file"]?.center.y, byPath["parent/b"]?.center.y)
        XCTAssertEqual(byPath["parent/b"]?.center.y, byPath["parent"]?.center.y)
        let short = RepositoryTreeLayout.pageHeight(60)
        let tall = RepositoryTreeLayout.pageHeight(4_000_000)
        XCTAssertLessThan(RepositoryTreeLayout.pageWidth, 20)
        XCTAssertLessThan(tall, 4 * short)
        XCTAssertGreaterThan(tall, RepositoryTreeLayout.pageHeight(3_000))
    }

    func testCrowdedForksExtendStemsDeterministically() {
        var entries = [RepositoryEntry]()
        for i in 0..<24 {
            let folder = "dir-\(i)"
            entries.append(RepositoryEntry(path: folder, kind: .folder))
            for n in 0..<12 {
                entries.append(RepositoryEntry(path: "\(folder)/source-\(n)", kind: .file, lineCount: 500))
            }
        }
        let children = Dictionary(grouping: entries, by: \.parentPath)
        let expanded = Set(entries.lazy.filter { $0.kind == .folder }.map(\.path))
        let tree = RepositoryTreeLayout(children: children, expanded: expanded, labelWidth: { _ in 64 })
        let repeatLayout = RepositoryTreeLayout(children: children, expanded: expanded, labelWidth: { _ in 64 })
        XCTAssertEqual(tree.plates.map(\.center), repeatLayout.plates.map(\.center))
        XCTAssertEqual(tree.plates.count, entries.count)
        let branches = tree.lines.filter { $0.start.y == $0.end.y }
        var extended = 0
        for (plate, branch) in zip(tree.plates, branches) {
            let offset = plate.center - branch.start
            let distance = (offset.x * offset.x + offset.z * offset.z).squareRoot()
            let minimum = 48 + plate.width / 2
            XCTAssertGreaterThanOrEqual(distance + 1e-8, minimum)
            XCTAssertLessThanOrEqual(distance, minimum + 7 * 64 + 1e-8)
            XCTAssertEqual(plate.direction.y, 0)
            XCTAssertEqual(plate.direction.x * plate.direction.x + plate.direction.z * plate.direction.z, 1, accuracy: 1e-9)
            if distance > minimum + 1 { extended += 1 }
        }
        XCTAssertGreaterThan(extended, 0)
    }
}
