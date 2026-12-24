import Foundation
import Testing

/// P1-A: WAL reconstruction against real SQLite WAL files (system SQLite), encrypted in
/// Find My's page format with synthetic keys and data.
@Suite("P1-A WAL reconstruction")
struct WALReconstructionTests {

    // MARK: helpers

    private func read(_ files: EncryptedFixtureFiles, _ reader: DatabaseReader = DatabaseReader()) async throws -> [String: Int] {
        versions(try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath))
    }
    private func all(_ v: Int) -> [String: Int] { ["srv-0": v, "srv-1": v, "srv-2": v] }
    private func frameSize(_ wal: Data) -> Int { 24 + Int(TestCodec.be32([UInt8](wal.prefix(32)), 8)) }

    /// The ORIGINAL (pre-Phase-1) algorithm: apply every frame physically present, in file order.
    private func naiveVersions(_ snap: (db: Data, wal: Data)) async throws -> [String: Int] {
        let ps = 4096
        var pages: [Int: Data] = [:]
        for i in 0..<(snap.db.count / ps) { pages[i + 1] = Data(snap.db[(i * ps)..<((i + 1) * ps)]) }
        let n = TestCodec.walFrameCount(snap.wal)
        let b = [UInt8](snap.wal)
        for i in 0..<n {
            let off = 32 + i * (24 + ps)
            pages[Int(TestCodec.be32(b, off))] = Data(b[(off + 24)..<(off + 24 + ps)])
        }
        var image = Data()
        for k in pages.keys.sorted() { image.append(pages[k]!) }
        image[18] = 1; image[19] = 1
        let files = try EncryptedFixtureFiles()
        try files.write(db: TestCodec.encryptDB(image), wal: nil)
        // A malformed naive image counts as "wrong" too (empty result).
        return (try? versions(await DatabaseReader().readFriends(keyPath: files.keyPath, customDBPath: files.dbPath))) ?? [:]
    }

    // MARK: normal operation

    @Test func fixtureHasFindMyLayout() throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        let snap = try fx.snapshot()
        #expect(snap.db[20] == 12, "12 reserved bytes per page, like Find My")
        #expect(TestCodec.walFrameCount(snap.wal) > 0)
    }

    @Test func normalWALOperation() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot())
        #expect(try await read(files) == all(2))
    }

    @Test func multipleCommittedTransactions() async throws {
        let fx = try SQLiteFixture()
        let reader = DatabaseReader()
        let files = try EncryptedFixtureFiles()
        for v in 1...6 {
            try fx.commitVersion(v)
            try files.write(try fx.snapshot())
            #expect(try await read(files, reader) == all(v), "after commit \(v)")
        }
        let scan = try #require(await reader.lastScan)
        #expect(scan.mode == .ciphertext)
        #expect(scan.committedFrames == scan.validFrames)
        #expect(scan.winners.count < scan.validFrames, "only the winning frame per page is decrypted")
    }

    // MARK: checkpoints and WAL generations

    @Test func checkpointThenWALRestartIgnoresPreviousGeneration() async throws {
        let fx = try SQLiteFixture()
        for v in 1...10 { try fx.commitVersion(v) }
        try fx.checkpoint()
        try fx.commitVersion(11)                     // restarts the WAL: new salts, old tail kept
        let snap = try fx.snapshot()
        let files = try EncryptedFixtureFiles()
        try files.write(snap)
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(11))
        let scan = try #require(await reader.lastScan)
        #expect(scan.stop.contains("older WAL generation"))
        #expect(scan.totalFrames > scan.validFrames, "old-generation frames are physically present")
        // The pre-Phase-1 algorithm returns stale data for this exact snapshot.
        #expect(try await naiveVersions(snap) != all(11))
    }

    @Test func manyCommitsAfterRestartStillCorrect() async throws {
        let fx = try SQLiteFixture()
        for v in 1...8 { try fx.commitVersion(v) }
        try fx.checkpoint()
        let files = try EncryptedFixtureFiles()
        let reader = DatabaseReader()
        for v in 9...14 {
            try fx.commitVersion(v)
            try files.write(try fx.snapshot())
            #expect(try await read(files, reader) == all(v))
        }
    }

    // MARK: uncommitted / rolled-back data

    private func spillFixture() throws -> SQLiteFixture {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)")
        try fx.commitVersion(1)
        try fx.exec("PRAGMA cache_size=2")
        try fx.exec("PRAGMA cache_spill=1")
        try fx.exec("BEGIN")
        try fx.commitVersionInOpenTransaction(99)
        for _ in 0..<200 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }
        return fx
    }

    @Test func incompleteTransactionIsNotExposed() async throws {
        let fx = try spillFixture()                  // transaction still open, pages spilled to WAL
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot())
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(1))
        let scan = try #require(await reader.lastScan)
        #expect(scan.validFrames > scan.committedFrames, "spilled, uncommitted frames are present but ignored")
        try fx.exec("ROLLBACK")
    }

    @Test func rolledBackWritesAreNotExposed() async throws {
        let fx = try spillFixture()
        try fx.exec("ROLLBACK")
        let snap = try fx.snapshot()
        let files = try EncryptedFixtureFiles()
        try files.write(snap)
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(1))
        let scan = try #require(await reader.lastScan)
        #expect(scan.validFrames > scan.committedFrames)
        #expect(try await naiveVersions(snap) != all(1), "the old algorithm exposed the rolled-back write")
    }

    // MARK: corruption

    /// v1, v2, v3 committed; returns snapshot plus index of the first frame of txn 3.
    private func threeCommits() throws -> (snap: (db: Data, wal: Data), firstFrameOfV3: Int) {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        try fx.commitVersion(2)
        let n2 = TestCodec.walFrameCount(try fx.snapshot().wal)
        try fx.commitVersion(3)
        return (try fx.snapshot(), n2)
    }

    @Test func corruptSaltStopsScan() async throws {
        let (snap, k) = try threeCommits()
        let fs = frameSize(snap.wal)
        let files = try EncryptedFixtureFiles()
        try files.write(snap) { b in b[32 + k * fs + 8] ^= 0xFF }
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(2))
        #expect(await reader.lastScan?.stop.contains("salt mismatch at frame \(k)") == true)
    }

    @Test func invalidChecksumStopsScan() async throws {
        let (snap, k) = try threeCommits()
        let fs = frameSize(snap.wal)
        let files = try EncryptedFixtureFiles()
        try files.write(snap) { b in b[32 + k * fs + 24 + 100] ^= 0x01 }    // flip one page byte
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(2))
        #expect(await reader.lastScan?.stop == "checksum mismatch at frame \(k)")
    }

    @Test func truncatedFrameDropsIncompleteTransaction() async throws {
        let (snap, _) = try threeCommits()
        let fs = frameSize(snap.wal)
        let n = TestCodec.walFrameCount(snap.wal)
        let files = try EncryptedFixtureFiles()
        try files.write(snap) { b in b.removeLast(b.count - (32 + (n - 1) * fs + 100)) }  // last (commit) frame torn
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(2))
        let scan = try #require(await reader.lastScan)
        #expect(scan.trailingBytes == 100)
        #expect(scan.stop.hasPrefix("incomplete frame"))
    }

    @Test func headerErrorsAreExplicit() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        let snap = try fx.snapshot()
        let files = try EncryptedFixtureFiles()

        try files.write(snap) { b in b[0] = 0x00 }
        await #expect(throws: WALReadError.badMagic(0x007F_0682)) { try await read(files) }

        try files.write(snap) { b in b[13] ^= 0x01 }                       // checkpoint seq, checksum not fixed
        await #expect(throws: WALReadError.badHeaderChecksum) { try await read(files) }

        try files.write(snap) { b in TestCodec.put32(&b, 8, 1024); TestCodec.fixHeaderChecksum(&b) }
        await #expect(throws: WALReadError.pageSizeMismatch(wal: 1024, expected: 4096)) { try await read(files) }

        try files.write(snap) { b in b.removeLast(b.count - 10) }
        await #expect(throws: WALReadError.walTooShort(10)) { try await read(files) }
    }

    @Test func emptyOrMissingWALUsesDatabaseOnly() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        try fx.checkpoint("TRUNCATE")               // WAL truncated to 0 bytes; DB holds everything
        let snap = try fx.snapshot()
        #expect(snap.wal.isEmpty)
        let files = try EncryptedFixtureFiles()
        try files.write(snap)
        #expect(try await read(files) == all(1))
        try files.write(db: TestCodec.encryptDB(snap.db), wal: nil)
        #expect(try await read(files) == all(1))
    }

    // MARK: checksum mode (fail closed)

    @Test func plaintextChecksumModeIsVerified() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1); try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot(), mode: .plaintext)
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(2))
        #expect(await reader.establishedChecksumMode == .plaintext)
    }

    @Test func unverifiableChecksumsFailClosed() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1); try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot(), mode: .neither)
        let reader = DatabaseReader()
        await #expect(throws: WALReadError.self) { try await read(files, reader) }
        do { _ = try await read(files, reader); Issue.record("must not return data") }
        catch let e as WALReadError {
            guard case .checksumModeUnverified = e else { Issue.record("unexpected \(e)"); return }
        }
        #expect(await reader.establishedChecksumMode == nil)
    }

    @Test func tornFirstFrameAfterModeEstablishedFallsBackToDatabase() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1); try fx.commitVersion(2)
        let files = try EncryptedFixtureFiles()
        let reader = DatabaseReader()
        try files.write(try fx.snapshot())
        #expect(try await read(files, reader) == all(2))            // establishes ciphertext mode
        try fx.checkpoint()
        try fx.commitVersion(3)                                      // new generation, frame 0 = v3
        try files.write(try fx.snapshot()) { b in b[32 + 16] ^= 0xFF } // frame 0 checksum torn
        #expect(try await read(files, reader) == all(2), "committed DB state; torn frame ignored")
    }

    @Test func checksumModeChangeFailsClosed() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles()
        let reader = DatabaseReader()
        try files.write(try fx.snapshot(), mode: .ciphertext)
        _ = try await read(files, reader)
        try fx.commitVersion(2)
        try files.write(try fx.snapshot(), mode: .plaintext)
        await #expect(throws: WALReadError.checksumModeChanged(established: .ciphertext, observed: "plaintext")) {
            try await read(files, reader)
        }
    }

    // MARK: database growth / shrink

    @Test func databaseGrowthPagesOnlyInWAL() async throws {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)")
        try fx.commitVersion(1)
        try fx.checkpoint()
        try fx.exec("BEGIN")
        for _ in 0..<60 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }
        try fx.commitVersionInOpenTransaction(2)
        try fx.exec("COMMIT")
        let snap = try fx.snapshot()
        let files = try EncryptedFixtureFiles()
        try files.write(snap)
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(2))
        let scan = try #require(await reader.lastScan)
        #expect(try #require(scan.dbSizePages) > snap.db.count / 4096, "committed size exceeds main DB file")
    }

    @Test func databaseShrinkDropsPagesBeyondCommittedSize() async throws {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)")
        for _ in 0..<60 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }
        try fx.commitVersion(1)
        try fx.checkpoint()
        try fx.exec("DROP TABLE junk")
        try fx.exec("VACUUM")
        try fx.commitVersion(2)
        let snap = try fx.snapshot()
        let files = try EncryptedFixtureFiles()
        try files.write(snap)
        let reader = DatabaseReader()
        #expect(try await read(files, reader) == all(2))
        let scan = try #require(await reader.lastScan)
        #expect(try #require(scan.dbSizePages) < snap.db.count / 4096)
        #expect(await reader.lastDiagnostics.contains("image=\(scan.dbSizePages!)pg"))
    }

    @Test func missingPageIsAnErrorNotAShiftedImage() async throws {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)")
        for _ in 0..<30 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }
        try fx.checkpoint()
        try fx.commitVersion(1)                       // WAL touches only a few pages
        let snap = try fx.snapshot()
        let files = try EncryptedFixtureFiles()
        try files.write(snap)
        let truncated = Data(TestCodec.encryptDB(snap.db).prefix(4096 * 5))   // DB file lost pages 6…
        try truncated.write(to: URL(fileURLWithPath: files.dbPath))
        await #expect(throws: WALReadError.self) { try await read(files) }
    }

    // MARK: privacy of diagnostics

    @Test func diagnosticsContainNoIdentifiersOrContent() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot())
        let reader = DatabaseReader()
        _ = try await read(files, reader)
        let diag = await reader.lastDiagnostics
        #expect(!diag.contains("example.invalid"))
        #expect(!diag.contains("+1555"))
        #expect(!diag.contains("srv-"))
        #expect(!diag.contains("10.00"))
    }
}

extension SQLiteFixture {
    /// Update every friend inside an already-open transaction.
    func commitVersionInOpenTransaction(_ version: Int, friends: Int = 3) throws {
        for i in 0..<friends { try setLocation(friend: i, version: version) }
    }
}
