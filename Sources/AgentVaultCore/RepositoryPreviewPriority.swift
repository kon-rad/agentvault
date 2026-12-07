import Foundation
import simd

/// Orders the bounded palace page by actual panel-center distance in layout units.
/// The optional selection is kept first, even when it is outside the nearest group.
public enum RepositoryPreviewPriority {
    public static func paths(panels: [RepositoryPalaceLayout.Panel], viewer: SIMD3<Double>,
                             selected: String? = nil, limit: Int = 16) -> [String] {
        guard limit > 0 else { return [] }
        return panels.sorted { a, b in
            let aSelected = a.entry.path == selected
            let bSelected = b.entry.path == selected
            if aSelected != bSelected { return aSelected }
            let aDistance = simd_length_squared(a.center - viewer)
            let bDistance = simd_length_squared(b.center - viewer)
            if aDistance != bDistance { return aDistance < bDistance }
            return a.entry.path.utf8.lexicographicallyPrecedes(b.entry.path.utf8)
        }.prefix(limit).map(\.entry.path)
    }
}
