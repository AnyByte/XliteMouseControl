import Cocoa
import SwiftUI
import Combine

// MARK: - Settings window model

/// State of the settings window. All HID I/O goes through the app's serial queue and `withDongle`;
/// edits show at once, are written after a short pause (sliders, steppers) and the verified
/// read-back replaces the local value.
final class SettingsModel: ObservableObject {
    @Published var battery: Battery?
    @Published var connection = ""
    @Published var active: UInt8 = 0
    @Published var selected: UInt8 = 1
    @Published var profiles: [UInt8: Settings] = [:]   // per-profile fields and buttons valid
    @Published var globals = Settings()               // global registers (from the latest read)
    @Published var error: String?
    @Published var loading = false
    @Published var mouseName: String?
    @Published var link: Link?                        // the connection of the latest read (display and choices only)
    @Published var allowUntested = allowUntestedMice() { didSet { UserDefaults.standard.set(allowUntested, forKey: "allowUntestedMice") } }
    @Published var hasSnapshot = false                // a baseline of this mouse is on disk
    @Published var restoring = false                  // a restore is running: the controls and the restore button are off
    @Published var notice: String? {                  // result of a restore, or the "different mouse" notice
        didSet { if !settingMouseNotice { noticeIsMouseChange = false } }
    }
    private var noticeIsMouseChange = false           // `notice` is the "different mouse" text (kept as a flag: the text changes with the language)
    private var settingMouseNotice = false
    @Published var overflow: CGFloat = 0              // how much taller than the window the content is (the window grows by it)
    @Published var pendingKey: Set<UInt8> = []        // "keyboard shortcut" picked, not recorded yet
    @Published var recording: UInt8?
    @Published var pendingRun: [UInt8: UInt16] = [:]   // "run N times" picked for a button, count not confirmed yet
    @Published var runCount: [UInt8: Int] = [:]
    @Published var macros: [Macro] = [] {   // a copy deleted since frees its id for a macro with another name
        didSet { macroCopies = macroCopies.filter { id in macros.contains { $0.id == id } } }
    }
    @Published var macrosLoaded = false
    @Published var macrosLoading = false
    @Published var macroBusy = false                  // a macro save or delete is running
    @Published var macroError: String?
    @Published var macroNotice: String?               // a save that worked with a remark (old copy left)
    @Published var macroCopies: Set<UInt16> = []      // ids a failed save may have left under the typed name
    @Published var colorByCharge = colorByChargeOn(mousePID: 0x3401)   // of the connected mouse: set when its link is read

    let queue: DispatchQueue
    var onChanged: () -> Void = {}
    var onColorByCharge: (Bool, Int) -> Void = { _, _ in }   // on, mouse PID
    private var inFlight = 0
    private var pending: [String: (profile: UInt8, change: Change, mouse: Int?)] = [:]   // mouse: the one on screen when the edit was made
    private var timers: [String: Timer] = [:]
    private var failed: Set<UInt8> = []                // profiles whose write failed: re-read once no edit is waiting
    private var stale: Set<UInt8> = []                 // profiles whose read landed behind an edit: re-read the same way
    private var pollTimer: Timer?
    private var polling = false
    private var monitor: Any?
    private var loaded = false
    
    init(queue: DispatchQueue) { self.queue = queue }

    var current: Settings? { profiles[selected] }
    /// Whether this window's controls are live: a tested mouse, or an untested one with the opt-in on. Display only:
    /// `Dongle.transact` checks every write against the connection that answers.
    var canWrite: Bool { !restoring && !viewOnly }
    /// The mouse is read-only for this window (untested without the opt-in, or unknown): what the banner explains.
    var viewOnly: Bool { !(link?.canWrite(allowUntested: allowUntested) ?? false) }
    /// Macro writes stay off for every untested mouse, opt-in or not.
    var macrosWritable: Bool { !restoring && link?.trusted == true }
    /// "A different mouse is connected" goes with the next successful write and with the window opening, not with the
    /// reload that follows the refusal (several refused edits each reload).
    func clearMouseNotice() {
        if noticeIsMouseChange { notice = nil }
    }
    func refreshSnapshotFlag() {
        guard let l = link, l.model?.tested == false else { hasSnapshot = false; return }
        hasSnapshot = baselineSnapshot(mousePID: l.mousePID) != nil
    }
    /// "Restore saved settings": the baseline of this mouse, written back (only what differs) and read again.
    /// `done`: the items that still differ (empty = restored), or the error. Edits still waiting for their pause go first
    /// (as a macro save does), the window counts as writing while it runs, and a second click is ignored.
    func restore(done: @escaping ([String]?, HIDError?) -> Void) {
        guard !restoring else { return }
        endTextEditing()   // a value typed without Return is an edit too: it must not land after the restore
        flushPending()
        restoring = true
        inFlight += 1
        let expected = link?.mousePID
        queue.async(group: hidJobs) {
            let r = retrying(3) { withDongle(once: true, expect: expected) { d, _ in restoreBaseline(d, onlyProfile: nil) } }
            DispatchQueue.main.async {
                self.inFlight -= 1
                self.restoring = false
                switch r {
                case .success(let left?): done(left, nil)
                case .success(nil): done([L("no saved settings")], nil)
                case .failure(let e): done(nil, e)
                }
                self.refreshSnapshotFlag()
                self.onChanged()   // the menu's cached settings are stale
                self.reload(keepSelected: true)
            }
        }
    }
    // The connection's limits, for choices only (the write itself is checked against the live connection in `apply`).
    var dpiMax: Int { link?.dpiMax ?? 32000 }
    var dpiStep: Int { link?.dpiStep ?? 10 }
    /// Lift-off choices of this mouse, plus the value on the mouse when it is not one of them (0 shows as "?").
    func liftOffOptions(current: UInt8) -> [UInt8] {
        let c = liftOffChoices(link?.liftOff ?? .tenths)
        return c.contains(current) ? c : c + [current]
    }
    /// A macro's name in menus: two macros of one name (a copy a failed save left) get their number, as the list
    /// and the messages name them.
    func macroLabel(_ mac: Macro) -> String {
        macros.contains { $0.id != mac.id && $0.name == mac.name } ? mac.name + L(" #%@", mac.id) : mac.name
    }
    /// The macros whose names a save must not take: a copy a failed save left (.macroCopyLeft) carries the name
    /// still in the editor, and saving again must stay possible without closing the editor (that drops its steps).
    /// The edited macro stays in, a leftover copy too: its own name is what macroNameOthers exempts.
    func nameCheckMacros(editing: UInt16?) -> [Macro] { macros.filter { !macroCopies.contains($0.id) || $0.id == editing } }
    var loadedOK: Bool { loaded && profiles[selected] != nil }

    // MARK: Loading

    /// The connection of the latest battery read (the menu's): another mouse or cable/dongle than the window's data
    /// came from means every cached value, the choices, the restore state and the edits still waiting are the old
    /// mouse's. They go; an open window reads the new mouse (a closed one does when it opens).
    func linkRead(_ l: Link) {
        let old = link
        let changed = connectionChanged(from: old, to: l)
        link = l
        guard changed else { return }
        if pendingFate(from: old, to: l).flush { flushPending() }   // the same mouse on another connection keeps its edits
        forgetMouse()
        colorByCharge = colorByChargeOn(mousePID: l.mousePID)
        refreshSnapshotFlag()
        if pollTimer != nil { reload() }
    }

    /// Full reload: the active profile and the globals first, other profiles when selected.
    /// `keepSelected` (Retry): read the profile on screen instead of switching to the active one (once a first
    /// load worked; before that `selected` is only the default).
    func reload(keepSelected: Bool = false) {
        let want = keepSelected && loaded ? selected : nil
        flushPending()   // edits still in their pause go first: the load queued below reads what they wrote
        profiles = [:]
        failed = []
        stale = []
        loaded = false
        pendingKey = []
        pendingRun = [:]
        runCount = [:]
        stopRecording()
        macrosLoaded = false   // the list from the last time the window was open may be stale (Fusion, the CLI)
        macroError = nil
        load(profile: want)
        loadMacros()
    }

    private func load(profile want: UInt8?) {
        loading = true
        let picked = selected   // a chip clicked while this load runs must win over the active profile
        queue.async(group: hidJobs) {
            let r = retrying(3) { withDongle { d, name -> Result<(String, UInt8, Settings, Link), HIDError> in
                let a: UInt8
                switch readActiveProfile(d) { case .success(let v): a = v; case .failure(let e): return .failure(e.readError) }
                return readSettings(d, profile: want ?? a, buttons: true).map { (name, a, $0, d.link) }.mapError { $0.readError }
            } }
            DispatchQueue.main.async {
                self.loading = false
                switch r {
                case .success(let (name, a, s, link)):
                    self.error = nil
                    self.mouseName = name
                    if connectionChanged(from: self.link, to: link) {   // another mouse: nothing cached or waiting is its
                        if pendingFate(from: self.link, to: link).flush { self.flushPending() }
                        self.forgetMouse()
                        if self.inFlight > 0 { self.stale.insert(s.profile) }   // the flushed edits are behind this read
                        self.loadMacros()
                    }
                    self.link = link
                    self.colorByCharge = colorByChargeOn(mousePID: link.mousePID)
                    self.refreshSnapshotFlag()
                    self.active = a
                    if self.profiles[s.profile] != nil && (self.inFlight > 0 || !self.pending.isEmpty) {
                        // An edit is waiting or being written: this read predates it and would show (and let the next
                        // edit write) the old value. Read again once the writes are done.
                        self.stale.insert(s.profile)
                    } else {
                        self.profiles[s.profile] = s
                        self.globals = s
                    }
                    if want == nil && self.selected == picked { self.selected = a }
                    self.loaded = true
                case .failure(let e):
                    self.error = e.text
                    // Read it again once the writes waiting now are done (their success clears the banner, and an
                    // unread profile would leave the window empty without Retry).
                    if let p = want { self.stale.insert(p) }
                }
            }
        }
    }

    /// A change made outside the window (the menu bar): re-read the selected profile and the globals and drop
    /// the other cached profiles, so a later window edit cannot write the old values back.
    func outsideChange() {
        // Window closed and no edit of it still on its way: reopening reloads everything, a read now only delays the menu.
        guard loaded, pollTimer != nil || inFlight > 0 || !pending.isEmpty else { return }
        profiles = profiles.filter { $0.key == selected }
        load(profile: selected)
    }

    func select(_ n: UInt8) {
        guard n != selected else { return }
        endTextEditing()   // a DPI typed without Return goes to the profile it was typed for
        selected = n
        pendingKey = []
        pendingRun = [:]
        runCount = [:]   // keyed by button only: another profile's count must not show or be written here
        stopRecording()
        if profiles[n] == nil { load(profile: n) }
    }

    // MARK: Writing

    /// Writes `change` to `profile` after `delay` (later edits of the same key replace it).
    func commit(_ key: String, profile: UInt8, delay: TimeInterval = 0, _ change: Change) {
        timers[key]?.invalidate()
        let mouse = link?.mousePID
        guard delay > 0 else { pending[key] = nil; submit(profile, change, mouse: mouse); return }
        pending[key] = (profile, change, mouse)
        timers[key] = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, let p = self.pending.removeValue(forKey: key) else { return }
            self.submit(p.profile, p.change, mouse: p.mouse)
        }
    }

    /// Quit (timers do not fire while quitting), a macro save or delete (its button scan must see every binding
    /// picked so far) and a reload (its reads must not overtake them): hand every edit still waiting for its pause
    /// to the HID queue now.
    func flushPending() {
        for t in timers.values { t.invalidate() }
        timers = [:]
        let waiting = pending
        pending = [:]
        for p in waiting.values { submit(p.profile, p.change, mouse: p.mouse) }
    }

    /// The mouse of each edit still waiting for its pause (what `submit` will expect).
    var pendingMice: [Int?] { pending.values.map { $0.mouse } }

    /// Edits still waiting belong to the mouse they were made for: when it is gone they are dropped, not sent.
    private func dropPending() {
        for t in timers.values { t.invalidate() }
        timers = [:]
        pending = [:]
    }

    /// The "different mouse" notice, remembered as a flag (see `clearMouseNotice`).
    func showMouseChangedNotice() {
        settingMouseNotice = true
        notice = HIDError.mouseChanged.text
        settingMouseNotice = false
        noticeIsMouseChange = true
    }

    /// The language changed: the "different mouse" notice shows in the new one.
    func relocalizeNotice() {
        if noticeIsMouseChange { showMouseChangedNotice() }
    }

    /// The result line of "Restore saved settings": `failed` the items that still differ (empty: restored), or the
    /// error. A refusal for another mouse is the "different mouse" notice (a flag: it follows the language and goes with
    /// the next write or the window opening), not a plain text.
    func showRestoreResult(failed: [String]?, error: HIDError?) {
        if case .mouseChanged? = error { showMouseChangedNotice() }
        else if let error { notice = error.text }
        else if let f = failed, !f.isEmpty { notice = L("Still differs: ") + f.joined(separator: ", ") }
        else { notice = L("Settings restored") }
    }

    /// A write of this window was refused because another mouse answers: say so, forget the old mouse's data, read the new one.
    private func mouseChangedRefusal() {
        showMouseChangedNotice()
        forgetMouse()
        reload()
    }

    /// Another mouse or connection than the window's data came from: nothing cached or half-entered is the new one's.
    private func forgetMouse() {
        dropPending()
        profiles = [:]
        failed = []
        stale = []
        pendingKey = []
        pendingRun = [:]
        runCount = [:]
        stopRecording()
        macrosLoaded = false
        macroError = nil
    }

    private func submit(_ profile: UInt8, _ change: Change, mouse expected: Int?) {
        let isActive = profile == active
        inFlight += 1
        queue.async(group: hidJobs) {
            var c = change   // resolved on the first read, kept for the retries
            var pid = 0
            // Another mouse answers than the one the edit was made for (swapped since): not written (`.mouseChanged`).
            let r = retrying(3) { withDongle(expect: expected) { d, _ in pid = d.link.mousePID; return apply(&c, d, profile: profile) } }
            if case .success = r { rememberBrightness(change, profile: profile, global: isActive, mousePID: pid) }
            DispatchQueue.main.async {
                self.inFlight -= 1
                switch r {
                case .success(let s):
                    self.clearMouseNotice()
                    if self.failed.isEmpty { self.error = nil }   // keep an earlier failure on screen until it is re-read
                    if change.isActiveProfile {
                        self.active = s.profile
                        // Its own load may have failed (chip picked while the mouse slept): no Make active, no
                        // banner and an empty window otherwise. Read it once the writes are done.
                        if self.profiles[s.profile] == nil { self.stale.insert(s.profile) }
                    } else if self.inFlight == 0 && self.pending.isEmpty {
                        self.profiles[profile] = s   // newer edits still waiting would be overwritten
                        self.globals = s
                    } else {
                        // The write may have changed more than its field (an LED effect turned on from brightness 0
                        // also sets the brightness): read the profile once the writes are done.
                        self.stale.insert(profile)
                    }
                case .failure(.mouseChanged):
                    self.mouseChangedRefusal()
                case .failure(let e):
                    self.error = e.text
                    self.failed.insert(profile)
                }
                // A failed write may have landed partly (e.g. only its read-back failed): the menu re-reads either way.
                self.refreshSnapshotFlag()   // the first write to an untested mouse saved one
                self.onChanged()
                // The window shows values written optimistically: re-read every profile whose write failed, and
                // every one whose read landed while an edit was waiting.
                if self.inFlight == 0 && self.pending.isEmpty {
                    for p in self.failed { self.profiles[p] = nil; self.load(profile: p) }
                    for p in self.stale.subtracting(self.failed) { self.load(profile: p) }
                    self.failed = []
                    self.stale = []
                }
            }
        }
    }

    func makeActive() { commit("active", profile: selected, .activeProfile(selected)) }

    /// Binding to a field of the selected profile, written as `change(value)`.
    func profileValue<T>(_ kp: WritableKeyPath<Settings, T>, _ fallback: T, key: String, delay: TimeInterval = 0,
                         _ change: @escaping (T) -> Change) -> Binding<T> {
        Binding(get: { self.profiles[self.selected]?[keyPath: kp] ?? fallback },
                set: { v in
                    let p = self.selected
                    self.profiles[p]?[keyPath: kp] = v
                    self.commit("\(p).\(key)", profile: p, delay: delay, change(v))
                })
    }

    /// Binding to a global register.
    func globalValue<T>(_ kp: WritableKeyPath<Settings, T>, key: String, _ change: @escaping (T) -> Change) -> Binding<T> {
        Binding(get: { self.globals[keyPath: kp] },
                set: { v in
                    self.globals[keyPath: kp] = v
                    self.commit("global.\(key)", profile: self.selected, change(v))
                })
    }

    // MARK: DPI steps

    /// `active` nil: keep the step the mouse is on, `removed`: shifted past that step (see Change.dpiSteps).
    func setSteps(_ values: [Int], active want: Int?, removed: Int? = nil, delay: TimeInterval = 0) {
        guard var s = current, !values.isEmpty, values.count <= 6,
              case .dpiSteps(let a?, _, _, let ys?) = Change.dpiSteps(active: want, values: values, removed: removed).resolved(s) else { return }
        let t = dpiTable(a, values, ys)   // the window's copy; apply() resolves against the live table again
        s.dpi = t + [UInt8](repeating: 0, count: max(0, 32 - t.count))
        profiles[selected] = s
        commit("\(selected).dpi", profile: selected, delay: delay, .dpiSteps(active: want, values: values, removed: removed))
    }

    func addStep() {
        endTextEditing()
        guard let s = current, s.stageCount < 6 else { return }
        var v = s.steps
        v.append(min((v.last ?? 400) + 400, dpiMax))
        setSteps(v, active: nil)
    }

    /// `i` and `count` come from the rendered rows: a table re-read with another step count since then is left alone
    /// (the index would point at another step, or past the end).
    func removeStep(_ i: Int, of count: Int) {
        endTextEditing()   // the typed value lands in its own step before the rows shift
        guard let s = current, s.stageCount > 1, s.steps.count == count, s.steps.indices.contains(i) else { return }
        var v = s.steps
        v.remove(at: i)
        setSteps(v, active: nil, removed: i)   // the mouse's live step shifts, not the window's cached one
    }

    // MARK: Buttons

    func setButton(_ id: UInt8, _ b: ButtonBinding) {
        guard profiles[selected] != nil else { return }
        profiles[selected]?.buttons[id] = b
        pendingKey.remove(id)
        pendingRun[id] = nil
        runCount[id] = nil
        commit("\(selected).button\(id)", profile: selected, .button(id, b))
    }

    func chooseAction(_ id: UInt8, _ action: String) {
        stopRecording()
        if action == "key" {
            pendingRun[id] = nil
            pendingKey.insert(id)
        } else if action.hasPrefix("runN:"), let mid = UInt16(action.dropFirst(5)) {
            pendingRun[id] = mid
            pendingKey.remove(id)   // the picker shows a pending key first
            if profiles[selected]?.buttons[id]?.type != 4 { runCount[id] = runCount[id] ?? 1 }
        } else if action.hasPrefix("macro:") {
            let p = action.split(separator: ":").dropFirst().compactMap { Int($0) }   // type, id [, count]
            guard p.count >= 2, let type = UInt8(exactly: p[0]), let mid = UInt16(exactly: p[1]) else { return }
            pendingRun[id] = nil
            setButton(id, ButtonBinding(type: type, a1: UInt8(mid & 0xFF), a2: UInt8(mid >> 8), a3: type == 4 ? UInt8(clamping: p.count > 2 ? p[2] : 1) : 0))
        } else if let a = buttonActions.first(where: { $0.id == action }) {
            pendingRun[id] = nil
            setButton(id, a.binding)
        }
    }

    /// Takes the next key press (with modifiers) for button `id`; clicking again cancels.
    func toggleRecording(_ id: UInt8) {
        if recording == id { stopRecording(); return }
        stopRecording()
        recording = id
        // Only keys typed into this window outside a text field: the DPI step field and DPI > Custom…'s alert keep theirs
        // (the monitor sees every key of the app). A field being edited lets go, so the next key is the recorded one.
        let win = NSApp.keyWindow
        win?.makeFirstResponder(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, let rid = self.recording, e.window === win, !(win?.firstResponder is NSText) else { return e }
            self.stopRecording()
            if let hid = hidFromKeyCode[e.keyCode] {
                self.setButton(rid, ButtonBinding(type: 2, a1: hidModifiers(e.modifierFlags), a2: hid))
            } else {
                self.error = L("This key cannot be assigned")
            }
            return nil
        }
    }

    func stopRecording() {
        recording = nil
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
    }

    // MARK: Macros

    /// A list just read from the mouse: shown, and an error from an earlier failed read is gone.
    private func setMacroList(_ list: [Macro]) {
        macros = list
        macrosLoaded = true
        macroError = nil
    }

    /// Reads the mouse's macros (names, steps) for the sheet and the button picker.
    func loadMacros() {
        macrosLoading = true
        queue.async(group: hidJobs) {
            let r = retrying(3) { withDongle { d, _ in listMacros(d) } }
            DispatchQueue.main.async {
                self.macrosLoading = false
                switch r {
                case .success(let list): self.setMacroList(list)
                case .failure(let e): self.macroError = e.text
                }
            }
        }
    }

    /// Saves one macro (always under a new id, see saveMacro) and refreshes the list from the mouse.
    /// `done` runs on the main thread; whatever the outcome, the list is re-read.
    func saveMacro(_ macro: Macro, progress: @escaping (Double) -> Void, done: @escaping (Result<MacroSaved, HIDError>) -> Void) {
        flushPending()
        macroBusy = true
        macroNotice = nil
        let existing = nameCheckMacros(editing: macro.id)
        let expected = link?.mousePID
        queue.async(group: hidJobs) {
            var fresh: [Macro]?
            let r = withDongle(once: true, expect: expected) { d, _ -> Result<MacroSaved, HIDError> in
                let saved = saveMacroOnMouse(d, macro, existing: existing, progress: { p in DispatchQueue.main.async { progress(p) } })
                if case .success(let l) = listMacros(d) { fresh = l }
                return saved
            }
            DispatchQueue.main.async {
                self.macroBusy = false
                if case .failure(.mouseChanged) = r { self.mouseChangedRefusal(); done(r); return }
                // A stale list would show a macro that is gone, or miss the one just saved: re-read it whatever the outcome.
                if case .failure(.macroCopyLeft(let id)) = r { self.macroCopies.insert(id) }   // before the list, which prunes it
                // The id of a copy reported as left may have been handed out again to this (successful) save.
                if case .success(let s) = r { self.macroCopies.remove(s.macro.id) }
                if case .failure(.macroBothCopies) = r { self.macroNotice = HIDError.macroBothCopies.text }   // the editor closes
                if let fresh { self.setMacroList(fresh) } else { self.macrosLoaded = false; self.loadMacros() }
                if case .success(let s) = r, macro.id != 0 {
                    // The edit moved to a new id: a "run N times" still waiting for Assign follows it.
                    self.pendingRun = self.pendingRun.mapValues { $0 == macro.id ? s.macro.id : $0 }
                    if s.oldLeft {
                        self.macroNotice = L("Saved, but the old copy (#%@) could not be deleted: it is not bound to anything and can be deleted from the list.", macro.id)
                    }
                }
                if macro.id != 0 {   // an edit moved its buttons to the new id on any profile (or back, or half way)
                    self.profiles = [:]
                    self.load(profile: self.selected)
                }
                done(r)
            }
        }
    }

    /// Deletes a macro; buttons bound to it on every profile go back to their factory action first.
    func deleteMacro(id: UInt16, done: @escaping (Result<Void, HIDError>) -> Void) {
        flushPending()
        macroBusy = true
        macroNotice = nil
        let expected = link?.mousePID
        queue.async(group: hidJobs) {
            var fresh: [Macro]?
            let r = withDongle(once: true, expect: expected) { d, _ -> Result<Void, HIDError> in
                let res = deleteMacroOnMouse(d, id: id)
                if case .success(let l) = listMacros(d) { fresh = l }
                return res
            }
            DispatchQueue.main.async {
                self.macroBusy = false
                if case .failure(.mouseChanged) = r { self.mouseChangedRefusal(); done(r); return }
                if let fresh { self.setMacroList(fresh) } else { self.macrosLoaded = false; self.loadMacros() }
                self.pendingRun = self.pendingRun.filter { $0.value != id }   // "run N times" of a deleted macro
                self.profiles = [:]               // bindings may have been reset on any profile
                self.load(profile: self.selected)
                done(r)
            }
        }
    }

    // MARK: Live active-profile mark

    func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollActive() }
    }

    func stopPolling() { pollTimer?.invalidate(); pollTimer = nil }

    /// One cheap read of 02/06/01, skipped while a write or another poll is under way.
    private func pollActive() {
        guard inFlight == 0, pending.isEmpty, !polling, !loading, loaded else { return }
        polling = true
        queue.async(group: hidJobs) {
            let r = withDongle { d, _ in readActiveProfile(d) }
            DispatchQueue.main.async {
                self.polling = false
                if case .success(let n) = r, n != self.active, self.inFlight == 0 {
                    self.active = n
                    self.onChanged()   // the menu's cached settings follow the switch
                }
            }
        }
    }

    func setColorByCharge(_ on: Bool) {
        colorByCharge = on
        if let l = link { onColorByCharge(on, l.mousePID) }
    }
}

