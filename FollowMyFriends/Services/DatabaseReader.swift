import Foundation
import SQLite3

struct FriendRecord: Sendable, Equatable {
    var handleIdentifier: String         // phone number or email
    var handleServerIdentifier: String   // server-side UUID (base64)
    var locationBlob: Data?
}

// SQLite deserialize flags. Declared locally with their stable ABI values so the
// build does not depend on the system module overlay exposing the C macros.
private let kDeserializeReadOnly: UInt32 = 4   // SQLITE_DESERIALIZE_READONLY

// MARK: - File-system seam (real FS in the app, fault-injecting fakes in tests)

/// Identity + version of a file, used to detect a checkpoint or replacement between reads.
struct FileSignature: Equatable, Sendable {
    var device: Int64
    var inode: UInt64
    var size: Int64
    var mtimeSec: Int
    var mtimeNsec: Int
    var ctimeSec: Int
    var ctimeNsec: Int
}

protocol DatabaseFileSystem: Sendable {
    func signature(_ path: String) -> FileSignature?
    /// Whole-file read; returns nil if the file does not exist.
    func read(_ path: String) throws -> Data?
    /// Up to `count` leading bytes; nil if the file does not exist.
    func readPrefix(_ path: String, count: Int) -> Data?
}

struct LocalFileSystem: DatabaseFileSystem {
    func signature(_ path: String) -> FileSignature? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileSignature(device: Int64(st.st_dev), inode: UInt64(st.st_ino), size: Int64(st.st_size),
                             mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec,
                             ctimeSec: st.st_ctimespec.tv_sec, ctimeNsec: st.st_ctimespec.tv_nsec)
    }

    func read(_ path: String) throws -> Data? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        do { return try Data(contentsOf: URL(fileURLWithPath: path)) }
        catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return nil }
    }

    func readPrefix(_ path: String, count: Int) -> Data? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        return (try? fh.read(upToCount: count)) ?? Data()
    }
}

/// Decrypts the FindMy LocalStorage.db (+ WAL) and queries it entirely in memory.
///
///   • An `actor`, so concurrent reads are serialised.
///   • Main-DB pages are decrypted once and cached until the DB file's identity or
///     version changes (checkpoint); WAL reads decrypt only the winning frames.
///   • WAL frames are applied only if they belong to the current WAL generation, pass
///     the cumulative checksum, and are covered by a commit (see `WALFrames.scan`).
///   • DB and WAL are re-checked after reading; if either changed mid-read the snapshot
///     is retried, and after `maxAttempts` the read fails explicitly.
///   • The merged image lives only in memory (`sqlite3_deserialize`), SQLite temp
///     storage is forced to memory, and nothing decrypted is ever written to disk.
actor DatabaseReader {

    static let dbPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Group Containers/"
            + "group.com.apple.findmy.findmylocateagent/"
            + "Library/Application Support/LocalStorage.db"
    }()

    static var walPath: String { dbPath + "-wal" }

    private let fs: any DatabaseFileSystem
    private let maxAttempts: Int

    init(fileSystem: any DatabaseFileSystem = LocalFileSystem(), maxAttempts: Int = 4) {
        self.fs = fileSystem
        self.maxAttempts = maxAttempts
    }

    // MARK: - Cached state

    private var cachedKey: Data?
    private var cachedKeyPath: String?

    private var baselinePages: [Data]?
    private var baselineDBPath: String?
    private var baselineSignature: FileSignature?

    /// Checksum mode verified on an earlier read of this process (see WALFrames.scan).
    private(set) var establishedChecksumMode: WALChecksumMode?

    /// Content-free diagnostics of the last successful read.
    private(set) var lastDiagnostics = ""
    private(set) var lastScan: WALScan?
    private(set) var lastAttempts = 0

    // MARK: - Public

    func readFriends(keyPath: String, customDBPath: String = "") throws -> [FriendRecord] {
        let key = try loadKeyCached(keyPath)
        let dbPath = customDBPath.isEmpty ? Self.dbPath : customDBPath
        let walPath = dbPath + "-wal"

        guard fs.signature(dbPath) != nil else {
            throw NSError(domain: "DatabaseReader", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "FindMy database not found at \(dbPath). "
                + "Grant access in System Settings → Privacy & Security → Full Disk Access."])
        }

        for attempt in 1...maxAttempts {
            guard let sigBefore = fs.signature(dbPath) else { continue }
            let walSigBefore = fs.signature(walPath)
            let walHeadBefore = fs.readPrefix(walPath, count: WALFrames.walHeaderSize) ?? Data()

            do {
                try ensureBaseline(key: key, dbPath: dbPath, signature: sigBefore)
            } catch WALReadError.dbFileNotPageAligned where attempt < maxAttempts {
                continue   // DB caught mid-write (checkpoint growing it): retry the snapshot
            }
            let wal = try fs.read(walPath) ?? Data()
            if wal.count > 0, wal.count < WALFrames.walHeaderSize, attempt < maxAttempts { continue } // torn header

            // Snapshot consistency: the DB must not have changed (checkpoint), the WAL
            // header must be the one we started with (no restart), and the WAL itself must
            // be unchanged (identity, size, mtime) — so a frame torn by an append that was in
            // progress during our read is retried, never mistaken for the end of the log.
            // A frame that fails verification in a STABLE snapshot ends the log exactly as
            // in SQLite's own recovery (e.g. leftovers after a rollback rewind); the stop
            // reason is reported in the diagnostics.
            let sigAfter = fs.signature(dbPath)
            guard sigAfter == sigBefore, baselineSignature == sigBefore,
                  fs.signature(walPath) == walSigBefore,
                  Data(wal.prefix(WALFrames.walHeaderSize)) == walHeadBefore else { continue }

            let scan = try WALFrames.scan(wal, expectedPageSize: FindMyDecryptor.pageSize,
                                          establishedMode: establishedChecksumMode) { enc, pgno in
                try FindMyDecryptor.decryptPage(enc, pageNumber: pgno, key: key)
            }
            let overlay = try WALMerger.decryptWinners(scan, wal: wal, key: key)
            guard let baseline = baselinePages else { continue }
            let image = try WALMerger.buildImage(baseline: baseline, overlay: overlay, dbSizePages: scan.dbSizePages,
                                                 minDbSizePages: scan.minDbSizePages)

            let records = try queryInMemory(image)
            if let m = scan.mode, establishedChecksumMode == nil { establishedChecksumMode = m }

            lastScan = scan
            lastAttempts = attempt
            lastDiagnostics = "baseline=\(baseline.count)pg | WAL \(wal.count)B \(scan.summary) | "
                + "image=\(image.count / FindMyDecryptor.pageSize)pg | attempts=\(attempt)"
            NotificationCenter.default.post(name: .init("DatabaseReaderDiagnostics"), object: nil,
                                            userInfo: ["diag": lastDiagnostics])
            return records
        }
        throw WALReadError.snapshotUnstable(attempts: maxAttempts)
    }

    /// Drop caches (key file path or database path changed).
    func invalidate() {
        cachedKey = nil
        cachedKeyPath = nil
        baselinePages = nil
        baselineDBPath = nil
        baselineSignature = nil
        establishedChecksumMode = nil
    }

    // MARK: - Baseline management

    private func loadKeyCached(_ keyPath: String) throws -> Data {
        if let cachedKey, cachedKeyPath == keyPath { return cachedKey }
        let key = try FindMyDecryptor.loadKey(from: keyPath)
        cachedKey = key
        cachedKeyPath = keyPath
        baselinePages = nil          // a new key invalidates pages decrypted with the old one
        establishedChecksumMode = nil
        return key
    }

    private func ensureBaseline(key: Data, dbPath: String, signature: FileSignature) throws {
        if baselinePages != nil, baselineDBPath == dbPath, baselineSignature == signature { return }
        baselinePages = nil
        guard let raw = try fs.read(dbPath) else {
            throw NSError(domain: "DatabaseReader", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "FindMy database disappeared during read"])
        }
        baselinePages = try WALMerger.decryptMainDB(raw, key: key)
        baselineDBPath = dbPath
        baselineSignature = signature
    }

    // MARK: - In-memory query

    private func queryInMemory(_ image: Data) throws -> [FriendRecord] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "SQLite", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cannot open in-memory DB"])
        }
        // sqlite3_deserialize needs a buffer from sqlite3_malloc. READONLY means SQLite
        // never resizes or frees it, so we own it and free it after close.
        let count = image.count
        guard let raw = sqlite3_malloc64(sqlite3_uint64(count)) else {
            sqlite3_close(db)
            throw NSError(domain: "SQLite", code: -2, userInfo: [NSLocalizedDescriptionKey: "sqlite3_malloc64 failed"])
        }
        defer { sqlite3_close(db); sqlite3_free(raw) }
        image.withUnsafeBytes { src in _ = memcpy(raw, src.baseAddress!, count) }

        // Never spill sorts/temp tables of decrypted data to a temp file.
        sqlite3_exec(db, "PRAGMA temp_store = MEMORY", nil, nil, nil)

        let rc = sqlite3_deserialize(db, "main", raw.assumingMemoryBound(to: UInt8.self),
                                     sqlite3_int64(count), sqlite3_int64(count), kDeserializeReadOnly)
        guard rc == SQLITE_OK else {
            throw NSError(domain: "SQLite", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "deserialize rc=\(rc)"])
        }
        try integrityCheck(db)
        return try runFriendQuery(db)
    }

    private func integrityCheck(_ db: OpaquePointer) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check(1)", -1, &stmt, nil) == SQLITE_OK else {
            throw WALReadError.integrityCheckFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let txt = sqlite3_column_text(stmt, 0) else {
            throw WALReadError.integrityCheckFailed(String(cString: sqlite3_errmsg(db)))
        }
        let result = String(cString: txt)
        // quick_check messages describe B-tree structure (page numbers), not row contents.
        guard result == "ok" else { throw WALReadError.integrityCheckFailed(String(result.prefix(120))) }
    }

    private func runFriendQuery(_ db: OpaquePointer) throws -> [FriendRecord] {
        let sql = """
            SELECT
                f.handleIdentifier,
                f.handleServerIdentifier,
                sl.value
            FROM friends f
            LEFT JOIN secureLocations sl
                   ON sl.serverUserID = f.handleServerIdentifier
            ORDER BY f.handleIdentifier
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NSError(domain: "SQLite", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "Prepare failed: \(String(cString: sqlite3_errmsg(db)))"])
        }
        defer { sqlite3_finalize(stmt) }

        var records: [FriendRecord] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw NSError(domain: "SQLite", code: Int(step),
                              userInfo: [NSLocalizedDescriptionKey: "Query step failed: \(String(cString: sqlite3_errmsg(db)))"])
            }
            let handleId = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let serverId = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            var blob: Data?
            if sqlite3_column_type(stmt, 2) != SQLITE_NULL,
               let ptr = sqlite3_column_blob(stmt, 2) {
                let len = Int(sqlite3_column_bytes(stmt, 2))
                if len > 0 { blob = Data(bytes: ptr, count: len) }
            }
            records.append(FriendRecord(handleIdentifier: handleId, handleServerIdentifier: serverId, locationBlob: blob))
        }
        return records
    }
}
