import Foundation
import Combine

@MainActor
public final class TranscriptColumnModel: ObservableObject {
    public typealias Loader = @Sendable (String) async throws -> [EventRecord]
    public let sessionKey: String
    @Published public private(set) var events: [EventRecord] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var status = "Loading cached transcript…"
    private var generation = 0

    public init(sessionKey: String) { self.sessionKey = sessionKey }

    public func reload(cache: Loader, remote: Loader?) async {
        generation += 1
        let request = generation
        isLoading = true
        defer { if request == generation { isLoading = false } }
        do {
            let cached = try await cache(sessionKey)
            guard request == generation, !Task.isCancelled else { return }
            events = cached
            status = "Cached transcript"
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            status = "Cached transcript unavailable"
        }
        guard let remote else { return }
        do {
            let full = try await remote(sessionKey)
            guard request == generation, !Task.isCancelled else { return }
            events = full
            status = "Full transcript from Mac"
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            status = "Mac offline. Showing cached transcript."
        }
    }
}
