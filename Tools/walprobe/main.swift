import Foundation

// walprobe --db <LocalStorage.db path> --key <key file path>
// Read-only; prints counts and reasons only. See WALProbe.swift.
var db = "", key = ""
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--db": db = it.next() ?? ""
    case "--key": key = it.next() ?? ""
    default: FileHandle.standardError.write(Data("unknown argument\n".utf8)); exit(2)
    }
}
guard !db.isEmpty, !key.isEmpty else { FileHandle.standardError.write(Data("usage: walprobe --db PATH --key PATH\n".utf8)); exit(2) }
let report = WALProbe.run(dbPath: db, keyPath: key)
print("walprobe (read-only; counts and reasons only)")
report.lines.forEach { print($0) }
exit(report.verdict == .verifiedCiphertext || report.verdict == .verifiedPlaintext ? 0 : 1)
