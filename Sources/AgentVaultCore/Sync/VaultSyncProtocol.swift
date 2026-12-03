import Foundation
import Compression

public enum VaultSyncConstants {
    public static let bonjourServiceType = "_agentvault._tcp"
    public static let defaultPort: UInt16 = 8742
    public static let apiVersion = "v1"
    public static let defaultWindowDays = 30
    /// A fallback belongs to the paired Mac, never to a shared product default.
    public static let defaultTailscaleHost: String? = nil
}

public struct VaultSyncHealthResponse: Codable, Sendable, Equatable {
    public let status: String
    public let version: String
    public let hostName: String
    public let vaultRevision: Int64
    public let sessionCount: Int
    public let eventCount: Int
    public let embeddingGraphRevision: Int64
    public let thinWindowDays: Int

    public init(
        status: String = "ok",
        version: String = VaultSyncConstants.apiVersion,
        hostName: String,
        vaultRevision: Int64,
        sessionCount: Int,
        eventCount: Int,
        embeddingGraphRevision: Int64,
        thinWindowDays: Int = VaultSyncConstants.defaultWindowDays
    ) {
        self.status = status
        self.version = version
        self.hostName = hostName
        self.vaultRevision = vaultRevision
        self.sessionCount = sessionCount
        self.eventCount = eventCount
        self.embeddingGraphRevision = embeddingGraphRevision
        self.thinWindowDays = thinWindowDays
    }
}

public struct VaultSyncPairRequest: Codable, Sendable {
    public let code: String

    public init(code: String) {
        self.code = code
    }
}

public struct VaultSyncPairingPayload: Codable, Sendable, Equatable {
    public let host: String
    public let localHostname: String?
    public let tailscaleHost: String?
    public let port: UInt16
    public let token: String
    public let shortCode: String
    public let createdAt: Int64

    public init(
        host: String,
        tailscaleHost: String?,
        port: UInt16,
        token: String,
        shortCode: String,
        createdAt: Int64,
        localHostname: String? = nil
    ) {
        self.host = host
        self.localHostname = localHostname
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.token = token
        self.shortCode = shortCode
        self.createdAt = createdAt
    }
    /// Only the code-authorized pairing response may select a durable .local address.
    public func preferredConnectionHost(fallback: String) -> String {
        guard var name = localHostname?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return fallback }
        if name.hasSuffix(".") { name.removeLast() }
        guard name.hasSuffix(".local"), name.count <= 253 else { return fallback }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { return fallback }
        return name
    }

}

public struct VaultSyncDeltaResponse: Codable, Sendable {
    public let serverTs: Int64
    public let sessions: [SessionRecord]
    public let events: [EventRecord]
    public let usage: [UsageRecord]
    public let limitSnapshots: [LimitSnapshotRecord]
    public let embeddingGraphRevision: Int64
    public let embeddingGraphChanged: Bool
    public let eventTextLengths: [String: Int]?
    public let eventCursor: Int64?
    public let hasMoreEvents: Bool?

    public init(
        serverTs: Int64,
        sessions: [SessionRecord],
        events: [EventRecord],
        usage: [UsageRecord],
        limitSnapshots: [LimitSnapshotRecord],
        embeddingGraphRevision: Int64,
        embeddingGraphChanged: Bool,
        eventTextLengths: [String: Int]? = nil,
        eventCursor: Int64? = nil,
        hasMoreEvents: Bool? = nil
    ) {
        self.serverTs = serverTs
        self.sessions = sessions
        self.events = events
        self.usage = usage
        self.limitSnapshots = limitSnapshots
        self.embeddingGraphRevision = embeddingGraphRevision
        self.embeddingGraphChanged = embeddingGraphChanged
        self.eventTextLengths = eventTextLengths
        self.eventCursor = eventCursor
        self.hasMoreEvents = hasMoreEvents
    }
}

public struct PassageGraphGroupDTO: Codable, Sendable {
    public let id: Int64
    public let model: String
    public let dims: Int
    public let revision: Int64
    public let fittedRevision: Int64?
    public let validCount: Int

    public init(
        id: Int64,
        model: String,
        dims: Int,
        revision: Int64,
        fittedRevision: Int64?,
        validCount: Int
    ) {
        self.id = id
        self.model = model
        self.dims = dims
        self.revision = revision
        self.fittedRevision = fittedRevision
        self.validCount = validCount
    }
}

public struct PassageGraphPointDTO: Codable, Sendable {
    public let embeddingId: Int64
    public let groupId: Int64
    public let x: Double
    public let y: Double
    public let z: Double
    public let neighbors: Data

    public init(
        embeddingId: Int64,
        groupId: Int64,
        x: Double,
        y: Double,
        z: Double,
        neighbors: Data
    ) {
        self.embeddingId = embeddingId
        self.groupId = groupId
        self.x = x
        self.y = y
        self.z = z
        self.neighbors = neighbors
    }
}

public struct ThinEmbeddingDTO: Codable, Sendable {
    public let id: Int64
    public let eventId: Int64
    public let sessionKey: String
    public let chunkIndex: Int
    public let contentHash: String
    public let model: String
    public let dims: Int
    public let indexedText: String?
    public let createdAt: Int64

    public init(
        id: Int64,
        eventId: Int64,
        sessionKey: String,
        chunkIndex: Int,
        contentHash: String,
        model: String,
        dims: Int,
        indexedText: String?,
        createdAt: Int64
    ) {
        self.id = id
        self.eventId = eventId
        self.sessionKey = sessionKey
        self.chunkIndex = chunkIndex
        self.contentHash = contentHash
        self.model = model
        self.dims = dims
        self.indexedText = indexedText
        self.createdAt = createdAt
    }
}

public struct VaultSyncEmbeddingGraphResponse: Codable, Sendable {
    public let revision: Int64
    public let groups: [PassageGraphGroupDTO]
    public let points: [PassageGraphPointDTO]
    public let embeddings: [ThinEmbeddingDTO]
    public let referencedEvents: [EventRecord]

    public init(
        revision: Int64,
        groups: [PassageGraphGroupDTO],
        points: [PassageGraphPointDTO],
        embeddings: [ThinEmbeddingDTO],
        referencedEvents: [EventRecord]
    ) {
        self.revision = revision
        self.groups = groups
        self.points = points
        self.embeddings = embeddings
        self.referencedEvents = referencedEvents
    }
}

public struct VaultSyncSessionEventsResponse: Codable, Sendable {
    public let sessionKey: String
    public let totalCount: Int
    public let offset: Int
    public let limit: Int
    public let events: [EventRecord]

    public init(
        sessionKey: String,
        totalCount: Int,
        offset: Int,
        limit: Int,
        events: [EventRecord]
    ) {
        self.sessionKey = sessionKey
        self.totalCount = totalCount
        self.offset = offset
        self.limit = limit
        self.events = events
    }
}

public struct VaultSyncSearchRequest: Codable, Sendable {
    public let query: String
    public let mode: SearchMode
    public let harness: String?
    public let project: String?
    public let kind: String?
    public let since: Int64?
    public let until: Int64?
    public let limit: Int

    public init(
        query: String,
        mode: SearchMode = .hybrid,
        harness: String? = nil,
        project: String? = nil,
        kind: String? = nil,
        since: Int64? = nil,
        until: Int64? = nil,
        limit: Int = 30
    ) {
        self.query = query
        self.mode = mode
        self.harness = harness
        self.project = project
        self.kind = kind
        self.since = since
        self.until = until
        self.limit = limit
    }
}

/// Pure-Apple `Compression` framework helper (LZFSE) shared between macOS server and visionOS client.
public enum VaultSyncCompression {
    public static let maxUncompressedBytes: UInt64 = 1_024 * 1_024 * 1_024
    public enum CompressionError: LocalizedError, Equatable {
        case compressionFailed
        case decompressionFailed
        case invalidHeader
        case payloadTooLarge(UInt64)

        public var errorDescription: String? {
            switch self {
            case .compressionFailed: return "LZFSE compression failed"
            case .decompressionFailed: return "LZFSE decompression failed"
            case .invalidHeader: return "Invalid compressed payload header"
            case .payloadTooLarge(let size):
                let mib = Double(size) / 1_048_576
                return String(format: "Replica is %.1f MiB. The supported uncompressed download limit is 1 GiB.", mib)
            }
        }
    }

    /// Format: 8-byte little-endian uncompressed size followed by raw LZFSE stream.
    public static func compress(_ data: Data) throws -> Data {
        guard UInt64(data.count) <= maxUncompressedBytes else {
            throw CompressionError.payloadTooLarge(UInt64(data.count))
        }
        var header = Data(capacity: 8)
        var rawCount = UInt64(data.count).littleEndian
        withUnsafeBytes(of: &rawCount) { header.append(contentsOf: $0) }
        if data.isEmpty { return header }

        let dstCapacity = max(data.count + 4096, 65_536)
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dstBuffer.deallocate() }

        let compressedSize = data.withUnsafeBytes { srcRaw -> Int in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                dstBuffer, dstCapacity,
                srcPtr, data.count,
                nil,
                COMPRESSION_LZFSE
            )
        }
        guard compressedSize > 0 else {
            throw CompressionError.compressionFailed
        }
        var out = Data(capacity: 8 + compressedSize)
        out.append(header)
        out.append(dstBuffer, count: compressedSize)
        return out
    }

    public static func decompress(_ payload: Data) throws -> Data {
        guard payload.count >= 8 else { throw CompressionError.invalidHeader }
        let size = payload.withUnsafeBytes { bytes in
            UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        }
        guard size <= maxUncompressedBytes else { throw CompressionError.payloadTooLarge(size) }
        let expectedSize = Int(size)
        if expectedSize == 0 {
            guard payload.count == 8 else { throw CompressionError.invalidHeader }
            return Data()
        }

        let compressed = payload.subdata(in: 8..<payload.count)
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: expectedSize)
        defer { dstBuffer.deallocate() }

        let decodedSize = compressed.withUnsafeBytes { srcRaw -> Int in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                dstBuffer, expectedSize,
                srcPtr, compressed.count,
                nil,
                COMPRESSION_LZFSE
            )
        }
        guard decodedSize == expectedSize else {
            throw CompressionError.decompressionFailed
        }
        return Data(bytes: dstBuffer, count: decodedSize)
    }
}
