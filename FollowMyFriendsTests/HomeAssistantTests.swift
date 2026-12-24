import Foundation
import Testing

/// P1-E: Home Assistant MQTT device-tracker payloads. Names, identifiers and
/// coordinates are synthetic.
@Suite("P1-E Home Assistant device tracking")
struct HomeAssistantTests {
    let c = HAPublishConfig(topicPrefix: "homeassistant/device_tracker/", staleAfter: 900, unavailableAfter: 21_600)
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func person(_ name: String = "Alex Example", identifier: String = "+15550000001") -> TrackedPerson {
        TrackedPerson(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: name, identifier: identifier)
    }
    private func loc(age: TimeInterval, lat: Double = 10.5, lon: Double = 20.5, label: String = "") -> LocationUpdate {
        LocationUpdate(latitude: lat, longitude: lon, horizontalAccuracy: 12, verticalAccuracy: 0, altitude: 0,
                       speed: -1, course: -1, timestamp: now.addingTimeInterval(-age), motionActivityState: 0,
                       publishReason: 0, locationLabel: label, findMyId: "")
    }
    private func obj(_ s: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
    }

    /// The exact pre-Phase-1 slug + discovery identity (copied from the original MQTTService).
    private func legacySlug(_ displayName: String) -> String {
        displayName.lowercased().replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "@", with: "_at_")
            .replacingOccurrences(of: "+", with: "").filter { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    // MARK: entity identity

    @Test func existingEntityIdentitiesAreUnchanged() {
        for (name, ident) in [("Alex Example", "x"), ("", "+15550000001"), ("", "someone@example.invalid"),
                              ("Ünï Cödé", "y"), ("Dr. J. O'Neil-Smith", "z")] {
            let p = person(name, identifier: ident)
            let legacy = legacySlug(p.displayName)
            let d = HAPublisher.discovery(for: p, c)
            #expect(d.topic == "homeassistant/device_tracker/\(legacy)/config")
            #expect(obj(d.payload)["unique_id"] as? String == "fmf_\(legacy)")
            #expect(obj(d.payload)["name"] as? String == p.displayName)
            #expect(d.retain)
            #expect(HAPublisher.attributesTopic(p, c) == "homeassistant/device_tracker/\(legacy)/attributes")
        }
    }

    @Test func discoveryIsStableAcrossCallsNoChurn() {
        let p = person()
        #expect(HAPublisher.discovery(for: p, c) == HAPublisher.discovery(for: p, c))
    }

    // MARK: GPS-derived zones (no home/not_home override)

    @Test func discoveryHasNoStateTopicAndUsesGPSAttributes() {
        let d = obj(HAPublisher.discovery(for: person(), c).payload)
        #expect(d["state_topic"] == nil, "state_topic would override GPS zones")
        #expect(d["json_attributes_topic"] as? String == "homeassistant/device_tracker/alex_example/attributes")
        #expect(d["source_type"] as? String == "gps")
        #expect(d["availability_mode"] as? String == "all")
        let topics = (d["availability"] as? [[String: String]])?.compactMap { $0["topic"] }
        #expect(topics == ["homeassistant/device_tracker/fmf_bridge/availability",
                           "homeassistant/device_tracker/alex_example/availability"])
    }

    /// Owner's home, the person's OWN home ("…Home" label), a Work zone, and outside all
    /// zones all publish the same shape: coordinates + accuracy, no state string. HA's
    /// zone engine decides home / Work / not_home from the coordinates.
    @Test(arguments: [("_$!<home>!$_", "Home 🏠"), ("Parents House", "Parents House"),
                      ("Mom's Home", "Mom's Home"), ("_$!<work>!$_", "Work 💼"), ("", "Unknown")])
    func labelsNeverBecomeStates(raw: String, display: String) {
        var st = PersonPublishState()
        let msgs = HAPublisher.plan(person: person(), location: loc(age: 30, label: raw), now: now, c, state: &st, force: false)
        #expect(!msgs.contains { $0.topic.hasSuffix("/state") })
        #expect(!msgs.contains { $0.payload == "home" || $0.payload == "not_home" })
        let attrs = obj(msgs.first { $0.topic.hasSuffix("/attributes") }!.payload)
        #expect(attrs["latitude"] as? Double == 10.5)
        #expect(attrs["longitude"] as? Double == 20.5)
        #expect(attrs["gps_accuracy"] as? Double == 12)
        #expect(attrs["location_label"] as? String == display, "label kept for display only")
        #expect(attrs["state"] == nil)
    }

    // MARK: timestamps and de-duplication

    @Test func publishesSourceTimestampNotReadTime() {
        var st = PersonPublishState()
        let l = loc(age: 300)
        let a = obj(HAPublisher.plan(person: person(), location: l, now: now, c, state: &st, force: false)
            .first { $0.topic.hasSuffix("/attributes") }!.payload)
        #expect(a["location_timestamp"] as? String == HAPublisher.iso(l.timestamp))
        #expect(a["last_update"] == nil, "no local read time")
        #expect(a["stale"] as? Bool == false)
    }

    @Test func repeatedIdenticalSourceTimestampPublishesNothing() {
        var st = PersonPublishState()
        let p = person(), l = loc(age: 30)
        #expect(!HAPublisher.plan(person: p, location: l, now: now, c, state: &st, force: false).isEmpty)
        #expect(HAPublisher.plan(person: p, location: l, now: now.addingTimeInterval(60), c, state: &st, force: false).isEmpty)
        #expect(HAPublisher.plan(person: p, location: l, now: now.addingTimeInterval(120), c, state: &st, force: false).isEmpty)
    }

    @Test func advancingTimestampWithoutCoordinateChangePublishes() {
        var st = PersonPublishState()
        let p = person()
        _ = HAPublisher.plan(person: p, location: loc(age: 120), now: now, c, state: &st, force: false)
        let msgs = HAPublisher.plan(person: p, location: loc(age: 10), now: now, c, state: &st, force: false)
        #expect(msgs.map(\.topic) == ["homeassistant/device_tracker/alex_example/attributes"])
    }

    // MARK: stale vs unavailable

    @Test func staleFixIsFlaggedOnceThenQuiet() {
        var st = PersonPublishState()
        let p = person(), l = loc(age: 60)
        _ = HAPublisher.plan(person: p, location: l, now: now, c, state: &st, force: false)
        let later = now.addingTimeInterval(1000)                 // fix now 1060 s old > 900
        let msgs = HAPublisher.plan(person: p, location: l, now: later, c, state: &st, force: false)
        #expect(msgs.count == 1)
        #expect(obj(msgs[0].payload)["stale"] as? Bool == true)
        #expect(HAPublisher.plan(person: p, location: l, now: later.addingTimeInterval(60), c, state: &st, force: false).isEmpty)
    }

    @Test func veryOldFixBecomesUnavailable() {
        var st = PersonPublishState()
        let p = person(), l = loc(age: 60)
        _ = HAPublisher.plan(person: p, location: l, now: now, c, state: &st, force: false)
        let msgs = HAPublisher.plan(person: p, location: l, now: now.addingTimeInterval(22_000), c, state: &st, force: false)
        #expect(msgs == [OutboundMessage(topic: HAPublisher.availabilityTopic(p, c), payload: "offline", retain: true)])
    }

    @Test func noGPSFixIsUnavailableNotACachedLocation() {
        var st = PersonPublishState()
        let msgs = HAPublisher.plan(person: person(), location: nil, now: now, c, state: &st, force: false)
        #expect(msgs == [OutboundMessage(topic: "homeassistant/device_tracker/alex_example/availability", payload: "offline", retain: true)])
        var missingTimestamp = loc(age: 0)
        missingTimestamp.timestamp = Date(timeIntervalSinceReferenceDate: 0)   // parser's "no timestamp" value
        var st2 = PersonPublishState()
        #expect(HAPublisher.plan(person: person(), location: missingTimestamp, now: now, c, state: &st2, force: false)
            .allSatisfy { $0.payload == "offline" })
    }

    @Test func sharingStopsMarksUnavailableOnceWithoutChurn() {
        var st = PersonPublishState()
        let p = person()
        _ = HAPublisher.plan(person: p, location: loc(age: 30), now: now, c, state: &st, force: false)
        let m1 = HAPublisher.plan(person: p, location: nil, now: now, c, state: &st, force: false)
        #expect(m1.map(\.payload) == ["offline"])
        for k in 1...5 {   // repeated reads while not sharing: nothing more
            #expect(HAPublisher.plan(person: p, location: nil, now: now.addingTimeInterval(Double(k) * 60), c, state: &st, force: false).isEmpty)
        }
        let back = HAPublisher.plan(person: p, location: loc(age: 5), now: now, c, state: &st, force: false)
        #expect(back.map(\.payload).last == "online", "comes back when sharing resumes")
    }

    // MARK: reconnect / bridge

    @Test func reconnectForcesFullResync() {
        var st = PersonPublishState()
        let p = person(), l = loc(age: 30)
        _ = HAPublisher.plan(person: p, location: l, now: now, c, state: &st, force: false)
        let msgs = HAPublisher.plan(person: p, location: l, now: now, c, state: &st, force: true)
        #expect(msgs.map(\.topic) == [HAPublisher.attributesTopic(p, c), HAPublisher.availabilityTopic(p, c)])
        #expect(msgs.allSatisfy { $0.retain })
    }

    @Test func bridgeAvailabilityAndHeartbeat() {
        #expect(HAPublisher.bridgeAvailability(online: true, c) ==
                OutboundMessage(topic: "homeassistant/device_tracker/fmf_bridge/availability", payload: "online", retain: true))
        #expect(HAPublisher.bridgeAvailability(online: false, c).payload == "offline")
        let hb = HAPublisher.heartbeat(now, c)
        #expect(!hb.retain, "heartbeat is not retained and is not an entity topic (no recorder rows)")
        #expect(hb.topic == "homeassistant/device_tracker/fmf_bridge/heartbeat")
    }

    @Test func endToEndOverMockBrokerUsesNoStateTopic() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        var s = AppSettings(); s.mqttHost = "127.0.0.1"; s.mqttPort = Int(broker.port); s.mqttTopicPrefix = "homeassistant/device_tracker/"
        var o = MQTTService.Options(); o.initialBackoff = 0.1; o.maxBackoff = 0.3; o.jitter = 0
        let svc = await MQTTService(settings: s, options: o, passwordProvider: { nil })
        await svc.connect()
        #expect(await waitUntil(3) { svc.connectionState == .connected })
        var st = PersonPublishState()
        let p = person()
        await svc.publish([HAPublisher.discovery(for: p, c)] +
                          HAPublisher.plan(person: p, location: loc(age: 20), now: Date(), c, state: &st, force: true))
        #expect(await waitUntil(2) { broker.retained["homeassistant/device_tracker/alex_example/availability"] == "online" })
        #expect(broker.publishes.allSatisfy { !$0.topic.hasSuffix("/state") })
        #expect(broker.retained["homeassistant/device_tracker/alex_example/config"] != nil)
        await svc.shutdown()
    }
}
