import AppKit
import Darwin
import NyaMacCore

let reopenNotificationName = Notification.Name("com.nyaremote.client.reopen")

/// Holds a process-lifetime advisory file lock (`O_CLOEXEC`) so duplicate launches
/// (e.g. `open -n` racing with a manual Dock click right as an update finishes) activate
/// the existing instance and exit cleanly instead of creating duplicate Dock / menu-bar icons.
final class SingleInstanceLock {
    private let fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        if fd >= 0 {
            close(fd)
        }
    }

    enum AcquireResult {
        case acquired(SingleInstanceLock)
        case alreadyRunning
    }

    static func acquire() -> AcquireResult {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return .acquired(SingleInstanceLock(fd: -1))
        }
        let dirUrl = appSupport.appendingPathComponent("NyaRemoteControl", isDirectory: true)
        try? FileManager.default.createDirectory(at: dirUrl, withIntermediateDirectories: true)
        let lockPath = dirUrl.appendingPathComponent("instance.lock").path

        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            return .acquired(SingleInstanceLock(fd: -1))
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return .alreadyRunning
            }
            return .acquired(SingleInstanceLock(fd: -1))
        }
        return .acquired(SingleInstanceLock(fd: fd))
    }
}

private func activateExistingInstance() {
    DistributedNotificationCenter.default().postNotificationName(
        reopenNotificationName,
        object: nil,
        userInfo: nil,
        deliverImmediately: true
    )
    if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
        let myPid = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .filter { $0.processIdentifier != myPid && !$0.isTerminated }
        running.first?.activate(options: [.activateIgnoringOtherApps])
    }
}

if CommandLine.arguments.contains("--update-hud") {
    runUpdateHudApp(arguments: CommandLine.arguments)
    exit(0)
}

// Check BEFORE acquiring the single-instance lock: if the user accidentally clicks the Dock
// icon while nya-updater is replacing NyaRemoteControl.app, exit immediately so we do not
// fight the updater for file or single-instance locks (the updater will relaunch the new
// version moments later).
if NyaAppClient.isUpdateInProgress() {
    NSLog("[App] Update in progress; exiting so the updater can launch the new version")
    exit(0)
}

let instanceLock: SingleInstanceLock
switch SingleInstanceLock.acquire() {
case .acquired(let lock):
    instanceLock = lock
case .alreadyRunning:
    activateExistingInstance()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
withExtendedLifetime(instanceLock) {
    app.run()
}
