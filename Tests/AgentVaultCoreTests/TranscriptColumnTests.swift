import XCTest
@testable import AgentVaultCore

private actor TranscriptGate {
    private var continuation: CheckedContinuation<[EventRecord], Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    func load() async -> [EventRecord] {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            waiting?.resume()
            waiting = nil
        }
    }
    func waitUntilLoading() async {
        if continuation != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }
    func resolve(_ events: [EventRecord]) { continuation?.resume(returning: events); continuation = nil }
}

@MainActor
final class TranscriptColumnTests: XCTestCase {
    private func event(_ key: String, text: String) -> EventRecord {
        EventRecord(key: key, sessionKey: key, seq: 1, ts: 1, kind: "user", text: text)
    }

    func testIndependentColumnsAndOfflineCache() async {
        let first = TranscriptColumnModel(sessionKey: "first")
        let second = TranscriptColumnModel(sessionKey: "second")
        let cached = event("first", text: "Cached first")
        let full = event("second", text: "Full second")
        await first.reload(cache: { _ in [cached] }, remote: { _ in throw URLError(.notConnectedToInternet) })
        await second.reload(cache: { _ in [] }, remote: { _ in [full] })
        XCTAssertEqual(first.events.map(\.text), ["Cached first"])
        XCTAssertTrue(first.status.contains("offline"))
        XCTAssertEqual(second.events.map(\.text), ["Full second"])
        XCTAssertEqual(second.status, "Full transcript from Mac")
    }

    func testCacheAppearsWhileLoadingAndLateResponseCannotReplaceReload() async {
        let model = TranscriptColumnModel(sessionKey: "first")
        let gate = TranscriptGate()
        let old = event("old", text: "Old cache")
        let fresh = event("new", text: "New response")
        let task = Task { await model.reload(cache: { _ in [old] }, remote: { _ in await gate.load() }) }
        await gate.waitUntilLoading()
        XCTAssertEqual(model.events.map(\.text), ["Old cache"])
        XCTAssertTrue(model.isLoading)
        await model.reload(cache: { _ in [fresh] }, remote: nil)
        await gate.resolve([old])
        await task.value
        XCTAssertEqual(model.events.map(\.text), ["New response"])
        XCTAssertFalse(model.isLoading)
    }
}
