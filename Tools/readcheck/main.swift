import Foundation

// readcheck --db <LocalStorage.db path> --key <key file path>
// Read-only end-to-end check of the production reader; aggregates only. See ReadCheck.swift.
var db = "", key = ""
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--db": db = it.next() ?? ""
    case "--key": key = it.next() ?? ""
    default: FileHandle.standardError.write(Data("unknown argument\n".utf8)); exit(2)
    }
}
guard !db.isEmpty, !key.isEmpty else { FileHandle.standardError.write(Data("usage: readcheck --db PATH --key PATH\n".utf8)); exit(2) }
let report = await ReadCheck.run(dbPath: db, keyPath: key)
print("readcheck (read-only; aggregates only)")
report.lines.forEach { print($0) }
exit(report.passed ? 0 : 1)
