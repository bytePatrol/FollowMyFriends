import Foundation
import CocoaMQTT
import Observation

enum MQTTConnectionState: Sendable, Equatable {
    case connected
    case disconnected
    case reconnecting
}

/// MQTT client with ONE reconnect mechanism owned by this class.
///
/// CocoaMQTT 2.2.1's built-in `autoReconnect` is left OFF: it stops for good after any
/// rejected CONNACK (`expected_disconnect()` — including a transient "server
/// unavailable" during a broker restart) and after a reconnect whose `connect()` fails
/// synchronously, and running both mechanisms would make them fight. Instead:
///   • every unexpected disconnect — error OR clean close by the broker — schedules a
///     reconnect with bounded exponential backoff (+ jitter), forever, until `disconnect()`;
///   • a connect that never gets a CONNACK times out and is retried;
///   • authentication rejections retry slowly (no hammering with bad credentials);
///   • Last Will "offline" (retained) on the bridge availability topic, "online" (retained)
///     on every successful connect, then `onConnected` resyncs discovery and state;
///   • deliberate `disconnect()` (Stop Tracking) publishes "offline", waits briefly for
///     the broker's PUBACK, sends DISCONNECT, and never reconnects.
/// Credentials come from the Keychain and are never logged.
@MainActor
@Observable
final class MQTTService: NSObject {
    struct Options: Sendable {
        var initialBackoff: Double = 1
        var maxBackoff: Double = 60
        var authFailureBackoff: Double = 300
        var connectTimeout: Double = 10
        var keepAlive: UInt16 = 60
        var heartbeatInterval: Double = 300
        /// MQTT orders nothing across connections: a previous session's Last Will may reach
        /// the broker after this session's "online". The retained "online" is therefore
        /// re-asserted once this long after connecting, and on every heartbeat.
        var onlineReassertDelay: Double = 5
        var jitter: Double = 0.2
        var offlineFlushTimeout: Double = 1.5
    }

    struct Stats: Sendable, Equatable {
        var connectAttempts = 0, connects = 0, unexpectedDisconnects = 0, authRejections = 0
        var reconnectsScheduled = 0, connectTimeouts = 0
    }

    private(set) var connectionState: MQTTConnectionState = .disconnected
    private(set) var stats = Stats()
    private(set) var lastRejection: String?
    private(set) var lastBackoff: Double = 0

    var onLog: (@Sendable (LogEntry.Level, String) -> Void)?
    var onConnected: (@Sendable () -> Void)?

    private var settings: AppSettings
    private let options: Options
    private let passwordProvider: @Sendable () -> String?
    private let clientID = "FollowMyFriendsOpt-\(UUID().uuidString.prefix(8))"

    private var client: CocoaMQTT?
    private var clientRef: ObjectIdentifier?
    private var clientSocket: CocoaMQTTSocket?
    /// Topics of the current session (captured when its client is created).
    private var sessionConfig = HAPublishConfig()
    private var wantRunning = false
    private var attempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var connectWatchdog: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private struct AckKey: Hashable { let client: ObjectIdentifier; let id: UInt16 }
    private var pendingAcks: [AckKey: CheckedContinuation<Bool, Never>] = [:]

    init(settings: AppSettings, options: Options = Options(),
         passwordProvider: @escaping @Sendable () -> String? = { KeychainHelper.readPassword() }) {
        self.settings = settings
        self.options = options
        self.passwordProvider = passwordProvider
    }

    /// Apply new settings. If the connection settings changed while MQTT is wanted
    /// (tracking), the session is restarted on them: an emptied host stops publishing
    /// ("offline" flushed to the old broker), a newly set host starts it.
    func configure(with settings: AppSettings) {
        let old = self.settings
        self.settings = settings
        let changed = old.mqttHost != settings.mqttHost || old.mqttPort != settings.mqttPort
            || old.mqttUsername != settings.mqttUsername || old.mqttTopicPrefix != settings.mqttTopicPrefix
        guard changed, requested else { return }
        log(.mqtt, "MQTT settings changed — restarting the connection")
        stopSession()
        connect()
    }

    var haConfig: HAPublishConfig {
        var c = HAPublishConfig()
        c.topicPrefix = settings.mqttTopicPrefix
        return c
    }

    // MARK: - Lifecycle

    /// An empty host means MQTT is not configured (disabled): no connection attempts.
    var isConfigured: Bool { !settings.mqttHost.trimmingCharacters(in: .whitespaces).isEmpty }

    /// True between `connect()` and a deliberate stop, even while disabled (empty host),
    /// so configuring a host during tracking starts publishing.
    private(set) var requested = false

    /// Start (or restart) a supervised connection. A replacement session waits until the
    /// previous session's offline flush / close has finished, so the old session's Last Will
    /// can never be published after the new session's "online".
    func connect() {
        requested = true
        reconnectTask?.cancel(); reconnectTask = nil
        attempt = 0
        guard isConfigured else {
            stopSession()                 // closes any existing client; late callbacks are ignored
            log(.mqtt, "MQTT not configured (no host) — publishing disabled")
            return
        }
        wantRunning = true
        guard let pending = pendingShutdown else { openConnection(); return }
        connectionState = .reconnecting
        reconnectTask = Task { @MainActor [weak self] in        // cancelled by any later stop/connect
            await pending.value
            guard let self, !Task.isCancelled, self.wantRunning else { return }
            self.reconnectTask = nil
            self.openConnection()
        }
    }

    /// Deliberate stop: "offline" → DISCONNECT, no reconnect. The stopped state takes
    /// effect immediately; the offline flush finishes in the background.
    func disconnect() {
        requested = false
        stopSession()
    }

    /// Stop the current session without changing whether MQTT is requested. The current
    /// client is handed synchronously to exactly one shutdown operation; shutdowns run in
    /// order, each bounded by `offlineFlushTimeout`.
    private func stopSession() {
        guard let finish = beginShutdown() else { return }
        let previous = pendingShutdown
        pendingShutdown = Task { @MainActor in
            await previous?.value
            await finish()
        }
    }

    /// Offline flushes / closes still running (awaited on quit).
    private(set) var pendingShutdown: Task<Void, Never>?

    func awaitPendingShutdown() async {
        while let t = pendingShutdown {
            await t.value
            if pendingShutdown == t { pendingShutdown = nil }   // a newer chain includes t: keep waiting
        }
    }

    /// Same as `disconnect()` but returns when every flush/close has finished.
    func shutdown() async {
        requested = false
        stopSession()
        await awaitPendingShutdown()
    }

    /// Synchronous part of a stop: stops supervision and TAKES the current client (it is
    /// no longer the service's client, so its late callbacks are ignored and no other path
    /// can close or reuse it). Returns the async tail that flushes "offline" on the stopped
    /// session's own topics and closes it, or nil when there is no client.
    private func beginShutdown() -> (@MainActor () async -> Void)? {
        wantRunning = false
        reconnectTask?.cancel(); reconnectTask = nil
        connectWatchdog?.cancel(); connectWatchdog = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        let wasConnected = connectionState == .connected
        connectionState = .disconnected
        guard let c = client, let s = clientSocket, let ref = clientRef else { return nil }
        let config = sessionConfig                 // the stopped session's topics, not the new settings
        client = nil; clientRef = nil; clientSocket = nil
        let flushTimeout = options.offlineFlushTimeout
        return { [weak self] in
            var acked = false
            if wasConnected, let self {
                let msg = HAPublisher.bridgeAvailability(online: false, config)
                let id = c.publish(CocoaMQTTMessage(topic: msg.topic, string: msg.payload, qos: .qos1, retained: true))
                if id >= 0 { acked = await self.waitForAck(client: ref, UInt16(truncatingIfNeeded: id), timeout: flushTimeout) }
            }
            // Offline confirmed → clean DISCONNECT. Not confirmed → drop the transport
            // WITHOUT a DISCONNECT so the broker publishes the Last Will ("offline").
            c.delegate = nil
            if acked { c.disconnect() } else { s.disconnect() }
            self?.failPendingAcks(of: ref)
            self?.log(.mqtt, acked ? "Disconnected (tracking stopped)"
                                   : "Disconnected (offline not acknowledged — broker will publish Last Will)")
        }
    }

    /// One-shot connectivity check with a throwaway client: no Last Will, no
    /// availability or location publishing, no reconnects.
    func testConnection(completion: @escaping @Sendable (Bool, String) -> Void) {
        let probe = ConnectionProbe(host: settings.mqttHost, port: UInt16(settings.mqttPort),
                                    username: settings.mqttUsername,
                                    password: settings.mqttUsername.isEmpty ? nil : passwordProvider())
        probe.run(timeout: 5) { ok, msg in
            completion(ok, msg)
            _ = probe
        }
    }

    // MARK: - Publishing

    func publish(_ messages: [OutboundMessage]) {
        guard connectionState == .connected, let c = client else { return }   // resynced on reconnect
        for m in messages {
            _ = c.publish(CocoaMQTTMessage(topic: m.topic, string: m.payload, qos: .qos1, retained: m.retain))
        }
    }

    // MARK: - Connection management

    private func openConnection() {
        guard wantRunning else { return }
        detachCurrentClient(graceful: false)

        // Keep our own handle on the transport so a stop whose "offline" was not
        // acknowledged can close it without DISCONNECT (letting the broker send the LWT).
        let socket = CocoaMQTTSocket()
        let mqtt = CocoaMQTT(clientID: clientID, host: settings.mqttHost, port: UInt16(settings.mqttPort), socket: socket)
        clientSocket = socket
        if !settings.mqttUsername.isEmpty {
            mqtt.username = settings.mqttUsername
            mqtt.password = passwordProvider()
        }
        mqtt.keepAlive = options.keepAlive
        mqtt.autoReconnect = false                    // single, app-owned reconnect mechanism
        mqtt.cleanSession = true
        sessionConfig = haConfig                      // fixed for this session's lifetime
        let will = HAPublisher.bridgeAvailability(online: false, sessionConfig)
        mqtt.willMessage = CocoaMQTTMessage(topic: will.topic, string: will.payload, qos: .qos1, retained: true)
        mqtt.delegate = self
        client = mqtt
        clientRef = ObjectIdentifier(mqtt)
        stats.connectAttempts += 1
        connectionState = .reconnecting
        log(.mqtt, "Connecting to \(settings.mqttHost):\(settings.mqttPort)…")

        guard mqtt.connect(timeout: options.connectTimeout) else {
            scheduleReconnect(reason: "socket connect failed")
            return
        }
        let ref = clientRef
        let limit = options.connectTimeout + 2
        connectWatchdog?.cancel()
        connectWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled, let self, self.clientRef == ref, self.connectionState != .connected else { return }
            self.stats.connectTimeouts += 1
            self.detachCurrentClient(graceful: false)
            self.scheduleReconnect(reason: "no CONNACK within \(Int(limit))s")
        }
    }

    /// Forget the current client without letting its late callbacks affect state.
    /// graceful: send MQTT DISCONNECT (broker discards the Last Will).
    /// otherwise: close the TCP transport only (broker publishes the Last Will).
    private func detachCurrentClient(graceful: Bool) {
        guard let c = client else { return }
        let s = clientSocket
        client = nil
        clientRef = nil
        clientSocket = nil
        c.delegate = nil
        if graceful { c.disconnect() } else { s?.disconnect() }
        failPendingAcks(of: ObjectIdentifier(c))
    }

    private func failPendingAcks(of ref: ObjectIdentifier) {
        for key in pendingAcks.keys where key.client == ref {
            pendingAcks.removeValue(forKey: key)?.resume(returning: false)
        }
    }

    private func scheduleReconnect(reason: String, authFailure: Bool = false) {
        connectWatchdog?.cancel(); connectWatchdog = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        guard wantRunning, reconnectTask == nil else { return }
        attempt += 1
        let base = authFailure
            ? options.authFailureBackoff
            : min(options.maxBackoff, options.initialBackoff * pow(2, Double(min(attempt - 1, 30))))
        let delay = max(0.05, base * (1 + options.jitter * Double.random(in: -1...1)))
        lastBackoff = delay
        stats.reconnectsScheduled += 1
        connectionState = .reconnecting
        log(.warn, "MQTT \(reason); reconnecting in \(String(format: "%.1f", delay))s (attempt \(attempt))")
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.openConnection()
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        let interval = options.heartbeatInterval
        let reassert = min(options.onlineReassertDelay, interval)
        heartbeatTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(reassert))
            guard !Task.isCancelled, let self, self.connectionState == .connected else { return }
            self.publish([HAPublisher.bridgeAvailability(online: true, self.sessionConfig)])
            var waited = reassert
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(max(0.05, interval - waited)))
                waited = 0
                guard !Task.isCancelled, self.connectionState == .connected else { return }
                self.publish([HAPublisher.heartbeat(Date(), self.sessionConfig),
                              HAPublisher.bridgeAvailability(online: true, self.sessionConfig)])
            }
        }
    }

    /// true = PUBACK received; false = timed out or client detached.
    private func waitForAck(client: ObjectIdentifier, _ id: UInt16, timeout: Double) async -> Bool {
        let key = AckKey(client: client, id: id)
        return await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
            pendingAcks[key] = k
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.pendingAcks.removeValue(forKey: key)?.resume(returning: false)
            }
        }
    }

    // MARK: - Delegate events (main actor)

    fileprivate func handleConnAck(_ ref: ObjectIdentifier, accepted: Bool, code: CocoaMQTTConnAck) {
        guard ref == clientRef, wantRunning else { return }       // a stop or disable is in progress
        connectWatchdog?.cancel(); connectWatchdog = nil
        if accepted {
            attempt = 0
            lastRejection = nil
            stats.connects += 1
            connectionState = .connected
            log(.mqtt, "Connected ✓")
            publish([HAPublisher.bridgeAvailability(online: true, sessionConfig)])
            startHeartbeat()
            onConnected?()
        } else {
            let auth = code == .notAuthorized || code == .badUsernameOrPassword
            if auth { stats.authRejections += 1 }
            lastRejection = "\(code)"
            log(.error, auth ? "Broker rejected the credentials (\(code)) — check username/password"
                             : "Broker refused the connection (\(code))")
            detachCurrentClient(graceful: false)
            scheduleReconnect(reason: "connection refused", authFailure: auth)
        }
    }

    fileprivate func handleDisconnect(_ ref: ObjectIdentifier, error: String?) {
        guard ref == clientRef else { return }
        stats.unexpectedDisconnects += 1
        heartbeatTask?.cancel(); heartbeatTask = nil
        detachCurrentClient(graceful: false)
        connectionState = wantRunning ? .reconnecting : .disconnected
        // Reconnect on EVERY unexpected disconnect, including a clean close by the broker.
        scheduleReconnect(reason: error.map { "disconnected (\($0))" } ?? "disconnected by broker")
    }

    fileprivate func handleAck(_ ref: ObjectIdentifier, _ id: UInt16) {
        // Only an ACK from the SAME client instance can confirm its own publish.
        pendingAcks.removeValue(forKey: AckKey(client: ref, id: id))?.resume(returning: true)
    }

    private func log(_ level: LogEntry.Level, _ message: String) {
        onLog?(level, message)
    }
}

// MARK: - CocoaMQTTDelegate

extension MQTTService: CocoaMQTTDelegate {
    nonisolated func mqtt(_ mqtt: CocoaMQTT, didConnectAck ack: CocoaMQTTConnAck) {
        let ref = ObjectIdentifier(mqtt)
        let raw = ack.rawValue          // Sendable across the actor hop
        Task { @MainActor in
            let code = CocoaMQTTConnAck(byte: raw)
            self.handleConnAck(ref, accepted: code == .accept, code: code)
        }
    }

    nonisolated func mqttDidDisconnect(_ mqtt: CocoaMQTT, withError err: (any Error)?) {
        let ref = ObjectIdentifier(mqtt)
        let desc = err?.localizedDescription
        Task { @MainActor in self.handleDisconnect(ref, error: desc) }
    }

    nonisolated func mqtt(_ mqtt: CocoaMQTT, didPublishAck id: UInt16) {
        let ref = ObjectIdentifier(mqtt)
        Task { @MainActor in self.handleAck(ref, id) }
    }

    nonisolated func mqtt(_ mqtt: CocoaMQTT, didPublishMessage message: CocoaMQTTMessage, id: UInt16) {}
    nonisolated func mqtt(_ mqtt: CocoaMQTT, didReceiveMessage message: CocoaMQTTMessage, id: UInt16) {}
    nonisolated func mqtt(_ mqtt: CocoaMQTT, didSubscribeTopics success: NSDictionary, failed: [String]) {}
    nonisolated func mqtt(_ mqtt: CocoaMQTT, didUnsubscribeTopics topics: [String]) {}
    nonisolated func mqttDidPing(_ mqtt: CocoaMQTT) {}
    nonisolated func mqttDidReceivePong(_ mqtt: CocoaMQTT) {}
}

// MARK: - One-shot connection test

/// Throwaway client for Settings → Test Connection. No will, no publishing, no retries.
final class ConnectionProbe: NSObject, CocoaMQTTDelegate, @unchecked Sendable {
    private let mqtt: CocoaMQTT
    private let lock = NSLock()
    private var done: (@Sendable (Bool, String) -> Void)?

    init(host: String, port: UInt16, username: String, password: String?) {
        mqtt = CocoaMQTT(clientID: "FollowMyFriendsOpt-test-\(UUID().uuidString.prefix(6))", host: host, port: port)
        super.init()
        if !username.isEmpty { mqtt.username = username; mqtt.password = password }
        mqtt.autoReconnect = false
        mqtt.delegate = self
    }

    func run(timeout: Double, completion: @escaping @Sendable (Bool, String) -> Void) {
        lock.withLock { done = completion }
        if !mqtt.connect(timeout: timeout) { finish(false, "Connection failed") }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout + 1) { [weak self] in self?.finish(false, "Connection timed out") }
    }

    private func finish(_ ok: Bool, _ msg: String) {
        let cb: (@Sendable (Bool, String) -> Void)? = lock.withLock { let c = done; done = nil; return c }
        guard let cb else { return }
        mqtt.delegate = nil
        mqtt.disconnect()
        DispatchQueue.main.async { cb(ok, msg) }
    }

    func mqtt(_ mqtt: CocoaMQTT, didConnectAck ack: CocoaMQTTConnAck) {
        finish(ack == .accept, ack == .accept ? "Connected successfully" : "Rejected: \(ack)")
    }
    func mqttDidDisconnect(_ mqtt: CocoaMQTT, withError err: (any Error)?) { finish(false, "Connection failed") }
    func mqtt(_ mqtt: CocoaMQTT, didPublishMessage message: CocoaMQTTMessage, id: UInt16) {}
    func mqtt(_ mqtt: CocoaMQTT, didPublishAck id: UInt16) {}
    func mqtt(_ mqtt: CocoaMQTT, didReceiveMessage message: CocoaMQTTMessage, id: UInt16) {}
    func mqtt(_ mqtt: CocoaMQTT, didSubscribeTopics success: NSDictionary, failed: [String]) {}
    func mqtt(_ mqtt: CocoaMQTT, didUnsubscribeTopics topics: [String]) {}
    func mqttDidPing(_ mqtt: CocoaMQTT) {}
    func mqttDidReceivePong(_ mqtt: CocoaMQTT) {}
}
