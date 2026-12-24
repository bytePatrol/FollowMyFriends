import Foundation
import Testing

/// Opt-in isolated integration: the real MQTTService + HAPublisher against a REAL broker and a
/// REAL Home Assistant, both throwaway instances on loopback (never a production broker or HA).
/// Skipped unless the harness sets FMF_ISOLATED_* (via xcodebuild TEST_RUNNER_FMF_ISOLATED_*).
/// Synthetic people and coordinates only.
private enum Iso {
    static let env = ProcessInfo.processInfo.environment
    static let enabled = brokerPort > 0 && haPort > 0 && env["FMF_ISOLATED_HA_TOKEN"] != nil
    static var haPort: Int { Int(env["FMF_ISOLATED_HA_PORT"] ?? "").flatMap { (1...65535).contains($0) ? $0 : nil } ?? 0 }
    static var haBase: String { "http://127.0.0.1:\(haPort)" }          // host is always loopback
    static var brokerPort: Int { Int(env["FMF_ISOLATED_BROKER_PORT"] ?? "").flatMap { (1...65535).contains($0) ? $0 : nil } ?? 0 }
    static var token: String { env["FMF_ISOLATED_HA_TOKEN"] ?? "" }
    // Synthetic zones configured in the throwaway HA: home (10.0, 20.0), Work (10.05, 20.05).
    static let home = (10.0, 20.0), work = (10.05, 20.05), away = (11.0, 21.0)
}

/// The bearer token must never follow a redirect away from the isolated instance.
private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

@Suite("Isolated broker + Home Assistant (opt-in)", .serialized, .enabled(if: Iso.enabled))
@MainActor
struct IsolatedIntegrationTests {
    let c = HAPublishConfig(topicPrefix: "homeassistant/device_tracker/")
    let alpha = TrackedPerson(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000a1")!, name: "Test Alpha", identifier: "x")
    let beta = TrackedPerson(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000b2")!, name: "Test Beta", identifier: "y",
                             isActive: false)

    private func service() -> MQTTService {
        var s = AppSettings()
        s.mqttHost = "127.0.0.1"                 // loopback only
        s.mqttPort = Iso.brokerPort
        s.mqttTopicPrefix = c.topicPrefix
        var o = MQTTService.Options(); o.initialBackoff = 0.2; o.maxBackoff = 1; o.connectTimeout = 2; o.jitter = 0
        return MQTTService(settings: s, options: o, passwordProvider: { "" })
    }

    private func loc(_ p: (Double, Double), age: TimeInterval, label: String = "") -> LocationUpdate {
        LocationUpdate(latitude: p.0, longitude: p.1, horizontalAccuracy: 10, verticalAccuracy: 0, altitude: 0,
                       speed: -1, course: -1, timestamp: Date().addingTimeInterval(-age), motionActivityState: 0,
                       publishReason: 0, locationLabel: label, findMyId: "")
    }

    private func haState(_ entity: String) async -> (state: String, attrs: [String: Any])? {
        var r = URLRequest(url: URL(string: "\(Iso.haBase)/api/states/\(entity)")!)
        r.setValue("Bearer \(Iso.token)", forHTTPHeaderField: "Authorization")
        guard let (d, resp) = try? await URLSession.shared.data(for: r, delegate: NoRedirect()),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let s = o["state"] as? String else { return nil }
        return (s, o["attributes"] as? [String: Any] ?? [:])
    }

    private func expectState(_ entity: String, _ want: String, _ step: String, timeout: Double = 10,
                             where attrsOK: ([String: Any]) -> Bool = { _ in true }) async -> [String: Any] {
        let end = Date().addingTimeInterval(timeout)
        var last: (state: String, attrs: [String: Any])?
        while Date() < end {
            last = await haState(entity)
            if let l = last, l.state == want, attrsOK(l.attrs) { return l.attrs }
            try? await Task.sleep(for: .milliseconds(200))
        }
        Issue.record("\(step): \(entity) is \(last?.state ?? "missing"), expected \(want)")
        return last?.attrs ?? [:]
    }

    private func send(_ svc: MQTTService, _ person: TrackedPerson, _ l: LocationUpdate?, _ st: inout PersonPublishState, force: Bool = false) {
        svc.publish(HAPublisher.plan(person: person, location: l, now: Date(), c, state: &st, force: force))
    }

    @Test(.enabled(if: Iso.env["FMF_ISOLATED_CRASH_MARKER"] == nil))
    func discoveryUpgradeZonesAvailabilityAndRename() async throws {
        let svc = service()
        var discovered: [UUID: String] = [:]
        var st = PersonPublishState()
        svc.connect()
        #expect(await waitUntil(5) { svc.connectionState == .connected })
        let r = HAPublisher.reconcile(people: [alpha, beta], discovered: &discovered, force: true, c)
        svc.publish(r.messages)
        try await Task.sleep(for: .seconds(1))                      // discovery processed

        send(svc, alpha, loc(Iso.work, age: 30), &st)
        let a1 = await expectState("device_tracker.test_alpha", "Work", "1 zone from GPS")
        #expect(a1["stale"] as? Bool == false)
        #expect(a1["last_update"] == nil, "no poll-time timestamp")

        send(svc, alpha, loc(Iso.home, age: 30), &st)
        _ = await expectState("device_tracker.test_alpha", "home", "2 our home zone")

        send(svc, alpha, loc(Iso.away, age: 30, label: "Home"), &st)        // Apple label: the FRIEND's home
        _ = await expectState("device_tracker.test_alpha", "not_home", "3 friend's own home is not our home")

        send(svc, alpha, loc(Iso.away, age: 20 * 60), &st)
        let a4 = await expectState("device_tracker.test_alpha", "not_home", "4 stale fix keeps location",
                                   where: { $0["stale"] as? Bool == true })
        #expect(a4["stale"] as? Bool == true)

        send(svc, alpha, loc(Iso.away, age: 7 * 3600), &st)
        _ = await expectState("device_tracker.test_alpha", "unavailable", "5 too-old fix → unavailable")

        send(svc, alpha, loc(Iso.away, age: 10), &st)
        _ = await expectState("device_tracker.test_alpha", "not_home", "6 fresh fix → available again")

        await svc.shutdown()                                           // Stop Tracking: bridge offline
        _ = await expectState("device_tracker.test_alpha", "unavailable", "7 stopped → unavailable")

        svc.connect()                                                  // restart: forced resync
        #expect(await waitUntil(5) { svc.connectionState == .connected })
        svc.publish(HAPublisher.reconcile(people: [alpha, beta], discovered: &discovered, force: true, c).messages)
        send(svc, alpha, loc(Iso.away, age: 10), &st, force: true)
        _ = await expectState("device_tracker.test_alpha", "not_home", "8 restart → available")

        var renamed = alpha; renamed.name = "Test Alpha Two"
        svc.publish(HAPublisher.reconcile(people: [renamed, beta], discovered: &discovered, force: false, c).messages)
        var st2 = PersonPublishState()
        send(svc, renamed, loc(Iso.work, age: 10), &st2)
        _ = await expectState("device_tracker.test_alpha", "unavailable", "9 renamed-away slug retired")
        _ = await expectState("device_tracker.test_alpha_two", "Work", "9 renamed person is a new entity")
        #expect(await haState("device_tracker.test_beta") == nil, "inactive person never discovered")
        await svc.shutdown()
    }

    /// Crash simulation: connect, publish, then wait to be SIGKILLed by the harness, which
    /// checks that the broker's Last Will makes the tracker unavailable.
    @Test(.enabled(if: Iso.env["FMF_ISOLATED_CRASH_MARKER"] != nil))
    func holdConnectionUntilKilled() async throws {
        let svc = service()
        var discovered: [UUID: String] = [:]
        var st = PersonPublishState()
        svc.connect()
        #expect(await waitUntil(5) { svc.connectionState == .connected })
        svc.publish(HAPublisher.reconcile(people: [alpha], discovered: &discovered, force: true, c).messages)
        try await Task.sleep(for: .seconds(1))
        send(svc, alpha, loc(Iso.work, age: 10), &st)
        _ = await expectState("device_tracker.test_alpha", "Work", "crash: online before kill")
        let marker = URL(fileURLWithPath: Iso.env["FMF_ISOLATED_CRASH_MARKER"]!)
        try "\(ProcessInfo.processInfo.processIdentifier)".write(to: marker, atomically: true, encoding: .utf8)
        try await Task.sleep(for: .seconds(120))                       // the harness kills us here
        Issue.record("harness did not kill the process")
    }
}
