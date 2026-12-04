import Foundation
import Testing
@testable import AgentVaultTerminalUI

@Suite("Terminal window protocol and renderer")
struct TerminalWindowTests {
    @Test func keyedRestorationIncludesHostAndGeneration() throws {
        let key = TerminalWindowKey(host: "m4", generation: "one", session: "s1")
        #expect(try JSONDecoder().decode(TerminalWindowKey.self, from: JSONEncoder().encode(key)) == key)
        #expect(key != TerminalWindowKey(host: "m1", generation: "one", session: "s1"))
        #expect(key != TerminalWindowKey(host: "m4", generation: "two", session: "s1"))
    }

    @Test func attachCheckpointAndExpiredLease() throws {
        let bytes = Data(#"{"ok":true,"session":{"host_id":"m1","id":"s1","generation":"g1","title":"Forge","status":"running","rows":24,"cols":80,"last_activity":1790000000.5},"data":"G1tK","seq":1,"controls":false}"#.utf8)
        let reply = try TerminalReply.decode(bytes)
        #expect(reply.data == Data([27,91,74]))
        #expect(reply.controls == false)
        #expect(reply.session?.key == TerminalWindowKey(host: "m1", generation: "g1", session: "s1"))
        #expect(throws: TerminalFailure.self) {
            try TerminalReply.decode(Data(#"{"ok":false,"error":"lease","message":"Lease expired"}"#.utf8))
        }
    }

    @Test func binaryInputIsOrderedAndBoundToLease() throws {
        let payload = Data((0..<70000).map { UInt8(truncatingIfNeeded: $0) })
        let requests = TerminalInput.requests(payload, lease: "lease1")
        #expect(requests.map { $0.data?.count } == [32768,32768,4464])
        #expect(requests.allSatisfy { $0.op == "input" && $0.lease == "lease1" })
        #expect(requests.compactMap(\.data).reduce(Data(), +) == payload)
        #expect(TerminalInput.control(Data("c".utf8)) == Data([3]))
        #expect(TerminalInput.control(Data("[".utf8)) == Data([27]))
        #expect(TerminalInput.control(Data("paste".utf8)) == nil)
    }

    @MainActor @Test func emulatorRestoresPrimaryAfterAlternateScreen() throws {
        let view = ViewerTerminal(frame: CGRect(x: 0, y: 0, width: 720, height: 480))
        view.feed(text: "primary")
        view.feed(text: "\u{1b}[?1049h\u{1b}[2J\u{1b}[H")
        let split = Array("界".utf8)
        view.feed(byteArray: split.prefix(1))
        view.feed(byteArray: split.dropFirst())
        #expect(String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).contains("界"))
        view.feed(text: "\u{1b}[?1049l")
        #expect(String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).contains("primary"))
    }
}
