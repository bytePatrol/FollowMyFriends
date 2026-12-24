import Foundation
import Testing

// MARK: - Mocks (no Find My is ever launched by tests)

@MainActor
final class MockWorkspace: FindMyWorkspace {
    var instances: [FindMyInstance] = []
    var opens = 0
    var terminated: [pid_t] = []
    var openError: (any Error)?
    var openDelay: Duration = .zero
    var slowExit = false                      // terminate() does not make the process go away
    /// Simulates the user opening Find My while our launch is pending: openHidden returns
    /// that (older) instance instead of a new one.
    var userOpensDuringLaunch = false
    var activateDuringLaunch = false
    var missingLaunchDate = false
    /// Real macOS: `hides` takes effect only when Find My finishes launching, AFTER openHidden
    /// returns. nil = hidden immediately (old mock behaviour).
    var hiddenAfter: Duration?
    /// The user activates our instance this long after openHidden returned (during the settle).
    var activateAfterReturn: Duration?
    var onActivate: (@MainActor (pid_t) -> Void)?
    private var nextPID: pid_t = 5000
    func runningInstances() -> [FindMyInstance] { instances }
    func openHidden() async throws -> FindMyInstance {
        if openDelay > .zero { try? await Task.sleep(for: openDelay) }
        if let e = openError { throw e }
        if userOpensDuringLaunch {
            let u = FindMyInstance(pid: 4242, isActive: false, launchDate: Date(), isHidden: false)   // user-opened: visible
            instances.append(u); return u
        }
        opens += 1; nextPID += 1
        let i = FindMyInstance(pid: nextPID, isActive: false, launchDate: missingLaunchDate ? nil : Date(),
                               isHidden: hiddenAfter == nil)
        instances.append(i)
        if let d = hiddenAfter {
            Task { @MainActor in
                try? await Task.sleep(for: d)
                self.instances = self.instances.map { $0.pid == i.pid && !$0.isActive
                    ? FindMyInstance(pid: $0.pid, isActive: false, launchDate: $0.launchDate, isHidden: true) : $0 }
            }
        }
        if let d = activateAfterReturn {
            Task { @MainActor in try? await Task.sleep(for: d); self.activate(i.pid) }
        }
        if activateDuringLaunch { onActivate?(i.pid) }      // user clicks it while our launch is pending
        return i
    }
    func terminate(pid: pid_t) { terminated.append(pid); if !slowExit { instances.removeAll { $0.pid == pid } } }
    func activate(_ pid: pid_t) {
        instances = instances.map { $0.pid == pid ? FindMyInstance(pid: pid, isActive: true, launchDate: $0.launchDate, isHidden: false) : $0 }
        onActivate?(pid)
    }
    func deactivate(_ pid: pid_t) {
        instances = instances.map { $0.pid == pid ? FindMyInstance(pid: pid, isActive: false, launchDate: $0.launchDate, isHidden: false) : $0 }
    }
}

@MainActor
final class MockLauncher: FindMyLaunching {
    let scale: Double
    var triggers: [Date] = []
    var releases: [Date] = []
    var cancels = 0
    var outcome: LaunchOutcome = .launched
    var onTrigger: (@MainActor () -> Void)?
    init(scale: Double) { self.scale = scale }
    func triggerRefresh(waitSeconds: Int) async -> LaunchOutcome {
        triggers.append(Date())
        onTrigger?()
        try? await Task.sleep(for: .seconds(Double(waitSeconds) * scale))
        return outcome
    }
    func releaseAfterRead() { releases.append(Date()) }
    func cancelSession() { cancels += 1 }
}

// MARK: - Policy

@Suite("Phase 2: refresh policy")
struct RefreshPolicyTests {
    @Test func decisions() {
        #expect(RefreshPolicy.decide(strategy: .passive, secondsSinceNewestFix: .max, stalenessLimitSeconds: 60) == .readOnly("passive"))
        #expect(RefreshPolicy.decide(strategy: .scheduledLaunch, secondsSinceNewestFix: 0, stalenessLimitSeconds: 1500) == .launch("scheduled"),
                "E3 strategy launches on EVERY poll — no staleness gate")
        #expect(RefreshPolicy.decide(strategy: .launchApp, secondsSinceNewestFix: 120, stalenessLimitSeconds: 1500) == .readOnly("data fresh (2m)"))
        #expect(RefreshPolicy.decide(strategy: .launchApp, secondsSinceNewestFix: 1600, stalenessLimitSeconds: 1500) == .launch("data 26m stale"))
        #expect(RefreshPolicy.decide(strategy: .launchApp, secondsSinceNewestFix: .max, stalenessLimitSeconds: 1500) == .launch("no fix yet"))
    }

    @Test func launchingStrategiesCannotPollFasterThanTheFloor() {
        var s = AppSettings(); s.refreshStrategy = .scheduledLaunch; s.pollIntervalMin = 10; s.pollIntervalMax = 20; s.findMyWaitSeconds = 99
        let t = RefreshPolicy.sanitized(s)
        #expect(t.pollIntervalMin == 45); #expect(t.pollIntervalMax >= 45); #expect(t.findMyWaitSeconds == 30)
        s.refreshStrategy = .passive
        #expect(RefreshPolicy.sanitized(s).pollIntervalMin == 10, "passive never launches, so no floor")
    }

    @Test func e3PresetMatchesTheValidatedConfiguration() {
        var s = AppSettings()
        RefreshPolicy.applyE3Preset(&s)
        #expect(s.refreshStrategy == .scheduledLaunch)
        #expect(s.pollIntervalMin == 45 && s.findMyWaitSeconds == 15 && s.randomizeInterval == false)
    }

    @Test func removedKickstartDecodesAsPassiveAndKeepsOtherSettings() throws {
        let json = #"{"refreshStrategy":"kickstart","pollIntervalMin":77,"mqttPort":1999,"trackedPeople":[]}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(s.refreshStrategy == .passive)
        #expect(s.pollIntervalMin == 77 && s.mqttPort == 1999)
        #expect(s.keepMacAwakeWhileTracking == false)
        let e3 = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"refreshStrategy":"scheduledLaunch"}"#.utf8))
        #expect(e3.refreshStrategy == .scheduledLaunch)
    }

    @Test func kickstartAndAgentRestartsAreGoneFromTheApp() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("FollowMyFriends")
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
        for case let u as URL in e where u.pathExtension == "swift" {
            let t = try String(contentsOf: u, encoding: .utf8)
            #expect(!t.contains("launchctl"), "\(u.lastPathComponent)")
            #expect(!t.contains("kickstartAgent"), "\(u.lastPathComponent)")
            if u.lastPathComponent != "FindMyLauncher.swift" {
                #expect(!t.contains(".terminate()"), "only the launcher may terminate apps: \(u.lastPathComponent)")
            }
        }
    }
}

// MARK: - Launcher ownership

@Suite("Phase 2: Find My process ownership", .serialized)
@MainActor
struct LauncherOwnershipTests {
    @Test func launchesHiddenWaitsThenTerminatesOnlyItsOwnInstance() async throws {
        let ws = MockWorkspace()
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(50))
        let t0 = Date()
        #expect(await l.triggerRefresh(waitSeconds: 0) == .launched)
        #expect(ws.opens == 1)
        #expect(Date().timeIntervalSince(t0) < 1)
        let ours = try #require(l.ownedPID)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(ws.terminated.isEmpty, "nothing is terminated until the caller's read has finished")
        ws.instances.append(FindMyInstance(pid: 999, isActive: false))          // user opens Find My meanwhile
        l.releaseAfterRead()
        #expect(await waitUntil(1) { ws.terminated == [ours] })
        #expect(ws.instances.map(\.pid) == [999], "the user's instance is never terminated")
    }

    @Test func userOpenedFindMyIsNeverLaunchedOverOrTerminated() async {
        let ws = MockWorkspace()
        ws.instances = [FindMyInstance(pid: 42, isActive: false)]
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(10))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .userInstanceRunning)
        l.terminateOwnedInstance()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(ws.opens == 0); #expect(ws.terminated.isEmpty)
    }

    @Test func instanceBroughtToFrontByUserIsLeftRunning() async {
        let ws = MockWorkspace()
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(100))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .launched)
        let pid = l.ownedPID!
        l.releaseAfterRead()
        ws.activate(pid)
        ws.deactivate(pid)                       // user switches away again before the timer
        try? await Task.sleep(for: .milliseconds(250))
        #expect(ws.terminated.isEmpty, "activation permanently ends ownership")
        #expect(l.ownedPID == nil)
    }

    @Test func leftoverOwnInstanceIsReplacedNotReused() async {
        let ws = MockWorkspace()
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60))   // termination still pending
        _ = await l.triggerRefresh(waitSeconds: 0)
        let first = l.ownedPID!
        #expect(await l.triggerRefresh(waitSeconds: 0) == .launched)
        #expect(ws.terminated == [first]); #expect(ws.opens == 2); #expect(l.ownedPID != first)
    }

    @Test func launchFailureIsReportedAndNothingIsOwned() async {
        let ws = MockWorkspace()
        ws.openError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "simulated"])
        let l = FindMyLauncher(workspace: ws)
        #expect(await l.triggerRefresh(waitSeconds: 0) == .failed("simulated"))
        #expect(l.ownedPID == nil)
    }

    @Test func stopTrackingTerminatesOnlyOwnedInstance() async {
        let ws = MockWorkspace()
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60))
        _ = await l.triggerRefresh(waitSeconds: 0)
        let ours = l.ownedPID!
        ws.instances.append(FindMyInstance(pid: 7, isActive: false))
        l.cancelSession()
        #expect(ws.terminated == [ours])
        #expect(ws.instances.map(\.pid) == [7])
    }

    @Test func hiddenOnlyOnceLaunchFinishesIsStillOurs() async {
        // Measured on macOS 27: isHidden=false when openApplication
        // returns, true ~1 s later. Our own hidden launch must still be owned and quit.
        let ws = MockWorkspace(); ws.hiddenAfter = .milliseconds(300)
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(10))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .launched)
        let ours = try! #require(l.ownedPID)
        l.cancelSession()
        #expect(ws.terminated == [ours])
    }

    @Test func activationDuringHideSettleIsNeverClaimed() async {
        let ws = MockWorkspace(); ws.hiddenAfter = .milliseconds(600); ws.activateAfterReturn = .milliseconds(150)
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(10))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned)
        #expect(l.ownedPID == nil)
        l.cancelSession()
        #expect(ws.terminated.isEmpty)
    }

    @Test func instanceThatNeverHidesIsNotClaimed() async {
        let ws = MockWorkspace(); ws.hiddenAfter = .seconds(60)
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(10), hideSettleTimeout: .milliseconds(400))
        let t0 = ContinuousClock.now
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned)
        #expect(ContinuousClock.now - t0 < .seconds(2), "the settle wait is bounded")
        l.cancelSession()
        #expect(ws.terminated.isEmpty)
    }

    @Test func userOpeningFindMyDuringLaunchIsNeverClaimed() async {
        let ws = MockWorkspace(); ws.userOpensDuringLaunch = true
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(10), hideSettleTimeout: .milliseconds(300))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned)
        #expect(l.ownedPID == nil)
        l.releaseAfterRead(); l.cancelSession()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(ws.terminated.isEmpty)
    }

    @Test func activationWhileLaunchPendingPreventsOwnership() async {
        let ws = MockWorkspace(); ws.activateDuringLaunch = true
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(10))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned)
        l.cancelSession()
        #expect(ws.terminated.isEmpty)
    }

    @Test func missingLaunchDateFailsClosed() async {
        let ws = MockWorkspace(); ws.missingLaunchDate = true
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(10))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned, "unprovable identity is never owned")
        l.cancelSession()
        #expect(ws.terminated.isEmpty)
    }

    @Test func reusedPIDIsNeverTerminated() async {
        let ws = MockWorkspace()
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60))
        _ = await l.triggerRefresh(waitSeconds: 0)
        let pid = l.ownedPID!
        // our process exits; an unrelated Find My process later gets the same PID
        ws.instances = [FindMyInstance(pid: pid, isActive: false, launchDate: Date().addingTimeInterval(30))]
        l.cancelSession()
        #expect(ws.terminated.isEmpty, "identity is PID + launch date")
    }

    @Test func stopWhileLaunchPendingDisposesOfTheLateInstance() async {
        let ws = MockWorkspace(); ws.openDelay = .milliseconds(200)
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60))
        let t = Task { @MainActor in await l.triggerRefresh(waitSeconds: 0) }
        try? await Task.sleep(for: .milliseconds(50))
        l.cancelSession()                                   // Stop Tracking while openHidden is pending
        #expect(await t.value == .failed("tracking stopped"))
        #expect(ws.terminated.count == 1, "the instance that arrived after Stop is quit")
        #expect(l.ownedPID == nil)
    }

    @Test func slowlyExitingPreviousInstanceIsNotMistakenForTheUsers() async {
        let ws = MockWorkspace(); ws.slowExit = true
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60), exitWait: .milliseconds(200))
        _ = await l.triggerRefresh(waitSeconds: 0)
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notAttempted("previous Find My instance is still exiting"))
        #expect(ws.opens == 1, "no second instance launched over a still-exiting one")
    }

    // Regression: a launch that hid too slowly was abandoned, and every later poll then
    // mistook it for the user's Find My and skipped the refresh, indefinitely.
    @Test func launchThatHidesTooLateIsReclaimedAtTheNextPoll() async {
        let ws = MockWorkspace(); ws.hiddenAfter = .milliseconds(400)
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60), hideSettleTimeout: .milliseconds(100))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned)
        let leaked = ws.instances[0].pid
        #expect(ws.terminated.isEmpty)
        #expect(await waitUntil(3) { ws.instances.first?.isHidden == true })
        ws.hiddenAfter = nil
        #expect(await l.triggerRefresh(waitSeconds: 0) == .launched, "refreshing resumes")
        #expect(ws.terminated == [leaked]); #expect(ws.opens == 2)
    }

    // Regression: an instance that outlived our quit request was forgotten after one poll.
    @Test func instanceThatIgnoredQuitIsRetriedAndNeverBecomesTheUsers() async {
        let ws = MockWorkspace(); ws.slowExit = true
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60), exitWait: .milliseconds(100))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .launched)
        for _ in 0..<2 {
            #expect(await l.triggerRefresh(waitSeconds: 0) == .notAttempted("previous Find My instance is still exiting"))
        }
        ws.slowExit = false
        #expect(await l.triggerRefresh(waitSeconds: 0) == .launched, "recovers as soon as it can exit")
        #expect(ws.opens == 2)
    }

    @Test func lateHidingLaunchTheUserActivatedIsNeverReclaimed() async {
        let ws = MockWorkspace(); ws.hiddenAfter = .seconds(60)
        let l = FindMyLauncher(workspace: ws, terminateDelay: .milliseconds(10), hideSettleTimeout: .milliseconds(100))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned)
        let pid = ws.instances[0].pid
        ws.activate(pid)                                    // the user looks at it, then hides it
        ws.instances = ws.instances.map { FindMyInstance(pid: $0.pid, isActive: false, launchDate: $0.launchDate, isHidden: true) }
        #expect(await l.triggerRefresh(waitSeconds: 0) == .userInstanceRunning)
        l.cancelSession()
        #expect(ws.terminated.isEmpty); #expect(ws.opens == 1)
    }

    @Test func instanceTheUserActivatedAfterAnIgnoredQuitIsLeftAlone() async {
        let ws = MockWorkspace(); ws.slowExit = true
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60), exitWait: .milliseconds(100))
        _ = await l.triggerRefresh(waitSeconds: 0)
        let pid = l.ownedPID!
        l.cancelSession()
        #expect(ws.terminated == [pid])
        ws.activate(pid); ws.deactivate(pid)
        #expect(await l.triggerRefresh(waitSeconds: 0) == .userInstanceRunning)
        #expect(ws.terminated == [pid], "no further quit request")
    }

    @Test func stopTrackingQuitsALaunchThatHidLate() async {
        let ws = MockWorkspace(); ws.hiddenAfter = .milliseconds(400)
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60), hideSettleTimeout: .milliseconds(100))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned)
        let pid = ws.instances[0].pid
        #expect(await waitUntil(3) { ws.instances.first?.isHidden == true })
        l.cancelSession()
        #expect(ws.terminated == [pid])
    }

    @Test func reusedPIDOfALateHidingLaunchIsNeverTerminated() async {
        let ws = MockWorkspace(); ws.hiddenAfter = .seconds(60)
        let l = FindMyLauncher(workspace: ws, terminateDelay: .seconds(60), hideSettleTimeout: .milliseconds(100))
        #expect(await l.triggerRefresh(waitSeconds: 0) == .notOwned)
        ws.instances = [FindMyInstance(pid: ws.instances[0].pid, isActive: false, launchDate: Date().addingTimeInterval(30))]
        #expect(await l.triggerRefresh(waitSeconds: 0) == .userInstanceRunning)
        #expect(ws.terminated.isEmpty)
    }

    @Test func trackingActivityLifecycle() {
        let a = TrackingActivity()
        a.begin(keepAwake: false); #expect(a.isActive); #expect(!a.keepsSystemAwake)
        a.begin(keepAwake: true); #expect(a.keepsSystemAwake)
        a.end(); #expect(!a.isActive)
    }
}

// MARK: - E3 cadence through the real scheduler + pipeline + coordinator

@Suite("Phase 2: scheduled hidden-launch cadence", .serialized)
@MainActor
struct ScheduledLaunchCadenceTests {
    func run(strategy: RefreshStrategy, freshness: Int = .max, seconds: Double, hammer: Bool = false)
        async -> (polls: [Date], launcher: MockLauncher, reads: FakeReader, pipeline: PollPipeline) {
        let scale = 0.01                                   // 45 s → 0.45 s, 15 s → 0.15 s
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s); s.refreshStrategy = strategy
        let fake = FakeReader(delay: 0.02)
        let c = ReadCoordinator { try await fake.read() }; c.activate()
        let launcher = MockLauncher(scale: scale)
        let origin = Date()
        let pipeline = PollPipeline(launcher: launcher, requestRead: { await c.requestRead(.poll) },
                                    freshness: { freshness }, settings: { s }, log: { _, _ in },
                                    now: { Date().timeIntervalSince(origin) / scale })   // simulated monotonic time
        let sched = TrackingScheduler(settings: RefreshPolicy.sanitized(s), timeScale: scale)
        var polls: [Date] = []
        sched.onPoll = { polls.append(Date()); await pipeline.runPoll() }
        let h = Task { @MainActor in
            while hammer, !Task.isCancelled { c.requestReadDetached(.wal); try? await Task.sleep(for: .milliseconds(20)) }
        }
        sched.start()
        try? await Task.sleep(for: .seconds(seconds))
        sched.stop(); h.cancel(); c.deactivate()
        return (polls, launcher, fake, pipeline)
    }

    @Test func scheduledLaunchTriggersOnEveryPollAtTheE3Cycle() async {
        let r = await run(strategy: .scheduledLaunch, seconds: 3.3)
        let gaps = zip(r.polls, r.polls.dropFirst()).map { $1.timeIntervalSince($0) }
        #expect(r.polls.count >= 4)
        #expect(r.launcher.triggers.count == r.pipeline.polls, "a launch on every poll")
        // E3 cycle scaled: 45 s delay after completion + 15 s wait + read ≈ 0.60–0.65 s
        #expect(gaps.allSatisfy { $0 > 0.58 && $0 < 0.75 }, "gaps \(gaps)")
    }

    @Test func quickReadsNeverSkipOrDelayScheduledLaunches() async {
        let r = await run(strategy: .scheduledLaunch, seconds: 3.3, hammer: true)
        let gaps = zip(r.polls, r.polls.dropFirst()).map { $1.timeIntervalSince($0) }
        #expect(r.polls.count >= 4, "the test must actually exercise polls")
        #expect(r.launcher.triggers.count == r.pipeline.polls)
        #expect(gaps.allSatisfy { $0 < 0.9 }, "no 107-s-style skipped cycle: \(gaps)")
        #expect(r.reads.maxActive == 1)
    }

    @Test func longInFlightWALReadNeitherSkipsThePollNorLetsFindMyQuitBeforeTheRead() async {
        let scale = 0.01
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s)
        let fake = FakeReader(delay: 0.3)                      // a WAL read far longer than usual
        let c = ReadCoordinator { try await fake.read() }; c.activate()
        let launcher = MockLauncher(scale: scale)
        launcher.onTrigger = { c.requestReadDetached(.wal) }   // WAL read in flight as each poll launches
        let origin = Date()
        var pollReadRequested: [Date] = [], pollReadDone: [Date] = []
        let pipeline = PollPipeline(launcher: launcher,
                                    requestRead: {
                                        pollReadRequested.append(Date())
                                        await c.requestRead(.poll)          // returns after a read that STARTED after this request
                                        pollReadDone.append(Date())
                                    },
                                    freshness: { .max }, settings: { s }, log: { _, _ in },
                                    now: { Date().timeIntervalSince(origin) / scale })
        let sched = TrackingScheduler(settings: s, timeScale: scale)
        var polls: [Date] = []
        sched.onPoll = { polls.append(Date()); await pipeline.runPoll() }
        sched.start()
        try? await Task.sleep(for: .seconds(4))
        sched.stop(); c.deactivate()
        #expect(polls.count >= 4)
        #expect(launcher.triggers.count == polls.count, "every poll launched")
        #expect(launcher.releases.count >= polls.count - 1)
        for (i, rel) in launcher.releases.enumerated() {
            // The read serving THIS poll's request (identified by the request, not by timing)
            // completed before Find My was released; and a read that started after the request
            // finished before the release.
            guard i < pollReadDone.count, i < pollReadRequested.count else {
                Issue.record("poll \(i): Find My released before its read even completed"); continue
            }
            #expect(pollReadDone[i] <= rel, "poll \(i): its own read completed before release")
            let served = zip(fake.starts, fake.ends).contains { $0.0 >= pollReadRequested[i] && $0.1 <= rel }
            #expect(served, "poll \(i): a read started after the poll request and ended before release")
        }
        let gaps = zip(polls, polls.dropFirst()).map { $1.timeIntervalSince($0) }
        // Expected cycle: in-flight WAL read ends at +0.30, poll read +0.30…+0.60, then the
        // 0.45 s interval → ≈1.05 s. A skipped or postponed cycle would add ≥ 0.45 s (≥1.5 s).
        #expect(gaps.allSatisfy { $0 < 1.25 }, "gaps \(gaps)")
    }

    @Test func launchFloorAppliesToManualAndRestartedPolls() async {
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s)
        let launcher = MockLauncher(scale: 0)
        var clock = 1_000.0
        var reads = 0
        let p = PollPipeline(launcher: launcher, requestRead: { reads += 1 }, freshness: { .max },
                             settings: { s }, log: { _, _ in }, now: { clock })
        await p.runPoll()                                       // scheduled launch
        clock += 10; await p.runPoll()                          // manual refresh 10 s later
        #expect(launcher.triggers.count == 1); #expect(p.floorDeferrals == 1); #expect(reads == 2)
        clock += 40; await p.runPoll()                          // 50 s after the launch
        #expect(launcher.triggers.count == 2)
        launcher.outcome = .failed("tracking stopped")          // a launch interrupted by Stop…
        clock += 50; await p.runPoll()
        launcher.outcome = .launched
        clock += 5; await p.runPoll()                           // …still counts toward the floor
        #expect(launcher.triggers.count == 3); #expect(p.floorDeferrals == 2)
        launcher.outcome = .notOwned                            // opened, ownership refused…
        clock += 50; await p.runPoll()
        launcher.outcome = .launched
        clock += 5; await p.runPoll()                           // …also counts toward the floor
        #expect(launcher.triggers.count == 4); #expect(p.floorDeferrals == 3)
        launcher.outcome = .userInstanceRunning                 // user's Find My already open: no launch attempted
        clock += 50; await p.runPoll()
        launcher.outcome = .launched
        clock += 1; await p.runPoll()
        #expect(launcher.triggers.count == 6, "no open was attempted, so the floor is not consumed")
    }

    @Test func pollStoppedDuringLaunchRequestsNoReadInTheNextSession() async {
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s)
        let launcher = MockLauncher(scale: 0)
        var session = 1, reads = 0
        launcher.onTrigger = { session += 1 }                   // Stop + Start while the launch is pending
        let p = PollPipeline(launcher: launcher, requestRead: { reads += 1 }, freshness: { .max },
                             settings: { s }, log: { _, _ in }, sessionID: { session })
        await p.runPoll()
        #expect(reads == 0); #expect(launcher.releases.isEmpty)
    }

    @Test func passiveNeverLaunches() async {
        let r = await run(strategy: .passive, seconds: 1.2)
        #expect(r.pipeline.polls >= 1); #expect(r.launcher.triggers.isEmpty)
    }

    @Test func launchWhenStaleRespectsFreshness() async {
        let fresh = await run(strategy: .launchApp, freshness: 60, seconds: 1.2)
        #expect(fresh.pipeline.polls >= 1); #expect(fresh.launcher.triggers.isEmpty)
        let stale = await run(strategy: .launchApp, freshness: 3600, seconds: 1.2)
        #expect(stale.launcher.triggers.count == stale.pipeline.polls)
    }
}
