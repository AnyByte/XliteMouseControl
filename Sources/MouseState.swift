import Cocoa
import IOKit.hid

// MARK: - Mouse state

struct Battery {
    var link: Link
    var percent: Int?   // nil: the mouse has no battery (a wired-only model); its presence is the 01/84 answer
    var charging: Bool
    var name: String { link.name }
    var wired: Bool { link.wired }
}

func readBattery(_ d: Dongle, _ name: String) -> Result<Battery, HIDError> {
    if !d.link.hasBattery { return .success(Battery(link: d.link, percent: nil, charging: false)) }
    switch d.read(0x08, 0x01, 0x01) {
    case .failure(let e): return .failure(e)
    case .success(let r):
        var charging = false
        if case .success(let c) = d.read(0x08, 0x03, 0x01) { charging = c[6] != 0 }
        return .success(Battery(link: d.link, percent: min(Int(r[6]), 100), charging: charging))
    }
}

/// One button binding: type, argument 1, argument 2 (register 04/01/06, see `buttonActions`).
struct ButtonBinding: Equatable {
    var type: UInt8, a1: UInt8, a2: UInt8
    /// Third argument as read back (the repeat count of macro type 04); not part of the identity.
    var a3: UInt8 = 0
    static func == (l: ButtonBinding, r: ButtonBinding) -> Bool { l.type == r.type && l.a1 == r.a1 && l.a2 == r.a2 }
}
struct Settings {
    var profile: UInt8 = 1
    var dpi: [UInt8] = []        // [active stage, stage count, (index, x lo, x hi, y lo, y hi) × 6]
    var lodTenths: UInt8 = 0     // tenths of a mm (decoded for the mouse's kind); 0 = a reply we cannot read
    var lodRaw: [UInt8] = []     // the reply's bytes [7], [8] as they came (for diagnostics)
    var dongleLED: UInt8?        // 08/89 mode (1 connection status, 2 battery warning only); nil = not read
    var polling: UInt8 = 0       // 01 = 125 Hz … 08 = 1000 Hz
    var angleSnap = false
    var ripple = false
    var motionSync = false
    var debounce: UInt8 = 0      // ms
    var sleepSeconds = 0
    var lowPower: UInt8 = 0      // %
    var ledEffect: UInt8 = 0     // 0 off, 1 steady, 2 breathe (side LED, per profile)
    var ledBrightness: UInt8 = 0 // 0-255
    var ledSpeed: UInt8 = 0      // breathe speed 0-100
    var stageColor: [UInt8] = [255, 255, 255]  // LED colour of DPI stage 1 (RGB)
    var buttons: [UInt8: ButtonBinding] = [:]  // only filled by readSettings(buttons: true)
    var profileCount = 5         // profiles the mouse reports (register 02/02/10), 5 if the reply has another shape
    var activeOutOfRange = false // the mouse's active step was outside 1...stageCount; dpi[0] holds the clamped one

    var activeStage: Int { Int(dpi[0]) }
    var stageCount: Int { Int(dpi[1]) }
    var activeDPI: Int {
        let o = 2 + (activeStage - 1) * 5
        return Int(dpi[o + 1]) | Int(dpi[o + 2]) << 8
    }
}

/// The optional registers (`category << 8 | register`) a connection has: battery, charging, sleep and low power
/// only on a mouse with a battery, the dongle LED only behind the 5403. Every other register is read on every model.
func readRegisters(_ link: Link) -> Set<UInt16> {
    var regs = Set<UInt16>()
    if link.hasBattery { regs.formUnion([0x0881, 0x0883, 0x0885, 0x0888]) }
    if link.dongle == .k8LED { regs.insert(0x0889) }
    return regs
}

func readActiveProfile(_ d: Dongle) -> Result<UInt8, HIDError> {
    d.read(0x02, 0x06, 0x01).flatMap { p in
        let n = p[7] != 0 ? p[7] : p[6]
        return (1...6).contains(n) ? .success(n) : .failure(.badValue)
    }
}

/// Number of profiles the mouse reports: read cat 02, reg 0x82, sub 0x10; answer frame byte 6 = count, then
/// the IDs (this mouse: 06 01 02 03 04 05 06; Fusion's array2[7], its buffer starts with the report ID).
/// Fusion 1.0.5.4 only reads this list and never writes it, nor do we. A failed read is an error, not
/// a guess: a silent 5 would hide profile 6 and skip its buttons when a macro is deleted. A reply in
/// another shape counts as 5 profiles for the UI; `exact` (macro bindings, which must see every profile)
/// makes it an error instead.
func readProfileCount(_ d: Dongle, exact: Bool = false) -> Result<Int, HIDError> {
    d.read(0x02, 0x02, 0x10).flatMap { p in
        let n = Int(p[6])
        guard (1...6).contains(n), (1...n).allSatisfy({ i in p[6 + i] == UInt8(i) }) else { return exact ? .failure(.badValue) : .success(5) }
        return .success(n)
    }
}

/// All settings of one profile (`only`, default: the active one) plus the global registers;
/// the button bindings only on request (six more reads).
func readSettings(_ d: Dongle, profile only: UInt8? = nil, buttons: Bool = false) -> Result<Settings, HIDError> {
    var s = Settings()
    func r(_ cat: UInt8, _ reg: UInt8, _ sub: UInt8, _ profile: UInt8 = 0, _ payload: [UInt8] = []) throws -> [UInt8] {
        switch d.read(cat, reg, sub, profile: profile, payload: payload) {
        case .success(let v): return v
        case .failure(let e): throw e
        }
    }
    do {
        if let only { s.profile = only } else { s.profile = try readActiveProfile(d).get() }
        guard (1...6).contains(s.profile) else { return .failure(.badValue) }
        s.profileCount = try readProfileCount(d).get()
        s.dpi = Array(try r(0x05, 0x04, 0x15, s.profile)[7..<39])
        guard (1...6).contains(s.stageCount) else { return .failure(.badValue) }
        clampActiveStep(&s)
        let lod = try r(0x07, 0x02, 0x03, s.profile)
        s.lodTenths = decodeLOD(lod, d.link.liftOff) ?? 0
        s.lodRaw = [lod[7], lod[8]]
        s.polling = try r(0x01, 0x09, 0x02)[7]
        s.angleSnap = try r(0x07, 0x04, 0x02)[7] != 0
        s.ripple = try r(0x07, 0x03, 0x02)[7] != 0
        s.motionSync = try r(0x07, 0x05, 0x02)[7] != 0
        s.debounce = try r(0x04, 0x03, 0x03)[7]
        let optional = readRegisters(d.link)
        if optional.contains(0x0885) {
            let sl = try r(0x08, 0x05, 0x03)
            s.sleepSeconds = Int(sl[7]) | Int(sl[8]) << 8
        }
        if optional.contains(0x0888) { s.lowPower = try r(0x08, 0x08, 0x02)[7] }
        if optional.contains(0x0889) {
            // The dongle LED follows the mouse's active profile; a failed read is a gap, never an error.
            let led = only == nil ? s.profile : ((try? readActiveProfile(d).get()) ?? s.profile)
            if case .success(let v) = d.read(0x08, 0x09, 0x02, profile: led, timeout: 1) { s.dongleLED = v[7] }
        }
        // LED registers (x2a.py): brightness 03/03/03 [01] -> [8]; effect block 03/04/0f [01]
        // -> effect [8], breathe speed [11]; stage colour 05/05/05 [stage] -> RGB [8..10].
        s.ledBrightness = try r(0x03, 0x03, 0x03, s.profile, [0x01])[8]
        let fx = try r(0x03, 0x04, 0x0F, s.profile, [0x01])
        s.ledEffect = fx[8]
        s.ledSpeed = fx[11]
        s.stageColor = try readStageColor(d, profile: s.profile, stage: 1).get()
        if buttons {
            // Answer: echoed button ID [7], then type [8], a1 [9], a2 [10].
            for id in d.link.buttonIDs {
                let b = try d.readButton(id, profile: s.profile).get()
                guard b[7] == id else { return .failure(.badValue) }
                s.buttons[id] = ButtonBinding(type: b[8], a1: b[9], a2: b[10], a3: b[11])
            }
        }
        return .success(s)
    } catch let e as HIDError {
        return .failure(e)
    } catch {
        return .failure(.noAnswer)
    }
}

enum Change {
    case dpi(Int), polling(UInt8), lod(UInt8), angleSnap(Bool), ripple(Bool), motionSync(Bool)
    case debounce(UInt8), sleep(Int), lowPower(UInt8)
    case ledEffect(UInt8), ledBrightness(UInt8), stageColor([UInt8])
    case stageColors([[UInt8]])   // one colour per DPI stage (restoring a snapshot)
    case dongleLED(UInt8)         // 08/09: 1 connection status, 2 battery warning only (0 is never written)
    case activeProfile(UInt8)
    // The whole step table of a profile (1...6 values). `active` nil keeps the step the mouse is on now (read
    // just before the write, clamped to the new count): the DPI button may have moved it since the window read it.
    // `removed` (0-based, with `active` nil): that step was taken out, so a live step after it moves up by one.
    // `ys` (set when resolved): the Y DPI written with each step, see resolved(_:).
    case dpiSteps(active: Int?, values: [Int], removed: Int? = nil, ys: [Int]? = nil)
    case button(UInt8, ButtonBinding)
}

extension Change {
    /// Short name for restore reports ("lift-off"): in the UI language (the settings window), or `.en` (the CLI).
    func label(language: Lang? = nil) -> String {
        // Shadows the global L (the same calls, in `language`).
        func L(_ key: String, _ args: CVarArg...) -> String { localized(key, context: nil, args, language: language) }
        func L(_ key: String, context: String) -> String { localized(key, context: context, [], language: language) }
        switch self {
        case .dpi: return "DPI"
        case .polling: return L("polling")
        case .lod: return L("lift-off")
        case .angleSnap: return L("angle snap")
        case .ripple: return L("ripple")
        case .motionSync: return L("motion sync")
        case .debounce: return L("debounce")
        case .sleep: return L("sleep")
        case .lowPower: return L("low power")
        case .ledEffect: return L("LED effect")
        case .ledBrightness: return L("LED brightness")
        case .stageColor, .stageColors: return L("stage colours")
        case .dongleLED: return L("dongle LED")
        case .activeProfile: return L("active profile")
        case .dpiSteps: return L("DPI steps", context: "restore")
        case .button(let id, _): return L("button %@", String(format: "%02x", id))
        }
    }
    var isActiveProfile: Bool { if case .activeProfile = self { return true } else { return false } }

    /// A step table relative to the live step (`active` nil) made absolute against `s`, the profile as read before
    /// the write; other changes as they are. apply() does this on its first read only, so a retry after a write that
    /// landed does not shift the step a second time. The table holds X and Y per step (Fusion may store them apart):
    /// a step whose X stays (moved up past a removed one too) keeps its Y, an edited or new step gets Y = X.
    func resolved(_ s: Settings) -> Change {
        guard case .dpiSteps(let want, let values, let removed, nil) = self else { return self }
        let old = s.steps, oldY = s.stepsY
        let ys = values.enumerated().map { i, v -> Int in
            let j = removed.map { i >= $0 ? i + 1 : i } ?? i
            return j < old.count && old[j] == v ? oldY[j] : v
        }
        return .dpiSteps(active: want ?? keptStep(live: s.activeStage, count: values.count, removed: removed), values: values, ys: ys)
    }
}

/// The step the mouse stays on when its table gets `count` steps: the live one, moved up by one when a step
/// before it was removed (`removed`, 0-based), within 1...count.
func keptStep(live: Int, count: Int, removed: Int?) -> Int {
    let shifted = removed.map { live > $0 + 1 ? live - 1 : live } ?? live
    return min(max(shifted, 1), max(count, 1))
}

/// A table write that landed without the active-step write after it can leave the active step outside 1...count:
/// the step shown and used is the nearest valid one, and `activeOutOfRange` makes the next DPI write set it again.
func clampActiveStep(_ s: inout Settings) {
    let a = s.activeStage
    guard !(1...max(s.stageCount, 1)).contains(a) else { return }
    s.dpi[0] = UInt8(min(max(a, 1), s.stageCount))
    s.activeOutOfRange = true
}

/// Charge as LED colour: hue 0° (red) at <= 10 % to 120° (green) at >= 80 %, in 5 % steps
/// so the mouse is not rewritten for every 1 % drop.
func batteryColor(_ percent: Int) -> [UInt8] {
    let p = Double(percent / 5 * 5)
    let t = min(max((p - 10) / 70, 0), 1)
    // Red -> yellow -> green at full saturation and value.
    let r = t < 0.5 ? 1.0 : (1 - t) * 2
    let g = t < 0.5 ? t * 2 : 1.0
    return [UInt8(r * 255), UInt8(g * 255), 0]
}

/// Colour of one DPI stage (05/85/05 [stage] -> RGB [8..10]). The reads of one profile differ only in the
/// stage, so the echoed stage [7] picks ours over the previous stage's stale answer.
func readStageColor(_ d: Dongle, profile: UInt8, stage: UInt8) -> Result<[UInt8], HIDError> {
    d.read(0x05, 0x05, 0x05, profile: profile, payload: [stage], accept: { $0[7] == stage }).map { Array($0[8..<11]) }
}

func writeStageColor(_ d: Dongle, _ s: Settings, _ rgb: [UInt8]) -> Result<[UInt8], HIDError> {
    writeStageColors(d, s, [rgb])
}

/// `colors[i]` for stage i + 1 (the last one repeats for the stages beyond the list); returns stage 1's colour.
func writeStageColors(_ d: Dongle, _ s: Settings, _ colors: [[UInt8]]) -> Result<[UInt8], HIDError> {
    guard let first = colors.first else { return .failure(.badValue) }
    func colour(_ stage: UInt8) -> [UInt8] { colors[min(Int(stage) - 1, colors.count - 1)] }
    // The LED shows the active DPI stage's colour, so paint every stage. A write's answer is not matched to its
    // stage (a stale answer of the previous one can stand in for a dropped write), so every stage is read back
    // and the ones that did not take are painted once more.
    let stages = (1...max(s.stageCount, 1)).map { UInt8($0) }
    var todo = stages
    for _ in 0..<2 {
        for stage in todo {
            if case .failure(let e) = d.write(0x05, 0x05, 0x05, profile: s.profile, [stage] + colour(stage)) { return .failure(e) }
        }
        var wrong: [UInt8] = []
        for stage in stages {
            switch readStageColor(d, profile: s.profile, stage: stage) {
            case .failure(let e): return .failure(e)
            case .success(let c): if c != colour(stage) { wrong.append(stage) }
            }
        }
        if wrong.isEmpty { return .success(first) }
        todo = wrong
    }
    return .failure(.verifyFailed)
}

/// Writes one setting, reads all settings back and checks the value stuck. Per-profile
/// changes go to `profile` (the settings window edits any profile), default the active one;
/// with `profile` set the read-back includes the button bindings.
/// `change` comes back resolved (see Change.resolved): keep it across retries.
func apply(_ change: inout Change, _ d: Dongle, profile: UInt8? = nil) -> Result<Settings, HIDError> {
    var s: Settings
    switch readSettings(d, profile: profile) { case .success(let v): s = v; case .failure(let e): return .failure(e.readError) }
    // A slot past the count the mouse reports (--profile 6 on a 5-profile mouse) is not written; the window lists only these.
    if let p = profile, !(1...s.profileCount).contains(Int(p)) { return .failure(.badValue) }
    change = change.resolved(s)
    let w: Result<[UInt8], HIDError>
    var stepsActive = 0   // .dpiSteps: the active step actually written
    switch change {
    case .activeProfile(let n):
        guard (1...s.profileCount).contains(Int(n)) else { return .failure(.badValue) }
        w = d.write(0x02, 0x06, 0x01, profile: n, [])   // the new profile goes in the profile byte
    case .dpiSteps(let want, let values, _, let wantY):
        let active = want ?? keptStep(live: s.activeStage, count: values.count, removed: nil)   // resolved above: never nil
        let ys = wantY ?? values                                                                  // resolved above too
        stepsActive = active
        // New values must be in the app's range; ones already on the mouse (Fusion may store e.g. 50) are written
        // back as they are, or no edit of that table could ever be saved.
        guard (1...6).contains(values.count), (1...values.count).contains(active),
              values.allSatisfy({ (dpiMin...d.link.dpiMax).contains($0) || s.steps.contains($0) }), ys.count == values.count else { return .failure(.badValue) }
        w = d.write(0x05, 0x04, 0x21, profile: s.profile, dpiTable(active, values, ys))
        // The active step byte of the table is not always taken (observed on a profile that is not
        // the active one): set it through its own register, as upstream's set_active_dpi_stage.
        if case .success = w, active != 0 {
            if case .failure(let err) = d.write(0x05, 0x01, 0x02, profile: s.profile, [UInt8(active)]) { return .failure(err) }
        }
    case .button(let id, let b):
        guard d.link.buttonIDs.contains(id), id != 0x01, id != 0x02 else { return .failure(.badValue) }
        w = d.write(0x04, 0x01, 0x06, profile: s.profile, [id, b.type, b.a1, b.a2, b.type == 4 ? b.a3 : 0])
    case .dpi(let v):
        guard (dpiMin...d.link.dpiMax).contains(v) else { return .failure(.badValue) }
        let o = 2 + (s.activeStage - 1) * 5
        let lo = UInt8(v & 0xFF), hi = UInt8(v >> 8)
        s.dpi[o..<o + 5] = [UInt8(s.activeStage), lo, hi, lo, hi]
        w = d.write(0x05, 0x04, 0x21, profile: s.profile, Array(s.dpi[0..<2 + s.stageCount * 5]))
        if case .success = w, s.activeOutOfRange {   // the table's active byte is not always taken (see .dpiSteps)
            if case .failure(let err) = d.write(0x05, 0x01, 0x02, profile: s.profile, [UInt8(s.activeStage)]) { return .failure(err) }
        }
    case .polling(let c): w = d.write(0x01, 0x09, 0x02, [c])
    case .lod(let t):
        guard let enc = encodeLOD(t, d.link.liftOff) else { return .failure(.badValue) }
        w = d.write(0x07, 0x02, 0x03, profile: s.profile, enc)
    case .angleSnap(let b): w = d.write(0x07, 0x04, 0x02, [b ? 1 : 0])
    case .ripple(let b): w = d.write(0x07, 0x03, 0x02, [b ? 1 : 0])
    case .motionSync(let b): w = d.write(0x07, 0x05, 0x02, [b ? 1 : 0])
    case .debounce(let ms):
        guard ms <= 20 else { return .failure(.badValue) }
        w = d.write(0x04, 0x03, 0x03, [ms])
    case .sleep(let sec):
        guard (30...900).contains(sec) else { return .failure(.badValue) }
        w = d.write(0x08, 0x05, 0x03, [UInt8(sec & 0xFF), UInt8(sec >> 8)])
    case .lowPower(let p):
        guard p <= 100 else { return .failure(.badValue) }
        w = d.write(0x08, 0x08, 0x02, [p])
    case .ledEffect(let e):
        guard e <= 2 else { return .failure(.badValue) }
        let speed = e == 2 && s.ledSpeed == 0 ? 50 : s.ledSpeed   // 0 = no visible breathing
        w = d.write(0x03, 0x04, 0x0F, profile: s.profile, [0x01, e, 0x00, 0x00, speed])
        if e != 0 && s.ledBrightness == 0, case .success = w {   // brightness 0 = lit but dark
            if case .failure(let err) = d.write(0x03, 0x03, 0x03, profile: s.profile, [0x01, 128]) { return .failure(err) }
        }
    case .ledBrightness(let b): w = d.write(0x03, 0x03, 0x03, profile: s.profile, [0x01, b])
    case .stageColor(let rgb): w = writeStageColor(d, s, rgb)
    case .stageColors(let colors): w = writeStageColors(d, s, colors)
    case .dongleLED(let mode):
        guard mode == 1 || mode == 2 else { return .failure(.badValue) }
        // Written with the mouse's active profile, as it is read (Fusion: "current profile").
        let ap: UInt8
        switch readActiveProfile(d) { case .success(let v): ap = v; case .failure(let e): return .failure(e.readError) }
        w = d.write(0x08, 0x09, 0x02, profile: ap, [mode])
    }
    if case .failure(let e) = w { return .failure(e) }
    var withButtons = profile != nil
    if case .button = change { withButtons = true }
    // Right after some writes (a changed DPI step count) the mouse answers "busy" (status 05)
    // for a moment: read again before giving up.
    var readBack = readSettings(d, profile: change.isActiveProfile ? nil : profile, buttons: withButtons)
    for _ in 0..<8 {
        guard case .failure(.asleep) = readBack else { break }
        Thread.sleep(forTimeInterval: 0.25)
        readBack = readSettings(d, profile: change.isActiveProfile ? nil : profile, buttons: withButtons)
    }
    let back: Settings
    switch readBack { case .success(let v): back = v; case .failure(let e): return .failure(e.readError) }
    let ok: Bool
    switch change {
    case .activeProfile(let n): ok = back.profile == n
    case .dpiSteps(_, let values, _, let ys):
        ok = back.stageCount == values.count && back.activeStage == stepsActive && !back.activeOutOfRange
            && back.steps == values && back.stepsY == (ys ?? values)
    case .button(let id, let b): ok = back.buttons[id] == b && (b.type != 4 || back.buttons[id]?.a3 == b.a3)
    case .dpi(let v): ok = back.activeDPI == v && !back.activeOutOfRange
    case .polling(let c): ok = back.polling == c
    case .lod(let t): ok = lodVerified(raw: back.lodRaw, wrote: t, d.link.liftOff)
    case .angleSnap(let b): ok = back.angleSnap == b
    case .ripple(let b): ok = back.ripple == b
    case .motionSync(let b): ok = back.motionSync == b
    case .debounce(let ms): ok = back.debounce == ms
    case .sleep(let sec): ok = back.sleepSeconds == sec
    case .lowPower(let p): ok = back.lowPower == p
    case .ledEffect(let e): ok = back.ledEffect == e
    case .ledBrightness(let b): ok = back.ledBrightness == b
    case .stageColor(let rgb): ok = back.stageColor == rgb
    case .stageColors(let colors): ok = colors.first.map { back.stageColor == $0 } ?? false
    case .dongleLED(let mode): ok = back.dongleLED == mode
    }
    return ok ? .success(back) : .failure(.verifyFailed)
}

/// The Xlite v4 keeps its LED preferences under the plain keys (nothing lost for current users); every other model gets
/// them under the key suffixed with its mouse PID (`colorByCharge.3402`, `ledBrightness.3402.5`), and no registered
/// default: an untested mouse is never repainted or re-dimmed until the user sets it in the window for that mouse.
func ledPrefKey(_ base: String, mousePID: Int) -> String {
    mousePID == 0x3401 ? base : base + "." + String(mousePID, radix: 16)
}
/// "Colour shows charge" of this mouse: on by default for the Xlite v4 (registered default), off for the others.
func colorByChargeOn(mousePID: Int, _ defaults: UserDefaults = .standard) -> Bool {
    defaults.bool(forKey: ledPrefKey("colorByCharge", mousePID: mousePID))
}
func setColorByChargePref(_ on: Bool, mousePID: Int, _ defaults: UserDefaults = .standard) {
    defaults.set(on, forKey: ledPrefKey("colorByCharge", mousePID: mousePID))
}

/// Profiles painted in the charge colour and not yet back to white (kept across launches): turning colour by charge
/// off repaints every one of them, not only the active profile.
func chargePainted(mousePID: Int, _ defaults: UserDefaults = .standard) -> Set<UInt8> {
    Set((defaults.array(forKey: ledPrefKey("chargePainted", mousePID: mousePID)) as? [Int] ?? []).compactMap { UInt8(exactly: $0) })
}
private let chargePaintedLock = NSLock()   // set from the main thread (menu toggle) and the HID queue (refresh)
func setChargePainted(_ profile: UInt8, _ painted: Bool, mousePID: Int, _ defaults: UserDefaults = .standard) {
    chargePaintedLock.lock()
    defer { chargePaintedLock.unlock() }
    var set = chargePainted(mousePID: mousePID, defaults)
    if painted { set.insert(profile) } else { set.remove(profile) }
    let key = ledPrefKey("chargePainted", mousePID: mousePID)
    if set.isEmpty && mousePID != 0x3401 { defaults.removeObject(forKey: key) } else { defaults.set(set.sorted().map { Int($0) }, forKey: key) }
}

/// A brightness write that worked becomes the one restored after sleep. Called on the HID queue right after the
/// write, so a restore queued behind it already sees the new value (and a failed write never becomes it).
/// `global`: also the fallback for profiles without their own value (a write to the active profile).
func rememberBrightness(_ change: Change, profile: UInt8, global: Bool, mousePID: Int, _ defaults: UserDefaults = .standard) {
    guard case .ledBrightness(let b) = change else { return }
    defaults.set(Int(b), forKey: ledPrefKey("ledBrightness", mousePID: mousePID) + ".\(profile)")
    if global { defaults.set(Int(b), forKey: ledPrefKey("ledBrightness", mousePID: mousePID)) }
}

func wantedBrightness(_ profile: UInt8, mousePID: Int, _ defaults: UserDefaults = .standard) -> Int? {
    let key = ledPrefKey("ledBrightness", mousePID: mousePID)
    return defaults.object(forKey: key + ".\(profile)") as? Int ?? defaults.object(forKey: key) as? Int
}

/// After a restore the LEDs are what the baseline had: the brightness remembered for the restored profiles of this
/// mouse (and the fallback) is dropped, so no refresh puts the old choice back, and they count as not charge-painted.
func forgetLED(profiles: [UInt8], mousePID: Int, _ defaults: UserDefaults = .standard) {
    let key = ledPrefKey("ledBrightness", mousePID: mousePID)
    for p in profiles {
        defaults.removeObject(forKey: key + ".\(p)")
        setChargePainted(p, false, mousePID: mousePID, defaults)
    }
    defaults.removeObject(forKey: key)
}

extension Settings {
    var steps: [Int] {
        (0..<min(stageCount, 6)).map { Int(dpi[2 + $0 * 5 + 1]) | Int(dpi[2 + $0 * 5 + 2]) << 8 }
    }
    var stepsY: [Int] {
        (0..<min(stageCount, 6)).map { Int(dpi[2 + $0 * 5 + 3]) | Int(dpi[2 + $0 * 5 + 4]) << 8 }
    }
}

/// The 05/04/21 step table: [active step, step count, (index, x lo, x hi, y lo, y hi) per step].
func dpiTable(_ active: Int, _ xs: [Int], _ ys: [Int]) -> [UInt8] {
    var table: [UInt8] = [UInt8(active), UInt8(xs.count)]
    for (i, (x, y)) in zip(xs, ys).enumerated() {
        let entry: [UInt8] = [UInt8(i + 1), UInt8(x & 0xFF), UInt8(x >> 8), UInt8(y & 0xFF), UInt8(y >> 8)]
        table += entry
    }
    return table
}

