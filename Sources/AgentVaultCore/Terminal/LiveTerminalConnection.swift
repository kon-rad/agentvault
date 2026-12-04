import Foundation
import CryptoKit
import Network
import Security
import Darwin

public struct TerminalPairedHost: Codable, Hashable, Sendable {
    public let address: String
    public let port: UInt16
    /// SHA-256 of the host's TLS leaf certificate, copied from the host owner console.
    public let fingerprint: String

    public init(address: String, port: UInt16 = 54739, fingerprint: String) {
        self.address = address
        self.port = port
        self.fingerprint = fingerprint
    }
}

public enum TerminalTransportError: Error, LocalizedError {
    case invalidEndpoint, invalidFrame, disconnected, busy, denied, unsafeSocket
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Check the host address, port and certificate fingerprint."
        case .invalidFrame: "The terminal service returned an invalid or unsupported frame."
        case .disconnected: "The terminal connection closed."
        case .busy: "Another terminal operation is pending."
        case .denied: "The gateway denied this device or the pairing request expired."
        case .unsafeSocket: "The terminal socket must belong to this user in a private directory."
        case .keychain(let status): "The terminal device key is unavailable (Keychain \(status))."
        }
    }
}

private enum TerminalDeviceKey {
    static func load() throws -> Curve25519.Signing.PrivateKey {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "AgentVault.Terminal.DeviceKey.v1",
            kSecAttrAccount as String: "ed25519"
        ]
        #if !os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        var lookup = query
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: bytes)
        }
        guard status == errSecItemNotFound else { throw TerminalTransportError.keychain(status) }
        let fresh = Curve25519.Signing.PrivateKey()
        var item = query
        item[kSecValueData as String] = fresh.rawRepresentation
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem { return try load() }
        guard added == errSecSuccess else { throw TerminalTransportError.keychain(added) }
        return fresh
    }
}

public actor LiveTerminalConnection {
    public static let maximumFrameSize = 4 * 1024 * 1024
    public private(set) var grants: Set<String> = []
    private let connection: NWConnection
    private var buffer = Data()
    private var reading = false
    private var writing = false
    private static let queue = DispatchQueue(label: "AgentVault.Terminal.Network", attributes: .concurrent)

    private init(connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak connection] state in
            if case .waiting = state { connection?.cancel() }
        }
        connection.start(queue: Self.queue)
    }

    deinit { connection.cancel() }

    #if os(macOS)
    public static func local(path: String? = nil) async throws -> LiveTerminalConnection {
        let url = path.map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentVault/TerminalHost/host.sock")
        var info = stat()
        guard lstat(url.deletingLastPathComponent().path, &info) == 0,
              info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0,
              lstat(url.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK
        else { throw TerminalTransportError.unsafeSocket }
        let result = LiveTerminalConnection(connection: NWConnection(to: .unix(path: url.path), using: .tcp))
        await result.setGrants(["view", "control", "launch"])
        return result
    }
    #endif

    private func setGrants(_ scopes: [String]) { grants = Set(scopes) }

    private static func pinned(_ host: TerminalPairedHost) throws -> LiveTerminalConnection {
        let pin = host.fingerprint.lowercased()
        guard pin.utf8.count == 64, pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !host.address.isEmpty, let port = NWEndpoint.Port(rawValue: host.port), host.port != 0
        else { throw TerminalTransportError.invalidEndpoint }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let cert = chain.first else { complete(false); return }
            let hash = SHA256.hash(data: SecCertificateCopyData(cert) as Data)
            complete(hash.map { String(format: "%02x", $0) }.joined() == pin)
        }, queue)
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
        let parameters = NWParameters(tls: tls)
        return LiveTerminalConnection(connection: NWConnection(host: .init(host.address), port: port, using: parameters))
    }

    public static func deviceFingerprint() throws -> String {
        let key = try TerminalDeviceKey.load()
        return SHA256.hash(data: key.publicKey.rawRepresentation).map { String(format: "%02x", $0) }.joined()
    }

    public static func remote(_ host: TerminalPairedHost) async throws -> LiveTerminalConnection {
        try await authenticated(host, challenge: nil, deviceName: "", scopes: [])
    }

    // Tests provide an ephemeral signer so exercising TLS never modifies the owner's Keychain.
    static func authenticated(_ host: TerminalPairedHost, challenge: String?, deviceName: String,
                              scopes: [String], deviceKey: Curve25519.Signing.PrivateKey? = nil) async throws -> LiveTerminalConnection {
        let result = try pinned(host)
        let deadline = Task {
            try await Task.sleep(for: .seconds(challenge == nil ? 15 : 145))
            await result.close()
        }
        defer { deadline.cancel() }
        do {
            try await result.authenticate(challenge: challenge, deviceName: deviceName, scopes: scopes, deviceKey: deviceKey)
            return result
        } catch {
            await result.close()
            throw error
        }
    }

    public static func pair(_ host: TerminalPairedHost, challenge: String, deviceName: String,
                            grants: [String]) async throws {
        let result = try await authenticated(host, challenge: challenge, deviceName: deviceName, scopes: grants)
        await result.close()
    }

    private func authenticate(challenge: String?, deviceName: String, scopes: [String],
                              deviceKey: Curve25519.Signing.PrivateKey?) async throws {
        let greetingBytes = try await receive()
        let greeting = try JSONSerialization.jsonObject(with: greetingBytes) as? [String: Any]
        guard greeting?["version"] as? Int == 1, let encoded = greeting?["nonce"] as? String,
              let nonce = Data(base64Encoded: encoded), nonce.count == 32 else {
            throw TerminalTransportError.invalidFrame
        }
        let key = try deviceKey ?? TerminalDeviceKey.load()
        let proof = try key.signature(for: Data("AgentVaultTerminal/1\0".utf8) + nonce)
        var request: [String: Any] = ["op": challenge == nil ? "connect" : "pair",
                                      "key": key.publicKey.rawRepresentation.base64EncodedString(),
                                      "signature": proof.base64EncodedString()]
        if let challenge {
            request["challenge"] = challenge
            request["deviceName"] = deviceName
            request["grants"] = scopes
        }
        try await send(JSONSerialization.data(withJSONObject: request))
        let replyBytes = try await receive()
        let reply = try JSONSerialization.jsonObject(with: replyBytes) as? [String: Any]
        guard reply?["ok"] as? Bool == true, reply?["version"] as? Int == 1,
              let scopes = reply?["grants"] as? [String] else { throw TerminalTransportError.denied }
        setGrants(scopes)
    }

    public func send(_ frame: Data) async throws {
        guard !writing else { throw TerminalTransportError.busy }
        guard !frame.isEmpty, frame.count < Self.maximumFrameSize, !frame.contains(10) else {
            throw TerminalTransportError.invalidFrame
        }
        writing = true
        defer { writing = false }
        let socket = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                socket.send(content: frame + [10], completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
        } onCancel: { socket.cancel() }
    }

    public func receive() async throws -> Data {
        guard !reading else { throw TerminalTransportError.busy }
        reading = true
        defer { reading = false }
        let socket = connection
        var start = buffer.startIndex
        while true {
            if let end = buffer[start...].firstIndex(of: 10) {
                guard end - buffer.startIndex < Self.maximumFrameSize else {
                    close()
                    throw TerminalTransportError.invalidFrame
                }
                let line = Data(buffer[..<end])
                buffer.removeSubrange(...end)
                return line
            }
            guard buffer.count < Self.maximumFrameSize else {
                close()
                throw TerminalTransportError.invalidFrame
            }
            let chunk: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    socket.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                        if let data, !data.isEmpty { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: error as Error? ?? TerminalTransportError.disconnected) }
                    }
                }
            } onCancel: { socket.cancel() }
            start = buffer.endIndex
            buffer.append(chunk)
        }
    }

    public func close() { connection.cancel() }
}
