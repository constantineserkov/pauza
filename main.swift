import AppKit
import OSLog
import ServiceManagement

private enum Status: String {
    case checking = "Connecting to Spotify…"
    case waiting = "Open Spotify"
    case ready = "Ready"
    case muted = "Ad muted"
    case manual = "Volume changed manually"
    case off = "Ad muting is off"
    case denied = "Spotify access required"
    case unavailable = "Waiting for Spotify…"
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let spotify = Spotify()
    private let log = Logger(subsystem: Spotify.bundleID + ".pauza", category: "monitor")
    private lazy var muter = AdMute(savedVolume: persistedVolume)
    private var schedule = ProbeSchedule()
    private var timer: Timer?
    private var quickProbeUntil: TimeInterval = 0
    private lazy var adFile = AdFileWatcher { [weak self] in self?.adFileChanged() }
    private var item: NSStatusItem?
    private let statusItem = NSMenuItem()
    private let statusSeparator = NSMenuItem.separator()
    private let toggleItem = NSMenuItem()
    private let settingsItem = NSMenuItem()
    private let loginItem = NSMenuItem()
    private lazy var normalMark = makeMenuBarMark(muted: false)
    private lazy var mutedMark = makeMenuBarMark(muted: true)
    private var status = Status.checking
    private var enabled: Bool { defaults.object(forKey: "enabled") as? Bool ?? true }

    private var persistedVolume: Int? {
        let volume = defaults.integer(forKey: "savedVolume")
        return (1...100).contains(volume) ? volume : nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.isEnabled = false
        toggleItem.title = "Mute ads"
        toggleItem.target = self
        toggleItem.action = #selector(toggle)
        settingsItem.title = "Automation Settings…"
        settingsItem.target = self
        settingsItem.action = #selector(openAutomationSettings)
        loginItem.title = "Launch at Login"
        loginItem.target = self
        loginItem.action = #selector(toggleLaunchAtLogin)
        let quit = NSMenuItem(title: "Quit", action: #selector(quitPauza), keyEquivalent: "q")
        quit.target = self
        quit.image = nil
        [statusItem, statusSeparator, toggleItem, loginItem, settingsItem, .separator(), quit].forEach(menu.addItem)

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item?.menu = menu
        updateMenu()

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(playbackChanged),
            name: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil, suspensionBehavior: .deliverImmediately
        )
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(spotifyLifecycleChanged), name: name, object: nil)
        }
        workspace.addObserver(
            self, selector: #selector(playbackChanged), name: NSWorkspace.didWakeNotification, object: nil
        )
        updateAdWatcher()
        queueProbe(after: 0.1)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        adFile.stop()
        guard let volume = muter.savedVolume, spotify.isRunning else { return }
        do {
            try spotify.restore(volume)
            saveVolume(nil)
        } catch {
            // The next launch can retry restoration.
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateLoginItem()
        if status == .denied || status == .unavailable { queueProbe(after: 0.1) }
    }

    @objc private func playbackChanged(_ notification: Notification) {
        guard enabled || muter.savedVolume != nil else { return }
        bringProbeForward(after: 0.05)
    }

    private func adFileChanged() {
        guard enabled, status != .denied else { return }
        quickProbeUntil = ProcessInfo.processInfo.systemUptime + 0.85
        bringProbeForward(after: 0.015)
    }

    private func updateAdWatcher() {
        if enabled, spotify.isRunning {
            adFile.start()
        } else {
            adFile.stop()
            quickProbeUntil = 0
        }
    }

    @objc private func spotifyLifecycleChanged(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.bundleIdentifier == Spotify.bundleID else { return }
        schedule = ProbeSchedule()
        updateAdWatcher()
        queueProbe(after: 0.25)
    }

    @objc private func quitPauza() { NSApp.terminate(nil) }

    @objc private func toggle() {
        defaults.set(!enabled, forKey: "enabled")
        updateAdWatcher()
        updateMenu()
        queueProbe(after: 0.05)
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: break
            default: try service.register()
            }
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Couldn’t change Launch at Login"
            alert.runModal()
        }
        updateLoginItem()
    }

    private func updateLoginItem() {
        let status = SMAppService.mainApp.status
        loginItem.state = status == .enabled ? .on : .off
        loginItem.title = status == .requiresApproval ? "Approve Launch at Login…" : "Launch at Login"
    }

    @objc private func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    private func bringProbeForward(after delay: TimeInterval) {
        if timer?.isValid == true, let fireDate = timer?.fireDate, fireDate.timeIntervalSinceNow <= delay { return }
        queueProbe(after: delay)
    }

    private func queueProbe(after delay: TimeInterval) {
        timer?.invalidate()
        let next = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.probe() }
        next.tolerance = min(0.1, delay / 8)
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private func probe() {
        guard enabled || muter.savedVolume != nil else {
            spotify.disconnect()
            show(.off)
            return
        }
        guard spotify.isRunning else {
            show(enabled ? .waiting : .off)
            return
        }

        do {
            let playback = try spotify.playback(checkSavedVolume: muter.savedVolume != nil)
            let now = ProcessInfo.processInfo.systemUptime
            let next = schedule.next(after: playback, now: now)
            let wasGuarding = muter.isGuardingTransition
            try muter.update(playback, enabled: enabled, guardTransition: next.guardTransition, now: now,
                            save: saveVolume, mute: spotify.mute(expectedVolume:endingTrack:), restore: spotify.restore)
            if wasGuarding, playback.isAd, muter.savedVolume != nil, playback.volume == 0 {
                log.info("The ad was detected with Spotify already muted for the track transition")
            }
            if !enabled {
                spotify.disconnect()
                show(.off)
                return
            }
            if muter.savedVolume != nil && !muter.isGuardingTransition { show(.muted) }
            else if playback.isAd && muter.manuallyUnmuted { show(.manual) }
            else { show(.ready) }
            if playback.isAd { quickProbeUntil = 0 }
            let delay = muter.isGuardingTransition ? 0.06 : next.delay
            queueProbe(after: now < quickProbeUntil ? min(delay, 0.075) : delay)
        } catch SpotifyError.automationDenied {
            show(.denied)
            queueProbe(after: 20)
        } catch {
            show(.unavailable)
            queueProbe(after: muter.isGuardingTransition ? 0.15 : 2)
        }
    }

    private func saveVolume(_ volume: Int?) {
        if let volume { defaults.set(volume, forKey: "savedVolume") }
        else { defaults.removeObject(forKey: "savedVolume") }
        // Persist before changing Spotify's volume so a restart can recover it.
        defaults.synchronize()
    }

    private func show(_ newStatus: Status) {
        guard status != newStatus else { return }
        status = newStatus
        log.info("Spotify monitor: \(newStatus.rawValue, privacy: .public)")
        updateMenu()
    }

    private func updateMenu() {
        statusItem.title = status.rawValue
        statusItem.isHidden = status == .ready
        statusSeparator.isHidden = status == .ready
        toggleItem.state = enabled ? .on : .off
        settingsItem.isHidden = status != .denied
        if let button = item?.button {
            let mark = status == .muted ? mutedMark : normalMark
            if button.image !== mark { button.image = mark }
            button.toolTip = status == .ready ? "Pauza" : "Pauza — \(status.rawValue)"
        }
    }

    private func makeMenuBarMark(muted: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 19, height: 17), flipped: false) { _ in
            NSColor.black.set()
            let frame = NSBezierPath(roundedRect: NSRect(x: 1, y: 2, width: 17, height: 13), xRadius: 4, yRadius: 4)
            frame.lineWidth = 1.4
            if muted {
                frame.fill()
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.cgContext.setBlendMode(.clear)
            } else {
                frame.stroke()
            }
            for x in [6.25, 10.75] {
                NSBezierPath(roundedRect: NSRect(x: x, y: 5, width: 2, height: 7), xRadius: 0.8, yRadius: 0.8).fill()
            }
            if muted { NSGraphicsContext.restoreGraphicsState() }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = muted ? "Pauza, ad muted" : "Pauza"
        return image
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
