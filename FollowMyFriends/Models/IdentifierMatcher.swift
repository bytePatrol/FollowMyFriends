import Foundation

/// Matches a Find My handle (Apple stores phones as E.164, e.g. "+15551234567",
/// and emails as typed) against the identifier the user entered ("(555) 123-4567",
/// "+1 555 123 4567", "Name@Example.com").
enum IdentifierMatcher {
    static func normalize(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("@") { return t.lowercased() }
        let digits = t.filter(\.isNumber)
        guard !digits.isEmpty else { return t.lowercased() }
        return t.hasPrefix("+") ? "+" + digits : digits
    }

    static func matches(_ handle: String, _ entered: String) -> Bool {
        let a = normalize(handle), b = normalize(entered)
        if a == b { return !a.isEmpty }
        // Phone entered without country code: match the national number exactly
        // (at least 9 digits) against an E.164 handle.
        guard !a.contains("@"), !b.contains("@") else { return false }
        let da = a.filter(\.isNumber), db = b.filter(\.isNumber)
        guard da.count >= 9, db.count >= 9 else { return false }
        if a.hasPrefix("+") && !b.hasPrefix("+") { return da.hasSuffix(db) && da.count - db.count <= 3 }
        if b.hasPrefix("+") && !a.hasPrefix("+") { return db.hasSuffix(da) && db.count - da.count <= 3 }
        return false
    }
}

/// Thread-safe holder for the paths the background reader uses.
final class ReadPaths: @unchecked Sendable {
    struct Paths: Sendable, Equatable { var keyFilePath: String; var customDBPath: String }
    private let lock = NSLock()
    private var value: Paths

    init(keyFilePath: String, customDBPath: String) {
        value = Paths(keyFilePath: keyFilePath, customDBPath: customDBPath)
    }

    var current: Paths { lock.lock(); defer { lock.unlock() }; return value }

    /// Returns true if the paths changed.
    func update(keyFilePath: String, customDBPath: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let new = Paths(keyFilePath: keyFilePath, customDBPath: customDBPath)
        guard new != value else { return false }
        value = new
        return true
    }
}

extension IdentifierMatcher {
    enum Match<T> { case found(T), none, ambiguous(Int) }

    /// Exact normalized matches win; otherwise a national-number suffix match is used only
    /// if it is UNIQUE. Two candidate handles (e.g. the same national number under
    /// different country codes) → `.ambiguous`, never an arbitrary choice.
    static func find<T>(_ entered: String, in items: [T], handle: (T) -> String,
                        recordKey: (T) -> String = { _ in "" }) -> Match<T> {
        let n = normalize(entered)
        guard !n.isEmpty else { return .none }
        let exact = items.filter { normalize(handle($0)) == n }
        if let first = exact.first {
            // Several rows for the same handle: only unambiguous if they are the same record.
            return Set(exact.map(recordKey)).count == 1 ? .found(first) : .ambiguous(exact.count)
        }
        let loose = items.filter { matches(handle($0), entered) }
        switch loose.count {
        case 0: return .none
        case 1: return .found(loose[0])
        default: return .ambiguous(loose.count)
        }
    }
}

extension TrackedPerson {
    /// Label for LOG lines: the user's chosen name, or a neutral tag — never the phone
    /// number / email that `displayName` falls back to.
    var logLabel: String {
        name.isEmpty ? "Person \(id.uuidString.prefix(4))" : name
    }
}
