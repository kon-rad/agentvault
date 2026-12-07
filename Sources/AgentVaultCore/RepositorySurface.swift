import Foundation
import simd
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Physical repository surfaces in the same Y-down coordinate system as the layout.
/// Both renderers consume the name and page bases directly, including their fixed tilt.
public struct RepositorySurface: Sendable {
    public enum Kind: Sendable { case root, fileName, folderName, page, unavailable }
    public let path: String?
    public let title: String?
    public let kind: Kind
    public let geometry: RepositoryWorldFace
}

extension RepositoryTreeLayout {
    /// Measure the native 12-point monospaced face used for the plate text, including Unicode fallback.
    public static func labelWidth(_ name: String) -> Double {
        #if os(macOS)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        #else
        let font = UIFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        #endif
        return max(54, (name as NSString).size(withAttributes: [.font: font]).width + 16)
    }

    public func surfaces(rootName: String, rootWidth: Double, collapsed: Set<String>,
                         yaw: Double, pitch: Double) -> [RepositorySurface] {
        let height = RepositoryTreeLayout.labelHeight
        let rootRight = SIMD3(cos(yaw), 0, -sin(yaw))
        let rootFace = RepositoryWorldFace(center: SIMD3(0, -height / 2, 0), right: rootRight,
                                           width: rootWidth, height: height)
        var surfaces = [RepositorySurface(path: nil, title: rootName, kind: .root, geometry: rootFace)]
        surfaces.reserveCapacity(plates.count * 2 + 1)
        let rails = Dictionary(uniqueKeysWithValues: lines.compactMap { line in line.fileRailFor.map { ($0, line) } })
        if let rail = rails[""] {
            let center = rail.start - rootRight * (rootWidth / 2 + RepositoryPageMetrics.axisGap)
            surfaces.append(RepositorySurface(path: nil, title: rootName, kind: .root, geometry: RepositoryWorldFace(center: center, right: rootRight, width: rootWidth, height: height)))
        }
        for plate in plates {
            let entry = plate.entry
            if entry.kind == .folder {
                let rail = rails[entry.path]
                let right = rail == nil ? RepositoryProjection.readableRight(radial: plate.direction, yaw: yaw) : rootRight
                let title = (collapsed.contains(entry.path) ? "▸ " : "▾ ") + entry.name
                let center = rail.map { $0.start - right * (plate.width / 2 + RepositoryPageMetrics.axisGap) } ?? plate.center
                let face = RepositoryWorldFace(center: center, right: right, width: plate.width, height: height)
                surfaces.append(RepositorySurface(path: entry.path, title: title, kind: .folderName, geometry: face))
            } else {
                let label = RepositoryProjection.fileLabel(at: plate.center, width: plate.width, height: RepositoryTreeLayout.fileLabelHeight,
                                                          rail: plate.direction, yaw: yaw, pitch: pitch)
                surfaces.append(RepositorySurface(path: entry.path, title: entry.name, kind: .fileName, geometry: label))
                let paperHeight = max(1.2, plate.pageHeight)
                let page = RepositoryWorldFace(center: plate.center + SIMD3(0, paperHeight / 2, 0),
                                               right: plate.direction, width: RepositoryTreeLayout.pageWidth, height: paperHeight)
                let kind: RepositorySurface.Kind = entry.lineCount == nil ? .unavailable : .page
                surfaces.append(RepositorySurface(path: entry.path, title: nil, kind: kind, geometry: page))
            }
        }
        return surfaces
    }
}
