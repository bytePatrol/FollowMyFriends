import Foundation
import Observation

/// Serialises and COALESCES database reads.
///
/// Pre-Phase-1, `performPoll`/`performQuickRead` did `guard !isRefreshing else { return }`:
/// a read requested while another was running was silently dropped. When a WAL quick
/// read was in flight at poll time, the scheduled poll did nothing and the scheduler
/// waited a further full interval (the 107-second cycles observed in E3).
///
/// Here no request is lost: a request made while a read is running guarantees exactly
/// one more read that STARTS after the request (all requests arriving during a read are
/// merged into that single follow-up read). Reads never overlap.
///
/// Session handling: `deactivate()` (Stop Tracking) bumps the session, so results of a
/// read that completes after the stop are discarded and never published.
@MainActor
@Observable
final class ReadCoordinator {
    enum Reason: String, Sendable, Hashable { case poll, wal, manual, start, wake }
    typealias Reader = @Sendable () async throws -> [FriendRecord]

    struct Stats: Sendable, Equatable {
        var requested = 0, started = 0, coalesced = 0, discarded = 0, failed = 0
    }

    private(set) var isActive = false
    private(set) var isReading = false
    private(set) var stats = Stats()

    @ObservationIgnored var onRecords: (@MainActor ([FriendRecord], Set<Reason>) -> Void)?
    @ObservationIgnored var onError: (@MainActor (any Error, Set<Reason>) -> Void)?

    @ObservationIgnored private let reader: Reader
    @ObservationIgnored private var pendingReasons: Set<Reason> = []
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var session = 0

    init(reader: @escaping Reader) {
        self.reader = reader
    }

    func activate() {
        session += 1
        isActive = true
    }

    /// Stop: pending requests are dropped, waiters released, in-flight results discarded.
    func deactivate() {
        session += 1
        isActive = false
        pendingReasons.removeAll()
        let w = waiters
        waiters.removeAll()
        w.forEach { $0.resume() }
    }

    /// Request a read and wait until a read that started AFTER this call has finished
    /// (or until the coordinator is deactivated). Never dropped while active.
    func requestRead(_ reason: Reason) async {
        guard isActive else { return }
        stats.requested += 1
        if isReading || !pendingReasons.isEmpty { stats.coalesced += 1 }
        pendingReasons.insert(reason)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters.append(c)
            if !isReading { startLoop() }
        }
    }

    /// Fire-and-forget variant (WAL watcher events).
    func requestReadDetached(_ reason: Reason) {
        Task { @MainActor in await self.requestRead(reason) }
    }

    private func startLoop() {
        isReading = true
        Task { @MainActor in await self.runLoop() }
    }

    private func runLoop() async {
        while isActive, !pendingReasons.isEmpty {
            let reasons = pendingReasons
            pendingReasons.removeAll()
            let batch = waiters
            waiters.removeAll()
            let mySession = session
            stats.started += 1
            do {
                let records = try await reader()
                if mySession == session, isActive { onRecords?(records, reasons) } else { stats.discarded += 1 }
            } catch {
                stats.failed += 1
                if mySession == session, isActive { onError?(error, reasons) } else { stats.discarded += 1 }
            }
            batch.forEach { $0.resume() }
        }
        isReading = false
        // Release anyone who registered while we were shutting down.
        if !isActive {
            let w = waiters
            waiters.removeAll()
            w.forEach { $0.resume() }
        }
    }
}
