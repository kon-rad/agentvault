import Foundation
import CryptoKit

/// Invoked by test_gateway.py against temporary TLS and Unix listeners.
@main struct TransportProbe {
    static func main() async throws {
        let args = CommandLine.arguments
        let host = TerminalPairedHost(address: "127.0.0.1", port: UInt16(args[1])!, fingerprint: args[2])
        let signer = Curve25519.Signing.PrivateKey()
        let wrong = TerminalPairedHost(address: host.address, port: host.port,
                                       fingerprint: String(repeating: "0", count: 64))
        do {
            _ = try await LiveTerminalConnection.authenticated(wrong, challenge: args[3], deviceName: "Probe",
                                                               scopes: ["view"], deviceKey: signer)
            throw ProbeError.pinAccepted
        } catch let error as ProbeError {
            throw error
        } catch {
            // The real offer must still be usable after the wrong certificate was rejected.
        }
        let pair = try await LiveTerminalConnection.authenticated(host, challenge: args[3], deviceName: "Probe",
                                                                   scopes: ["view"], deviceKey: signer)
        await pair.close()
        let remote = try await LiveTerminalConnection.authenticated(host, challenge: nil, deviceName: "",
                                                                    scopes: [], deviceKey: signer)
        guard await remote.grants == ["view"] else { throw ProbeError.wrongGrants }
        let local = try await LiveTerminalConnection.local(path: args[4])
        for connection in [local, remote] {
            try await connection.send(Data(#"{"op":"hello","version":1}"#.utf8))
            let data = try await connection.receive()
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard object?["ok"] as? Bool == true else { throw ProbeError.badReply }
            await connection.close()
        }
    }
    enum ProbeError: Error { case pinAccepted, wrongGrants, badReply }
}
