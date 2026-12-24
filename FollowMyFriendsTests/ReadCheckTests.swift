import Foundation
import Testing

/// The read-only end-to-end check, rehearsed on synthetic encrypted fixtures.
@Suite("End-to-end reader check (synthetic rehearsal)")
struct ReadCheckTests {
    private func field(_ r: ReadCheck.Report, _ k: String) -> String? {
        r.lines.first { $0.hasPrefix(k + ": ") }.map { String($0.dropFirst(k.count + 2)) }
    }
    private func assertNoSensitiveOutput(_ r: ReadCheck.Report, _ files: EncryptedFixtureFiles) {
        let all = r.lines.joined(separator: "\n")
        for s in ["example.invalid", "+1555", "srv-", "10.0", "20.0", "latitude", "longitude",
                  TestCodec.key.base64EncodedString(), files.dir.path, files.keyPath] {
            #expect(!all.contains(s), "output must not contain \(s)")
        }
    }
    private func fixtureTime(_ v: Int) -> Date { SQLiteFixture.fixTime(v) }

    @Test func passOnHealthyDatabaseWithAggregatesOnly() async throws {
        let fx = try SQLiteFixture()
        try fx.exec("BEGIN"); try fx.setLocation(friend: 0, version: 5); try fx.setLocation(friend: 1, version: 3); try fx.exec("COMMIT")
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot())
        let r = await ReadCheck.run(dbPath: files.dbPath, keyPath: files.keyPath, now: fixtureTime(10))
        print("REHEARSAL\n" + r.lines.joined(separator: "\n"))
        #expect(field(r, "RESULT") == "PASS")
        #expect(field(r, "checksum_mode") == "ciphertext")
        #expect(field(r, "records_total") == "3")
        #expect(field(r, "records_with_location") == "2")
        #expect(field(r, "records_without_location") == "1")
        #expect(field(r, "location_records_parsed_ok") == "2")
        #expect(field(r, "fix_age_min") == "5m")
        #expect(field(r, "fix_age_max") == "7m")
        #expect(field(r, "integrity_check")?.hasPrefix("passed") == true)
        assertNoSensitiveOutput(r, files)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: files.dir.path)) == ["LocalStorage.db", "LocalStorage.db-wal", "test.key"])
    }

    @Test func unparseableLocationRecordFails() async throws {
        let fx = try SQLiteFixture()
        try fx.commitVersion(1)
        try fx.exec("INSERT OR REPLACE INTO secureLocations VALUES('srv-2', x'00010203')")
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot())
        let r = await ReadCheck.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(field(r, "location_records_parse_failed") == "1")
        #expect(field(r, "RESULT")?.hasPrefix("FAIL") == true)
        assertNoSensitiveOutput(r, files)
    }

    @Test func inconsistentSnapshotStopsWithError() async throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot())
        let fs = FaultyFileSystem(); fs.dbAlwaysChanging = true
        let r = await ReadCheck.run(dbPath: files.dbPath, keyPath: files.keyPath, fs: fs)
        #expect(field(r, "reader_result") == "ERROR")
        #expect(field(r, "error")?.contains("changed during") == true)
        #expect(field(r, "RESULT") == "FAIL")
        #expect(field(r, "records_total") == nil, "no partial data reported")
    }

    @Test func unverifiableChecksumsFailClosed() async throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot(), mode: .neither)
        let r = await ReadCheck.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(field(r, "reader_result") == "ERROR")
        #expect(field(r, "error")?.contains("refusing to apply unverified frames") == true)
    }

    @Test func wrongKeyFailsWithoutDetail() async throws {
        let fx = try SQLiteFixture(); try fx.commitVersion(1)
        let files = try EncryptedFixtureFiles(); try files.write(try fx.snapshot())
        try Data(repeating: 7, count: 32).write(to: URL(fileURLWithPath: files.keyPath))
        let r = await ReadCheck.run(dbPath: files.dbPath, keyPath: files.keyPath)
        #expect(field(r, "reader_result") == "ERROR")
        #expect(field(r, "error")?.contains("Key verification failed") == true)
        assertNoSensitiveOutput(r, files)
    }
}
