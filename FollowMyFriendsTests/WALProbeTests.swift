import Foundation
import Testing

/// The read-only real-WAL probe, exercised on synthetic fixtures for every state the
/// live WAL might be in. Output must contain only counts and reasons.
@Suite("Real-WAL probe (synthetic rehearsal)")
struct WALProbeTests {
    private func field(_ r: WALProbe.Report, _ k: String) -> String? {
        r.lines.first { $0.hasPrefix(k + ": ") }.map { String($0.dropFirst(k.count + 2)) }
    }
    private func assertNoSensitiveOutput(_ r: WALProbe.Report) {
        let all = r.lines.joined(separator: "\n")
        for s in ["example.invalid", "+1555", "srv-", "10.0", "20.0", "latitude", TestCodec.key.base64EncodedString()] {
            #expect(!all.contains(s), "probe output must not contain \(s)")
        }
        #expect(r.lines.allSatisfy { $0.contains(": ") }, "key: value lines only")
    }

    @Test func verifiedCiphertextNeedsNoKey() throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1); try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot(), mode: .ciphertext)
        let r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath)
        print("REHEARSAL\n" + r.lines.joined(separator: "\n"))
        #expect(r.verdict == .verifiedCiphertext)
        #expect(field(r, "key_file_read") == "no")
        #expect(field(r, "frames_valid") == field(r, "frames_committed"))
        #expect(field(r, "committed_image_complete") == "yes")
        assertNoSensitiveOutput(r)
    }

    @Test func verifiedPlaintextUsesKeyInMemoryOnly() throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot(), mode: .plaintext)
        let r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(r.verdict == .verifiedPlaintext)
        #expect(field(r, "key_file_read")?.hasPrefix("yes") == true)
        #expect(field(r, "key_matches_db_page1") == "yes")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: files.dir.path)) == ["LocalStorage.db", "LocalStorage.db-wal", "test.key"])
        assertNoSensitiveOutput(r)
    }

    @Test func neitherModeIsReportedNotAccepted() throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot(), mode: .neither)
        let r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(r.verdict == .neither)
        #expect(field(r, "reader_error")?.contains("refusing to apply unverified frames") == true)
        #expect(field(r, "frames_committed") == nil, "no frame statistics are reported as if trusted")
        assertNoSensitiveOutput(r)
    }

    @Test func absentAndEmptyWALAreInconclusive() throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1); try fx.checkpoint("TRUNCATE")
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot())
        var r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(r.verdict == .inconclusive); #expect(field(r, "wal_state")?.hasPrefix("EMPTY") == true)
        try files.write(db: TestCodec.encryptDB(try fx.snapshot().db), wal: nil)
        r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(r.verdict == .inconclusive); #expect(field(r, "wal_state")?.hasPrefix("ABSENT") == true)
    }

    @Test func framesWithoutAnyCommitAreReportedAsUncommitted() throws {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)"); try fx.commitVersion(1); try fx.checkpoint()
        try fx.exec("PRAGMA cache_size=2"); try fx.exec("PRAGMA cache_spill=1"); try fx.exec("BEGIN")
        for _ in 0..<120 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }   // spilled, uncommitted, new generation
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot())
        let r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(field(r, "frames_committed") == "0")
        #expect(Int(field(r, "frames_valid_uncommitted") ?? "0")! > 0)
        #expect(field(r, "committed_db_pages") == "-")
        try fx.exec("ROLLBACK")
    }

    @Test func walChangingDuringReadIsUnstableAndNotRetried() throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot())
        let fs = FaultyFileSystem(); fs.walSignatureChurn = 1
        let r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath, fs: fs)
        #expect(r.verdict == .unstable)
        #expect(field(r, "wal_stable_during_read") == "NO")
    }

    @Test func endOfLogMismatchAfterCommitsIsClassifiedNormal() throws {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)"); try fx.commitVersion(1)
        try fx.exec("PRAGMA cache_size=2"); try fx.exec("PRAGMA cache_spill=1"); try fx.exec("BEGIN")
        for _ in 0..<200 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }
        try fx.exec("ROLLBACK"); try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot())
        let r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(r.verdict == .verifiedCiphertext)
        #expect(field(r, "end_of_log")?.hasPrefix("normal: checksum chain ends after") == true)
        #expect(Int(field(r, "frames_after_end_of_log") ?? "0")! > 0)
    }

    @Test func headerErrorIsAnErrorNotAVerdict() throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot()) { b in TestCodec.put32(&b, 8, 1024); TestCodec.fixHeaderChecksum(&b) }
        let r = WALProbe.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(r.verdict == .error)
        #expect(field(r, "reader_error")?.contains("page size") == true)
    }
}
