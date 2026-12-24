import Foundation
import AppKit

/// A running Find My instance (process facts only). `launchDate` + `pid` form a stable
/// identity, so a later process that reuses the PID is never mistaken for ours.
struct FindMyInstance: Equatable, Sendable {
    let pid: pid_t
    let isActive: Bool         // frontmost: the user is looking at it
    var launchDate: Date? = nil
    var isHidden: Bool = true

    /// Same process only if BOTH identities carry a launch date (fail closed otherwise).
    func isSameProcess(as other: FindMyInstance) -> Bool {
        guard let a = launchDate, let b = other.launchDate else { return false }
        return pid == other.pid && a == b
    }
}

/// The macOS calls the launcher needs — injectable so tests never launch Find My.
@MainActor
protocol FindMyWorkspace: AnyObject {
    func runningInstances() -> [FindMyInstance]
    /// Open Find My hidden and without activating it. Returns the instance macOS reports
    /// (which may be an ALREADY-running one — the launcher verifies it is new).
    func openHidden() async throws -> FindMyInstance
    func terminate(pid: pid_t)
    /// Called with the PID of any Find My instance the user activates (brings to front).
    var onActivate: (@MainActor (pid_t) -> Void)? { get set }
}

@MainActor
final class SystemFindMyWorkspace: FindMyWorkspace {
    nonisolated static let bundleIdentifier = "com.apple.findmy"
    nonisolated static let appURL = URL(fileURLWithPath: "/System/Applications/FindMy.app")

    var onActivate: (@MainActor (pid_t) -> Void)?
    private var observer: (any NSObjectProtocol)?

    init() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.bundleIdentifier else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated { self?.onActivate?(pid) }
        }
    }

    func runningInstances() -> [FindMyInstance] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier)
            .filter { !$0.isTerminated }
            .map { FindMyInstance(pid: $0.processIdentifier, isActive: $0.isActive, launchDate: $0.launchDate, isHidden: $0.isHidden) }
    }

    func openHidden() async throws -> FindMyInstance {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false   // don't steal focus from the user's active app
        config.hides = true        // launch with all windows hidden (E3-validated)
        let app = try await NSWorkspace.shared.openApplication(at: Self.appURL, configuration: config)
        return FindMyInstance(pid: app.processIdentifier, isActive: app.isActive, launchDate: app.launchDate, isHidden: app.isHidden)
    }

    func terminate(pid: pid_t) {
        NSRunningApplication(processIdentifier: pid)?.terminate()   // graceful; never force
    }
}

/// The E3-validated hidden-launch trigger, with safe process ownership.
///
/// Sequence (unchanged from the original app, validated in E3):
///   open Find My hidden (activates=false, hides=true) → wait `waitSeconds` → caller reads
///   the database while Find My is still alive → Find My quit ~3 s after that read.
///
/// Ownership rules — the app only ever terminates a process it can PROVE it launched:
///   • the instance returned by the launch must be NEW and look like OUR launch: its PID was
///     not running before, it has a launch date not earlier than the request, it is still
///     hidden (re-checked for up to 5 s: macOS hides it only once it finishes launching) and
///     not frontmost, and no activation of it was observed while the launch was
///     pending. Otherwise (the user opened Find My meanwhile) nothing is owned or terminated.
///     Residual: a user launch that is simultaneous, hidden (or hidden during the settle
///     window) and never activated cannot be told apart from ours by any public API. A user
///     opening Find My normally activates it, which is observed and disqualifies it;
///   • identity is PID + launch date and is re-checked before termination (PID reuse);
///   • as soon as the user activates the owned instance, ownership is given up for good;
///   • `cancelSession()` (Stop Tracking) invalidates a launch still in flight: an instance
///     that arrives afterwards is disposed of, and no work leaks into a later session;
///   • termination is graceful (`terminate()`), never forced;
///   • an instance WE opened is remembered (`leftover`) until it exits or the user activates it,
///     so one that hid too slowly to be claimed, or outlived our quit request, is quit at the
///     next poll (or Stop) once it is hidden, instead of being mistaken for the user's forever.
@MainActor
final class FindMyLauncher: FindMyLaunching {
    var onLog: (@MainActor (String) -> Void)?

    private let workspace: any FindMyWorkspace
    private let terminateDelay: Duration
    private let exitWait: Duration
    private let hideSettleTimeout: Duration
    private(set) var owned: FindMyInstance?
    /// Opened by us, never activated by the user, and still running although not `owned`.
    private var leftover: FindMyInstance?
    private var terminationTask: Task<Void, Never>?
    private var session = 0
    private var launchPending = false
    private var activatedWhilePending: Set<pid_t> = []

    var ownedPID: pid_t? { owned?.pid }
    /// True while `openHidden()` is in flight (quit waits for it so a late instance is disposed of).
    var hasPendingLaunch: Bool { launchPending }

    func waitForPendingLaunch(timeout: Duration = .seconds(3)) async {
        let deadline = ContinuousClock.now + timeout
        while launchPending, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    init(workspace: (any FindMyWorkspace)? = nil, terminateDelay: Duration = .seconds(3),
         exitWait: Duration = .seconds(2), hideSettleTimeout: Duration = .seconds(5)) {
        self.workspace = workspace ?? SystemFindMyWorkspace()
        self.terminateDelay = terminateDelay
        self.exitWait = exitWait
        self.hideSettleTimeout = hideSettleTimeout
        self.workspace.onActivate = { [weak self] pid in
            guard let self else { return }
            if self.launchPending { self.activatedWhilePending.insert(pid) }
            if self.leftover?.pid == pid { self.leftover = nil }      // the user's from now on
            guard self.owned?.pid == pid else { return }
            self.owned = nil
            self.terminationTask?.cancel()
            self.log("Find My left running — the user brought it to the front")
        }
    }

    func triggerRefresh(waitSeconds: Int) async -> LaunchOutcome {
        let mySession = session
        reclaimLeftover()
        // A previous cycle's instance still alive: terminate it and wait for THAT process
        // to exit, so this cycle starts a fresh instance (as in E3).
        if let previous = owned {
            terminationTask?.cancel()
            terminateOwnedInstance()
            let deadline = ContinuousClock.now + exitWait
            while ContinuousClock.now < deadline,
                  workspace.runningInstances().contains(where: { $0.isSameProcess(as: previous) }) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if workspace.runningInstances().contains(where: { $0.isSameProcess(as: previous) }) {
                return .notAttempted("previous Find My instance is still exiting")
            }
            guard mySession == session else { return .notAttempted("tracking stopped") }
        }
        let before = workspace.runningInstances()
        if !before.isEmpty {
            log("Find My already open (not launched by FollowMyFriends) — leaving it untouched")
            return .userInstanceRunning
        }

        log("Launching Find My to trigger location poll…")
        let requested = Date()
        let instance: FindMyInstance
        launchPending = true
        activatedWhilePending = []
        defer { launchPending = false }
        do {
            instance = try await workspace.openHidden()
        } catch {
            return .failed(error.localizedDescription)
        }
        // macOS applies `hides` only when the app FINISHES launching, which is usually after
        // openApplication returns (measured on macOS 27: hidden=false at return, hidden=true
        // within 1 s). Re-read the same process (PID + launch date) until it is hidden, bounded,
        // so our own hidden launch is not mistaken for the user's. Activation still disqualifies.
        var current = instance
        let settleDeadline = ContinuousClock.now + hideSettleTimeout
        while !current.isHidden, !current.isActive, !activatedWhilePending.contains(instance.pid),
              ContinuousClock.now < settleDeadline {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { break }   // cancelled: stop polling
            guard let fresh = workspace.runningInstances().first(where: { $0.isSameProcess(as: instance) }) else { break }
            current = fresh
        }
        // Prove the process is new and is our hidden, never-activated launch.
        let isNewAndUntouched = !before.contains(where: { $0.pid == instance.pid })
            && (instance.launchDate.map { $0 >= requested } ?? false)
            && !current.isActive && !activatedWhilePending.contains(instance.pid)
        guard isNewAndUntouched else {
            log("Find My may have been opened by the user during launch — not taking ownership")
            return .notOwned
        }
        guard current.isHidden else {
            // Not proven yet: never quit a visible instance, but do not forget it either.
            leftover = instance
            log("Find My did not finish hiding within \(hideSettleTimeout.components.seconds)s — will quit it at the next poll if it is hidden and you have not used it")
            return .notOwned
        }
        guard mySession == session else {
            // Stop Tracking happened while the launch was pending: dispose of our instance.
            owned = instance
            terminateOwnedInstance()
            return .failed("tracking stopped")
        }
        owned = instance

        // Wait for findmylocateagent to poll and write to the WAL.
        try? await Task.sleep(for: .seconds(waitSeconds))
        guard mySession == session else { return .failed("tracking stopped") }
        return .launched
    }

    /// Called by the poll pipeline AFTER its read finished: quit our instance shortly after.
    func releaseAfterRead() {
        guard let target = owned else { return }
        let delay = terminateDelay
        terminationTask?.cancel()
        terminationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let o = self.owned, o.isSameProcess(as: target) else { return }
            self.terminateOwnedInstance()
        }
    }

    /// Stop Tracking / quit: invalidate any in-flight launch and quit our instance.
    func cancelSession() {
        session += 1
        terminationTask?.cancel()
        if owned == nil { reclaimLeftover() }
        terminateOwnedInstance()
    }

    /// Take ownership of a leftover instance once it is provably our hidden, untouched launch.
    private func reclaimLeftover() {
        guard owned == nil, let target = leftover else { return }
        guard let current = workspace.runningInstances().first(where: { $0.isSameProcess(as: target) }),
              !current.isActive else {
            leftover = nil      // it exited, or the user is using it
            return
        }
        guard current.isHidden else { return }      // still visible: check again next time
        leftover = nil
        owned = current
        log("Quitting a Find My instance left over from an earlier poll")
    }

    func terminateOwnedInstance() {
        guard let target = owned else { return }
        owned = nil
        guard let current = workspace.runningInstances().first(where: { $0.isSameProcess(as: target) }) else {
            return   // already gone (or the PID now belongs to another process): nothing to do
        }
        if current.isActive {
            log("Find My left running — the user brought it to the front")
            return
        }
        leftover = current      // until it has really exited: a quit request can be slow or ignored
        workspace.terminate(pid: current.pid)
        log("Find My terminated (deferred \(terminateDelay.components.seconds)s post-read)")
    }

    private func log(_ msg: String) { onLog?(msg) }
}
