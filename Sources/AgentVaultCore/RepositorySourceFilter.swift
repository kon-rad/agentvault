#if os(macOS)
import Darwin
import Foundation

/// Case-sensitive repository-relative conventions, applied identically to disk, Git and old indexes.
/// Keep arbitrary vendor trees, project manifests and other hidden configuration in the scene.
enum RepositorySourceFilter {
    private static let outputDirectories: Set<String> = [
        ".build", "DerivedData", "build", "dist", "target", "CMakeFiles",
        "node_modules", ".pnpm-store", ".npm", ".next", ".nuxt", ".svelte-kit",
        ".parcel-cache", ".turbo", ".vite", ".gradle", ".dart_tool",
        ".venv", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        ".tox", ".nox", "site-packages", "Pods", ".terraform",
    ]
    private static let generatedFiles: Set<String> = [
        "Package.resolved", "Podfile.lock", "Cartfile.resolved",
        "package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml",
        "bun.lock", "bun.lockb", "deno.lock", ".pnp.cjs", ".pnp.loader.mjs", ".pnp.data.json",
        "Cargo.lock", "go.sum", "go.work.sum", "Gemfile.lock", "composer.lock",
        "Pipfile.lock", "poetry.lock", "uv.lock", "pdm.lock", "pubspec.lock",
        "packages.lock.json", "project.assets.json", "gradle.lockfile",
        "CMakeCache.txt", ".DS_Store",
    ]
    private static let outputSuffixes = [
        ".pyc", ".pyo", ".o", ".class", ".tsbuildinfo", ".dylib", ".dll", ".so",
        ".swiftmodule", ".swiftdoc", ".swiftsourceinfo",
    ]
    private static let outputBundleSuffixes = [".dSYM", ".xcarchive", ".xcframework", ".dist-info", ".egg-info"]
    private static let largeToolDirectories: [String: Set<String>] = [
        ".yarn": ["cache", "unplugged", "releases", "sdks"],
        ".swiftpm": ["artifacts", "checkouts", "repositories"],
        "Carthage": ["Build", "Checkouts"],
        ".m2": ["repository"],
        "vendor": ["bundle"],
    ]

    static func excludes(name: String, parent: String, kind: RepositoryEntry.Kind) -> Bool {
        if kind != .file && kind != .special {
            if outputDirectories.contains(name) || largeToolDirectories[parent]?.contains(name) == true
                || outputBundleSuffixes.contains(where: name.hasSuffix) { return true }
        }
        if kind != .folder {
            if generatedFiles.contains(name) || outputSuffixes.contains(where: name.hasSuffix) { return true }
            if parent == ".yarn" && (name == "install-state.gz" || name == "build-state.yml") { return true }
        }
        return false
    }

    /// Arbitrarily named Python environments and Go/Composer dependencies have identifying files.
    /// Use directory-relative no-follow operations so a marker lookup cannot enter a linked directory.
    static func generatedDirectory(_ fd: Int32, name: String) -> Bool {
        func regularFile(_ parent: Int32, _ filename: String) -> Bool {
            var info = stat()
            return fstatat(parent, filename, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFREG
        }
        if regularFile(fd, "pyvenv.cfg") { return true }
        guard name == "vendor" else { return false }
        if regularFile(fd, "modules.txt") { return true }
        let composer = openat(fd, "composer", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard composer >= 0 else { return false }
        defer { close(composer) }
        return regularFile(composer, "installed.json") || regularFile(composer, "installed.php")
    }

    private static func generatedRoot(for entry: RepositoryEntry) -> String? {
        guard entry.kind == .file else { return nil }
        let parent = entry.parentPath
        func basename(_ path: String) -> Substring? { path.split(separator: "/").last }
        switch entry.name {
        case "pyvenv.cfg": return parent.isEmpty ? nil : parent
        case "modules.txt": return basename(parent) == "vendor" ? parent : nil
        case "installed.php", "installed.json":
            guard basename(parent) == "composer", let slash = parent.lastIndex(of: "/") else { return nil }
            let ancestor = String(parent[..<slash])
            return basename(ancestor) == "vendor" ? ancestor : nil
        default: return nil
        }
    }

    static func includedEntries(_ entries: [RepositoryEntry]) -> [RepositoryEntry] {
        let generatedRoots = Set(entries.compactMap(generatedRoot))
        return entries.filter { entry in
            var parent = ""
            var path = ""
            let parts = entry.path.split(separator: "/")
            for (offset, part) in parts.enumerated() {
                let name = String(part)
                let kind: RepositoryEntry.Kind = offset == parts.count - 1 ? entry.kind : .folder
                if excludes(name: name, parent: parent, kind: kind) { return false }
                if !generatedRoots.isEmpty {
                    path += path.isEmpty ? name : "/" + name
                    if generatedRoots.contains(path) { return false }
                }
                parent = name
            }
            return true
        }
    }
}
#endif
