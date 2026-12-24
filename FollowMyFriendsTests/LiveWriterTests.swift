import Foundation
import Testing

/// Phase 1 validation without real data: the production WALWatcher + ReadCoordinator +
/// DatabaseReader against a LIVE synthetic writer (real SQLite) whose files are updated
/// in place in Find My's encrypted format, across commits, checkpoints, WAL restarts,
/// truncation, growth and shrink.
@Suite("Phase 1: live writer, checkpoints and restarts", .serialized)
@MainActor
struct LiveWriterTests {
    final class Observed: @unchecked Sendable {
        private let lock = NSLock()
        private var _latestCommitted = 0
        private var _violations: [String] = []
        private var _errors: [String] = []
        private var _lastVersion: Int?
        var latestCommitted: Int { get { lock.withLock { _latestCommitted } } set { lock.withLock { _latestCommitted = newValue } } }
        var violations: [String] { lock.withLock { _violations } }
        var errors: [String] { lock.withLock { _errors } }
        var lastVersion: Int? { lock.withLock { _lastVersion } }
        func record(version: Int?, lo: Int, hi: Int) {
            lock.withLock {
                _lastVersion = version
                if let v = version, v < lo || v > hi { _violations.append("read \(v) outside committed range [\(lo), \(hi)]") }
            }
        }
        func error(_ e: String) { lock.withLock { _errors.append(e) } }
    }

    /// Reader closure that checks every successful read lies within the committed range
    /// observed between its start and end (never stale-from-before-start, never uncommitted).
    private func makeCoordinator(_ files: EncryptedFixtureFiles, _ obs: Observed) -> ReadCoordinator {
        let reader = DatabaseReader()
        return ReadCoordinator {
            let lo = obs.latestCommitted
            do {
                let recs = try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath)
                let vs = Set(versions(recs).values)
                let hi = obs.latestCommitted
                obs.record(version: vs.count == 1 ? vs.first : nil, lo: lo, hi: hi)
                if vs.count > 1 { obs.error("torn transaction: \(vs.sorted())") }
                return recs
            } catch {
                obs.error("\(error)")
                throw error
            }
        }
    }

    @Test func watcherAndReaderFollowEveryKindOfWALTransition() async throws {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)")
        let files = try EncryptedFixtureFiles()
        let mirror = EncryptedMirror(files)
        let obs = Observed()
        try fx.commitVersion(1); obs.latestCommitted = 1; try mirror.sync(try fx.snapshot())

        let coord = makeCoordinator(files, obs)
        coord.activate()
        let watcher = WALWatcher(maxLatency: .milliseconds(100), safetyInterval: .milliseconds(500))
        watcher.onWALWritten = { _ in coord.requestReadDetached(.wal) }
        watcher.start(walPath: files.walPath)
        defer { watcher.stop(); coord.deactivate() }

        var v = 1
        func step(_ label: String, _ body: () throws -> Void) async throws {
            try body()
            obs.latestCommitted = v
            try mirror.sync(try fx.snapshot())
            let ok = await waitUntil(5) { obs.lastVersion == v }
            #expect(ok, "\(label): reader did not converge to v\(v) (last \(String(describing: obs.lastVersion)))")
        }
        for _ in 0..<3 { v += 1; try await step("commit") { try fx.commitVersion(v) } }
        try await step("PASSIVE checkpoint (DB pages rewritten in place)") { try fx.checkpoint("PASSIVE") }
        v += 1; try await step("commit after checkpoint → WAL restart (new salts, old tail)") { try fx.commitVersion(v) }
        v += 1; try await step("commit") { try fx.commitVersion(v) }
        try await step("TRUNCATE checkpoint (WAL truncated to 0)") { try fx.checkpoint("TRUNCATE") }
        v += 1; try await step("commit into empty WAL") { try fx.commitVersion(v) }
        try await step("RESTART checkpoint") { try fx.checkpoint("RESTART") }
        v += 1; try await step("commit after RESTART") { try fx.commitVersion(v) }
        v += 1; try await step("growth (pages only in WAL)") {
            try fx.exec("BEGIN"); for _ in 0..<40 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }
            try fx.commitVersionInOpenTransaction(v); try fx.exec("COMMIT")
        }
        try await step("checkpoint after growth") { try fx.checkpoint("PASSIVE") }
        v += 1; try await step("shrink (DELETE + VACUUM) + commit") {
            try fx.exec("DELETE FROM junk"); try fx.exec("VACUUM"); try fx.commitVersion(v)
        }
        #expect(obs.violations.isEmpty, "\(obs.violations)")
        #expect(obs.errors.isEmpty, "unexpected errors in a quiescent-per-step run: \(obs.errors)")
        // 8 steps change the WAL (6 commits, growth, shrink+commit, TRUNCATE); checkpoint-only steps
        // rewrite the DB, not the WAL, and leave committed data unchanged.
        print("LIVE-STEPS fires=\(watcher.stats.fires) rearms=\(watcher.stats.rearms) safety=\(watcher.stats.safetyDetections)")
        #expect(watcher.stats.fires >= 8)
    }

    /// Writer commits every ~15 ms with frequent checkpoints while the watcher-driven
    /// reader runs. Every successful read must be a committed version from inside its
    /// read window; transient instability may only surface as explicit errors.
    @Test func concurrentWriterStress() async throws {
        let fx = try SQLiteFixture()
        let files = try EncryptedFixtureFiles()
        let mirror = EncryptedMirror(files)
        let obs = Observed()
        try fx.commitVersion(1); obs.latestCommitted = 1; try mirror.sync(try fx.snapshot())
        let coord = makeCoordinator(files, obs)
        coord.activate()
        let watcher = WALWatcher(maxLatency: .milliseconds(30), safetyInterval: .milliseconds(300))
        watcher.onWALWritten = { _ in coord.requestReadDetached(.wal) }
        watcher.start(walPath: files.walPath)
        defer { watcher.stop(); coord.deactivate() }

        let final = 150
        let writer = Task.detached { [fx, mirror, obs] in
            for v in 2...final {
                try fx.commitVersion(v)
                if v % 10 == 0 { try fx.checkpoint(v % 20 == 0 ? "TRUNCATE" : "PASSIVE") }
                try mirror.sync(try fx.snapshot())
                obs.latestCommitted = v
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        try await writer.value
        #expect(await waitUntil(5) { obs.lastVersion == final }, "converges to the final committed version")
        #expect(obs.violations.isEmpty, "stale or uncommitted data returned: \(obs.violations.prefix(5))")
        let allowed = obs.errors.allSatisfy { $0.contains("snapshotUnstable") || $0.contains("walTooShort") || $0.contains("dbFileNotPageAligned") }
        #expect(allowed, "only explicit transient-snapshot errors are acceptable: \(obs.errors.prefix(5))")
        #expect(!obs.errors.contains { $0.contains("torn transaction") })
        print("LIVE-STRESS reads=\(coord.stats.started) coalesced=\(coord.stats.coalesced) transientErrors=\(obs.errors.count) mirrorWrites=\(mirror.writes) watcherFires=\(watcher.stats.fires)")
    }
}
