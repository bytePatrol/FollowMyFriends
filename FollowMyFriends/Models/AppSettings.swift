import Foundation

/// How a scheduled poll forces fresh data into the WAL.
enum RefreshStrategy: String, Codable, CaseIterable, Sendable, Identifiable {
    case passive          // never launch anything — rely on findmylocateagent + WAL watcher
    case scheduledLaunch  // E3-validated: hidden Find My launch on EVERY scheduled poll
    case launchApp        // launch Find My only when data is stale (raw value kept for compatibility)
    // `kickstart` (restarting findmylocateagent) was removed in Phase 2; saved settings that
    // still say "kickstart" decode as `.passive` (see AppSettings.init(from:)).

    var id: String { rawValue }

    var title: String {
        switch self {
        case .passive:         return "Passive"
        case .scheduledLaunch: return "Scheduled launch"
        case .launchApp:       return "Launch when stale"
        }
    }
}

struct AppSettings: Codable, Sendable {
    // MQTT
    var mqttHost: String = ""            // empty = MQTT disabled; also the value of every fallback (undecodable file)
    var mqttPort: Int = 1883
    var mqttUsername: String = ""
    var mqttTopicPrefix: String = "homeassistant/device_tracker/"

    // Polling — defaults raised: with the WAL watcher doing the real work, the
    // scheduled tick is only a safety-net read, not an aggressive forced refresh.
    var pollIntervalMin: Int = 300
    var pollIntervalMax: Int = 900
    var randomizeInterval: Bool = true
    var findMyWaitSeconds: Int = 15
    var manualRefreshThrottleSeconds: Int = 60

    // Refresh strategy
    var refreshStrategy: RefreshStrategy = .passive
    var passiveStalenessMinutes: Int = 25   // launchApp: only trigger if no fix in this long

    // Power: hold an App Nap activity while tracking (always); optionally also keep the Mac
    // from idle-sleeping while tracking (off by default — a system-wide effect).
    var keepMacAwakeWhileTracking: Bool = false

    // Adaptive refresh (launching strategies only; off by default)
    var adaptiveRefreshEnabled: Bool = false
    var fastIntervalSeconds: Int = 45       // delay after a poll while fast (E3: ≈60 s cycle)
    var slowIntervalSeconds: Int = 300      // delay after a poll while stationary
    var fastSessionMaxMinutes: Int = 30     // movement-triggered fast mode cap…
    var fastCooldownMinutes: Int = 15       // …followed by at least this long in slow mode
    var maxLaunchesPerHour: Int = 60        // across all modes, manual refresh included
    var freshWindowMinutes: Int = 15        // "Fresh for N min" button

    // Night Mode
    var nightModeEnabled: Bool = false
    var nightModeStart: String = "23:00"   // HH:mm
    var nightModeEnd: String = "07:00"     // HH:mm

    // Key File
    var keyFilePath: String = ""

    // User-selected FindMy database path (bypasses TCC via NSOpenPanel user intent)
    var customDBPath: String = ""
    var dbBookmarkData: Data?

    // Application
    var launchAtStartup: Bool = false
    /// Resume tracking automatically after a relaunch or crash if it was on (off by default).
    var resumeTrackingOnLaunch: Bool = false
    /// Settings schema version (2 = Phase 4). Older files decode tolerantly and are re-stamped.
    var settingsVersion: Int = AppSettings.currentVersion
    static let currentVersion = 2
    /// Set when the file was written by a NEWER release: it is used read-only and never
    /// overwritten (unknown fields would otherwise be lost). Not persisted.
    var isFromNewerVersion: Bool = false
    var showInDock: Bool = true

    // Tracked People
    var trackedPeople: [TrackedPerson] = []

    // MARK: - Persistence paths

    /// This build stores its own state under a distinct folder so it never
    /// reads or writes the original app's settings file.
    static var settingsURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support.appendingPathComponent("FollowMyFriendsOpt").appendingPathComponent("settings.json")
    }

    /// The ORIGINAL app's settings file — read only, used once to seed this build.
    private static var originalSettingsURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support
            .appendingPathComponent("FollowMyFriends")
            .appendingPathComponent("settings.json")
    }

    /// Upgrade decoded settings to the current schema. Seeding from the ORIGINAL app starts in
    /// the safe Passive strategy with every opt-in feature off; nothing in the original's file
    /// is ever written.
    static func migrated(_ s: AppSettings, fromOriginalApp: Bool = false) -> AppSettings {
        var m = s
        if fromOriginalApp {                     // safety overrides first, whatever the version
            m.launchAtStartup = false            // login item: only ever by the owner's toggle here
            m.refreshStrategy = .passive
            m.adaptiveRefreshEnabled = false
            m.resumeTrackingOnLaunch = false
            m.keepMacAwakeWhileTracking = false
        }
        // Read-only protection is for THIS app's own file only. A seed from the original app is
        // copied into this app's separate file (the original is never written), so it saves.
        if !fromOriginalApp, m.settingsVersion > currentVersion {
            m.isFromNewerVersion = true          // keep its version; save() refuses to overwrite
            return m
        }
        m.settingsVersion = currentVersion
        return m
    }

    /// The schema version recorded in a settings file, read WITHOUT decoding the full schema
    /// (so a newer release's file is recognised even if it no longer decodes here).
    /// nil = the file is not a readable JSON object (version unknown).
    static func peekVersion(_ data: Data) -> Int? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (obj["settingsVersion"] as? Int) ?? 1
    }

    static func load() -> AppSettings {
        // 1. This build's own settings. A file that is newer, or whose version cannot be read,
        //    is never overwritten: it is used read-only (defaults if it does not decode).
        if let data = try? Data(contentsOf: settingsURL) {
            let version = peekVersion(data)
            if let settings = try? JSONDecoder().decode(AppSettings.self, from: data), let v = version, v <= currentVersion {
                return migrated(settings)
            }
            var readOnly = (try? JSONDecoder().decode(AppSettings.self, from: data)) ?? AppSettings()
            readOnly.isFromNewerVersion = true
            if let v = version { readOnly.settingsVersion = v }
            return readOnly
        }
        // 2. First run: seed from the original app's settings (read-only copy), so
        //    MQTT config, key path and tracked people carry over automatically.
        if let seedData = try? Data(contentsOf: originalSettingsURL),
           let seeded = try? JSONDecoder().decode(AppSettings.self, from: seedData) {
            return migrated(seeded, fromOriginalApp: true)
        }
        // 3. Fresh defaults.
        var defaults = AppSettings()
        defaults.keyFilePath = FindMyDecryptor.autoDetectKeyPath() ?? ""
        return defaults
    }

    /// Owner-only (dir 0700, file 0600): contains tracked people's identifiers and MQTT config.
    /// Writes ONLY this build's own file — never the original app's settings.
    func save() {
        guard !isFromNewerVersion else { return }     // never downgrade a newer release's settings
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? SecureFiles.writePrivate(data, to: AppSettings.settingsURL)
        }
    }
}

// MARK: - Tolerant decoding
//
// A custom `init(from:)` (declared in an extension so the memberwise initialiser
// is preserved) decodes every field with `decodeIfPresent`, falling back to the
// property default. This lets an OLD settings.json — written by the original app
// and missing the new keys — decode cleanly instead of resetting everything.

extension AppSettings {
    enum CodingKeys: String, CodingKey {
        case mqttHost, mqttPort, mqttUsername, mqttTopicPrefix
        case pollIntervalMin, pollIntervalMax, randomizeInterval, findMyWaitSeconds, manualRefreshThrottleSeconds
        case refreshStrategy, passiveStalenessMinutes, keepMacAwakeWhileTracking
        case adaptiveRefreshEnabled, fastIntervalSeconds, slowIntervalSeconds, fastSessionMaxMinutes
        case fastCooldownMinutes, maxLaunchesPerHour, freshWindowMinutes
        case nightModeEnabled, nightModeStart, nightModeEnd
        case keyFilePath, customDBPath, dbBookmarkData
        case launchAtStartup, showInDock, trackedPeople, resumeTrackingOnLaunch, settingsVersion
    }

    init(from decoder: any Decoder) throws {
        var s = AppSettings()   // start from defaults
        let c = try decoder.container(keyedBy: CodingKeys.self)

        s.mqttHost        = try c.decodeIfPresent(String.self, forKey: .mqttHost)        ?? s.mqttHost
        s.mqttPort        = try c.decodeIfPresent(Int.self,    forKey: .mqttPort)        ?? s.mqttPort
        s.mqttUsername    = try c.decodeIfPresent(String.self, forKey: .mqttUsername)    ?? s.mqttUsername
        s.mqttTopicPrefix = try c.decodeIfPresent(String.self, forKey: .mqttTopicPrefix) ?? s.mqttTopicPrefix

        s.pollIntervalMin             = try c.decodeIfPresent(Int.self,  forKey: .pollIntervalMin)             ?? s.pollIntervalMin
        s.pollIntervalMax             = try c.decodeIfPresent(Int.self,  forKey: .pollIntervalMax)             ?? s.pollIntervalMax
        s.randomizeInterval           = try c.decodeIfPresent(Bool.self, forKey: .randomizeInterval)           ?? s.randomizeInterval
        s.findMyWaitSeconds           = try c.decodeIfPresent(Int.self,  forKey: .findMyWaitSeconds)           ?? s.findMyWaitSeconds
        s.manualRefreshThrottleSeconds = try c.decodeIfPresent(Int.self, forKey: .manualRefreshThrottleSeconds) ?? s.manualRefreshThrottleSeconds

        if let raw = try? c.decodeIfPresent(String.self, forKey: .refreshStrategy) {
            // Removed strategies (e.g. "kickstart") fall back to the safe default.
            s.refreshStrategy = RefreshStrategy(rawValue: raw) ?? .passive
        }
        s.keepMacAwakeWhileTracking = try c.decodeIfPresent(Bool.self, forKey: .keepMacAwakeWhileTracking) ?? s.keepMacAwakeWhileTracking
        s.adaptiveRefreshEnabled = try c.decodeIfPresent(Bool.self, forKey: .adaptiveRefreshEnabled) ?? s.adaptiveRefreshEnabled
        s.fastIntervalSeconds   = try c.decodeIfPresent(Int.self, forKey: .fastIntervalSeconds)   ?? s.fastIntervalSeconds
        s.slowIntervalSeconds   = try c.decodeIfPresent(Int.self, forKey: .slowIntervalSeconds)   ?? s.slowIntervalSeconds
        s.fastSessionMaxMinutes = try c.decodeIfPresent(Int.self, forKey: .fastSessionMaxMinutes) ?? s.fastSessionMaxMinutes
        s.fastCooldownMinutes   = try c.decodeIfPresent(Int.self, forKey: .fastCooldownMinutes)   ?? s.fastCooldownMinutes
        s.maxLaunchesPerHour    = try c.decodeIfPresent(Int.self, forKey: .maxLaunchesPerHour)    ?? s.maxLaunchesPerHour
        s.freshWindowMinutes    = try c.decodeIfPresent(Int.self, forKey: .freshWindowMinutes)    ?? s.freshWindowMinutes
        s.passiveStalenessMinutes = try c.decodeIfPresent(Int.self, forKey: .passiveStalenessMinutes) ?? s.passiveStalenessMinutes

        s.nightModeEnabled = try c.decodeIfPresent(Bool.self,   forKey: .nightModeEnabled) ?? s.nightModeEnabled
        s.nightModeStart   = try c.decodeIfPresent(String.self, forKey: .nightModeStart)   ?? s.nightModeStart
        s.nightModeEnd     = try c.decodeIfPresent(String.self, forKey: .nightModeEnd)     ?? s.nightModeEnd

        s.keyFilePath   = try c.decodeIfPresent(String.self, forKey: .keyFilePath)   ?? s.keyFilePath
        s.customDBPath  = try c.decodeIfPresent(String.self, forKey: .customDBPath)  ?? s.customDBPath
        s.dbBookmarkData = try c.decodeIfPresent(Data.self,  forKey: .dbBookmarkData) ?? s.dbBookmarkData

        s.launchAtStartup = try c.decodeIfPresent(Bool.self, forKey: .launchAtStartup) ?? s.launchAtStartup
        s.resumeTrackingOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .resumeTrackingOnLaunch) ?? s.resumeTrackingOnLaunch
        // Files without a version (the original app, or Optimized ≤ Phase 3) are version 1.
        s.settingsVersion = try c.decodeIfPresent(Int.self, forKey: .settingsVersion) ?? 1
        s.showInDock      = try c.decodeIfPresent(Bool.self, forKey: .showInDock)      ?? s.showInDock
        s.trackedPeople   = try c.decodeIfPresent([TrackedPerson].self, forKey: .trackedPeople) ?? s.trackedPeople

        self = s
    }
}

extension AppSettings {
    /// The login-item setting mirrors the system's actual registration (SMAppService).
    func withLoginItemStatus(registered: Bool) -> AppSettings {
        var s = self
        s.launchAtStartup = registered
        return s
    }
}
