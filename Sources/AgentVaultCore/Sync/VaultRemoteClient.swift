import Foundation
import Network
import Security
import GRDB

public struct DiscoveredVaultHost: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16

    public init(name: String, host: String, port: UInt16) {
        // Network.framework includes %interface on IPv4 endpoints as well.
        // IPv4 URLs cannot carry a scope; IPv6 link-local URLs require it.
        let address = host.contains(":") ? host : String(host.prefix { $0 != "%" })
        self.id = "\(address):\(port)"
        self.name = name
        self.host = address
        self.port = port
    }
}

/// Discovers `AgentVault` sync servers advertising `_agentvault._tcp` on the local Wi-Fi network.
public enum VaultDiscoveryStatus: Equatable, Sendable {
    case searching
    case localNetworkDenied
    case unavailable(String)

    public var message: String {
        switch self {
        case .searching: return "Looking for Macs on your local network..."
        case .localNetworkDenied:
            return "Local Network access is blocked. Enable AgentVault in Settings > Privacy & Security > Local Network, then Find Macs Again."
        case .unavailable(let reason): return "Mac discovery unavailable: \(reason)"
        }
    }
}

public final class VaultBonjourBrowser: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.agentvault.bonjour-browser")
    private var browser: NWBrowser?
    private let onUpdate: @Sendable ([DiscoveredVaultHost]) -> Void
    private let onStatus: @Sendable (VaultDiscoveryStatus) -> Void
    private var resolvedHosts: [String: DiscoveredVaultHost] = [:]
    private var connections: [String: NWConnection] = [:]
    private var generation = 0

    public init(
        onStatus: @escaping @Sendable (VaultDiscoveryStatus) -> Void = { _ in },
        onUpdate: @escaping @Sendable ([DiscoveredVaultHost]) -> Void
    ) {
        self.onStatus = onStatus
        self.onUpdate = onUpdate
    }

    public func start() {
        queue.async { [self] in
            stopLocked()
            let current = generation
            onStatus(.searching)
            let descriptor = NWBrowser.Descriptor.bonjour(type: VaultSyncConstants.bonjourServiceType, domain: nil)
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let browser = NWBrowser(for: descriptor, using: params)
            browser.stateUpdateHandler = { [weak self] state in
                guard let self, self.generation == current else { return }
                switch state {
                case .waiting(let error), .failed(let error):
                    // DNS-SD's PolicyDenied is the local-network privacy gate.
                    if case .dns(-65570) = error { self.onStatus(.localNetworkDenied) }
                    else { self.onStatus(.unavailable(error.localizedDescription)) }
                case .ready: self.onStatus(.searching)
                default: break
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self, self.generation == current else { return }
                self.handleResults(results)
            }
            self.browser = browser
            browser.start(queue: queue)
        }
    }

    public func stop() { queue.async { [self] in stopLocked() } }

    private func stopLocked() {
        generation += 1
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        for connection in connections.values {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        connections.removeAll()
        resolvedHosts.removeAll()
        onUpdate([])
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        let activeKeys = Set(results.map { String(describing: $0.endpoint) })
        resolvedHosts = resolvedHosts.filter { activeKeys.contains($0.key) }
        for key in Array(connections.keys) where !activeKeys.contains(key) { finishResolution(key) }
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            let key = String(describing: result.endpoint)
            guard resolvedHosts[key] == nil, connections[key] == nil else { continue }
            resolveEndpoint(name: name, key: key, endpoint: result.endpoint)
        }
        publishHosts()
    }

    private func publishHosts() {
        onUpdate(Array(Set(resolvedHosts.values)).sorted { $0.name < $1.name })
    }

    private func finishResolution(_ key: String) {
        guard let connection = connections.removeValue(forKey: key) else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func resolveEndpoint(name: String, key: String, endpoint: NWEndpoint) {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let connection = NWConnection(to: endpoint, using: parameters)
        connections[key] = connection
        let current = generation
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.generation == current else { return }
            switch state {
            case .ready:
                if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                    // Preserve the IPv6 interface scope (for example %en0).
                    self.resolvedHosts[key] = DiscoveredVaultHost(name: name, host: "\(host)", port: port.rawValue)
                    self.publishHosts()
                }
                self.finishResolution(key)
            case .waiting:
                if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                    self.onStatus(.localNetworkDenied)
                }
            case .failed: self.finishResolution(key)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
            guard let self, let connection, self.connections[key] === connection else { return }
            self.finishResolution(key)
        }
    }
}

public struct VaultRemoteEndpoint: Codable, Equatable, Sendable {
    public var host: String
    public var tailscaleHost: String?
    public var port: UInt16
    public var token: String

    public init(
        host: String,
        tailscaleHost: String? = VaultSyncConstants.defaultTailscaleHost,
        port: UInt16 = VaultSyncConstants.defaultPort,
        token: String
    ) {
        self.host = host
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.token = token
    }

    public func candidateBaseURLs() -> [URL] {
        var urls: [URL] = []
        let primaryHost = formatHostForURL(host)
        if !primaryHost.isEmpty, let u = URL(string: "http://\(primaryHost):\(port)") {
            urls.append(u)
        }
        if let ts = tailscaleHost?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ts.isEmpty, ts != host,
           let u = URL(string: "http://\(formatHostForURL(ts)):\(port)") {
            urls.append(u)
        }
        return urls
    }

    private func formatHostForURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") && !trimmed.hasPrefix("[") {
            return "[\(trimmed)]"
        }
        return trimmed
    }
}

public struct VaultSyncDeltaResult: Sendable, Equatable {
    public let serverTs: Int64
    public let sessionsMerged: Int
    public let eventsMerged: Int
    public let usageMerged: Int
    public let embeddingGraphUpdated: Bool
    public let embeddingGraphRevision: Int64
    public let eventCursor: Int64?
    public let hasMoreEvents: Bool
}

/// Cross-platform client (visionOS + macOS) that pairs with `VaultSyncServer`,
/// downloads the thin SQLite replica, merges incremental deltas, and proxies on-demand
/// full transcripts and hybrid search to `m1max`.
public final class VaultRemoteClient: Sendable {
    public enum ClientError: LocalizedError {
        case invalidEndpoint
        case unauthorized
        case invalidPairingCode
        case serverError(Int, String)
        case networkUnavailable(String)

        public var errorDescription: String? {
            switch self {
            case .invalidEndpoint: return "No valid AgentVault sync host configured"
            case .unauthorized: return "Pairing token rejected by Mac server (401)"
            case .invalidPairingCode: return "Pairing code rejected. Enter the current six-digit code from AgentVault Settings on your Mac."
            case .serverError(let code, let msg): return "Sync server error (\(code)): \(msg)"
            case .networkUnavailable(let msg): return "Unable to reach Mac sync server: \(msg)"
            }
        }
    }

    public let endpoint: VaultRemoteEndpoint
    private let session: URLSession

    public init(endpoint: VaultRemoteEndpoint, timeoutSeconds: TimeInterval = 30) {
        self.endpoint = endpoint
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = max(120, timeoutSeconds * 4)
        self.session = URLSession(configuration: cfg)
    }

    /// Exchanges a 6-digit pairing code shown on macOS for the persistent bearer token.
    public static func pair(
        host: String,
        port: UInt16 = VaultSyncConstants.defaultPort,
        code: String
    ) async throws -> VaultSyncPairingPayload {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { throw ClientError.invalidEndpoint }
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        guard let url = URL(string: "http://\(formattedHost):\(port)/v1/pair") else {
            throw ClientError.invalidEndpoint
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(VaultSyncPairRequest(code: code))

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let data: Data
        let resp: URLResponse
        do { (data, resp) = try await session.data(for: req) }
        catch {
            if (error as? URLError)?.code == .cancelled { throw error }
            throw ClientError.networkUnavailable(connectionErrorDescription(error, host: host))
        }
        guard let http = resp as? HTTPURLResponse else {
            throw ClientError.networkUnavailable("Non-HTTP response")
        }
        if http.statusCode == 401 { throw ClientError.invalidPairingCode }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.serverError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(VaultSyncPairingPayload.self, from: data)
    }

    public static func connectionErrorDescription(_ error: Error, host: String) -> String {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet:
            return "Cannot connect to \(host). Enable AgentVault in Settings > Privacy & Security > Local Network and keep the headset and Mac on the same Wi-Fi. Internet and Tailscale are not required for local pairing."
        case .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return "Cannot reach \(host). Open AgentVault on your Mac, enable Local Network access on both devices, and use the same Wi-Fi. Try Find Macs Again or check the manual address and port."
        default: return error.localizedDescription
        }
    }

    public func health() async throws -> VaultSyncHealthResponse {
        let (data, _) = try await performRequest(method: "GET", pathAndQuery: "/v1/health")
        return try JSONDecoder().decode(VaultSyncHealthResponse.self, from: data)
    }

    /// Downloads the LZFSE-compressed thin SQLite snapshot and atomically writes the decompressed DB to `destinationURL`.
    public func downloadThinSnapshot(
        windowDays: Int = VaultSyncConstants.defaultWindowDays,
        into destinationURL: URL
    ) async throws -> Int64 {
        let (compressed, _) = try await performRequest(
            method: "GET",
            pathAndQuery: "/v1/snapshot/thin?days=\(windowDays)"
        )
        let sqliteBytes = try VaultSyncCompression.decompress(compressed)

        let fm = FileManager.default
        let dir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let tempURL = dir.appendingPathComponent("replica-download-\(UUID().uuidString).sqlite")
        try sqliteBytes.write(to: tempURL, options: [.atomic])

        // Remove stale WAL/SHM siblings before atomic swap
        for suffix in ["-wal", "-shm"] {
            let p = destinationURL.path + suffix
            if fm.fileExists(atPath: p) { try? fm.removeItem(atPath: p) }
        }
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }
        return Int64(sqliteBytes.count)
    }

    /// Fetches incremental deltas since `sinceTs` and merges them transactionally into `localDB`.
    public func pullDelta(
        sinceTs: Int64,
        graphRevision: Int64,
        into localDB: VaultDatabase,
        afterEventID: Int64? = nil
    ) async throws -> VaultSyncDeltaResult {
        let cursorQuery = afterEventID.map { "&after_event_id=\($0)" } ?? ""
        let (data, _) = try await performRequest(
            method: "GET",
            pathAndQuery: "/v1/delta?since_ts=\(sinceTs)&graph_rev=\(graphRevision)\(cursorQuery)"
        )
        let delta = try JSONDecoder().decode(VaultSyncDeltaResponse.self, from: data)

        try await localDB.dbPool.write { db in
            for var s in delta.sessions {
                s.sourceId = nil
                try s.save(db)
            }

            let eventStmt = try db.makeStatement(sql: """
                INSERT INTO events(
                    id, key, session_key, parent_key, seq, ts, kind, model, text,
                    body_z, tool_name, call_id, is_error, on_active_branch, active,
                    redactions, raw_json, native_type
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, NULL, ?)
                ON CONFLICT(key) DO UPDATE SET
                    ts = excluded.ts,
                    kind = excluded.kind,
                    model = excluded.model,
                    text = CASE WHEN LENGTH(COALESCE(events.text, '')) > LENGTH(COALESCE(excluded.text, ''))
                                THEN events.text ELSE excluded.text END,
                    tool_name = excluded.tool_name,
                    is_error = excluded.is_error,
                    on_active_branch = excluded.on_active_branch,
                    active = excluded.active
                """)
            for e in delta.events {
                try eventStmt.execute(arguments: [
                    e.id, e.key, e.sessionKey, e.parentKey, e.seq, e.ts, e.kind, e.model, e.text,
                    e.toolName, e.callId, e.isError, e.onActiveBranch, e.active, e.redactions, e.nativeType
                ])
            }
            for (key, length) in delta.eventTextLengths ?? [:] {
                try db.execute(sql: "UPDATE events SET timeline_text_length = ? WHERE key = ?", arguments: [length, key])
            }

            for u in delta.usage {
                try u.save(db)
            }
            for l in delta.limitSnapshots {
                try l.save(db)
            }
        }

        var updatedGraph = false
        if delta.embeddingGraphChanged {
            try await pullEmbeddingGraph(into: localDB)
            updatedGraph = true
        }

        return VaultSyncDeltaResult(
            serverTs: delta.serverTs,
            sessionsMerged: delta.sessions.count,
            eventsMerged: delta.events.count,
            usageMerged: delta.usage.count,
            embeddingGraphUpdated: updatedGraph,
            embeddingGraphRevision: delta.embeddingGraphRevision,
            eventCursor: delta.eventCursor,
            hasMoreEvents: delta.hasMoreEvents ?? false
        )
    }

    public func pullEmbeddingGraph(into localDB: VaultDatabase) async throws {
        let (compressed, _) = try await performRequest(method: "GET", pathAndQuery: "/v1/embedding-graph")
        let raw = try VaultSyncCompression.decompress(compressed)
        let graph = try JSONDecoder().decode(VaultSyncEmbeddingGraphResponse.self, from: raw)

        try await localDB.dbPool.write { db in
            // Ensure referenced events exist for FK integrity
            let eventStmt = try db.makeStatement(sql: """
                INSERT OR IGNORE INTO events(
                    id, key, session_key, parent_key, seq, ts, kind, model, text,
                    body_z, tool_name, call_id, is_error, on_active_branch, active,
                    redactions, raw_json, native_type
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, NULL, ?)
                """)
            for e in graph.referencedEvents {
                try eventStmt.execute(arguments: [
                    e.id, e.key, e.sessionKey, e.parentKey, e.seq, e.ts, e.kind, e.model, e.text,
                    e.toolName, e.callId, e.isError, e.onActiveBranch, e.active, e.redactions, e.nativeType
                ])
            }

            try db.execute(sql: "DELETE FROM passage_graph_points")
            try db.execute(sql: "DELETE FROM passage_graph_groups")
            try db.execute(sql: "DELETE FROM event_embeddings")

            let embStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO event_embeddings(
                    id, event_id, session_key, chunk_index, content_hash,
                    model, dims, vector, created_at, indexed_text
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let emptyBlob = Data()
            for emb in graph.embeddings {
                try embStmt.execute(arguments: [
                    emb.id, emb.eventId, emb.sessionKey, emb.chunkIndex, emb.contentHash,
                    emb.model, emb.dims, emptyBlob, emb.createdAt, emb.indexedText
                ])
            }

            let groupStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO passage_graph_groups(
                    id, model, dims, revision, fitted_revision, valid_count
                ) VALUES (?, ?, ?, ?, ?, ?)
                """)
            for g in graph.groups {
                try groupStmt.execute(arguments: [
                    g.id, g.model, g.dims, g.revision, g.fittedRevision, g.validCount
                ])
            }

            let pointStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO passage_graph_points(
                    embedding_id, group_id, x, y, z, neighbors
                ) VALUES (?, ?, ?, ?, ?, ?)
                """)
            for p in graph.points {
                try pointStmt.execute(arguments: [
                    p.embeddingId, p.groupId, p.x, p.y, p.z, p.neighbors
                ])
            }
        }
    }

    /// Streams full untruncated transcript events for one session on demand and caches them in `localDB` if provided.
    public func fetchSessionEvents(
        sessionKey: String,
        offset: Int = 0,
        limit: Int = 200,
        cacheInto localDB: VaultDatabase? = nil
    ) async throws -> VaultSyncSessionEventsResponse {
        let encodedKey = sessionKey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionKey
        let (data, _) = try await performRequest(
            method: "GET",
            pathAndQuery: "/v1/sessions/\(encodedKey)/events?offset=\(offset)&limit=\(limit)"
        )
        let response = try JSONDecoder().decode(VaultSyncSessionEventsResponse.self, from: data)

        if let localDB, !response.events.isEmpty {
            try? await localDB.dbPool.write { db in
                let stmt = try db.makeStatement(sql: """
                    INSERT INTO events(
                        id, key, session_key, parent_key, seq, ts, kind, model, text,
                        body_z, tool_name, call_id, is_error, on_active_branch, active,
                        redactions, raw_json, native_type
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET
                        text = excluded.text,
                        timeline_text_length = LENGTH(excluded.text),
                        raw_json = excluded.raw_json,
                        tool_name = excluded.tool_name,
                        is_error = excluded.is_error
                    """)
                for e in response.events {
                    try stmt.execute(arguments: [
                        e.id, e.key, e.sessionKey, e.parentKey, e.seq, e.ts, e.kind, e.model, e.text,
                        e.bodyZ, e.toolName, e.callId, e.isError, e.onActiveBranch, e.active,
                        e.redactions, e.rawJson, e.nativeType
                    ])
                }
            }
        }
        return response
    }

    /// Fetches complete text only for selected events. Older companions use the paged transcript route.
    public func fetchEventTexts(sessionKey: String, sequences: [Int],
                                cacheInto database: VaultDatabase? = nil) async throws -> [EventRecord] {
        guard !sequences.isEmpty else { return [] }
        precondition(sequences.count <= 24)
        let encodedKey = sessionKey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionKey
        let query = sequences.map(String.init).joined(separator: ",")
        let events: [EventRecord]
        do {
            let (data, _) = try await performRequest(method: "GET",
                pathAndQuery: "/v1/sessions/\(encodedKey)/event-texts?seqs=\(query)")
            events = try JSONDecoder().decode([EventRecord].self, from: data)
        } catch ClientError.serverError(404, _) {
            let all = try await fetchAllSessionEvents(sessionKey: sessionKey, cacheInto: database)
            return all.filter { sequences.contains($0.seq) }
        }
        if let database, !events.isEmpty {
            try await database.dbPool.write { db in
                for event in events {
                    try db.execute(sql: """
                        UPDATE events SET text = ?, timeline_text_length = LENGTH(?)
                        WHERE session_key = ? AND seq = ? AND active = 1
                        """, arguments: [event.text, event.text, sessionKey, event.seq])
                }
            }
        }
        return events
    }

    public func fetchAllSessionEvents(sessionKey: String, cacheInto database: VaultDatabase? = nil) async throws -> [EventRecord] {
        var events: [EventRecord] = []
        while true {
            try Task.checkCancellation()
            let page = try await fetchSessionEvents(sessionKey: sessionKey, offset: events.count,
                limit: 1000, cacheInto: database)
            events.append(contentsOf: page.events)
            if events.count >= page.totalCount || page.events.isEmpty { return events }
        }
    }

    /// Every page has a stable ID cursor, including dense same-second events.
    public func pullTimelineWindow(start: Int64, end: Int64, into database: VaultDatabase) async throws {
        var afterID: Int64 = 0
        while true {
            try Task.checkCancellation()
            let (data, _) = try await performRequest(method: "GET",
                pathAndQuery: "/v1/timeline?start_ts=\(start)&end_ts=\(end)&after_id=\(afterID)")
            let page = try JSONDecoder().decode(VaultTimelinePage.self, from: data)
            try await page.merge(into: database)
            guard let next = page.nextAfterID, next > afterID else { return }
            afterID = next
        }
    }

    public func search(request: VaultSyncSearchRequest) async throws -> SearchResponse {
        let body = try JSONEncoder().encode(request)
        let (data, _) = try await performRequest(
            method: "POST",
            pathAndQuery: "/v1/search",
            body: body,
            contentType: "application/json"
        )
        return try JSONDecoder().decode(SearchResponse.self, from: data)
    }

    public func translateVoice(transcript: String, context: VoiceContextSnapshot) async throws -> VoiceLLMTranslationResult {
        let body = try JSONEncoder().encode(VaultVoiceTranslationRequest(transcript: transcript, context: context))
        let (data, _) = try await performRequest(method: "POST", pathAndQuery: "/v1/voice/translate",
            body: body, contentType: "application/json")
        return try JSONDecoder().decode(VoiceLLMTranslationResult.self, from: data)
    }

    public func postVoiceInteraction(_ record: VoiceInteractionRecord) async throws {
        let body = try JSONEncoder().encode(record)
        _ = try await performRequest(
            method: "POST",
            pathAndQuery: "/v1/voice-interactions",
            body: body,
            contentType: "application/json"
        )
    }

    // MARK: - Transport with LAN -> Tailscale fallback

    func performRequest(
        method: String,
        pathAndQuery: String,
        body: Data? = nil,
        contentType: String? = nil,
        responseLimit: Int? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let bases = endpoint.candidateBaseURLs()
        guard !bases.isEmpty else { throw ClientError.invalidEndpoint }

        var lastError: Error = ClientError.invalidEndpoint
        for base in bases {
            guard let url = URL(string: base.absoluteString + pathAndQuery) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            if let contentType {
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            req.httpBody = body

            do {
                let data: Data
                let resp: URLResponse
                if let responseLimit {
                    (data, resp) = try await boundedResponse(for: req, limit: responseLimit)
                } else {
                    (data, resp) = try await session.data(for: req)
                }
                guard let http = resp as? HTTPURLResponse else { continue }
                if http.statusCode == 401 { throw ClientError.unauthorized }
                guard (200..<300).contains(http.statusCode) else {
                    let msg = String(data: data, encoding: .utf8) ?? ""
                    throw ClientError.serverError(http.statusCode, msg)
                }
                return (data, http)
            } catch let err as ClientError {
                throw err
            } catch {
                try Task.checkCancellation()
                lastError = error
                continue
            }
        }
        throw ClientError.networkUnavailable(Self.connectionErrorDescription(lastError, host: endpoint.host))
    }

    private func boundedResponse(for request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard response.expectedContentLength <= limit else { throw ClientError.serverError(413, "Response too large.") }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < limit else { throw ClientError.serverError(413, "Response too large.") }
            data.append(byte)
        }
        return (data, response)
    }
}

/// Keychain + UserDefaults persistence for the paired `m1max` sync endpoint on Vision Pro.
public enum VaultRemoteEndpointStore {
    private static let defaultsKey = "agentvault.visionos.remoteEndpoint.meta"
    private static let keychainService = "com.konradgnat.agentvault.sync"
    private static let keychainAccount = "bearer-token"

    private struct Meta: Codable {
        let host: String
        let tailscaleHost: String?
        let port: UInt16
    }

    public static func save(_ endpoint: VaultRemoteEndpoint) {
        let meta = Meta(host: endpoint.host, tailscaleHost: endpoint.tailscaleHost, port: endpoint.port)
        if let data = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
        saveTokenToKeychain(endpoint.token)
    }

    public static func load() -> VaultRemoteEndpoint? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let meta = try? JSONDecoder().decode(Meta.self, from: data),
              let token = loadTokenFromKeychain(),
              !token.isEmpty else {
            return nil
        }
        return VaultRemoteEndpoint(
            host: meta.host,
            tailscaleHost: meta.tailscaleHost,
            port: meta.port,
            token: token
        )
    }

    public static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func saveTokenToKeychain(_ token: String) {
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }

    private static func loadTokenFromKeychain() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
