#if os(macOS)
import AgentVaultCore
import XCTest

/// The same mixed repository is used by the filesystem, committed Git tree and old-cache checks.
enum RepositoryFilterFixture {
    static let excluded = [
        ".build/debug/app", "client/node_modules/package/index.js", "client/build/compiled.js",
        "target/release/app", "dist/bundle.js", "Pods/Lib/lib.swift", "DerivedData/proj/binary",
        ".yarn/cache/foo.zip", ".yarn/releases/yarn.cjs", ".yarn/sdks/ts/cli", ".yarn/install-state.gz", ".yarn/build-state.yml",
        ".swiftpm/checkouts/lib/module.swift", "ruby/vendor/bundle/lib.rb", ".venv/bin/python",
        "custom/env/pyvenv.cfg", "custom/env/lib/dependency.py",
        "go/vendor/modules.txt", "go/vendor/domain.org/lib/main.go",
        "php/vendor/composer/installed.json", "php/vendor/lib/Source.php",
        "legacy/vendor/composer/installed.php", "legacy/vendor/dep/code.php",
        "App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        "frontend/package-lock.json", "frontend/yarn.lock", "frontend/pnpm-lock.yaml",
        "Podfile.lock", "go/go.sum", "deps/Cargo.lock", "src/compiled.o", "src/compiled.pyc",
        "artifacts/Archive.xcarchive/Info.plist", "artifacts/Lib.swiftmodule",
    ]
    static let included = [
        ".github/workflows/build.yml", ".swiftpm/configuration/mirrors.json",
        ".yarn/patches/fix.patch", ".yarn/plugins/authored.cjs", ".yarnrc.yml",
        "Package.swift", "package.json", "Cargo.toml", "go/go.mod", "php/composer.json", "Podfile",
        "pnpm-workspace.yaml", "src/build.swift", "src/builder/main.swift", "src/Build/compiler.swift",
        "models/scene.obj", "assets/animation.lock", ".yarn/preferences.yml", ".yarn/custom.gz", "handmade/vendor/lib/source.c",
        "handmade/modules.txt", "handmade/installed.json", "commands/build", "ui/src/targeting/b.js",
    ]

    static func write(to root: URL) throws {
        for path in excluded + included {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture\n".utf8).write(to: file)
        }
    }

    static func assertVisible(_ entries: [RepositoryEntry], file: StaticString = #filePath, line: UInt = #line) {
        let seen = Set(entries.map(\.path))
        for path in included { XCTAssertTrue(seen.contains(path), path, file: file, line: line) }
        for path in excluded { XCTAssertFalse(seen.contains(path), path, file: file, line: line) }
        for directory in ["client/node_modules", ".build", ".yarn/releases", "php/vendor", "go/vendor",
                          "custom/env", ".venv", "ruby/vendor/bundle", "src/compiled.o"] {
            XCTAssertFalse(seen.contains(directory), directory, file: file, line: line)
        }
    }
}

final class RepositorySourceFilterTests: XCTestCase {
    private let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: temporary)
    }

    func testFolderScanSkipsOutputsAndKeepsManifestsAndAuthoredVendor() throws {
        try RepositoryFilterFixture.write(to: temporary)
        let source = RepositorySource(name: "Local", kind: .local, location: temporary.path)
        let snapshot = try RepositoryIndex.scanLocal(source)
        RepositoryFilterFixture.assertVisible(snapshot.entries)
    }

    func testExistingSnapshotFiltersWithoutSourceOrRefreshAndRetainsCaptureMetadata() throws {
        let entries = (RepositoryFilterFixture.included + RepositoryFilterFixture.excluded)
            .map { RepositoryEntry(path: $0, kind: .file, lineCount: 2) }
            + ["php/vendor", "go/vendor", "custom/env", ".build", ".venv", "client/node_modules"]
            .map { RepositoryEntry(path: $0, kind: .folder) }
        let old = RepositorySnapshot(sourceID: UUID(), revision: "captured-commit",
                                     indexedAt: Date(timeIntervalSince1970: 42), entries: entries)
        let file = temporary.appendingPathComponent("index-v1-" + old.sourceID.uuidString + ".json")
        try JSONEncoder().encode(old).write(to: file)
        let store = RepositoryIndexStore(directory: temporary)
        let snapshot = try XCTUnwrap(store.loadSnapshot(for: old.sourceID))
        XCTAssertEqual(snapshot.sourceID, old.sourceID)
        XCTAssertEqual(snapshot.revision, old.revision)
        XCTAssertEqual(snapshot.indexedAt, old.indexedAt)
        RepositoryFilterFixture.assertVisible(snapshot.entries)
    }
}
#endif
