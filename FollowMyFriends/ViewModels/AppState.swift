import Foundation
import SwiftUI
import Observation
import AppKit

/// Root application state — owns all services, holds all observable data.
@Observable
@MainActor
final class AppState {

    // MARK: - Settings & People

    var settings: AppSettings {
        didSet { syncReadPaths() }
    }
    var trackedPeople: [TrackedPerson] = []
    var availableIdentifiers: [String] = []  // populated by DB scan

    // MARK: - Tracking Runtime

    var isTracking = false
    /// True while a database read is running (UI indicator only; reads are coordinated).
    var isRefreshing: Bool { readCoordinator.isReading }
    var lastRefreshTime: Date?      // when the last successful READ finished (UI only — not freshness)
    var selectedPersonId: UUID?

    // MARK: - Key Status

    var keyIsValid = false
    /// True only when the key decrypted the live database's page 1 (required for auto-resume).
    var keyVerifiedAgainstDB = false
    var keyStatusMessage = "Not checked"
    var needsFullDiskAccess = false

    // MARK: - Logs

    var logs: [LogEntry] = []

    // MARK: - Services

    let mqttService: MQTTService
    let scheduler: TrackingScheduler
    let launcher: FindMyLauncher
    let walWatcher = WALWatcher()
    let notificationService = NotificationService.shared
    let reader = DatabaseReader()
    let readCoordinator: ReadCoordinator
    @ObservationIgnored private(set) var pollPipeline: PollPipeline!
    @ObservationIgnored let trackingActivity = TrackingActivity()
    @ObservationIgnored private var trackingSession = 0
    @ObservationIgnored private var lastAppliedLaunchAtStartup = false
    let adaptive = AdaptiveRefreshController()
    @ObservationIgnored private lazy var launchAccounting = LaunchAccounting(
        ledger: LaunchLedger(url: AppSettings.settingsURL.deletingLastPathComponent().appendingPathComponent("launch_ledger.json")),
        adaptive: adaptive,
        monoNow: { [weak self] in self?.adaptiveNow() ?? Date(timeIntervalSinceReferenceDate: PollPipeline.monotonicSeconds()) },
        log: { [weak self] level, msg in self?.addLog(level, msg) })
    @ObservationIgnored private var lastLoggedMode: AdaptiveRefreshController.Mode?

    /// Monotonic "now" for adaptive timing (sessions, cooldowns, budget): unaffected by
    /// wall-clock changes. Only differences between these values are meaningful.
    func adaptiveNow() -> Date { Date(timeIntervalSinceReferenceDate: PollPipeline.monotonicSeconds()) }
    @ObservationIgnored private var wakeObserver: (any NSObjectProtocol)?
    @ObservationIgnored private let readPaths: ReadPaths

    /// Keep the coordinator's read paths in step with settings; a changed key or DB
    /// path drops the decrypted-page cache.
    private func syncReadPaths() {
        if readPaths.update(keyFilePath: settings.keyFilePath, customDBPath: settings.customDBPath) {
            let reader = self.reader
            Task { await reader.invalidate() }
        }
    }

    // MARK: - Init

    init() {
        // The login-item toggle shows the REAL registration (read-only check; nothing is
        // registered here). A stored `true` from an old file must not claim a login item
        // that does not exist.
        let loaded = AppSettings.load().withLoginItemStatus(registered: LoginItemService.isRegistered)
        self.settings = loaded
        self.mqttService = MQTTService(settings: loaded)
        self.scheduler = TrackingScheduler(settings: RefreshPolicy.sanitized(loaded))
        self.launcher = FindMyLauncher()
        self.trackedPeople = loaded.trackedPeople
        self.lastAppliedLaunchAtStartup = loaded.launchAtStartup
        let reader = self.reader
        let paths = ReadPaths(keyFilePath: loaded.keyFilePath, customDBPath: loaded.customDBPath)
        self.readPaths = paths
        self.readCoordinator = ReadCoordinator {
            let p = paths.current
            return try await reader.readFriends(keyPath: p.keyFilePath, customDBPath: p.customDBPath)
        }

        setupServiceCallbacks()
        notificationService.requestPermission()
        addLog(.info, "FollowMyFriends started")

        NotificationCenter.default.addObserver(
            forName: .init("DatabaseReaderDiagnostics"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let diag = note.userInfo?["diag"] as? String {
                Task { @MainActor [weak self] in
                    self?.addLog(.findmy, "WAL: \(diag)")
                }
            }
        }

        Task {
            await validateKey()
            resumeTrackingIfNeeded()
        }
    }

    // MARK: - Service Wiring

    private func setupServiceCallbacks() {
        mqttService.onLog = { [weak self] level, msg in
            // Closure is @Sendable; hop to MainActor for the state mutation
            Task { @MainActor [weak self] in
                self?.addLog(level, msg)
            }
        }
        mqttService.onConnected = { [weak self] in
            Task { @MainActor [weak self] in
                // (Re)connect: discovery (identical retained config → no HA churn) and a
                // forced resync of the latest valid state of every active person.
                self?.resyncHomeAssistant(force: true)
            }
        }
        launcher.onLog = { [weak self] msg in
            self?.addLog(.findmy, msg)
        }
        pollPipeline = PollPipeline(
            launcher: launcher,
            requestRead: { [weak self] in await self?.readCoordinator.requestRead(.poll) },
            freshness: { [weak self] in self?.secondsSinceFreshData() ?? Int.max },
            settings: { [weak self] in self?.settings ?? AppSettings() },
            log: { [weak self] level, msg in self?.addLog(level, msg) },
            sessionID: { [weak self] in self?.trackingSession ?? -1 },
            launchGate: { [weak self] in
                guard let self else { return nil }
                if let r = self.launchAccounting.blockReason() { return r }
                return self.adaptive.launchBlockReason(now: self.adaptiveNow(), settings: RefreshPolicy.sanitized(self.settings))
            },
            reserveLaunch: { [weak self] in
                guard let self else { return nil }
                return self.launchAccounting.reserve(waitSeconds: RefreshPolicy.sanitized(self.settings).findMyWaitSeconds)
            },
            explicitFreshness: { [weak self] in
                guard let self else { return false }
                return self.adaptive.freshWindowRemaining(now: self.adaptiveNow()) != nil
            })
        // Budget and floor survive restarts: restore recent launch attempts from the ledger.
        if let newest = launchAccounting.restore(budget: RefreshPolicy.sanitized(settings).maxLaunchesPerHour) {
            pollPipeline.restoreLastLaunch(age: newest)
        }
        configureAdaptiveScheduling()
        scheduler.onPoll = { [weak self] in
            await self?.performPoll()
        }
        // After system sleep, re-read immediately (reads never launch anything).
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isTracking else { return }
                self.addLog(.info, "System woke — reading current location data")
                self.readCoordinator.requestReadDetached(.wake)
            }
        }
        // Event-driven reads go straight to the coordinator: they can never reset,
        // drop or postpone a scheduled poll.
        walWatcher.onWALWritten = { [weak self] trigger in
            guard let self, self.isTracking else { return }
            if trigger != .write { self.addLog(.info, "WAL \(trigger.rawValue) — reading fresh data…") }
            self.readCoordinator.requestReadDetached(.wal)
        }
        walWatcher.onLog = { [weak self] msg in
            self?.addLog(.info, msg)
        }
        readCoordinator.onRecords = { [weak self] records, _ in
            guard let self else { return }
            self.lastRefreshTime = Date()
            self.process(records: records)
        }
        readCoordinator.onError = { [weak self] error, reasons in
            let ctx = reasons.map(\.rawValue).sorted().joined(separator: "+")
            self?.addLog(.error, "Read (\(ctx)) failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Key Management

    func validateKey() async {
        keyVerifiedAgainstDB = false
        guard !settings.keyFilePath.isEmpty else {
            keyIsValid = false
            keyStatusMessage = "No key file configured"
            return
        }

        // Step 1: verify the key file itself is readable and 32 bytes
        let key: Data
        do {
            key = try FindMyDecryptor.loadKey(from: settings.keyFilePath)
        } catch {
            keyIsValid = false
            keyStatusMessage = error.localizedDescription
            addLog(.error, "Key file error: \(error.localizedDescription)")
            return
        }

        // Advisory only — the key is never moved, copied or modified by the app.
        for warning in KeyFileSafety.warnings(for: settings.keyFilePath) {
            addLog(.warn, warning)
        }

        // Step 2: try to verify against the live DB (requires Full Disk Access)
        let resolvedDBPath = settings.customDBPath.isEmpty ? DatabaseReader.dbPath : settings.customDBPath
        let dbURL = URL(fileURLWithPath: resolvedDBPath)
        do {
            keyIsValid = try FindMyDecryptor.verifyKey(key, dbPath: dbURL)
            keyVerifiedAgainstDB = keyIsValid
            needsFullDiskAccess = false
            keyStatusMessage = keyIsValid
                ? "Key valid (\(key.count) bytes) ✓"
                : "Key verification failed — key may be wrong"
            if keyIsValid {
                addLog(.info, "Key verified ✓")
            } else {
                addLog(.error, "Key verification failed")
            }
        } catch FindMyDecryptor.Error.fileReadError {
            // DB isn't accessible — needs Full Disk Access.
            // Key file itself loaded fine; mark valid so the user can proceed.
            keyIsValid = true
            needsFullDiskAccess = true
            keyStatusMessage = "Key loaded (\(key.count) bytes) — Full Disk Access required"
            addLog(.warn, "FindMy DB not accessible. Go to System Settings → Privacy & Security → Full Disk Access and add FollowMyFriends.")
        } catch {
            keyIsValid = false
            keyStatusMessage = error.localizedDescription
            addLog(.error, "Key error: \(error.localizedDescription)")
        }
    }

    // MARK: - Tracking Control

    func startTracking() {
        guard keyIsValid else {
            addLog(.error, "Cannot start: key invalid")
            return
        }
        guard !isTracking else { return }
        isTracking = true
        trackingSession += 1
        publishStates = [:]
        hasReadThisSession = false
        readCoordinator.activate()
        mqttService.connect()  // discovery + state resynced via onConnected
        startWALWatcher()
        trackingActivity.begin(keepAwake: settings.keepMacAwakeWhileTracking)
        scheduler.start()
        startAvailabilityTimer()
        readCoordinator.requestReadDetached(.start)   // immediate READ only — never launches anything
        trackingStateStore.save(wasTracking: true)
        addLog(.info, "Tracking started")
    }

    /// Deliberate Stop (user): records the intent so tracking does NOT resume on next launch.
    func stopTracking() {
        guard isTracking else { return }
        if !trackingStateStore.save(wasTracking: false) {
            addLog(.error, "Could not record that tracking was stopped — automatic resume may not respect this Stop")
        }
        haltTracking()
        addLog(.info, "Tracking stopped")
    }

    /// Stop everything tracking owns, without changing the persisted intent (also used on quit).
    private func haltTracking(disconnectMQTT: Bool = true) {
        guard isTracking else { return }
        isTracking = false
        trackingSession += 1
        readCoordinator.deactivate()   // in-flight read results are discarded, not published
        scheduler.stop()
        walWatcher.stop()
        availabilityTask?.cancel(); availabilityTask = nil
        launcher.cancelSession()            // invalidates in-flight launches; quits only our own instance
        pollPipeline.clearBlocked()
        trackingActivity.end()
        if disconnectMQTT { mqttService.disconnect() }   // bridge "offline", then DISCONNECT; no reconnect
    }

    // MARK: - Diagnostics (Phase 4)

    func diagnosticsReport() async -> String {
        let db = settings.customDBPath.isEmpty ? DatabaseReader.dbPath : settings.customDBPath
        let scan = await reader.lastScan
        let rs = readCoordinator.stats, ws = walWatcher.stats
        let info = Bundle.main.infoDictionary
        let input = DiagnosticsInput(
            appVersion: "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            strategy: settings.refreshStrategy.rawValue, adaptive: settings.adaptiveRefreshEnabled,
            pollMin: settings.pollIntervalMin, pollWait: settings.findMyWaitSeconds, randomize: settings.randomizeInterval,
            isTracking: isTracking,
            trackedActive: trackedPeople.filter(\.isActive).count, trackedTotal: trackedPeople.count,
            dbAccess: AccessProbe.check(db), walAccess: AccessProbe.check(db + "-wal"),
            lastScanSummary: scan?.summary,
            readStats: "requested \(rs.requested) started \(rs.started) coalesced \(rs.coalesced) failed \(rs.failed) discarded \(rs.discarded)",
            watcherStats: "events \(ws.events) fires \(ws.fires) rearms \(ws.rearms) safety \(ws.safetyDetections)",
            mqttState: "\(mqttService.connectionState) connects \(mqttService.stats.connects) reconnects \(mqttService.stats.reconnectsScheduled) auth-rejections \(mqttService.stats.authRejections)",
            launches: pollPipeline.launches, floorDeferrals: pollPipeline.floorDeferrals,
            launchesLastHour: adaptive.launchesInLastHour(now: adaptiveNow()),
            ledgerState: "\(launchAccounting.ledger.loadState)\(launchAccounting.ledger.unpersistedCompletion ? " (completion unsaved)" : "")",
            keyWarnings: KeyFileSafety.warnings(for: settings.keyFilePath).count)
        return DiagnosticsReport.make(input)
    }

    func copyDiagnosticsToPasteboard() {
        Task { @MainActor in
            let report = await diagnosticsReport()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report, forType: .string)
            addLog(.info, "Diagnostics copied to the clipboard (no personal data)")
        }
    }

    // MARK: - Lifecycle (Phase 4)

    @ObservationIgnored private let trackingStateStore = TrackingStateStore(
        url: AppSettings.settingsURL.deletingLastPathComponent().appendingPathComponent("tracking_state.json"))

    private func resumeTrackingIfNeeded() {
        guard TrackingResumePolicy.shouldResume(optIn: settings.resumeTrackingOnLaunch,
                                                state: trackingStateStore.load(), keyVerified: keyVerifiedAgainstDB) else { return }
        addLog(.info, "Resuming tracking — it was on when the app last quit or crashed")
        startTracking()
    }

    /// Graceful quit: quit only our own Find My, publish MQTT "offline" (bounded wait),
    /// release power assertions. The persisted tracking intent is kept, so an opted-in
    /// resume restarts tracking on the next launch.
    /// Something still needs a clean shutdown before the process exits.
    var needsGracefulQuit: Bool {
        isTracking || mqttService.pendingShutdown != nil || launcher.hasPendingLaunch
    }

    func prepareForQuit() async {
        if isTracking {
            addLog(.info, "Quitting — stopping tracking gracefully")
            haltTracking(disconnectMQTT: false)
            await mqttService.shutdown()      // awaited: "offline" flushed (bounded) before exit
        }
        await mqttService.awaitPendingShutdown()   // a Stop just before quitting
        // A launch still in flight: wait (bounded) so its late instance is disposed of by
        // cancelSession. Residual (documented): an open that LaunchServices completes only after
        // this process has exited cannot be cancelled by any public API.
        await launcher.waitForPendingLaunch(timeout: .seconds(6))
    }

    // MARK: - Home Assistant publishing

    @ObservationIgnored private var publishStates: [UUID: PersonPublishState] = [:]
    @ObservationIgnored private var hasReadThisSession = false
    @ObservationIgnored private var availabilityTask: Task<Void, Never>?

    /// Publish what HA needs for one ACTIVE person (de-duplicated by HAPublisher).
    private func publishState(for person: TrackedPerson, force: Bool) {
        var r = LocationProcessingResult(people: [])
        LocationProcessor.plan(person, isTracking: isTracking, &publishStates, now: Date(),
                               config: mqttService.haConfig, force: force, into: &r)
        mqttService.publish(r.messages)
        for (level, msg) in r.logs { addLog(level, msg) }
    }

    /// After a (re)connect: discovery for every active person; per-person state only once
    /// this session has read the database (so a reconnect never marks people unavailable
    /// merely because nothing has been read yet).
    private func resyncHomeAssistant(force: Bool) {
        guard isTracking else { return }
        if force { publishStates = [:] }
        reconcileHomeAssistant(force: force)
    }

    /// Slug under which each person's discovery was published in this session.
    @ObservationIgnored private var discovered: [UUID: String] = AppState.loadPublishedSlugs()

    /// Owner-only record of the HA entity slug published per person (survives restarts so
    /// people removed or renamed while the app was stopped can be marked unavailable).
    private nonisolated static var publishedSlugsURL: URL {
        AppSettings.settingsURL.deletingLastPathComponent().appendingPathComponent("ha_published.json")
    }
    private nonisolated static func loadPublishedSlugs() -> [UUID: String] {
        guard let d = try? Data(contentsOf: publishedSlugsURL),
              let m = try? JSONDecoder().decode([String: String].self, from: d) else { return [:] }
        return Dictionary(uniqueKeysWithValues: m.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
    }
    private func savePublishedSlugs() {
        let m = Dictionary(uniqueKeysWithValues: discovered.map { ($0.key.uuidString, $0.value) })
        if let d = try? JSONEncoder().encode(m) { try? SecureFiles.writePrivate(d, to: Self.publishedSlugsURL) }
    }

    /// Keep HA in step with the People list while connected: newly active (added, enabled,
    /// renamed) people get discovery and their current state; people disabled, removed or
    /// renamed away get their per-person availability set to "offline" (retained) so HA
    /// never keeps presenting their last location as current. No coordinates are sent for
    /// inactive people, and retained discovery is never deleted automatically (deleting it
    /// would remove the HA entity and break automations — see the Phase 1 report).
    private func reconcileHomeAssistant(force: Bool = false) {
        guard isTracking, mqttService.connectionState == .connected else { return }
        let before = discovered
        let r = HAPublisher.reconcile(people: trackedPeople, discovered: &discovered, force: force, mqttService.haConfig)
        if discovered != before { savePublishedSlugs() }
        mqttService.publish(r.messages)
        for id in r.needState {
            publishStates[id] = nil
            if hasReadThisSession, let p = trackedPeople.first(where: { $0.id == id }) { publishState(for: p, force: true) }
        }
    }

    /// Re-evaluate stale / unavailable transitions even when no new data arrives.
    private func startAvailabilityTimer() {
        availabilityTask?.cancel()
        availabilityTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self, self.isTracking, self.hasReadThisSession else { continue }
                for person in self.trackedPeople where person.isActive { self.publishState(for: person, force: false) }
            }
        }
    }

    private func startWALWatcher() {
        let resolvedPath = settings.customDBPath.isEmpty ? DatabaseReader.dbPath : settings.customDBPath
        let walPath = resolvedPath + "-wal"
        walWatcher.start(walPath: walPath)
        addLog(.info, "WAL watcher started")
    }

    func manualRefresh() {
        let allowed = scheduler.triggerManualPoll()
        if !allowed {
            addLog(.warn, "Manual refresh throttled — wait \(scheduler.secondsUntilManualAllowed)s")
        }
    }

    // MARK: - Poll Pipeline

    /// A scheduled poll. The forced trigger (if any) is chosen by `refreshStrategy`
    /// and only fires when the data is stale — otherwise we just read whatever the
    /// WAL already holds. This is what stops the app from constantly opening Find My.
    func performPoll() async {
        guard isTracking else { return }
        await pollPipeline.runPoll()
    }

    /// Seconds since the newest SOURCE location fix among active tracked people (the
    /// device-recorded timestamp, not the time we last read the database). People
    /// without a location are ignored, so someone who stopped sharing cannot make the
    /// data look permanently stale and increase refresh attempts.
    private func secondsSinceFreshData() -> Int {
        Freshness.secondsSinceNewestFix(trackedPeople, now: Date())
    }

    private func process(records: [FriendRecord]) {
        hasReadThisSession = true
        let r = LocationProcessor.apply(records: records, people: trackedPeople, isTracking: isTracking,
                                        publishStates: &publishStates, now: Date(), config: mqttService.haConfig)
        availableIdentifiers = r.availableIdentifiers
        let now = adaptiveNow()
        for (person, location) in r.locationEvents {
            notificationService.checkArrivalDeparture(person: person, newLocation: location)
            adaptive.observe(previous: person.lastLocation, current: location, person: person.id, now: now,
                             fixAge: Date().timeIntervalSince(location.timestamp))
        }
        trackedPeople = r.people
        for (level, msg) in r.logs { addLog(level, msg) }
        mqttService.publish(r.messages)
    }

    // MARK: - Adaptive refresh

    /// Adaptive delays only apply to launching strategies; otherwise the scheduler uses the
    /// fixed / randomised interval exactly as before.
    private func configureAdaptiveScheduling() {
        let s = RefreshPolicy.sanitized(settings)
        guard s.adaptiveRefreshEnabled, s.refreshStrategy != .passive else {
            scheduler.intervalProvider = nil
            return
        }
        scheduler.intervalProvider = { [weak self] elapsed in
            guard let self else { return TimeInterval(s.slowIntervalSeconds) - elapsed }
            let active = Set(self.trackedPeople.filter(\.isActive).map(\.id))
            let plan = self.adaptive.plan(now: self.adaptiveNow(), settings: RefreshPolicy.sanitized(self.settings), activePeople: active)
            if self.lastLoggedMode != plan.mode {
                self.lastLoggedMode = plan.mode
                self.addLog(.info, "Refresh mode: \(plan.mode.rawValue) (\(plan.reason)) — next poll in \(Int(plan.interval))s")
            }
            return max(plan.interval - elapsed, plan.budgetWait)
        }
    }

    /// "Fresh for N minutes": fast cycle for a bounded window (still floored and budgeted).
    func requestFreshWindow() {
        let s = RefreshPolicy.sanitized(settings)
        adaptive.requestFreshWindow(minutes: s.freshWindowMinutes, now: adaptiveNow())
        addLog(.info, "Freshness window: fast refresh for \(s.freshWindowMinutes) min")
        if isTracking { _ = scheduler.triggerManualPoll() }
    }

    func cancelFreshWindow() {
        adaptive.cancelFreshWindow()
        addLog(.info, "Freshness window cancelled")
    }

    /// Remaining seconds of an active freshness window (UI).
    var freshWindowRemaining: Int? {
        adaptive.freshWindowRemaining(now: adaptiveNow()).map { Int($0) }
    }

    // MARK: - People Management

    func addPerson(identifier: String) {
        guard !trackedPeople.contains(where: { $0.identifier == identifier }) else { return }
        let palette = ["blue", "pink", "green", "purple", "orange", "red"]
        let color = palette[trackedPeople.count % palette.count]
        trackedPeople.append(TrackedPerson(identifier: identifier, avatarColorName: color))
        persistSettings()
        addLog(.info, "Added a person to tracking")   // never log phone numbers / emails
    }

    func removePerson(id: UUID) {
        trackedPeople.removeAll { $0.id == id }
        if selectedPersonId == id { selectedPersonId = nil }
        persistSettings()
    }

    func updatePerson(_ updated: TrackedPerson) {
        if let idx = trackedPeople.firstIndex(where: { $0.id == updated.id }) {
            trackedPeople[idx] = updated
            persistSettings()
        }
    }

    // MARK: - Settings Persistence

    func persistSettings() {
        var s = settings
        s.trackedPeople = trackedPeople
        settings = s
        settings.save()
        mqttService.configure(with: settings)
        scheduler.configure(with: RefreshPolicy.sanitized(settings))
        configureAdaptiveScheduling()
        if settings.launchAtStartup != lastAppliedLaunchAtStartup {      // only when the toggle changed
            lastAppliedLaunchAtStartup = settings.launchAtStartup
            do { try LoginItemService.setEnabled(settings.launchAtStartup) }
            catch { addLog(.warn, "Login item could not be \(settings.launchAtStartup ? "enabled" : "disabled"): \(error.localizedDescription)") }
            // Show what the system actually has, whether or not the change succeeded.
            let actual = LoginItemService.isRegistered
            lastAppliedLaunchAtStartup = actual
            if settings.launchAtStartup != actual { settings.launchAtStartup = actual; settings.save() }
        }
        DockPresence.apply(showInDock: settings.showInDock)
        if isTracking, trackingActivity.keepsSystemAwake != settings.keepMacAwakeWhileTracking {
            trackingActivity.begin(keepAwake: settings.keepMacAwakeWhileTracking)   // releases the old token
        }
        reconcileHomeAssistant()
    }

    func saveSettings() {
        persistSettings()
    }

    // MARK: - Database File Picker

    /// Opens NSOpenPanel so the user can explicitly grant access to the FindMy
    /// Application Support directory (covers LocalStorage.db AND LocalStorage.db-wal).
    /// macOS records user-intent access in TCC (kTCCServiceSystemPolicyUserAccess),
    /// which bypasses the FDA requirement for all files in the selected directory.
    func openDatabasePicker() {
        let panel = NSOpenPanel()
        panel.title = "Grant Access to FindMy Folder"
        panel.prompt = "Grant Access"
        panel.message = """
            Navigate to: Library → Group Containers → \
            group.com.apple.findmy.findmylocateagent → Library → Application Support
            Then click "Grant Access" to allow reading the database and WAL files.
            """
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        // Pre-navigate to the FindMy Application Support directory
        let dbDir = URL(fileURLWithPath: DatabaseReader.dbPath).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dbDir.path) {
            panel.directoryURL = dbDir
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }

        // Derive the DB path from the selected directory
        settings.customDBPath = url.appendingPathComponent("LocalStorage.db").path
        // Save a security-scoped bookmark for persistence across launches
        if let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            settings.dbBookmarkData = bookmark
        }
        saveSettings()
        addLog(.info, "Database folder access granted: \(url.path)")
        needsFullDiskAccess = false
        if isTracking { startWALWatcher() }
        Task { await validateKey() }
    }

    func autoDetectKey() {
        if let path = FindMyDecryptor.autoDetectKeyPath() {
            settings.keyFilePath = path
            Task { await validateKey() }
        } else {
            keyStatusMessage = "Key file not found in common locations"
        }
    }

    func scanDatabase() {
        Task {
            do {
                let records = try await reader.readFriends(
                    keyPath: settings.keyFilePath,
                    customDBPath: settings.customDBPath
                )
                availableIdentifiers = records.compactMap { r in
                    r.handleIdentifier.isEmpty ? nil : r.handleIdentifier
                }
                addLog(.findmy, "Scan complete: \(records.count) friends found")
            } catch {
                addLog(.error, "Scan failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Logging

    func addLog(_ level: LogEntry.Level, _ message: String) {
        let entry = LogEntry(timestamp: Date(), level: level, message: message)
        logs.insert(entry, at: 0)
        if logs.count > 1000 { logs = Array(logs.prefix(1000)) }
        writeLogToFile(entry)
    }

    private func writeLogToFile(_ entry: LogEntry) {
        // Serial, owner-only (dir 0700 / file 0600) append. Log lines never contain
        // coordinates, phone numbers/emails, keys or credentials.
        Self.logQueue.async {
            let logDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)
                .first!.appendingPathComponent("Logs/FollowMyFriendsOpt")
            let logFile = logDir.appendingPathComponent("app.log")

            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let line = "[\(fmt.string(from: entry.timestamp))] [\(entry.level.rawValue)] \(entry.message)\n"
            guard let data = line.data(using: .utf8) else { return }
            SecureFiles.appendPrivate(data, to: logFile, rotateAt: LogRotation.maxBytes)
        }
    }

    private nonisolated static let logQueue = DispatchQueue(label: "fmf.log-writer", qos: .background)

    // MARK: - Computed

    var selectedPerson: TrackedPerson? {
        guard let id = selectedPersonId else { return nil }
        return trackedPeople.first { $0.id == id }
    }

    var mqttConnectionState: MQTTConnectionState {
        mqttService.connectionState
    }
}
