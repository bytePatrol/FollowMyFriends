import Foundation
import SQLite3

/// A real SQLite WAL-mode database built with the system SQLite, laid out like
/// Find My's LocalStorage.db (4096-byte pages, 12 reserved bytes per page, the same
/// `friends` / `secureLocations` tables, binary-plist location blobs).
///
/// ALL DATA IS SYNTHETIC: fake identifiers and made-up coordinates. Snapshots are
/// taken while the connection is open, exactly as the app sees the files on disk.
final class SQLiteFixture: @unchecked Sendable {
    static let reserveBytesOp: Int32 = 38          // SQLITE_FCNTL_RESERVE_BYTES
    let dir: URL
    let path: String
    private(set) var db: OpaquePointer!

    init(friends: [String] = ["friend-a@example.invalid", "+15550000001", "+15550000002"],
         pageSize: Int = 4096) throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fmf-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("source.db").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw FixtureError.sqlite("open") }
        var reserve: Int32 = 12
        guard sqlite3_file_control(db, "main", Self.reserveBytesOp, &reserve) == SQLITE_OK else {
            throw FixtureError.sqlite("reserve bytes")
        }
        try exec("PRAGMA page_size=\(pageSize)")
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA wal_autocheckpoint=0")
        try exec("PRAGMA synchronous=FULL")
        try exec("CREATE TABLE friends(handleIdentifier TEXT, handleServerIdentifier TEXT)")
        try exec("CREATE TABLE secureLocations(serverUserID TEXT PRIMARY KEY, value BLOB)")
        try exec("BEGIN")
        for (i, f) in friends.enumerated() {
            try exec("INSERT INTO friends VALUES('\(f)', 'srv-\(i)')")
        }
        try exec("COMMIT")
    }

    deinit {
        sqlite3_close_v2(db)
        try? FileManager.default.removeItem(at: dir)
    }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw FixtureError.sqlite("\(sql.prefix(60)): \(msg)")
        }
    }

    /// Upsert a synthetic location for friend `index` with a distinctive fix time.
    func setLocation(friend index: Int, version: Int, padding: Int = 0) throws {
        let blob = Self.locationBlob(version: version, padding: padding)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO secureLocations VALUES(?, ?)", -1, &stmt, nil) == SQLITE_OK
        else { throw FixtureError.sqlite("prepare") }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, "srv-\(index)", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        _ = blob.withUnsafeBytes { p in
            sqlite3_bind_blob(stmt, 2, p.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw FixtureError.sqlite("step") }
    }

    /// One committed transaction updating every friend to `version`.
    func commitVersion(_ version: Int, friends: Int = 3, padding: Int = 0) throws {
        try exec("BEGIN")
        for i in 0..<friends { try setLocation(friend: i, version: version, padding: padding) }
        try exec("COMMIT")
    }

    func checkpoint(_ mode: String = "PASSIVE") throws { try exec("PRAGMA wal_checkpoint(\(mode))") }

    /// Plaintext DB + WAL bytes as currently on disk.
    func snapshot() throws -> (db: Data, wal: Data) {
        let db = try Data(contentsOf: URL(fileURLWithPath: path))
        let walURL = URL(fileURLWithPath: path + "-wal")
        let wal = FileManager.default.fileExists(atPath: walURL.path) ? try Data(contentsOf: walURL) : Data()
        return (db, wal)
    }

    /// Synthetic location: fix timestamp encodes `version` (2026-01-01 + version minutes).
    static func locationBlob(version: Int, padding: Int = 0) -> Data {
        var dict: [String: Any] = [
            "latitude": 10.0 + Double(version) * 0.001,     // made-up coordinates
            "longitude": 20.0 + Double(version) * 0.001,
            "horizontalAccuracy": 5.0,
            "timestamp": fixTime(version),
            "motionActivityState": 0,
            "locationLabel": "",
        ]
        if padding > 0 { dict["pad"] = Data(repeating: UInt8(version & 0xFF), count: padding) }
        return try! PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    }

    static func fixTime(_ version: Int) -> Date {
        Date(timeIntervalSince1970: 1_767_225_600 + Double(version) * 60)
    }
}

enum FixtureError: Error { case sqlite(String) }
