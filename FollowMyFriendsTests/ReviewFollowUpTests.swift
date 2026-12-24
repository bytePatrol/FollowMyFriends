import Foundation
import Testing

/// Regression tests for the independent review findings and the explicit E3 timer
/// requirement. All data synthetic; MQTT on loopback only.

// MARK: - E3 timer regression (explicit)

@Suite("E3 timer regression", .serialized)
@MainActor
struct E3TimerRegressionTests {
    /// A WAL quick read is IN PROGRESS at the exact moment a scheduled refresh is due.
    /// Pre-Phase-1: the poll hit `guard !isRefreshing else { return }`, did nothing, and the
    /// next poll came a full interval later (E3: 11 cycles of 107 s instead of ~61 s).
    @Test func scheduledRefreshDuringQuickReadIsNeitherSkippedNorDelayed() async throws {
        let scale = 0.01                                     // 45 s → 0.45 s
        let fake = FakeReader(delay: 0.25)                   // a long quick read
        let c = ReadCoordinator { try await fake.read() }
        c.activate()
        var s = AppSettings(); s.pollIntervalMin = 45; s.pollIntervalMax = 180; s.randomizeInterval = false
        let sched = TrackingScheduler(settings: s, timeScale: scale)
        var pollStarts: [Date] = []
        var triggers = 0                                     // stands in for the Find My launch
        var freshReads = 0
        sched.onPoll = {
            pollStarts.append(Date())
            triggers += 1
            let asked = Date()
            await c.requestRead(.poll)
            if let last = fake.starts.last, last >= asked { freshReads += 1 }
        }
        let started = Date()
        sched.start()
        // Start a quick read 0.3 s in, so it is still running when the poll falls due at 0.45 s.
        try await Task.sleep(for: .seconds(0.3))
        c.requestReadDetached(.wal)
        #expect(await waitUntil(2) { pollStarts.count >= 1 })
        let firstPollDelay = pollStarts[0].timeIntervalSince(started)
        #expect(c.stats.coalesced >= 1 || fake.calls >= 2, "the poll's read request arrived during the quick read")
        #expect(abs(firstPollDelay - 0.45) < 0.1, "poll started on schedule (\(firstPollDelay) s), not one interval late")
        #expect(triggers == 1, "the refresh trigger ran — not silently skipped")
        #expect(await waitUntil(2) { freshReads == 1 }, "the poll received a read that started after its request")
        sched.stop(); c.deactivate()
    }
}

// MARK: - MQTT review findings

@Suite("Review: MQTT stop/restart and Last Will", .serialized)
@MainActor
struct MQTTReviewTests {
    private func service(_ broker: MockMQTTBroker) -> MQTTService {
        var s = AppSettings(); s.mqttHost = "127.0.0.1"; s.mqttPort = Int(broker.port); s.mqttTopicPrefix = "test/fmf/"
        var o = MQTTService.Options(); o.initialBackoff = 0.1; o.maxBackoff = 0.3; o.jitter = 0; o.offlineFlushTimeout = 0.5
        return MQTTService(settings: s, options: o, passwordProvider: { nil })
    }
    private let bridge = "test/fmf/fmf_bridge/availability"

    /// Review #1: Stop then immediate Start must not let the old stop tear down the new session.
    @Test func stopThenImmediateRestartKeepsNewSession() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let svc = service(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        broker.ackPublishes = false            // make the old stop wait for the full flush timeout
        svc.disconnect()
        #expect(svc.connectionState == .disconnected, "stop takes effect synchronously")
        broker.ackPublishes = true
        svc.connect()                           // restart while the old stop is still waiting
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        try await Task.sleep(for: .seconds(1.0))   // old stop's timeout elapses
        #expect(svc.connectionState == .connected, "new session survived the old stop")
        #expect(await waitUntil(2) { broker.retained[bridge] == "online" })
        await svc.shutdown()
    }

    /// Review #2: if "offline" is not acknowledged, close WITHOUT DISCONNECT so the broker's
    /// Last Will marks the bridge offline (a clean DISCONNECT would suppress it).
    @Test func unacknowledgedOfflineFallsBackToLastWill() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let svc = service(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        #expect(await waitUntil(2) { broker.retained[bridge] == "online" })
        broker.ackPublishes = false
        await svc.shutdown()
        #expect(await waitUntil(2) { broker.willsFired == 1 }, "the broker published the Last Will")
        #expect(broker.retained[bridge] == "offline")
        #expect(broker.gracefulDisconnects == 0, "no DISCONNECT sent, so the will fires")
    }

    @Test func acknowledgedOfflineUsesCleanDisconnect() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let svc = service(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        await svc.shutdown()
        #expect(await waitUntil(2) { broker.gracefulDisconnects == 1 })
        #expect(broker.retained[bridge] == "offline")
        #expect(broker.willsFired == 0, "confirmed offline + clean DISCONNECT: no will needed")
    }
}

// MARK: - People reconciliation, matching, log labels

@Suite("Review: HA reconciliation, matching, log labels")
struct PeopleReviewTests {
    let c = HAPublishConfig(topicPrefix: "homeassistant/device_tracker/")
    func p(_ name: String, _ n: Int, active: Bool = true) -> TrackedPerson {
        TrackedPerson(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!, name: name,
                      identifier: "+1555000000\(n)", isActive: active)
    }

    @Test func addingOrEnablingPersonPublishesDiscoveryWithoutReconnect() {
        var discovered: [UUID: String] = [:]
        let a = p("Alex One", 1), b = p("Blair Two", 2, active: false)
        var r = HAPublisher.reconcile(people: [a, b], discovered: &discovered, force: true, c)
        #expect(r.messages.contains { $0.topic == HAPublisher.discoveryTopic(a) })
        #expect(r.messages.contains { $0.topic == "homeassistant/device_tracker/blair_two/availability" && $0.payload == "offline" },
                "inactive person: stale retained 'online' is cleared on connect")
        #expect(!r.messages.contains { $0.topic == HAPublisher.discoveryTopic(b) })
        var b2 = b; b2.isActive = true                       // enabled while connected
        r = HAPublisher.reconcile(people: [a, b2], discovered: &discovered, force: false, c)
        #expect(r.messages.map(\.topic) == [HAPublisher.discoveryTopic(b2)])
        #expect(r.needState == [b2.id])
        r = HAPublisher.reconcile(people: [a, b2], discovered: &discovered, force: false, c)
        #expect(r.messages.isEmpty, "no churn when nothing changed")
    }

    @Test func disablingOrRemovingPersonMarksThemUnavailableWithoutCoordinates() {
        var discovered: [UUID: String] = [:]
        let a = p("Alex One", 1), b = p("Blair Two", 2)
        _ = HAPublisher.reconcile(people: [a, b], discovered: &discovered, force: true, c)
        var a2 = a; a2.isActive = false
        var r = HAPublisher.reconcile(people: [a2, b], discovered: &discovered, force: false, c)
        #expect(r.messages == [OutboundMessage(topic: "homeassistant/device_tracker/alex_one/availability", payload: "offline", retain: true)])
        r = HAPublisher.reconcile(people: [a2], discovered: &discovered, force: false, c)   // b removed
        #expect(r.messages == [OutboundMessage(topic: "homeassistant/device_tracker/blair_two/availability", payload: "offline", retain: true)])
        #expect(!r.messages.contains { $0.topic.hasSuffix("/attributes") || $0.payload.contains("latitude") })
        #expect(!r.messages.contains { $0.payload.isEmpty }, "retained discovery is never deleted automatically")
    }

    @Test func renameRetiresOldSlugAndDiscoversNewOne() {
        var discovered: [UUID: String] = [:]
        let a = p("Alex One", 1)
        _ = HAPublisher.reconcile(people: [a], discovered: &discovered, force: true, c)
        var renamed = a; renamed.name = "Alex Renamed"
        let r = HAPublisher.reconcile(people: [renamed], discovered: &discovered, force: false, c)
        #expect(r.messages.map(\.topic) == ["homeassistant/device_tracker/alex_one/availability",
                                            "homeassistant/device_tracker/alex_renamed/config"])
    }

    @Test func ambiguousNationalNumberIsRefused() {
        let handles = ["+15551234567", "+445551234567", "someone@example.invalid"]
        switch IdentifierMatcher.find("5551234567", in: handles, handle: { $0 }) {
        case .ambiguous(let n): #expect(n == 2)
        default: Issue.record("must be ambiguous, never an arbitrary pick")
        }
        switch IdentifierMatcher.find("+1 555 123 4567", in: handles, handle: { $0 }) {
        case .found(let h): #expect(h == "+15551234567", "exact normalized match wins")
        default: Issue.record("expected exact match")
        }
        switch IdentifierMatcher.find("(555) 123-4567", in: ["+15551234567"], handle: { $0 }) {
        case .found: break
        default: Issue.record("unique national-number match")
        }
        switch IdentifierMatcher.find("+15559999999", in: handles, handle: { $0 }) {
        case .none: break
        default: Issue.record("expected no match")
        }
    }

    @Test func logLabelNeverFallsBackToIdentifier() {
        let unnamed = TrackedPerson(identifier: "+15550001111")
        #expect(unnamed.displayName == "+15550001111")           // UI / HA entity name: unchanged
        #expect(!unnamed.logLabel.contains("5550001111"))
        #expect(unnamed.logLabel.hasPrefix("Person "))
        #expect(TrackedPerson(name: "Alex", identifier: "a@example.invalid").logLabel == "Alex")
    }
}

// MARK: - Second review pass

@Suite("Review pass 2")
struct ReviewPass2Tests {
    let c = HAPublishConfig(topicPrefix: "homeassistant/device_tracker/")
    func p(_ name: String, _ n: Int, active: Bool = true) -> TrackedPerson {
        TrackedPerson(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!, name: name,
                      identifier: "+1555000000\(n)", isActive: active)
    }

    @Test func removalWhileDisconnectedIsRetiredOnReconnect() {
        var discovered: [UUID: String] = [:]
        let a = p("Alex One", 1), b = p("Blair Two", 2)
        _ = HAPublisher.reconcile(people: [a, b], discovered: &discovered, force: true, c)
        // b removed while disconnected (or while the app was stopped; `discovered` is persisted)
        let r = HAPublisher.reconcile(people: [a], discovered: &discovered, force: true, c)
        #expect(r.messages.contains(OutboundMessage(topic: "homeassistant/device_tracker/blair_two/availability", payload: "offline", retain: true)))
        #expect(r.messages.contains { $0.topic == HAPublisher.discoveryTopic(a) })
        #expect(discovered.count == 1)
    }

    @Test func renameWhileDisconnectedIsRetiredOnReconnect() {
        var discovered: [UUID: String] = [:]
        let a = p("Alex One", 1)
        _ = HAPublisher.reconcile(people: [a], discovered: &discovered, force: true, c)
        var renamed = a; renamed.name = "Alex Renamed"
        let r = HAPublisher.reconcile(people: [renamed], discovered: &discovered, force: true, c)
        #expect(r.messages.contains(OutboundMessage(topic: "homeassistant/device_tracker/alex_one/availability", payload: "offline", retain: true)))
        #expect(r.messages.contains { $0.topic == "homeassistant/device_tracker/alex_renamed/config" })
    }

    @Test func duplicateExactRecordsAreAmbiguous() {
        struct R { let handle: String; let server: String }
        let rows = [R(handle: "+15551234567", server: "srv-a"), R(handle: "+1 555 123 4567", server: "srv-b")]
        switch IdentifierMatcher.find("+15551234567", in: rows, handle: { $0.handle }, recordKey: { $0.server }) {
        case .ambiguous(let n): #expect(n == 2)
        default: Issue.record("two different records for one handle must be ambiguous")
        }
        let same = [R(handle: "+15551234567", server: "srv-a"), R(handle: "+15551234567", server: "srv-a")]
        switch IdentifierMatcher.find("+15551234567", in: same, handle: { $0.handle }, recordKey: { $0.server }) {
        case .found(let r): #expect(r.server == "srv-a")
        default: Issue.record("duplicate rows of the same record are fine")
        }
    }

    /// A commit that shrinks the DB invalidates baseline pages above it; a later growth
    /// must supply them — a stale baseline page is never resurrected.
    @Test func truncatedBaselinePageIsNotResurrected() throws {
        let baseline = (1...8).map { Data(repeating: UInt8($0), count: 4096) }
        var overlay: [Int: Data] = [:]
        for k in 1...5 { overlay[k] = Data(repeating: 0xA0, count: 4096) }
        overlay[7] = Data(repeating: 0xB7, count: 4096); overlay[8] = Data(repeating: 0xB8, count: 4096)
        // shrank to 5, later grew to 8 but page 6 (stale in baseline) was not re-supplied
        #expect(throws: WALReadError.missingPage(6)) {
            try WALMerger.buildImage(baseline: baseline, overlay: overlay, dbSizePages: 8, minDbSizePages: 5)
        }
        overlay[6] = Data(repeating: 0xB6, count: 4096)
        let img = try WALMerger.buildImage(baseline: baseline, overlay: overlay, dbSizePages: 8, minDbSizePages: 5)
        #expect(img[6 * 4096 - 1] == 0xB6)
    }

    /// Real SQLite: shrink (VACUUM) then grow, in one WAL generation — reads correctly.
    @Test func shrinkThenGrowInOneGenerationReadsCorrectly() async throws {
        let fx = try SQLiteFixture()
        try fx.exec("CREATE TABLE junk(x BLOB)")
        for _ in 0..<40 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }
        try fx.commitVersion(1)
        try fx.checkpoint()
        try fx.exec("DELETE FROM junk"); try fx.exec("VACUUM")          // shrink
        try fx.exec("BEGIN")
        for _ in 0..<15 { try fx.exec("INSERT INTO junk VALUES(randomblob(3000))") }   // grow
        try fx.commitVersionInOpenTransaction(2)
        try fx.exec("COMMIT")
        let files = try EncryptedFixtureFiles()
        try files.write(try fx.snapshot())
        let reader = DatabaseReader()
        let v = versions(try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath))
        #expect(v == ["srv-0": 2, "srv-1": 2, "srv-2": 2])
        let scan = try #require(await reader.lastScan)
        #expect(try #require(scan.minDbSizePages) < scan.dbSizePages!)
    }
}
