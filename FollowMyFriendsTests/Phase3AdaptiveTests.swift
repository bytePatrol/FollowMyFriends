import Foundation
import Testing

private func loc(_ lat: Double, _ lon: Double, t: Date, acc: Double = 10, motion: Int = 0, speed: Double = -1) -> LocationUpdate {
    LocationUpdate(latitude: lat, longitude: lon, horizontalAccuracy: acc, verticalAccuracy: 0, altitude: 0, speed: speed,
                   course: -1, timestamp: t, motionActivityState: motion, publishReason: 0, locationLabel: "", findMyId: "")
}

@Suite("Phase 3: movement and freshness")
struct MovementFreshnessTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func appleMotionStateOrSpeedMeansMoving() {
        #expect(MotionAssessor.isMoving(previous: nil, current: loc(10, 20, t: t0, motion: 1)))
        #expect(MotionAssessor.isMoving(previous: nil, current: loc(10, 20, t: t0, speed: 1.5)))
        #expect(!MotionAssessor.isMoving(previous: nil, current: loc(10, 20, t: t0, speed: 0.3)))
    }

    @Test func displacementBeyondAccuracyMeansMovingButJitterDoesNot() {
        let a = loc(10.0000, 20, t: t0, acc: 30)
        #expect(!MotionAssessor.isMoving(previous: a, current: loc(10.0005, 20, t: t0 + 60, acc: 30)), "≈55 m within 2×accuracy floor 100 m")
        #expect(MotionAssessor.isMoving(previous: a, current: loc(10.0030, 20, t: t0 + 60, acc: 30)), "≈330 m")
        #expect(!MotionAssessor.isMoving(previous: a, current: loc(10.0030, 20, t: t0 + 60, acc: 200)), "poor accuracy widens the noise band")
        #expect(!MotionAssessor.isMoving(previous: a, current: loc(10.0300, 20, t: t0 + 3600)), "fixes too far apart are not compared")
        #expect(!MotionAssessor.isMoving(previous: a, current: loc(10.0300, 20, t: t0 - 60)), "older fix never counts")
    }

    @Test func distanceSanity() {
        let d = MotionAssessor.distanceMeters(loc(0, 0, t: t0), loc(1, 0, t: t0))
        #expect(abs(d - 111_195) < 200)
    }

    @Test func freshnessLevels() {
        #expect(FreshnessLevel.of(nil, now: t0) == .unavailable)
        #expect(FreshnessLevel.of(loc(1, 1, t: t0 - 60), now: t0) == .fresh)
        #expect(FreshnessLevel.of(loc(1, 1, t: t0 - 600), now: t0) == .recent)
        #expect(FreshnessLevel.of(loc(1, 1, t: t0 - 3600), now: t0) == .stale)
        #expect(FreshnessLevel.of(loc(1, 1, t: t0 - 30_000), now: t0) == .unavailable)
        #expect(FreshnessLevel.of(loc(1, 1, t: Date(timeIntervalSinceReferenceDate: 0)), now: t0) == .unavailable)
        #expect(FreshnessLevel.of(loc(1, 1, t: t0 + 3600), now: t0) == .stale, "far-future (clock-skewed) fix is never fresh")
    }
}

@Suite("Phase 3: adaptive refresh controller")
@MainActor
struct AdaptiveControllerTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let a = UUID(), b = UUID()
    func settings() -> AppSettings {
        var s = AppSettings(); s.adaptiveRefreshEnabled = true; s.refreshStrategy = .scheduledLaunch
        s.fastIntervalSeconds = 45; s.slowIntervalSeconds = 300; s.fastSessionMaxMinutes = 30
        s.fastCooldownMinutes = 15; s.maxLaunchesPerHour = 60; s.freshWindowMinutes = 15
        return RefreshPolicy.sanitized(s)
    }
    func move(_ c: AdaptiveRefreshController, _ who: UUID, at t: Date) {
        c.observe(previous: nil, current: loc(1, 1, t: t, motion: 1), person: who, now: t, fixAge: 10)
    }

    @Test func stationaryIsSlowMovementIsFast() {
        let c = AdaptiveRefreshController()
        #expect(c.plan(now: t0, settings: settings(), activePeople: [a]) == .init(interval: 300, mode: .slow, reason: "stationary"))
        move(c, a, at: t0)
        #expect(c.plan(now: t0 + 1, settings: settings(), activePeople: [a]).mode == .fast)
        #expect(c.plan(now: t0 + 1, settings: settings(), activePeople: [a]).interval == 45)
        #expect(c.plan(now: t0 + 400, settings: settings(), activePeople: [a]).mode == .slow, "movement hold (5 min) expired")
    }

    @Test func movementOfInactiveOrUntrackedPeopleIsIgnored() {
        let c = AdaptiveRefreshController()
        move(c, b, at: t0)
        #expect(c.plan(now: t0 + 1, settings: settings(), activePeople: [a]).mode == .slow)
    }

    @Test func fastSessionsAreCappedThenCoolDown() {
        let c = AdaptiveRefreshController(); let s = settings()
        var t = t0
        move(c, a, at: t); #expect(c.plan(now: t, settings: s, activePeople: [a]).mode == .fast)
        while t < t0 + 29 * 60 { t += 60; move(c, a, at: t); #expect(c.plan(now: t, settings: s, activePeople: [a]).mode == .fast) }
        t += 120; move(c, a, at: t)
        #expect(c.plan(now: t, settings: s, activePeople: [a]) == .init(interval: 300, mode: .cooldown, reason: "fast-session limit reached"))
        t += 600; move(c, a, at: t)
        #expect(c.plan(now: t, settings: s, activePeople: [a]).mode == .cooldown, "still cooling down despite movement")
        t += 400; move(c, a, at: t)
        #expect(c.plan(now: t, settings: s, activePeople: [a]).mode == .fast, "cooldown over: fast again")
    }

    @Test func freshnessWindowIsFastBoundedAndCancellable() {
        let c = AdaptiveRefreshController(); let s = settings()
        c.requestFreshWindow(minutes: 15, now: t0)
        #expect(c.plan(now: t0 + 60, settings: s, activePeople: [a]) == .init(interval: 45, mode: .fast, reason: "freshness window"))
        #expect(c.plan(now: t0 + 15 * 60 + 1, settings: s, activePeople: [a]).mode == .slow, "window expired")
        c.requestFreshWindow(minutes: 600, now: t0)
        #expect(c.freshWindowUntil == t0 + 60 * 60, "capped at 60 min")
        c.cancelFreshWindow()
        #expect(c.plan(now: t0 + 1, settings: s, activePeople: [a]).mode == .slow)
    }

    @Test func hourlyBudgetLimitsLaunchesInEveryMode() {
        let c = AdaptiveRefreshController(); var s = settings(); s.maxLaunchesPerHour = 10
        c.requestFreshWindow(minutes: 60, now: t0)
        for i in 0..<10 { c.recordLaunch(now: t0 + Double(i) * 60) }
        let now = t0 + 600
        #expect(c.launchBlockReason(now: now, settings: s)?.contains("hourly launch budget") == true)
        let p = c.plan(now: now, settings: s, activePeople: [a])
        #expect(p.mode == .budgetLimited)
        #expect(p.interval == 45, "cadence unchanged")
        #expect(abs(p.budgetWait - 3000) < 1, "remaining wait (from now) until the oldest launch leaves the hour")
        #expect(c.launchBlockReason(now: t0 + 3601, settings: s) == nil)
    }

    @Test func settingsAreSanitizedAndDecodeWithDefaults() throws {
        var s = AppSettings(); s.fastIntervalSeconds = 5; s.slowIntervalSeconds = 10; s.maxLaunchesPerHour = 1000; s.freshWindowMinutes = 999
        let t = RefreshPolicy.sanitized(s)
        #expect(t.fastIntervalSeconds == 45); #expect(t.slowIntervalSeconds == 45)
        #expect(t.maxLaunchesPerHour == 80); #expect(t.freshWindowMinutes == 60)
        let d = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(d.adaptiveRefreshEnabled == false, "adaptive is opt-in")
        #expect(d.maxLaunchesPerHour == 60 && d.fastIntervalSeconds == 45 && d.slowIntervalSeconds == 300)
    }

    @Test func blockedRefreshesAreReportedThenClearedWhenLaunchingResumes() async {
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s)
        let launcher = MockLauncher(scale: 0); launcher.outcome = .userInstanceRunning
        var clock = 0.0, warnings = 0, session = 0
        let p = PollPipeline(launcher: launcher, requestRead: {}, freshness: { .max }, settings: { s },
                             log: { level, _ in if level == .warn { warnings += 1 } }, sessionID: { session }, now: { clock })
        await p.runPoll()
        #expect(!p.isRefreshBlocked, "a briefly open Find My is normal")
        clock = PollPipeline.blockedWarningAfter; await p.runPoll()
        #expect(p.isRefreshBlocked); #expect(warnings == 1)
        clock += 300; await p.runPoll()
        #expect(warnings == 1, "not repeated on every poll")
        clock += PollPipeline.blockedWarningRepeat; await p.runPoll()
        #expect(warnings == 2)
        launcher.outcome = .launched; clock += 300; await p.runPoll()
        #expect(!p.isRefreshBlocked); #expect(p.launches == 1)
        launcher.outcome = .userInstanceRunning; clock += 300; await p.runPoll()
        #expect(!p.isRefreshBlocked, "the wait starts over")
        launcher.onTrigger = { session += 1 }; clock += 7200; await p.runPoll()
        #expect(!p.isRefreshBlocked, "a poll from a stopped session reports nothing")
    }

    @Test func pipelineHonoursTheLaunchGate() async {
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s)
        let launcher = MockLauncher(scale: 0)
        var blocked = true, attempts = 0, clock = 0.0
        let p = PollPipeline(launcher: launcher, requestRead: {}, freshness: { .max }, settings: { s }, log: { _, _ in },
                             now: { clock }, launchGate: { blocked ? "hourly launch budget (60/60) reached" : nil },
                             reserveLaunch: { attempts += 1; return { _ in } })
        await p.runPoll()
        #expect(launcher.triggers.isEmpty); #expect(p.lastDecision == .readOnly("hourly launch budget (60/60) reached"))
        blocked = false; clock += 100; await p.runPoll()
        #expect(launcher.triggers.count == 1); #expect(attempts == 1)
    }

    @Test func schedulerFollowsAdaptiveIntervals() async {
        let c = AdaptiveRefreshController(); let s = settings(); let who = a
        let sched = TrackingScheduler(settings: s, timeScale: 0.002)        // 300 s → 0.6 s, 45 s → 0.09 s
        var starts: [Date] = []
        var simulated = t0
        sched.intervalProvider = { e in c.plan(now: simulated, settings: s, activePeople: [who]).interval - e }
        sched.onPoll = { starts.append(Date()) }
        move(c, who, at: simulated)
        sched.start()
        try? await Task.sleep(for: .seconds(0.5))
        let fastPolls = starts.count
        simulated += 3600                                                    // movement long over
        try? await Task.sleep(for: .seconds(1.3))
        sched.stop()
        let slowPolls = starts.count - fastPolls
        #expect(fastPolls >= 4, "fast while moving (\(fastPolls))")
        #expect(slowPolls <= 3, "slow when stationary (\(slowPolls))")
    }
}


@Suite("Phase 3 review follow-ups", .serialized)
@MainActor
struct Phase3ReviewTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let a = UUID()
    func settings(_ budget: Int = 60) -> AppSettings {
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s); s.adaptiveRefreshEnabled = true; s.maxLaunchesPerHour = budget
        return RefreshPolicy.sanitized(s)
    }

    @Test func reReadingAnOldMovingFixNeverRenewsFastMode() {
        let c = AdaptiveRefreshController()
        let fix = loc(1, 1, t: t0, motion: 1)
        c.observe(previous: nil, current: fix, person: a, now: t0, fixAge: 5)
        #expect(c.plan(now: t0 + 1, settings: settings(), activePeople: [a]).mode == .fast)
        for k in 1...10 {    // the same fix is re-read every minute; its device stopped updating
            c.observe(previous: fix, current: fix, person: a, now: t0 + Double(k) * 60, fixAge: 5 + Double(k) * 60)
        }
        #expect(c.plan(now: t0 + 600, settings: settings(), activePeople: [a]).mode == .slow)
        // a NEW but already-old moving fix (delivered late) is not evidence of current movement
        c.observe(previous: fix, current: loc(1, 1, t: t0 + 30, motion: 1), person: a, now: t0 + 700, fixAge: 670)
        #expect(c.plan(now: t0 + 700, settings: settings(), activePeople: [a]).mode == .slow)
    }

    @Test func freshnessWindowNeverShowsAfterExpiry() {
        let c = AdaptiveRefreshController()
        c.requestFreshWindow(minutes: 1, now: t0)
        #expect(c.freshWindowRemaining(now: t0 + 30) != nil)
        #expect(c.freshWindowRemaining(now: t0 + 61) == nil, "expiry evaluated against now, not the next plan")
    }

    @Test func explicitFreshnessWindowForcesLaunchEvenWhenDataLooksFresh() async {
        var s = settings(); s.refreshStrategy = .launchApp
        let launcher = MockLauncher(scale: 0)
        var window = false
        let p = PollPipeline(launcher: launcher, requestRead: {}, freshness: { 30 }, settings: { s }, log: { _, _ in },
                             now: { 0 }, explicitFreshness: { window })
        await p.runPoll()
        #expect(launcher.triggers.isEmpty, "launch-when-stale with fresh data: read only")
        window = true
        await p.runPoll()
        #expect(launcher.triggers.count == 1); #expect(p.lastDecision == .launch("freshness window"))
        s.refreshStrategy = .passive
        await p.runPoll()
        #expect(launcher.triggers.count == 1, "passive never launches, window or not")
    }

    @Test func launchSlotIsReservedBeforeOpeningAndRefundedOnlyWithoutAnAttempt() async {
        let s = settings()
        let launcher = MockLauncher(scale: 0)
        var reservations = 0, refunds = 0, reservedBeforeTrigger = false, clock = 0.0
        launcher.onTrigger = { reservedBeforeTrigger = reservations > 0 }
        let p = PollPipeline(launcher: launcher, requestRead: {}, freshness: { .max }, settings: { s }, log: { _, _ in },
                             now: { clock }, reserveLaunch: { reservations += 1; return { attempted in if !attempted { refunds += 1 } } })
        await p.runPoll()
        #expect(reservedBeforeTrigger); #expect(refunds == 0)
        launcher.outcome = .userInstanceRunning; clock += 100
        await p.runPoll()
        #expect(refunds == 1, "no launch attempted → slot refunded")
        launcher.outcome = .failed("tracking stopped"); clock += 100
        await p.runPoll()
        #expect(refunds == 1, "an interrupted attempt keeps its slot")
        launcher.outcome = .notAttempted("previous Find My instance is still exiting"); clock += 100
        await p.runPoll()
        #expect(refunds == 2, "gave up before opening → refunded")
    }

    final class FakeClock { var mono = 10_000.0; var wall = Date(timeIntervalSince1970: 1_800_000_000) }
    func ledgerURL() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("fmf-ledger-\(UUID().uuidString)/l.json") }

    @Test func ledgerSurvivesRestartImmuneToWallClockChangesWithinABoot() async throws {
        let url = ledgerURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let clk = FakeClock()
        var ledger = LaunchLedger(url: url, boot: "boot-A", clock: { (clk.mono, clk.wall) })
        for _ in 0..<10 { let r = ledger.reserve(); let id = try #require(r); clk.mono += 30; ledger.complete(id) }
        #expect(SecureFiles.permissions(url.path) == 0o600)
        // --- restart; meanwhile the wall clock jumped FORWARD two hours, 20 s passed for real ---
        clk.mono += 20; clk.wall += 7200
        let reloaded = LaunchLedger(url: url, boot: "boot-A", clock: { (clk.mono, clk.wall) })
        #expect(reloaded.loadState == .loaded)
        let ages = reloaded.recentAges(budget: 60)
        #expect(ages.count == 10, "a wall-clock jump does not discard recent attempts within the same boot")
        #expect(abs(ages[0] - 20) < 0.001, "floor restored from COMPLETION (20 s ago), not the reservation (50 s)")
        let p = PollPipeline(launcher: MockLauncher(scale: 0), requestRead: {}, freshness: { .max },
                             settings: { var s = AppSettings(); RefreshPolicy.applyE3Preset(&s); return s }, log: { _, _ in }, now: { 500 })
        p.restoreLastLaunch(age: ages[0])
        await p.runPoll()
        #expect(p.floorDeferrals == 1, "45 s floor carried across the restart")
        let c = AdaptiveRefreshController(); let mono = Date(timeIntervalSinceReferenceDate: 1_000)
        c.restoreLaunches(ages.map { mono.addingTimeInterval(-$0) })
        var s = AppSettings(); s.maxLaunchesPerHour = 10
        #expect(c.launchBlockReason(now: mono, settings: s) != nil, "budget carried across the restart")
    }

    @Test func ledgerFallsBackToWallClockAcrossReboots() throws {
        let url = ledgerURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let clk = FakeClock()
        var ledger = LaunchLedger(url: url, boot: "boot-A", clock: { (clk.mono, clk.wall) })
        let r = ledger.reserve(); _ = try #require(r)
        clk.mono = 5; clk.wall += 600                                                  // rebooted 10 min later
        // no completion was written: measured from the provisional completion (reserve + 60 s)
        #expect(LaunchLedger(url: url, boot: "boot-B", clock: { (clk.mono, clk.wall) }).recentAges(budget: 60).map { Int($0) } == [540])
        clk.wall -= 7200                                                                // clock set back after reboot
        #expect(LaunchLedger(url: url, boot: "boot-B", clock: { (clk.mono, clk.wall) }).recentAges(budget: 60) == [0],
                "future wall time counts as now (conservative), never as expired")
    }

    @Test func corruptLedgerFailsClosedAndMissingLedgerIsEmpty() throws {
        let url = ledgerURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(LaunchLedger(url: url).loadState == .empty)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let l = LaunchLedger(url: url)
        #expect(l.loadState == .unreadable)
        #expect(l.recentAges(budget: 60) == Array(repeating: 0, count: 60), "treated as a full budget used just now")
    }

    @Test func unwritableLedgerPreventsTheLaunch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fmf-ro-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { chmod(dir.path, 0o700); try? FileManager.default.removeItem(at: dir) }
        // The ledger path is occupied by a directory, so the atomic write must fail (stands in
        // for a full disk / unwritable volume; SecureFiles itself re-asserts 0700 on its folder).
        let blocked = dir.appendingPathComponent("l.json")
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("x"), withIntermediateDirectories: true)
        var ledger = LaunchLedger(url: blocked)
        #expect(ledger.reserve() == nil, "a reservation that cannot be durably recorded is refused")
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s)
        let launcher = MockLauncher(scale: 0)
        var reads = 0
        let p = PollPipeline(launcher: launcher, requestRead: { reads += 1 }, freshness: { .max }, settings: { s },
                             log: { _, _ in }, now: { 0 }, reserveLaunch: { nil })
        await p.runPoll()
        #expect(launcher.triggers.isEmpty, "no launch without a durable reservation"); #expect(reads == 1)
    }

    @Test func budgetWaitIsNotDoubleCountedByTheScheduler() async {
        var budgetFreesAt = Date().addingTimeInterval(1.0)          // real 1.0 s from now
        let sched = TrackingScheduler(settings: settings(), timeScale: 0.01)
        var polls: [Date] = []
        sched.intervalProvider = { e in
            let budgetWait = max(0, budgetFreesAt.timeIntervalSinceNow / 0.01)   // remaining, in configured s
            return max(45 - e, budgetWait)
        }
        sched.onPoll = { polls.append(Date()); budgetFreesAt = .distantFuture }
        let start = Date()
        sched.start()
        try? await Task.sleep(for: .seconds(1.4))
        sched.stop()
        #expect(polls.count == 1)
        #expect(polls.first.map { $0.timeIntervalSince(start) > 0.9 } == true, "waited for the budget slot, not half of it")
    }

    @Test func budgetIsUniversalButNeverBindsTheDefaultE3Cycle() async {
        var s = settings(60); s.adaptiveRefreshEnabled = false                     // fixed E3 mode
        let c = AdaptiveRefreshController()
        let launcher = MockLauncher(scale: 0)
        var clock = 0.0
        let mono = { Date(timeIntervalSinceReferenceDate: clock) }
        let p = PollPipeline(launcher: launcher, requestRead: {}, freshness: { .max }, settings: { s }, log: { _, _ in },
                             now: { clock }, launchGate: { c.launchBlockReason(now: mono(), settings: s) },
                             reserveLaunch: { c.recordLaunch(now: mono()); return { _ in } })
        for _ in 0..<120 { await p.runPoll(); clock += 61 }                         // two hours of E3 cycles
        #expect(launcher.triggers.count == 120, "≈59 launches/h never reaches the default 60/h budget")
        s.maxLaunchesPerHour = 10                                                  // owner lowers the budget
        let before = launcher.triggers.count
        for _ in 0..<59 { await p.runPoll(); clock += 61 }                         // one more hour
        #expect(launcher.triggers.count - before <= 10, "a lowered budget restricts fixed mode too (explicit policy)")
    }

    @Test func schedulerReplansDuringItsWait() async {
        var fast = false
        let sched = TrackingScheduler(settings: settings(), timeScale: 0.01)      // 5 s re-plan → 50 ms
        var polls: [Date] = []
        sched.intervalProvider = { e in (fast ? 45 : 300) - e }                    // 0.45 s vs 3 s
        sched.onPoll = { polls.append(Date()) }
        let start = Date()
        sched.start()
        try? await Task.sleep(for: .seconds(0.3))
        fast = true                                                               // movement arrives mid-wait
        #expect(await waitUntil(1.0) { !polls.isEmpty })
        #expect(polls[0].timeIntervalSince(start) < 0.7, "slow wait shortened by the new plan")
        fast = false                                                              // movement over before next launch
        try? await Task.sleep(for: .seconds(1.0))
        sched.stop()
        #expect(polls.count == 1, "the pending fast poll was re-validated and deferred")
    }
}


@Suite("Phase 3 review round 3")
@MainActor
struct Phase3Round3Tests {
    final class Clk { var mono = 1_000.0; var wall = Date(timeIntervalSince1970: 1_800_000_000) }

    @Test func failedCompletionWriteLeavesAConservativeFloor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fmf-l3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("l.json")
        let clk = Clk()
        var ledger = LaunchLedger(url: url, boot: "A", clock: { (clk.mono, clk.wall) })
        let r = ledger.reserve(expectedDuration: 45); let id = try #require(r)
        // the completion write fails (path replaced by a directory)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("x"), withIntermediateDirectories: true)
        clk.mono += 20
        #expect(ledger.complete(id) == false)
        // what is on disk is the reservation with its provisional completion (+45 s): after a
        // restart 30 s later the floor point is still in the future (age 0), never earlier
        try FileManager.default.removeItem(at: url)
        clk.mono = 1_000
        var again = LaunchLedger(url: url, boot: "A", clock: { (clk.mono, clk.wall) })
        _ = again.reserve(expectedDuration: 45)
        clk.mono += 30
        let reloaded = LaunchLedger(url: url, boot: "A", clock: { (clk.mono, clk.wall) })
        #expect(reloaded.recentAges(budget: 60) == [0], "provisional completion (+45 s) not yet reached")
    }

    @Test func futureFixesNeitherCountAsMovementNorBlockLaterOnes() {
        let c = AdaptiveRefreshController(); let a = UUID(); let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var s = AppSettings(); s.adaptiveRefreshEnabled = true
        c.observe(previous: nil, current: loc(1, 1, t: t0 + 86_400, motion: 1), person: a, now: t0, fixAge: -86_400)
        #expect(c.plan(now: t0, settings: s, activePeople: [a]).mode == .slow, "far-future fix is no evidence")
        c.observe(previous: nil, current: loc(1, 1, t: t0, motion: 1), person: a, now: t0, fixAge: 5)
        #expect(c.plan(now: t0 + 1, settings: s, activePeople: [a]).mode == .fast, "a correctly dated fix still counts")
    }

    @Test func futureFixesDoNotSuppressLaunchWhenStale() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var p = TrackedPerson(identifier: "+15550000000")
        p.lastLocation = loc(1, 1, t: now + 7200)
        #expect(Freshness.secondsSinceNewestFix([p], now: now) == Int.max, "a skewed future fix is not freshness")
        p.lastLocation = loc(1, 1, t: now + 30)
        #expect(Freshness.secondsSinceNewestFix([p], now: now) == 0, "small skew tolerated")
    }
}

@Suite("Phase 3: launch accounting (budget + ledger together)")
@MainActor
struct LaunchAccountingTests {
    final class Clk { var mono = 5_000.0; var wall = Date(timeIntervalSince1970: 1_800_000_000) }
    func url() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("fmf-acct-\(UUID().uuidString)/l.json") }
    func make(_ u: URL, _ clk: Clk, _ c: AdaptiveRefreshController) -> LaunchAccounting {
        LaunchAccounting(ledger: LaunchLedger(url: u, boot: "A", clock: { (clk.mono, clk.wall) }), adaptive: c,
                         monoNow: { Date(timeIntervalSinceReferenceDate: clk.mono) }, mono: { clk.mono }, log: { _, _ in })
    }

    @Test func successfulLaunchStaysChargedOnDiskAndInMemory() throws {
        let u = url(); defer { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        let clk = Clk(), c = AdaptiveRefreshController()
        let acct = make(u, clk, c)
        let r = acct.reserve(waitSeconds: 15); let settle = try #require(r)
        clk.mono += 17
        settle(true)                                                   // launched and completed
        #expect(acct.ledger.entries.count == 1, "regression: a successful launch must not be refunded")
        #expect(c.launchesInLastHour(now: Date(timeIntervalSinceReferenceDate: clk.mono)) == 1)
        let reloaded = LaunchLedger(url: u, boot: "A", clock: { (clk.mono, clk.wall) })
        #expect(reloaded.entries.count == 1); #expect(reloaded.entries.first?.completedMono == 5_017)
    }

    @Test func noAttemptIsRefundedEverywhere() throws {
        let u = url(); defer { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        let clk = Clk(), c = AdaptiveRefreshController()
        let acct = make(u, clk, c)
        let r = acct.reserve(waitSeconds: 15); let settle = try #require(r)
        settle(false)
        #expect(acct.ledger.entries.isEmpty)
        #expect(c.launchesInLastHour(now: Date(timeIntervalSinceReferenceDate: clk.mono)) == 0)
    }

    @Test func failedCompletionWritePausesLaunchesUntilPersisted() throws {
        let u = url(); defer { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        let clk = Clk(), c = AdaptiveRefreshController()
        let acct = make(u, clk, c)
        let r = acct.reserve(waitSeconds: 15); let settle = try #require(r)
        try FileManager.default.removeItem(at: u)                                  // make writes fail
        try FileManager.default.createDirectory(at: u.appendingPathComponent("x"), withIntermediateDirectories: true)
        settle(true)
        #expect(acct.blockReason() != nil, "launches paused while the completion is unpersisted")
        try FileManager.default.removeItem(at: u)                                  // disk recovers
        #expect(acct.blockReason() == nil, "flush succeeded; launches allowed again")
        #expect(LaunchLedger(url: u, boot: "A", clock: { (clk.mono, clk.wall) }).entries.first?.completedMono == 5_000)
    }

    @Test func unreadableLedgerBlocksForAnHourRegardlessOfBudget() throws {
        let u = url(); defer { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: u)
        let clk = Clk(), c = AdaptiveRefreshController()
        let acct = make(u, clk, c)
        #expect(acct.blockReason()?.contains("unreadable") == true)
        clk.mono += 3599; #expect(acct.blockReason() != nil)
        clk.mono += 2;    #expect(acct.blockReason() == nil)
    }

    @Test func storedFutureFixDoesNotBlockTheNextCorrectlyDatedOne() {
        let c = AdaptiveRefreshController(); let a = UUID(); let now = Date(timeIntervalSince1970: 1_800_000_000)
        var s = AppSettings(); s.adaptiveRefreshEnabled = true
        let future = loc(1, 1, t: now + 86_400)                                 // skewed fix stored as "previous"
        c.observe(previous: future, current: loc(1, 1, t: now, motion: 1), person: a, now: now, fixAge: 3)
        #expect(c.plan(now: now, settings: s, activePeople: [a]).mode == .fast)
    }
}
