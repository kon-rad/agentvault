import Foundation

/// Compile alongside LiveTerminalConnection.swift to check the native local transport.
@main struct TerminalClientSmoke {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let client = try await LiveTerminalConnection.local(path: CommandLine.arguments[1])
        try await client.send(Data(#"{"op":"hello"}"#.utf8))
        let bytes = try await client.receive()
        let reply = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        await client.close()
        guard reply?["ok"] as? Bool == true, reply?["version"] as? Int == 1 else {
            throw CocoaError(.coderInvalidValue)
        }
        print("PASS: native macOS client connected to terminal host protocol v1")
    }
}
