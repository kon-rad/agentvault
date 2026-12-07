import XCTest
@testable import AgentVaultCore

final class RepositoryDirectoryPageTests: XCTestCase {
    func testEmptyAndPageBoundaries() {
        XCTAssertEqual(RepositoryDirectoryPage(index: [:], scope: "", page: 0).pages, 1)
        let files = (0..<513).map { RepositoryEntry(path: String(format: "%03d", $0), kind: .file) }
        let index = ["": files]
        XCTAssertEqual(RepositoryDirectoryPage(index: index, scope: "", page: 0).entries.count, 512)
        let last = RepositoryDirectoryPage(index: index, scope: "", page: 1)
        XCTAssertEqual(last.pages, 2)
        XCTAssertEqual(last.entries.map(\.path), ["512"])
        XCTAssertEqual(RepositoryDirectoryPage.location(of: "512", in: index)?.page, 1)
        XCTAssertEqual(RepositoryDirectoryPage(index: ["": Array(files.prefix(512))], scope: "", page: 0).pages, 1)
    }

    func testNestedGroupsAndDuplicateNamesRemainDistinct() {
        let a = RepositoryEntry(path: "a", kind: .folder)
        let b = RepositoryEntry(path: "b", kind: .folder)
        let af = RepositoryEntry(path: "a/file", kind: .file)
        let bf = RepositoryEntry(path: "b/file", kind: .file)
        let index = ["": [a, b], "a": [af], "b": [bf]]
        let page = RepositoryDirectoryPage(index: index, scope: "", page: 0)
        XCTAssertEqual(page.entries.map(\.path), ["a", "b", "a/file", "b/file"])
        XCTAssertEqual(RepositoryDirectoryPage.location(of: "b/file", in: index)?.scope, "b")
        XCTAssertNil(RepositoryDirectoryPage.location(of: "file", in: index))
    }

    func testOversizedNestedGroupCanBeOpenedSeparately() {
        let folder = RepositoryEntry(path: "folder", kind: .folder)
        let children = (0..<513).map { RepositoryEntry(path: "folder/\($0)", kind: .file) }
        let index = ["": [folder], "folder": children]
        XCTAssertEqual(RepositoryDirectoryPage(index: index, scope: "", page: 0).entries, [folder])
        XCTAssertEqual(RepositoryDirectoryPage(index: index, scope: "folder", page: 1).entries.count, 1)
    }
}
