import Foundation
import Testing

/// P1-D: MQTT reliability against an isolated loopback mock broker (never the owner's broker).
@Suite("P1-D MQTT reliability", .serialized)
@MainActor
struct MQTTReliabilityTests {
    static let prefix = "test/fmf/"

    private func makeService(_ broker: MockMQTTBroker, username: String = "",
                             options: MQTTService.Options? = nil) -> (MQTTService, Counter) {
        var s = AppSettings()
        s.mqttHost = "127.0.0.1"                 // loopback only
        s.mqttPort = Int(broker.port)
        s.mqttUsername = username
        s.mqttTopicPrefix = Self.prefix
        var o = options ?? MQTTService.Options()
        if options == nil { o.initialBackoff = 0.1; o.maxBackoff = 0.4; o.authFailureBackoff = 0.8; o.connectTimeout = 1; o.jitter = 0 }
        let svc = MQTTService(settings: s, options: o, passwordProvider: { "synthetic-test-password" })
        let counter = Counter()
        svc.onConnected = { counter.bump() }
        svc.onLog = { _, msg in counter.log(msg) }
        return (svc, counter)
    }

    private var bridgeTopic: String { HAPublisher.bridgeAvailabilityTopic(HAPublishConfig(topicPrefix: Self.prefix)) }

    @Test func connectSuccessRegistersWillAndPublishesOnline() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, counter) = makeService(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected && counter.connects == 1 })
        let c = try #require(broker.connects.first)
        #expect(c.willTopic == bridgeTopic)
        #expect(c.willPayload == "offline")
        #expect(c.willRetain)
        #expect(await waitUntil(2) { broker.retained[bridgeTopic] == "online" })
        await svc.shutdown()
    }

    @Test func recoversFromBrokerInterruption() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, counter) = makeService(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        broker.stop()                                            // broker crash / restart
        #expect(await waitUntil(3) { svc.connectionState != .connected })
        #expect(broker.retained[bridgeTopic] == "offline", "LWT delivered on unclean loss")
        try broker.start()
        #expect(await waitUntil(5) { svc.connectionState == .connected && counter.connects == 2 })
        #expect(await waitUntil(2) { broker.retained[bridgeTopic] == "online" })
        await svc.shutdown()
    }

    @Test func reconnectsAfterExtendedDowntimeWithoutAttemptCap() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        var o = MQTTService.Options(); o.initialBackoff = 0.05; o.maxBackoff = 0.15; o.connectTimeout = 0.5; o.jitter = 0
        let (svc, counter) = makeService(broker, options: o)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        broker.stop()
        try await Task.sleep(for: .seconds(3.5))                 // ≫ 10 attempts at the 0.15 s cap
        #expect(svc.stats.reconnectsScheduled > 10, "the old code gave up after 10 attempts")
        try broker.start()
        #expect(await waitUntil(5) { svc.connectionState == .connected && counter.connects == 2 })
        await svc.shutdown()
    }

    @Test func reconnectsAfterCleanRemoteDisconnect() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, counter) = makeService(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        broker.closeClients()                                    // broker closes the socket cleanly
        #expect(await waitUntil(5) { counter.connects == 2 && svc.connectionState == .connected },
                "pre-Phase-1 code never reconnected after a clean close")
        await svc.shutdown()
    }

    @Test func authenticationFailureRetriesSlowlyAndRecovers() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        broker.behaviour = .refuse(5)                            // not authorised
        let (svc, counter) = makeService(broker, username: "synthetic-user")
        svc.connect()
        #expect(await waitUntil(3) { svc.stats.authRejections >= 1 })
        #expect(svc.connectionState != .connected)
        #expect(broker.connects.first?.hasUsername == true && broker.connects.first?.hasPassword == true)
        try await Task.sleep(for: .seconds(0.5))
        #expect(broker.connects.count == 1, "no hammering: auth failures use the long backoff")
        broker.behaviour = .accept                               // credentials fixed on the broker
        #expect(await waitUntil(4) { svc.connectionState == .connected && counter.connects == 1 })
        #expect(!counter.logs.joined().contains("synthetic-test-password"), "password never logged")
        #expect(!counter.logs.joined().contains("synthetic-user"))
        await svc.shutdown()
    }

    @Test func repeatedFailuresBackOffExponentiallyWithCap() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        broker.behaviour = .refuse(3)                            // server unavailable (transient)
        var o = MQTTService.Options(); o.initialBackoff = 0.1; o.maxBackoff = 0.4; o.connectTimeout = 1; o.jitter = 0
        let (svc, _) = makeService(broker, options: o)
        svc.connect()
        #expect(await waitUntil(6) { broker.connects.count >= 6 })
        let at = broker.connects.map(\.at)
        let gaps = zip(at, at.dropFirst()).map { $1.timeIntervalSince($0) }
        #expect(gaps[0] < gaps[2], "backoff grows: \(gaps)")
        #expect(gaps.allSatisfy { $0 < 0.4 + 0.25 }, "bounded by maxBackoff: \(gaps)")
        #expect(svc.connectionState == .reconnecting, "a transient refusal keeps retrying (CocoaMQTT alone would stop)")
        await svc.shutdown()
    }

    @Test func connectWithoutCONNACKTimesOutAndRetries() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        broker.behaviour = .ignore                               // TCP up, broker never answers
        let (svc, counter) = makeService(broker)
        svc.connect()
        #expect(await waitUntil(6) { svc.stats.connectTimeouts >= 1 })
        broker.behaviour = .accept
        #expect(await waitUntil(6) { svc.connectionState == .connected && counter.connects == 1 })
        await svc.shutdown()
    }

    @Test func deliberateStopPublishesOfflineAndNeverReconnects() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, counter) = makeService(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        await svc.shutdown()
        #expect(svc.connectionState == .disconnected)
        #expect(await waitUntil(2) { broker.gracefulDisconnects == 1 })
        #expect(broker.retained[bridgeTopic] == "offline")
        let n = broker.connects.count
        try await Task.sleep(for: .seconds(1))
        #expect(broker.connects.count == n, "no reconnect after Stop Tracking")
        // restart
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected && counter.connects == 2 })
        #expect(await waitUntil(2) { broker.retained[bridgeTopic] == "online" })
        await svc.shutdown()
    }

    @Test func publishesOnlyWhileConnected() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, _) = makeService(broker)
        svc.publish([OutboundMessage(topic: "test/fmf/x/attributes", payload: "{}", retain: true)])  // not connected
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        svc.publish([OutboundMessage(topic: "test/fmf/y/attributes", payload: "{}", retain: true)])
        #expect(await waitUntil(2) { broker.retained["test/fmf/y/attributes"] != nil })
        #expect(broker.retained["test/fmf/x/attributes"] == nil, "messages are not queued while offline; state resyncs on connect")
        await svc.shutdown()
    }

    @Test func emptyHostMeansDisabledAndNeverConnects() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        var s = AppSettings()
        s.mqttHost = "127.0.0.1"
        s.mqttPort = Int(broker.port)
        s.mqttHost.removeAll()                                   // MQTT off (empty host); keeps the loopback audit strict
        let svc = MQTTService(settings: s, passwordProvider: { "" })
        svc.connect()
        try await Task.sleep(for: .seconds(1))
        #expect(!svc.isConfigured)
        #expect(svc.connectionState == .disconnected)
        #expect(svc.stats.connectAttempts == 0 && svc.stats.reconnectsScheduled == 0, "no retry loop on an empty host")
        await svc.shutdown()
    }

    private func loopbackSettings(_ broker: MockMQTTBroker, prefix: String = MQTTReliabilityTests.prefix) -> AppSettings {
        var s = AppSettings()
        s.mqttHost = "127.0.0.1"
        s.mqttPort = Int(broker.port)
        s.mqttTopicPrefix = prefix
        return s
    }

    @Test func clearingHostWhileConnectedStopsPublishing() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, _) = makeService(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        var off = loopbackSettings(broker); off.mqttHost.removeAll()
        svc.configure(with: off)                                 // owner clears the host while tracking
        #expect(svc.connectionState == .disconnected)
        #expect(await waitUntil(3) { broker.retained[bridgeTopic] == "offline" }, "offline flushed to the old broker")
        svc.publish([OutboundMessage(topic: "test/fmf/z/attributes", payload: "{}", retain: true)])
        let n = broker.connects.count
        try await Task.sleep(for: .seconds(1))
        #expect(broker.connects.count == n && svc.connectionState == .disconnected, "no reconnect while disabled")
        #expect(broker.retained["test/fmf/z/attributes"] == nil, "nothing published while disabled")
        #expect(svc.requested, "still requested: a host set later resumes publishing")
        await svc.shutdown()
    }

    @Test func settingHostDuringTrackingStartsPublishing() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        var off = loopbackSettings(broker); off.mqttHost.removeAll()
        let svc = MQTTService(settings: off, passwordProvider: { "" })
        let counter = Counter()
        svc.onConnected = { counter.bump() }
        svc.connect()                                            // tracking started with MQTT off
        #expect(svc.connectionState == .disconnected && broker.connects.isEmpty)
        svc.configure(with: loopbackSettings(broker))            // owner sets the host
        #expect(await waitUntil(3) { svc.connectionState == .connected && counter.connects == 1 }, "onConnected resync runs")
        #expect(await waitUntil(2) { broker.retained[bridgeTopic] == "online" })
        await svc.shutdown()
        svc.configure(with: loopbackSettings(broker, prefix: "test/other/"))   // after Stop: no connection
        try await Task.sleep(for: .milliseconds(500))
        #expect(svc.connectionState == .disconnected && broker.connects.count == 1)
    }

    @Test func connectionSettingChangeRestartsOnTheNewSettings() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, counter) = makeService(broker)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected && counter.connects == 1 })
        svc.configure(with: loopbackSettings(broker, prefix: "test/renamed/"))
        let newBridge = HAPublisher.bridgeAvailabilityTopic(HAPublishConfig(topicPrefix: "test/renamed/"))
        #expect(await waitUntil(4) { counter.connects == 2 && broker.retained[newBridge] == "online" })
        #expect(await waitUntil(3) { broker.retained[bridgeTopic] == "offline" }, "old prefix retired (offline or Last Will)")
        var same = loopbackSettings(broker, prefix: "test/renamed/"); same.trackedPeople = []
        svc.configure(with: same)                                // unrelated change: no restart
        try await Task.sleep(for: .milliseconds(500))
        #expect(counter.connects == 2)
        await svc.shutdown()
    }

    private func quickFlushOptions() -> MQTTService.Options {
        var o = MQTTService.Options(); o.initialBackoff = 0.1; o.maxBackoff = 0.4; o.connectTimeout = 1; o.jitter = 0
        o.offlineFlushTimeout = 0.4
        return o
    }

    @Test func restartAfterUnacknowledgedStopEndsOnlineNotLastWill() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, counter) = makeService(broker, options: quickFlushOptions())
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected && broker.retained[bridgeTopic] == "online" })
        broker.dropPayload = "offline"                           // offline never confirmed → Last Will path
        var changed = loopbackSettings(broker); changed.mqttUsername = "synthetic-user-2"
        svc.configure(with: changed)                             // same broker + topics: restart
        #expect(await waitUntil(5) { counter.connects == 2 && broker.willsFired == 1 })
        try await Task.sleep(for: .milliseconds(800))            // let any late Last Will land
        #expect(broker.retained[bridgeTopic] == "online", "the old session's Last Will must not override the new online")
        let bridge = broker.publishLog.enumerated().filter { $0.element.topic == bridgeTopic }.map { ($0.offset, $0.element.payload) }
        #expect(bridge.map(\.1) == ["online", "offline", "online"], "Last Will lands before the replacement session's online: \(bridge)")
        await svc.shutdown()
    }

    @Test func clearingHostAndChangingPrefixTogetherRetiresTheOldTopic() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let (svc, _) = makeService(broker, options: quickFlushOptions())
        svc.connect()
        #expect(await waitUntil(3) { broker.retained[bridgeTopic] == "online" })
        var off = loopbackSettings(broker, prefix: "test/moved/"); off.mqttHost.removeAll()
        svc.configure(with: off)
        let newBridge = HAPublisher.bridgeAvailabilityTopic(HAPublishConfig(topicPrefix: "test/moved/"))
        #expect(await waitUntil(3) { broker.gracefulDisconnects == 1 }, "explicit offline acknowledged → clean DISCONNECT")
        #expect(broker.willsFired == 0, "not the Last Will fallback")
        #expect(broker.publishLog.contains { $0.topic == bridgeTopic && $0.payload == "offline" && $0.retain },
                "explicit offline published on the stopped session's own topic")
        #expect(broker.retained[bridgeTopic] == "offline")
        #expect(broker.retained[newBridge] == nil)
        await svc.shutdown()
    }

    @Test func stackedStopsCloseTheClientOnceAndQuitStaysBounded() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        let o = quickFlushOptions()
        let (svc, _) = makeService(broker, options: o)
        svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        broker.ackPublishes = false
        var off = loopbackSettings(broker); off.mqttHost.removeAll()
        svc.configure(with: off)                                 // stop #1 (and a no-op stop inside connect())
        svc.disconnect()                                         // stop #2: nothing left to take
        let t0 = Date()
        await svc.shutdown()                                     // quit path
        #expect(Date().timeIntervalSince(t0) < o.offlineFlushTimeout * 1.75, "one bounded flush, not one per stop")
        #expect(await waitUntil(2) { broker.willsFired == 1 }, "the client was closed exactly once")
        #expect(svc.pendingShutdown == nil)
        #expect(broker.connects.count == 1)
    }

    @Test func lateLastWillFromAPreviousSessionIsCorrected() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        var o = quickFlushOptions(); o.onlineReassertDelay = 0.5; o.heartbeatInterval = 1.5
        let (svc, _) = makeService(broker, options: o)
        svc.connect()
        #expect(await waitUntil(3) { broker.retained[bridgeTopic] == "online" })
        broker.injectRetained(topic: bridgeTopic, payload: "offline")   // adverse order: old will lands late
        #expect(await waitUntil(2) { broker.retained[bridgeTopic] == "online" }, "re-asserted after connect")
        try await Task.sleep(for: .milliseconds(300))
        broker.injectRetained(topic: bridgeTopic, payload: "offline")   // later stray offline
        #expect(await waitUntil(3) { broker.retained[bridgeTopic] == "online" }, "re-asserted on the heartbeat")
        await svc.shutdown()
        #expect(broker.retained[bridgeTopic] == "offline", "a deliberate stop still ends offline")
    }

    /// Guard: no test may ever target a non-loopback broker or load the real settings.
    @Test func testsNeverTouchProductionBroker() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!
        for case let u as URL in e where u.pathExtension == "swift" {
            let t = try String(contentsOf: u, encoding: .utf8)
            let assignment = try Regex("mqtt" + #"Host\s*=(?!=)"#)         // assignments only, not comparisons
            for line in t.split(separator: "\n") where line.contains(assignment) {
                #expect(line.contains("\"127.0.0.1\""), "\(u.lastPathComponent): \(line)")
            }
            #expect(!t.contains("AppSettings" + ".load("), "\(u.lastPathComponent) must not load real settings")
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var _connects = 0
    private var _logs: [String] = []
    var connects: Int { lock.withLock { _connects } }
    var logs: [String] { lock.withLock { _logs } }
    func bump() { lock.withLock { _connects += 1 } }
    func log(_ s: String) { lock.withLock { _logs.append(s) } }
}
