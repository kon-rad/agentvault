import Foundation

/// Packs concurrent sessions onto Z-axis lanes expanding outward from the center axis (z = 0),
/// clustering subagent sessions directly adjacent to their parent session with Z-axis tethers.
public enum LanePacker {
    public struct Config: Sendable {
        public let laneSpacing: Float
        public let subagentSpacing: Float
        public let paddingSeconds: Int64

        public init(laneSpacing: Float = 2.6, subagentSpacing: Float = 1.45, paddingSeconds: Int64 = 10) {
            self.laneSpacing = laneSpacing
            self.subagentSpacing = subagentSpacing
            self.paddingSeconds = paddingSeconds
        }
    }

    /// Assigns non-overlapping Z-positions and returns the laid-out sessions plus parent-child tethers.
    public static func pack(
        _ input: [TimelineSession],
        config: Config = Config()
    ) -> (sessions: [TimelineSession], tethers: [SubagentTether], minZ: Float, maxZ: Float) {
        guard !input.isEmpty else {
            return ([], [], 0, 0)
        }

        let byKey = Dictionary(grouping: input, by: \.key)

        // Separate root segments (no parent in the current window) from subagents whose parent is present.
        var childrenByParent: [String: [TimelineSession]] = [:]
        var roots: [TimelineSession] = []
        for s in input {
            if let p = s.parentKey, byKey[p] != nil {
                childrenByParent[p, default: []].append(s)
            } else {
                roots.append(s)
            }
        }

        roots.sort { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }

        // Each lane stores occupied intervals [(start, end)] so subagents can also reserve adjacent slots safely.
        // We use integer slot indices: 0, +1, -1, +2, -2, ...
        var occupied: [Int: [(Int64, Int64)]] = [:]

        func isFree(slot: Int, start: Int64, end: Int64) -> Bool {
            guard let intervals = occupied[slot] else { return true }
            let pad = config.paddingSeconds
            for (s, e) in intervals {
                if start <= e + pad && end + pad >= s {
                    return false
                }
            }
            return true
        }

        func reserve(slot: Int, start: Int64, end: Int64) {
            occupied[slot, default: []].append((start, end))
        }

        func nextFreeCenterOutwardSlot(start: Int64, end: Int64) -> Int {
            if isFree(slot: 0, start: start, end: end) { return 0 }
            var dist = 1
            while true {
                if isFree(slot: dist, start: start, end: end) { return dist }
                if isFree(slot: -dist, start: start, end: end) { return -dist }
                dist += 1
            }
        }

        func nextFreeAdjacentSlot(near anchor: Int, start: Int64, end: Int64) -> Int {
            // Prefer outward direction from center axis first so clusters fan away from z = 0.
            let outwardSign = anchor >= 0 ? 1 : -1
            var dist = 1
            while true {
                let first = anchor + outwardSign * dist
                if isFree(slot: first, start: start, end: end) { return first }
                let second = anchor - outwardSign * dist
                if isFree(slot: second, start: start, end: end) { return second }
                dist += 1
            }
        }

        var placed: [String: TimelineSession] = [:]
        var tethers: [SubagentTether] = []
        var placedParents = Set<String>()

        func placeSubtree(parent: TimelineSession, parentSlot: Int) {
            guard placedParents.insert(parent.key).inserted else { return }
            guard let kids = childrenByParent[parent.key] else { return }
            let sortedKids = kids.sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
            for var kid in sortedKids {
                let kidSlot = nextFreeAdjacentSlot(near: parentSlot, start: kid.startedAt, end: kid.endedAt)
                reserve(slot: kidSlot, start: kid.startedAt, end: kid.endedAt)
                kid.laneIndex = kidSlot
                kid.zPosition = Float(kidSlot) * config.laneSpacing
                placed[kid.id] = kid

                tethers.append(SubagentTether(
                    parentKey: parent.key,
                    childKey: kid.key,
                    spawnTs: kid.startedAt,
                    parentZ: parent.zPosition,
                    childZ: kid.zPosition,
                    harness: kid.harness
                ))

                placeSubtree(parent: kid, parentSlot: kidSlot)
            }
        }

        for var root in roots {
            let slot = nextFreeCenterOutwardSlot(start: root.startedAt, end: root.endedAt)
            reserve(slot: slot, start: root.startedAt, end: root.endedAt)
            root.laneIndex = slot
            root.zPosition = Float(slot) * config.laneSpacing
            placed[root.id] = root
            placeSubtree(parent: root, parentSlot: slot)
        }

        let result = placed.values.sorted { ($0.laneIndex, $0.startedAt) < ($1.laneIndex, $1.startedAt) }
        let minZ = result.map(\.zPosition).min() ?? 0
        let maxZ = result.map(\.zPosition).max() ?? 0
        return (result, tethers, minZ, maxZ)
    }
}
