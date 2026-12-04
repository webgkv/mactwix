import AppKit
import Darwin
import Foundation

/// Watches trigger apps and toggles AWDL. Runs inside the root helper so it
/// keeps working after the menubar app quits.
final class AutoModeEngine {
    static let shared = AutoModeEngine()

    private(set) var isEnabled = false
    /// Latest poll result — used by AWDLWatchdog while Auto is on.
    private(set) var isTriggerActive = false
    private var triggers: Set<String> = []
    private var timer: Timer?
    private var lastTorrentActive: Bool?
    /// Bundle-ID cache keyed by `.app` path — avoids re-parsing Info.plist every tick.
    private var bundleIDCache: [String: String] = [:]

    /// Poll interval. Detection uses libproc (no forks); keep modest for responsiveness.
    private let pollInterval: TimeInterval = 5.0

    private init() {}

    func start() {
        HelperState.shared.load()
        if HelperState.shared.autoMode {
            setEnabled(true, triggers: HelperState.shared.triggerBundleIDs)
        }
        NetworkOps.shared.reapplyPersistedPolicy()
        // Always run watchdog: covers forced AWDL-off and Apple Silicon re-enable.
        AWDLWatchdog.shared.start()
    }

    func setEnabled(_ enabled: Bool, triggers: [String]) {
        isEnabled = enabled
        self.triggers = Set(triggers.isEmpty ? FixValues.defaultTriggerBundleIDs : triggers)
        HelperState.shared.autoMode = enabled
        HelperState.shared.triggerBundleIDs = Array(self.triggers)
        HelperState.shared.save()

        timer?.invalidate()
        timer = nil
        lastTorrentActive = nil
        isTriggerActive = false

        guard enabled else {
            AWDLWatchdog.shared.start()
            return
        }

        let t = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.current.add(t, forMode: .common)
        timer = t
        AWDLWatchdog.shared.start()
        tick()
    }

    private func tick() {
        let active = isAnyTriggerRunning()
        isTriggerActive = active
        if lastTorrentActive == active { return }
        lastTorrentActive = active
        do {
            if active {
                try NetworkOps.shared.setAWDL(up: false)
                Logger.log("Auto: trigger app running → AWDL down")
            } else {
                try NetworkOps.shared.setAWDL(up: true)
                Logger.log("Auto: no trigger apps → AWDL up")
            }
        } catch {
            Logger.log("Auto tick error: \(error.localizedDescription)")
        }
    }

    private func isAnyTriggerRunning() -> Bool {
        // Prefer NSWorkspace when visible (cheap, no fork). Root LaunchDaemon
        // often cannot see the console user's apps — fall back to libproc.
        let wsApps = NSWorkspace.shared.runningApplications
        if wsApps.contains(where: { app in
            guard let bid = app.bundleIdentifier else { return false }
            return triggers.contains(bid)
        }) {
            return true
        }
        return isAnyTriggerRunningViaProc()
    }

    /// Scan process list with libproc — no `lsappinfo` / `pgrep` forks.
    private func isAnyTriggerRunningViaProc() -> Bool {
        let type = UInt32(PROC_ALL_PIDS)
        let byteCount = proc_listpids(type, 0, nil, 0)
        guard byteCount > 0 else { return false }

        let capacity = Int(byteCount) / MemoryLayout<pid_t>.size
        var pids = [pid_t](repeating: 0, count: capacity)
        let filled = proc_listpids(type, 0, &pids, byteCount)
        guard filled > 0 else { return false }

        let count = Int(filled) / MemoryLayout<pid_t>.size
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let pathLen = proc_pidpath(pid, &pathBuf, UInt32(MAXPATHLEN))
            guard pathLen > 0 else { continue }
            let path = String(cString: pathBuf)
            guard let bundlePath = appBundlePath(fromExecutablePath: path) else { continue }
            if let bid = bundleID(forAppPath: bundlePath), triggers.contains(bid) {
                return true
            }
        }
        return false
    }

    private func appBundlePath(fromExecutablePath path: String) -> String? {
        guard let range = path.range(of: ".app") else { return nil }
        return String(path[..<range.upperBound])
    }

    private func bundleID(forAppPath path: String) -> String? {
        if let cached = bundleIDCache[path] {
            return cached
        }
        guard let bid = Bundle(path: path)?.bundleIdentifier else { return nil }
        bundleIDCache[path] = bid
        return bid
    }
}
