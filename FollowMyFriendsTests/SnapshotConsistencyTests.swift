import Foundation
import Testing

/// P1-A item 9: concurrent checkpoint / WAL restart while a read is in progress.
/// A fault-injecting file system changes the DB or WAL between the reader's
/// "before" and "after" observations.
final class FaultyFileSystem: DatabaseFileSystem, @unchecked Sendable {
    private let real = LocalFileSystem()
    private let lock = NSLock()
    private var walReads = 0
    private var sigCalls = 0
    /// Number of WAL reads that return a WAL whose header differs from the prefix read.
    var walRestartsToInject = 0
    /// When true, every DB signature call reports a different mtime (perpetual checkpoint).
    var dbAlwaysChanging = false
    var replacementWAL = Data()
    /// Number of WAL signature calls that report a WAL still being appended to.
    var walSignatureChurn = 0
    private var walSigCalls = 0

    func signature(_ path: String) -> FileSignature? {
        lock.lock(); defer { lock.unlock() }
        guard var s = real.signature(path) else { return nil }
        if dbAlwaysChanging, !path.hasSuffix("-wal") { sigCalls += 1; s.mtimeNsec = sigCalls }
        if path.hasSuffix("-wal"), walSigCalls < walSignatureChurn { walSigCalls += 1; s.size += Int64(walSigCalls) }
        return s
    }
    func read(_ path: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if path.hasSuffix("-wal") {
            walReads += 1
            if walReads <= walRestartsToInject { return replacementWAL }
        }
        return try real.read(path)
    }
    func readPrefix(_ path: String, count: Int) -> Data? { real.readPrefix(path, count: count) }
}

@Suite("P1-A snapshot consistency")
struct SnapshotConsistencyTests {
    private func fixture() throws -> (EncryptedFixtureFiles, Data) {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot())
        // A WAL from a different generation (as if the agent restarted the WAL mid-read).
        try fx.checkpoint()
        try fx.commitVersion(3)
        let other = TestCodec.encryptWAL(try fx.snapshot().wal, mode: .ciphertext)
        return (files, other)
    }

    @Test func walRestartDuringReadIsRetried() async throws {
        let (files, other) = try fixture()
        let fs = FaultyFileSystem()
        fs.replacementWAL = other
        fs.walRestartsToInject = 1
        let reader = DatabaseReader(fileSystem: fs)
        let v = versions(try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath))
        #expect(v == ["srv-0": 2, "srv-1": 2, "srv-2": 2])
        #expect(await reader.lastAttempts == 2)
    }

    @Test func persistentWALChurnFailsExplicitly() async throws {
        let (files, other) = try fixture()
        let fs = FaultyFileSystem()
        fs.replacementWAL = other
        fs.walRestartsToInject = 100
        let reader = DatabaseReader(fileSystem: fs, maxAttempts: 3)
        await #expect(throws: WALReadError.snapshotUnstable(attempts: 3)) {
            try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath)
        }
    }

    @Test func checkpointDuringReadFailsExplicitly() async throws {
        let (files, _) = try fixture()
        let fs = FaultyFileSystem()
        fs.dbAlwaysChanging = true
        let reader = DatabaseReader(fileSystem: fs, maxAttempts: 3)
        await #expect(throws: WALReadError.snapshotUnstable(attempts: 3)) {
            try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath)
        }
    }

    @Test func baselineIsReDecryptedAfterCheckpoint() async throws {
        let fx = try SQLiteFixture()
        let files = try EncryptedFixtureFiles()
        let reader = DatabaseReader()
        try fx.commitVersion(1)
        try files.write(try fx.snapshot())
        _ = try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath)
        try fx.checkpoint("TRUNCATE")
        try fx.commitVersion(2)
        try fx.checkpoint("TRUNCATE")            // all data now only in the (rewritten) DB file
        try files.write(try fx.snapshot())
        let v = versions(try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath))
        #expect(v == ["srv-0": 2, "srv-1": 2, "srv-2": 2])
    }
}

@Suite("P1-A review follow-ups")
struct WALReviewFollowUpTests {
    @Test func walAppendInProgressDuringReadIsRetried() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1); try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot())
        let fs = FaultyFileSystem()
        fs.walSignatureChurn = 2                       // first attempt sees the WAL grow mid-read
        let reader = DatabaseReader(fileSystem: fs)
        let v = versions(try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath))
        #expect(v == ["srv-0": 2, "srv-1": 2, "srv-2": 2])
        #expect(await reader.lastAttempts == 2)
    }

    /// After a rolled-back spill, SQLite rewinds and the next commit overwrites from the
    /// rewind point; leftover frames with the CURRENT salts remain after it and break the
    /// checksum chain. That mismatch is SQLite's normal end-of-log — failing hard on it
    /// would make ordinary snapshots unreadable.
    @Test func commitAfterRolledBackSpillEndsAtChecksumMismatch() async throws {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)")
        try fx.commitVersion(1)
        try fx.exec("PRAGMA cache_size=2"); try fx.exec("PRAGMA cache_spill=1")
        try fx.exec("BEGIN")
        for _ in 0..<200 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }
        try fx.exec("ROLLBACK")
        try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot())
        let reader = DatabaseReader()
        let v = versions(try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath))
        #expect(v == ["srv-0": 2, "srv-1": 2, "srv-2": 2])
        let scan = try #require(await reader.lastScan)
        #expect(scan.stop.hasPrefix("checksum mismatch"), "stop=\(scan.stop)")
        #expect(scan.totalFrames > scan.validFrames)
    }
}
