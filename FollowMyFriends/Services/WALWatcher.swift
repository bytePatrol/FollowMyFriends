import Foundation

/// Watches the SQLite WAL written by findmylocateagent and reports changes.
///
/// Reliability (vs. the pre-Phase-1 single-fd `.write` watcher, which went deaf when
/// the WAL was deleted or replaced):
///   • watches the file for write/extend/delete/rename/revoke and RE-ARMS on the new
///     inode when the WAL is replaced, deleted or recreated;
///   • watches the parent directory so a recreated WAL is noticed immediately;
///   • a low-frequency `stat()` safety check catches any missed event (inode, size or
///     mtime changed without a notification);
///   • max-latency coalescing: the callback fires at most `maxLatency` after the FIRST
///     event of a burst, so a continuous stream of writes can never postpone a read
///     indefinitely (the old debounce restarted its timer on every event).
/// The reader only applies committed frames, so firing mid-transaction is safe; the
/// read coordinator merges any follow-up events into one more read.
/// Logs carry no location data.
@MainActor
final class WALWatcher {
    enum Trigger: String, Sendable { case write, replaced, created, safetyCheck }

    struct Stats: Sendable, Equatable {
        var events = 0, fires = 0, rearms = 0, safetyDetections = 0
    }

    /// Called on the main actor after a change is detected (coalesced).
    var onWALWritten: (@MainActor (Trigger) -> Void)?
    var onLog: (@MainActor (String) -> Void)?
    private(set) var stats = Stats()
    private(set) var isRunning = false
    /// Test hook: drop file-system notifications so only the safety check can detect changes.
    var ignoreFileSystemEventsForTesting = false

    private let maxLatency: Duration
    private let safetyInterval: Duration
    private var path = ""
    private var fileSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var armedInode: UInt64?
    private var lastSeen: FileSignature?
    private var pendingFire: Task<Void, Never>?
    private var pendingTrigger: Trigger?
    private var safetyTask: Task<Void, Never>?
    private let fs = LocalFileSystem()

    init(maxLatency: Duration = .seconds(1), safetyInterval: Duration = .seconds(5)) {
        self.maxLatency = maxLatency
        self.safetyInterval = safetyInterval
    }

    var isArmed: Bool { fileSource != nil }

    // MARK: - Control

    func start(walPath: String) {
        stop()
        path = walPath
        isRunning = true
        armDirectory()
        if !armFile() {
            onLog?("WAL watcher: WAL not present yet — waiting for it to be created")
        }
        lastSeen = fs.signature(path)
        let interval = safetyInterval
        safetyTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, self.isRunning else { return }
                self.safetyCheck()
            }
        }
    }

    func stop() {
        isRunning = false
        pendingFire?.cancel(); pendingFire = nil; pendingTrigger = nil
        safetyTask?.cancel(); safetyTask = nil
        disarmFile()
        dirSource?.cancel(); dirSource = nil
    }

    // MARK: - Arming

    @discardableResult
    private func armFile() -> Bool {
        disarmFile()
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return false }
        var st = stat()
        guard fstat(fd, &st) == 0 else { close(fd); return false }
        armedInode = UInt64(st.st_ino)
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke, .attrib], queue: .main)
        src.setEventHandler { [weak self, weak src] in
            MainActor.assumeIsolated {
                guard let self, let src else { return }
                self.handleFileEvent(src.data)
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        fileSource = src
        return true
    }

    private func disarmFile() {
        fileSource?.cancel()
        fileSource = nil
        armedInode = nil
    }

    private func armDirectory() {
        let dir = (path as NSString).deletingLastPathComponent
        let fd = open(dir, O_EVTONLY)
        guard fd >= 0 else {
            onLog?("WAL watcher: cannot watch the database folder (errno \(errno)); relying on safety checks")
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write], queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.handleDirectoryEvent() }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        dirSource = src
    }

    // MARK: - Events

    private func handleFileEvent(_ ev: DispatchSource.FileSystemEvent) {
        guard !ignoreFileSystemEventsForTesting else { return }
        stats.events += 1
        if !ev.intersection([.delete, .rename, .revoke]).isEmpty {
            // The watched inode is gone or moved: re-arm on whatever is at the path now.
            disarmFile()
            if armFile() {
                stats.rearms += 1
                signal(.replaced)
            }
            return
        }
        signal(.write)
    }

    private func handleDirectoryEvent() {
        guard isRunning, !ignoreFileSystemEventsForTesting else { return }
        let sig = fs.signature(path)
        if sig == nil {
            if fileSource != nil { disarmFile() }
            return
        }
        if sig?.inode != armedInode {
            let wasArmed = armedInode != nil
            if armFile() {
                stats.rearms += 1
                signal(wasArmed ? .replaced : .created)
            }
        }
    }

    private func safetyCheck() {
        guard let sig = fs.signature(path) else {
            if fileSource != nil { disarmFile() }
            return
        }
        if sig.inode != armedInode {
            let wasArmed = armedInode != nil
            if armFile() {
                stats.rearms += 1
                stats.safetyDetections += 1
                signal(wasArmed ? .replaced : .created)
            }
        } else if pendingFire == nil, sig != lastSeen {
            stats.safetyDetections += 1
            signal(.safetyCheck)
        }
    }

    /// Coalesce: fire once, at most `maxLatency` after the first event of a burst.
    private func signal(_ trigger: Trigger) {
        guard isRunning else { return }
        if pendingTrigger == nil || trigger != .write { pendingTrigger = trigger }
        guard pendingFire == nil else { return }
        let delay = maxLatency
        pendingFire = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.isRunning else { return }
            let t = self.pendingTrigger ?? .write
            self.pendingFire = nil
            self.pendingTrigger = nil
            self.lastSeen = self.fs.signature(self.path)
            self.stats.fires += 1
            self.onWALWritten?(t)
        }
    }
}
