#if os(macOS)
import Foundation
#if os(macOS)
import SystemConfiguration
#endif
import Network
import Security
import GRDB

/// Lightweight HTTP/1.1 + Bonjour (`_agentvault._tcp`) companion sync server running on macOS.
/// Embedded in `AgentVaultApp` (active while the app is open) and also runnable via `av serve`.
public final class VaultSyncServer: @unchecked Sendable {
    public struct Config: Sendable {
        public var port: UInt16
        public var defaultWindowDays: Int
        public var tailscaleHost: String?
        public var pairingFileURL: URL
        public var snapshotCacheDirectory: URL
        public var voiceConfig: VoiceConfig?
        public var advertiseBonjour: Bool

        public init(
            port: UInt16 = VaultSyncConstants.defaultPort,
            defaultWindowDays: Int = VaultSyncConstants.defaultWindowDays,
            tailscaleHost: String? = VaultSyncConstants.defaultTailscaleHost,
            pairingFileURL: URL = VaultDatabase.defaultDirectoryURL().appendingPathComponent("sync-pairing.json"),
            snapshotCacheDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("agentvault-sync-cache", isDirectory: true),
            advertiseBonjour: Bool = true,
            voiceConfig: VoiceConfig? = nil
        ) {
            self.port = port
            self.defaultWindowDays = defaultWindowDays
            self.tailscaleHost = tailscaleHost
            self.pairingFileURL = pairingFileURL
            self.snapshotCacheDirectory = snapshotCacheDirectory
            self.advertiseBonjour = advertiseBonjour
            self.voiceConfig = voiceConfig
        }
    }

    private let db: VaultDatabase
    private let searchEngine: HybridSearchEngine
    private let codeStore: VaultCodeStore
    private let voiceStore: VoiceInteractionStore
    private let config: Config
    private let queue = DispatchQueue(label: "com.agentvault.sync-server", qos: .userInitiated)
    private let stateLock = NSLock()

    private var listener: NWListener?
    private var _pairing: VaultSyncPairingPayload
    private var _isRunning = false
    private var _actualPort: UInt16 = 0
    private var _lastClientActivityAt: Date?
    private var _requestCount: Int = 0

    // Snapshot cache guarded by snapshotLock
    private let snapshotLock = NSLock()
    private var cachedSnapshotRev: Int64?
    private var cachedSnapshotDays: Int?
    private var cachedSnapshotData: Data?
    private var cachedSnapshotBuiltAt: Date?

    public var isRunning: Bool { stateLock.withLock { _isRunning } }
    public var actualPort: UInt16 { stateLock.withLock { _actualPort } }
    public var pairingPayload: VaultSyncPairingPayload { stateLock.withLock { _pairing } }
    public var lastClientActivityAt: Date? { stateLock.withLock { _lastClientActivityAt } }
    public var requestCount: Int { stateLock.withLock { _requestCount } }

    public init(
        db: VaultDatabase,
        embedder: any EmbeddingProvider = LocalEmbeddingClient(),
        config: Config = Config()
    ) {
        self.db = db
        self.searchEngine = HybridSearchEngine(db: db, embedder: embedder)
        self.voiceStore = VoiceInteractionStore(db: db)
        self.codeStore = VaultCodeStore(databasePath: db.path)
        self.config = config
        self._pairing = Self.loadOrCreatePairing(config: config)
    }

    @discardableResult
    public func regeneratePairing() -> VaultSyncPairingPayload {
        let fresh = Self.createPairing(config: config)
        Self.savePairing(fresh, to: config.pairingFileURL)
        stateLock.withLock { _pairing = fresh }
        return fresh
    }

    public func start() throws {
        if isRunning { return }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = config.port == 0
            ? .any
            : (NWEndpoint.Port(rawValue: config.port) ?? NWEndpoint.Port(rawValue: VaultSyncConstants.defaultPort)!)

        let listener = try NWListener(using: params, on: nwPort)
        if config.advertiseBonjour {
            let host = Host.current().localizedName ?? "AgentVault Mac"
            listener.service = NWListener.Service(name: host, type: VaultSyncConstants.bonjourServiceType)
        }

        final class StartErrorBox: @unchecked Sendable {
            var error: Error?
        }
        let readySem = DispatchSemaphore(value: 0)
        let errorBox = StartErrorBox()

        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let boundPort = listener.port?.rawValue ?? self.config.port
                self.stateLock.withLock {
                    self._isRunning = true
                    self._actualPort = boundPort
                    if self._pairing.port != boundPort && boundPort != 0 {
                        self._pairing = VaultSyncPairingPayload(
                            host: self._pairing.host,
                            tailscaleHost: self._pairing.tailscaleHost,
                            port: boundPort,
                            token: self._pairing.token,
                            shortCode: self._pairing.shortCode,
                            createdAt: self._pairing.createdAt
                        )
                    }
                }
                readySem.signal()
            case .failed(let err):
                errorBox.error = err
                self.stateLock.withLock { self._isRunning = false }
                readySem.signal()
            case .cancelled:
                self.stateLock.withLock { self._isRunning = false }
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        self.listener = listener
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + .seconds(5))
        if let startError = errorBox.error {
            throw startError
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        stateLock.withLock {
            _isRunning = false
            _actualPort = 0
        }
    }

    // MARK: - Connection & HTTP/1.1 Parsing

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequest(on: conn, buffer: Data())
    }

    private func receiveRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else {
                conn.cancel()
                return
            }
            if error != nil {
                conn.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }

            if let parsed = Self.parseHTTPRequest(acc) {
                self.stateLock.withLock {
                    self._lastClientActivityAt = Date()
                    self._requestCount += 1
                }
                Task {
                    let response = await self.route(parsed)
                    self.sendResponse(response, on: conn)
                }
                return
            }

            if isComplete || acc.count > 16 * 1024 * 1024 {
                conn.cancel()
                return
            }
            self.receiveRequest(on: conn, buffer: acc)
        }
    }

    private struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private struct HTTPResponse: Sendable {
        let status: Int
        let reason: String
        let headers: [String: String]
        let body: Data

        static func json<T: Encodable>(_ value: T, status: Int = 200, reason: String = "OK") -> HTTPResponse {
            let encoder = JSONEncoder()
            let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
            return HTTPResponse(
                status: status,
                reason: reason,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body: data
            )
        }

        static func error(_ status: Int, _ message: String) -> HTTPResponse {
            struct ErrBody: Encodable { let error: String }
            let reason: String
            switch status {
            case 400: reason = "Bad Request"
            case 401: reason = "Unauthorized"
            case 404: reason = "Not Found"
            case 405: reason = "Method Not Allowed"
            case 409: reason = "Conflict"
            case 413: reason = "Payload Too Large"
            default: reason = "Internal Server Error"
            }
            return .json(ErrBody(error: message), status: status, reason: reason)
        }
    }

    private static func parseHTTPRequest(_ data: Data) -> HTTPRequest? {
        let sep = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: sep) else { return nil }
        let headerData = data.subdata(in: 0..<headerEnd.lowerBound)
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }

        let method = parts[0].uppercased()
        let rawTarget = parts[1]

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEnd.upperBound
        let availableBody = data.count - bodyStart
        guard availableBody >= contentLength else { return nil }
        let body = contentLength > 0 ? data.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()

        let comps = URLComponents(string: "http://localhost" + rawTarget)
        let path = comps?.path ?? rawTarget
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        return HTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
    }

    private func sendResponse(_ response: HTTPResponse, on conn: NWConnection) {
        var headerText = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        var allHeaders = response.headers
        allHeaders["Content-Length"] = "\(response.body.count)"
        allHeaders["Connection"] = "close"
        allHeaders["X-AgentVault-API"] = VaultSyncConstants.apiVersion
        for (k, v) in allHeaders {
            headerText += "\(k): \(v)\r\n"
        }
        headerText += "\r\n"

        var wire = Data(headerText.utf8)
        wire.append(response.body)
        conn.send(content: wire, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    // MARK: - Routing

    private func isAuthorized(_ req: HTTPRequest) -> Bool {
        guard let auth = req.headers["authorization"] else { return false }
        let prefix = "Bearer "
        guard auth.hasPrefix(prefix) else { return false }
        let candidate = String(auth.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return candidate == pairingPayload.token
    }

    private func route(_ req: HTTPRequest) async -> HTTPResponse {
        // Pairing endpoint does not require Bearer token; validates 6-digit shortCode.
        if req.method == "POST" && req.path == "/v1/pair" {
            return handlePair(req)
        }

        guard isAuthorized(req) else {
            return .error(401, "Missing or invalid bearer token")
        }

        switch (req.method, req.path) {
        case ("GET", "/v1/code/repositories"), ("GET", "/v1/code/snapshot"), ("GET", "/v1/code/file"), ("GET", "/v1/code/chunk"):
            return await handleCode(req)
        case ("GET", "/v1/health"):
            return handleHealth()
        case ("GET", "/v1/snapshot/thin"):
            let days = Int(req.query["days"] ?? "") ?? config.defaultWindowDays
            return handleThinSnapshot(days: days)
        case ("GET", "/v1/delta"):
            let sinceTs = Int64(req.query["since_ts"] ?? "") ?? 0
            let graphRev = Int64(req.query["graph_rev"] ?? "") ?? -1
            return handleDelta(sinceTs: sinceTs, clientGraphRev: graphRev,
                afterEventID: Int64(req.query["after_event_id"] ?? ""))
        case ("GET", "/v1/timeline"):
            guard let start = Int64(req.query["start_ts"] ?? ""),
                  let end = Int64(req.query["end_ts"] ?? ""), end >= start else {
                return .error(400, "A valid timeline start_ts and end_ts are required")
            }
            do {
                return .json(try VaultTimelinePage.read(from: db, start: start, end: end,
                    afterID: Int64(req.query["after_id"] ?? "") ?? 0,
                    limit: Int(req.query["limit"] ?? "") ?? 2000))
            } catch { return .error(500, error.localizedDescription) }
        case ("GET", "/v1/embedding-graph"):
            return handleEmbeddingGraph()
        case ("POST", "/v1/search"):
            return await handleSearch(req)
        case ("POST", "/v1/voice/translate"):
            guard req.body.count <= 65536,
                  let request = try? JSONDecoder().decode(VaultVoiceTranslationRequest.self, from: req.body),
                  !request.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  request.transcript.count <= 8000 else {
                return .error(400, "A voice transcript of 1 to 8000 characters is required")
            }
            do {
                let result = try await VoiceLLMClient(config: config.voiceConfig ?? VaultConfig.load().voice)
                    .translate(transcript: request.transcript, context: request.context)
                return .json(result)
            } catch {
                // Upstream errors may contain private endpoint details or response bodies.
                return .error(502, "Mac voice model unavailable. Check Voice settings on the Mac.")
            }
        case ("POST", "/v1/voice-interactions"):
            return handleVoiceInteraction(req)
        default:
            // Return complete text for a bounded set of event sequences in one session.
            if req.method == "GET",
               req.path.hasPrefix("/v1/sessions/"),
               req.path.hasSuffix("/event-texts") {
                let start = req.path.index(req.path.startIndex, offsetBy: "/v1/sessions/".count)
                let end = req.path.index(req.path.endIndex, offsetBy: -"/event-texts".count)
                let rawKey = String(req.path[start..<end])
                let sessionKey = rawKey.removingPercentEncoding ?? rawKey
                let sequences = (req.query["seqs"] ?? "").split(separator: ",").compactMap { Int($0) }
                guard !sequences.isEmpty, sequences.count <= 24 else {
                    return .error(400, "Provide 1 to 24 event sequences")
                }
                return handleEventTexts(sessionKey: sessionKey, sequences: sequences)
            }
            // Match GET /v1/sessions/<key>/events
            if req.method == "GET",
               req.path.hasPrefix("/v1/sessions/"),
               req.path.hasSuffix("/events") {
                let start = req.path.index(req.path.startIndex, offsetBy: "/v1/sessions/".count)
                let end = req.path.index(req.path.endIndex, offsetBy: -"/events".count)
                let rawKey = String(req.path[start..<end])
                let sessionKey = rawKey.removingPercentEncoding ?? rawKey
                let offset = max(0, Int(req.query["offset"] ?? "") ?? 0)
                let limit = max(1, min(Int(req.query["limit"] ?? "") ?? 200, 1000))
                return handleSessionEvents(sessionKey: sessionKey, offset: offset, limit: limit)
            }
            return .error(404, "Unknown endpoint: \(req.method) \(req.path)")
        }
    }

    private func handleCode(_ req: HTTPRequest) async -> HTTPResponse {
        do {
            if req.path == "/v1/code/repositories" { return .json(try await codeStore.catalog()) }
            guard let id = UUID(uuidString: req.query["source"] ?? "") else { return .error(400, "Invalid source identifier.") }
            if req.path == "/v1/code/snapshot" {
                guard let offset = Int(req.query["offset"] ?? "0") else { return .error(400, "Invalid snapshot cursor.") }
                return .json(try await codeStore.page(source: id, offset: offset, generation: req.query["generation"]))
            }
            guard let ordinal = Int(req.query["entry"] ?? ""), let generation = req.query["generation"] else {
                return .error(400, "An indexed file reference is required.")
            }
            if req.path == "/v1/code/chunk" {
                guard let offset = Int64(req.query["offset"] ?? "") else { return .error(400, "Invalid file cursor.") }
                return .json(try await codeStore.chunk(source: id, generation: generation, entry: ordinal,
                                                       offset: offset, version: req.query["version"]))
            }
            return .json(try await codeStore.file(source: id, generation: generation, entry: ordinal))
        } catch let failure as VaultCodeStore.Failure {
            return .error(failure.status, failure.message)
        } catch {
            // Filesystem/decoding errors may include a private local path.
            return .error(500, "The Mac could not read the repository index.")
        }
    }

    private func handlePair(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSONDecoder().decode(VaultSyncPairRequest.self, from: req.body) else {
            return .error(400, "Invalid pairing request")
        }
        let current = pairingPayload
        let cleaned = body.code.filter(\.isNumber)
        guard cleaned == current.shortCode else {
            return .error(401, "Invalid pairing code")
        }
        var localHostname: String?
        #if os(macOS)
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String? { localHostname = name + ".local" }
        #endif
        return .json(VaultSyncPairingPayload(host: current.host, tailscaleHost: current.tailscaleHost,
            port: current.port, token: current.token, shortCode: current.shortCode,
            createdAt: current.createdAt, localHostname: localHostname))
    }

    private func handleHealth() -> HTTPResponse {
        do {
            let info = try VaultThinSnapshotBuilder.vaultRevision(in: db)
            let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            return .json(VaultSyncHealthResponse(
                hostName: host,
                vaultRevision: info.revision,
                sessionCount: info.sessions,
                eventCount: info.events,
                embeddingGraphRevision: info.graphRev,
                thinWindowDays: config.defaultWindowDays
            ))
        } catch {
            return .error(500, error.localizedDescription)
        }
    }

    private func handleThinSnapshot(days: Int) -> HTTPResponse {
        do {
            let info = try VaultThinSnapshotBuilder.vaultRevision(in: db)
            let clampedDays = max(1, min(days, 3650))

            let cached: Data? = snapshotLock.withLock {
                if let data = cachedSnapshotData,
                   cachedSnapshotRev == info.revision,
                   cachedSnapshotDays == clampedDays,
                   let builtAt = cachedSnapshotBuiltAt,
                   Date().timeIntervalSince(builtAt) < 300 {
                    return data
                }
                return nil
            }

            let compressed: Data
            if let cached {
                compressed = cached
            } else {
                try FileManager.default.createDirectory(at: config.snapshotCacheDirectory, withIntermediateDirectories: true)
                let outURL = config.snapshotCacheDirectory.appendingPathComponent("thin-\(clampedDays)d.sqlite")
                let builder = VaultThinSnapshotBuilder()
                _ = try builder.buildThinSnapshot(from: db, to: outURL, windowDays: clampedDays)
                let raw = try Data(contentsOf: outURL)
                compressed = try VaultSyncCompression.compress(raw)
                snapshotLock.withLock {
                    cachedSnapshotRev = info.revision
                    cachedSnapshotDays = clampedDays
                    cachedSnapshotData = compressed
                    cachedSnapshotBuiltAt = Date()
                }
            }

            return HTTPResponse(
                status: 200,
                reason: "OK",
                headers: [
                    "Content-Type": "application/octet-stream",
                    "X-AgentVault-Compression": "lzfse",
                    "X-AgentVault-Revision": "\(info.revision)",
                    "X-AgentVault-Graph-Revision": "\(info.graphRev)"
                ],
                body: compressed
            )
        } catch {
            return .error(500, "Failed to build thin snapshot: \(error.localizedDescription)")
        }
    }

    private func handleDelta(sinceTs: Int64, clientGraphRev: Int64, afterEventID: Int64?) -> HTTPResponse {
        do {
            let nowTs = Int64(Date().timeIntervalSince1970)
            let info = try VaultThinSnapshotBuilder.vaultRevision(in: db)

            let payload: VaultSyncDeltaResponse = try db.dbPool.read { sql in
                var sessions = try SessionRecord.fetchAll(sql, sql: """
                    SELECT * FROM sessions
                    WHERE COALESCE(ended_at, started_at) >= ? OR started_at >= ?
                    ORDER BY started_at DESC
                    LIMIT 2000
                    """, arguments: [sinceTs, sinceTs])

                let eventRows = try Row.fetchAll(sql, sql: """
                    SELECT id, key, session_key, parent_key, seq, ts, kind, model,
                           SUBSTR(text, 1, ?) AS text, LENGTH(text) AS full_text_length, tool_name, call_id, is_error,
                           on_active_branch, active, redactions, native_type
                    FROM events
                    WHERE \(afterEventID == nil ? "ts >= ?" : "id > ?")
                    ORDER BY id ASC
                    LIMIT 10000
                    """, arguments: [VaultThinSnapshotBuilder.maxPreviewChars, afterEventID ?? sinceTs])

                let events = eventRows.map { row in
                    EventRecord(
                        id: row["id"],
                        key: row["key"],
                        sessionKey: row["session_key"],
                        parentKey: row["parent_key"],
                        seq: row["seq"],
                        ts: row["ts"],
                        kind: row["kind"],
                        model: row["model"],
                        text: row["text"],
                        bodyZ: nil,
                        toolName: row["tool_name"],
                        callId: row["call_id"],
                        isError: row["is_error"],
                        onActiveBranch: row["on_active_branch"] ?? 1,
                        active: row["active"] ?? 1,
                        redactions: row["redactions"] ?? 0,
                        rawJson: nil,
                        nativeType: row["native_type"]
                    )
                }

                // Newly imported old transcripts may reference sessions outside the time cursor.
                let missingKeys = Set(events.map(\.sessionKey)).subtracting(sessions.map(\.key))
                if !missingKeys.isEmpty {
                    sessions += try SessionRecord.filter(missingKeys.contains(Column("key"))).fetchAll(sql)
                }

                let usage = try UsageRecord.fetchAll(sql, sql: """
                    SELECT * FROM usage WHERE ts >= ? ORDER BY ts ASC LIMIT 10000
                    """, arguments: [sinceTs])

                let limits = try LimitSnapshotRecord.fetchAll(sql, sql: """
                    SELECT * FROM limit_snapshots WHERE observed_at >= ? ORDER BY observed_at ASC LIMIT 500
                    """, arguments: [sinceTs])

                return VaultSyncDeltaResponse(
                    serverTs: nowTs,
                    sessions: sessions,
                    events: events,
                    usage: usage,
                    limitSnapshots: limits,
                    embeddingGraphRevision: info.graphRev,
                    embeddingGraphChanged: clientGraphRev >= 0 && info.graphRev != clientGraphRev,
                    eventTextLengths: Dictionary(uniqueKeysWithValues: eventRows.map { row in
                        (row["key"] as String, (row["full_text_length"] as Int?) ?? 0)
                    }),
                    eventCursor: afterEventID == nil ? nil : (events.last?.id ?? afterEventID),
                    hasMoreEvents: afterEventID == nil ? nil : events.count == 10000
                )
            }

            return .json(payload)
        } catch {
            return .error(500, error.localizedDescription)
        }
    }

    private func handleEmbeddingGraph() -> HTTPResponse {
        do {
            let info = try VaultThinSnapshotBuilder.vaultRevision(in: db)
            let graph: VaultSyncEmbeddingGraphResponse = try db.dbPool.read { sql in
                let groups: [PassageGraphGroupDTO] = try Row.fetchAll(sql, sql: """
                    SELECT id, model, dims, revision, fitted_revision, valid_count
                    FROM passage_graph_groups ORDER BY id
                    """).map { row in
                    PassageGraphGroupDTO(
                        id: row["id"],
                        model: row["model"],
                        dims: row["dims"],
                        revision: row["revision"],
                        fittedRevision: row["fitted_revision"],
                        validCount: row["valid_count"]
                    )
                }
                let points: [PassageGraphPointDTO] = try Row.fetchAll(sql, sql: """
                    SELECT embedding_id, group_id, x, y, z, neighbors
                    FROM passage_graph_points ORDER BY embedding_id
                    """).map { row in
                    PassageGraphPointDTO(
                        embeddingId: row["embedding_id"],
                        groupId: row["group_id"],
                        x: row["x"],
                        y: row["y"],
                        z: row["z"],
                        neighbors: row["neighbors"]
                    )
                }
                let embeddings: [ThinEmbeddingDTO] = try Row.fetchAll(sql, sql: """
                    SELECT b.id, b.event_id, b.session_key, b.chunk_index,
                           b.content_hash, b.model, b.dims, b.indexed_text, b.created_at
                    FROM event_embeddings b
                    INNER JOIN passage_graph_points p ON p.embedding_id = b.id
                    ORDER BY b.id
                    """).map { row in
                    ThinEmbeddingDTO(
                        id: row["id"],
                        eventId: row["event_id"],
                        sessionKey: row["session_key"],
                        chunkIndex: row["chunk_index"],
                        contentHash: row["content_hash"],
                        model: row["model"],
                        dims: row["dims"],
                        indexedText: row["indexed_text"],
                        createdAt: row["created_at"]
                    )
                }
                let refEvents: [EventRecord] = try Row.fetchAll(sql, sql: """
                    SELECT e.id, e.key, e.session_key, e.parent_key, e.seq, e.ts, e.kind,
                           e.model, SUBSTR(e.text, 1, ?) AS text, e.tool_name, e.call_id,
                           e.is_error, e.on_active_branch, e.active, e.redactions, e.native_type
                    FROM events e
                    WHERE e.id IN (
                        SELECT b.event_id FROM event_embeddings b
                        INNER JOIN passage_graph_points p ON p.embedding_id = b.id
                    )
                    """, arguments: [VaultThinSnapshotBuilder.maxPreviewChars]).map { row in
                    EventRecord(
                        id: row["id"],
                        key: row["key"],
                        sessionKey: row["session_key"],
                        parentKey: row["parent_key"],
                        seq: row["seq"],
                        ts: row["ts"],
                        kind: row["kind"],
                        model: row["model"],
                        text: row["text"],
                        bodyZ: nil,
                        toolName: row["tool_name"],
                        callId: row["call_id"],
                        isError: row["is_error"],
                        onActiveBranch: row["on_active_branch"] ?? 1,
                        active: row["active"] ?? 1,
                        redactions: row["redactions"] ?? 0,
                        rawJson: nil,
                        nativeType: row["native_type"]
                    )
                }
                return VaultSyncEmbeddingGraphResponse(
                    revision: info.graphRev,
                    groups: groups,
                    points: points,
                    embeddings: embeddings,
                    referencedEvents: refEvents
                )
            }
            let raw = try JSONEncoder().encode(graph)
            let compressed = try VaultSyncCompression.compress(raw)
            return HTTPResponse(
                status: 200,
                reason: "OK",
                headers: [
                    "Content-Type": "application/octet-stream",
                    "X-AgentVault-Compression": "lzfse"
                ],
                body: compressed
            )
        } catch {
            return .error(500, error.localizedDescription)
        }
    }

    private func handleEventTexts(sessionKey: String, sequences: [Int]) -> HTTPResponse {
        do {
            let events: [EventRecord] = try db.dbPool.read { sql in
                let placeholders = Array(repeating: "?", count: sequences.count).joined(separator: ",")
                var arguments: [any DatabaseValueConvertible] = [sessionKey]
                arguments.append(contentsOf: sequences)
                return try EventRecord.fetchAll(sql, sql: """
                    SELECT * FROM events WHERE session_key = ? AND active = 1
                    AND seq IN (\(placeholders)) ORDER BY seq ASC
                    """, arguments: StatementArguments(arguments))
            }
            return .json(events)
        } catch {
            return .error(500, error.localizedDescription)
        }
    }

    private func handleSessionEvents(sessionKey: String, offset: Int, limit: Int) -> HTTPResponse {
        do {
            let response: VaultSyncSessionEventsResponse = try db.dbPool.read { sql in
                let total = try Int.fetchOne(
                    sql,
                    sql: "SELECT COUNT(*) FROM events WHERE session_key = ? AND active = 1",
                    arguments: [sessionKey]
                ) ?? 0
                let events = try EventRecord.fetchAll(sql, sql: """
                    SELECT * FROM events
                    WHERE session_key = ? AND active = 1
                    ORDER BY seq ASC
                    LIMIT ? OFFSET ?
                    """, arguments: [sessionKey, limit, offset])
                return VaultSyncSessionEventsResponse(
                    sessionKey: sessionKey,
                    totalCount: total,
                    offset: offset,
                    limit: limit,
                    events: events
                )
            }
            return .json(response)
        } catch {
            return .error(500, error.localizedDescription)
        }
    }

    private func handleSearch(_ req: HTTPRequest) async -> HTTPResponse {
        guard let searchReq = try? JSONDecoder().decode(VaultSyncSearchRequest.self, from: req.body) else {
            return .error(400, "Invalid search request JSON")
        }
        do {
            let filter = SearchFilter(
                harness: searchReq.harness,
                project: searchReq.project,
                since: searchReq.since,
                until: searchReq.until,
                kind: searchReq.kind,
                limit: max(1, min(searchReq.limit, 100))
            )
            let result = try await searchEngine.search(query: searchReq.query, mode: searchReq.mode, filter: filter)
            return .json(result)
        } catch {
            return .error(500, error.localizedDescription)
        }
    }

    private func handleVoiceInteraction(_ req: HTTPRequest) -> HTTPResponse {
        guard let record = try? JSONDecoder().decode(VoiceInteractionRecord.self, from: req.body) else {
            return .error(400, "Invalid voice interaction JSON")
        }
        do {
            try voiceStore.insert(record)
            return HTTPResponse(status: 204, reason: "No Content", headers: [:], body: Data())
        } catch {
            return .error(500, error.localizedDescription)
        }
    }

    // MARK: - Pairing Persistence

    private static func loadOrCreatePairing(config: Config) -> VaultSyncPairingPayload {
        if let data = try? Data(contentsOf: config.pairingFileURL),
           let decoded = try? JSONDecoder().decode(VaultSyncPairingPayload.self, from: data),
           !decoded.token.isEmpty {
            return decoded
        }
        let fresh = createPairing(config: config)
        savePairing(fresh, to: config.pairingFileURL)
        return fresh
    }

    private static func createPairing(config: Config) -> VaultSyncPairingPayload {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let shortCode = String(format: "%06d", Int.random(in: 100_000...999_999))
        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return VaultSyncPairingPayload(
            host: host,
            tailscaleHost: config.tailscaleHost,
            port: config.port == 0 ? VaultSyncConstants.defaultPort : config.port,
            token: token,
            shortCode: shortCode,
            createdAt: Int64(Date().timeIntervalSince1970)
        )
    }

    private static func savePairing(_ payload: VaultSyncPairingPayload, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}
#endif
