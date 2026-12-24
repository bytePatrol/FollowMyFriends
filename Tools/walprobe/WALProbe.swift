import Foundation

/// Read-only WAL compatibility probe for the Phase 1 reader.
///
/// Uses the production `WALFrames.scan` with NO established checksum mode — exactly the
/// detection path DatabaseReader takes on its first read — and reports ONLY:
/// header validity, frame counts, checksum mode, committed-frame counts, committed DB
/// size vs. available pages (page NUMBERS only), and stop reasons.
///
/// Guarantees:
///   • files are opened read-only (Data(contentsOf:) / FileHandle(forReadingAtPath:));
///     no SQLite connection is opened, so nothing can checkpoint, lock, or create -shm/-wal;
///   • ONE attempt, no retry, no weaker fallback; a WAL that changes during the read is
///     reported as UNSTABLE;
///   • the key file is read only if the ciphertext checksum check of frame 0 fails
///     (plaintext-mode verification needs decryption); decrypted bytes stay in memory and
///     are only fed to the checksum function;
///   • the database is never queried and no row, name, identifier, coordinate, page
///     content or key byte is ever printed or written.
enum WALProbe {
    enum Verdict: String { case verifiedCiphertext = "VERIFIED_CIPHERTEXT", verifiedPlaintext = "VERIFIED_PLAINTEXT",
                           neither = "NEITHER_MODE_VERIFIES", inconclusive = "INCONCLUSIVE", unstable = "UNSTABLE", error = "ERROR" }

    struct Report {
        var lines: [String] = []
        var verdict: Verdict = .inconclusive
        mutating func add(_ k: String, _ v: Any) { lines.append("\(k): \(v)") }
    }

    static func run(dbPath: String, keyPath: String, fs: any DatabaseFileSystem = LocalFileSystem()) -> Report {
        var r = Report()
        let walPath = dbPath + "-wal"
        let pageSize = FindMyDecryptor.pageSize

        // DB: size only (page count). Never read except page 1 for key verification.
        if let s = fs.signature(dbPath) {
            r.add("db_file_pages", s.size % Int64(pageSize) == 0 ? "\(s.size / Int64(pageSize))" : "not page-aligned (\(s.size) B)")
        } else {
            r.add("db_file", "ABSENT or not accessible"); r.verdict = .error; return r
        }

        // WAL: one read, stability checked.
        let before = fs.signature(walPath)
        guard before != nil else { r.add("wal_state", "ABSENT (DB-only state)"); r.verdict = .inconclusive; return r }
        let wal: Data
        do { wal = try fs.read(walPath) ?? Data() }
        catch { r.add("wal_read_error", (error as NSError).code == 257 ? "permission denied (Full Disk Access?)" : "\(error.localizedDescription)"); r.verdict = .error; return r }
        let after = fs.signature(walPath)
        let stable = before == after
        r.add("wal_bytes", wal.count)
        r.add("wal_stable_during_read", stable ? "yes" : "NO")
        if wal.isEmpty { r.add("wal_state", "EMPTY (truncated after checkpoint)"); r.verdict = stable ? .inconclusive : .unstable; return r }

        var keyUsed = false
        var keyVerified: String = "not needed"
        var keyCache: Data?
        let decrypt: (Data, Int) throws -> Data = { enc, pgno in
            if keyCache == nil {
                keyUsed = true
                let k = try FindMyDecryptor.loadKey(from: keyPath)
                if let p1 = fs.readPrefix(dbPath, count: pageSize), p1.count == pageSize {
                    keyVerified = (try? FindMyDecryptor.decryptPage(p1, pageNumber: 1, key: k).prefix(16) == FindMyDecryptor.sqliteMagic) == true ? "yes" : "NO"
                } else { keyVerified = "page 1 unreadable" }
                keyCache = k
            }
            return try FindMyDecryptor.decryptPage(enc, pageNumber: pgno, key: keyCache!)
        }

        do {
            let s = try WALFrames.scan(wal, expectedPageSize: pageSize, establishedMode: nil, decrypt: decrypt)
            r.add("wal_header", "valid (magic, page size \(s.pageSize), header checksum)")
            r.add("checkpoint_seq", s.checkpointSeq)
            r.add("frames_total", s.totalFrames)
            r.add("partial_trailing_bytes", s.trailingBytes)
            r.add("frames_valid", s.validFrames)
            r.add("frames_committed", s.committedFrames)
            r.add("frames_valid_uncommitted", s.validFrames - s.committedFrames)
            r.add("frames_after_end_of_log", s.totalFrames - s.validFrames)
            r.add("pages_in_committed_overlay", s.winners.count)
            r.add("committed_db_pages", s.dbSizePages.map(String.init) ?? "-")
            r.add("min_committed_db_pages", s.minDbSizePages.map(String.init) ?? "-")
            r.add("checksum_mode", s.mode?.rawValue ?? "none (no frame verified)")
            r.add("stop_reason", s.stop)
            r.add("end_of_log", classify(s))
            if let n = s.dbSizePages, let dbPages = fs.signature(dbPath).map({ Int($0.size) / pageSize }) {
                let limit = min(dbPages, s.minDbSizePages ?? dbPages)
                let missing = (1...max(1, n)).filter { s.winners[$0] == nil && $0 > limit }.count
                r.add("committed_image_complete", missing == 0 ? "yes" : "NO (\(missing) page(s) in neither DB nor WAL)")
            }
            r.verdict = !stable ? .unstable
                : s.mode == .ciphertext ? .verifiedCiphertext
                : s.mode == .plaintext ? .verifiedPlaintext
                : .inconclusive                       // no frame of the current generation to verify
        } catch let e as WALReadError {
            r.add("reader_error", e.errorDescription ?? "\(e)")
            if case .checksumModeUnverified = e { r.verdict = stable ? .neither : .unstable } else { r.verdict = stable ? .error : .unstable }
        } catch {
            r.add("reader_error", (error as NSError).domain + " code \((error as NSError).code)")
            r.verdict = .error
        }
        r.add("key_file_read", keyUsed ? "yes (plaintext-mode check needed decryption)" : "no")
        r.add("key_matches_db_page1", keyVerified)
        r.add("RESULT", r.verdict.rawValue)
        return r
    }

    /// Distinguish a normal end-of-log from anything suspicious.
    static func classify(_ s: WALScan) -> String {
        if s.validFrames == 0 { return "no verified frame in current generation (" + s.stop + ")" }
        if s.stop.hasPrefix("checksum mismatch"), s.committedFrames > 0 {
            return "normal: checksum chain ends after \(s.committedFrames) committed frame(s) (SQLite end-of-log)"
        }
        if s.stop.hasPrefix("salt mismatch") { return "normal: older-generation frames follow (ignored)" }
        if s.stop.hasPrefix("incomplete frame") { return "normal: torn trailing append (ignored)" }
        if s.stop == "end of file" { return "clean: every frame in the file verified" }
        return s.stop
    }
}
