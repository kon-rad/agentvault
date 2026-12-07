import Foundation

/// Memory-only, generation-bound companion previews. One coordinator represents one
/// visible workspace. Call invalidate() when its source, page or mode changes.
public actor RepositoryPreviewCoordinator {
    public typealias Fetch = @Sendable (RepositorySnapshot, String) async throws -> CompanionRepositoryFile

    private struct Key: Hashable {
        let source: UUID
        let indexedAt: Date
        let revision: String?
        let path: String
        init(_ snapshot: RepositorySnapshot, _ path: String) {
            source = snapshot.sourceID
            indexedAt = snapshot.indexedAt
            revision = snapshot.revision
            self.path = path
        }
    }
    private struct Cached {
        let file: CompanionRepositoryFile
        let cost: Int
        var use: UInt64
    }
    private struct Flight {
        let id: UUID
        let task: Task<CompanionRepositoryFile, Error>
    }

    private let fetch: Fetch
    private let limiter: PreviewRequestLimiter
    private let maxEntries: Int
    private let maxBytes: Int
    private var cache: [Key: Cached] = [:]
    private var flights: [Key: Flight] = [:]
    private var bytes = 0
    private var clock: UInt64 = 0
    private var epoch: UInt64 = 0

    public init(maxConcurrent: Int = 4, maxEntries: Int = 64,
                maxBytes: Int = 4 * 1024 * 1024, fetch: @escaping Fetch) {
        self.fetch = fetch
        limiter = PreviewRequestLimiter(limit: max(1, maxConcurrent))
        self.maxEntries = max(0, maxEntries)
        self.maxBytes = max(0, maxBytes)
    }

    /// Cache and duplicate in-flight requests are keyed by source, generation and
    /// indexed path. A late result after invalidation is never returned or cached.
    public func preview(in snapshot: RepositorySnapshot, path: String) async throws -> CompanionRepositoryFile {
        try Task.checkCancellation()
        guard snapshot.entries.contains(where: { $0.kind == .file && $0.path == path }) else {
            throw RepositoryIndexError.unavailable("Select an indexed file.")
        }
        let key = Key(snapshot, path)
        if var hit = cache[key] {
            clock &+= 1
            hit.use = clock
            cache[key] = hit
            return hit.file
        }
        let startEpoch = epoch
        let flight: Flight
        if let existing = flights[key] {
            flight = existing
        } else {
            let request = fetch
            let gate = limiter
            let task = Task<CompanionRepositoryFile, Error> {
                await gate.acquire()
                do {
                    try Task.checkCancellation()
                    let result = try await request(snapshot, path)
                    await gate.release()
                    return result
                } catch {
                    await gate.release()
                    throw error
                }
            }
            flight = Flight(id: UUID(), task: task)
            flights[key] = flight
        }
        let result: CompanionRepositoryFile
        do {
            result = try await flight.task.value
        } catch {
            if flights[key]?.id == flight.id { flights[key] = nil }
            throw error
        }
        if flights[key]?.id == flight.id { flights[key] = nil }
        try Task.checkCancellation()
        guard epoch == startEpoch else { throw CancellationError() }
        insert(result, for: key)
        return result
    }

    /// Call on source/generation/page/mode changes and when hiding palace code.
    /// Cancellation is advisory; the epoch check also rejects uncooperative work.
    public func invalidate() {
        epoch &+= 1
        for flight in flights.values { flight.task.cancel() }
        flights.removeAll()
        cache.removeAll()
        bytes = 0
    }

    private func insert(_ file: CompanionRepositoryFile, for key: Key) {
        let cost = (file.preview?.text.utf8.count ?? 0) + (file.notice?.utf8.count ?? 0)
        guard maxEntries > 0, cost <= maxBytes else { return }
        if let old = cache.removeValue(forKey: key) { bytes -= old.cost }
        while !cache.isEmpty && (cache.count >= maxEntries || bytes + cost > maxBytes) {
            guard let victim = cache.min(by: { $0.value.use < $1.value.use }) else { break }
            bytes -= victim.value.cost
            cache.removeValue(forKey: victim.key)
        }
        clock &+= 1
        cache[key] = Cached(file: file, cost: cost, use: clock)
        bytes += cost
    }
}

/// Pending cancellation still releases its permit after reaching the front; no
/// cancelled request starts a network operation, and permits cannot leak.
private actor PreviewRequestLimiter {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(limit: Int) { self.limit = limit }
    func acquire() async {
        if active < limit { active += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { active -= 1 } else { waiters.removeFirst().resume() }
    }
}
