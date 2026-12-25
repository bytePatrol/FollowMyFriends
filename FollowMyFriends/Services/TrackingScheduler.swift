import Foundation
import Observation

/// Drives the periodic polling loop with randomised intervals and night-mode gating.
///
/// Phase-1 behaviour (cadence UNCHANGED from the original):
///   • the next poll is scheduled `interval` seconds after the previous poll COMPLETES
///     (fixed `pollIntervalMin` when randomisation is off — the E3 configuration);
///   • exactly one loop per tracking session, and a poll never overlaps another poll —
///     including one left over from a previous session or a manual refresh;
///   • event-driven database reads (WAL watcher) are separate and can no longer reset,
///     drop or postpone a scheduled poll.
@MainActor
@Observable
final class TrackingScheduler {
    private(set) var isRunning = false
    var nextPollIn: Int = 0         // seconds until next poll (for UI countdown)
    private(set) var lastPollTime: Date?
    private(set) var pollsStarted = 0
    private(set) var overlapsPrevented = 0

    @ObservationIgnored var onPoll: (@MainActor () async -> Void)?
    /// When set (adaptive refresh), supplies the delay before the next poll instead of
    /// the fixed/randomised interval. Night mode and overlap rules still apply.
    /// Receives the (configured-time) seconds elapsed since the wait began and returns the
    /// REMAINING delay; ≤ 0 means poll now.
    @ObservationIgnored var intervalProvider: (@MainActor (TimeInterval) -> TimeInterval)?
    /// With an interval provider, the plan is re-evaluated at least this often during the
    /// wait (configured seconds): movement shortens the deadline, expiry lengthens it, and the
    /// final check happens immediately before the poll.
    @ObservationIgnored var replanEvery: TimeInterval = 5

    @ObservationIgnored private var settings: AppSettings
    @ObservationIgnored private var lastManualRefresh: Date?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var currentPoll: Task<Void, Never>?
    @ObservationIgnored private var manualPending = false
    @ObservationIgnored private var epoch = 0
    /// Test hook: real seconds per configured second (1 in the app).
    @ObservationIgnored private let timeScale: Double
    /// Test hook: told the length of every wait (configured seconds) as it begins.
    @ObservationIgnored var onWait: (@MainActor (TimeInterval) -> Void)?

    init(settings: AppSettings, timeScale: Double = 1) {
        self.settings = settings
        self.timeScale = timeScale
    }

    func configure(with settings: AppSettings) {
        self.settings = settings
    }

    // MARK: - Control

    func start() {
        guard !isRunning else { return }
        isRunning = true
        epoch += 1
        let e = epoch
        loopTask = Task { @MainActor [weak self] in await self?.loop(epoch: e) }
        countdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isRunning else { return }
                if self.nextPollIn > 0 { self.nextPollIn -= 1 }
            }
        }
    }

    func stop() {
        isRunning = false
        epoch += 1
        loopTask?.cancel(); loopTask = nil
        sleepTask?.cancel(); sleepTask = nil
        countdownTask?.cancel(); countdownTask = nil
        manualPending = false
        // A poll already in progress (e.g. waiting for Find My) is allowed to finish; its
        // read is discarded by the ReadCoordinator and it can never overlap a new poll.
    }

    /// Trigger an immediate poll, respecting the manual-refresh throttle. Never runs a
    /// second, concurrent poll: if one is in progress the request is served right after it.
    func triggerManualPoll() -> Bool {
        if let last = lastManualRefresh,
           Date().timeIntervalSince(last) < Double(settings.manualRefreshThrottleSeconds) {
            return false  // throttled
        }
        guard isRunning else { return false }
        lastManualRefresh = Date()
        manualPending = true
        sleepTask?.cancel()          // wake the loop; it runs the poll itself
        return true
    }

    var secondsUntilManualAllowed: Int {
        guard let last = lastManualRefresh else { return 0 }
        let remaining = Double(settings.manualRefreshThrottleSeconds) - Date().timeIntervalSince(last)
        return max(0, Int(remaining))
    }

    // MARK: - Loop

    private func loop(epoch e: Int) async {
        while isRunning, epoch == e, !Task.isCancelled {
            if !manualPending {
                if let provider = intervalProvider {
                    // Adaptive: deadline = cycle start + CURRENT plan, re-planned while waiting.
                    let started = ContinuousClock.now
                    while isRunning, epoch == e, !manualPending {
                        let elapsed = Double((ContinuousClock.now - started).components.seconds)
                            + Double((ContinuousClock.now - started).components.attoseconds) / 1e18
                        let remaining = provider(elapsed / timeScale)
                        nextPollIn = max(0, Int(remaining))
                        if remaining <= 0 { break }
                        let step = min(remaining, replanEvery) * timeScale
                        let s = Task { @MainActor () -> Void in try? await Task.sleep(for: .seconds(step)) }
                        sleepTask = s
                        await s.value
                        sleepTask = nil
                    }
                } else {
                    let interval = nextInterval()
                    nextPollIn = Int(interval)
                    onWait?(interval)
                    let s = Task { @MainActor () -> Void in try? await Task.sleep(for: .seconds(interval * timeScale)) }
                    sleepTask = s
                    await s.value
                    sleepTask = nil
                }
            }
            guard isRunning, epoch == e else { return }
            let manual = manualPending
            manualPending = false
            if !manual, settings.nightModeEnabled, isInNightWindow(Date()) { continue }
            await runPoll()
        }
    }

    private func runPoll() async {
        if let previous = currentPoll {          // e.g. still finishing from a stopped session
            overlapsPrevented += 1
            await previous.value
        }
        guard isRunning else { return }
        lastPollTime = Date()
        pollsStarted += 1
        let work = onPoll
        let t = Task { @MainActor () -> Void in await work?() }
        currentPoll = t
        await t.value
        if currentPoll == t { currentPoll = nil }
    }

    private func nextInterval() -> TimeInterval {
        guard settings.randomizeInterval else {
            return TimeInterval(settings.pollIntervalMin)
        }
        let lo = settings.pollIntervalMin
        let hi = max(settings.pollIntervalMax, lo + 1)
        return TimeInterval(Int.random(in: lo...hi))
    }

    /// Returns true if `date` falls inside the configured night window.
    func isInNightWindow(_ date: Date) -> Bool {
        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: date)
        let startParts = settings.nightModeStart.split(separator: ":").compactMap { Int($0) }
        let endParts   = settings.nightModeEnd.split(separator: ":").compactMap { Int($0) }

        guard startParts.count == 2, endParts.count == 2,
              let h = comps.hour, let m = comps.minute else { return false }

        let nowMins   = h * 60 + m
        let startMins = startParts[0] * 60 + startParts[1]
        let endMins   = endParts[0] * 60 + endParts[1]

        if startMins > endMins {
            return nowMins >= startMins || nowMins < endMins     // crosses midnight
        } else {
            return nowMins >= startMins && nowMins < endMins
        }
    }
}
