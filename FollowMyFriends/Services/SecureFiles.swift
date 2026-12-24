import Foundation

/// Owner-only storage for the app's own sensitive files (settings: MQTT host, tracked
/// people's identifiers; logs: names and fix ages). Directories 0700, files 0600.
/// Never used for decrypted location data — that only ever exists in memory.
enum SecureFiles {
    static func ensurePrivateDirectory(_ url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        }
        chmod(url.path, 0o700)
    }

    /// Atomic write, then restrict to 0600 (the containing directory is already 0700).
    static func writePrivate(_ data: Data, to url: URL) throws {
        ensurePrivateDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        guard chmod(url.path, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }

    /// Append a line to a private log file, creating it 0600 if needed.
    static func appendPrivate(_ data: Data, to url: URL, rotateAt: Int64? = nil) {
        ensurePrivateDirectory(url.deletingLastPathComponent())
        var data = data
        if let limit = rotateAt {
            if Int64(data.count) > limit / 4 { data = data.prefix(Int(limit / 4)) }   // single oversized record
            guard LogRotation.rotateIfNeeded(url, maxBytes: limit, incoming: data.count) else { return }
        }
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        fchmod(fd, 0o600)
        data.withUnsafeBytes { p in _ = write(fd, p.baseAddress, p.count) }
    }

    static func permissions(_ path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) ?? nil
    }
}

/// Assesses where the Find My key file lives. Advisory only: the app never moves,
/// copies, rewrites or deletes the owner's key.
enum KeyFileSafety {
    static func warnings(for keyPath: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
        guard !keyPath.isEmpty else { return [] }
        var out: [String] = []
        let resolved = (keyPath as NSString).standardizingPath
        for folder in ["Desktop", "Documents", "Downloads"] {
            let prefix = (home as NSString).appendingPathComponent(folder) + "/"
            if resolved.hasPrefix(prefix) {
                out.append("Key file is inside ~/\(folder), which may be synced to iCloud Drive or shared. "
                           + "Consider moving it to ~/Library/Application Support/FollowMyFriendsOpt/ (chmod 600).")
            }
        }
        if let perms = SecureFiles.permissions(resolved), perms & 0o077 != 0 {
            out.append(String(format: "Key file permissions are %o; other users on this Mac may read it. Consider chmod 600.", perms))
        }
        return out
    }
}
