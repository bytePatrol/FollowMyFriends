import Foundation
import Network

/// Minimal MQTT 3.1.1 broker for isolated tests. Listens on 127.0.0.1 only, on an
/// ephemeral port. Never forwards anything anywhere.
final class MockMQTTBroker: @unchecked Sendable {
    struct Connect: Sendable, Equatable {
        var clientID: String
        var willTopic: String?
        var willPayload: String?
        var willRetain: Bool
        var hasUsername: Bool
        var hasPassword: Bool
        var at: Date
    }
    struct Publish: Sendable, Equatable { var topic: String; var payload: String; var retain: Bool; var qos: Int }

    enum ConnectBehaviour: Sendable { case accept, refuse(UInt8), ignore }

    fileprivate let queue = DispatchQueue(label: "mock-broker")
    private let lock = NSLock()
    private var listener: NWListener?
    private var conns: [ObjectIdentifier: Session] = [:]
    private(set) var port: UInt16 = 0

    private var _connects: [Connect] = []
    private var _publishes: [Publish] = []
    private var _retained: [String: String] = [:]
    private var _gracefulDisconnects = 0
    private var _behaviour: ConnectBehaviour = .accept
    private var _ackPublishes = true
    private var _dropPayload: String?
    /// Lose (never record, never ack) only publishes with this payload, e.g. "offline".
    var dropPayload: String? {
        get { lock.withLock { _dropPayload } }
        set { lock.withLock { _dropPayload = newValue } }
    }
    /// Simulate a message from another connection (e.g. a late Last Will).
    func injectRetained(topic: String, payload: String) {
        record(publish: Publish(topic: topic, payload: payload, retain: true, qos: 1))
    }
    /// Every recorded publish, in broker order (wills included).
    var publishLog: [Publish] { lock.withLock { _publishes } }
    private var _willsFired = 0
    var willsFired: Int { lock.withLock { _willsFired } }
    fileprivate func recordWill(_ w: Publish) { lock.withLock { _willsFired += 1 }; record(publish: w) }
    /// When false the broker records publishes but never sends PUBACK (stalled link).
    var ackPublishes: Bool {
        get { lock.withLock { _ackPublishes } }
        set { lock.withLock { _ackPublishes = newValue } }
    }

    var connects: [Connect] { lock.withLock { _connects } }
    var publishes: [Publish] { lock.withLock { _publishes } }
    var retained: [String: String] { lock.withLock { _retained } }
    var gracefulDisconnects: Int { lock.withLock { _gracefulDisconnects } }
    var behaviour: ConnectBehaviour {
        get { lock.withLock { _behaviour } }
        set { lock.withLock { _behaviour = newValue } }
    }
    var acceptedSessions: Int { lock.withLock { conns.values.filter(\.connected).count } }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { s in if case .ready = s { ready.signal() }; if case .failed = s { ready.signal() } }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let p = l.port?.rawValue else { throw FixtureError.sqlite("broker start") }
        port = p
        lock.withLock { listener = l }
    }

    /// Abrupt outage: listener and every connection torn down (like a broker crash).
    func stop() {
        let (l, cs): (NWListener?, [Session]) = lock.withLock {
            let v = (listener, Array(conns.values)); listener = nil; conns.removeAll(); return v
        }
        l?.cancel()
        queue.sync { for s in cs { s.drop(fireWill: true) } }
        Thread.sleep(forTimeInterval: 0.1)
    }

    /// Broker closes every client connection cleanly (FIN), listener stays up.
    func closeClients() {
        let cs = lock.withLock { Array(conns.values) }
        queue.sync { for s in cs { s.drop(fireWill: true) } }
    }

    private func accept(_ c: NWConnection) {
        let s = Session(conn: c, broker: self)
        lock.withLock { conns[ObjectIdentifier(s)] = s }
        c.start(queue: queue)
        s.receive()
    }

    fileprivate func remove(_ s: Session) { lock.withLock { _ = conns.removeValue(forKey: ObjectIdentifier(s)) } }

    fileprivate func record(connect: Connect) -> ConnectBehaviour {
        lock.withLock { _connects.append(connect); return _behaviour }
    }

    fileprivate func record(publish p: Publish) {
        lock.withLock {
            _publishes.append(p)
            if p.retain { _retained[p.topic] = p.payload }
        }
    }

    fileprivate func recordGracefulDisconnect() { lock.withLock { _gracefulDisconnects += 1 } }

    /// One TCP connection.
    fileprivate final class Session: @unchecked Sendable {
        let conn: NWConnection
        weak var broker: MockMQTTBroker?
        var buffer = Data()
        var will: Publish?
        var connected = false
        var closed = false
        init(conn: NWConnection, broker: MockMQTTBroker) { self.conn = conn; self.broker = broker }

        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
                guard let self else { return }
                if let data { self.buffer.append(data); self.parse() }
                if done || err != nil { self.drop(fireWill: true) } else if !self.closed { self.receive() }
            }
        }

        func send(_ bytes: [UInt8]) { conn.send(content: Data(bytes), completion: .contentProcessed { _ in }) }

        func drop(fireWill: Bool) {
            guard !closed else { return }
            closed = true
            if fireWill, connected, let w = will { broker?.recordWill(w) }   // unclean loss → LWT
            conn.cancel()
            broker?.remove(self)
        }

        private func parse() {
            while true {
                guard buffer.count >= 2 else { return }
                let b = [UInt8](buffer)
                var mult = 1, len = 0, i = 1
                repeat {
                    guard i < b.count else { return }
                    len += Int(b[i] & 0x7F) * mult; mult *= 128; i += 1
                } while b[i - 1] & 0x80 != 0
                guard b.count >= i + len else { return }
                let body = Array(b[i..<(i + len)])
                buffer.removeFirst(i + len)
                handle(type: b[0] >> 4, flags: b[0] & 0x0F, body: body)
                if closed { return }
            }
        }

        private func str(_ b: [UInt8], _ o: inout Int) -> String {
            let n = Int(b[o]) << 8 | Int(b[o + 1]); o += 2
            defer { o += n }
            return String(decoding: b[o..<(o + n)], as: UTF8.self)
        }

        private func handle(type: UInt8, flags: UInt8, body: [UInt8]) {
            switch type {
            case 1: // CONNECT
                var o = 0
                _ = str(body, &o)              // "MQTT"
                o += 1                          // level
                let f = body[o]; o += 1
                o += 2                          // keepalive
                let cid = str(body, &o)
                var wt: String?, wp: String?
                if f & 0x04 != 0 { wt = str(body, &o); wp = str(body, &o) }
                let hasUser = f & 0x80 != 0, hasPass = f & 0x40 != 0
                let c = Connect(clientID: cid, willTopic: wt, willPayload: wp, willRetain: f & 0x20 != 0,
                                hasUsername: hasUser, hasPassword: hasPass, at: Date())
                if let wt, let wp { will = Publish(topic: wt, payload: wp, retain: f & 0x20 != 0, qos: Int((f >> 3) & 3)) }
                switch broker?.record(connect: c) ?? .accept {
                case .accept: connected = true; send([0x20, 0x02, 0x00, 0x00])
                case .refuse(let rc): send([0x20, 0x02, 0x00, rc])
                    broker?.queue.asyncAfter(deadline: .now() + 0.05) { self.drop(fireWill: false) }
                case .ignore: break
                }
            case 3: // PUBLISH
                var o = 0
                let topic = str(body, &o)
                let qos = Int((flags >> 1) & 3)
                var pid: [UInt8] = []
                if qos > 0 { pid = [body[o], body[o + 1]]; o += 2 }
                let payload = String(decoding: body[o...], as: UTF8.self)
                // Stalled link: when not acking, the publish is lost too (never reaches subscribers).
                guard broker?.ackPublishes ?? true, broker?.dropPayload != payload else { return }
                broker?.record(publish: Publish(topic: topic, payload: payload, retain: flags & 1 != 0, qos: qos))
                if qos == 1 { send([0x40, 0x02] + pid) }
            case 12: send([0xD0, 0x00])          // PINGREQ → PINGRESP
            case 14:                              // DISCONNECT: graceful, no LWT
                broker?.recordGracefulDisconnect()
                drop(fireWill: false)
            default: break
            }
        }
    }
}
