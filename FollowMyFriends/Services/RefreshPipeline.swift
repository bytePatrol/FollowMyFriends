import Foundation
import Observation

// MARK: - Refresh policy (pure)

/// Decides, per scheduled poll, whether to trigger Find My before reading.
///
///  • passive          — never launches; reads whatever the agent writes on its own.
///  • scheduledLaunch  — the E3-validated mechanism: a hidden Find My launch on EVERY poll
///                       (no staleness gate). With pollIntervalMin 45 s, wait 15 s and
///                       randomisation off this reproduces E3's ≈61 s cycle.
///  • launchApp        — "launch when stale": launches only if the newest source fix of an
///                       active person is older than `passiveStalenessMinutes`.
enum RefreshPolicy {
    /// Request-rate floor for any launching strategy (E3's validated minimum).
    static let minimumLaunchInterval = 45
    static let waitRange = 5...30

    enum Decision: Equatable, Sendable {
        case readOnly(String)
        case launch(String)
    }

    static func decide(strategy: RefreshStrategy, secondsSinceNewestFix: Int, stalenessLimitSeconds: Int) -> Decision {
        switch strategy {
        case .passive:
            return .readOnly("passive")
        case .scheduledLaunch:
            return .launch("scheduled")
        case .launchApp:
            if secondsSinceNewestFix >= stalenessLimitSeconds {
                return .launch(secondsSinceNewestFix == Int.max ? "no fix yet" : "data \(secondsSinceNewestFix / 60)m stale")
            }
            return .readOnly("data fresh (\(secondsSinceNewestFix / 60)m)")
        }
    }

    /// Clamp settings so no strategy that launches Find My can poll faster than the
    /// validated floor, and the Find My wait stays in range. Passive is unaffected.
    static func sanitized(_ s: AppSettings) -> AppSettings {
        var t = s
        t.findMyWaitSeconds = min(max(t.findMyWaitSeconds, waitRange.lowerBound), waitRange.upperBound)
        if t.refreshStrategy != .passive {
            t.pollIntervalMin = max(t.pollIntervalMin, minimumLaunchInterval)
            t.pollIntervalMax = max(t.pollIntervalMax, t.pollIntervalMin)
        }
        t.fastIntervalSeconds = max(t.fastIntervalSeconds, minimumLaunchInterval)
        t.slowIntervalSeconds = max(t.slowIntervalSeconds, t.fastIntervalSeconds)
        t.fastSessionMaxMinutes = min(max(t.fastSessionMaxMinutes, 1), 240)
        t.fastCooldownMinutes = min(max(t.fastCooldownMinutes, 1), 240)
        t.maxLaunchesPerHour = min(max(t.maxLaunchesPerHour, 1), 3600 / minimumLaunchInterval)
        t.freshWindowMinutes = min(max(t.freshWindowMinutes, 1), AdaptiveRefreshController.maxFreshWindowMinutes)
        return t
    }

    /// The E3 configuration (≈61 s cycle: 45 s after completion + 15 s Find My wait + read).
    static func applyE3Preset(_ s: inout AppSettings) {
        s.refreshStrategy = .scheduledLaunch
        s.pollIntervalMin = 45
        s.pollIntervalMax = max(s.pollIntervalMax, 45)
        s.randomizeInterval = false
        s.findMyWaitSeconds = 15
    }
}

// MARK: - Launcher abstraction

enum LaunchOutcome: Equatable, Sendable {
    case launched
    case userInstanceRunning      // a Find My we did not start was ALREADY open: no launch attempted
    case notOwned                 // we opened Find My but could not (yet) prove ownership: not terminated now
    case notAttempted(String)     // gave up BEFORE opening Find My (no location request was made)
    case failed(String)           // an open was attempted (or may have been) but did not complete
}

@MainActor
protocol FindMyLaunching: AnyObject {
    /// Launch hidden and wait; returns while the launched instance is still alive.
    func triggerRefresh(waitSeconds: Int) async -> LaunchOutcome
    /// The poll's read finished: quit the launched instance shortly after.
    func releaseAfterRead()
    /// Stop Tracking / quit: invalidate in-flight launches and quit the owned instance.
    func cancelSession()
}

// MARK: - Poll pipeline

/// One scheduled poll: policy → (optional) hidden launch → coordinated read.
/// The scheduler guarantees polls never overlap; the coordinator guarantees the read
/// is never dropped by a concurrent WAL read (the E3 107-s defect).
@MainActor
@Observable
final class PollPipeline {
    private let launcher: any FindMyLaunching
    private let requestRead: @MainActor () async -> Void
    private let freshness: @MainActor () -> Int
    private let settings: @MainActor () -> AppSettings
    private let log: @MainActor (LogEntry.Level, String) -> Void
    private let sessionID: @MainActor () -> Int
    /// Monotonic seconds since boot (CLOCK_MONOTONIC on macOS: counts sleep, unaffected by
    /// wall-clock changes, and comparable across processes within one boot).
    private let now: @MainActor () -> Double
    nonisolated static func monotonicSeconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9
    }

    private(set) var polls = 0
    private(set) var launches = 0
    private(set) var floorDeferrals = 0
    private(set) var lastDecision: RefreshPolicy.Decision?
    /// Monotonic time of the last launch ATTEMPT (any outcome except "user's Find My open"),
    /// kept across tracking sessions — the 45 s floor applies to every entry point
    /// (scheduled, manual, after Stop/Start), including launches interrupted by Stop.
    private(set) var lastLaunchAt: Double?
    /// Launches prevented by an open Find My for this long are reported (log + dashboard), so
    /// refreshing never stops silently.
    nonisolated static let blockedWarningAfter: Double = 15 * 60
    nonisolated static let blockedWarningRepeat: Double = 6 * 3600
    private var blockedSince: Double?
    private var lastBlockedWarning: Double?
    private(set) var isRefreshBlocked = false
    /// Extra launch veto (e.g. the adaptive hourly budget); returns a reason to block.
    private let launchGate: @MainActor () -> String?
    /// Records (persists) a launch slot BEFORE opening Find My. Returns nil if the slot could
    /// not be durably recorded (→ no launch), else a settle closure: settle(true) marks the
    /// attempt complete (floor from completion), settle(false) refunds it (no open attempted).
    private let reserveLaunch: @MainActor () -> (@MainActor (Bool) -> Void)?
    /// An explicit, bounded freshness window forces a launch for launching strategies.
    private let explicitFreshness: @MainActor () -> Bool

    init(launcher: any FindMyLaunching,
         requestRead: @escaping @MainActor () async -> Void,
         freshness: @escaping @MainActor () -> Int,
         settings: @escaping @MainActor () -> AppSettings,
         log: @escaping @MainActor (LogEntry.Level, String) -> Void,
         sessionID: @escaping @MainActor () -> Int = { 0 },
         now: @escaping @MainActor () -> Double = { PollPipeline.monotonicSeconds() },
         launchGate: @escaping @MainActor () -> String? = { nil },
         reserveLaunch: @escaping @MainActor () -> (@MainActor (Bool) -> Void)? = { { _ in } },
         explicitFreshness: @escaping @MainActor () -> Bool = { false }) {
        self.launchGate = launchGate
        self.reserveLaunch = reserveLaunch
        self.explicitFreshness = explicitFreshness
        self.launcher = launcher
        self.requestRead = requestRead
        self.freshness = freshness
        self.settings = settings
        self.log = log
        self.sessionID = sessionID
        self.now = now
    }

    /// Restore the floor from a previous run: the last attempt happened `age` seconds ago.
    func restoreLastLaunch(age: TimeInterval) {
        let t = now() - max(0, age)
        lastLaunchAt = max(lastLaunchAt ?? t, t)
    }

    /// Forget the blocked state (launch possible again, Passive strategy, or tracking stopped).
    func clearBlocked() {
        if isRefreshBlocked { log(.info, "Find My refreshes are no longer blocked") }
        blockedSince = nil; lastBlockedWarning = nil
        isRefreshBlocked = false
    }

    private func noteBlocked() {
        let t = now()
        let since = blockedSince ?? t
        blockedSince = since
        guard t - since >= Self.blockedWarningAfter else { return }
        isRefreshBlocked = true
        if let last = lastBlockedWarning, t - last < Self.blockedWarningRepeat { return }
        lastBlockedWarning = t
        log(.warn, "Refreshes have been blocked for \(Int(t - since) / 60) min because Find My is open — quit Find My to resume")
    }

    func runPoll() async {
        polls += 1
        let session = sessionID()
        let s = RefreshPolicy.sanitized(settings())
        var d = RefreshPolicy.decide(strategy: s.refreshStrategy, secondsSinceNewestFix: freshness(),
                                     stalenessLimitSeconds: s.passiveStalenessMinutes * 60)
        if s.refreshStrategy != .passive, explicitFreshness() { d = .launch("freshness window") }
        if case .launch = d, let last = lastLaunchAt, now() - last < Double(RefreshPolicy.minimumLaunchInterval) {
            floorDeferrals += 1
            d = .readOnly("last launch \(Int(now() - last))s ago — \(RefreshPolicy.minimumLaunchInterval)s floor")
        }
        if case .launch = d, let veto = launchGate() {
            floorDeferrals += 1
            d = .readOnly(veto)
        }
        lastDecision = d
        if s.refreshStrategy == .passive { clearBlocked() }
        var launched = false
        switch d {
        case .readOnly(let why):
            log(.findmy, "Poll (\(why)): reading current WAL state")
        case .launch(let why):
            guard let settle = reserveLaunch() else {   // counted even if the app quits mid-launch
                log(.error, "Could not record the launch in the launch ledger — not launching Find My")
                guard sessionID() == session else { return }
                await requestRead()
                return
            }
            log(.findmy, "Poll (\(why)): launching Find My hidden…")
            let outcome = await launcher.triggerRefresh(waitSeconds: s.findMyWaitSeconds)
            // The floor is measured from trigger COMPLETION for every outcome that may have
            // opened Find My (conservative: never earlier than the actual open).
            switch outcome {
            case .userInstanceRunning, .notAttempted: settle(false)
            default: lastLaunchAt = now(); settle(true)
            }
            switch outcome {
            case .launched: launches += 1; launched = true; clearBlocked()
            case .userInstanceRunning: log(.findmy, "Find My is already open (not started by this app) — reading without launching")
                if sessionID() == session { noteBlocked() }
            case .notOwned: log(.findmy, "Find My opened, but it is not confirmed as this app's — leaving it open for now")
            case .notAttempted(let msg):
                log(.warn, "Find My not launched: \(msg)")
                if sessionID() == session { noteBlocked() }
            case .failed(let msg): log(.warn, "Find My launch not completed: \(msg)")
            }
        }
        // Stopped or restarted meanwhile: no read into a later session.
        guard sessionID() == session else { return }
        await requestRead()
        if launched { launcher.releaseAfterRead() }   // quit ~3 s AFTER the read, not before it
    }
}

// MARK: - Location processing (pure; AppState applies the result)

struct LocationProcessingResult {
    var people: [TrackedPerson]
    var messages: [OutboundMessage] = []
    var logs: [(LogEntry.Level, String)] = []
    /// (person before update, new location) — for arrival/departure notifications.
    var locationEvents: [(TrackedPerson, LocationUpdate)] = []
    var availableIdentifiers: [String] = []
}

enum LocationProcessor {
    /// Match records to tracked people, update their locations, and plan HA messages.
    /// Publishing only happens while tracking AND for active people (unchanged gate).
    static func apply(records: [FriendRecord], people: [TrackedPerson], isTracking: Bool,
                      publishStates: inout [UUID: PersonPublishState], now: Date,
                      config: HAPublishConfig) -> LocationProcessingResult {
        var r = LocationProcessingResult(people: people)
        r.availableIdentifiers = records.compactMap { $0.handleIdentifier.isEmpty ? nil : $0.handleIdentifier }
        for i in r.people.indices {
            let person = r.people[i]
            let record: FriendRecord?
            switch IdentifierMatcher.find(person.identifier, in: records, handle: { $0.handleIdentifier },
                                          recordKey: { $0.handleServerIdentifier }) {
            case .found(let rec): record = rec
            case .none: record = nil
            case .ambiguous(let n):
                record = nil   // never publish an arbitrarily chosen person's location
                r.logs.append((.warn, "\(person.logLabel): identifier matches \(n) Find My contacts — enter the full number with country code"))
            }
            guard let record, let blob = record.locationBlob else {
                // Stopped sharing / removed / no location: unavailable, never falsely current.
                if person.lastLocation != nil { r.logs.append((.warn, "\(person.logLabel): no location available from Find My")) }
                r.people[i].lastLocation = nil
                plan(r.people[i], isTracking: isTracking, &publishStates, now: now, config: config, force: false, into: &r)
                continue
            }
            guard let location = try? BplistParser.parseLocation(from: blob) else {
                // Unparseable: keep the previous fix (it ages into stale/unavailable).
                r.logs.append((.warn, "\(person.logLabel): location record could not be parsed"))
                plan(r.people[i], isTracking: isTracking, &publishStates, now: now, config: config, force: false, into: &r)
                continue
            }
            r.locationEvents.append((person, location))
            let isNewFix = person.lastLocation.map { location.timestamp > $0.timestamp.addingTimeInterval(1) } ?? true
            let age = max(0, Int(now.timeIntervalSince(location.timestamp)))
            let ageStr = age < 60 ? "\(age)s" : "\(age / 60)m \(age % 60)s"
            r.logs.append((.findmy, "\(isNewFix ? "★ " : "  ")\(person.logLabel): GPS fix \(ageStr) ago  ±\(Int(location.horizontalAccuracy))m  \(location.motionStateDescription)"))
            r.people[i].lastLocation = location
            plan(r.people[i], isTracking: isTracking, &publishStates, now: now, config: config, force: false, into: &r)
        }
        return r
    }

    /// Plan one person's HA messages (de-duplicated by HAPublisher).
    static func plan(_ person: TrackedPerson, isTracking: Bool, _ states: inout [UUID: PersonPublishState],
                     now: Date, config: HAPublishConfig, force: Bool, into r: inout LocationProcessingResult) {
        guard isTracking, person.isActive else { return }
        var st = states[person.id] ?? PersonPublishState()
        let msgs = HAPublisher.plan(person: person, location: person.lastLocation, now: now, config, state: &st, force: force)
        states[person.id] = st
        guard !msgs.isEmpty else { return }
        r.messages += msgs
        let summary = person.lastLocation == nil || st.available == false ? "unavailable"
            : (st.stale == true ? "location (stale)" : "location")
        r.logs.append((.mqtt, "Published \(person.logLabel) → \(summary)"))
    }
}

// MARK: - App Nap / sleep

/// Holds a ProcessInfo activity while tracking so App Nap cannot throttle the poll timer
/// and WAL watcher. By default system idle sleep is still ALLOWED (no system-wide power
/// change); `keepAwake` additionally prevents idle sleep, only while tracking.
@MainActor
final class TrackingActivity {
    private var token: (any NSObjectProtocol)?
    private(set) var keepsSystemAwake = false
    var isActive: Bool { token != nil }

    func begin(keepAwake: Bool) {
        end()
        let opts: ProcessInfo.ActivityOptions = keepAwake
            ? [.userInitiated, .idleSystemSleepDisabled]
            : [.userInitiatedAllowingIdleSystemSleep]
        token = ProcessInfo.processInfo.beginActivity(options: opts, reason: "FollowMyFriends location tracking")
        keepsSystemAwake = keepAwake
    }

    func end() {
        if let t = token { ProcessInfo.processInfo.endActivity(t) }
        token = nil
        keepsSystemAwake = false
    }
}


// MARK: - Persistent launch ledger (budget + floor survive app restarts)

/// Recent launch ATTEMPTS, persisted owner-only so the hourly budget and the 45 s floor cannot
/// be reset by quitting and reopening the app.
///  • A slot is reserved BEFORE Find My is opened (an attempt interrupted by quitting still
///    counts); it is refunded only when no open was attempted, and marked complete when the
///    trigger finishes (the floor restores from completion).
///  • Each entry carries CLOCK_MONOTONIC (since boot) + the boot session ID: within one boot,
///    ages are exact and immune to wall-clock changes. After a reboot the wall clock is the
///    (documented) fallback; future wall times count as "now".
///  • Fail closed: if a reservation cannot be durably written, no launch happens; an
///    unreadable or corrupt ledger is treated as "budget exhausted for one hour".
struct LaunchLedger {
    struct Entry: Codable, Equatable {
        var id: UUID
        var boot: String
        var mono: Double          // CLOCK_MONOTONIC seconds at reservation
        var completedMono: Double?
        var wall: Date
    }
    enum LoadState: Equatable { case empty, loaded, unreadable }

    let url: URL
    private(set) var entries: [Entry] = []
    private(set) var loadState: LoadState = .empty
    private let boot: String
    private let clock: () -> (mono: Double, wall: Date)

    init(url: URL, boot: String = LaunchLedger.currentBootSession(),
         clock: @escaping () -> (mono: Double, wall: Date) = { (PollPipeline.monotonicSeconds(), Date()) }) {
        self.url = url
        self.boot = boot
        self.clock = clock
        if !FileManager.default.fileExists(atPath: url.path) { loadState = .empty; return }
        if let d = try? Data(contentsOf: url), let v = try? JSONDecoder().decode([Entry].self, from: d) {
            entries = v; loadState = .loaded
        } else {
            loadState = .unreadable
        }
    }

    static func currentBootSession() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Age (seconds) of an entry's floor point (completion if known, else reservation).
    func age(_ e: Entry, now: (mono: Double, wall: Date)) -> TimeInterval {
        if e.boot == boot, boot != "unknown" { return max(0, now.mono - (e.completedMono ?? e.mono)) }
        // Cross-boot fallback (documented): wall clock, measured from the provisional/actual
        // completion offset so it is never earlier than the in-boot floor point.
        let offset = (e.completedMono ?? e.mono) - e.mono
        return max(0, now.wall.timeIntervalSince(e.wall) - offset)
    }

    /// Ages of attempts within the last hour, newest first. An unreadable ledger reports a
    /// full hour of attempts "now" (fail closed) — `budget` of them.
    func recentAges(budget: Int) -> [TimeInterval] {
        let now = clock()
        if loadState == .unreadable { return Array(repeating: 0, count: max(1, budget)) }
        return entries.map { age($0, now: now) }.filter { $0 < 3600 }.sorted()
    }

    /// Reserve a slot; returns its id, or nil if it could not be durably recorded. The entry
    /// carries a CONSERVATIVE provisional completion (reservation + `expectedDuration`), so
    /// even if the later completion write fails, a restart never restores an earlier floor.
    mutating func reserve(expectedDuration: TimeInterval = 60) -> UUID? {
        let now = clock()
        let e = Entry(id: UUID(), boot: boot, mono: now.mono, completedMono: now.mono + max(0, expectedDuration), wall: now.wall)
        let kept = entries.filter { age($0, now: now) < 3600 }.suffix(200)    // bounded file
        let candidate = Array(kept) + [e]
        guard write(candidate) else { return nil }
        entries = candidate
        unpersistedCompletion = false        // this write also persisted any earlier completion
        return e.id
    }

    /// Record the ACTUAL completion. Returns false if it could not be persisted — the
    /// conservative provisional completion then remains on disk (and is restored after a
    /// restart), so the restored floor is never earlier than the real one.
    @discardableResult
    mutating func complete(_ id: UUID) -> Bool {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return false }
        entries[i].completedMono = clock().mono      // kept in memory; re-persisted by the next write
        let ok = write(entries)
        unpersistedCompletion = !ok
        return ok
    }

    /// A completion could not be saved: launches stay blocked until a later write succeeds.
    private(set) var unpersistedCompletion = false

    /// Retry persisting the in-memory state (e.g. after a failed completion write).
    mutating func flush() -> Bool {
        let ok = write(entries)
        if ok { unpersistedCompletion = false }
        return ok
    }

    mutating func refund(_ id: UUID) {
        entries.removeAll { $0.id == id }
        _ = write(entries)
    }

    private func write(_ v: [Entry]) -> Bool {
        guard let d = try? JSONEncoder().encode(v) else { return false }
        do { try SecureFiles.writePrivate(d, to: url) } catch { return false }
        return SecureFiles.permissions(url.path) == 0o600
    }
}


// MARK: - Launch accounting (ledger + in-memory budget), testable outside AppState

/// One place that charges, completes or refunds a launch attempt, so the budget and floor
/// accounting cannot diverge between the persisted ledger and the in-memory controller.
@MainActor
final class LaunchAccounting {
    private(set) var ledger: LaunchLedger
    private let adaptive: AdaptiveRefreshController
    private let monoNow: @MainActor () -> Date
    private let log: @MainActor (LogEntry.Level, String) -> Void
    /// Monotonic seconds until which launches are blocked because the ledger was unreadable.
    private(set) var unreadableBlockUntil: Double?
    private let mono: @MainActor () -> Double

    init(ledger: LaunchLedger, adaptive: AdaptiveRefreshController,
         monoNow: @escaping @MainActor () -> Date, mono: @escaping @MainActor () -> Double = { PollPipeline.monotonicSeconds() },
         log: @escaping @MainActor (LogEntry.Level, String) -> Void) {
        self.ledger = ledger; self.adaptive = adaptive; self.monoNow = monoNow; self.mono = mono; self.log = log
        if ledger.loadState == .unreadable {
            unreadableBlockUntil = mono() + 3600            // independent of the budget setting
            log(.error, "Launch ledger unreadable — launches blocked for one hour (fail closed). Delete launch_ledger.json in Application Support/FollowMyFriendsOpt to reset.")
        }
    }

    /// Restore budget history and return the newest floor age (seconds), if any.
    func restore(budget: Int) -> TimeInterval? {
        let ages = ledger.recentAges(budget: budget)
        let now = monoNow()
        adaptive.restoreLaunches(ages.map { now.addingTimeInterval(-$0) })
        return ages.first
    }

    /// Reason launches must not proceed right now (besides the adaptive budget), if any.
    func blockReason() -> String? {
        if let until = unreadableBlockUntil, mono() < until { return "launch ledger unreadable — launches blocked for up to one hour" }
        if ledger.unpersistedCompletion, !ledger.flush() { return "launch ledger cannot be written — not launching" }
        return nil
    }

    /// Reserve a launch BEFORE opening Find My. nil → could not be durably recorded.
    func reserve(waitSeconds: Int) -> (@MainActor (Bool) -> Void)? {
        guard let id = ledger.reserve(expectedDuration: Double(waitSeconds) + 120) else { return nil }
        let charged = monoNow()
        adaptive.recordLaunch(now: charged)
        return { [weak self] attempted in
            guard let self else { return }
            if attempted {
                if !self.ledger.complete(id) {
                    self.log(.warn, "Launch ledger completion not saved — launches paused until it can be written")
                }
            } else {
                self.ledger.refund(id)
                self.adaptive.refundLaunch(at: charged)
            }
        }
    }
}
