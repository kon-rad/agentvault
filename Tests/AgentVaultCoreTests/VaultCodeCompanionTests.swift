#if os(macOS)
import Foundation
import XCTest
@testable import AgentVaultCore

final class VaultCodeCompanionTests: XCTestCase {
    func testChunkRouteReconstructsAndRejectsStaleGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try VaultDatabase(path: root.appendingPathComponent("vault.sqlite").path)
        let folder = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = String(repeating: "a", count: 65535) + "😀" + String(repeating: "b", count: 270_000)
        try Data(text.utf8).write(to: folder.appendingPathComponent("long"))
        let source = RepositorySource(name: "fixture", kind: .local, location: folder.path)
        let store = RepositoryIndexStore(directory: RepositoryIndexStore.directory(forDatabasePath: db.path))
        try store.saveSources([source])
        let index = try RepositoryIndex.scanLocal(source)
        try store.saveSnapshot(index)
        let server = VaultSyncServer(db: db, config: .init(port: 0, tailscaleHost: nil,
            pairingFileURL: root.appendingPathComponent("pairing.json"), advertiseBonjour: false))
        try server.start()
        defer { server.stop() }
        let pair = try await VaultRemoteClient.pair(host: "127.0.0.1", port: server.actualPort, code: server.pairingPayload.shortCode)
        let client = VaultRemoteClient(endpoint: .init(host: "127.0.0.1", tailscaleHost: nil, port: server.actualPort, token: pair.token))
        var data = Data()
        var offset: Int64 = 0
        var version: String?
        while true {
            let chunk = try await client.codeSourceChunk(in: index, path: "long", offset: offset, version: version)
            data.append(chunk.data)
            offset = chunk.nextOffset
            version = chunk.version
            if chunk.eof { break }
        }
        XCTAssertEqual(decodeRepositorySource(data), text)
        try store.saveSnapshot(RepositorySnapshot(sourceID: source.id, entries: index.entries))
        do {
            _ = try await client.codeSourceChunk(in: index, path: "long", offset: offset, version: version)
            XCTFail("Expected stale generation")
        } catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
    }

    func testPairedLoopbackCatalogPagingPreviewAndInvalidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try VaultDatabase(path: root.appendingPathComponent("vault.sqlite").path)
        let sourceDir = root.appendingPathComponent("private-checkout")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let source = RepositorySource(name: "Fixture", kind: .local, location: sourceDir.path)
        let store = RepositoryIndexStore(directory: RepositoryIndexStore.directory(forDatabasePath: db.path))
        try store.saveSources([source])
        let filename = "a + & file.swift"
        try Data("paired preview".utf8).write(to: sourceDir.appendingPathComponent(filename))
        try Data("private unindexed".utf8).write(to: sourceDir.appendingPathComponent("other"))
        var entries = (0..<650).map { RepositoryEntry(path: "folder/item-\($0)", kind: .file, lineCount: 1) }
        entries.append(.init(path: "folder", kind: .folder))
        entries.append(.init(path: filename, kind: .file, lineCount: 1, modifiedAt: Date(timeIntervalSince1970: 555)))
        let index = RepositorySnapshot(sourceID: source.id, entries: entries)
        try store.saveSnapshot(index)
        let server = VaultSyncServer(db: db, config: .init(port: 0, tailscaleHost: nil,
            pairingFileURL: root.appendingPathComponent("pairing.json"), advertiseBonjour: false))
        try server.start()
        defer { server.stop() }
        let port = server.actualPort
        let paired = try await VaultRemoteClient.pair(host: "127.0.0.1", port: port, code: server.pairingPayload.shortCode)
        let client = VaultRemoteClient(endpoint: .init(host: "127.0.0.1", tailscaleHost: nil, port: port, token: paired.token))
        let sources = try await client.codeRepositories()
        XCTAssertEqual(sources, [CompanionRepository(id: source.id, name: "Fixture", kind: .local)])
        let base = "http://127.0.0.1:\(port)"
        func get(_ path: String, authorized: Bool = true) async throws -> (Data, Int) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: base + path)))
            if authorized { request.setValue("Bearer " + paired.token, forHTTPHeaderField: "Authorization") }
            let (body, response) = try await URLSession.shared.data(for: request)
            return (body, try XCTUnwrap((response as? HTTPURLResponse)?.statusCode))
        }
        let catalog = try await get("/v1/code/repositories")
        XCTAssertFalse(String(decoding: catalog.0, as: UTF8.self).contains("private-checkout"))
        let query = "?source=\(source.id.uuidString)"
        let file = "/v1/code/file" + query + "&generation=" + index.codeGeneration
        let page = "/v1/code/snapshot" + query
        for route in ["/v1/code/repositories", page, file + "&entry=0"] {
            let unauthorized = try await get(route, authorized: false)
            XCTAssertEqual(unauthorized.1, 401)
        }
        let first = try await get(page)
        XCTAssertEqual(try JSONDecoder().decode(CompanionCodePage.self, from: first.0).entries.count, CompanionCodeLimits.page)
        let snapshot = try await client.codeSnapshot(for: source.id)
        XCTAssertEqual(snapshot, index)
        let selected = try await client.codeFile(in: snapshot, path: filename)
        XCTAssertEqual(selected.preview?.text, "paired preview")
        XCTAssertEqual(selected.modifiedAt, Date(timeIntervalSince1970: 555))
        for suffix in ["&path=other", "&path=..%2Foutside"] {
            let invalid = try await get(file + suffix)
            XCTAssertEqual(invalid.1, 400)
        }
        for ordinal in ["-1", "99999", "650"] {
            let invalid = try await get(file + "&entry=" + ordinal)
            XCTAssertEqual(invalid.1, 404)
        }
        // Removing access applies to cached metadata and previews immediately.
        try store.saveSources([])
        let removed = try await get(file + "&entry=651")
        XCTAssertEqual(removed.1, 404)
        try store.saveSources([source])
        let updated = RepositorySnapshot(sourceID: source.id, revision: "new-generation", indexedAt: index.indexedAt, entries: [])
        try store.saveSnapshot(updated)
        let stale = try await get(file + "&entry=651")
        XCTAssertEqual(stale.1, 409)
        let next = try await get(page + "&offset=512&generation=" + index.codeGeneration)
        XCTAssertEqual(next.1, 409)
        let empty = try await client.codeSnapshot(for: source.id)
        XCTAssertEqual(empty, updated)
        try store.saveSnapshot(RepositorySnapshot(sourceID: source.id, entries: [.init(path: "../outside", kind: .file)]))
        let unsafe = try await get(page)
        XCTAssertEqual(unsafe.1, 409)

        // A sparse oversized cache is refused before attempting to read or decode its contents.
        let handle = try FileHandle(forWritingTo: store.snapshot(source.id))
        try handle.truncate(atOffset: UInt64(CompanionCodeLimits.indexBytes) + 1)
        try handle.close()
        let oversized = try await get(page)
        XCTAssertEqual(oversized.1, 413)
        do {
            _ = try await client.codeSnapshot(for: source.id)
            XCTFail("An oversized index should surface a readable limit error.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("smaller folder"))
        }
    }
}
#endif
