#if os(macOS)
import Foundation
import XCTest
@testable import AgentVaultCore

final class RepositorySourceChunkTests: XCTestCase {
    func testCompleteSourceBeyondIndexedLineCountLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data(repeating: 0x61, count: RepositoryIndex.countByteLimit + 17)
        try data.write(to: root.appendingPathComponent("large.swift"))
        let source = RepositorySource(name: "test", kind: .local, location: root.path)
        let snapshot = try RepositoryIndex.scanLocal(source)
        let entry = try XCTUnwrap(snapshot.entries.first)
        XCTAssertNil(entry.lineCount)
        let text = try await RepositoryIndex.completeSource(entry, in: source, snapshot: snapshot)
        XCTAssertEqual(Data(text.utf8), data)
        XCTAssertEqual(RepositoryCodePages(text).pages.joined(), text)
    }

    func testReconstructionBoundariesEOFAndChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = RepositorySource(name: "test", kind: .local, location: root.path)
        let text = String(repeating: "x", count: 65535) + "😀" + String(repeating: "é", count: 150_000)
        for (name, data) in [("utf8", Data(text.utf8)), ("utf16", text.data(using: .utf16)!)] {
            let url = root.appendingPathComponent(name)
            try data.write(to: url)
            let index = try RepositoryIndex.scanLocal(source)
            let entry = try XCTUnwrap(index.entries.first { $0.path == name })
            var offset: Int64 = 0
            var version: String?
            var result = Data()
            while true {
                let chunk = try RepositoryIndex.sourceChunkLocal(entry, in: source, offset: offset, limit: 65536, version: version)
                XCTAssertEqual(chunk.offset, offset)
                result.append(chunk.data)
                offset = chunk.nextOffset
                version = chunk.version
                if chunk.eof { break }
            }
            XCTAssertEqual(result, data)
            XCTAssertEqual(decodeRepositorySource(result), text)
            let complete = try await RepositoryIndex.completeSource(entry, in: source, snapshot: index)
            XCTAssertEqual(complete, text)
            XCTAssertEqual(RepositoryCodePages(complete).pages.joined(), text)
            let eof = try RepositoryIndex.sourceChunkLocal(entry, in: source, offset: offset, limit: 65536, version: version)
            XCTAssertTrue(eof.eof)
            XCTAssertTrue(eof.data.isEmpty)
            XCTAssertThrowsError(try RepositoryIndex.sourceChunkLocal(entry, in: source, offset: offset + 1, limit: 65536, version: version))
            try Data("changed".utf8).write(to: url)
            XCTAssertThrowsError(try RepositoryIndex.sourceChunkLocal(entry, in: source, offset: offset, limit: 65536, version: version))
        }
        let unsafe = RepositoryEntry(path: "../outside", kind: .file)
        XCTAssertThrowsError(try RepositoryIndex.sourceChunkLocal(unsafe, in: source, offset: 0, limit: 64, version: nil))
    }

    func testCancelledRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("content".utf8).write(to: root.appendingPathComponent("file"))
        let source = RepositorySource(name: "test", kind: .local, location: root.path)
        let entry = try XCTUnwrap(RepositoryIndex.scanLocal(source).entries.first)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try RepositoryIndex.sourceChunkLocal(entry, in: source, offset: 0, limit: 64, version: nil)
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
    }
}
#endif
