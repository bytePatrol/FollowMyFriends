import Foundation
import Observation

// MARK: - Movement detection (pure; coordinates never leave memory)

enum MotionAssessor {
    /// Speed above slow walking pace (m/s).
    static let movingSpeed = 1.0
    /// Fixes further apart than this window are not compared for displacement.
    static let displacementWindow: TimeInterval = 15 * 60

    /// True if the new fix indicates the person is moving: Apple reports moving/driving,
    /// the reported speed exceeds walking pace, or the position moved further than the
    /// combined accuracy allows (min 100 m) since a recent previous fix.
    static func isMoving(previous: LocationUpdate?, current: LocationUpdate) -> Bool {
        if current.motionActivityState != 0 || current.isDriving || current.speed > movingSpeed { return true }
        guard let p = previous, abs(current.timestamp.timeIntervalSince(p.timestamp)) <= displacementWindow,
              current.timestamp > p.timestamp else { return false }
        let noise = max(100, 2 * max(p.horizontalAccuracy, current.horizontalAccuracy))
        return distanceMeters(p, current) > noise
    }

    static func distanceMeters(_ a: LocationUpdate, _ b: LocationUpdate) -> Double {
        let r = 6_371_000.0
        let φ1 = a.latitude * .pi / 180, φ2 = b.latitude * .pi / 180
        let dφ = (b.latitude - a.latitude) * .pi / 180, dλ = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dφ / 2) * sin(dφ / 2) + cos(φ1) * cos(φ2) * sin(dλ / 2) * sin(dλ / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }
}

// MARK: - Per-person freshness (for the UI)

enum FreshnessLevel: String, Sendable, Equatable {
    case fresh, recent, stale, unavailable

    static func of(_ location: LocationUpdate?, now: Date, config: HAPublishConfig = HAPublishConfig()) -> FreshnessLevel {
        guard let loc = location, HAPublisher.hasUsableTimestamp(loc) else { return .unavailable }
        let age = now.timeIntervalSince(loc.timestamp)
        if age < -60 { return .stale }    // > 1 min in the future (clock skew): never "fresh"
        if age > config.unavailableAfter { return .unavailable }
        if age > config.staleAfter { return .stale }
        return age <= 120 ? .fresh : .recent
    }

    var title: String {
        switch self {
        case .fresh: return "Fresh"
        case .recent: return "Recent"
        case .stale: return "Stale"
        case .unavailable: return "Unavailable"
        }
    }
}

// MARK: - Adaptive refresh

/// Chooses the delay before the next scheduled poll for launching strategies:
///  • FAST (≈60 s cycle) while an ACTIVE tracked person is moving, or during an explicit
///    freshness window requested by the user;
///  • SLOW otherwise.
/// Safeguards (every launch asks Apple for fresh locations of EVERY sharing contact):
///  • fast sessions triggered by movement are capped, then a cooldown forces slow mode;
///  • an explicit freshness window is capped in length;
///  • an hourly launch budget limits launches across all modes;
///  • the 45 s launch floor still applies (PollPipeline).
@MainActor
@Observable
final class AdaptiveRefreshController {
    enum Mode: String, Sendable { case slow, fast, cooldown, budgetLimited }

    struct Plan: Equatable, Sendable {
        var interval: TimeInterval      // cadence delay measured from the start of the wait
        var mode: Mode
        var reason: String
        var budgetWait: TimeInterval = 0 // remaining time (from NOW) until a budget slot frees
    }

    nonisolated static let maxFreshWindowMinutes = 60

    private(set) var lastPlan: Plan?
    private(set) var freshWindowUntil: Date?
    @ObservationIgnored private var lastMovementAt: [UUID: Date] = [:]
    @ObservationIgnored private var fastSince: Date?
    @ObservationIgnored private var cooldownUntil: Date?
    @ObservationIgnored private var launches: [Date] = []
    @ObservationIgnored private var evaluatedUpTo: [UUID: Date] = [:]

    /// How long a detected movement keeps fast mode wanted.
    nonisolated static let movementHold: TimeInterval = 5 * 60

    /// Movement evidence counts only for a NEW source fix (newer than the previous one) that is
    /// itself recent (`fixAge` ≤ movement hold): re-reading an old "moving" fix never renews it.
    func observe(previous: LocationUpdate?, current: LocationUpdate, person: UUID, now: Date, fixAge: TimeInterval) {
        // Implausibly future fixes (clock skew) are rejected BEFORE they can advance the
        // watermark — otherwise correctly dated later fixes would be ignored.
        guard fixAge >= -60 else { return }
        // Each source fix is evaluated at most once, even if records disappear and reappear.
        if let seen = evaluatedUpTo[person], current.timestamp <= seen { return }
        evaluatedUpTo[person] = current.timestamp
        // A stored previous fix that is itself implausibly in the future is no reference.
        let wallNow = current.timestamp.addingTimeInterval(fixAge)
        let prev = previous.flatMap { $0.timestamp.timeIntervalSince(wallNow) > 60 ? nil : $0 }
        if let p = prev, current.timestamp <= p.timestamp { return }
        guard fixAge <= Self.movementHold else { return }
        if MotionAssessor.isMoving(previous: prev, current: current) { lastMovementAt[person] = now }
    }

    func forget(person: UUID) { lastMovementAt[person] = nil }

    func requestFreshWindow(minutes: Int, now: Date) {
        let m = min(max(minutes, 1), Self.maxFreshWindowMinutes)
        freshWindowUntil = now.addingTimeInterval(Double(m) * 60)
    }

    func cancelFreshWindow() { freshWindowUntil = nil }

    func recordLaunch(now: Date) { prune(now); launches.append(now) }

    private func prune(_ now: Date) { launches.removeAll { now.timeIntervalSince($0) >= 3600 } }

    /// Remove one launch recorded at exactly `at` (a reservation for which no launch was attempted).
    func refundLaunch(at: Date) {
        if let i = launches.lastIndex(of: at) { launches.remove(at: i) }
    }

    /// Restore launch history persisted by a previous run (already converted to this clock).
    func restoreLaunches(_ dates: [Date]) { launches = (launches + dates).sorted() }

    /// Active freshness window, evaluated against `now` (never shows an expired window).
    func freshWindowRemaining(now: Date) -> TimeInterval? {
        guard let until = freshWindowUntil else { return nil }
        let r = until.timeIntervalSince(now)
        return r > 0 ? r : nil
    }

    func launchesInLastHour(now: Date) -> Int { launches.filter { now.timeIntervalSince($0) < 3600 }.count }

    /// nil = a launch may proceed; otherwise the reason it must not (hourly budget).
    func launchBlockReason(now: Date, settings: AppSettings) -> String? {
        prune(now)
        let n = launchesInLastHour(now: now)
        return n >= settings.maxLaunchesPerHour ? "hourly launch budget (\(n)/\(settings.maxLaunchesPerHour)) reached" : nil
    }

    func plan(now: Date, settings s: AppSettings, activePeople: Set<UUID>) -> Plan {
        launches.removeAll { now.timeIntervalSince($0) >= 3600 }
        let fast = TimeInterval(max(s.fastIntervalSeconds, RefreshPolicy.minimumLaunchInterval))
        let slow = TimeInterval(max(s.slowIntervalSeconds, Int(fast)))
        var p: Plan

        if let until = freshWindowUntil, until <= now { freshWindowUntil = nil }
        let manual = freshWindowUntil != nil
        let moving = activePeople.contains { id in lastMovementAt[id].map { now.timeIntervalSince($0) <= Self.movementHold } ?? false }

        if manual {
            p = Plan(interval: fast, mode: .fast, reason: "freshness window")
        } else if moving {
            if let c = cooldownUntil, c > now {
                p = Plan(interval: slow, mode: .cooldown, reason: "fast-session cooldown")
            } else {
                if fastSince == nil { fastSince = now }
                if now.timeIntervalSince(fastSince!) >= Double(s.fastSessionMaxMinutes) * 60 {
                    fastSince = nil
                    cooldownUntil = now.addingTimeInterval(Double(s.fastCooldownMinutes) * 60)
                    p = Plan(interval: slow, mode: .cooldown, reason: "fast-session limit reached")
                } else {
                    p = Plan(interval: fast, mode: .fast, reason: "movement")
                }
            }
        } else {
            fastSince = nil
            p = Plan(interval: slow, mode: .slow, reason: "stationary")
        }

        // Hourly budget: report the remaining wait (from NOW) until a slot is free; the
        // scheduler combines it with the cadence deadline without double-counting.
        let recent = launches.sorted()
        if recent.count >= s.maxLaunchesPerHour {
            let oldest = recent[recent.count - s.maxLaunchesPerHour]
            p.budgetWait = max(0, oldest.addingTimeInterval(3600).timeIntervalSince(now))
            if p.budgetWait > 0 { p.mode = .budgetLimited; p.reason = "hourly launch budget" }
        }
        lastPlan = p
        return p
    }
}
