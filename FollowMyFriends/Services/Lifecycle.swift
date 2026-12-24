import Foundation

/// Persisted tracking intent, so tracking can (opt-in) resume after a relaunch or a crash.
/// Owner-only file; contains no personal data.
struct TrackingStateStore {
    struct State: Codable, Equatable { var wasTracking: Bool; var changedAt: Date }
    let url: URL
    /// Resume needs ALL THREE to affirm "was tracking": the state file, a marker file whose mere
    /// PRESENCE authorises resume, and a UserDefaults flag. A Stop rewrites the state, deletes
    /// the marker and clears the flag — any one success blocks resume (fail closed).
    let defaults: UserDefaults
    static let defaultsKey = "fmf.trackingIntent.wasTracking"
    var markerURL: URL { url.deletingLastPathComponent().appendingPathComponent("resume.allowed") }

    init(url: URL, defaults: UserDefaults = .standard) { self.url = url; self.defaults = defaults }

    func load() -> State? {
        let notTracking = State(wasTracking: false, changedAt: .distantPast)
        guard defaults.bool(forKey: Self.defaultsKey),
              FileManager.default.fileExists(atPath: markerURL.path),
              let d = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(State.self, from: d) else { return notTracking }
        return s
    }

    /// Returns false if no VERIFIABLE (file) store could record the new intent.
    @discardableResult
    func save(wasTracking: Bool, at: Date = Date()) -> Bool {
        defaults.set(wasTracking, forKey: Self.defaultsKey)          // best effort, not relied on alone
        var fileOK = false
        if let d = try? JSONEncoder().encode(State(wasTracking: wasTracking, changedAt: at)) {
            fileOK = (try? SecureFiles.writePrivate(d, to: url)) != nil
        }
        let markerOK: Bool
        if wasTracking {
            markerOK = (try? SecureFiles.writePrivate(Data(), to: markerURL)) != nil
            return fileOK && markerOK                                 // resume needs both anyway
        }
        try? FileManager.default.removeItem(at: markerURL)
        markerOK = !FileManager.default.fileExists(atPath: markerURL.path)
        if !fileOK { try? FileManager.default.removeItem(at: url) }
        return fileOK || markerOK || !FileManager.default.fileExists(atPath: url.path)
    }
}

enum TrackingResumePolicy {
    /// Resume only if the owner opted in, tracking was ON when the app last quit (or crashed),
    /// and the key is valid. A deliberate Stop Tracking records `wasTracking = false`.
    static func shouldResume(optIn: Bool, state: TrackingStateStore.State?, keyVerified: Bool) -> Bool {
        optIn && keyVerified && (state?.wasTracking ?? false)
    }
}

/// Size-based rotation for the app log: app.log → app.log.1 (one previous generation kept,
/// owner-only). Bounds disk use; logs contain no coordinates or identifiers.
enum LogRotation {
    static let maxBytes: Int64 = 5 * 1024 * 1024

    /// Returns false if the file would exceed the limit and could not be rotated — the caller
    /// must then NOT append (bounded even when the filesystem refuses the rotation).
    @discardableResult
    static func rotateIfNeeded(_ url: URL, maxBytes: Int64 = LogRotation.maxBytes, incoming: Int = 0) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64, size + Int64(incoming) > maxBytes else { return true }
        let old = url.appendingPathExtension("1")
        if FileManager.default.fileExists(atPath: old.path) {
            guard (try? FileManager.default.removeItem(at: old)) != nil else { return false }
        }
        guard (try? FileManager.default.moveItem(at: url, to: old)) != nil else { return false }
        chmod(old.path, 0o600)
        return true
    }
}

// MARK: - Diagnostics (content-free, safe to copy and share)

enum AccessProbe {
    enum Result: String, Sendable { case readable = "readable", denied = "denied (Full Disk Access needed?)", missing = "missing" }

    /// Can this process open `path` for reading? Opens read-only and closes WITHOUT reading.
    static func check(_ path: String) -> Result {
        guard FileManager.default.fileExists(atPath: path) || access(path, F_OK) == 0 else {
            return errno == EPERM || errno == EACCES ? .denied : .missing
        }
        let fd = open(path, O_RDONLY)
        if fd >= 0 { close(fd); return .readable }
        return errno == ENOENT ? .missing : .denied
    }
}

struct DiagnosticsInput: Sendable {
    var appVersion: String
    var osVersion: String
    var strategy: String
    var adaptive: Bool
    var pollMin: Int, pollWait: Int, randomize: Bool
    var isTracking: Bool
    var trackedActive: Int, trackedTotal: Int
    var dbAccess: AccessProbe.Result
    var walAccess: AccessProbe.Result
    var lastScanSummary: String?
    var readStats: String
    var watcherStats: String
    var mqttState: String
    var launches: Int, floorDeferrals: Int, launchesLastHour: Int
    var ledgerState: String
    var keyWarnings: Int
}

enum DiagnosticsReport {
    /// Counts, states and settings only — no names, identifiers, coordinates, paths or keys.
    static func make(_ d: DiagnosticsInput) -> String {
        """
        FollowMyFriendsOpt diagnostics
        app: \(d.appVersion) | macOS: \(d.osVersion)
        strategy: \(d.strategy) | adaptive: \(d.adaptive) | interval: \(d.pollMin)s wait: \(d.pollWait)s randomize: \(d.randomize)
        tracking: \(d.isTracking) | people: \(d.trackedActive) active / \(d.trackedTotal)
        database: \(d.dbAccess.rawValue) | WAL: \(d.walAccess.rawValue)
        last WAL scan: \(d.lastScanSummary ?? "-")
        reads: \(d.readStats)
        watcher: \(d.watcherStats)
        MQTT: \(d.mqttState)
        launches: \(d.launches) (floor/budget deferrals \(d.floorDeferrals), last hour \(d.launchesLastHour)) | ledger: \(d.ledgerState)
        key-file warnings: \(d.keyWarnings)
        """
    }
}
