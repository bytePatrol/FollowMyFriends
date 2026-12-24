import Foundation

// MARK: - Errors

/// Explicit, content-free diagnostics for every way a WAL/DB snapshot can be unusable.
/// Nothing here ever contains page contents, keys or location data.
enum WALReadError: Error, LocalizedError, Equatable, Sendable {
    case walTooShort(Int)
    case badMagic(UInt32)
    case badHeaderChecksum
    case unsupportedPageSize(Int)
    case pageSizeMismatch(wal: Int, expected: Int)
    case checksumModeUnverified(String)
    case checksumModeChanged(established: WALChecksumMode, observed: String)
    case decryptFailed(frame: Int)
    case dbFileEmpty
    case dbFileNotPageAligned(Int)
    case dbHeaderPageSize(Int)
    case missingPage(Int)
    case snapshotUnstable(attempts: Int)
    case integrityCheckFailed(String)

    var errorDescription: String? {
        switch self {
        case .walTooShort(let n):            return "WAL file is \(n) bytes — shorter than its 32-byte header (torn write?)"
        case .badMagic(let m):               return String(format: "WAL header magic 0x%08X is not a SQLite WAL", m)
        case .badHeaderChecksum:             return "WAL header checksum invalid"
        case .unsupportedPageSize(let p):    return "WAL page size \(p) is not a valid SQLite page size"
        case .pageSizeMismatch(let w, let e): return "WAL page size \(w) does not match the codec page size \(e)"
        case .checksumModeUnverified(let d): return "WAL frame checksums could not be verified in any known mode (\(d)); refusing to apply unverified frames"
        case .checksumModeChanged(let e, let o): return "WAL checksum mode changed from \(e.rawValue) to \(o); refusing to apply frames"
        case .decryptFailed(let f):          return "Decrypting WAL frame \(f) failed"
        case .dbFileEmpty:                   return "Database file is empty"
        case .dbFileNotPageAligned(let n):   return "Database file size \(n) is not a multiple of the page size (mid-write?)"
        case .dbHeaderPageSize(let p):       return "Database header page size \(p) does not match the codec page size"
        case .missingPage(let p):            return "Committed database image is missing page \(p)"
        case .snapshotUnstable(let n):       return "Database/WAL changed during \(n) consecutive read attempts (checkpoint in progress?)"
        case .integrityCheckFailed(let d):   return "Reconstructed database failed integrity check: \(d)"
        }
    }
}

/// Which bytes the WAL frame checksums cover. Stock SQLite checksums the bytes it
/// writes to the WAL; with a page codec that may be the ciphertext or the plaintext.
/// There is deliberately NO "unverified" mode: frames are only ever trusted when the
/// cumulative checksum chain verifies.
enum WALChecksumMode: String, Sendable, Equatable {
    case ciphertext, plaintext
}

// MARK: - Scan result

struct WALScan: Sendable, Equatable {
    var pageSize = 0
    var checkpointSeq: UInt32 = 0
    var salt1: UInt32 = 0
    var salt2: UInt32 = 0
    var totalFrames = 0          // complete frames physically present in the file
    var trailingBytes = 0        // bytes of an incomplete trailing frame (torn append)
    var validFrames = 0          // frames passing salt + cumulative checksum
    var committedFrames = 0      // valid frames up to and including the last commit
    var dbSizePages: Int?        // database size (pages) recorded by the last commit frame
    var minDbSizePages: Int?     // smallest committed size in this generation (pages above it were truncated)
    var winners: [Int: Int] = [:] // pgno -> byte offset (from WAL start) of the winning page data
    var stop = "end of file"
    var mode: WALChecksumMode?   // mode the chain verified in (nil when no frame was checked)

    /// Counts and reasons only — never page contents.
    var summary: String {
        "frames=\(totalFrames) valid=\(validFrames) committed=\(committedFrames) "
        + "pages=\(winners.count) dbPages=\(dbSizePages.map(String.init) ?? "-") "
        + "ckptSeq=\(checkpointSeq) cksum=\(mode?.rawValue ?? "-") "
        + (trailingBytes > 0 ? "partial=\(trailingBytes)B " : "")
        + "stop=\(stop)"
    }
}

// MARK: - WAL frame selection (SQLite wal.c `walIndexRecover` semantics)

enum WALFrames {
    static let walHeaderSize   = 32
    static let frameHeaderSize = 24
    static let magicLE: UInt32 = 0x377F_0682   // checksums computed on little-endian words
    static let magicBE: UInt32 = 0x377F_0683   // checksums computed on big-endian words

    /// Select the committed frames of the CURRENT WAL generation:
    ///  * header magic, page size and header checksum must be valid;
    ///  * a frame is valid only if its salts equal the header salts (frames left over
    ///    from previous generations are ignored) and its cumulative checksum matches;
    ///  * the scan stops at the first invalid or incomplete frame;
    ///  * only frames up to and including the LAST commit frame are selected, so
    ///    open, spilled or rolled-back transactions are never exposed.
    ///
    /// - Parameters:
    ///   - expectedPageSize: the page codec's page size; any other WAL page size is an error.
    ///   - establishedMode: a checksum mode verified on an earlier read. When nil, the mode
    ///     is detected from frame 0 and the read FAILS CLOSED if neither mode verifies.
    ///   - decrypt: page decryptor (needed to verify plaintext-mode checksums).
    static func scan(_ wal: Data,
                     expectedPageSize: Int,
                     establishedMode: WALChecksumMode?,
                     decrypt: (Data, Int) throws -> Data) throws -> WALScan {
        var r = WALScan()
        if wal.isEmpty { r.stop = "empty WAL"; return r }
        guard wal.count >= walHeaderSize else { throw WALReadError.walTooShort(wal.count) }

        let bytes = [UInt8](wal)   // contiguous, zero-based copy (safe for Data slices)
        func be32(_ o: Int) -> UInt32 {
            (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16) | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
        }

        let magic = be32(0)
        guard magic == magicLE || magic == magicBE else { throw WALReadError.badMagic(magic) }
        let bigEndianSums = magic == magicBE
        let pageSize = Int(be32(8))
        guard (512...65536).contains(pageSize), pageSize & (pageSize - 1) == 0 else {
            throw WALReadError.unsupportedPageSize(pageSize)
        }
        guard pageSize == expectedPageSize else {
            throw WALReadError.pageSizeMismatch(wal: pageSize, expected: expectedPageSize)
        }
        r.pageSize = pageSize
        r.checkpointSeq = be32(12)
        r.salt1 = be32(16)
        r.salt2 = be32(20)

        let header = WALChecksum.compute(bytes, 0, 24, bigEndian: bigEndianSums, seed: (0, 0))
        guard header.0 == be32(24), header.1 == be32(28) else { throw WALReadError.badHeaderChecksum }

        let frameSize = frameHeaderSize + pageSize
        r.totalFrames = (wal.count - walHeaderSize) / frameSize
        r.trailingBytes = (wal.count - walHeaderSize) % frameSize
        guard r.totalFrames > 0 else {
            r.stop = r.trailingBytes > 0 ? "incomplete frame 0" : "no frames"
            return r
        }

        /// Cumulative checksum over frame header[0..<8] + page bytes, chained from `seed`.
        func frameSum(_ off: Int, page: [UInt8]?, seed: (UInt32, UInt32)) -> (UInt32, UInt32) {
            let afterHeader = WALChecksum.compute(bytes, off, 8, bigEndian: bigEndianSums, seed: seed)
            if let page {
                return WALChecksum.compute(page, 0, pageSize, bigEndian: bigEndianSums, seed: afterHeader)
            }
            return WALChecksum.compute(bytes, off + frameHeaderSize, pageSize, bigEndian: bigEndianSums, seed: afterHeader)
        }
        func plainPage(_ off: Int, _ pgno: Int, frame: Int) throws -> [UInt8] {
            let enc = Data(bytes[(off + frameHeaderSize)..<(off + frameSize)])
            guard let plain = try? decrypt(enc, pgno), plain.count == pageSize else {
                throw WALReadError.decryptFailed(frame: frame)
            }
            return [UInt8](plain)
        }

        var sum = header
        var mode = establishedMode
        var pending: [Int: Int] = [:]

        frames: for i in 0..<r.totalFrames {
            let off = walHeaderSize + i * frameSize
            let pgno = Int(be32(off))
            let commit = be32(off + 4)
            guard be32(off + 8) == r.salt1, be32(off + 12) == r.salt2 else {
                r.stop = i == 0 ? "salt mismatch at frame 0 (no frames in current generation)"
                                : "salt mismatch at frame \(i) (older WAL generation)"
                break frames
            }
            guard pgno > 0 else { r.stop = "pgno 0 at frame \(i)"; break frames }
            let stored = (be32(off + 16), be32(off + 20))

            if let m = mode {
                let next = m == .ciphertext
                    ? frameSum(off, page: nil, seed: sum)
                    : frameSum(off, page: try plainPage(off, pgno, frame: i), seed: sum)
                if next != stored {
                    if i == 0, establishedMode != nil {
                        // Frame 0 under an already-established mode: either a torn first
                        // write (normal, transient) or the codec changed behaviour.
                        let other: WALChecksumMode = m == .ciphertext ? .plaintext : .ciphertext
                        let otherSum = other == .ciphertext
                            ? frameSum(off, page: nil, seed: sum)
                            : frameSum(off, page: try plainPage(off, pgno, frame: i), seed: sum)
                        if otherSum == stored {
                            throw WALReadError.checksumModeChanged(established: m, observed: other.rawValue)
                        }
                    }
                    r.stop = "checksum mismatch at frame \(i)"
                    break frames
                }
                sum = next
            } else {
                // First verified frame of this process decides the mode — or fail closed.
                let c = frameSum(off, page: nil, seed: sum)
                if c == stored {
                    mode = .ciphertext; sum = c
                } else {
                    let p = frameSum(off, page: try plainPage(off, pgno, frame: i), seed: sum)
                    guard p == stored else {
                        throw WALReadError.checksumModeUnverified(
                            "frame 0 of \(r.totalFrames) matches neither ciphertext nor plaintext checksum")
                    }
                    mode = .plaintext; sum = p
                }
            }

            r.validFrames += 1
            pending[pgno] = off + frameHeaderSize
            if commit != 0 {
                for (k, v) in pending { r.winners[k] = v }
                pending.removeAll(keepingCapacity: true)
                // A commit that shrinks the database invalidates every page above its size,
                // including older winners — a later growth must supply those pages again.
                r.winners = r.winners.filter { $0.key <= Int(commit) }
                r.minDbSizePages = min(r.minDbSizePages ?? Int(commit), Int(commit))
                r.dbSizePages = Int(commit)
                r.committedFrames = r.validFrames
            }
        }
        if r.stop == "end of file", r.trailingBytes > 0 { r.stop = "incomplete frame \(r.totalFrames)" }
        r.mode = mode
        return r
    }
}

/// SQLite `walChecksumBytes`: two running 32-bit sums over 8-byte chunks.
enum WALChecksum {
    static func compute(_ b: [UInt8], _ start: Int, _ len: Int, bigEndian: Bool,
                        seed: (UInt32, UInt32)) -> (UInt32, UInt32) {
        precondition(len % 8 == 0)
        var s1 = seed.0, s2 = seed.1
        var i = start
        let end = start + len
        @inline(__always) func word(_ o: Int) -> UInt32 {
            bigEndian
                ? (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
                : (UInt32(b[o + 3]) << 24) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 1]) << 8) | UInt32(b[o])
        }
        while i < end {
            s1 = s1 &+ word(i) &+ s2
            s2 = s2 &+ word(i + 4) &+ s1
            i += 8
        }
        return (s1, s2)
    }
}

// MARK: - Page decryption + image construction

/// Decrypts the FindMy main DB and builds a committed database image from the
/// validated WAL state. Pure functions on in-memory buffers — nothing is written to disk.
enum WALMerger {
    /// Decrypt every page of the main database image. Strict: the file must be a whole
    /// number of pages and page 1 must carry the SQLite magic and the codec page size.
    static func decryptMainDB(_ raw: Data, key: Data) throws -> [Data] {
        let pageSize = FindMyDecryptor.pageSize
        guard !raw.isEmpty else { throw WALReadError.dbFileEmpty }
        guard raw.count % pageSize == 0 else { throw WALReadError.dbFileNotPageAligned(raw.count) }
        var pages: [Data] = []
        pages.reserveCapacity(raw.count / pageSize)
        var off = raw.startIndex
        var pgno = 1
        while off < raw.endIndex {
            let enc = Data(raw[off..<(off + pageSize)])
            pages.append(try FindMyDecryptor.decryptPage(enc, pageNumber: pgno, key: key))
            off += pageSize
            pgno += 1
        }
        guard Data(pages[0].prefix(16)) == FindMyDecryptor.sqliteMagic else {
            throw FindMyDecryptor.Error.keyVerificationFailed
        }
        let hdr = Int(pages[0][16]) << 8 | Int(pages[0][17])
        let headerPageSize = hdr == 1 ? 65536 : hdr
        guard headerPageSize == pageSize else { throw WALReadError.dbHeaderPageSize(headerPageSize) }
        return pages
    }

    /// Decrypt ONLY the winning (committed, latest) frame of each page.
    static func decryptWinners(_ scan: WALScan, wal: Data, key: Data) throws -> [Int: Data] {
        var out: [Int: Data] = [:]
        for (pgno, dataOff) in scan.winners {
            let start = wal.startIndex + dataOff
            out[pgno] = try FindMyDecryptor.decryptPage(Data(wal[start..<(start + scan.pageSize)]),
                                                        pageNumber: pgno, key: key)
        }
        return out
    }

    /// Assemble pages 1…N, where N is the committed database size from the last WAL
    /// commit (or the main DB page count when the WAL holds no commit). Pages beyond N
    /// are dropped (shrink); a page within N that exists in neither source is an error
    /// rather than a silently shifted, malformed image.
    static func buildImage(baseline: [Data], overlay: [Int: Data], dbSizePages: Int?,
                           minDbSizePages: Int? = nil) throws -> Data {
        let pageSize = FindMyDecryptor.pageSize
        let n = dbSizePages ?? baseline.count
        // Baseline pages above the smallest committed size were truncated by a WAL commit
        // and must not be resurrected by a later growth.
        let baselineLimit = min(baseline.count, minDbSizePages ?? baseline.count)
        guard n > 0 else { throw WALReadError.missingPage(1) }
        var image = Data()
        image.reserveCapacity(n * pageSize)
        for pgno in 1...n {
            if let p = overlay[pgno] { image.append(p) }
            else if pgno <= baselineLimit { image.append(baseline[pgno - 1]) }
            else { throw WALReadError.missingPage(pgno) }
        }
        // Mark the standalone image as rollback-journal mode (header bytes 18/19 = 1) so
        // it opens without a -wal file. These bytes never change page content.
        image[image.startIndex + 18] = 1
        image[image.startIndex + 19] = 1
        return image
    }
}
