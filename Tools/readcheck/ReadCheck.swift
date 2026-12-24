import Foundation

/// Read-only END-TO-END check of the production read path against a real database.
///
/// Runs the unmodified production pipeline ONCE:
///   DatabaseReader.readFriends  (main-DB decryption, validated WAL reconstruction with
///                                snapshot-consistency checks, in-memory SQLite image,
///                                PRAGMA quick_check, friends ⋈ secureLocations query)
///   BplistParser.parseLocation   (location-record parsing)
/// and prints ONLY aggregate counts, validation outcomes, the content-free WAL scan
/// summary and aggregate fix ages. No handle, server ID, name, coordinate, label, per-
/// record value, page content or key byte is printed or written anywhere.
enum ReadCheck {
    struct Report { var lines: [String] = []; var passed = false
        mutating func add(_ k: String, _ v: Any) { lines.append("\(k): \(v)") } }

    static func run(dbPath: String, keyPath: String, fs: any DatabaseFileSystem = LocalFileSystem(),
                    now: Date = Date()) async -> Report {
        var r = Report()
        let reader = DatabaseReader(fileSystem: fs)
        let records: [FriendRecord]
        do {
            records = try await reader.readFriends(keyPath: keyPath, customDBPath: dbPath)
        } catch let e as WALReadError {
            r.add("reader_result", "ERROR"); r.add("error", e.errorDescription ?? "WAL error")
            r.add("RESULT", "FAIL"); return r
        } catch let e as FindMyDecryptor.Error {
            r.add("reader_result", "ERROR"); r.add("error", e.errorDescription ?? "decryptor error")
            r.add("RESULT", "FAIL"); return r
        } catch {
            let ns = error as NSError   // domain + code only: messages may embed paths or SQLite text
            r.add("reader_result", "ERROR"); r.add("error", "\(ns.domain) code \(ns.code)")
            r.add("RESULT", "FAIL"); return r
        }
        r.add("reader_result", "OK")
        r.add("snapshot_attempts", await reader.lastAttempts)
        if let s = await reader.lastScan {
            r.add("checksum_mode", s.mode?.rawValue ?? "none (no WAL frames)")
            r.add("wal_frames_total", s.totalFrames)
            r.add("wal_frames_valid", s.validFrames)
            r.add("wal_frames_committed", s.committedFrames)
            r.add("wal_pages_applied", s.winners.count)
            r.add("committed_db_pages", s.dbSizePages.map(String.init) ?? "-")
            r.add("wal_stop_reason", s.stop)
        }
        r.add("integrity_check", "passed (PRAGMA quick_check = ok)")   // readFriends throws otherwise

        var withBlob = 0, parsed = 0, failed = 0, unusableTS = 0, future = 0
        var ages: [Double] = []
        for rec in records {
            guard let blob = rec.locationBlob else { continue }
            withBlob += 1
            guard let loc = try? BplistParser.parseLocation(from: blob) else { failed += 1; continue }
            parsed += 1
            guard loc.timestamp.timeIntervalSinceReferenceDate > 86_400 else { unusableTS += 1; continue }
            let age = now.timeIntervalSince(loc.timestamp)
            if age < 0 { future += 1 }
            ages.append(max(0, age))
        }
        r.add("records_total", records.count)
        r.add("records_with_location", withBlob)
        r.add("records_without_location", records.count - withBlob)
        r.add("location_records_parsed_ok", parsed)
        r.add("location_records_parse_failed", failed)
        r.add("location_records_without_usable_timestamp", unusableTS)
        r.add("fix_timestamps_in_future", future)
        if !ages.isEmpty {
            let s = ages.sorted()
            r.add("fix_age_min", fmt(s.first!)); r.add("fix_age_median", fmt(s[s.count / 2])); r.add("fix_age_max", fmt(s.last!))
            let b = [(300.0, "≤5m"), (3600, "≤1h"), (86_400, "≤24h")]
            var counts = [0, 0, 0, 0]
            for a in s { counts[b.firstIndex { a <= $0.0 } ?? 3] += 1 }
            r.add("fix_age_buckets", "≤5m=\(counts[0]) ≤1h=\(counts[1]) ≤24h=\(counts[2]) >24h=\(counts[3])")
        }
        r.passed = failed == 0 && records.count > 0
        r.add("RESULT", r.passed ? "PASS" : (records.isEmpty ? "FAIL (no records)" : "FAIL (unparseable location records)"))
        return r
    }

    private static func fmt(_ s: Double) -> String {
        s < 120 ? "\(Int(s))s" : s < 7200 ? "\(Int(s / 60))m" : s < 172_800 ? "\(Int(s / 3600))h" : "\(Int(s / 86_400))d"
    }
}
