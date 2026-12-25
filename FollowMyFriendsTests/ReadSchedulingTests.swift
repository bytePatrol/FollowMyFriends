import Foundation
import Testing

// MARK: - helpers

@MainActor
func waitUntil(_ timeout: Double, _ cond: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return cond()
}

func append(_ path: String, _ bytes: Int = 64) {
    let fh = FileHandle(forWritingAtPath: path)!
    fh.seekToEndOfFile(); fh.write(Data(repeating: 0xAB, count: bytes)); try? fh.close()
}

func tempWALPath(create: Bool) throws -> (URL, String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fmf-watch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let p = dir.appendingPathComponent("LocalStorage.db-wal").path
    if create { FileManager.default.createFile(atPath: p, contents: Data(count: 32)) }
    return (dir, p)
}

/// The scheduler's own sequence of events. A dropped, reset or postponed poll shows up as an
/// extra or wrong wait, so cadence is checked without upper limits on wall-clock time, which
/// macOS timer coalescing makes unreliable.
@MainActor
final class CadenceLog {
    enum Event: Equatable { case wait(TimeInterval), pollStart, pollEnd }
    private(set) var events: [Event] = []
    private var times: [ContinuousClock.Instant] = []
    var completed: Int { events.count { $0 == .pollEnd } }

    private func record(_ e: Event) { events.append(e); times.append(.now) }

    func attach(to sched: TrackingScheduler) { sched.onWait = { [weak self] in self?.record(.wait($0)) } }

    func poll(_ body: @MainActor () async -> Void) async {
        record(.pollStart); await body(); record(.pollEnd)
    }

    /// Exactly wait → start → end, repeated: each wait begins only after the previous poll ended,
    /// is for the full interval, and really elapses before the next poll starts.
    func expectOneFullWaitBeforeEveryPoll(of interval: TimeInterval, scale: Double,
                                          sourceLocation: SourceLocation = #_sourceLocation) {
        let cycle: [Event] = [.wait(interval), .pollStart, .pollEnd]
        let expected = events.indices.map { cycle[$0 % 3] }
        #expect(events == expected, sourceLocation: sourceLocation)
        for i in events.indices.dropFirst() where events[i] == .pollStart {
            let waited = times[i] - times[i - 1]
            #expect(waited >= .seconds(interval * scale), "polled early, after \(waited)", sourceLocation: sourceLocation)
        }
    }
}

/// Reader stand-in: measures concurrency, counts calls, configurable latency.
final class FakeReader: @unchecked Sendable {
    private let lock = NSLock()
    private var _active = 0, _maxActive = 0, _calls = 0
    private var _starts: [Date] = []
    private var _ends: [Date] = []
    let delay: Double
    init(delay: Double) { self.delay = delay }
    var maxActive: Int { lock.withLock { _maxActive } }
    var calls: Int { lock.withLock { _calls } }
    var starts: [Date] { lock.withLock { _starts } }
    var ends: [Date] { lock.withLock { _ends } }
    func read() async throws -> [FriendRecord] {
        let n: Int = lock.withLock {
            _calls += 1; _active += 1; _maxActive = max(_maxActive, _active); _starts.append(Date()); return _calls
        }
        try? await Task.sleep(for: .seconds(delay))
        lock.withLock { _active -= 1; _ends.append(Date()) }
        return [FriendRecord(handleIdentifier: "read-\(n)", handleServerIdentifier: "s", locationBlob: nil)]
    }
}

// MARK: - WAL watcher

@Suite("P1-B WAL watcher", .serialized)
@MainActor
struct WALWatcherTests {
    @Test func rapidConsecutiveWritesAreCoalesced() async throws {
        let (dir, p) = try tempWALPath(create: true); defer { try? FileManager.default.removeItem(at: dir) }
        let w = WALWatcher(maxLatency: .milliseconds(200), safetyInterval: .seconds(30))
        var fires = 0
        w.onWALWritten = { _ in fires += 1 }
        w.start(walPath: p); defer { w.stop() }
        for _ in 0..<50 { append(p) }
        #expect(await waitUntil(1.5) { fires >= 1 })
        try await Task.sleep(for: .milliseconds(400))
        #expect(fires == 1, "50 rapid writes → one coalesced read request")
        #expect(w.stats.events >= 1)
    }

    @Test func continuousWritesDoNotPostponeReadsIndefinitely() async throws {
        let (dir, p) = try tempWALPath(create: true); defer { try? FileManager.default.removeItem(at: dir) }
        let w = WALWatcher(maxLatency: .milliseconds(150), safetyInterval: .seconds(30))
        var fires = 0
        w.onWALWritten = { _ in fires += 1 }
        w.start(walPath: p); defer { w.stop() }
        let end = Date().addingTimeInterval(1.5)
        while Date() < end { append(p); try await Task.sleep(for: .milliseconds(30)) }
        let duringStream = fires
        #expect(duringStream >= 4, "a write every 30 ms must still produce reads (got \(duringStream)); the old restart-on-every-event debounce produced none")
    }

    @Test func walReplacementIsDetectedAndRearmed() async throws {
        let (dir, p) = try tempWALPath(create: true); defer { try? FileManager.default.removeItem(at: dir) }
        let w = WALWatcher(maxLatency: .milliseconds(100), safetyInterval: .seconds(30))
        var triggers: [WALWatcher.Trigger] = []
        w.onWALWritten = { triggers.append($0) }
        w.start(walPath: p); defer { w.stop() }
        let tmp = dir.appendingPathComponent("new-wal").path
        FileManager.default.createFile(atPath: tmp, contents: Data(count: 64))
        #expect(rename(tmp, p) == 0)                      // atomic replace: new inode at the same path
        #expect(await waitUntil(2) { triggers.contains(.replaced) })
        #expect(w.stats.rearms >= 1)
        let before = triggers.count
        append(p)                                          // writes to the NEW file must be seen
        #expect(await waitUntil(2) { triggers.count > before })
    }

    @Test func deletionAndRecreationAreDetected() async throws {
        let (dir, p) = try tempWALPath(create: true); defer { try? FileManager.default.removeItem(at: dir) }
        let w = WALWatcher(maxLatency: .milliseconds(100), safetyInterval: .seconds(30))
        var fires = 0
        w.onWALWritten = { _ in fires += 1 }
        w.start(walPath: p); defer { w.stop() }
        try FileManager.default.removeItem(atPath: p)
        try await Task.sleep(for: .milliseconds(300))
        let afterDelete = fires
        FileManager.default.createFile(atPath: p, contents: Data(count: 32))
        #expect(await waitUntil(2) { fires > afterDelete && w.isArmed })
        let n = fires
        append(p)
        #expect(await waitUntil(2) { fires > n })
    }

    @Test func missingWALAtStartIsPickedUpWhenCreated() async throws {
        let (dir, p) = try tempWALPath(create: false); defer { try? FileManager.default.removeItem(at: dir) }
        let w = WALWatcher(maxLatency: .milliseconds(100), safetyInterval: .seconds(30))
        var triggers: [WALWatcher.Trigger] = []
        w.onWALWritten = { triggers.append($0) }
        w.start(walPath: p); defer { w.stop() }
        #expect(!w.isArmed)
        FileManager.default.createFile(atPath: p, contents: Data(count: 32))
        #expect(await waitUntil(2) { triggers.contains(.created) && w.isArmed })
    }

    @Test func safetyCheckCatchesMissedEvents() async throws {
        let (dir, p) = try tempWALPath(create: true); defer { try? FileManager.default.removeItem(at: dir) }
        let w = WALWatcher(maxLatency: .milliseconds(50), safetyInterval: .milliseconds(200))
        w.ignoreFileSystemEventsForTesting = true          // simulate lost kqueue notifications
        var triggers: [WALWatcher.Trigger] = []
        w.onWALWritten = { triggers.append($0) }
        w.start(walPath: p); defer { w.stop() }
        append(p)
        #expect(await waitUntil(2) { triggers.contains(.safetyCheck) })
        #expect(w.stats.safetyDetections >= 1)
    }

    @Test func stopSilencesWatcher() async throws {
        let (dir, p) = try tempWALPath(create: true); defer { try? FileManager.default.removeItem(at: dir) }
        let w = WALWatcher(maxLatency: .milliseconds(50), safetyInterval: .milliseconds(100))
        var fires = 0
        w.onWALWritten = { _ in fires += 1 }
        w.start(walPath: p)
        w.stop()
        append(p)
        try await Task.sleep(for: .milliseconds(400))
        #expect(fires == 0)
    }
}

// MARK: - Read coordinator

@Suite("P1-B read coordination", .serialized)
@MainActor
struct ReadCoordinatorTests {
    @Test func requestsDuringActiveReadAreCoalescedNotDropped() async throws {
        let fake = FakeReader(delay: 0.2)
        let c = ReadCoordinator { try await fake.read() }
        var delivered = 0
        c.onRecords = { _, _ in delivered += 1 }
        c.activate()
        c.requestReadDetached(.wal)
        #expect(await waitUntil(1) { c.isReading })
        for _ in 0..<10 { c.requestReadDetached(.wal) }   // all arrive mid-read
        #expect(await waitUntil(3) { !c.isReading && fake.calls == 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.calls == 2, "10 requests during a read → exactly one follow-up read")
        #expect(delivered == 2)
        #expect(fake.maxActive == 1, "reads never overlap")
        #expect(c.stats.coalesced >= 10)
    }

    @Test func pollRequestGetsAReadThatStartedAfterIt() async throws {
        let fake = FakeReader(delay: 0.15)
        let c = ReadCoordinator { try await fake.read() }
        var lastReasons: Set<ReadCoordinator.Reason> = []
        c.onRecords = { _, r in lastReasons = r }
        c.activate()
        c.requestReadDetached(.wal)
        #expect(await waitUntil(1) { c.isReading })
        let requestedAt = Date()
        await c.requestRead(.poll)                        // previously: silently dropped here
        #expect(fake.calls == 2)
        #expect(fake.starts.last! >= requestedAt)
        #expect(lastReasons.contains(.poll))
    }

    @Test func stopDuringReadDiscardsResult() async throws {
        let fake = FakeReader(delay: 0.2)
        let c = ReadCoordinator { try await fake.read() }
        var delivered = 0
        c.onRecords = { _, _ in delivered += 1 }
        c.activate()
        c.requestReadDetached(.poll)
        #expect(await waitUntil(1) { c.isReading })
        c.deactivate()
        #expect(await waitUntil(2) { !c.isReading })
        #expect(delivered == 0, "results of a read finishing after Stop are never published")
        #expect(c.stats.discarded == 1)
    }

    @Test func deactivateReleasesWaitersPromptly() async throws {
        let fake = FakeReader(delay: 0.5)
        let c = ReadCoordinator { try await fake.read() }
        c.activate()
        c.requestReadDetached(.wal)
        #expect(await waitUntil(1) { c.isReading })
        var released = false
        Task { @MainActor in await c.requestRead(.poll); released = true }
        try await Task.sleep(for: .milliseconds(50))
        c.deactivate()
        #expect(await waitUntil(0.3) { released })
        #expect(await waitUntil(2) { !c.isReading })
        #expect(fake.calls == 1, "the queued follow-up read is cancelled by Stop")
    }

    @Test func startStopRestart() async throws {
        let fake = FakeReader(delay: 0.05)
        let c = ReadCoordinator { try await fake.read() }
        var delivered = 0
        c.onRecords = { _, _ in delivered += 1 }
        await c.requestRead(.poll)
        #expect(fake.calls == 0, "inactive coordinator ignores requests")
        for _ in 0..<3 {
            c.activate()
            await c.requestRead(.poll)
            c.deactivate()
        }
        #expect(fake.calls == 3)
        #expect(delivered == 3)
        #expect(fake.maxActive == 1)
    }
}

// MARK: - Scheduler

@Suite("P1-B poll scheduling", .serialized)
@MainActor
struct SchedulerTests {
    private func settings(min: Int = 45, wait: Int = 15) -> AppSettings {
        var s = AppSettings()
        s.pollIntervalMin = min; s.pollIntervalMax = 180; s.randomizeInterval = false   // E3 configuration
        s.findMyWaitSeconds = wait; s.nightModeEnabled = false
        return s
    }

    /// Regression for the E3 107-second cycles: continuous WAL reads must not drop,
    /// reset or postpone scheduled polls, and every poll must get its own fresh read.
    @Test func quickReadsDoNotPostponeOrDropScheduledPolls() async throws {
        let scale = 0.01                                    // 45 s → 0.45 s, 15 s → 0.15 s
        let fake = FakeReader(delay: 0.03)
        let c = ReadCoordinator { try await fake.read() }
        c.activate()
        let sched = TrackingScheduler(settings: settings(), timeScale: scale)
        let cadence = CadenceLog(); cadence.attach(to: sched)
        var pollsWithoutFreshRead = 0
        sched.onPoll = {
            await cadence.poll {
                try? await Task.sleep(for: .seconds(15 * scale))      // stands in for the Find My wait
                let asked = Date()
                await c.requestRead(.poll)
                if !(fake.starts.last.map { $0 >= asked } ?? false) { pollsWithoutFreshRead += 1 }
            }
        }
        let hammer = Task { @MainActor in
            while !Task.isCancelled { c.requestReadDetached(.wal); try? await Task.sleep(for: .milliseconds(20)) }
        }
        sched.start()
        let finished = await waitUntil(60) { cadence.completed >= 5 }
        sched.stop(); hammer.cancel(); c.deactivate()

        #expect(finished)
        cadence.expectOneFullWaitBeforeEveryPoll(of: 45, scale: scale)
        #expect(pollsWithoutFreshRead == 0, "every scheduled poll got a read that started after its request")
        #expect(fake.calls > cadence.completed, "WAL reads really ran alongside the polls")
        #expect(fake.maxActive == 1)
    }

    @Test func fixedIntervalIsMeasuredFromPollCompletion() async throws {
        let sched = TrackingScheduler(settings: settings(), timeScale: 0.01)
        let cadence = CadenceLog(); cadence.attach(to: sched)
        sched.onPoll = { await cadence.poll { try? await Task.sleep(for: .seconds(0.2)) } }
        sched.start()
        let finished = await waitUntil(60) { cadence.completed >= 4 }
        sched.stop()
        #expect(finished)
        cadence.expectOneFullWaitBeforeEveryPoll(of: 45, scale: 0.01)
    }

    @Test func manualRefreshDuringPollNeverOverlaps() async throws {
        let sched = TrackingScheduler(settings: settings(min: 45), timeScale: 0.01)
        var active = 0, maxActive = 0, polls = 0
        sched.onPoll = {
            active += 1; maxActive = max(maxActive, active); polls += 1
            try? await Task.sleep(for: .seconds(0.3))
            active -= 1
        }
        sched.start()
        #expect(await waitUntil(2) { active == 1 })
        #expect(sched.triggerManualPoll())
        #expect(await waitUntil(2) { polls == 2 })
        sched.stop()
        #expect(maxActive == 1)
    }

    @Test func stopAndRestartDuringPollNeverOverlaps() async throws {
        let sched = TrackingScheduler(settings: settings(min: 1), timeScale: 0.01)   // 10 ms interval
        var active = 0, maxActive = 0
        sched.onPoll = {
            active += 1; maxActive = max(maxActive, active)
            try? await Task.sleep(for: .seconds(0.3))
            active -= 1
        }
        sched.start()
        #expect(await waitUntil(2) { active == 1 })
        sched.stop()
        sched.start()                                      // new session while old poll still running
        try await Task.sleep(for: .seconds(0.8))
        sched.stop()
        #expect(maxActive == 1, "a new session's poll waits for the previous session's poll")
        #expect(sched.overlapsPrevented >= 1)
    }

    @Test func stopHaltsPolling() async throws {
        let sched = TrackingScheduler(settings: settings(min: 1), timeScale: 0.05)
        var polls = 0
        sched.onPoll = { polls += 1 }
        sched.start()
        #expect(await waitUntil(2) { polls >= 2 })
        sched.stop()
        let n = polls
        try await Task.sleep(for: .seconds(0.4))
        #expect(polls == n)
        #expect(!sched.isRunning)
    }

    @Test func nightModeSkipsScheduledPolls() async throws {
        var s = settings(min: 1)
        s.nightModeEnabled = true; s.nightModeStart = "00:00"; s.nightModeEnd = "23:59"
        let sched = TrackingScheduler(settings: s, timeScale: 0.05)
        var polls = 0
        sched.onPoll = { polls += 1 }
        sched.start()
        try await Task.sleep(for: .seconds(0.4))
        sched.stop()
        let cal = Calendar.current
        let inWindow = sched.isInNightWindow(Date()) || (cal.component(.hour, from: Date()) == 23 && cal.component(.minute, from: Date()) == 59)
        #expect(inWindow)
        #expect(polls == 0)
    }
}

// MARK: - Freshness and identifier matching

@Suite("P1-B freshness from source timestamps")
struct FreshnessTests {
    private func person(_ ts: Date?, active: Bool = true) -> TrackedPerson {
        var p = TrackedPerson(identifier: "+15550000000", isActive: active)
        if let ts {
            p.lastLocation = LocationUpdate(latitude: 1, longitude: 2, horizontalAccuracy: 5, verticalAccuracy: 0,
                                            altitude: 0, speed: -1, course: -1, timestamp: ts, motionActivityState: 0,
                                            publishReason: 0, locationLabel: "", findMyId: "")
        }
        return p
    }

    @Test func usesNewestSourceFixNotReadTime() {
        let now = Date()
        let people = [person(now.addingTimeInterval(-600)), person(now.addingTimeInterval(-90))]
        #expect(Freshness.secondsSinceNewestFix(people, now: now) == 90)
    }

    @Test func contactsWithoutLocationOrInactiveAreIgnored() {
        let now = Date()
        let people = [person(nil), person(now.addingTimeInterval(-30), active: false), person(now.addingTimeInterval(-120))]
        #expect(Freshness.secondsSinceNewestFix(people, now: now) == 120)
        #expect(Freshness.secondsSinceNewestFix([person(nil)], now: now) == Int.max)
    }

    @Test func identifierMatching() {
        #expect(IdentifierMatcher.matches("+15551234567", "+1 (555) 123-4567"))
        #expect(IdentifierMatcher.matches("+15551234567", "(555) 123-4567"))
        #expect(IdentifierMatcher.matches("Friend@Example.Invalid", "friend@example.invalid "))
        #expect(!IdentifierMatcher.matches("+15551234567", "+15551234568"))
        #expect(!IdentifierMatcher.matches("+15551234567", "1234567"))
        #expect(!IdentifierMatcher.matches("a@example.invalid", "b@example.invalid"))
        #expect(!IdentifierMatcher.matches("", ""))
    }
}
