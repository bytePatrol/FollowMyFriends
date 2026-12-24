import Foundation
import Testing

/// App-level pipeline without real data: live synthetic writer → encrypted in-place mirror →
/// WALWatcher → ReadCoordinator → DatabaseReader → LocationProcessor (the app's own logic)
/// → MQTTService → loopback mock broker.
@Suite("Pipeline integration (synthetic, loopback)", .serialized)
@MainActor
struct PipelineIntegrationTests {
    @Test func committedFixFlowsToBrokerExactlyOnceAndSharingStopMarksUnavailable() async throws {
        let fx = try SQLiteFixture(friends: ["friend-a@example.invalid", "+15550000001", "+15550000002"])
        let files = try EncryptedFixtureFiles()
        let mirror = EncryptedMirror(files)
        try fx.commitVersion(1); try mirror.sync(try fx.snapshot())

        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        var s = AppSettings(); s.mqttHost = "127.0.0.1"; s.mqttPort = Int(broker.port); s.mqttTopicPrefix = "test/fmf/"
        var o = MQTTService.Options(); o.initialBackoff = 0.1; o.maxBackoff = 0.3; o.jitter = 0
        let mqtt = MQTTService(settings: s, options: o, passwordProvider: { nil })
        mqtt.connect()
        #expect(await waitUntil(3) { mqtt.connectionState == .connected })

        var people = [TrackedPerson(name: "Alex Example", identifier: "friend-a@example.invalid"),
                      TrackedPerson(name: "Blair Example", identifier: "(555) 000-0001"),          // E.164 match
                      TrackedPerson(name: "Casey Example", identifier: "+15550000002", isActive: false)]
        var states: [UUID: PersonPublishState] = [:]
        var simulatedNow = SQLiteFixture.fixTime(1).addingTimeInterval(30)   // synthetic fixes are dated 2026-01-01
        let reader = DatabaseReader()
        let coord = ReadCoordinator { try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath) }
        coord.onRecords = { recs, _ in
            let r = LocationProcessor.apply(records: recs, people: people, isTracking: true, publishStates: &states,
                                            now: simulatedNow, config: mqtt.haConfig)
            people = r.people
            mqtt.publish(r.messages)
        }
        coord.activate()
        let watcher = WALWatcher(maxLatency: .milliseconds(50), safetyInterval: .milliseconds(300))
        watcher.onWALWritten = { _ in coord.requestReadDetached(.wal) }
        watcher.start(walPath: files.walPath)
        defer { watcher.stop(); coord.deactivate() }

        let attrA = "test/fmf/alex_example/attributes", attrB = "test/fmf/blair_example/attributes"
        func attrs(_ topic: String) -> [String] { broker.publishes.filter { $0.topic == topic }.map(\.payload) }
        func ts(_ v: Int) -> String { HAPublisher.iso(SQLiteFixture.fixTime(v)) }

        coord.requestReadDetached(.start)
        let first = await waitUntil(3) { attrs(attrA).count == 1 && attrs(attrB).count == 1 }
        try #require(first)
        #expect(attrs(attrA)[0].contains(ts(1)), "source fix timestamp, not read time")

        simulatedNow = SQLiteFixture.fixTime(2).addingTimeInterval(30)
        try fx.commitVersion(2); try mirror.sync(try fx.snapshot())      // watcher → read → publish
        #expect(await waitUntil(3) { attrs(attrA).count == 2 })
        #expect(attrs(attrA)[1].contains(ts(2)))

        await coord.requestRead(.poll)                                     // unchanged re-read
        try await Task.sleep(for: .milliseconds(200))
        #expect(attrs(attrA).count == 2, "unchanged fix is not republished")
        #expect(!broker.publishes.contains { $0.topic.hasPrefix("test/fmf/casey_example/") }, "inactive person: nothing published")
        #expect(!broker.publishes.contains { $0.topic.hasSuffix("/state") })

        try fx.exec("DELETE FROM secureLocations WHERE serverUserID = 'srv-0'")   // Alex stops sharing
        try mirror.sync(try fx.snapshot())
        #expect(await waitUntil(3) { broker.retained["test/fmf/alex_example/availability"] == "offline" })
        #expect(broker.retained["test/fmf/blair_example/availability"] == "online")
        await mqtt.shutdown()
    }
}
