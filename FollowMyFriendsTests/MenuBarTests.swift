import AppKit
import Observation
import Testing

@Suite("Menu bar and Dock")
@MainActor
struct MenuBarTests {
    @Test func showInDockSelectsTheActivationPolicy() {
        #expect(DockPresence.policy(showInDock: true) == .regular)
        #expect(DockPresence.policy(showInDock: false) == .accessory)
    }

    @Test func statusWording() {
        #expect(MenuBarStatus.tracking(isTracking: false, people: 3) == "Not tracking")
        #expect(MenuBarStatus.tracking(isTracking: true, people: 1) == "Tracking 1 person")
        #expect(MenuBarStatus.tracking(isTracking: true, people: 3) == "Tracking 3 people")
        #expect(MenuBarStatus.mqtt(.connected, isConfigured: true) == "MQTT: Connected")
        #expect(MenuBarStatus.mqtt(.disconnected, isConfigured: false) == "MQTT: Not configured")
    }

    @Test func symbolShowsTrackingAndBlockedStates() {
        #expect(MenuBarStatus.symbol(isTracking: false, isBlocked: true) == "location")
        #expect(MenuBarStatus.symbol(isTracking: true, isBlocked: false) == "location.fill")
        #expect(MenuBarStatus.symbol(isTracking: true, isBlocked: true) == "location.slash")
    }

    /// The badge and menu must redraw when the connection changes, not only when something else does.
    @Test func mqttConnectionStateIsObservable() async throws {
        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        var s = AppSettings(); s.mqttHost = "127.0.0.1"; s.mqttPort = Int(broker.port)
        let mqtt = MQTTService(settings: s, passwordProvider: { nil })
        let changed = Flag()
        withObservationTracking { _ = mqtt.connectionState } onChange: { changed.set() }
        mqtt.connect()
        #expect(await waitUntil(10) { mqtt.connectionState == .connected })
        #expect(changed.isSet)
        await mqtt.shutdown()
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
