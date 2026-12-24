import Foundation

/// Freshness is measured from SOURCE location timestamps (when the device recorded the
/// fix), never from the time this app last read the database.
enum Freshness {
    /// Seconds since the newest fix among ACTIVE tracked people that have a location.
    /// People without a location are ignored so a contact who stopped sharing cannot
    /// make the data look permanently stale (and so increase refresh attempts).
    /// `Int.max` when no active person has a location yet.
    static func secondsSinceNewestFix(_ people: [TrackedPerson], now: Date) -> Int {
        // Fixes more than 60 s in the future (clock skew) are not evidence of freshness.
        let newest = people.filter(\.isActive).compactMap { $0.lastLocation?.timestamp }
            .filter { $0.timeIntervalSince(now) <= 60 }.max()
        guard let newest else { return Int.max }
        return max(0, Int(now.timeIntervalSince(newest)))
    }
}
