#if os(macOS)
import AgentVaultCore
import XCTest

final class RepositoryIndexTests: XCTestCase {
    private let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: RepositorySource { RepositorySource(name: "fixture", kind: .local, location: temporary.path) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: temporary)
    }

    func testHiddenNestedAndSpecialEntriesAndCounts() throws {
        let fm = FileManager.default
        let folder = temporary.appendingPathComponent(".hidden")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.createDirectory(at: temporary.appendingPathComponent("empty"), withIntermediateDirectories: false)
        try fm.createDirectory(at: temporary.appendingPathComponent(".git"), withIntermediateDirectories: false)
        try Data([1]).write(to: temporary.appendingPathComponent(".git/admin"))
        try Data("first\r\n\nthird\rlast".utf8).write(to: folder.appendingPathComponent("a.b.swift"))
        try Data([0xff, 0xfe, 97, 0, 10, 0]).write(to: folder.appendingPathComponent("utf16"))
        try Data([0, 65, 66]).write(to: temporary.appendingPathComponent("binary"))
        try Data().write(to: temporary.appendingPathComponent("zero"))
        try fm.createSymbolicLink(atPath: temporary.appendingPathComponent("loop").path, withDestinationPath: ".")
        let result = try RepositoryIndex.scanLocal(source)
        let entries = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.path, $0) })
        XCTAssertEqual(entries[".hidden/a.b.swift"]?.parentPath, ".hidden")
        XCTAssertEqual(entries[".hidden/a.b.swift"]?.name, "a.b.swift")
        XCTAssertEqual(entries[".hidden/a.b.swift"]?.lineCount, 4)
        XCTAssertNotNil(entries[".hidden/a.b.swift"]?.modifiedAt)
        XCTAssertEqual(entries[".hidden/utf16"]?.lineCount, 1)
        XCTAssertEqual(entries["zero"]?.lineCount, 0)
        XCTAssertNotNil(entries["binary"]?.issue)
        XCTAssertNil(entries["binary"]?.lineCount)
        XCTAssertEqual(entries["empty"]?.kind, .folder)
        XCTAssertEqual(entries["loop"]?.kind, .symlink)
        XCTAssertNil(entries[".git/admin"])
    }

    func testPersistMetadataAndPreviewCurrentContentsOnDemand() throws {
        let local = source
        let file = temporary.appendingPathComponent("code.txt")
        let marker = "content belongs only to the original file"
        try Data(marker.utf8).write(to: file)
        let index = try RepositoryIndex.scanLocal(local)
        let store = RepositoryIndexStore(directory: temporary.appendingPathComponent("cache"))
        XCTAssertEqual(try store.loadSources(), [])
        XCTAssertNil(try store.loadSnapshot(for: local.id))
        try store.saveSources([local])
        try store.saveSnapshot(index)
        XCTAssertEqual(try store.loadSources(), [local])
        XCTAssertEqual(try store.loadSnapshot(for: local.id), index)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(index), as: UTF8.self).contains(marker))
        try Data("new contents".utf8).write(to: file)
        let entry = try XCTUnwrap(index.entries.first)
        XCTAssertEqual(try RepositoryIndex.previewLocal(entry, in: local).text, "new contents")
        try store.removeSnapshot(for: local.id)
        try store.removeSnapshot(for: local.id)
        XCTAssertNil(try store.loadSnapshot(for: local.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testUnsafeRelativePathsAndReplacedSymlinksCannotBeOpened() throws {
        let folder = temporary.appendingPathComponent("child")
        let lm = FileManager.default
        try lm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("before".utf8).write(to: folder.appendingPathComponent("f"))
        let local = source
        let entry = try XCTUnwrap(RepositoryIndex.scanLocal(local).entries.first { $0.path == "child/f" })
        try lm.removeItem(at: folder)
        try lm.createSymbolicLink(atPath: folder.path, withDestinationPath: temporary.path)
        try Data("after".utf8).write(to: temporary.appendingPathComponent("f"))
        XCTAssertThrowsError(try RepositoryIndex.previewLocal(entry, in: local))
        for path in ["/f", "../f", "child//f", "./f", "f\u{0}suffix"] {
            XCTAssertThrowsError(try RepositoryIndex.previewLocal(.init(path: path, kind: .file), in: local))
        }
    }

    func testPreviewBoundaryCanSplitUTF8Scalar() throws {
        var data = Data(repeating: 65, count: RepositoryIndex.previewByteLimit - 1)
        data.append(contentsOf: "🍎\n".utf8)
        try data.write(to: temporary.appendingPathComponent("long"))
        let local = source
        let entry = try XCTUnwrap(RepositoryIndex.scanLocal(local).entries.first)
        let preview = try RepositoryIndex.previewLocal(entry, in: local)
        XCTAssertTrue(preview.truncated)
        XCTAssertEqual(preview.text.utf8.count, RepositoryIndex.previewByteLimit - 1)
        XCTAssertEqual(entry.lineCount, 1)
    }
}
#endif
