import Foundation

/// Validate a downloaded database before closing or replacing the usable cache.
public enum VaultReplicaInstaller {
    public static func install(downloadedURL: URL, at destination: URL,
                               replacing current: VaultDatabase,
                               endpoint: VaultRemoteEndpoint,
                               checkpoint: VaultReplicaCheckpoint) throws -> VaultDatabase {
        let candidate = try VaultDatabase(path: downloadedURL.path)
        let sourceCheckpoint = try VaultReplicaCheckpoint.snapshotCursor(in: candidate) ?? checkpoint
        try sourceCheckpoint.save(in: candidate, endpoint: endpoint)
        try candidate.dbPool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        try candidate.dbPool.close()
        // Never unlink WAL/SHM files while their pool still owns them.
        try current.dbPool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        try current.dbPool.close()
        let manager = FileManager.default
        // GRDB can retain sidecars on close. They belong to the previous inode.
        for suffix in ["-wal", "-shm"] {
            let path = destination.path + suffix
            if manager.fileExists(atPath: path) { try manager.removeItem(atPath: path) }
        }
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: downloadedURL)
        } else {
            try manager.moveItem(at: downloadedURL, to: destination)
        }
        return try VaultDatabase(path: destination.path)
    }
}
