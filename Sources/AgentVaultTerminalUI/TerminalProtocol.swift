import AgentVaultCore
import Foundation

public struct TerminalWindowKey: Hashable, Codable, Sendable {
    let host: String
    let generation: String
    let session: String
}

struct TerminalSession: Decodable, Identifiable, Equatable {
    let id, hostId, generation, title, status: String
    let controller: String?
    let rows, cols: Int
    let lastActivity: Double
    let exitCode: Int?
    var key: TerminalWindowKey { .init(host: hostId, generation: generation, session: id) }
    var running: Bool { status == "running" || status == "starting" }
}

struct TerminalAgent: Decodable, Identifiable {
    let name, role, runtimeLabel: String
    let model, unavailableReason: String?
    let available: Bool
    var id: String { name }
}

struct TerminalRequest: Encodable {
    let op: String
    var version: Int?
    var requestId, hostId, vaultId, agent, revision, sessionId, generation, label, lease: String?
    var data: Data?
    var rows, cols: Int?

    init(_ op: String) { self.op = op }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(self)
    }
}

struct TerminalReply: Decodable {
    let ok: Bool
    var error, message, hostId, vaultId, generation, revision, lease: String?
    var version: Int?
    var sessions: [TerminalSession]?
    var session: TerminalSession?
    var agents: [TerminalAgent]?
    var data: Data?
    var reset: Bool?
    var controls: Bool?

    static func decode(_ bytes: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let value = try decoder.decode(Self.self, from: bytes)
        guard value.ok else { throw TerminalFailure(value.message ?? value.error ?? "Host refused request", code: value.error) }
        return value
    }
}

struct TerminalFailure: LocalizedError {
    let errorDescription: String?
    let code: String?
    init(_ message: String, code: String? = nil) { errorDescription = message; self.code = code }
}

enum TerminalEndpoint: Hashable, Codable {
    case local
    case paired(TerminalPairedHost)

    var title: String {
        switch self {
        case .local: "This Mac"
        case .paired(let host): host.address
        }
    }

    func connect() async throws -> LiveTerminalConnection {
        switch self {
        case .local:
            #if os(macOS)
            return try await .local()
            #else
            throw TerminalFailure("Choose a paired Mac")
            #endif
        case .paired(let host): return try await .remote(host)
        }
    }
}

// Each caller owns one connection and completes a request before issuing another.
extension LiveTerminalConnection {
    func exchange(_ request: TerminalRequest) async throws -> TerminalReply {
        try await send(request.encoded())
        return try TerminalReply.decode(await receive())
    }

    func identify(expected: String? = nil) async throws -> String {
        var hello = TerminalRequest("hello")
        hello.version = 1
        let reply = try await exchange(hello)
        guard reply.version == 1, let id = reply.hostId else {
            throw TerminalFailure("This companion requires a terminal host with protocol version 1.")
        }
        guard expected == nil || expected == id else { throw TerminalFailure("The host identity changed. Pair this Mac again.") }
        return id
    }
}

extension TerminalEndpoint {
    func withConnection<T: Sendable>(_ action: @Sendable (LiveTerminalConnection) async throws -> T) async throws -> T {
        let connection = try await connect()
        do {
            let result = try await action(connection)
            await connection.close()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }
}
