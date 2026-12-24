import Foundation

/// Synthetic encryption in Find My's page format, built on the production decryptor.
/// The codec is an XOR keystream whose IV is (page number, 12-byte page tail), so
/// encrypt(page with tail T) == decryptPage(page with tail T). Page 1 bytes 16–23
/// stay plaintext in both directions.
enum TestCodec {
    /// Deterministic test key (never a real key).
    static let key = Data((0..<32).map { UInt8(($0 * 37 + 11) & 0xFF) })

    enum ChecksumMode { case ciphertext, plaintext, neither }

    /// Encrypt one plaintext page. `tail` replaces the 12 reserved bytes (random-looking
    /// nonce in ciphertext mode; keep nil to preserve the plaintext reserved bytes).
    static func encrypt(_ page: Data, pgno: Int, tail: Data? = nil) -> Data {
        var input = page
        if let tail { input.replaceSubrange((FindMyDecryptor.reservedOff)..<FindMyDecryptor.pageSize, with: tail) }
        return try! FindMyDecryptor.decryptPage(input, pageNumber: pgno, key: key)
    }

    static func tail(pgno: Int, salt: Int) -> Data {
        var x = UInt64(truncatingIfNeeded: pgno &* 2_654_435_761 &+ salt &* 40_503 &+ 1)
        return Data((0..<12).map { _ in x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return UInt8(x >> 56) })
    }

    static func encryptDB(_ plain: Data) -> Data {
        let ps = FindMyDecryptor.pageSize
        var out = Data()
        for i in 0..<(plain.count / ps) {
            let page = Data(plain[(i * ps)..<((i + 1) * ps)])
            out.append(encrypt(page, pgno: i + 1, tail: tail(pgno: i + 1, salt: 0)))
        }
        return out
    }

    /// Encrypt every frame's page and set frame checksums for the requested mode.
    /// Frames of older generations (salts differ from the header) are encrypted but
    /// their checksums are left untouched — they are rejected by salt anyway.
    static func encryptWAL(_ plain: Data, mode: ChecksumMode) -> Data {
        guard plain.count >= 32 else { return plain }
        var b = [UInt8](plain)
        let ps = Int(be32(b, 8))
        let bigEndian = be32(b, 0) == WALFrames.magicBE
        let salt1 = be32(b, 16), salt2 = be32(b, 20)
        let frameSize = 24 + ps
        let n = (b.count - 32) / frameSize
        var sum = (be32(b, 24), be32(b, 28))
        var plainSum = sum                      // SQLite's ORIGINAL (plaintext) chain
        var chainIntact = true
        for i in 0..<n {
            let off = 32 + i * frameSize
            let pgno = Int(be32(b, off))
            let page = Data(b[(off + 24)..<(off + frameSize)])
            let currentGen = be32(b, off + 8) == salt1 && be32(b, off + 12) == salt2
            // Re-chain only while SQLite's own chain is intact; frames past a break (e.g.
            // leftovers after a rollback rewind) must stay broken, exactly as on disk.
            if chainIntact, currentGen {
                plainSum = WALChecksum.compute(b, off, 8, bigEndian: bigEndian, seed: plainSum)
                plainSum = WALChecksum.compute(b, off + 24, ps, bigEndian: bigEndian, seed: plainSum)
                if plainSum != (be32(b, off + 16), be32(b, off + 20)) { chainIntact = false }
            }
            let enc: Data
            switch mode {
            case .plaintext: enc = encrypt(page, pgno: pgno)                       // checksum stays over plaintext
            case .ciphertext, .neither: enc = encrypt(page, pgno: pgno, tail: tail(pgno: pgno, salt: i + 1))
            }
            b.replaceSubrange((off + 24)..<(off + frameSize), with: enc)
            if mode == .ciphertext, currentGen, chainIntact {
                sum = WALChecksum.compute(b, off, 8, bigEndian: bigEndian, seed: sum)
                sum = WALChecksum.compute(b, off + 24, ps, bigEndian: bigEndian, seed: sum)
                put32(&b, off + 16, sum.0); put32(&b, off + 20, sum.1)
            }
            if !currentGen { chainIntact = false }
        }
        return Data(b)
    }

    // MARK: byte helpers
    static func be32(_ b: [UInt8], _ o: Int) -> UInt32 {
        (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
    }
    static func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        b[o] = UInt8(v >> 24); b[o + 1] = UInt8((v >> 16) & 0xFF); b[o + 2] = UInt8((v >> 8) & 0xFF); b[o + 3] = UInt8(v & 0xFF)
    }
    static func walFrameCount(_ wal: Data) -> Int {
        wal.count < 32 ? 0 : (wal.count - 32) / (24 + Int(be32([UInt8](wal.prefix(32)), 8)))
    }
    /// Recompute the WAL header checksum after editing header fields.
    static func fixHeaderChecksum(_ b: inout [UInt8]) {
        let s = WALChecksum.compute(b, 0, 24, bigEndian: be32(b, 0) == WALFrames.magicBE, seed: (0, 0))
        put32(&b, 24, s.0); put32(&b, 28, s.1)
    }
}

/// An on-disk encrypted Find My-style database (DB + WAL + key file) for DatabaseReader.
final class EncryptedFixtureFiles: @unchecked Sendable {
    let dir: URL
    var dbPath: String { dir.appendingPathComponent("LocalStorage.db").path }
    var walPath: String { dbPath + "-wal" }
    var keyPath: String { dir.appendingPathComponent("test.key").path }

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fmf-enc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try TestCodec.key.write(to: URL(fileURLWithPath: keyPath))
        chmod(keyPath, 0o600)
    }
    deinit { try? FileManager.default.removeItem(at: dir) }

    func write(db: Data, wal: Data?) throws {
        try db.write(to: URL(fileURLWithPath: dbPath))
        if let wal { try wal.write(to: URL(fileURLWithPath: walPath)) }
        else { try? FileManager.default.removeItem(atPath: walPath) }
    }

    /// Encrypt a plaintext snapshot and write it.
    func write(_ snap: (db: Data, wal: Data), mode: TestCodec.ChecksumMode = .ciphertext, walEdit: ((inout [UInt8]) -> Void)? = nil) throws {
        var wal = [UInt8](TestCodec.encryptWAL(snap.wal, mode: mode))
        walEdit?(&wal)
        try write(db: TestCodec.encryptDB(snap.db), wal: Data(wal))
    }
}

/// Latest fix version per friend, decoded from what DatabaseReader returned.
func versions(_ records: [FriendRecord]) -> [String: Int] {
    var out: [String: Int] = [:]
    for r in records {
        guard let blob = r.locationBlob, let loc = try? BplistParser.parseLocation(from: blob) else { continue }
        out[r.handleServerIdentifier] = Int((loc.timestamp.timeIntervalSince1970 - 1_767_225_600) / 60)
    }
    return out
}
