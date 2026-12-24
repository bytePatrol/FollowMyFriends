import Foundation

/// One MQTT message to send.
struct OutboundMessage: Sendable, Equatable {
    var topic: String
    var payload: String
    var retain: Bool
}

struct HAPublishConfig: Sendable, Equatable {
    var topicPrefix: String = "homeassistant/device_tracker/"
    /// Fix older than this → still shown, but attribute `stale: true`.
    var staleAfter: TimeInterval = 15 * 60
    /// Fix older than this (or no fix at all) → the person's entity becomes unavailable.
    var unavailableAfter: TimeInterval = 6 * 3600
}

/// Per-person record of what was last published, for de-duplication.
struct PersonPublishState: Sendable, Equatable {
    var publishedFix: Date?
    var publishedLat: Double?
    var publishedLon: Double?
    var available: Bool?
    var stale: Bool?
}

/// Pure Home Assistant MQTT device-tracker payload planning.
///
/// Discovery is backward compatible: same discovery topic, `unique_id` and `name` as
/// before, so HA keeps the existing entity (and its entity_id and automations).
/// Changes (per the HA MQTT device-tracker docs):
///   • NO `state_topic`. HA derives home / zone / not_home from latitude, longitude and
///     gps_accuracy. With the old `home`/`not_home` state (from Apple's place label) every
///     update first set that state and then the GPS attributes re-derived the zone, so
///     each update could flash a wrong state (a friend at THEIR home briefly "home"; a
///     friend in Work briefly "not_home") and fire automations. Verified on an isolated
///     HA 2026.2.
///   • Availability: bridge LWT topic + per-person topic (`availability_mode: all`).
///   • Attributes carry the SOURCE fix timestamp; no `last_update: now`, and nothing is
///     republished unless the fix changed, its stale flag flipped, or a reconnect forces
///     a resync.
enum HAPublisher {
    static let discoveryPrefix = "homeassistant/device_tracker/"
    static let online = "online"
    static let offline = "offline"

    /// UNCHANGED from the pre-Phase-1 `MQTTService.makeSlug` — entity identity depends on it.
    static func slug(for person: TrackedPerson) -> String {
        person.displayName
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "@", with: "_at_")
            .replacingOccurrences(of: "+", with: "")
            .filter { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    static func discoveryTopic(_ person: TrackedPerson) -> String { "\(discoveryPrefix)\(slug(for: person))/config" }
    static func attributesTopic(_ person: TrackedPerson, _ c: HAPublishConfig) -> String { "\(c.topicPrefix)\(slug(for: person))/attributes" }
    static func availabilityTopic(_ person: TrackedPerson, _ c: HAPublishConfig) -> String { "\(c.topicPrefix)\(slug(for: person))/availability" }
    static func availabilityOffline(slug: String, _ c: HAPublishConfig) -> OutboundMessage {
        OutboundMessage(topic: "\(c.topicPrefix)\(slug)/availability", payload: offline, retain: true)
    }
    static func legacyStateTopic(_ person: TrackedPerson, _ c: HAPublishConfig) -> String { "\(c.topicPrefix)\(slug(for: person))/state" }
    static func bridgeAvailabilityTopic(_ c: HAPublishConfig) -> String { "\(c.topicPrefix)fmf_bridge/availability" }
    static func bridgeHeartbeatTopic(_ c: HAPublishConfig) -> String { "\(c.topicPrefix)fmf_bridge/heartbeat" }

    static func discovery(for person: TrackedPerson, _ c: HAPublishConfig) -> OutboundMessage {
        let slug = slug(for: person)
        let payload: [String: Any] = [
            "name": person.displayName,                    // unchanged
            "unique_id": "fmf_\(slug)",                     // unchanged → same entity
            "json_attributes_topic": attributesTopic(person, c),
            "source_type": "gps",
            "availability": [
                ["topic": bridgeAvailabilityTopic(c)],
                ["topic": availabilityTopic(person, c)],
            ],
            "availability_mode": "all",
            "payload_available": online,
            "payload_not_available": offline,
        ]
        return OutboundMessage(topic: discoveryTopic(person), payload: json(payload), retain: true)
    }

    static func bridgeAvailability(online isOnline: Bool, _ c: HAPublishConfig) -> OutboundMessage {
        OutboundMessage(topic: bridgeAvailabilityTopic(c), payload: isOnline ? online : offline, retain: true)
    }

    static func heartbeat(_ now: Date, _ c: HAPublishConfig) -> OutboundMessage {
        OutboundMessage(topic: bridgeHeartbeatTopic(c), payload: iso(now), retain: false)
    }

    static func attributes(_ loc: LocationUpdate, stale: Bool) -> String {
        json([
            "latitude": loc.latitude,
            "longitude": loc.longitude,
            "gps_accuracy": loc.horizontalAccuracy,
            "location_timestamp": iso(loc.timestamp),       // when the DEVICE recorded the fix
            "motion_state": loc.motionStateDescription.lowercased(),
            "location_label": loc.displayLabel,              // display only — not a state
            "stale": stale,
        ])
    }

    /// A fix with Apple's missing-timestamp sentinel (reference date) is not a usable fix.
    static func hasUsableTimestamp(_ loc: LocationUpdate) -> Bool {
        loc.timestamp.timeIntervalSinceReferenceDate > 86_400
    }

    /// Messages needed to bring HA in line with `location` for `person`.
    /// - force: resync everything (after a (re)connect), ignoring de-duplication.
    static func plan(person: TrackedPerson, location: LocationUpdate?, now: Date, _ c: HAPublishConfig,
                     state: inout PersonPublishState, force: Bool) -> [OutboundMessage] {
        let availTopic = availabilityTopic(person, c)
        guard let loc = location, hasUsableTimestamp(loc),
              now.timeIntervalSince(loc.timestamp) <= c.unavailableAfter else {
            // No fix, sharing stopped, or far too old: unavailable — never a falsely current location.
            guard force || state.available != false else { return [] }
            state.available = false
            return [OutboundMessage(topic: availTopic, payload: offline, retain: true)]
        }
        var out: [OutboundMessage] = []
        let stale = now.timeIntervalSince(loc.timestamp) > c.staleAfter
        let fixChanged = state.publishedFix != loc.timestamp || state.publishedLat != loc.latitude
            || state.publishedLon != loc.longitude
        if force || fixChanged || state.stale != stale {
            out.append(OutboundMessage(topic: attributesTopic(person, c), payload: attributes(loc, stale: stale), retain: true))
            state.publishedFix = loc.timestamp
            state.publishedLat = loc.latitude
            state.publishedLon = loc.longitude
            state.stale = stale
        }
        if force || state.available != true {
            out.append(OutboundMessage(topic: availTopic, payload: online, retain: true))   // after attributes
            state.available = true
        }
        return out
    }

    // MARK: - encoding

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}

extension HAPublisher {
    /// Decide the discovery / availability messages that keep HA in step with the People
    /// list. Returns the messages and the people whose location state must be (re)sent.
    ///  • active and not yet discovered this session (added, enabled, renamed): discovery;
    ///  • discovered but now inactive, removed, or renamed away: per-person "offline";
    ///  • force (after a (re)connect): discovery for every active person, and "offline"
    ///    for every inactive tracked person (clears an "online" retained from a previous
    ///    run). Inactive people never get coordinates; discovery is never deleted.
    static func reconcile(people: [TrackedPerson], discovered: inout [UUID: String], force: Bool,
                          _ c: HAPublishConfig) -> (messages: [OutboundMessage], needState: [UUID]) {
        var out: [OutboundMessage] = []
        var need: [UUID] = []
        let active = people.filter(\.isActive)
        let activeSlug = Dictionary(uniqueKeysWithValues: active.map { ($0.id, slug(for: $0)) })
        if force {
            // `discovered` is NOT cleared: it is kept across reconnects and app restarts, so a
            // person removed or renamed while disconnected or stopped is still retired below.
            let known = Set(discovered.values)
            for p in people where !p.isActive && !known.contains(slug(for: p)) {
                out.append(availabilityOffline(slug: slug(for: p), c))
            }
        }
        for (id, s) in discovered.sorted(by: { $0.value < $1.value }) where activeSlug[id] != s {
            out.append(availabilityOffline(slug: s, c))
            discovered[id] = nil
        }
        for p in active where force || discovered[p.id] == nil {
            out.append(discovery(for: p, c))
            discovered[p.id] = activeSlug[p.id]
            need.append(p.id)
        }
        return (out, need)
    }
}
