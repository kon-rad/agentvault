import CoreGraphics
import XCTest
@testable import AgentVaultCore
import simd

final class RepositoryTreeLayoutTests: XCTestCase {
    typealias Point = SIMD3<Double>

    private func tree(_ entries: [RepositoryEntry], collapsed: Set<String> = [],
                      yaw: Double = 0.34, pitch: Double = 0.45) -> RepositoryTreeLayout {
        let sorted = entries.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        let folders = Set(sorted.filter { $0.kind == .folder }.map(\.path))
        return RepositoryTreeLayout(children: Dictionary(grouping: sorted, by: \.parentPath),
                                    expanded: folders.subtracting(collapsed), rootWidth: 120,
                                    yaw: yaw, pitch: pitch,
                                    labelWidth: { max(60, 18 + 8 * Double($0.count)) })
    }

    func testFileRowsStartNearTheirOwnFolderAxesBeforeChildBranches() throws {
        let entries: [RepositoryEntry] = [
            .init(path: "readme", kind: .file, lineCount: 8),
            .init(path: "src", kind: .folder),
            .init(path: "src/main", kind: .file, lineCount: 8),
            .init(path: "src/nested", kind: .folder),
            .init(path: "src/nested/file", kind: .file, lineCount: 8)
        ]
        for spacing in [0.5, 1.0, 4.0] {
            let layout = RepositoryTreeLayout(children: Dictionary(grouping: entries, by: \.parentPath),
                                              expanded: ["src", "src/nested"], rootWidth: 120,
                                              yaw: 0.34, pitch: 0.45, spacing: spacing,
                                              labelWidth: { max(60, 18 + 8 * Double($0.count)) })
            for parent in ["", "src", "src/nested"] {
                let rail = try XCTUnwrap(layout.lines.first { $0.fileRailFor == parent })
                let file = try XCTUnwrap(layout.plates.first { $0.entry.kind == .file && $0.entry.parentPath == parent })
                XCTAssertEqual(simd_distance(file.center, rail.start) - RepositoryTreeLayout.pageWidth / 2, RepositoryPageMetrics.axisGap, accuracy: 1e-7)
                let childFolders = layout.plates.filter { $0.entry.kind == .folder && $0.entry.parentPath == parent }
                XCTAssertTrue(childFolders.allSatisfy { $0.center.y > rail.start.y }, "Files should precede child branches")
            }
        }
    }

    func testWideRootTitleDoesNotPushLongFileRowsAway() throws {
        let files = (0..<6).map {
            RepositoryEntry(path: "\($0)-" + String(repeating: "long-name-", count: 18) + ".swift", kind: .file, lineCount: 40)
        }
        for width in [120.0, 500.0] {
            for (yaw, pitch) in [(0.1, 0.28), (0.34, 0.45), (1.3, -0.35)] {
                let layout = RepositoryTreeLayout(children: ["": files], expanded: [], rootWidth: width,
                                                  yaw: yaw, pitch: pitch, labelWidth: { 18 + 8 * Double($0.count) })
                let rail = try XCTUnwrap(layout.lines.first { $0.fileRailFor == "" })
                let first = try XCTUnwrap(layout.plates.first)
                XCTAssertEqual(simd_distance(first.center, rail.start) - RepositoryTreeLayout.pageWidth / 2, RepositoryPageMetrics.axisGap, accuracy: 1e-7)
                let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
                let root = camera.face(center: Point(0, -RepositoryTreeLayout.labelHeight / 2, 0),
                                       right: camera.horizontal, width: width, height: RepositoryTreeLayout.labelHeight)
                for plate in layout.plates {
                    let label = RepositoryProjection.fileLabel(at: plate.center, width: plate.width,
                                                               height: RepositoryTreeLayout.fileLabelHeight,
                                                               rail: plate.direction, yaw: yaw, pitch: pitch).projected(by: camera)
                    XCTAssertFalse(overlaps(root, label), "Root title must remain clear at \(yaw), \(pitch)")
                }
            }
        }
    }

    func testNestedLongFileRowsStayNearTheirParent() throws {
        var entries: [RepositoryEntry] = []
        for folder in ["alpha", "beta", "gamma"] {
            entries.append(.init(path: folder, kind: .folder))
            entries += (0..<6).map { .init(path: folder + "/\($0)-" + String(repeating: "long-name-", count: 8) + ".swift", kind: .file, lineCount: 40) }
        }
        let layout = tree(entries)
        for folder in ["alpha", "beta", "gamma"] {
            let rail = try XCTUnwrap(layout.lines.first { $0.fileRailFor == folder })
            let first = try XCTUnwrap(layout.plates.first { $0.entry.parentPath == folder })
            XCTAssertEqual(simd_distance(first.center, rail.start) - RepositoryTreeLayout.pageWidth / 2, RepositoryPageMetrics.axisGap, accuracy: 1e-7)
        }
    }

    func testManyFolderRowsRemainAttachedToTheirAxes() throws {
        var entries: [RepositoryEntry] = []
        for i in 0..<24 {
            let folder = "folder-\(i)"
            entries.append(.init(path: folder, kind: .folder))
            entries += (0..<20).map { .init(path: "\(folder)/File\($0).swift", kind: .file, lineCount: 60) }
        }
        let layout = tree(entries)
        for i in 0..<24 {
            let folder = "folder-\(i)"
            let rail = try XCTUnwrap(layout.lines.first { $0.fileRailFor == folder })
            let first = try XCTUnwrap(layout.plates.first { $0.entry.parentPath == folder })
            XCTAssertEqual(simd_distance(first.center, rail.start) - RepositoryTreeLayout.pageWidth / 2, RepositoryPageMetrics.axisGap, accuracy: 1e-7)
        }
    }

    func testSharedSurfaceBuilderKeepsFileNameAndPageAttachedToTheSameRailTick() throws {
        let result = tree([.init(path: "Sources", kind: .folder),
                           .init(path: "Sources/Main.swift", kind: .file, lineCount: 60),
                           .init(path: "image.png", kind: .file)])
        let surfaces = result.surfaces(rootName: "Demo", rootWidth: 120, collapsed: [], yaw: 0.34, pitch: 0.45)
        XCTAssertEqual(surfaces.first?.kind, .root)
        XCTAssertEqual(surfaces.first?.title, "Demo")
        XCTAssertEqual(surfaces.first { $0.kind == .folderName }?.title, "▾ Sources")
        let folder = try XCTUnwrap(surfaces.first { $0.kind == .folderName }?.geometry)
        let rail = try XCTUnwrap(result.lines.first { $0.fileRailFor == "Sources" })
        XCTAssertEqual(simd_distance(folder.center, rail.start) - folder.width / 2, RepositoryPageMetrics.axisGap, accuracy: 1e-7)
        XCTAssertEqual(surfaces.first { $0.kind == .unavailable }?.path, "image.png")
        let name = try XCTUnwrap(surfaces.first { $0.kind == .fileName && $0.title == "Main.swift" }?.geometry)
        let page = try XCTUnwrap(surfaces.first { $0.kind == .page && $0.path == "Sources/Main.swift" }?.geometry)
        let tick = try XCTUnwrap(result.plates.first { $0.entry.path == "Sources/Main.swift" }?.center)
        XCTAssertLessThan(simd_distance(name.center - name.right * (name.width / 2) + name.down * (name.height / 2), tick), 1e-8)
        XCTAssertLessThan(simd_distance(page.center - page.down * (page.height / 2), tick), 1e-8)
        XCTAssertEqual(page.height / page.width, 11 / 8.5, accuracy: 1e-8)
    }

    private func onSegment(_ point: Point, _ line: RepositoryTreeLayout.Segment) -> Bool {
        let direction = line.end - line.start
        let length = simd_length(direction)
        guard length > 0 else { return false }
        let along = simd_dot(point - line.start, direction) / length
        return along >= -1e-7 && along <= length + 1e-7 &&
            simd_distance(point, line.start + direction * (along / length)) < 1e-6
    }

    func testOneContinuousFileRailInEveryPopulatedDirectory() throws {
        let entries: [RepositoryEntry] = [
            .init(path: ".hidden", kind: .file, lineCount: 0), .init(path: "README.md", kind: .file, lineCount: 60),
            .init(path: "link", kind: .symlink), .init(path: "Sources", kind: .folder),
            .init(path: "Sources/UI", kind: .folder), .init(path: "Sources/empty", kind: .folder),
            .init(path: "Sources/App.swift", kind: .file, lineCount: 120),
            .init(path: "Sources/Model.swift", kind: .file, lineCount: 4000),
            .init(path: "Sources/UI/Views", kind: .folder),
            .init(path: "Sources/UI/Views/First.swift", kind: .file, lineCount: 8),
            .init(path: "Sources/UI/Views/Last.swift", kind: .file, lineCount: 20)
        ]
        let result = tree(entries)
        let camera = RepositoryProjection(yaw: 0.34, pitch: 0.45)
        let plates = Dictionary(uniqueKeysWithValues: result.plates.map { ($0.entry.path, $0) })
        XCTAssertEqual(plates.count, entries.count)
        let branches = result.lines.filter { abs($0.start.y - $0.end.y) < 1e-9 }
        let verticals = result.lines.filter { $0.start.x == $0.end.x && $0.start.z == $0.end.z }
        var axes = ["": Point.zero]
        let folders = entries.filter { $0.kind == .folder }
        for folder in folders {
            let plate = try XCTUnwrap(plates[folder.path])
            let branch = try XCTUnwrap(branches.first { onSegment(plate.center, $0) })
            let trunk = try XCTUnwrap(verticals.first { onSegment(branch.end, $0) })
            XCTAssertEqual((trunk.start.y + trunk.end.y) / 2, branch.end.y, accuracy: 1e-7)
            axes[folder.path] = branch.end
        }
        let directFiles = Dictionary(grouping: entries.filter { $0.kind != .folder }, by: \.parentPath)
        XCTAssertEqual(branches.count, folders.count + directFiles.count)
        for (parent, files) in directFiles {
            let anchors = try files.sorted(by: RepositoryTreeLayout.fileOrder)
                .map { try XCTUnwrap(plates[$0.path]).center }
            let axis = try XCTUnwrap(axes[parent])
            let rails = branches.filter { branch in
                abs(axis.x - branch.start.x) < 1e-7 && abs(axis.z - branch.start.z) < 1e-7 &&
                    anchors.allSatisfy { onSegment($0, branch) }
            }
            XCTAssertEqual(rails.count, 1, "Expected one direct file rail for \(parent)")
            XCTAssertEqual(try XCTUnwrap(rails.first).fileRailFor, parent)
            for (left, right) in zip(anchors, anchors.dropFirst()) {
                XCTAssertEqual(left.y, right.y, accuracy: 1e-7)
                XCTAssertEqual(camera.position(left).y, camera.position(right).y, accuracy: 1e-7)
                XCTAssertLessThan(camera.position(left).x, camera.position(right).x)
            }
        }
        let reference = try XCTUnwrap(plates["README.md"]).pageHeight
        XCTAssertEqual(reference / RepositoryTreeLayout.pageWidth, 11 / 8.5, accuracy: 1e-7)
        XCTAssertEqual(plates["Sources/App.swift"]?.pageHeight, reference * 2)
        XCTAssertLessThan(try XCTUnwrap(plates["Sources/Model.swift"]).pageHeight, reference * 4)
        let collapsed = tree(entries, collapsed: ["Sources"])
        XCTAssertFalse(collapsed.plates.contains { $0.entry.path.hasPrefix("Sources/") })
        XCTAssertTrue(collapsed.plates.contains { $0.entry.path == "Sources" })
        XCTAssertTrue(tree([]).plates.isEmpty)
    }

    func testFilesFormOneAlphabeticalRowWithEvenSpacing() throws {
        let names = ["zeta.swift", "Beta.swift", "alpha.swift", ".hidden", "Gamma.md", "delta.txt"]
        var entries = names.map { RepositoryEntry(path: "src/" + $0, kind: .file, lineCount: 40) }
        entries.append(RepositoryEntry(path: "src", kind: .folder))
        entries += ["a", "b", "c"].map { RepositoryEntry(path: "src/" + $0, kind: .folder) }
        entries += (0..<8).map { RepositoryEntry(path: "src/a/f\($0).swift", kind: .file, lineCount: 10) }
        let result = tree(entries)
        let right = RepositoryProjection(yaw: 0.34, pitch: 0.45).horizontal
        let row = result.plates.filter { $0.entry.parentPath == "src" && $0.entry.kind != .folder }
            .sorted { simd_dot($0.center, right) < simd_dot($1.center, right) }
        XCTAssertEqual(row.map(\.entry.name), [".hidden", "alpha.swift", "Beta.swift", "delta.txt", "Gamma.md", "zeta.swift"])
        let xs = row.map { simd_dot($0.center, right) }
        let gaps = zip(xs, xs.dropFirst()).map { $1 - $0 }
        XCTAssertEqual(gaps.max()! - gaps.min()!, 0, accuracy: 1e-6, "No gap or break inside the row")
    }

    func testSpacingSpreadsSiblingFoldersApart() throws {
        let entries = ["a", "b", "c"].map { RepositoryEntry(path: $0, kind: .folder) }
            + ["a", "b", "c"].map { RepositoryEntry(path: $0 + "/x.swift", kind: .file, lineCount: 5) }
        func build(_ spacing: Double) -> RepositoryTreeLayout {
            RepositoryTreeLayout(children: Dictionary(grouping: entries, by: \.parentPath), expanded: ["a", "b", "c"],
                                 rootWidth: 100, spacing: spacing, labelWidth: { _ in 80 })
        }
        func gap(_ layout: RepositoryTreeLayout) -> Double {
            let ys = layout.plates.filter { $0.entry.kind == .folder }.map(\.center.y).sorted()
            return ys[1] - ys[0]
        }
        XCTAssertEqual(gap(build(2)), 2 * gap(build(1)), accuracy: 1e-6)
        XCTAssertGreaterThan(build(3).plates.map { simd_length($0.center) }.max()!, build(1).plates.map { simd_length($0.center) }.max()!)
    }

    func testLongFilenamesStayCompactAlongOneRail() throws {
        let entries = (0..<20).map { index in
            RepositoryEntry(path: String(format: "%02d-", index) + String(repeating: "long-name-", count: 21) + ".swift",
                            kind: .file, lineCount: 120)
        }
        let result = tree(entries)
        let rail = try XCTUnwrap(result.lines.first { $0.fileRailFor == "" })
        let first = try XCTUnwrap(result.plates.first)
        XCTAssertEqual(simd_distance(first.center, rail.start) - RepositoryTreeLayout.pageWidth / 2, RepositoryPageMetrics.axisGap, accuracy: 1e-7)
        let right = RepositoryProjection(yaw: 0.34, pitch: 0.45).horizontal
        let xs = result.plates.map { simd_dot($0.center, right) }.sorted()
        XCTAssertEqual(xs.count, entries.count)
        let span = try XCTUnwrap(xs.last) - XCTUnwrap(xs.first)
        XCTAssertEqual(span, RepositoryTreeLayout.pageWidth * Double(xs.count - 1), accuracy: 1e-7)
        XCTAssertLessThan(span, 160 * Double(xs.count), "Parallel diagonal labels can sit side by side.")
    }

    /// Use the separating axes of both quads. Long parallel tick labels can share a
    /// bounding box corner with a neighbor while their painted faces stay disjoint.
    private func overlaps(_ a: RepositoryProjectedFace, _ b: RepositoryProjectedFace) -> Bool {
        guard a.bounds.intersects(b.bounds) else { return false }
        func corners(_ face: RepositoryProjectedFace) -> [CGPoint] {
            let r = face.rect
            return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
                .map { $0.applying(face.transform) }
        }
        let lhs = corners(a), rhs = corners(b)
        for vertices in [lhs, rhs] {
            for i in 0..<2 {
                let dx = vertices[i + 1].x - vertices[i].x
                let dy = vertices[i + 1].y - vertices[i].y
                let x = lhs.map { -dy * $0.x + dx * $0.y }
                let y = rhs.map { -dy * $0.x + dx * $0.y }
                if x.max()! <= y.min()! + 1e-7 || y.max()! <= x.min()! + 1e-7 { return false }
            }
        }
        return true
    }

    func testAngledNamesAndHangingPagesClearAcrossNestedRails() {
        var entries: [RepositoryEntry] = []
        for i in 0..<14 {
            let folder = "package-\(i)"
            let nested = folder + "/Sources"
            entries.append(.init(path: folder, kind: .folder))
            entries.append(.init(path: nested, kind: .folder))
            entries.append(.init(path: folder + "/manifest.txt", kind: .file, lineCount: 80))
            for j in 0..<8 {
                let name = j.isMultiple(of: 3) ? String(repeating: "long-name-", count: 15) : "UI"
                entries.append(.init(path: nested + "/\(name)\(j).swift", kind: .file, lineCount: 80 + 140 * j))
            }
        }
        for (yaw, pitch) in [(0.1, 0.28), (Double.pi / 2, 0), (1.3, -0.35)] {
            let camera = RepositoryProjection(yaw: yaw, pitch: pitch)
            let result = tree(entries, yaw: yaw, pitch: pitch)
            XCTAssertEqual(result.plates.count, entries.count)
            let h = RepositoryTreeLayout.labelHeight
            var faces = [camera.face(center: Point(0,-h/2,0), right: camera.horizontal, width: 120, height: h)]
            var names = ["root"]
            for plate in result.plates {
                if plate.entry.kind == .folder {
                    let right = RepositoryProjection.readableRight(radial: plate.direction, yaw: yaw)
                    faces.append(camera.face(center: plate.center, right: right, width: plate.width, height: h))
                    names.append("folder " + plate.entry.path)
                } else {
                    let label = RepositoryProjection.fileLabel(at: plate.center, width: plate.width, height: RepositoryTreeLayout.fileLabelHeight,
                                                               rail: plate.direction, yaw: yaw, pitch: pitch)
                        .projected(by: camera)
                    let lineAngle = atan2(label.transform.b, label.transform.a)
                    XCTAssertEqual(lineAngle, -.pi / 4, accuracy: 1e-7)
                    faces.append(label)
                    names.append("name " + plate.entry.path)
                    let ph = max(1.2, plate.pageHeight)
                    faces.append(camera.face(center: plate.center + Point(0, ph/2, 0), right: plate.direction,
                                             width: RepositoryTreeLayout.pageWidth, height: ph))
                    names.append("page " + plate.entry.path)
                }
            }
            for i in faces.indices {
                if let j = (0..<i).first(where: { overlaps(faces[i], faces[$0]) }) {
                    XCTFail("Overlap at yaw \(yaw), pitch \(pitch): \(names[i]) with \(names[j])")
                    return
                }
            }
        }
    }
}
