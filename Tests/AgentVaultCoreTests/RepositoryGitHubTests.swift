#if os(macOS)
import Foundation
import XCTest
@testable import AgentVaultCore

final class RepositoryGitHubTests: XCTestCase {
    func testRevisionDisplayDistinguishesSourceAndUnavailableCommit() {
        XCTAssertEqual(RepositoryRevisionDisplay.label(kind: .github, revision: "0123456789abcdef"), "GitHub commit 0123456789")
        XCTAssertEqual(RepositoryRevisionDisplay.label(kind: .github, revision: nil), "GitHub commit unavailable")
        XCTAssertEqual(RepositoryRevisionDisplay.label(kind: .github, revision: "  "), "GitHub commit unavailable")
        XCTAssertEqual(RepositoryRevisionDisplay.label(kind: .local, revision: nil), "Local source · no GitHub commit")
    }
    func testPinnedRangeAndRejectedFullResponse() async throws {
        let source = try GitHubRepository.source(url: "https://github.com/owner/repo")
        let revision = String(repeating: "a", count: 40)
        let entry = RepositoryEntry(path: "file", kind: .file)
        let snapshot = RepositorySnapshot(sourceID: source.id, revision: revision, entries: [entry])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RangeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let chunk = try await GitHubRepository.sourceChunk(source, snapshot: snapshot, entry: entry, offset: 3, limit: 2, using: session)
        XCTAssertEqual(chunk.data, Data("de".utf8))
        XCTAssertEqual(chunk.nextOffset, 5)
        XCTAssertTrue(chunk.eof)
        do {
            _ = try await GitHubRepository.sourceChunk(source, snapshot: snapshot, entry: entry, offset: 0, limit: 2, using: session)
            XCTFail("Expected a rejected full response")
        } catch { }
    }

    func testOnlyPublicGitHubRootURLsAreAccepted() throws {
        let source = try GitHubRepository.source(url: " https://github.com/Argo-Labs/Some.Repo.git/ ")
        XCTAssertEqual(source.name, "Argo-Labs/Some.Repo")
        XCTAssertEqual(source.kind, .github)
        XCTAssertEqual(source.location, "https://github.com/Argo-Labs/Some.Repo")
        for input in ["http://github.com/a/b", "https://example.com/a/b", "https://user@github.com/a/b",
                      "https://github.com:991/a/b", "https://github.com/a/b/tree/main", "https://github.com/a/..",
                      "https://github.com/a/b?token=x", "https://github.com/a/%2f", "https://github.com/a/b#file"] {
            XCTAssertThrowsError(try GitHubRepository.source(url: input), input)
        }
    }

    func testTreeAndFileReferencesAtPinnedRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        func git(_ args: String...) throws -> String {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.currentDirectoryURL = folder
            git.environment = ["HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
            git.arguments = ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                             "-c", "commit.gpgsign=false"] + args
            let pipe = Pipe()
            git.standardOutput = pipe
            git.standardError = FileHandle.nullDevice
            try git.run()
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0)
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try git("init", "-q")
        let docs = folder.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: false)
        let name = "docs/a +#%.swift"
        try Data("first\r\nsecond".utf8).write(to: folder.appendingPathComponent(name))
        try Data().write(to: folder.appendingPathComponent(".hidden"))
        try Data([0, 1, 2]).write(to: folder.appendingPathComponent("binary"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("linked").path,
                                                   withDestinationPath: "../outside")
        try RepositoryFilterFixture.write(to: folder)
        _ = try git("add", "-f", ".")
        _ = try git("commit", "-qm", "Fixture")
        let revision = try git("rev-parse", "HEAD")
        let source = try GitHubRepository.source(url: "https://github.com/owner/repository")
        let snapshot = try await GitHubRepository.snapshot(sourceID: source.id, revision: revision,
                                                           gitFolder: folder, scratch: root)
        let entries = Dictionary(uniqueKeysWithValues: snapshot.entries.map { ($0.path, $0) })
        RepositoryFilterFixture.assertVisible(snapshot.entries)
        XCTAssertEqual(entries["docs"]?.kind, .folder)
        XCTAssertEqual(entries[".hidden"]?.lineCount, 0)
        XCTAssertEqual(entries["linked"]?.kind, .symlink)
        XCTAssertNil(entries["binary"]?.lineCount)
        XCTAssertNotNil(entries["binary"]?.issue)
        let file = try XCTUnwrap(entries[name])
        XCTAssertEqual(file.lineCount, 2)
        XCTAssertEqual(file.byteCount, 13)
        XCTAssertEqual(file.objectID, try git("rev-parse", "HEAD:" + name))
        let url = try GitHubRepository.previewURL(source, snapshot: snapshot, entry: file)
        XCTAssertEqual(url.absoluteString, "https://raw.githubusercontent.com/owner/repository/\(revision)/docs/a%20%2B%23%25.swift")
        XCTAssertThrowsError(try GitHubRepository.previewURL(source, snapshot: snapshot,
                                                            entry: RepositoryEntry(path: "../other", kind: .file)))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CommitHistoryProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let date = try await GitHubRepository.fetchLastEdit(source, snapshot: snapshot, entry: file, using: session)
        XCTAssertEqual(date, ISO8601DateFormatter().date(from: "2020-11-01T01:02:03Z"))
        let preview = try await GitHubRepository.fetchPreview(source, snapshot: snapshot, entry: file, using: session)
        XCTAssertEqual(preview, RepositoryPreview(text: "first\r\nsecond", truncated: false))
    }
}

private final class CommitHistoryProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let body: String
        if url.host == "api.github.com" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(query?.first(where: { $0.name == "path" })?.value, "docs/a +#%.swift")
            XCTAssertEqual(query?.first(where: { $0.name == "sha" })?.value?.count, 40)
            body = #"[{"commit":{"committer":{"date":"2020-11-01T01:02:03Z"}}}]"#
        } else {
            XCTAssertEqual(url.host, "raw.githubusercontent.com")
            body = "first\r\nsecond"
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
                                                              httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif

#if os(macOS)
private final class RangeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        XCTAssertTrue(url.path.contains(String(repeating: "a", count: 40)))
        let range = request.value(forHTTPHeaderField: "Range")
        let valid = range == "bytes=3-4"
        let response = HTTPURLResponse(url: url, statusCode: valid ? 206 : 200, httpVersion: nil,
                                       headerFields: valid ? ["Content-Range": "bytes 3-4/5"] : [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((valid ? "de" : "abcde").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
#endif
