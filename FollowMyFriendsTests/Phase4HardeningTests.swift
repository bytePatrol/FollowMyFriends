import Foundation
import Testing

@Suite("Phase 4: lifecycle, migration, logs, diagnostics")
struct Phase4HardeningTests {
    func tmp(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("fmf-p4-\(UUID().uuidString)").appendingPathComponent(name)
    }

    @Test func trackingIntentPersistsAndResumeIsOptIn() {
        let u = tmp("tracking_state.json"); defer { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        let suite = "fmf-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TrackingStateStore(url: u, defaults: defaults)
        #expect(store.load()?.wasTracking != true, "nothing recorded → never resumes")
        store.save(wasTracking: true)
        #expect(store.load()?.wasTracking == true)
        #expect(SecureFiles.permissions(u.path) == 0o600)
        #expect(TrackingResumePolicy.shouldResume(optIn: true, state: store.load(), keyVerified: true))
        #expect(!TrackingResumePolicy.shouldResume(optIn: false, state: store.load(), keyVerified: true), "opt-in")
        #expect(!TrackingResumePolicy.shouldResume(optIn: true, state: store.load(), keyVerified: false), "needs a key verified against the DB")
        store.save(wasTracking: false)                                         // deliberate Stop
        #expect(!TrackingResumePolicy.shouldResume(optIn: true, state: store.load(), keyVerified: true))
        #expect(!TrackingResumePolicy.shouldResume(optIn: true, state: nil, keyVerified: true))
    }

    /// The ORIGINAL app's settings.json format (no strategy, no version, original defaults).
    @Test func originalAppSettingsMigrateSafely() throws {
        let original = """
        {"customDBPath":"","findMyWaitSeconds":15,"keyFilePath":"/x/LocalStorage.key","launchAtStartup":true,
         "manualRefreshThrottleSeconds":60,"mqttHost":"mqtt.example.invalid","mqttPort":1883,"mqttTopicPrefix":"homeassistant/device_tracker/",
         "mqttUsername":"","nightModeEnabled":false,"nightModeEnd":"07:00","nightModeStart":"23:00","pollIntervalMax":180,
         "pollIntervalMin":45,"randomizeInterval":true,"showInDock":true,
         "trackedPeople":[{"avatarColorName":"blue","id":"00000000-0000-0000-0000-000000000001","identifier":"+15550000001","isActive":true,"name":"Alex"}]}
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(original.utf8))
        #expect(decoded.settingsVersion == 1)
        let m = AppSettings.migrated(decoded, fromOriginalApp: true)
        #expect(m.settingsVersion == AppSettings.currentVersion)
        #expect(m.refreshStrategy == .passive, "a migrated install never launches Find My until the owner chooses")
        #expect(!m.adaptiveRefreshEnabled && !m.resumeTrackingOnLaunch && !m.keepMacAwakeWhileTracking)
        #expect(m.pollIntervalMin == 45 && m.pollIntervalMax == 180 && m.findMyWaitSeconds == 15 && m.randomizeInterval)
        #expect(m.mqttHost == "mqtt.example.invalid" && m.mqttTopicPrefix == "homeassistant/device_tracker/")
        #expect(m.trackedPeople.count == 1 && m.trackedPeople[0].isActive && m.trackedPeople[0].name == "Alex")
        // round trip through the current encoder keeps everything
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(m))
        #expect(again.settingsVersion == 2 && again.refreshStrategy == .passive && again.trackedPeople == m.trackedPeople)
    }

    @Test func ownSettingsMigrationPreservesChoices() throws {
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s); s.adaptiveRefreshEnabled = true; s.settingsVersion = 1
        let m = AppSettings.migrated(s)
        #expect(m.refreshStrategy == .scheduledLaunch && m.adaptiveRefreshEnabled && m.settingsVersion == 2)
    }

    @Test func stopIsHonouredEvenIfTheStateFileCannotBeWritten() throws {
        let u = tmp("tracking_state.json"); defer { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        let suite = "fmf-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TrackingStateStore(url: u, defaults: defaults)
        store.save(wasTracking: true)
        // the state file becomes unwritable (path replaced by a non-empty directory)
        try FileManager.default.removeItem(at: u)
        try FileManager.default.createDirectory(at: u.appendingPathComponent("x"), withIntermediateDirectories: true)
        #expect(store.save(wasTracking: false), "the marker removal recorded the Stop")
        #expect(!FileManager.default.fileExists(atPath: store.markerURL.path))
        #expect(!TrackingResumePolicy.shouldResume(optIn: true, state: store.load(), keyVerified: true))
        // even a UserDefaults flag left at "true" cannot authorise resume without the marker
        defaults.set(true, forKey: TrackingStateStore.defaultsKey)
        #expect(!TrackingResumePolicy.shouldResume(optIn: true, state: store.load(), keyVerified: true))
    }

    @Test func newerSettingsAreNeverDowngradedAndLoginItemIsNotInheritedFromTheOriginal() throws {
        let newer = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"settingsVersion":7,"refreshStrategy":"scheduledLaunch"}"#.utf8))
        let m = AppSettings.migrated(newer)
        #expect(m.isFromNewerVersion && m.settingsVersion == 7, "kept as-is; save() refuses to overwrite")
        // a newer file that no longer even decodes here is still recognised as newer
        let undecodable = Data(#"{"settingsVersion":9,"mqttPort":"not-an-int"}"#.utf8)
        #expect((try? JSONDecoder().decode(AppSettings.self, from: undecodable)) == nil)
        #expect(AppSettings.peekVersion(undecodable) == 9)
        #expect(AppSettings.peekVersion(Data("garbage".utf8)) == nil, "unknown version → treated read-only by load()")
        let newerOriginal = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"settingsVersion":7,"launchAtStartup":true,"refreshStrategy":"scheduledLaunch"}"#.utf8))
        let mo = AppSettings.migrated(newerOriginal, fromOriginalApp: true)
        #expect(!mo.launchAtStartup && mo.refreshStrategy == .passive, "original-app safety overrides apply before the version check")
        #expect(!mo.isFromNewerVersion && mo.settingsVersion == AppSettings.currentVersion,
                "a seed from the original goes to this app's own file and must remain saveable")
        let original = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"launchAtStartup":true}"#.utf8))
        #expect(AppSettings.migrated(original, fromOriginalApp: true).launchAtStartup == false)
    }

    @Test func logGrowthIsBoundedEvenWhenRotationFails() throws {
        let u = tmp("app.log")
        let old = URL(fileURLWithPath: u.path + ".1")
        defer { chmod(old.path, 0o700); try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: old.appendingPathComponent("keep"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: old.appendingPathComponent("keep/f"))
        chmod(old.appendingPathComponent("keep").path, 0o500)                  // undeletable previous generation
        chmod(old.path, 0o500)
        for _ in 0..<40 { SecureFiles.appendPrivate(Data(repeating: 0x61, count: 100), to: u, rotateAt: 1000) }
        let size = (try FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? -1
        #expect(size <= 1000, "lines are dropped rather than growing the log past the limit (size \(size))")
        chmod(old.appendingPathComponent("keep").path, 0o700)
    }

    @Test func logRotationBoundsDiskUse() throws {
        let u = tmp("app.log"); defer { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        for _ in 0..<40 { SecureFiles.appendPrivate(Data(repeating: 0x61, count: 100), to: u, rotateAt: 1000) }
        let size = (try FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? -1
        #expect(size <= 1000, "incoming record counted before appending")
        #expect(FileManager.default.fileExists(atPath: u.path + ".1"))
        #expect(SecureFiles.permissions(u.path) == 0o600 && SecureFiles.permissions(u.path + ".1") == 0o600)
        #expect(!FileManager.default.fileExists(atPath: u.path + ".2"), "only one previous generation")
    }

    @Test func accessProbeDistinguishesReadableMissingDenied() throws {
        let u = tmp("LocalStorage.db"); defer { chmod(u.path, 0o600); try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        #expect(AccessProbe.check(u.path) == .missing)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: u)
        #expect(AccessProbe.check(u.path) == .readable)
        chmod(u.path, 0o000)
        #expect(AccessProbe.check(u.path) == .denied)
    }

    @Test func diagnosticsAreContentFree() {
        let d = DiagnosticsInput(appVersion: "1.0 (1)", osVersion: "27", strategy: "scheduledLaunch", adaptive: true,
                                 pollMin: 45, pollWait: 15, randomize: false, isTracking: true, trackedActive: 2, trackedTotal: 3,
                                 dbAccess: .readable, walAccess: .readable,
                                 lastScanSummary: "frames=118 valid=118 committed=118 pages=2 dbPages=30 ckptSeq=1759 cksum=ciphertext stop=end of file",
                                 readStats: "requested 3", watcherStats: "events 1", mqttState: "connected",
                                 launches: 5, floorDeferrals: 1, launchesLastHour: 5, ledgerState: "loaded", keyWarnings: 2)
        let r = DiagnosticsReport.make(d)
        #expect(r.contains("strategy: scheduledLaunch") && r.contains("cksum=ciphertext") && r.contains("people: 2 active / 3"))
        for s in ["@", "+1555", "latitude", "/Users/", "Library/"] { #expect(!r.contains(s), "diagnostics must not contain \(s)") }
    }
    @Test func defaultsAndFallbacksNeverEnableMQTTOrLaunches() throws {
        let d = AppSettings()
        #expect(d.mqttHost.isEmpty, "default/fallback settings: MQTT disabled")
        #expect(d.refreshStrategy == .passive && !d.resumeTrackingOnLaunch && !d.adaptiveRefreshEnabled && !d.launchAtStartup)
        let sparse = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"pollIntervalMin": 120}"#.utf8))
        #expect(sparse.mqttHost.isEmpty, "a file without mqttHost keeps MQTT disabled")
        #expect((try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"mqttPort": "x"}"#.utf8))) == nil,
                "a mistyped field fails decoding → load() uses read-only defaults (MQTT disabled)")
    }

    @Test func loginItemToggleMirrorsActualRegistration() {
        var stale = AppSettings(); stale.launchAtStartup = true       // old v1 file says "on"
        #expect(stale.withLoginItemStatus(registered: false).launchAtStartup == false, "never claims a login item that isn't registered")
        var off = AppSettings(); off.launchAtStartup = false
        #expect(off.withLoginItemStatus(registered: true).launchAtStartup == true)
        #expect(stale.withLoginItemStatus(registered: false).trackedPeople == stale.trackedPeople, "nothing else changes")
    }
}

/// Full-stack E3 regression with synthetic data: each scheduled launch makes the synthetic
/// "agent" commit a newer fix; the production reader picks it up and the app's own processing
/// publishes it to the loopback broker — cycle after cycle, at the E3 cadence.
@Suite("Phase 4: full-stack E3 regression (synthetic, loopback)", .serialized)
@MainActor
struct FullStackE3Tests {
    @Test func everyScheduledLaunchDeliversANewFixToHomeAssistant() async throws {
        let scale = 0.01
        let fx = try SQLiteFixture()
        let files = try EncryptedFixtureFiles()
        let mirror = EncryptedMirror(files)
        var version = 1
        try fx.commitVersion(version); try mirror.sync(try fx.snapshot())

        let broker = MockMQTTBroker(); try broker.start(); defer { broker.stop() }
        var s = AppSettings(); RefreshPolicy.applyE3Preset(&s)
        s.mqttHost = "127.0.0.1"; s.mqttPort = Int(broker.port); s.mqttTopicPrefix = "test/fmf/"
        var o = MQTTService.Options(); o.initialBackoff = 0.1; o.maxBackoff = 0.3; o.jitter = 0
        let mqtt = MQTTService(settings: s, options: o, passwordProvider: { nil })
        mqtt.connect()
        #expect(await waitUntil(3) { mqtt.connectionState == .connected })

        var people = [TrackedPerson(name: "Alex Example", identifier: "friend-a@example.invalid")]
        var states: [UUID: PersonPublishState] = [:]
        var simulatedNow = SQLiteFixture.fixTime(version).addingTimeInterval(20)
        let reader = DatabaseReader()
        let coord = ReadCoordinator { try await reader.readFriends(keyPath: files.keyPath, customDBPath: files.dbPath) }
        coord.onRecords = { recs, _ in
            let r = LocationProcessor.apply(records: recs, people: people, isTracking: true, publishStates: &states,
                                            now: simulatedNow, config: mqtt.haConfig)
            people = r.people; mqtt.publish(r.messages)
        }
        coord.activate()
        let watcher = WALWatcher(maxLatency: .milliseconds(30), safetyInterval: .milliseconds(300))
        watcher.onWALWritten = { _ in coord.requestReadDetached(.wal) }
        watcher.start(walPath: files.walPath)
        defer { watcher.stop(); coord.deactivate() }

        let launcher = MockLauncher(scale: scale)
        launcher.onTrigger = {                       // Find My launched → the agent receives a newer fix
            version += 1
            try? fx.commitVersion(version); try? mirror.sync(try! fx.snapshot())
            simulatedNow = SQLiteFixture.fixTime(version).addingTimeInterval(20)
        }
        let origin = Date()
        let pipeline = PollPipeline(launcher: launcher, requestRead: { await coord.requestRead(.poll) },
                                    freshness: { .max }, settings: { s }, log: { _, _ in },
                                    now: { Date().timeIntervalSince(origin) / scale })
        let sched = TrackingScheduler(settings: s, timeScale: scale)
        sched.onPoll = { await pipeline.runPoll() }
        sched.start()
        try await Task.sleep(for: .seconds(3.4))
        sched.stop()
        try await Task.sleep(for: .milliseconds(300))

        let attrs = broker.publishes.filter { $0.topic == "test/fmf/alex_example/attributes" }.map(\.payload)
        #expect(pipeline.polls >= 4)
        #expect(launcher.triggers.count == pipeline.polls, "a hidden launch on every poll")
        print("FULLSTACK polls=\(pipeline.polls) launches=\(launcher.triggers.count) version=\(version) attrs=\(attrs.count)")
        // No read happens before the first launch, so v1 is never published: every launch
        // (each one delivers a newer fix) yields exactly one attributes publish.
        #expect(attrs.count == launcher.triggers.count, "one publish per new fix delivered by a launch")
        #expect(attrs.last?.contains(HAPublisher.iso(SQLiteFixture.fixTime(version))) == true, "latest source timestamp")
        #expect(!broker.publishes.contains { $0.topic.hasSuffix("/state") })
        let gaps = zip(launcher.triggers, launcher.triggers.dropFirst()).map { $1.timeIntervalSince($0) }
        #expect(gaps.allSatisfy { $0 > 0.55 && $0 < 0.8 }, "E3 cadence (scaled ≈0.6 s): \(gaps)")
        await mqtt.shutdown()
    }
}
