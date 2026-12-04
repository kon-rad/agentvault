#if os(macOS)
import AgentVaultCore
import Foundation
import Testing
@testable import AgentVaultTerminalUI

@Suite("Terminal attachment integration")
struct TerminalAttachmentIntegrationTests {
    // Set to a Python interpreter with Tools/TerminalHost/requirements.txt installed.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVAULT_TEST_HOST_PYTHON"] != nil))
    @MainActor func realShellLeaseTransferAndCheckpoint() async throws {
        let python = try #require(ProcessInfo.processInfo.environment["AGENTVAULT_TEST_HOST_PYTHON"])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let state = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("av-ui-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: state) }
        let socket = state.appendingPathComponent("host.sock").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [root.appendingPathComponent("Tools/TerminalHost/host.py").path, "--state-dir", state.path, "--shell", "/bin/sh"]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        try await waitFor { FileManager.default.fileExists(atPath: socket) }

        let client = try await LiveTerminalConnection.local(path: socket)
        let host = try await client.identify()
        var request = TerminalRequest("new")
        request.requestId = UUID().uuidString
        let creation = try await client.exchange(request)
        await client.close()
        let key = try #require(creation.session?.key)
        #expect(key.host == host)

        let a = TerminalAttachment()
        let b = TerminalAttachment()
        let first = Task { await a.run(key: key) { try await .local(path: socket) } }
        let second = Task { await b.run(key: key) { try await .local(path: socket) } }
        defer { first.cancel(); second.cancel() }
        try await waitFor { a.connected && b.connected }
        #expect(!a.input(Data("ignored".utf8)))
        a.toggleControl()
        try await waitFor { a.lease != nil }
        b.toggleControl()
        try await waitFor { b.lease != nil && a.lease == nil }
        #expect(!a.input(Data([13])))
        #expect(b.input(Data("printf 'av-%d\\n' 39117\r".utf8)))
        let marker = "av-39117"
        try await waitFor { self.screen(a).contains(marker) && self.screen(b).contains(marker) }
        first.cancel()
        await first.value
        let reattach = Task { await a.run(key: key) { try await .local(path: socket) } }
        defer { reattach.cancel() }
        try await waitFor { a.connected && self.screen(a).contains(marker) }
        #expect(a.lease == nil)
        #expect(b.input(Data("exit\r".utf8)))
        try await waitFor { b.session?.status == "exited" && a.session?.status == "exited" }
    }

    @MainActor private func screen(_ viewer: TerminalAttachment) -> String {
        String(decoding: viewer.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
    }

    @MainActor private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw TerminalFailure("Timed out waiting for terminal host or renderer") }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
#endif
