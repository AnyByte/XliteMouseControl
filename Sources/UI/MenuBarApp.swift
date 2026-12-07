import Cocoa
import SwiftUI
import Combine
import IOKit.hid

// MARK: - Menu bar app

/// Every job on the HID queue (the menu's and the settings window's): quitting waits until it is empty.
let hidJobs = DispatchGroup()

/// Visibility decisions go to ~/Library/Logs/XliteMouseControl.log (one line each).
func logLine(_ msg: String) {
    let url = logFileURL()
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "\(f.string(from: Date())) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let queue = DispatchQueue(label: "xlite-mouse-control.hid")
    private var watcher: IOHIDManager?
    private var battery: Battery?
    private var settings: Settings?
    private var updatedAt: Date?
    private var pollTimer: Timer?
    private var busy = false
    private var failures = 0
    private var events: IOHIDManager?
    private var eventBuffer = [UInt8](repeating: 0, count: 64)
    private var signal: Int?
    private var signalAt = Date.distantPast
    private weak var signalItem: NSMenuItem?
    private weak var updatedItem: NSMenuItem?
    private var menuTimer: Timer?
    private var menuOpenAt: Date?
    private var signalWhileOpen = 0
    private var ledState: Settings?   // last known settings, kept for the wake-time brightness write
    private var paintedState: Settings?   // settings as of the last charge colour check with the LED on (its stage count)
    private var refreshAgain = false  // a full refresh was asked for while another HID job ran
    private var queuedChange: (change: Change, mouse: Int?)? // a menu pick made while a refresh ran (the last one wins)
    // A failed menu pick, shown at the top of the menu (no modal alert: one run from a main-queue block would keep
    // the queue from draining, and quit waits on it). Cleared by a successful pick, or by a successful refresh once
    // the menu has shown it (the refresh right after the failure must not hide it unseen).
    private var pickError: HIDError?
    private var pickErrorShown = false
    private var termSource: DispatchSourceSignal?
    private var settingsEpoch = 0     // bumped by invalidateSettings: a refresh started before must not restore the cache
    private var lastProbe = Date.distantPast
    private var visible = false { didSet { item.isVisible = visible } }
    private lazy var model = SettingsModel(queue: queue)
    private lazy var settingsWindow = SettingsWindowController(model: model)
    private lazy var aboutWindow = AboutWindowController(queue: queue)

    static let visibleInterval: TimeInterval = 60   // notices sleep within a minute
    static let fallbackInterval: TimeInterval = 300 // probe while hidden, in case no motion event arrives
    static let motionThrottle: TimeInterval = 15    // hidden: at most one probe per this, triggered by pointer motion

    /// Quit (menu, Cmd-Q, or a newer instance starting) first queues the window edits still waiting for their pause,
    /// then waits until the HID queue is idle (replyWhenIdle): a macro save cut halfway leaves a half-written copy or buttons
    /// split between two copies, and the error that says so is never shown. Every job ends on its own (each
    /// request has a deadline).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.flushPending()
        replyWhenIdle()
        return .terminateLater
    }

    /// Replies once the HID queue is idle. A job posts its completion to the main queue before it leaves `hidJobs`,
    /// so the completions run before this check; one that queued another job (a menu pick waiting for a refresh,
    /// the refresh after a window edit) keeps the group busy, and the wait goes on.
    private func replyWhenIdle() {
        hidJobs.notify(queue: .main) {
            if hidJobs.wait(timeout: .now()) == .timedOut { self.replyWhenIdle() } else { NSApp.reply(toApplicationShouldTerminate: true) }
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        // launchctl bootout (install.sh, logout) stops the agent with SIGTERM, which would kill the process with HID
        // jobs still queued: take the same path as Quit (applicationShouldTerminate drains them; launchd waits
        // ExitTimeOut, see install.sh, before SIGKILL).
        Darwin.signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler {
            logLine("SIGTERM: quitting after the queued HID jobs")
            // Not from inside this main-queue callout: terminate waits in a nested run loop for the reply that
            // applicationShouldTerminate sends through the main queue, which cannot drain while this block runs.
            RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
        }
        term.resume()
        termSource = term
        // One instance only: a copy started by hand (open, Finder) survives build.sh's launchd
        // restart, keeps old code and talks to the dongle too. The newest one wins.
        // A copy under an earlier name (a login item left from before the rename) counts as an older one too.
        if let id = Bundle.main.bundleIdentifier {
            var older: [pid_t] = []
            for other in ([id] + formerBundleIDs).flatMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0) })
            where other.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                logLine("terminating older instance pid \(other.processIdentifier)")
                other.terminate()
                older.append(other.processIdentifier)
            }
            // The older one finishes its queued HID jobs before it exits (applicationShouldTerminate); two processes
            // on the dongle's single reply register drop each other's answers. Every HID job runs on `queue`, so
            // the first job waits for them to exit.
            if !older.isEmpty {
                queue.async(group: hidJobs) {
                    let deadline = Date().addingTimeInterval(60)
                    while older.contains(where: { kill($0, 0) == 0 }) && Date() < deadline { usleep(100_000) }
                    let left = older.filter { kill($0, 0) == 0 }
                    logLine(left.isEmpty ? "older instance exited" : "older instance \(left) still running after 60 s")
                }
            }
        }
        UserDefaults.standard.register(defaults: ["colorByCharge": true])
        installMainMenu()
        // The settings window changed the mouse: the menu's cached settings are stale.
        model.onChanged = { [weak self] in
            guard let self else { return }
            self.invalidateSettings()
            self.refresh(quick: false)
        }
        model.onColorByCharge = { [weak self] on, pid in self?.setColorByCharge(on, mousePID: pid) }
        item.button?.image = NSImage(systemSymbolName: "computermouse.fill", accessibilityDescription: L("Мышь", "Mouse"))
        item.button?.imagePosition = .imageLeft
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        visible = false

        watchDongle()
        // Any pointer activity may be the Pulsar waking up. Mouse events need no
        // Accessibility permission (only key events do); the trackpad triggers this
        // too, hence the throttle.
        NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] _ in
            guard let self, !self.visible, Date().timeIntervalSince(self.lastProbe) > Self.motionThrottle else { return }
            self.lastProbe = Date()
            // The link comes back ~0.1 s after the first movement; give it a moment.
            logLine("pointer motion while hidden -> probe")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refresh(quick: true) }
        }
        refresh(quick: false)
        if CommandLine.arguments.contains("--settings-window") { openSettings() }
        if CommandLine.arguments.contains("--about-window") { openAbout() }   // test aid
    }

    /// An accessory app has no menu bar of its own; the window needs the standard editing and
    /// close shortcuts (⌘C/⌘V in the DPI fields, ⌘W).
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(), editItem = NSMenuItem(), windowItem = NSMenuItem()
        for i in [appItem, editItem, windowItem] { main.addItem(i) }
        let app = NSMenu()
        let about = NSMenuItem(title: L("О XliteMouseControl", "About XliteMouseControl"), action: #selector(openAbout), keyEquivalent: "")
        about.target = self
        app.addItem(about)
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: L("Выйти", "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = app
        let edit = NSMenu(title: L("Правка", "Edit"))
        edit.addItem(NSMenuItem(title: L("Вырезать", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: L("Скопировать", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: L("Вставить", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: L("Выбрать все", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        let win = NSMenu(title: L("Окно", "Window"))
        win.addItem(NSMenuItem(title: L("Закрыть", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowItem.submenu = win
        NSApp.mainMenu = main
    }

    @objc private func openAbout() { aboutWindow.show() }

    @objc private func openSettings() {
        syncWindow()
        settingsWindow.show()
    }

    /// Header data of the settings window: battery and connection.
    private func syncWindow() {
        model.battery = battery
        if let l = battery?.link { model.linkRead(l) }
        model.connection = battery?.wired == true ? L("USB-кабель", "USB cable")
            : (signal.map { Date().timeIntervalSince(signalAt) < 5 ? "\(L("Сигнал", "Signal")) \($0) %" : "" } ?? "")
    }

    /// Plug/unplug notifications for the vendor interface of the dongle and of the wired
    /// mouse (no Input Monitoring needed, unlike their pointer interface).
    private func watchDongle() {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(m, pulsarMatching([kIOHIDPrimaryUsagePageKey: 0xFFFF]))
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(m, { ctx, _, _, _ in
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { me.refresh(quick: false) }
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(m, { ctx, _, _, dev in
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            let wired = cablePIDs.contains(productID(dev))
            logLine(wired ? "USB cable unplugged" : "dongle removed")
            // Only the path in use (the dongle pulled while the mouse is on the cable leaves it shown).
            if me.battery.map({ $0.wired == wired }) ?? true { me.hide() }
            // The other path may still reach the mouse (cable out, dongle in: it goes back to radio).
            me.failures = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { me.refresh(quick: false) }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        watcher = m
        listenEvents()
    }

    /// The dongle pushes report ID 5 on interface 1 (System Control collection, usage
    /// 01/80, which opens without Input Monitoring): `05 0d <signal %>` every second,
    /// `05 08 <01 up | 02 down>` when the mouse link comes and goes (sleep included),
    /// `05 07 <charging> <percent>` when the mouse volunteers its battery
    /// (xlite_v4_wireless.py parse_hidraw_event). The wired mouse has the same collection.
    private func listenEvents() {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(m, pulsarMatching([kIOHIDPrimaryUsagePageKey: 0x01, kIOHIDPrimaryUsageKey: 0x80]))
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputReportCallback(m, { ctx, _, _, _, reportID, report, length in
            guard reportID == 5, length >= 3 else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            let r = Array(UnsafeBufferPointer(start: report, count: length))
            me.handleEvent(r)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)  // common: also fires while the menu is open (event tracking mode)
        events = m
        openEvents()
    }

    /// Reading this interface needs Input Monitoring (kIOReturnNotPermitted otherwise):
    /// ask once, then keep retrying until it is granted in System Settings.
    private func openEvents() {
        guard let m = events else { return }
        let rc = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        if rc == kIOReturnSuccess { logLine("event interface open"); return }
        logLine(String(format: "event interface open failed 0x%08x, access %d, requesting Input Monitoring", rc, IOHIDCheckAccess(kIOHIDRequestTypeListenEvent).rawValue))
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.openEvents() }
    }

    private func handleEvent(_ r: [UInt8]) {
        // The buffer may or may not start with the report ID; normalise to [kind, value...].
        let b = r.first == 5 ? Array(r.dropFirst()) : r
        guard b.count >= 2 else { return }
        switch b[0] {
        case 0x0D:
            signal = Int(b[1])
            signalAt = Date()
            signalItem?.title = signalText()
            syncWindow()
            if menuOpenAt != nil { signalWhileOpen += 1 }
        case 0x08:
            if b[1] == 0x02 {
                // On the cable the radio link is down by design; the mouse is still there.
                if visible && battery?.wired == true { return }
                if visible { logLine("link down (mouse asleep or out of range)") }
                failures = 0
                hide()
            } else if b[1] == 0x01 {
                logLine("link up")
                // The mouse wakes with LED brightness 128: put ours back first, before the
                // full re-read, so the bright flash is as short as the radio allows.
                if let link = battery?.link, link.canWrite(allowUntested: allowUntestedMice()),
                   let s = settings ?? ledState, s.ledEffect != 0, wantedBrightness(s.profile, mousePID: link.mousePID) != nil {
                    ledState = s
                    queue.async(group: hidJobs) {
                        let t0 = Date()
                        let r = retrying(3) { withDongle { d, _ -> Result<[UInt8], HIDError> in
                            // The profile may have been switched with the DPI button since we last looked.
                            let p = (try? readActiveProfile(d).get()) ?? s.profile
                            guard d.link.canWrite(allowUntested: allowUntestedMice()), let wb = wantedBrightness(p, mousePID: d.link.mousePID) else { return .failure(.badValue) }
                            return d.write(0x03, 0x03, 0x03, profile: p, [0x01, UInt8(wb)])
                        } }
                        if case .success = r { logLine(String(format: "led brightness set on wake in %.2f s", Date().timeIntervalSince(t0))) }
                    }
                }
                invalidateSettings()   // re-read everything (brightness resets during sleep)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.refresh(quick: false) }
            }
        case 0x07 where b.count >= 3:
            if var bat = battery, bat.percent != nil {
                bat.charging = b[1] != 0
                bat.percent = min(Int(b[2]), 100)
                battery = bat
                render()
            }
        default:
            break
        }
    }

    /// "Updated 12 seconds ago" / "Обновлено 12 секунд назад", in the app's language.
    private func updatedText() -> String {
        guard let at = updatedAt else { return "" }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: lang.rawValue)
        f.unitsStyle = .full
        f.dateTimeStyle = .named
        // Whole seconds, never in the future (the formatter would say "in 0 seconds").
        let ago = min(0, at.timeIntervalSinceNow.rounded(.towardZero))
        if ago > -1 { return L("Обновлено только что", "Updated just now") }
        return L("Обновлено", "Updated") + " " + f.localizedString(fromTimeInterval: ago)
    }

    private func signalText() -> String {
        if battery?.wired == true { return L("Подключение: USB-кабель", "Connection: USB cable") }
        guard let s = signal, Date().timeIntervalSince(signalAt) < 5 else { return L("Связь: нет данных", "Signal: no data") }
        return L("Связь", "Signal") + ": \(s) %"
    }

    private func hide() {
        visible = false
        // The window header must not keep the last percent, "USB cable" or signal for a mouse that is gone or asleep.
        battery = nil
        signal = nil
        pickError = nil   // the icon is gone; after the wake the menu starts afresh
        syncWindow()
        schedule(Self.fallbackInterval)
    }

    private func refresh(quick: Bool) {
        // A dropped full refresh would leave a window edit unread or the white repaint undone: run it after.
        guard !busy else { if !quick { refreshAgain = true }; return }
        busy = true
        lastProbe = Date()
        // Re-read after a wake too: the mouse forgets LED brightness while asleep.
        let wantSettings = settings == nil || !visible
        let cached = settings
        let painted = paintedState   // stages added since, or another profile's, may be unpainted (only stage 1's colour is read)
        let epoch = settingsEpoch
        queue.async(group: hidJobs) {
            var paintFailed = false   // the charge colour did not take: keep the last painted state, so it is tried again
            var paintChecked = false  // the charge colour branch ran (LED on): only then does `s` say what is painted
            var brightnessRestored = false   // the settings window may show the brightness this replaced
            // Visible: full retries before deciding it fell asleep. Hidden: one cheap try.
            let result = retrying(quick ? 2 : 4) {
                withDongle { d, name -> Result<(Battery, Settings?), HIDError> in
                    readBattery(d, name).map { b in
                        var s: Settings? = nil
                        // The DPI button may have switched profiles: re-read when the active one changed.
                        var reread = wantSettings
                        // The settings the LED writes below fall back to: not the cache of a profile no longer active.
                        var known = cached
                        if !reread, let c = cached, case .success(let n) = readActiveProfile(d), n != c.profile {
                            logLine("active profile \(c.profile) -> \(n)")
                            reread = true
                            known = nil
                        }
                        if reread, case .success(let v) = readSettings(d) { s = v }
                        // A mouse we may not write to (untested, no opt-in, unknown) keeps its LED as it is.
                        let writable = d.link.canWrite(allowUntested: allowUntestedMice())
                        // LED preferences are per mouse (see ledPrefKey): an untested one has none until the user sets them.
                        let pid = d.link.mousePID
                        let colorByCharge = colorByChargeOn(mousePID: pid)
                        let paintWhite = colorByCharge ? [] : chargePainted(mousePID: pid).sorted()   // off: every profile still in a charge colour
                        // LED brightness is not kept across sleep (comes back as 128): restore ours.
                        if writable, var cur = s ?? known, let wb = wantedBrightness(cur.profile, mousePID: pid), cur.ledEffect != 0, Int(cur.ledBrightness) != wb,
                           case .success = d.write(0x03, 0x03, 0x03, profile: cur.profile, [0x01, UInt8(wb)]) {
                            logLine("led brightness restored \(cur.ledBrightness) -> \(wb)")
                            brightnessRestored = true
                            cur.ledBrightness = UInt8(wb)
                            s = cur
                        }
                        for p in paintWhite where writable {
                            let live = s ?? known
                            // Another profile's step count is read here: its stages are what gets painted.
                            guard let cur = live?.profile == p ? live : try? readSettings(d, profile: p).get(),
                                  case .success = writeStageColor(d, cur, [255, 255, 255]) else { continue }
                            logLine("led colour back to white on profile \(p)")
                            setChargePainted(p, false, mousePID: pid)
                            if live?.profile == p { var c = cur; c.stageColor = [255, 255, 255]; s = c }
                        }
                        // Battery as LED colour, written only when the colour bucket changes.
                        if writable, colorByCharge, let pct = b.percent, var cur = s ?? known, cur.ledEffect != 0 {
                            // In the charge colour now or after this write (a half-done one too): white again when turned off.
                            if !chargePainted(mousePID: pid).contains(cur.profile) { setChargePainted(cur.profile, true, mousePID: pid) }
                            let c = batteryColor(pct)
                            // Another profile than the last painted one may have gained steps while inactive. Nothing painted
                            // yet since launch: steps may have been added while the app was not running, so read every
                            // stage's colour (reads only; a write per launch would be wasted when they all match).
                            func newStages() -> Bool {
                                if let painted { return painted.profile != cur.profile || painted.stageCount < cur.stageCount }
                                return cur.stageCount > 1 && (2...cur.stageCount).contains { st in
                                    (try? readStageColor(d, profile: cur.profile, stage: UInt8(st)).get()) != c
                                }
                            }
                            paintFailed = false
                            paintChecked = true
                            if c != cur.stageColor || newStages() {
                                if case .success = writeStageColor(d, cur, c) {
                                    logLine("led colour \(c) for \(pct)%")
                                    cur.stageColor = c
                                    s = cur
                                } else {
                                    paintFailed = true
                                }
                            }
                        }
                        return (b, s)
                    }
                }
            }
            DispatchQueue.main.async {
                self.busy = false
                defer {
                    // A queued pick first; its run ends with a full refresh, which stands in for a queued one.
                    if let q = self.queuedChange { self.queuedChange = nil; self.refreshAgain = false; self.run(q.change, mouse: q.mouse) }
                    else if self.refreshAgain { self.refreshAgain = false; self.refresh(quick: false) }
                }
                switch result {
                case .success(let (b, s)):
                    self.failures = 0
                    if self.pickErrorShown { self.pickError = nil }
                    self.battery = b
                    // Invalidated meanwhile (a window edit): `s` may be built from the old cache; the refresh queued
                    // behind this one re-reads.
                    if let s { if self.settingsEpoch == epoch { self.settings = s }; if !paintFailed { self.ledState = s; if paintChecked { self.paintedState = s } } }
                    if brightnessRestored { self.model.outsideChange() }
                    self.updatedAt = Date()
                    self.render()
                    if !self.visible { logLine("shown: \(b.percent.map { "\($0)%" } ?? b.name) (\(quick ? "probe" : "poll"))") }
                    self.visible = true
                    self.schedule(Self.visibleInterval)
                case .failure(let e):
                    // Another program on the dongle (Fusion in Chrome) can steal a reply, so one
                    // failed poll is not proof of sleep: hide on the second in a row (~1 min later).
                    self.failures += 1
                    if self.visible && self.failures < 2 {
                        logLine("poll failed once: \(e.text)")
                        self.schedule(Self.visibleInterval)
                    } else {
                        if self.visible { logLine("hidden: \(e.text) (\(quick ? "probe" : "poll"))") }
                        self.hide()
                    }
                }
            }
        }
    }

    private func schedule(_ interval: TimeInterval) {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            self?.refresh(quick: !(self?.visible ?? false))
        }
    }

    private func render() {
        syncWindow()
        guard let b = battery, let button = item.button else { return }
        var attrs: [NSAttributedString.Key: Any] = [.font: NSFont.menuBarFont(ofSize: 0)]
        guard let pct = b.percent else { button.attributedTitle = NSAttributedString(string: ""); return }   // no battery: icon only
        if pct <= 15 && !b.charging { attrs[.foregroundColor] = NSColor.systemRed }
        button.attributedTitle = NSAttributedString(string: " \(pct)%" + (b.charging ? "⚡" : ""), attributes: attrs)
    }

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) {
        menuOpenAt = Date()
        // Keep "updated N seconds ago" current while the menu stays open.
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.updatedItem?.title = self.updatedText()
        }
        RunLoop.main.add(t, forMode: .common)   // common: menu tracking runs its own mode
        menuTimer = t
        signalWhileOpen = 0
    }

    func menuDidClose(_ menu: NSMenu) {
        guard let at = menuOpenAt else { return }
        menuOpenAt = nil
        menuTimer?.invalidate()
        menuTimer = nil
        // Diagnostics for "signal does not tick while the menu is open": log only the anomaly.
        if Date().timeIntervalSince(at) > 3 && signalWhileOpen == 0 {
            logLine(String(format: "menu open %.1f s, signal updates %d, item %@", Date().timeIntervalSince(at), signalWhileOpen, signalItem == nil ? "gone" : "alive"))
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let e = pickError {
            pickErrorShown = true
            let t = e.text
            let line = disabled(L("Не удалось применить настройку: ", "Could not apply the setting: ") + t.prefix(1).lowercased() + t.dropFirst())
            line.attributedTitle = NSAttributedString(string: line.title, attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 0)])
            menu.addItem(line)
            menu.addItem(disabled(L("Пошевели мышью и попробуй ещё раз", "Move the mouse and try again")))
            menu.addItem(.separator())
        }
        if let b = battery {
            menu.addItem(disabled(b.percent.map { "\(b.name) — \($0)%\(b.charging ? L(", заряжается", ", charging") : "")" } ?? b.name))
        }
        let sig = disabled(signalText())
        signalItem = sig   // updated live from the 1 s signal reports while the menu is open
        menu.addItem(sig)
        if updatedAt != nil {
            let u = disabled(updatedText())
            updatedItem = u
            menu.addItem(u)
        }
        menu.addItem(.separator())
        if busy {
            menu.addItem(disabled(L("Применяю…", "Applying…")))
        } else if let s = settings {
            // The connection of the latest battery read decides, not the cached settings.
            let writable = battery.map { $0.link.canWrite(allowUntested: allowUntestedMice()) } ?? false
            if !writable { menu.addItem(disabled(L("Только просмотр: мышь не проверена", "View-only: untested mouse"))) }
            addChoice(menu, L("Профиль", "Profile"), "\(s.profile)",
                      (1...max(1, s.profileCount)).map { ("\(L("Профиль", "Profile")) \($0)", UInt8($0) == s.profile, Change.activeProfile(UInt8($0))) }, writable: writable)
            addChoice(menu, "DPI", "\(s.activeDPI)" + (s.stageCount > 1 ? " (\(L("ступень", "stage")) \(s.activeStage))" : ""),
                      [400, 800, 1000, 1200, 1600, 2000, 2400, 3200, 6400].filter { $0 <= (battery?.link.dpiMax ?? 32000) }.map { ("\($0)", $0 == s.activeDPI, Change.dpi($0)) },
                      extra: NSMenuItem(title: L("Другое…", "Custom…"), action: #selector(customDPI), keyEquivalent: ""), writable: writable)
            let fxNames = [L("Выключена", "Off"), L("Горит", "Steady"), L("Дышит", "Breathing")]
            addChoice(menu, L("Подсветка", "LED"), fxNames[min(Int(s.ledEffect), 2)],
                      (0..<3).map { (fxNames[$0], UInt8($0) == s.ledEffect, Change.ledEffect(UInt8($0))) }, writable: writable)
            if s.ledEffect != 0 {
                let levels: [(String, UInt8)] = [(L("Минимум", "Minimum"), 1), ("1 %", 3), ("3 %", 8), ("5 %", 13), ("10 %", 26), ("25 %", 64), ("50 %", 128), ("100 %", 255)]
                let cur = levels.first { $0.1 == s.ledBrightness }?.0 ?? "\(Int(s.ledBrightness) * 100 / 255) %"
                addChoice(menu, L("Яркость", "Brightness"), cur, levels.map { ($0.0, $0.1 == s.ledBrightness, Change.ledBrightness($0.1)) }, writable: writable)
            }
        } else {
            menu.addItem(disabled(L("Настройки не прочитаны", "Settings not read")))
        }
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: L("Настройки…", "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let refreshItem = NSMenuItem(title: L("Обновить", "Refresh"), action: #selector(refreshAll), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)
        let langMenu = NSMenu()
        for (code, title) in [("system", L("Как в системе", "System")), ("en", "English"), ("ru", "Русский")] {
            let i = NSMenuItem(title: title, action: #selector(pickLanguage(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = code
            i.state = (UserDefaults.standard.string(forKey: "language") ?? "system") == code ? .on : .off
            langMenu.addItem(i)
        }
        let langItem = NSMenuItem(title: L("Язык", "Language"), action: nil, keyEquivalent: "")
        langItem.submenu = langMenu
        menu.addItem(langItem)
        let aboutItem = NSMenuItem(title: L("О XliteMouseControl", "About XliteMouseControl"), action: #selector(openAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)
        menu.addItem(NSMenuItem(title: L("Выйти", "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private final class ChangeBox: NSObject {
        let change: Change
        init(_ c: Change) { change = c }
    }

    private func addChoice(_ menu: NSMenu, _ title: String, _ current: String,
                           _ options: [(String, Bool, Change)], extra: NSMenuItem? = nil, writable: Bool = true) {
        if !writable { menu.addItem(disabled("\(title): \(current)")); return }   // view-only: shown, nothing to pick
        let parent = NSMenuItem(title: "\(title): \(current)", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (label, on, change) in options {
            let i = NSMenuItem(title: label, action: #selector(pick(_:)), keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            i.representedObject = ChangeBox(change)
            sub.addItem(i)
        }
        if let extra {
            sub.addItem(.separator())
            extra.target = self
            sub.addItem(extra)
        }
        parent.submenu = sub
        menu.addItem(parent)
    }

    @objc private func pick(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ChangeBox else { return }
        run(box.change, mouse: battery?.link.mousePID)
    }

    @objc private func customDPI() {
        let alert = NSAlert()
        alert.messageText = "DPI"
        let link = battery?.link
        let (maxDPI, step) = (link?.dpiMax ?? 32000, link?.dpiStep ?? 10)
        alert.informativeText = L("От \(dpiMin) до \(maxDPI), шаг \(step)", "\(dpiMin) to \(maxDPI), step \(step)")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.stringValue = settings.map { "\($0.activeDPI)" } ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: L("Применить", "Apply"))
        alert.addButton(withTitle: L("Отмена", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn,
              let v = Int(field.stringValue.trimmingCharacters(in: .whitespaces)), (dpiMin...maxDPI).contains(v) else { return }
        run(.dpi(clampDPI(v, max: maxDPI, step: step)), mouse: battery?.link.mousePID)
    }

    private func setColorByCharge(_ on: Bool, mousePID: Int) {
        setColorByChargePref(on, mousePID: mousePID)
        // The active profile too, even if not recorded: a build before chargePainted, or `--set led_charge=`, may have painted it.
        if !on, let p = (settings ?? ledState)?.profile { setChargePainted(p, true, mousePID: mousePID) }
        // Off: every charge-painted profile back to the stock white. On: the charge colour. Both in a refresh,
        // which runs after a busy one.
        refresh(quick: false)
    }

    @objc private func pickLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        UserDefaults.standard.set(code, forKey: "language")
        lang = resolveLang()
        item.button?.image?.accessibilityDescription = L("Мышь", "Mouse")
        settingsWindow.retitle()
        aboutWindow.relocalize()
        installMainMenu()
        model.objectWillChange.send()
        syncWindow()
        // The menu is rebuilt on every open (menuNeedsUpdate), so nothing else to redraw.
    }

    /// The cached settings are stale: the next refresh re-reads them, and one already running keeps its result out.
    private func invalidateSettings() {
        settings = nil
        settingsEpoch += 1
    }

    @objc private func refreshAll() {
        invalidateSettings()
        refresh(quick: false)
    }

    /// `mouse`: the mouse the menu showed when the pick was made; another mouse answering refuses the write.
    private func run(_ change: Change, mouse: Int?) {
        // A pick made while a refresh runs (the menu opened just before it started): applied after it, not dropped.
        guard !busy else { queuedChange = (change, mouse); return }
        busy = true
        // Window edits still waiting for their pause (their timers do not fire while the menu is open) were made
        // before this pick: queue them first, or a later timer would write an older DPI table over the pick.
        model.flushPending()
        queue.async(group: hidJobs) {
            var c = change
            var pid = 0
            let result = retrying(3) { withDongle(expect: mouse) { d, _ in pid = d.link.mousePID; return apply(&c, d) } }
            // Keyed by the profile apply() wrote (the mouse's active one), not the cached one, which the profile
            // button may have made stale.
            if case .success(let s) = result { rememberBrightness(change, profile: s.profile, global: true, mousePID: pid) }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let s):
                    self.pickError = nil
                    self.settings = s
                    self.model.outsideChange()
                    self.refresh(quick: false)   // e.g. LED just turned on: paint the charge colour
                case .failure(let e):
                    logLine("menu pick failed: \(e.text)")
                    self.pickError = e
                    self.pickErrorShown = false
                    self.invalidateSettings()   // re-read on the next refresh, the state is unknown
                    self.model.outsideChange()
                    self.refresh(quick: false)
                }
            }
        }
    }
}

