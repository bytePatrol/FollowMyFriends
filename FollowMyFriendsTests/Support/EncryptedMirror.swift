import Foundation

/// Mirrors a live plaintext SQLite fixture into Find My-format encrypted files the way
/// SQLite itself updates them: IN PLACE (same inode), writing only the chunks that
/// changed, truncating when the file shrinks (TRUNCATE checkpoint). The production
/// watcher and reader therefore see realistic in-place writes, appends, checkpoints
/// (DB pages rewritten), WAL restarts (header + frames overwritten from the start)
/// and truncation — never whole-file replacement.
final class EncryptedMirror: @unchecked Sendable {
    let files: EncryptedFixtureFiles
    private var lastDB = Data()
    private var lastWAL = Data()
    private(set) var writes = 0

    init(_ files: EncryptedFixtureFiles) { self.files = files }

    func sync(_ snap: (db: Data, wal: Data)) throws {
        let db = TestCodec.encryptDB(snap.db)
        let wal = TestCodec.encryptWAL(snap.wal, mode: .ciphertext)
        try apply(db, previous: &lastDB, path: files.dbPath, chunk: 4096)
        try apply(wal, previous: &lastWAL, path: files.walPath, chunk: 4120)
    }

    private func apply(_ new: Data, previous: inout Data, path: String, chunk: Int) throws {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let fh = FileHandle(forUpdatingAtPath: path) else { throw FixtureError.sqlite("open \(path)") }
        defer { try? fh.close() }
        // header-sized first chunk for the WAL (32 B), then frame-sized chunks
        var off = 0
        var bounds: [(Int, Int)] = []
        if chunk == 4120 { bounds.append((0, min(32, new.count))); off = 32 }
        while off < new.count { bounds.append((off, min(off + chunk, new.count))); off += chunk }
        for (a, b) in bounds where a < b {
            let changed = previous.count < b || previous[a..<b] != new[a..<b]
            if changed {
                try fh.seek(toOffset: UInt64(a))
                fh.write(new[a..<b])
                writes += 1
            }
        }
        if new.count < previous.count { try fh.truncate(atOffset: UInt64(new.count)) }
        try fh.synchronize()
        previous = new
    }
}
