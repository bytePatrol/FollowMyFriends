import Foundation
import Testing

@Suite("P1-C privacy hardening", .serialized)
struct PrivacyTests {
    private static let sourceRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("FollowMyFriends")

    private func suspiciousTempEntries() -> Set<String> {
        let tmp = FileManager.default.temporaryDirectory.path
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tmp)) ?? []
        return Set(names.filter { n in
            let l = n.lowercased()
            return l.hasPrefix("etilqs") || l.hasPrefix("fmf_") || l.hasSuffix(".db") || l.contains("sqlite")
                || l.hasSuffix("-journal") || l.hasSuffix("-shm") || l.hasSuffix("-wal")
        })
    }

    @Test func readPipelineLeavesNoPlaintextArtifacts() async throws {
        let desktopCopy = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/fmf_debug.db").path
        let desktopBefore = FileManager.default.fileExists(atPath: desktopCopy)
        let tmpBefore = suspiciousTempEntries()

        let fx = try SQLiteFixture()
        for v in 1...4 { try fx.commitVersion(v) }
        let files = try EncryptedFixtureFiles()
        let reader = DatabaseReader()
        try files.write(try fx.snapshot())
        for _ in 0..<3 { _ = try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath) }
        // error paths must not leave anything behind either
        try files.write(try fx.snapshot(), mode: .neither)
        _ = try? await DatabaseReader().readFriends(keyPath: files.keyPath, customDBPath: files.dbPath)
        try files.write(try fx.snapshot()) { b in b[0] = 0 }
        _ = try? await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath)

        let inFixture = Set(try FileManager.default.contentsOfDirectory(atPath: files.dir.path))
        #expect(inFixture == ["LocalStorage.db", "LocalStorage.db-wal", "test.key"], "no copies, journals or -shm files")
        #expect(suspiciousTempEntries().subtracting(tmpBefore).isEmpty, "no SQLite/plaintext temp files")
        #expect(FileManager.default.fileExists(atPath: desktopCopy) == desktopBefore, "no Desktop debug copy")
    }

    @Test func privateFilesAreOwnerOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fmf-priv-\(UUID().uuidString)/nested")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let f = dir.appendingPathComponent("settings.json")
        try SecureFiles.writePrivate(Data("{}".utf8), to: f)
        #expect(SecureFiles.permissions(dir.path) == 0o700)
        #expect(SecureFiles.permissions(f.path) == 0o600)
        let log = dir.appendingPathComponent("app.log")
        SecureFiles.appendPrivate(Data("a\n".utf8), to: log)
        SecureFiles.appendPrivate(Data("b\n".utf8), to: log)
        #expect(SecureFiles.permissions(log.path) == 0o600)
        #expect(try String(contentsOf: log, encoding: .utf8) == "a\nb\n")
    }

    @Test func keyFileLocationWarnings() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("fmf-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let desktopKey = home.appendingPathComponent("Desktop/LocalStorage.key")
        try FileManager.default.createDirectory(at: desktopKey.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 32).write(to: desktopKey)
        chmod(desktopKey.path, 0o644)
        let w = KeyFileSafety.warnings(for: desktopKey.path, home: home.path)
        #expect(w.count == 2)
        #expect(w.contains { $0.contains("~/Desktop") })
        #expect(w.contains { $0.contains("644") })

        let safeKey = home.appendingPathComponent("Library/Application Support/FollowMyFriendsOpt/LocalStorage.key")
        try FileManager.default.createDirectory(at: safeKey.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 32).write(to: safeKey)
        chmod(safeKey.path, 0o600)
        #expect(KeyFileSafety.warnings(for: safeKey.path, home: home.path).isEmpty)
        // advisory only: nothing was moved or modified
        #expect(SecureFiles.permissions(desktopKey.path) == 0o644)
    }

    // MARK: source audits (fail the build if a regression is reintroduced)

    private func appSources() throws -> [(name: String, text: String)] {
        let e = FileManager.default.enumerator(at: Self.sourceRoot, includingPropertiesForKeys: nil)!
        var out: [(String, String)] = []
        for case let u as URL in e where u.pathExtension == "swift" {
            out.append((u.lastPathComponent, try String(contentsOf: u, encoding: .utf8)))
        }
        return out
    }

    @Test func noPlaintextExportCodePaths() throws {
        let src = try appSources()
        #expect(src.count > 20)
        for (name, text) in src {
            #expect(!text.contains("fmf_debug"), "\(name)")
            #expect(!text.contains("copyItem("), "\(name)")
            #expect(!text.contains("NSTemporaryDirectory"), "\(name)")
            #expect(!text.contains("temporaryDirectory"), "\(name)")
            if text.contains(".write(to:") {
                #expect(["SecureFiles.swift", "LogView.swift"].contains(name), "unexpected file write in \(name)")
            }
        }
    }

    @Test func logLinesNeverInterpolateSensitiveValues() throws {
        let forbidden = ["latitude", "longitude", "password", "mqttUsername", "identifier", "keyData", "base64", "username", "displayName"]
        let interpolation = try Regex(#"\\\(([^()]*(\([^()]*\))?[^()]*)\)"#)
        for (name, text) in try appSources() {
            for line in text.split(separator: "\n") where line.contains("addLog(") || line.contains("log(.") || line.contains("onLog?(") {
                for m in line.matches(of: interpolation) {
                    let expr = String(line[m.range]).lowercased()
                    for f in forbidden where expr.contains(f.lowercased()) {
                        Issue.record("\(name): log line interpolates '\(f)': \(line.trimmingCharacters(in: .whitespaces))")
                    }
                }
            }
        }
    }
}
