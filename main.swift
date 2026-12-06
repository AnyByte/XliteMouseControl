// XliteMouseControl: menu bar battery level and settings of Pulsar Fusion mice on their USB cable or behind a
// Pulsar dongle. Mice (cable PID, all 3710:xxxx): Xlite v4 3401 (the only tested one), X2 V3 3402, X2H V3 3403,
// X2A V3 3404, X3 3409, X3 LHD 3410, Feinmann F01 3413, and the wired-only Xlite V3 1401, X2 V2 1402, X2H 1403,
// X2A 1404 (no battery). Dongles: 5402 (1K), 5403 (8K, status LED), 5404 (8K, no LED). Pulsar's v1.32 line
// (CrazyLight, signature, collab) is never opened. Trust: the Xlite v4 is writable; every other model is read-only
// until the user's opt-in (defaults key allowUntestedMice, set by the banner button), with one baseline snapshot per mouse
// before its first write and a verified restore of what differs (`writeVerdict` is the single gate, tested by --model-selftest).
// The icon is shown only while the mouse answers (it sleeps after its idle timer).
//
// Protocol: Fusion2/Sonix 64-byte feature reports (no report ID) on the vendor interface
// (interface 3) of the dongle or of the wired mouse, which answers the same frames itself, as in github.com/packerlschupfer/pulsar-mouse-linux
// (drivers/xlite_v4_wireless.py, x2a.py) and github.com/D3m0nZOnFire/mousectl
// (drivers/pulsar_x3.py); both agree on every register used here.
// Never send other vendors' frames to it: the X2 V2 17-byte protocol wedged the dongle
// until it was replugged (2026-11-17).
//
// CLI for checks: --once (battery), --settings (dump), --profiles (all profiles), --set key=value
// [--profile N] (write + verify; polling 125-8000, dongle_led=1|2), --macros (dump), --diagnostics (report for an issue),
// --restore [--profile N] (write back what differs from the baseline snapshot), --macro-selftest, --model-selftest, --macro-bind-test,
// --macro-test-write [--slow], --settings-window (open the settings window at launch), --macros-sheet (with it: open the
// macros sheet), and the test aid --pretend-model <hex PID> (the Xlite v4 reports as another table model, no other mouse
// does; writes whose encoding differs from the Xlite's are refused).

import Cocoa
import SwiftUI
import Combine
import IOKit.hid

// MARK: - Language

/// UI language: Russian or English. The "language" default holds "system", "ru" or "en";
/// "system" means Russian when the system's first preferred language is Russian, else English.
enum Lang: String { case ru, en }

var lang: Lang = resolveLang()

func resolveLang() -> Lang {
    switch UserDefaults.standard.string(forKey: "language") ?? "system" {
    case "ru": return .ru
    case "en": return .en
    default: return (Locale.preferredLanguages.first ?? "en").hasPrefix("ru") ? .ru : .en
    }
}

/// Inline translation: the Russian and English text side by side at each use.
func L(_ ru: String, _ en: String) -> String { lang == .ru ? ru : en }

let dongleVID = 0x3710
/// Matching dictionaries for every cable and dongle PID in `matchPIDs`, `extra` keys added to each.
/// Pulsar's v1.32 PIDs are left out on purpose: another protocol, our frames may hang their dongles.
func pulsarMatching(_ extra: [String: Any]) -> CFArray {
    matchPIDs.map { pid in
        extra.merging([kIOHIDVendorIDKey: dongleVID, kIOHIDProductIDKey: pid]) { a, _ in a }
    } as CFArray
}

// MARK: - Models

/// How a mouse takes the lift-off distance (07/02): tenths of a mm (7, 10, 20) or 1 / 2 mm.
enum LiftOffKind: Equatable { case tenths, mm }

/// One mouse of Pulsar Fusion 1.0.5.4's list (its my_models.csv). `tested`: confirmed on real hardware by us;
/// the others are read-only unless the user opts in (see `writeVerdict`).
struct MouseModel: Equatable {
    let name: String
    let pid: Int            // cable PID, also what 01/84 reports behind a dongle
    let dpiMax: Int
    let dpiStep: Int
    let hasBattery: Bool
    let rightButtons: Bool  // X2A: right side buttons 6 and 7
    let liftOff: LiftOffKind
    let tested: Bool
    /// Button IDs: left, right (read-only), middle, back, forward, DPI, plus the X2A side buttons before the DPI one.
    var buttonIDs: [UInt8] { rightButtons ? [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0B] : [0x01, 0x02, 0x03, 0x04, 0x05, 0x0B] }
}

private func wirelessModel(_ name: String, _ pid: Int, right: Bool = false, tested: Bool = false) -> MouseModel {
    MouseModel(name: name, pid: pid, dpiMax: 32000, dpiStep: 10, hasBattery: true, rightButtons: right, liftOff: .tenths, tested: tested)
}
private func wiredModel(_ name: String, _ pid: Int, right: Bool = false) -> MouseModel {
    MouseModel(name: name, pid: pid, dpiMax: 26000, dpiStep: 50, hasBattery: false, rightButtons: right, liftOff: .mm, tested: false)
}

let mouseModels: [MouseModel] = [
    wiredModel("Pulsar Xlite V3 Wired", 0x1401),
    wiredModel("Pulsar X2 V2 Wired", 0x1402),
    wiredModel("Pulsar X2H Wired", 0x1403),
    wiredModel("Pulsar X2A Wired", 0x1404, right: true),
    wirelessModel("Pulsar Xlite v4", 0x3401, tested: true),
    wirelessModel("Pulsar X2 V3", 0x3402),
    wirelessModel("Pulsar X2H V3", 0x3403),
    wirelessModel("Pulsar X2A V3", 0x3404, right: true),
    wirelessModel("Pulsar X3", 0x3409),
    wirelessModel("Pulsar X3 LHD", 0x3410),
    wirelessModel("Pulsar Feinmann F01", 0x3413),
]
func mouseModel(pid: Int) -> MouseModel? { mouseModels.first { $0.pid == pid } }

/// Dongle classes by PID: 5402 1K, 5403 8K with the status LED, 5404 8K without it.
enum DongleKind: Equatable { case k1, k8LED, k8NoLED }
func dongleKind(pid: Int) -> DongleKind? {
    switch pid {
    case 0x5402: return .k1
    case 0x5403: return .k8LED
    case 0x5404: return .k8NoLED
    default: return nil
    }
}

let cablePIDs: [Int] = mouseModels.map { $0.pid }.sorted()
let donglePIDs = [0x5402, 0x5403, 0x5404]
/// Every PID the app opens. A whitelist on purpose: Pulsar's v1.32 line (CrazyLight, signature and collab mice,
/// PIDs 3414, 3415, 3501-3519, 3524-3529, 3601, 3603, 5406, 5407, 5501, 5502, 5504, 5601, 5603, 7501-7510,
/// 7601-7605, 9502, 9503, 9601) speaks another protocol and our frames might hang their dongles.
let matchPIDs: [Int] = cablePIDs + donglePIDs

let allPollingRates: [(hz: Int, code: UInt8)] = [(125, 0x01), (250, 0x02), (500, 0x04), (1000, 0x08), (2000, 0x10), (4000, 0x20), (8000, 0x40)]
/// Polling rates of a connection: 125-1000 Hz on a cable and the 1K dongle, up to 8000 Hz on the 8K dongles.
func pollingRates(for dongle: DongleKind?) -> [(hz: Int, code: UInt8)] {
    switch dongle {
    case .k8LED, .k8NoLED: return allPollingRates
    case .k1, nil: return Array(allPollingRates.prefix(4))
    }
}

let dpiMin = 50
/// A DPI value in the mouse's range (`dpiMin`...max), rounded to the nearest multiple of `step` (half up).
func clampDPI(_ raw: Int, max: Int, step: Int) -> Int {
    let c = Swift.min(Swift.max(raw, dpiMin), max)
    return Swift.min((c + step / 2) / step * step, max)
}

/// 07/02 payload for a lift-off in tenths of a mm; nil when the kind cannot take it.
func encodeLOD(_ tenths: UInt8, _ kind: LiftOffKind) -> [UInt8]? {
    switch kind {
    case .tenths: return [7, 10, 20].contains(tenths) ? [0x02, tenths] : nil
    case .mm: return tenths == 10 ? [0x01, 0x00] : tenths == 20 ? [0x01, 0x01] : nil
    }
}
/// Lift-off in tenths of a mm from a whole 07/82 reply (mode [7], value [8]); nil = a layout we do not know.
func decodeLOD(_ reply: [UInt8], _ kind: LiftOffKind) -> UInt8? {
    switch kind {
    case .tenths: return reply[7] == 2 ? reply[8] : nil   // another mode is not a value we wrote: unknown, never taken for 1 mm
    case .mm: return reply[7] == 0 ? 10 : reply[7] == 1 ? 20 : nil
    }
}
/// Whether a lift-off reply (bytes [7], [8]) says `tenths` was taken. On a tenths mouse the reply must be the very bytes
/// written (`encodeLOD`): a failed write leaves another mode in it, which decodes to nothing, never to 1 mm.
func lodVerified(raw: [UInt8], wrote tenths: UInt8, _ kind: LiftOffKind) -> Bool {
    guard raw.count == 2, let enc = encodeLOD(tenths, kind) else { return false }
    switch kind {
    case .tenths: return raw == enc
    case .mm: return decodeLOD([UInt8](repeating: 0, count: 7) + raw, kind) == tenths
    }
}
/// Debounce times (ms) to offer: the Xlite's 0-20, but only Fusion's 0-15 on a mouse not tested (the gate refuses more).
func debounceChoices(_ link: Link?) -> [Int] {
    let all = [0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20]
    return link?.trusted == true ? all : all.filter { $0 <= 15 }
}
func liftOffChoices(_ kind: LiftOffKind) -> [UInt8] { kind == .tenths ? [7, 10, 20] : [10, 20] }

/// Polling codes to offer for `link`: its own list, plus `current` at the end when it is a known code outside it
/// (8000 Hz set on an 8K dongle, now on a cable): shown as it is, never rewritten silently.
func pollingChoices(_ link: Link, current: UInt8) -> [UInt8] {
    let codes = link.pollingRates.map { $0.code }
    return codes.contains(current) || !allPollingRates.contains(where: { $0.code == current }) ? codes : codes + [current]
}

/// What one connection is: the PID we talk to, the mouse behind it (nil = not in the table), the dongle class
/// (nil = the mouse's own cable). Built per operation by `withDongle`; everything the app may do over this
/// connection (trust, DPI range, polling list, button IDs) is read from it, never from a cached copy.
struct Link: Equatable {
    let linkPID: Int
    let mousePID: Int
    let model: MouseModel?
    let dongle: DongleKind?
    /// Set only under the `--pretend-model` test aid: what the connected mouse really is (the Xlite v4); `model` is the pretended one.
    var realModel: MouseModel? = nil

    var wired: Bool { dongle == nil }
    var name: String { model?.name ?? L("Pulsar (неизвестная модель)", "Pulsar (unknown model)") }
    var trusted: Bool { model?.tested == true }
    var pollingRates: [(hz: Int, code: UInt8)] { ratesOf(dongle) }
    var dpiMax: Int { model?.dpiMax ?? 32000 }
    var dpiStep: Int { model?.dpiStep ?? 10 }
    var buttonIDs: [UInt8] { model?.buttonIDs ?? [0x01, 0x02, 0x03, 0x04, 0x05, 0x0B] }
    var hasBattery: Bool { model?.hasBattery ?? true }
    var liftOff: LiftOffKind { model?.liftOff ?? .tenths }
    /// A mouse not in the table is never written; an untested one only with the user's opt-in.
    func canWrite(allowUntested: Bool) -> Bool { model != nil && (trusted || allowUntested) }
}
/// `pollingRates(for:)` under another name, for `Link.pollingRates` (a member of that name hides the function inside the struct).
private func ratesOf(_ d: DongleKind?) -> [(hz: Int, code: UInt8)] { pollingRates(for: d) }

/// The connection for a cable PID (the mouse is the cable's) or a dongle PID (`reportedPID` = 01/84, 0 = no mouse paired).
func identify(linkPID: Int, reportedPID: Int) -> Link {
    if let kind = dongleKind(pid: linkPID) {
        return Link(linkPID: linkPID, mousePID: reportedPID, model: mouseModel(pid: reportedPID), dongle: kind)
    }
    return Link(linkPID: linkPID, mousePID: linkPID, model: mouseModel(pid: linkPID), dongle: nil)
}

/// Test aid `--pretend-model <hex PID>`: the connected mouse reports as another table model, to exercise the gate,
/// snapshots and the wired-only UI on the one mouse we have. `writeVerdict` keeps foreign encodings off the real mouse.
let pretendModel: Int? = {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: "--pretend-model"), i + 1 < a.count, let pid = Int(a[i + 1], radix: 16),
          mouseModel(pid: pid) != nil else { return nil }
    return pid
}()

/// The pretend only ever applies to the Xlite v4 (real PID 0x3401), the one mouse the encodings are known on: any other
/// mouse that answers keeps its real identity, so the pretend can never lift the gate for an untested or unknown mouse.
func pretendApplies(to link: Link, _ pretend: Int?) -> Bool {
    guard let pm = pretend, mouseModel(pid: pm) != nil else { return false }
    return link.mousePID == 0x3401 && link.model?.pid == 0x3401
}
func applyPretend(_ link: Link, _ pretend: Int?) -> Link {
    guard pretendApplies(to: link, pretend), let pm = pretend else { return link }
    return Link(linkPID: link.linkPID, mousePID: pm, model: mouseModel(pid: pm), dongle: link.dongle, realModel: link.model)
}

// MARK: - Trust gate

/// The registers (`category << 8 | register`) the app may write: Pulsar Fusion 1.0.5.4's write frames, minus the
/// factory reset 01/0C, the profile reset 02/05 and the unused 05/02. Nothing else ever leaves the app.
let confirmedWrites: Set<UInt16> = [0x0109, 0x0206, 0x0303, 0x0304, 0x0401, 0x0403, 0x0501, 0x0504, 0x0505,
                                    0x0603, 0x0604, 0x0605, 0x0606, 0x0702, 0x0703, 0x0704, 0x0705, 0x0805, 0x0808, 0x0809]

/// The user's opt-in to write to mice we have not tested (Settings window, off by default).
func allowUntestedMice() -> Bool { UserDefaults.standard.bool(forKey: "allowUntestedMice") }

/// Whether a request frame may be sent over `link`: nil = send. The one gate every write passes (`Dongle.transact`).
/// A pretended link (`Link.realModel`, the `--pretend-model` test aid): the real mouse is the Xlite v4, so nothing may
/// be written whose encoding differs from the Xlite's (another lift-off kind, DPI range or button set).
func writeVerdict(_ frame: [UInt8], _ link: Link, allowUntested: Bool) -> HIDError? {
    guard frame.count >= 9, frame[2] & 0x80 == 0 else { return nil }   // reads always pass
    if let real = link.realModel, let fake = link.model,
       fake.liftOff != real.liftOff || fake.dpiMax != real.dpiMax || fake.buttonIDs != real.buttonIDs { return .notSupported }
    let reg = UInt16(frame[1]) << 8 | UInt16(frame[2])
    guard confirmedWrites.contains(reg) else { return .notSupported }
    guard let model = link.model else { return .readOnly }
    switch reg {
    case 0x0805, 0x0808: if !model.hasBattery { return .notSupported }
    case 0x0809: if link.dongle != .k8LED { return .notSupported }
    case 0x0109: if !link.pollingRates.contains(where: { $0.code == frame[7] }) { return .notSupported }
    case 0x0401: if !link.buttonIDs.contains(frame[7]) { return .notSupported }
    case 0x0702:
        let ok = liftOffChoices(model.liftOff).contains { encodeLOD($0, model.liftOff) == [frame[7], frame[8]] }
        if !ok { return .notSupported }
    default: break
    }
    if model.tested { return nil }
    if reg == 0x0403 && frame[7] > 15 { return .notSupported }   // Fusion's debounce range; the Xlite keeps 0-20
    if frame[1] == 0x06 { return .readOnly }                       // macros stay view-only on untested mice
    return allowUntested ? nil : .readOnly
}

enum HIDError: Error, Equatable {
    case noDongle, writeFailed, asleep, noAnswer, verifyFailed, badValue, macroTooLong, allocateRefused
    case macroNoRoom, macroRebindFailed, macroBothCopies   // re-saving an existing macro (see saveMacro)
    case macroNoFreeID          // every macro number is in use or still bound to a button
    case macroCopyLeft(UInt16)  // a failed save whose new copy (this id) may be left: its delete was not confirmed
    case readOnly               // an untested or unknown mouse: view-only unless the user opted in (see writeVerdict)
    case notSupported           // this mouse, dongle or register cannot take that write
    case snapshotFailed         // the backup before the first change to an untested mouse could not be saved
    case mouseChanged           // the window's edit was made for another mouse than the one answering now

    /// A failed read as the user sees it: the error keeps its text ("asleep" tells them to wake the mouse), but a
    /// reply in the wrong shape or for another register (.badValue, "invalid value") is about no input of theirs.
    var readError: HIDError { self == .badValue ? .noAnswer : self }

    var text: String {
        switch self {
        case .noDongle: return L("Нет ни донгла, ни мыши по USB", "No dongle or USB mouse found")
        case .writeFailed: return L("Ошибка записи в устройство", "Write to the device failed")
        case .asleep: return L("Мышь спит", "Mouse is asleep")
        case .noAnswer: return L("Мышь не ответила", "Mouse did not answer")
        case .verifyFailed: return L("Мышь не приняла значение", "Mouse rejected the value")
        case .badValue: return L("Недопустимое значение", "Invalid value")
        case .macroTooLong: return L("Макрос не помещается в память мыши", "Macro is too long for the mouse's memory")
        case .allocateRefused: return L("Мышь не приняла макрос: он не помещается в память или её ответ потерялся",
                                        "The mouse did not take the macro: too long for its memory, or its answer was lost")
        case .macroNoRoom: return L("Новая версия не поместилась в память мыши рядом со старой (или ответ мыши потерялся); старый макрос не тронут",
                                    "The new version did not fit in the mouse's memory next to the old one (or the mouse's answer was lost); the old macro is unchanged")
        case .macroRebindFailed: return L("Не удалось перевести кнопки на новую версию макроса; кнопки и старый макрос остались как были",
                                          "Could not move the buttons to the new version; the buttons and the old macro are as they were")
        case .macroBothCopies: return L("Не удалось перевести кнопки на новую версию и вернуть их обратно: на мыши остались обе версии макроса, и обе работают. Проверь кнопки",
                                        "Could not move the buttons to the new version or back: both versions of the macro are on the mouse, and both work. Check the buttons")
        case .macroNoFreeID: return L("На мыши нет свободного номера для макроса (правке нужен ещё один, ненадолго). Удали ненужный макрос или переназначь кнопки, которые ещё указывают на удалённый",
                                      "No free macro number on the mouse (an edit briefly needs one more). Delete a macro you do not need, or reassign buttons that still point at a deleted one")
        case .readOnly: return L("Эта мышь не проверена, её настройки только для просмотра. Разрешить изменения можно в окне настроек",
                                 "This mouse is untested, its settings are view-only. You can allow changes in the Settings window")
        case .notSupported: return L("Эта мышь или донгл так не умеет", "This mouse or dongle does not support that")
        case .mouseChanged: return L("Подключена другая мышь, изменение не записано. Настройки перечитаны",
                                     "A different mouse is connected, the change was not written. The settings were re-read")
        case .snapshotFailed: return L("Не удалось сохранить резервную копию настроек, ничего не изменено",
                                       "Could not save a backup of the settings; nothing was changed")
        case .macroCopyLeft(let id): return L("Не удалось сохранить, и на мыши могла остаться недописанная копия (№\(id)): она ни к чему не привязана, если она есть в списке, удали её. Остальные макросы и кнопки не тронуты",
                                              "Saving failed, and an unfinished copy (#\(id)) may be left on the mouse: it is not bound to anything; if the list shows it, delete it. The other macros and the buttons are unchanged")
        }
    }
}

// MARK: - Dongle protocol

final class Dongle {
    let device: IOHIDDevice
    /// The connection this handle talks over; `withDongle` sets it from 01/84 (or the cable PID) on every operation.
    var link: Link
    var wired: Bool { link.wired }   // the mouse itself on USB, not the dongle
    private var lastWrite: Date?

    /// Until the mouse is identified the model is unknown, the safest assumption.
    init(_ device: IOHIDDevice, linkPID: Int) { self.device = device; self.link = identify(linkPID: linkPID, reportedPID: 0) }

    /// [0] 0 on requests, [1] category, [2] register (bit 7 = read), [3] sub/length,
    /// [6] profile (0 = global), [7...] payload, [62..63] u16le sum of bytes 0..61.
    static func frame(_ cat: UInt8, _ reg: UInt8, _ sub: UInt8, profile: UInt8 = 0, payload: [UInt8] = []) -> [UInt8] {
        var f = [UInt8](repeating: 0, count: 64)
        f[1] = cat; f[2] = reg; f[3] = sub; f[6] = profile
        for (i, b) in payload.enumerated() { f[7 + i] = b }
        let sum = f[0..<62].reduce(0) { $0 + Int($1) } & 0xFFFF
        f[62] = UInt8(sum & 0xFF); f[63] = UInt8(sum >> 8)
        return f
    }

    private func send(_ f: [UInt8]) -> Bool {
        var f = f
        return IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0, &f, f.count) == kIOReturnSuccess
    }

    private func get() -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: 64)
        var len: CFIndex = 64
        // Readers index up to [38]: a short reply is a failed read, never a crash.
        guard IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0, &buf, &len) == kIOReturnSuccess,
              len == 64 else { return nil }
        return Array(buf[0..<len])
    }

    /// One request, then poll the shared reply register until our own answer.
    /// Status byte: 0x02 waiting for the mouse, 0x05 no radio link, 0x01 answer.
    /// A second request while one is pending gets dropped, so resend only when the
    /// register shows another request's finished answer (the dongle lost ours).
    /// `accept` further narrows which answer counts as ours (macro frames: id and offset echo), so a
    /// stale answer of the previous chunk on the same register is not taken for this one.
    func transact(_ req: [UInt8], timeout: TimeInterval = 3, accept: (([UInt8]) -> Bool)? = nil) -> Result<[UInt8], HIDError> {
        // The one gate for every write (macros included): what this connection's mouse may take, and its trust level.
        if let verdict = writeVerdict(req, link, allowUntested: allowUntestedMice()) { return .failure(verdict) }
        // A request right after a write's answer waits for the dongle's next slot
        // (~230 ms); 30 ms of gap avoids that (upstream _WRITE_GAP).
        if let lw = lastWrite {
            let wait = 0.03 - Date().timeIntervalSince(lw)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            lastWrite = nil
        }
        var sent = false
        for _ in 0..<5 {  // macOS SetReport fails transiently (0xE0005000)
            if send(req) { sent = true; break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard sent else { return .failure(.writeFailed) }
        let deadline = Date().addingTimeInterval(timeout)
        var stale = 0, resends = 0
        while Date() < deadline {
            if let r = get() {
                if r[1] == req[1] && r[2] == req[2] && (req[6] == 0 || r[6] == req[6]) && (r[0] != 0x01 || accept?(r) ?? true) {
                    stale = 0
                    if r[0] == 0x01 {
                        if req[2] & 0x80 == 0 { lastWrite = Date() }
                        return .success(r)
                    }
                    if r[0] == 0x05 { return .failure(.asleep) }
                } else if r[0] == 0x01 {
                    stale += 1
                    if stale >= 10 && resends < 5 {
                        _ = send(req)
                        resends += 1
                        stale = 0
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        return .failure(.noAnswer)
    }

    func read(_ cat: UInt8, _ reg: UInt8, _ sub: UInt8, profile: UInt8 = 0, payload: [UInt8] = [],
              timeout: TimeInterval = 3, accept: (([UInt8]) -> Bool)? = nil) -> Result<[UInt8], HIDError> {
        transact(Dongle.frame(cat, reg | 0x80, sub, profile: profile, payload: payload), timeout: timeout, accept: accept)
    }

    /// Binding of one button (answer: echoed id [7], type [8], a1 [9], a2 [10], a3 [11]). The reads of one
    /// profile differ only in the id, so the echo picks ours over the previous button's stale answer.
    func readButton(_ id: UInt8, profile: UInt8) -> Result<[UInt8], HIDError> {
        read(0x04, 0x01, 0x06, profile: profile, payload: [id, 0xFF], accept: { $0[7] == id })
    }

    func write(_ cat: UInt8, _ reg: UInt8, _ sub: UInt8, profile: UInt8 = 0, _ payload: [UInt8]) -> Result<[UInt8], HIDError> {
        let f = Dongle.frame(cat, reg, sub, profile: profile, payload: payload)
        if let verdict = writeVerdict(f, link, allowUntested: allowUntestedMice()) { return .failure(verdict) }
        // The first write to an untested mouse that has no baseline yet (any process): back up everything we can read first.
        if let model = link.model, !model.tested, baselineSnapshot(mousePID: link.mousePID) == nil {
            guard case .success(let snap) = takeSnapshot(self), saveSnapshot(snap) != nil else { return .failure(.snapshotFailed) }
        }
        return transact(f)
    }
}

/// USB interface number of a HID device (bInterfaceNumber of its IOUSBHostInterface parent).
func interfaceNumber(_ dev: IOHIDDevice) -> Int? {
    let service = IOHIDDeviceGetService(dev)
    let v = IORegistryEntrySearchCFProperty(service, kIOServicePlane, "bInterfaceNumber" as CFString, kCFAllocatorDefault,
                                            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
    return (v as? NSNumber)?.intValue
}

func productID(_ dev: IOHIDDevice) -> Int {
    (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
}

/// Opens the wired mouse or the dongle afresh (a fresh open gets past most dropped requests)
/// and runs `body` on the vendor interface instance that accepts requests. The wired mouse
/// goes first: while it is on the cable the dongle has no radio link and answers "asleep".
/// The mouse behind the connection is identified here, every time (01/84 on a dongle, the PID on a cable), and put on `Dongle.link`.
/// `expect`: the mouse PID the caller's data (window, menu) belongs to. Any other mouse answering is refused with
/// `.mouseChanged` before the body runs, whichever device it is found on (nil: no expectation, as the CLI).
/// `once`: the body is not safe to repeat (a macro save allocates a new id and rebinds buttons, a delete unbinds):
/// the first instance that answers device info runs it and its result is final, a failure included.
func withDongle<T>(once: Bool = false, expect: Int? = nil, _ body: (Dongle, String) -> Result<T, HIDError>) -> Result<T, HIDError> {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatchingMultiple(manager, pulsarMatching([kIOHIDPrimaryUsagePageKey: 0xFFFF]))
    IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }
    guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !devices.isEmpty else {
        return .failure(.noDongle)
    }
    var lastError = HIDError.noAnswer  // device present but no instance answered: retryable
    // Interfaces 2 and 3 carry identical vendor descriptors; only 3 takes requests
    // (Fusion talks to it too). Requests to 2 fail and made reads on 3 flaky (2026-11-17).
    // The wired mouse has the same layout and answers on 3 too (2026-12-04). Cables come before dongles.
    var candidates: [IOHIDDevice] = []
    for pid in cablePIDs + donglePIDs {
        let all = devices.filter { productID($0) == pid }
        let config = all.filter { interfaceNumber($0) == 3 }
        candidates += config.isEmpty ? Array(all) : Array(config)
    }
    var failedOn: (linkPID: Int, mousePID: Int)? = nil  // the device whose body failed: its result is final for any other device
    for (i, dev) in candidates.enumerated() {
        if !mayFallThrough(after: failedOn, linkPID: productID(dev), mousePID: nil) { continue }
        let d = Dongle(dev, linkPID: productID(dev))
        // Mouse ID: the dongle answers with the paired mouse's (no radio round trip).
        guard case .success(let info) = d.read(0x01, 0x04, 0x04, timeout: 0.5) else {
            // With the cable in the dongle has no radio link and would only answer "asleep" (final under `once`, and
            // a wrong reason after retries). The wired mouse missed one request: say so (no answer), retries go to it.
            if d.wired, !candidates[(i + 1)...].contains(where: { cablePIDs.contains(productID($0)) }) { return .failure(lastError) }
            continue
        }
        var pid = Int(info[8]) | Int(info[9]) << 8
        // A dongle with no mouse paired answers 0: ask again (Fusion tries 3 times) before calling it unknown.
        if !d.wired {
            for _ in 0..<2 where pid == 0 {
                if case .success(let again) = d.read(0x01, 0x04, 0x04, timeout: 0.5) { pid = Int(again[8]) | Int(again[9]) << 8 }
            }
        }
        d.link = identify(linkPID: productID(dev), reportedPID: pid)
        let identity = (linkPID: d.link.linkPID, mousePID: d.link.mousePID)   // the real mouse, before any --pretend-model
        if !mayFallThrough(after: failedOn, linkPID: identity.linkPID, mousePID: identity.mousePID) { continue }
        if let pm = pretendModel {
            if pretendApplies(to: d.link, pm) { d.link = applyPretend(d.link, pm) }
            else { logLine("--pretend-model \(String(pm, radix: 16)) ignored: the connected mouse is \(d.link.name), not the Xlite v4") }
        }
        // A dongle that reports no mouse (unpaired, or a transient zero) is not another mouse: retryable.
        if expect != nil, !d.wired, identity.mousePID == 0 { return .failure(.noAnswer) }
        if !mouseExpected(expect, d.link) { return .failure(.mouseChanged) }
        let result = body(d, d.link.name)
        if once { return result }
        // The wired mouse answered device info: its result is final (other instances of the same
        // device are still tried). The dongle would only say "asleep" while the cable is in and
        // would mask errors such as verifyFailed.
        if d.wired, !candidates[(i + 1)...].contains(where: { cablePIDs.contains(productID($0)) }) { return result }
        if case .failure(let e) = result { lastError = e; failedOn = identity; continue }
        return result
    }
    return .failure(lastError)
}

/// May `withDongle` go on to the next candidate after a body failed? Only to another interface instance of the same
/// device (same connection PID and, once identified, the same mouse): a device that answered identification has its
/// result final, so a failed edit never lands on a different mouse (another model on a cable or behind another dongle).
/// `after` nil: nothing has failed yet. `mousePID` nil: the candidate is not identified yet (only its connection PID is known).
func mayFallThrough(after failed: (linkPID: Int, mousePID: Int)?, linkPID: Int, mousePID: Int?) -> Bool {
    guard let f = failed else { return true }
    return f.linkPID == linkPID && (mousePID == nil || mousePID == f.mousePID)
}

/// Is the mouse that answered the one the caller's data belongs to? nil: no expectation.
func mouseExpected(_ expect: Int?, _ link: Link) -> Bool { expect == nil || expect == link.mousePID }

/// The window's cached settings belong to the connection it last read; another mouse or another connection
/// (cable, dongle) makes every cached value stale.
func connectionChanged(from old: Link?, to new: Link) -> Bool {
    guard let o = old else { return false }
    return o.mousePID != new.mousePID || o.linkPID != new.linkPID
}

/// What a connection change does to the edits still waiting: the same mouse on another connection (cable <-> dongle)
/// sends them (each keeps its mouse PID, and the write gate still refuses what the new connection cannot take);
/// another mouse drops them.
func pendingFate(from old: Link?, to new: Link) -> (flush: Bool, drop: Bool) {
    guard connectionChanged(from: old, to: new), let o = old else { return (false, false) }
    return o.mousePID == new.mousePID ? (true, false) : (false, true)
}

func retrying<T>(_ attempts: Int, _ op: () -> Result<T, HIDError>) -> Result<T, HIDError> {
    var result = op()
    for _ in 1..<max(attempts, 2) where attempts > 1 {
        switch result {
        case .success, .failure(.noDongle), .failure(.badValue), .failure(.verifyFailed), .failure(.macroTooLong), .failure(.allocateRefused), .failure(.macroNoFreeID),
             .failure(.readOnly), .failure(.notSupported), .failure(.snapshotFailed), .failure(.mouseChanged): return result
        default: break
        }
        Thread.sleep(forTimeInterval: 0.5)
        result = op()
    }
    return result
}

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
    /// Short English name, for restore reports ("profile 5: lift-off").
    var label: String {
        switch self {
        case .dpi: return "DPI"
        case .polling: return "polling"
        case .lod: return "lift-off"
        case .angleSnap: return "angle snap"
        case .ripple: return "ripple"
        case .motionSync: return "motion sync"
        case .debounce: return "debounce"
        case .sleep: return "sleep"
        case .lowPower: return "low power"
        case .ledEffect: return "LED effect"
        case .ledBrightness: return "LED brightness"
        case .stageColor, .stageColors: return "stage colours"
        case .dongleLED: return "dongle LED"
        case .activeProfile: return "active profile"
        case .dpiSteps: return "DPI steps"
        case .button(let id, _): return String(format: "button %02x", id)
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

// MARK: - Snapshots

/// One profile as the app can read it (no macros): what "Restore saved settings" writes back.
struct SnapshotProfile: Codable, Equatable {
    var profile: UInt8
    var active: Int                 // active DPI step
    var steps: [Int]
    var stepsY: [Int]
    var lodTenths: UInt8
    var ledEffect: UInt8
    var ledBrightness: UInt8
    var stageColors: [[UInt8]]
    var buttons: [String: [UInt8]]  // "%02x" button id -> [type, a1, a2, a3]
}

struct MouseSnapshot: Codable, Equatable {
    var version = 1
    var model: String
    var mousePID: Int
    var linkPID: Int
    var date: Date
    var activeProfile: UInt8
    var polling: UInt8
    var angleSnap: Bool
    var ripple: Bool
    var motionSync: Bool
    var debounce: UInt8
    var sleepSeconds: Int?
    var lowPower: UInt8?
    var dongleLED: UInt8?
    var profiles: [SnapshotProfile]
}

func snapshotEncoder() -> JSONEncoder {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    return e
}
func snapshotDecoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
}

func snapshotDir() -> URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/XliteMouseControl/snapshots")
}

/// Reads everything the app can change on this mouse (reads only): the global registers and every profile it reports.
/// `onlyProfile`: that profile alone (a restore of one profile reads no more than it writes).
func takeSnapshot(_ d: Dongle, onlyProfile: UInt8? = nil) -> Result<MouseSnapshot, HIDError> {
    do {
        let active = try readActiveProfile(d).get()
        let count = try readProfileCount(d).get()
        var global: Settings?
        var profiles: [SnapshotProfile] = []
        for n in 1...count where onlyProfile == nil || UInt8(n) == onlyProfile {
            let s = try readSettings(d, profile: UInt8(n), buttons: true).get()
            if global == nil || UInt8(n) == active { global = s }
            var colors: [[UInt8]] = []
            for stage in 1...max(s.stageCount, 1) { colors.append(try readStageColor(d, profile: UInt8(n), stage: UInt8(stage)).get()) }
            var buttons: [String: [UInt8]] = [:]
            for (id, b) in s.buttons { buttons[String(format: "%02x", id)] = [b.type, b.a1, b.a2, b.a3] }
            profiles.append(SnapshotProfile(profile: UInt8(n), active: s.activeStage, steps: s.steps, stepsY: s.stepsY, lodTenths: s.lodTenths,
                                            ledEffect: s.ledEffect, ledBrightness: s.ledBrightness, stageColors: colors, buttons: buttons))
        }
        guard let g = global else { return .failure(.badValue) }
        let link = d.link
        return .success(MouseSnapshot(model: link.name, mousePID: link.mousePID, linkPID: link.linkPID,
                                      date: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)),
                                      activeProfile: active, polling: g.polling, angleSnap: g.angleSnap, ripple: g.ripple,
                                      motionSync: g.motionSync, debounce: g.debounce,
                                      sleepSeconds: link.hasBattery ? g.sleepSeconds : nil, lowPower: link.hasBattery ? g.lowPower : nil,
                                      dongleLED: g.dongleLED, profiles: profiles))
    } catch let e as HIDError {
        return .failure(e.readError)
    } catch {
        return .failure(.noAnswer)
    }
}

/// `<model with spaces as ->-<yyyy-MM-dd-HHmmss>.json` in `dir`; nil when it cannot be written.
func saveSnapshot(_ s: MouseSnapshot, in dir: URL = snapshotDir()) -> URL? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd-HHmmss"
    let url = dir.appendingPathComponent(s.model.replacingOccurrences(of: " ", with: "-") + "-" + f.string(from: s.date) + ".json")
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try snapshotEncoder().encode(s).write(to: url, options: .atomic)
        return url
    } catch {
        logLine("snapshot not saved: \(error.localizedDescription)")
        return nil
    }
}

/// The baseline of this mouse PID: the oldest snapshot on disk, taken before the first change ever made to it (by
/// any process) and kept until a full restore verified. Unreadable files and other mice's are skipped.
func baselineSnapshot(mousePID: Int, in dir: URL = snapshotDir()) -> MouseSnapshot? {
    baselineFiles(mousePID: mousePID, in: dir).min { $0.snap.date < $1.snap.date }?.snap
}
private func baselineFiles(mousePID: Int, in dir: URL) -> [(url: URL, snap: MouseSnapshot)] {
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "json" }.compactMap { url in
        guard let snap = try? snapshotDecoder().decode(MouseSnapshot.self, from: Data(contentsOf: url)), snap.mousePID == mousePID else { return nil }
        return (url, snap)
    }
}
/// A verified full restore ends the session: the next experimental change takes a fresh baseline.
func deleteBaseline(mousePID: Int, in dir: URL = snapshotDir()) {
    for f in baselineFiles(mousePID: mousePID, in: dir) { try? FileManager.default.removeItem(at: f.url) }
}

/// What differs between `want` (the baseline) and `have` (the mouse now), as the changes a restore writes, in order:
/// per profile (only `onlyProfile` if set) steps, lift-off, LED, stage colours and the buttons this mouse has (01/02
/// are never writable); then the global registers and the active profile last. Only what differs is listed;
/// `have` nil lists everything (a profile missing in `have` too).
func restoreChanges(_ s: MouseSnapshot, _ link: Link, onlyProfile: UInt8?, have: MouseSnapshot? = nil) -> [(profile: UInt8?, change: Change)] {
    var out: [(profile: UInt8?, change: Change)] = []
    for p in s.profiles where onlyProfile == nil || p.profile == onlyProfile {
        let n: UInt8? = p.profile
        let cur = have?.profiles.first { $0.profile == p.profile }
        func differs<T: Equatable>(_ kp: KeyPath<SnapshotProfile, T>) -> Bool { cur == nil || cur![keyPath: kp] != p[keyPath: kp] }
        if !p.steps.isEmpty, differs(\.steps) || differs(\.stepsY) || differs(\.active) {
            out.append((n, .dpiSteps(active: p.active, values: p.steps, ys: p.stepsY.count == p.steps.count ? p.stepsY : p.steps)))
        }
        if p.lodTenths != 0, differs(\.lodTenths) { out.append((n, .lod(p.lodTenths))) }
        if differs(\.ledEffect) { out.append((n, .ledEffect(p.ledEffect))) }
        if differs(\.ledBrightness) { out.append((n, .ledBrightness(p.ledBrightness))) }
        if !p.stageColors.isEmpty, differs(\.stageColors) { out.append((n, .stageColors(p.stageColors))) }
        for id in link.buttonIDs where id != 0x01 && id != 0x02 {
            let key = String(format: "%02x", id)
            guard let b = p.buttons[key], b.count == 4 else { continue }
            let binding = ButtonBinding(type: b[0], a1: b[1], a2: b[2], a3: b[3])
            if let c = cur?.buttons[key], c.count == 4, c[0] == b[0], c[1] == b[1], c[2] == b[2], b[0] != 4 || c[3] == b[3] { continue }
            out.append((n, .button(id, binding)))
        }
    }
    guard onlyProfile == nil else { return out }
    func global<T: Equatable>(_ kp: KeyPath<MouseSnapshot, T>) -> Bool { have == nil || have![keyPath: kp] != s[keyPath: kp] }
    if global(\.polling) { out.append((nil, .polling(s.polling))) }
    if global(\.angleSnap) { out.append((nil, .angleSnap(s.angleSnap))) }
    if global(\.ripple) { out.append((nil, .ripple(s.ripple))) }
    if global(\.motionSync) { out.append((nil, .motionSync(s.motionSync))) }
    if global(\.debounce) { out.append((nil, .debounce(s.debounce))) }
    if link.hasBattery, let sl = s.sleepSeconds, global(\.sleepSeconds) { out.append((nil, .sleep(sl))) }
    if link.hasBattery, let lp = s.lowPower, global(\.lowPower) { out.append((nil, .lowPower(lp))) }
    // The dongle LED is per profile and written under the mouse's active one: the active profile goes first, so the
    // value lands on the baseline's profile (and the verify read, which uses that profile, compares like with like).
    // A `have` of another active profile read another profile's LED: write it regardless.
    if global(\.activeProfile) { out.append((nil, .activeProfile(s.activeProfile))) }
    if link.dongle == .k8LED, let led = s.dongleLED, global(\.dongleLED) || have?.activeProfile != s.activeProfile { out.append((nil, .dongleLED(led))) }
    return out
}

/// Baseline items a restore on this connection cannot compare (the dongle LED is read and written on the 5403 only).
/// They count as "still differs": a baseline is deleted only when everything in it was checked.
func restoreUnchecked(_ s: MouseSnapshot, _ link: Link, onlyProfile: UInt8?) -> [String] {
    onlyProfile == nil && s.dongleLED != nil && link.dongle != .k8LED
        ? [L("Светодиод донгла: на этом подключении не проверен", "dongle LED: not checked on this connection")] : []
}

/// Labels of the items that differ ("profile 5: lift-off", "polling"), without repeats, in order.
func restoreLabels(_ changes: [(profile: UInt8?, change: Change)]) -> [String] {
    var seen = Set<String>()
    return changes.compactMap { c in
        let l = c.profile.map { "profile \($0): \(c.change.label)" } ?? c.change.label
        return seen.insert(l).inserted ? l : nil
    }
}

/// Puts the mouse back to the baseline `s`: reads the mouse, writes only what differs (each write read back by
/// `apply`), then reads everything once more. Returns the items that still differ (empty = everything restored and
/// verified). A restore never takes a snapshot of its own (the baseline exists).
func restoreSnapshot(_ d: Dongle, _ s: MouseSnapshot, onlyProfile: UInt8?) -> Result<[String], HIDError> {
    guard s.mousePID == d.link.mousePID else { return .failure(.badValue) }
    let before: MouseSnapshot
    switch takeSnapshot(d, onlyProfile: onlyProfile) { case .success(let v): before = v; case .failure(let e): return .failure(e) }
    for (profile, change) in restoreChanges(s, d.link, onlyProfile: onlyProfile, have: before) {
        var c = change
        // The dongle LED is per profile: written only once the mouse is on the baseline's active profile (else it would
        // land on another one). Skipped, it shows in the re-read as still differing.
        if case .dongleLED = change {
            guard case .success(let ap) = readActiveProfile(d), ap == s.activeProfile else { continue }
        }
        if case .failure(let e) = retrying(3, { apply(&c, d, profile: profile) }), e == .readOnly || e == .snapshotFailed { return .failure(e) }
    }
    // What still differs is what failed, whatever the writes' own read-backs said.
    switch takeSnapshot(d, onlyProfile: onlyProfile) {
    case .success(let after):
        return .success(restoreLabels(restoreChanges(s, d.link, onlyProfile: onlyProfile, have: after)) + restoreUnchecked(s, d.link, onlyProfile: onlyProfile))
    case .failure(let e): return .failure(e)
    }
}

/// The restore both the CLI and the window run: the baseline of the connected mouse written back. nil = no baseline.
/// A full restore that verified deletes the baseline (the next experimental session takes a fresh one) and forgets the
/// LED choices remembered for this mouse; a single profile keeps it, the other profiles are not checked.
func restoreBaseline(_ d: Dongle, onlyProfile: UInt8?, in dir: URL = snapshotDir()) -> Result<[String]?, HIDError> {
    guard let base = baselineSnapshot(mousePID: d.link.mousePID, in: dir) else { return .success(nil) }
    let left = restoreSnapshot(d, base, onlyProfile: onlyProfile)
    if case .success(let items) = left {
        forgetLED(profiles: base.profiles.map { $0.profile }.filter { onlyProfile == nil || $0 == onlyProfile }, mousePID: base.mousePID)
        if items.isEmpty && onlyProfile == nil { deleteBaseline(mousePID: base.mousePID, in: dir) }
    }
    return left.map { Optional($0) }
}

// MARK: - Macros

/// Macros of the mouse (category 06, Fusion 1.0.5.4): a bare stream of events, two bytes each
/// (tag + argument); the long delay takes three. Spec: docs/superpowers/specs/2026-12-05-macro-editor-design.md.
enum MacroEvent: Equatable {
    case mouse(down: Bool, button: UInt8)   // 01/02 b: L 1, R 2, M 4, Back 8, Forward 16
    case key(down: Bool, usage: UInt8)      // 03/04 u: HID keyboard usage
    case modifier(down: Bool, mask: UInt8)  // 05/06 m: modifier bitmask (ctrl 01, shift 02, alt 04, gui 08, right-hand 10...80)
    case wheel(up: Bool)                    // 0B 01 up, 0B FF down
    case delay(ms: Int)                     // 0C ms (<= 255), 0D lo hi (<= 65535)
    case unknown([UInt8])                   // a step this app does not build (Fusion's mouse moves), kept byte for byte
}

struct Macro: Equatable {
    var id: UInt16
    var name: String
    var events: [MacroEvent]
    var unreadable = false   // its size or name header is out of range: listed (id kept, can be deleted), not editable
}

let macroMaxEvents = 1000
let macroMaxName = 25          // UTF-16 units; Fusion corrupts longer names (50-byte name chunk)
let macroMaxDelay = 65535
let macroMaxID: UInt16 = 19    // Fusion looks at ids 1...19
/// Pause between the data and the name write. Fusion waits 2 s; shorter is kept only if the read-back passes.
var macroNameDelay: TimeInterval = 0.5

func encodeMacro(_ events: [MacroEvent]) -> [UInt8] {
    var out: [UInt8] = []
    for e in events {
        switch e {
        case .mouse(let down, let b): out += [down ? 0x01 : 0x02, b]
        case .key(let down, let u): out += [down ? 0x03 : 0x04, u]
        case .modifier(let down, let m): out += [down ? 0x05 : 0x06, m]
        case .wheel(let up): out += [0x0B, up ? 0x01 : 0xFF]
        case .delay(let ms):
            let v = min(max(ms, 0), macroMaxDelay)
            out += v <= 255 ? [0x0C, UInt8(v)] : [0x0D, UInt8(v & 0xFF), UInt8(v >> 8)]
        case .unknown(let b): out += b
        }
    }
    return out
}

/// An unknown tag becomes `.unknown` with the rest of its two-byte pair; the Fusion-recorded mouse moves
/// (08/21 x y, 22 and 23 long delays) keep their whole length so what follows stays in step.
func decodeMacro(_ b: [UInt8]) -> [MacroEvent] {
    var out: [MacroEvent] = []
    var i = 0
    while i < b.count {
        let t = b[i], left = b.count - i
        let arg: UInt8 = left >= 2 ? b[i + 1] : 0
        switch t {
        case 0x01 where left >= 2: out.append(.mouse(down: true, button: arg)); i += 2
        case 0x02 where left >= 2: out.append(.mouse(down: false, button: arg)); i += 2
        case 0x03 where left >= 2: out.append(.key(down: true, usage: arg)); i += 2
        case 0x04 where left >= 2: out.append(.key(down: false, usage: arg)); i += 2
        case 0x05 where left >= 2: out.append(.modifier(down: true, mask: arg)); i += 2
        case 0x06 where left >= 2: out.append(.modifier(down: false, mask: arg)); i += 2
        case 0x0B where left >= 2 && (arg == 0x01 || arg == 0xFF): out.append(.wheel(up: arg == 0x01)); i += 2
        case 0x0C where left >= 2: out.append(.delay(ms: Int(arg))); i += 2
        case 0x0D where left >= 3: out.append(.delay(ms: Int(arg) | Int(b[i + 2]) << 8)); i += 3
        default:
            let full: Int
            switch t { case 0x08, 0x21, 0x23: full = 5; case 0x22: full = 4; default: full = 2 }
            let n = left >= full ? full : min(2, left)
            out.append(.unknown(Array(b[i..<i + n])))
            i += n
        }
    }
    return out
}

func encodeMacroName(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }

func decodeMacroName(_ b: [UInt8]) -> String {
    var units = stride(from: 0, to: b.count - b.count % 2, by: 2).map { UInt16(b[$0]) | UInt16(b[$0 + 1]) << 8 }
    while units.last == 0 { units.removeLast() }
    return String(decoding: units, as: UTF16.self)
}

/// Names a macro being saved must not take: every other macro's, except the edited macro's own name (`editing`
/// is its id, nil for a new one), which a twin a failed save left behind may share; keeping it must stay possible.
func macroNameOthers(_ list: [Macro], editing: UInt16?) -> [String] {
    let own = list.first { $0.id == editing }?.name.lowercased()
    return list.filter { $0.id != editing && $0.name.lowercased() != own }.map { $0.name }
}

/// Why a macro cannot be saved, nil when it can. `others` are the other macros' names.
func macroProblem(name: String, events: [MacroEvent], others: [String]) -> String? {
    let n = name.trimmingCharacters(in: .whitespaces)
    if n.isEmpty { return L("Введи имя", "Enter a name") }
    if name.utf16.count > macroMaxName { return L("Имя длиннее \(macroMaxName) символов", "Name is longer than \(macroMaxName) characters") }
    if others.contains(where: { $0.lowercased() == n.lowercased() }) { return L("Макрос с таким именем уже есть", "A macro with this name already exists") }
    if events.isEmpty { return L("Добавь хотя бы один шаг", "Add at least one step") }
    if events.count > macroMaxEvents { return L("Больше \(macroMaxEvents) шагов", "More than \(macroMaxEvents) steps") }
    return nil
}

// MARK: Macro text

let mouseButtonNames: [(mask: UInt8, ru: String, en: String)] = [
    (1, "левая", "left"), (2, "правая", "right"), (4, "средняя", "middle"), (8, "назад", "back"), (16, "вперёд", "forward")]

func macroModifierText(_ m: UInt8) -> String {
    (m & 0x11 != 0 ? "⌃" : "") + (m & 0x44 != 0 ? "⌥" : "") + (m & 0x22 != 0 ? "⇧" : "") + (m & 0x88 != 0 ? "⌘" : "")
}

func macroEventText(_ e: MacroEvent) -> String {
    func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }
    switch e {
    case .mouse(let down, let b):
        let name = mouseButtonNames.first { $0.mask == b }.map { L($0.ru, $0.en) } ?? "\(b)"
        return L("Мышь: \(name) кнопка ", "Mouse: \(name) button ") + (down ? L("вниз", "down") : L("вверх", "up"))
    case .key(let down, let u): return L("Клавиша ", "Key ") + hidName(u) + (down ? L(" нажата", " down") : L(" отпущена", " up"))
    case .modifier(let down, let m): return L("Модификатор ", "Modifier ") + macroModifierText(m) + (down ? L(" нажат", " down") : L(" отпущен", " up"))
    case .wheel(let up): return up ? L("Прокрутка вверх", "Scroll up") : L("Прокрутка вниз", "Scroll down")
    case .delay(let ms): return L("Пауза ", "Delay ") + "\(ms) " + L("мс", "ms")
    case .unknown(let b): return L("Записанный шаг", "Recorded step") + " (\(hex(b)))"
    }
}

/// Short one-line summary of a macro for lists: "↓ scroll · 40 ms".
func macroSummary(_ events: [MacroEvent]) -> String {
    var parts: [String] = []
    var i = 0
    while i < events.count {
        let e = events[i]
        let next = i + 1 < events.count ? events[i + 1] : nil
        switch (e, next) {
        case (.key(true, let u), .key(false, let v)?) where u == v: parts.append(hidName(u)); i += 2; continue
        case (.mouse(true, let b), .mouse(false, let c)?) where b == c:
            parts.append(L("клик", "click") + " " + (mouseButtonNames.first { $0.mask == b }.map { L($0.ru, $0.en) } ?? "\(b)")); i += 2; continue
        default: break
        }
        switch e {
        case .wheel(let up): parts.append(up ? "↑ " + L("прокрутка", "scroll") : "↓ " + L("прокрутка", "scroll"))
        case .delay(let ms): parts.append("\(ms) " + L("мс", "ms"))
        case .key(let down, let u): parts.append(hidName(u) + (down ? "↓" : "↑"))
        case .modifier(let down, let m): parts.append(macroModifierText(m) + (down ? "↓" : "↑"))
        case .mouse(let down, let b): parts.append((mouseButtonNames.first { $0.mask == b }.map { L($0.ru, $0.en) } ?? "\(b)") + (down ? "↓" : "↑"))
        case .unknown: parts.append("…")
        }
        i += 1
    }
    return parts.count > 6 ? parts[0..<6].joined(separator: " · ") + " …" : parts.joined(separator: " · ")
}

// MARK: Macro protocol

private func macroFrame(_ reg: UInt8, _ sub: UInt8, id: UInt16, _ rest: [UInt8] = []) -> [UInt8] {
    Dongle.frame(0x06, reg, sub, profile: UInt8(id & 0xFF), payload: [UInt8(id >> 8)] + rest)
}

private func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> ($0 * 8)) & 0xFF) } }

/// The only frames this app sends to the macro registers: Fusion's reads (81 count, 82 list, 83 size, 85 name,
/// 86 data) and writes (03 allocate, 04 delete, 05 name, 06 data). Anything else is refused here.
/// `tried` sees every attempt's error (the dropout retries' too), not just the last one.
private func macroSend(_ d: Dongle, _ f: [UInt8], timeout: TimeInterval = 3, accept: @escaping ([UInt8]) -> Bool,
                       tried: (HIDError) -> Void = { _ in }) -> Result<[UInt8], HIDError> {
    let known: Bool
    switch (f[1], f[2], f[3]) {
    case (6, 0x81, 1), (6, 0x82, 0x38), (6, 0x83, 6), (6, 0x85, 0x3A), (6, 0x03, 6), (6, 0x04, 2), (6, 0x05, 0x3A): known = true
    case (6, 0x86, 7...56), (6, 0x06, 7...56): known = true
    default: known = false
    }
    guard known else { return .failure(.badValue) }
    // Every macro frame can be sent twice: reads, chunk and name writes at an offset, allocate and delete of one id.
    return throughDropouts {
        let r = d.transact(f, timeout: timeout, accept: accept)
        if case .failure(let e) = r { tried(e) }
        return r
    }
}

/// A short "no link" (status 05, a radio dropout) must not end a multi-second save half way: `op`, which must be
/// safe to repeat, is tried again 4 times 0.25 s apart while it fails with .asleep.
func throughDropouts<T>(_ op: () -> Result<T, HIDError>) -> Result<T, HIDError> {
    var r = op()
    for _ in 0..<4 {
        guard case .failure(.asleep) = r else { break }
        Thread.sleep(forTimeInterval: 0.25)
        r = op()
    }
    return r
}

private func macroIDMatches(_ id: UInt16) -> ([UInt8]) -> Bool { { $0[6] == UInt8(id & 0xFF) && $0[7] == UInt8(id >> 8) } }

func listMacroIDs(_ d: Dongle) -> Result<[UInt16], HIDError> {
    let count: Int
    switch macroSend(d, Dongle.frame(6, 0x81, 1), accept: { $0[3] == 1 }) {
    case .failure(let e): return .failure(e)
    case .success(let r): count = Int(r[6]) | Int(r[7]) << 8
    }
    guard count > 0 else { return .success([]) }
    switch macroSend(d, Dongle.frame(6, 0x82, 0x38), accept: { $0[3] == 0x38 }) {
    case .failure(let e): return .failure(e)
    case .success(let r):
        var ids: [UInt16] = []
        var k = 12
        while k + 1 < 62 && ids.count < count {
            let id = UInt16(r[k]) | UInt16(r[k + 1]) << 8
            if id != 0 { ids.append(id) }
            k += 2
        }
        return .success(ids)
    }
}

/// Name and raw event bytes of one macro.
func readMacroRaw(_ d: Dongle, id: UInt16) -> Result<(name: String, data: [UInt8]), HIDError> {
    var nameBytes: [UInt8] = []
    switch macroSend(d, macroFrame(0x85, 0x3A, id: id), accept: macroIDMatches(id)) {
    case .failure(let e): return .failure(e)
    case .success(let h):
        let n = Int(h[10]) | Int(h[11]) << 8
        guard n <= 200 else { return .failure(.badValue) }
        nameBytes += h[12..<12 + min(n, 50)]
        var off = 50
        while off < n {
            let f = macroFrame(0x85, 0x3A, id: id, [UInt8(off & 0xFF), UInt8(off >> 8), 0, 0])
            switch macroSend(d, f, accept: { macroIDMatches(id)($0) && Int($0[8]) | Int($0[9]) << 8 == off }) {
            case .failure(let e): return .failure(e)
            case .success(let c): nameBytes += c[12..<12 + min(50, n - off)]
            }
            off += 50
        }
    }
    let size: Int
    switch macroSend(d, macroFrame(0x83, 6, id: id), accept: macroIDMatches(id)) {
    case .failure(let e): return .failure(e)
    case .success(let s): size = Int(s[8]) | Int(s[9]) << 8 | Int(s[10]) << 16 | Int(s[11]) << 24
    }
    guard size <= 8192 else { return .failure(.badValue) }
    var data: [UInt8] = []
    while data.count < size {
        let off = data.count, n = min(50, size - off), ob = le32(off)
        let f = macroFrame(0x86, UInt8(6 + n), id: id, ob)
        switch macroSend(d, f, accept: { macroIDMatches(id)($0) && Array($0[8...11]) == ob }) {
        case .failure(let e): return .failure(e)
        case .success(let c): data += c[12..<12 + n]
        }
    }
    return .success((decodeMacroName(nameBytes), data))
}

func listMacros(_ d: Dongle) -> Result<[Macro], HIDError> {
    switch listMacroIDs(d) {
    case .failure(let e): return .failure(e)
    case .success(let ids):
        var out: [Macro] = []
        for id in ids {
            switch readMacroRaw(d, id: id) {
            case .failure(.badValue):   // one odd macro must not hide the others (or its own Delete)
                out.append(Macro(id: id, name: L("Макрос \(id) (не читается)", "Macro \(id) (unreadable)"), events: [], unreadable: true))
            case .failure(let e): return .failure(e)
            case .success(let m): out.append(Macro(id: id, name: m.name, events: decodeMacro(m.data)))
            }
        }
        return .success(out)
    }
}

/// Delete `06 04 02`, up to 5 tries 50 ms apart like Fusion. A delete whose answer was lost is done all the
/// same, and a repeat of a finished delete gets no answer: after a failed try the list decides.
@discardableResult
func deleteMacroID(_ d: Dongle, id: UInt16) -> Bool {
    for _ in 0..<5 {
        if case .success = macroSend(d, macroFrame(0x04, 2, id: id), timeout: 1.5, accept: macroIDMatches(id)) { return true }
        if case .success(let ids) = listMacroIDs(d), !ids.contains(id) { return true }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return false
}

/// Id for a new macro: the first after the highest one in use, else the first gap, never one in use or
/// one a button points at; nil when 1...macroMaxID is full.
func newMacroID(ids: [UInt16], bound: [UInt16]) -> UInt16? {
    let taken = Set(ids).union(bound)
    let next = (ids.filter { $0 <= macroMaxID }.max() ?? 0) + 1   // an odd id from the mouse (0xFFFF) must not overflow
    return (next <= macroMaxID ? Array(next...macroMaxID) : []).first(where: { !taken.contains($0) })
        ?? (1...macroMaxID).first(where: { !taken.contains($0) })
}

/// One button bound to a macro: type 04 (run `count` times), 05 (while held) or 06 (toggle repeat).
struct MacroRef: Equatable {
    let profile: UInt8, button: UInt8, type: UInt8, id: UInt16, count: UInt8
}

/// Payload of the button write `04 01 06` that binds `ref`'s button to macro `id` in `ref`'s mode; the count
/// byte only for type 04, like the settings window's button write.
func macroBindPayload(_ ref: MacroRef, id: UInt16) -> [UInt8] {
    [ref.button, ref.type, UInt8(id & 0xFF), UInt8(id >> 8), ref.type == 4 ? ref.count : 0]
}

/// Buttons to move when macro `from` is saved again as `to`: every button bound to `from`, on every profile,
/// as (profile, payload) with its mode and count kept.
func macroRebindPlan(_ refs: [MacroRef], from: UInt16, to: UInt16) -> [(ref: MacroRef, profile: UInt8, payload: [UInt8])] {
    refs.filter { $0.id == from }.map { ($0, $0.profile, macroBindPayload($0, id: to)) }
}

/// Binds `ref`'s button to macro `id` and reads it back (type, id and, for type 04, the count).
func bindMacroButton(_ d: Dongle, _ ref: MacroRef, id: UInt16) -> Bool {
    let p = macroBindPayload(ref, id: id)
    // The rebind phase of a save runs through dropouts too (the write is the same each time).
    guard case .success(let r) = throughDropouts({
        d.write(0x04, 0x01, 0x06, profile: ref.profile, p).flatMap { _ in d.readButton(ref.button, profile: ref.profile) }
    }) else { return false }
    return r[8] == p[1] && r[9] == p[2] && r[10] == p[3] && (ref.type != 4 || r[11] == p[4])
}

/// What a successful save left: the macro under its id, and whether the old version of an edited macro could
/// not be deleted (it is bound to nothing then, so it never runs; the list shows it).
struct MacroSaved {
    let macro: Macro
    let oldLeft: Bool
}

/// Allocate (3 tries), data in 50-byte chunks, the name, then data and name read back and compared: Fusion's
/// write sequence for one fresh id. `progress` gets 0...0.8. `touched` turns true once an allocate may have reached
/// the mouse (answered, or its answer lost); while false nothing of `id` can be on the mouse.
private func writeMacroID(_ d: Dongle, id: UInt16, data: [UInt8], name: String, touched: inout Bool,
                          progress: ((Double) -> Void)?) -> Result<Void, HIDError> {
    let nameBytes = encodeMacroName(name)
    var allocated = false
    var lastErr = HIDError.allocateRefused
    for _ in 0..<3 {
        Thread.sleep(forTimeInterval: 0.2)
        // Not sent (.writeFailed): it never got there. Any other failed attempt may have, .asleep too (the link can
        // drop after the frame went out, before its answer), also one the dropout retries were made after. The
        // cleanup delete checks the list, so an allocate that never landed ends without a "copy may be left"
        // whenever the mouse answers that list.
        switch macroSend(d, macroFrame(0x03, 6, id: id, le32(data.count)), timeout: 1.5, accept: macroIDMatches(id),
                         tried: { if $0 != .writeFailed { touched = true } }) {
        case .success: allocated = true; touched = true
        case .failure(let e):
            lastErr = e == .noAnswer ? .allocateRefused : e   // no "fits" status: out of memory, or a lost answer
        }
        if allocated { break }
        Thread.sleep(forTimeInterval: 0.2)
    }
    guard allocated else { return .failure(lastErr) }
    var off = 0
    while off < data.count {
        let n = min(50, data.count - off), ob = le32(off)
        let f = macroFrame(0x06, UInt8(6 + n), id: id, ob + data[off..<off + n])
        if case .failure(let e) = macroSend(d, f, accept: { macroIDMatches(id)($0) && Array($0[8...11]) == ob }) { return .failure(e) }
        Thread.sleep(forTimeInterval: 0.05)
        off += n
        progress?(Double(off) / Double(data.count) * 0.6)
    }
    Thread.sleep(forTimeInterval: macroNameDelay)
    var noff = 0
    while noff < nameBytes.count {
        let n = min(50, nameBytes.count - noff)
        var rest: [UInt8] = [UInt8(noff & 0xFF), UInt8(noff >> 8), UInt8(nameBytes.count & 0xFF), UInt8(nameBytes.count >> 8)]
        rest += nameBytes[noff..<noff + n]
        let want = noff
        if case .failure(let e) = macroSend(d, macroFrame(0x05, 0x3A, id: id, rest),
                                            accept: { macroIDMatches(id)($0) && Int($0[8]) | Int($0[9]) << 8 == want }) { return .failure(e) }
        Thread.sleep(forTimeInterval: 0.2)
        noff += n
    }
    progress?(0.7)
    switch readMacroRaw(d, id: id) {
    case .failure(let e): return .failure(e)
    case .success(let back):
        guard back.data == data, back.name == name else { return .failure(.verifyFailed) }
    }
    progress?(0.8)
    return .success(())
}

/// Saves a macro, always under a new id (never one in use or one a button points at), so the version on the
/// mouse stays whole until the new one is written and read back. A failed write deletes only the new id
/// (bound to nothing). Editing a macro the mouse still has then moves every button bound to the old id, on
/// all profiles, to the new one (each read back) and deletes the old id last; a failed move puts the moved
/// buttons back and deletes the new id. `existing` is the caller's list, used for the name check only: the
/// ids in use and the bindings are read from the mouse here (Fusion may have changed them). `progress` gets 0...1.
func saveMacro(_ d: Dongle, _ m: Macro, existing: [Macro], progress: ((Double) -> Void)? = nil) -> Result<MacroSaved, HIDError> {
    guard d.link.trusted else { return .failure(.readOnly) }   // macros stay view-only on untested mice: no half-done save
    let others = macroNameOthers(existing, editing: m.id)
    guard macroProblem(name: m.name, events: m.events, others: others) == nil else { return .failure(.badValue) }
    // Read errors keep their text ("asleep" tells the user to wake the mouse); nothing is written yet. A reply
    // for another button (.badValue) would read "invalid value", which is about the user's input: no answer.
    let ids: [UInt16], refs: [MacroRef]
    switch listMacroIDs(d) { case .success(let v): ids = v; case .failure(let e): return .failure(e.readError) }
    switch macroRefs(d) { case .success(let v): refs = v; case .failure(let e): return .failure(e) }   // mapped there
    guard let id = newMacroID(ids: ids, bound: refs.map { $0.id }) else { return .failure(.macroNoFreeID) }
    let replacing = m.id != 0 && ids.contains(m.id)   // an edited macro that is gone meanwhile is saved as a new one
    let name = m.name.trimmingCharacters(in: .whitespaces)
    let data = encodeMacro(m.events)
    var touched = false
    if case .failure(let e) = writeMacroID(d, id: id, data: data, name: name, touched: &touched, progress: progress) {
        // A copy left behind carries the macro's name: say which one it is, or the list shows the name twice unexplained.
        // An allocate never sent (write failed), or a copy the cleanup confirmed gone: its own error says more (asleep...).
        guard !touched || deleteMacroID(d, id: id) else { return .failure(.macroCopyLeft(id)) }
        return .failure(replacing && e == .allocateRefused ? .macroNoRoom : e)   // both versions have to fit for a moment
    }
    let saved = Macro(id: id, name: name, events: decodeMacro(data))
    guard replacing else { progress?(1); return .success(MacroSaved(macro: saved, oldLeft: false)) }
    let plan = macroRebindPlan(refs, from: m.id, to: id)
    var moved: [MacroRef] = []
    for (i, step) in plan.enumerated() {
        if bindMacroButton(d, step.ref, id: id) {
            moved.append(step.ref)
            progress?(0.8 + 0.15 * Double(i + 1) / Double(plan.count))
            continue
        }
        // Back to the old id, every button tried (the failed one too: its write may have landed before the read-back failed).
        var undone = true
        for ref in moved + [step.ref] where !bindMacroButton(d, ref, id: m.id) { undone = false }
        guard undone else { return .failure(.macroBothCopies) }   // buttons on both ids: deleting either would strand some
        return .failure(deleteMacroID(d, id: id) ? .macroRebindFailed : .macroCopyLeft(id))
    }
    let oldGone = deleteMacroID(d, id: m.id)
    progress?(1)
    return .success(MacroSaved(macro: saved, oldLeft: !oldGone))
}

/// Factory action of every button. This app binds macros to 03, 04, 05 and 0B only, but Fusion may have
/// bound one to the left or right button too, and a delete resets those as well.
let factoryButtons: [UInt8: ButtonBinding] = [
    0x01: ButtonBinding(type: 1, a1: 1, a2: 0), 0x02: ButtonBinding(type: 1, a1: 2, a2: 0),
    0x03: ButtonBinding(type: 1, a1: 3, a2: 0), 0x04: ButtonBinding(type: 1, a1: 4, a2: 0),
    0x05: ButtonBinding(type: 1, a1: 5, a2: 0), 0x06: ButtonBinding(type: 1, a1: 4, a2: 0),
    0x07: ButtonBinding(type: 1, a1: 5, a2: 0), 0x0B: ButtonBinding(type: 9, a1: 3, a2: 0)]

/// Every button bound to a macro by type 04, 05 or 06, on every profile the mouse reports (the count is read
/// here, never taken from a cached copy that may be short). Read errors keep their text ("asleep" tells the
/// user to wake the mouse); a reply for another button is no answer, not the user's "invalid value".
func macroRefs(_ d: Dongle) -> Result<[MacroRef], HIDError> {
    let profiles: Int
    switch readProfileCount(d, exact: true) { case .success(let n): profiles = n; case .failure(let e): return .failure(e.readError) }
    var found: [MacroRef] = []
    for p in 1...max(profiles, 1) {
        for b in d.link.buttonIDs {
            switch d.readButton(b, profile: UInt8(p)) {
            case .failure(let e): return .failure(e.readError)
            case .success(let r):
                guard r[7] == b else { return .failure(.noAnswer) }
                if (4...6).contains(r[8]) {
                    found.append(MacroRef(profile: UInt8(p), button: b, type: r[8], id: UInt16(r[9]) | UInt16(r[10]) << 8, count: r[11]))
                }
            }
        }
    }
    return .success(found)
}

/// Resets the buttons bound to the macro on every profile to their factory action, then deletes the macro.
func deleteMacro(_ d: Dongle, id: UInt16) -> Result<Void, HIDError> {
    guard d.link.trusted else { return .failure(.readOnly) }   // the unbinds below would write before the delete is refused
    switch macroRefs(d) {
    case .failure(let e): return .failure(e)
    case .success(let refs):
        for ref in refs where ref.id == id {
            let (p, b) = (ref.profile, ref.button)
            let f = factoryButtons[b]!
            let reset = throughDropouts {
                d.write(0x04, 0x01, 0x06, profile: p, [b, f.type, f.a1, f.a2, 0]).flatMap { _ in d.readButton(b, profile: p) }
            }
            if case .failure(let e) = reset { return .failure(e) }
            guard case .success(let r) = reset,
                  ButtonBinding(type: r[8], a1: r[9], a2: r[10]) == f else { return .failure(.verifyFailed) }
        }
    }
    guard deleteMacroID(d, id: id) else { return .failure(.noAnswer) }
    let ids: [UInt16]
    switch listMacroIDs(d) { case .success(let v): ids = v; case .failure(let e): return .failure(e.readError) }
    return ids.contains(id) ? .failure(.verifyFailed) : .success(())
}

// Same functions under names the settings model's own methods do not shadow.
func saveMacroOnMouse(_ d: Dongle, _ m: Macro, existing: [Macro], progress: ((Double) -> Void)?) -> Result<MacroSaved, HIDError> {
    saveMacro(d, m, existing: existing, progress: progress)
}
func deleteMacroOnMouse(_ d: Dongle, id: UInt16) -> Result<Void, HIDError> { deleteMacro(d, id: id) }

// MARK: Macro CLI

/// Pure codec checks, no hardware: `--macro-selftest`.
func macroSelfTest() -> Bool {
    var failed = 0
    func check(_ ok: Bool, _ what: String) {
        if !ok { failed += 1 }
        print((ok ? "ok   " : "FAIL ") + what)
    }
    check(encodeMacro([.wheel(up: false), .delay(ms: 40)]) == [0x0b, 0xff, 0x0c, 0x28], "wheel down + 40 ms encodes to 0b ff 0c 28")
    check(decodeMacro([0x0b, 0x01, 0x0c, 0x28]) == [.wheel(up: true), .delay(ms: 40)], "0b 01 0c 28 decodes to wheel up + 40 ms")
    check(encodeMacro([.delay(ms: 0)]) == [0x0c, 0x00], "delay 0")
    check(encodeMacro([.delay(ms: 255)]) == [0x0c, 0xff], "delay 255")
    check(encodeMacro([.delay(ms: 256)]) == [0x0d, 0x00, 0x01], "delay 256")
    check(encodeMacro([.delay(ms: 65535)]) == [0x0d, 0xff, 0xff], "delay 65535")
    check(encodeMacro([.delay(ms: 70000)]) == [0x0d, 0xff, 0xff], "delay above the cap is clamped")
    for ms in [0, 1, 255, 256, 1000, 65535] { check(decodeMacro(encodeMacro([.delay(ms: ms)])) == [.delay(ms: ms)], "delay \(ms) round trip") }
    check(encodeMacro([.key(down: true, usage: 0x04)]) == [0x03, 0x04], "key down")
    check(encodeMacro([.key(down: false, usage: 0x04)]) == [0x04, 0x04], "key up")
    check(encodeMacro([.modifier(down: false, mask: 0x08)]) == [0x06, 0x08], "modifier up")
    check(encodeMacro([.modifier(down: true, mask: 0x08)]) == [0x05, 0x08], "modifier down")
    check(encodeMacro([.mouse(down: true, button: 16)]) == [0x01, 0x10], "mouse forward down")
    check(encodeMacro([.mouse(down: false, button: 1)]) == [0x02, 0x01], "mouse left up")
    let rec: [UInt8] = [0x21, 0x05, 0x00, 0xfb, 0xff, 0x0b, 0x01]
    check(decodeMacro(rec) == [.unknown([0x21, 0x05, 0x00, 0xfb, 0xff]), .wheel(up: true)], "tag 21 kept with its 5 bytes, wheel after it still decodes")
    check(decodeMacro([0x21, 0x05, 0x0b]) == [.unknown([0x21, 0x05]), .unknown([0x0b])], "a cut-off tag 21 keeps a 2-byte pair")
    check(encodeMacro(decodeMacro(rec)) == rec, "unknown steps re-encode to the same bytes")
    check(newMacroID(ids: [1, 2], bound: [1, 2]) == 3, "new macro id: next after the highest")
    check(newMacroID(ids: [1, 2], bound: [3]) == 4, "new macro id: skips an id a button still points at")
    check(newMacroID(ids: Array(1...19), bound: []) == nil, "new macro id: none when 1...19 are used")
    check(newMacroID(ids: [19], bound: [1]) == 2, "new macro id: first free gap after 19")
    check(newMacroID(ids: [1, 0xFFFF], bound: []) == 2, "new macro id: an odd id 0xFFFF from the mouse does not overflow")
    // Re-saving macro 3 as 7: every button on 3 moves, on any profile, keeping its mode and count; others stay.
    let refs = [MacroRef(profile: 1, button: 0x04, type: 5, id: 1, count: 0),
                MacroRef(profile: 2, button: 0x05, type: 4, id: 3, count: 9),
                MacroRef(profile: 6, button: 0x0B, type: 6, id: 3, count: 0),
                MacroRef(profile: 5, button: 0x04, type: 5, id: 3, count: 7),
                MacroRef(profile: 1, button: 0x05, type: 4, id: 0x0103, count: 2)]
    let plan = macroRebindPlan(refs, from: 3, to: 7)
    check(plan.map { $0.profile } == [2, 6, 5], "rebind plan: only the buttons on the old id, all profiles")
    check(plan.map { $0.payload } == [[0x05, 4, 7, 0, 9], [0x0B, 6, 7, 0, 0], [0x04, 5, 7, 0, 0]],
          "rebind plan: mode kept, count only for type 04, new id in the id bytes")
    check(macroRebindPlan(refs, from: 3, to: 0x0102).first?.payload == [0x05, 4, 0x02, 0x01, 9], "rebind plan: new id little-endian")
    check(macroRebindPlan(refs, from: 9, to: 7).isEmpty, "rebind plan: an unbound macro moves nothing")
    // DPI step table (settings, not macros, but pure too).
    func steps(_ active: Int, _ values: [Int], ys: [Int]? = nil) -> Settings {
        var s = Settings()
        s.dpi = dpiTable(active, values, ys ?? values)
        s.dpi += [UInt8](repeating: 0, count: 32 - s.dpi.count)
        return s
    }
    func ysOf(_ c: Change) -> [Int]? { if case .dpiSteps(_, _, _, let y) = c { return y } else { return nil } }
    // Fusion may store Y apart from X: an edit of the table keeps the Y of steps it does not change.
    let xy = steps(1, [400, 800, 1600], ys: [450, 850, 1650])
    check(ysOf(Change.dpiSteps(active: 2, values: [400, 800, 1600]).resolved(xy)) == [450, 850, 1650], "steps: making a step active keeps every Y")
    check(ysOf(Change.dpiSteps(active: nil, values: [400, 900, 1600]).resolved(xy)) == [450, 900, 1650], "steps: an edited step gets Y = X, the rest keep Y")
    check(ysOf(Change.dpiSteps(active: nil, values: [400, 1600], removed: 1).resolved(xy)) == [450, 1650], "steps: Y follows a step moved up by a removal")
    check(ysOf(Change.dpiSteps(active: nil, values: [400, 800, 1600, 2000]).resolved(xy)) == [450, 850, 1650, 2000], "steps: a new step gets Y = X")
    let resolvedXY = Change.dpiSteps(active: nil, values: [400, 1600], removed: 1).resolved(xy)
    check(ysOf(resolvedXY.resolved(steps(1, [400, 1600], ys: [450, 1650]))) == [450, 1650], "steps: a retry keeps the Y it resolved first")
    check(dpiTable(2, [400, 800], [450, 850]) == [2, 2, 1, 0x90, 0x01, 0xC2, 0x01, 2, 0x20, 0x03, 0x52, 0x03], "steps: table bytes (index, x lo/hi, y lo/hi)")
    func activeOf(_ c: Change) -> Int? { if case .dpiSteps(let a, _, _, _) = c { return a } else { return nil } }
    // Remove step 1 of [400, 800, 1600] while on step 3: the mouse stays on 1600, now step 2. A retry reads the
    // table the first try already wrote (on step 2) and must keep step 2, not shift again to 800.
    var removal = Change.dpiSteps(active: nil, values: [800, 1600], removed: 0)
    removal = removal.resolved(steps(3, [400, 800, 1600]))
    check(activeOf(removal) == 2, "steps: removing a step before the live one moves it up by one")
    removal = removal.resolved(steps(2, [800, 1600]))
    check(activeOf(removal) == 2, "steps: a retry after the table landed does not shift the step twice")
    check(activeOf(Change.dpiSteps(active: nil, values: [400, 800], removed: 2).resolved(steps(3, [400, 800, 1600]))) == 2,
          "steps: removing the live last step keeps the new last one")
    check(activeOf(Change.dpiSteps(active: nil, values: [400, 1600], removed: 1).resolved(steps(1, [400, 800, 1600]))) == 1,
          "steps: removing a step after the live one keeps it")
    check(keptStep(live: 2, count: 3, removed: 1) == 2, "steps: removing the live step keeps its number (the next one moves in)")
    var odd = steps(3, [400, 800])
    clampActiveStep(&odd)
    check(odd.activeStage == 2 && odd.activeOutOfRange, "steps: active step 3 of 2 (half-applied write) reads as step 2, marked")
    var fine = steps(2, [400, 800])
    clampActiveStep(&fine)
    check(fine.activeStage == 2 && !fine.activeOutOfRange, "steps: a valid active step is left alone")
    var zero = steps(0, [400, 800])
    clampActiveStep(&zero)
    check(zero.activeStage == 1 && zero.activeOutOfRange, "steps: active step 0 reads as step 1, marked")
    check(plan.map { macroBindPayload($0.ref, id: 3) } == [[0x05, 4, 3, 0, 9], [0x0B, 6, 3, 0, 0], [0x04, 5, 3, 0, 0]],
          "rebind rollback: the same buttons back on the old id")
    let move: [UInt8] = [0x08, 0x00, 0x05, 0xff, 0xfb, 0x0b, 0xff]
    check(decodeMacro(move) == [.unknown([0x08, 0x00, 0x05, 0xff, 0xfb]), .wheel(up: false)], "recorded mouse move keeps its 5 bytes")
    check(encodeMacro(decodeMacro(move)) == move, "mouse move re-encodes to the same bytes")
    check(decodeMacro([0x0b]) == [.unknown([0x0b])], "truncated tail does not crash")
    check(decodeMacro([0x0b, 0x02]) == [.unknown([0x0b, 0x02])], "wheel with another argument is kept as unknown")
    let name = "Прокрутка вниз"
    let nb = encodeMacroName(name)
    check(nb.count == 28 && nb[0] == 0x1f && nb[1] == 0x04, "Russian name is UTF-16LE")
    check(decodeMacroName(nb) == name, "Russian name round trip")
    check(decodeMacroName(encodeMacroName("scroll down") + [0, 0]) == "scroll down", "trailing NULs of the name are dropped")
    check(macroProblem(name: String(repeating: "я", count: 25), events: [.wheel(up: true)], others: []) == nil, "25-character name is allowed")
    check(macroProblem(name: String(repeating: "я", count: 26), events: [.wheel(up: true)], others: []) != nil, "26-character name is refused")
    check(macroProblem(name: "  ", events: [.wheel(up: true)], others: []) != nil, "empty name is refused")
    check(macroProblem(name: "A", events: [.wheel(up: true)], others: ["a"]) != nil, "duplicate name is refused")
    let twins = [Macro(id: 3, name: "Fire", events: []), Macro(id: 5, name: "fire", events: []), Macro(id: 6, name: "Jump", events: [])]
    check(macroNameOthers(twins, editing: 3) == ["Jump"], "editing a macro whose name a leftover copy shares keeps the name allowed")
    check(macroNameOthers(twins, editing: nil) == ["Fire", "fire", "Jump"], "a new macro may take no existing name")
    check(macroNameOthers(twins, editing: 6) == ["Fire", "fire"], "renaming onto a twin's name is still refused")
    check(macroProblem(name: "A", events: [], others: []) != nil, "no steps is refused")
    check(macroProblem(name: "A", events: [MacroEvent](repeating: .wheel(up: true), count: 1001), others: []) != nil, "1001 steps is refused")
    check(macroProblem(name: "A", events: [MacroEvent](repeating: .wheel(up: true), count: 1000), others: []) == nil, "1000 steps is allowed")
    let f = macroFrame(0x06, 8, id: 0x0102, le32(0x0a0b) + [0x0b, 0xff])
    check(f[6] == 0x02 && f[7] == 0x01 && f[8] == 0x0b && f[9] == 0x0a && f[12] == 0x0b, "macro id and offset land in frame bytes 6..11")
    print(failed == 0 ? "PASS" : "FAILED: \(failed)")
    return failed == 0
}

/// Self-test of the model table and its pure helpers (no hardware): `--model-selftest`.
// MARK: - Text dumps and diagnostics

/// The `--settings` text: the active profile's values and the global registers (no sleep/low power without a battery).
func settingsLines(_ s: Settings, _ link: Link) -> [String] {
    var out = ["profile \(s.profile), DPI \(s.activeDPI) (stage \(s.activeStage)/\(s.stageCount)), polling \(fmtPolling(s.polling)), LOD \(fmtLOD(s.lodTenths))"]
    out.append("motion sync \(s.motionSync), angle snap \(s.angleSnap), ripple \(s.ripple), debounce \(s.debounce) ms"
               + (link.hasBattery ? ", sleep \(s.sleepSeconds) s, low power \(s.lowPower)%" : ""))
    out.append("led effect \(s.ledEffect), brightness \(s.ledBrightness), speed \(s.ledSpeed), stage colour \(s.stageColor)")
    if let led = s.dongleLED { out.append("dongle LED \(led)") }
    return out
}

/// The `--profiles` text: every profile's buttons, DPI steps, lift-off and LED. `raw` (diagnostics) adds the
/// lift-off reply bytes as the mouse sent them.
func profileLines(_ d: Dongle, raw: Bool = false) -> Result<[String], HIDError> {
    var lines: [String] = []
    let active: UInt8, count: Int
    switch readActiveProfile(d) { case .success(let v): active = v; case .failure(let e): return .failure(e.readError) }
    switch readProfileCount(d) { case .success(let v): count = v; case .failure(let e): return .failure(e.readError) }
    lines.append("profiles on the mouse: \(count)")
    for n in UInt8(1)...UInt8(max(count, 1)) {
        let s: Settings
        switch readSettings(d, profile: n, buttons: true) { case .success(let v): s = v; case .failure(let e): return .failure(e.readError) }
        let btn = d.link.buttonIDs.map { id -> String in
            let b = s.buttons[id]!
            return String(format: "%02x: %02x %02x %02x", id, b.type, b.a1, b.a2)
        }.joined(separator: " | ")
        let steps = (0..<s.stageCount).map { i -> String in
            let o = 2 + i * 5
            return "\(Int(s.dpi[o + 1]) | Int(s.dpi[o + 2]) << 8)"
        }.joined(separator: ", ")
        var colours: [String] = []
        for st in UInt8(1)...UInt8(max(s.stageCount, 1)) {
            switch readStageColor(d, profile: n, stage: st) {
            case .success(let c): colours.append(String(format: "%02x%02x%02x", c[0], c[1], c[2]))
            case .failure: colours.append("------")   // a gap keeps the others in their place
            }
        }
        lines.append("profile \(n)\(n == active ? " (active)" : ""): buttons \(btn)")
        lines.append("   DPI steps [\(steps)] active step \(s.activeStage), LOD \(fmtLOD(s.lodTenths)), LED effect \(s.ledEffect) brightness \(s.ledBrightness) speed \(s.ledSpeed), stage colours \(colours.joined(separator: " "))")
        if raw { lines.append(String(format: "   lift-off raw %02x %02x", s.lodRaw.first ?? 0, s.lodRaw.last ?? 0)) }
    }
    return .success(lines)
}

/// The last `n` non-empty lines of a text.
func logTail(_ text: String, _ n: Int) -> [String] {
    Array(text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }.suffix(n))
}

/// What a user pastes into an issue: app and macOS versions, the mouse's answers (or why there are none), the log tail.
func diagnosticsText(header: [String], mouse: Result<[String], HIDError>, log: [String]) -> String {
    var out = header
    switch mouse {
    case .success(let lines): out += lines
    case .failure(let e): out.append("mouse: no answer (\(e.text))")
    }
    out.append("log (last \(log.count) lines):")
    out += log
    return out.joined(separator: "\n") + "\n"
}

func logFileURL() -> URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XliteMouseControl.log") }

/// Diagnostics of the connected mouse. Runs on the HID queue. Reads only; never the serial (01/8F).
func collectDiagnostics() -> String {
    let header = ["XliteMouseControl \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")",
                  "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"]
    let mouse = retrying(3) { withDongle(once: true) { d, _ -> Result<[String], HIDError> in
        let l = d.link
        var lines: [String] = []
        let kind = l.dongle.map { $0 == .k1 ? "1K" : $0 == .k8LED ? "8K" : "8K, no LED" }
        lines.append("connection: " + (kind.map { "dongle 3710:\(String(format: "%04x", l.linkPID)) (\($0))" } ?? "cable 3710:\(String(format: "%04x", l.linkPID))"))
        lines.append("mouse: \(String(format: "%04x", l.mousePID)) \(l.name), \(l.trusted ? "tested" : "untested"), untested-mice opt-in \(allowUntestedMice() ? "on" : "off")")
        if case .success(let f) = d.read(0x01, 0x07, 0x04), f.count >= 10 {
            lines.append("firmware 01/87: " + f[6..<10].map { String(format: "%02x", $0) }.joined(separator: " "))
        }
        switch readSettings(d) { case .success(let s): lines += settingsLines(s, l); case .failure(let e): lines.append("settings: \(e.text)") }
        switch profileLines(d, raw: true) { case .success(let p): lines += p; case .failure(let e): lines.append("profiles: \(e.text)") }
        return .success(lines)
    } }
    let log = (try? String(contentsOf: logFileURL(), encoding: .utf8)).map { logTail($0, 50) } ?? []
    return diagnosticsText(header: header, mouse: mouse, log: log)
}

/// The connected mouse for the About window: its name and how it is attached. Runs on the HID queue; nil if nothing answers.
func connectedMouseSummary() -> (name: String, dongle: Bool, pid: Int)? {
    if case .success(let r) = withDongle(once: true, { d, _ in .success((d.link.name, d.link.dongle != nil, d.link.linkPID)) }) { return r }
    return nil
}

func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

func modelSelfTest() -> Bool {
    var failed = 0
    func check(_ ok: Bool, _ what: String) {
        if !ok { failed += 1 }
        print((ok ? "ok   " : "FAIL ") + what)
    }
    check(mouseModels.count == 11 && Set(mouseModels.map { $0.pid }).count == 11, "11 models, unique PIDs")
    check(mouseModel(pid: 0x3401).map { ($0.name, $0.dpiMax, $0.dpiStep, $0.tested) } ?? ("", 0, 0, false) == ("Pulsar Xlite v4", 32000, 10, true), "Xlite v4 row")
    check(mouseModels.filter { $0.tested }.map { $0.pid } == [0x3401], "only the Xlite v4 is tested")
    check(mouseModels.allSatisfy { $0.dpiStep == ($0.dpiMax >= 30000 ? 10 : 50) && $0.liftOff == ($0.dpiMax >= 30000 ? .tenths : .mm) }, "step and lift-off follow DPI max")
    check(mouseModels.filter { !$0.hasBattery }.map { $0.pid } == [0x1401, 0x1402, 0x1403, 0x1404], "14xx have no battery")
    check(mouseModel(pid: 0x3404)?.buttonIDs == [1, 2, 3, 4, 5, 6, 7, 0x0B] && mouseModel(pid: 0x1404)?.buttonIDs == [1, 2, 3, 4, 5, 6, 7, 0x0B], "X2A: right buttons 6, 7")
    check(mouseModel(pid: 0x3401)?.buttonIDs == [1, 2, 3, 4, 5, 0x0B], "Xlite buttons unchanged")
    check(mouseModel(pid: 0x3414) == nil && mouseModel(pid: 0x5402) == nil, "v1.32 PID and dongle PID are not models")
    check(dongleKind(pid: 0x5402) == .k1 && dongleKind(pid: 0x5403) == .k8LED && dongleKind(pid: 0x5404) == .k8NoLED && dongleKind(pid: 0x3401) == nil, "dongle kinds")
    check(matchPIDs == [0x1401, 0x1402, 0x1403, 0x1404, 0x3401, 0x3402, 0x3403, 0x3404, 0x3409, 0x3410, 0x3413, 0x5402, 0x5403, 0x5404], "match list: cables, then dongles")
    check([0x3414, 0x3415, 0x3501, 0x5406, 0x5501, 0x7501, 0x9601].allSatisfy { !matchPIDs.contains($0) }, "v1.32 never matched")
    check(pollingRates(for: nil).map { $0.hz } == [125, 250, 500, 1000] && pollingRates(for: .k1).map { $0.hz } == [125, 250, 500, 1000], "1K and cable polling")
    check(pollingRates(for: .k8LED).map { $0.code } == [0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40] && pollingRates(for: .k8NoLED).count == 7, "8K polling")
    check(clampDPI(32004, max: 32000, step: 10) == 32000 && clampDPI(1234, max: 32000, step: 10) == 1230 && clampDPI(1235, max: 32000, step: 10) == 1240, "DPI clamp step 10")
    check(clampDPI(26030, max: 26000, step: 50) == 26000 && clampDPI(124, max: 26000, step: 50) == 100 && clampDPI(125, max: 26000, step: 50) == 150, "DPI clamp step 50")
    check(clampDPI(10, max: 32000, step: 10) == 50 && clampDPI(Int.max, max: 32000, step: 10) == 32000, "DPI clamp min 50, no overflow")
    check(encodeLOD(7, .tenths) == [0x02, 7] && encodeLOD(20, .tenths) == [0x02, 20] && encodeLOD(15, .tenths) == nil, "lift-off tenths encode")
    check(encodeLOD(10, .mm) == [0x01, 0x00] && encodeLOD(20, .mm) == [0x01, 0x01] && encodeLOD(7, .mm) == nil, "lift-off mm encode")
    var r = [UInt8](repeating: 0, count: 64); r[7] = 2; r[8] = 7
    check(decodeLOD(r, .tenths) == 7 && decodeLOD(r, .mm) == nil, "lift-off decode mode 2")
    r[7] = 0; check(decodeLOD(r, .mm) == 10 && decodeLOD(r, .tenths) == nil, "mm [7] 0 = 1 mm; the same reply on a tenths mouse is unknown, not 1 mm")
    r[7] = 1; check(decodeLOD(r, .mm) == 20, "mm [7] 1 = 2 mm")
    let cab = identify(linkPID: 0x1401, reportedPID: 0x9999)
    check(cab.wired && cab.model?.pid == 0x1401 && cab.mousePID == 0x1401 && !cab.hasBattery, "cable: model from the cable PID")
    let x2a = identify(linkPID: 0x5403, reportedPID: 0x3404)
    check(!x2a.wired && x2a.dongle == .k8LED && x2a.model?.pid == 0x3404 && !x2a.trusted && x2a.pollingRates.count == 7, "X2A V3 behind 5403")
    let unk = identify(linkPID: 0x5402, reportedPID: 0)
    check(unk.model == nil && unk.name == L("Pulsar (неизвестная модель)", "Pulsar (unknown model)") && !unk.canWrite(allowUntested: true), "unpaired dongle: unknown, never writable")
    check(identify(linkPID: 0x5402, reportedPID: 0x3414).model == nil, "a v1.32 mouse PID is unknown")
    check(identify(linkPID: 0x5402, reportedPID: 0x3401).canWrite(allowUntested: false) && !x2a.canWrite(allowUntested: false) && x2a.canWrite(allowUntested: true), "trust")
    let xl1 = identify(linkPID: 0x5402, reportedPID: 0x3401), xl8 = identify(linkPID: 0x5403, reportedPID: 0x3401)
    check(readRegisters(xl1) == [0x0881, 0x0883, 0x0885, 0x0888], "Xlite on 5402: battery, sleep, low power, no dongle LED")
    check(readRegisters(xl8) == [0x0881, 0x0883, 0x0885, 0x0888, 0x0889], "on 5403: dongle LED too")
    check(logTail("a\nb\n\nc\n", 2) == ["b", "c"], "log tail skips empty lines")
    let diag = diagnosticsText(header: ["app 9.9"], mouse: .failure(.asleep), log: ["l1"])
    check(diag.contains("app 9.9") && diag.contains(HIDError.asleep.text) && diag.contains("l1"), "diagnostics without an answering mouse")
    var w = Settings(); w.dpi = [1, 1, 1, 0x90, 0x01, 0x90, 0x01] + [UInt8](repeating: 0, count: 25); w.lodTenths = 10
    check(!settingsLines(w, identify(linkPID: 0x1401, reportedPID: 0)).joined().contains("sleep"), "no sleep line without battery")
    check(settingsLines(w, identify(linkPID: 0x3401, reportedPID: 0)).joined().contains("sleep"), "Xlite keeps its sleep line")
    check(factoryButtons[0x06] == ButtonBinding(type: 1, a1: 4, a2: 0) && factoryButtons[0x07] == ButtonBinding(type: 1, a1: 5, a2: 0), "X2A right buttons default to Back/Forward")
    check(pollingChoices(identify(linkPID: 0x3401, reportedPID: 0), current: 0x40) == [0x01, 0x02, 0x04, 0x08, 0x40], "8000 Hz from an 8K dongle stays shown on the cable")
    check(pollingChoices(xl8, current: 0x40) == [0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40], "8K list")
    check(pollingChoices(xl1, current: 0x08) == [0x01, 0x02, 0x04, 0x08], "1K list")
    check(readRegisters(identify(linkPID: 0x5404, reportedPID: 0x3413)).contains(0x0889) == false, "5404 has no LED")
    check(readRegisters(identify(linkPID: 0x1404, reportedPID: 0)).isEmpty, "14xx: no battery, sleep, low power, LED reads")
    check(readRegisters(identify(linkPID: 0x3401, reportedPID: 0)) == [0x0881, 0x0883, 0x0885, 0x0888], "Xlite cable unchanged")
    check(fmtLOD(0) == "?", "unknown lift-off shows ?")
    let tested = identify(linkPID: 0x5402, reportedPID: 0x3401), x2 = identify(linkPID: 0x5402, reportedPID: 0x3402)
    let lod = Dongle.frame(0x07, 0x02, 0x03, profile: 5, payload: [0x02, 20])
    check(writeVerdict(lod, x2, allowUntested: false) == .readOnly, "untested, toggle off: no write")
    check(writeVerdict(lod, x2, allowUntested: true) == nil && writeVerdict(lod, tested, allowUntested: false) == nil, "toggle on / tested: write")
    check(writeVerdict(Dongle.frame(0x06, 0x03, 0x06, profile: 3), x2, allowUntested: true) == .readOnly, "no macro writes on untested mice")
    check(writeVerdict(lod, unk, allowUntested: true) == .readOnly, "unknown model never written")
    check(writeVerdict(Dongle.frame(0x01, 0x0C, 0x01), tested, allowUntested: true) == .notSupported && writeVerdict(Dongle.frame(0x02, 0x05, 0x01), tested, allowUntested: true) == .notSupported, "no factory or profile reset")
    check(writeVerdict(Dongle.frame(0x01, 0x09, 0x02, payload: [0x40]), tested, allowUntested: false) == .notSupported, "8000 Hz refused on 5402")
    check(writeVerdict(Dongle.frame(0x01, 0x09, 0x02, payload: [0x40]), xl8, allowUntested: false) == nil, "8000 Hz on 5403")
    check(writeVerdict(Dongle.frame(0x08, 0x09, 0x02, profile: 1, payload: [1]), tested, allowUntested: false) == .notSupported && writeVerdict(Dongle.frame(0x08, 0x09, 0x02, profile: 1, payload: [1]), xl8, allowUntested: false) == nil, "dongle LED only on 5403")
    let w14 = identify(linkPID: 0x1401, reportedPID: 0)
    check(writeVerdict(Dongle.frame(0x08, 0x05, 0x03, payload: [60, 0]), w14, allowUntested: true) == .notSupported, "no sleep write without battery")
    check(writeVerdict(lod, w14, allowUntested: true) == .notSupported && writeVerdict(Dongle.frame(0x07, 0x02, 0x03, profile: 5, payload: [0x01, 0x01]), w14, allowUntested: true) == nil, "14xx lift-off only 1/2 mm")
    check(writeVerdict(Dongle.frame(0x04, 0x01, 0x06, profile: 5, payload: [0x06, 1, 4, 0, 0]), tested, allowUntested: false) == .notSupported && writeVerdict(Dongle.frame(0x04, 0x01, 0x06, profile: 5, payload: [0x06, 1, 4, 0, 0]), x2a, allowUntested: true) == nil, "button 6 only on X2A")
    check(writeVerdict(Dongle.frame(0x07, 0x82, 0x03, profile: 5), x2, allowUntested: false) == nil && writeVerdict(Dongle.frame(0x07, 0x82, 0x03, profile: 5), unk, allowUntested: false) == nil, "reads always pass")
    check(writeVerdict(Dongle.frame(0x04, 0x03, 0x03, payload: [20]), x2, allowUntested: true) == .notSupported && writeVerdict(Dongle.frame(0x04, 0x03, 0x03, payload: [15]), x2, allowUntested: true) == nil && writeVerdict(Dongle.frame(0x04, 0x03, 0x03, payload: [20]), tested, allowUntested: false) == nil, "debounce: Fusion's 0-15 on untested mice, Xlite keeps 0-20")
    // --pretend-model: a foreign encoding never reaches the real Xlite.
    let mm07 = Dongle.frame(0x07, 0x02, 0x03, profile: 5, payload: [0x01, 0x01])
    let realXlite = identify(linkPID: 0x5402, reportedPID: 0x3401)
    func pret(_ pm: Int) -> Link { applyPretend(realXlite, pm) }
    check(writeVerdict(lod, pret(0x3402), allowUntested: true) == nil, "pretend X2 V3: same encodings as the Xlite, may write")
    check(writeVerdict(mm07, pret(0x1401), allowUntested: true) == .notSupported && writeVerdict(lod, pret(0x1401), allowUntested: true) == .notSupported, "pretend 1401: no write at all")
    check(writeVerdict(Dongle.frame(0x04, 0x01, 0x06, profile: 5, payload: [0x06, 1, 4, 0, 0]), pret(0x3404), allowUntested: true) == .notSupported, "pretend 3404: other button set, no write")
    check(writeVerdict(lod, pret(0x3401), allowUntested: false) == nil, "pretending the Xlite itself is no restriction")
    // The pretend is for the Xlite only: another mouse that answers keeps its identity (and its gate).
    check(applyPretend(x2, 0x3401) == x2 && applyPretend(unk, 0x3401) == unk && applyPretend(x2a, 0x3402) == x2a && applyPretend(w14, 0x3401) == w14, "pretend is ignored on a mouse that is not the Xlite v4")
    check(!pretendApplies(to: x2, 0x3401) && !pretendApplies(to: unk, 0x3402) && pretendApplies(to: realXlite, 0x3402) && !pretendApplies(to: realXlite, nil), "pretendApplies: only the Xlite v4 pretends")
    check(pret(0x3402).realModel?.pid == 0x3401 && pret(0x3402).model?.pid == 0x3402 && realXlite.realModel == nil, "a pretended link keeps the real model")
    check(writeVerdict(lod, applyPretend(unk, 0x3402), allowUntested: true) == .readOnly && writeVerdict(lod, applyPretend(x2, 0x3401), allowUntested: false) == .readOnly, "pretend on a non-Xlite link: the gate stays closed")
    // Snapshots in a temp dir: newest of this PID wins, other PIDs and corrupt files are skipped.
    func snapP(_ n: UInt8) -> SnapshotProfile {
        SnapshotProfile(profile: n, active: 2, steps: [400, 800], stepsY: [400, 800], lodTenths: 10, ledEffect: 1, ledBrightness: 8,
                        stageColors: [[0, 255, 0], [255, 0, 0]], buttons: ["01": [1, 0, 0, 0], "02": [1, 0, 0, 0], "04": [1, 4, 0, 0], "06": [1, 4, 0, 0], "0b": [1, 0x10, 0, 0]])
    }
    func snap(_ pid: Int, _ t: TimeInterval) -> MouseSnapshot {
        MouseSnapshot(model: "Pulsar X2 V3", mousePID: pid, linkPID: 0x5402, date: Date(timeIntervalSince1970: t), activeProfile: 1, polling: 8,
                      angleSnap: false, ripple: false, motionSync: true, debounce: 3, sleepSeconds: 30, lowPower: 10, dongleLED: 1, profiles: [snapP(1), snapP(5)])
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xmc-selftest-\(getpid())")
    defer { try? FileManager.default.removeItem(at: dir) }
    let saved = [snap(0x3402, 1_700_000_000), snap(0x3402, 1_700_000_100), snap(0x3404, 1_700_000_200)].compactMap { saveSnapshot($0, in: dir) }
    try? "{".write(to: dir.appendingPathComponent("junk.json"), atomically: true, encoding: .utf8)
    check(saved.count == 3 && baselineSnapshot(mousePID: 0x3402, in: dir)?.date == Date(timeIntervalSince1970: 1_700_000_000), "baseline of this mouse is its oldest snapshot (taken before any change)")
    check(baselineSnapshot(mousePID: 0x3410, in: dir) == nil && baselineSnapshot(mousePID: 0x3402, in: dir.appendingPathComponent("none")) == nil, "no baseline for another mouse or in a missing dir")
    deleteBaseline(mousePID: 0x3402, in: dir)
    check(baselineSnapshot(mousePID: 0x3402, in: dir) == nil && baselineSnapshot(mousePID: 0x3404, in: dir) != nil, "a restore's delete clears this mouse's baseline only")
    let sx = snap(0x3402, 1_700_000_100)
    check((try? snapshotDecoder().decode(MouseSnapshot.self, from: snapshotEncoder().encode(sx))) == sx, "snapshot JSON round trip")
    let only5 = restoreChanges(sx, x2, onlyProfile: 5)
    func isButton(_ c: Change, _ ids: Set<UInt8>) -> Bool { if case .button(let id, _) = c { return ids.contains(id) } else { return false } }
    check(!only5.isEmpty && only5.allSatisfy { $0.profile == 5 } && !only5.contains { isButton($0.change, [1, 2]) } && !only5.contains { $0.change.isActiveProfile }, "restore one profile: that profile only, no 01/02, no globals")
    let all = restoreChanges(sx, x2, onlyProfile: nil)
    var lastActive: UInt8?
    if case .activeProfile(let n)? = all.last?.change { lastActive = n }
    check(lastActive == 1 && all.contains { $0.profile == nil } && !all.contains { isButton($0.change, [1, 2, 6]) }, "restore all: globals, the active profile last, no 01/02, no 06 on an Xlite-class mouse")
    func isPower(_ c: Change) -> Bool { switch c { case .sleep, .lowPower: return true; default: return false } }
    func isDongleLED(_ c: Change) -> Bool { if case .dongleLED = c { return true } else { return false } }
    check(all.contains { isPower($0.change) } && !all.contains { isDongleLED($0.change) }, "restore: sleep and low power with a battery, dongle LED only on 5403")
    check(!restoreChanges(sx, w14, onlyProfile: nil).contains { isPower($0.change) } && restoreChanges(sx, x2a, onlyProfile: nil).contains { isDongleLED($0.change) && $0.profile == nil } && restoreChanges(sx, x2a, onlyProfile: 5).contains { isButton($0.change, [6]) } == true, "restore: no power rows without a battery, dongle LED on 5403, button 6 on an X2A")
    // Restore writes only what differs (and the re-read lists what still does).
    func snapWith(_ base: MouseSnapshot, _ edit: (inout MouseSnapshot) -> Void) -> MouseSnapshot { var c = base; edit(&c); return c }
    let sameNow = sx
    check(restoreChanges(sx, x2, onlyProfile: nil, have: sameNow).isEmpty && restoreChanges(sx, x2, onlyProfile: 5, have: sameNow).isEmpty, "restore: nothing differs, nothing written")
    let changedNow = snapWith(sx) { c in
        c.polling = 1; c.activeProfile = 5
        c.profiles[1].lodTenths = 20; c.profiles[1].ledBrightness = 100
        c.profiles[1].buttons["04"] = [1, 5, 0, 0]
    }
    let diff5 = restoreChanges(sx, x2, onlyProfile: 5, have: changedNow)
    check(restoreLabels(diff5) == ["profile 5: lift-off", "profile 5: LED brightness", "profile 5: button 04"], "restore one profile: only the three items that differ")
    let diffAll = restoreChanges(sx, x2, onlyProfile: nil, have: changedNow)
    check(restoreLabels(diffAll) == ["profile 5: lift-off", "profile 5: LED brightness", "profile 5: button 04", "polling", "active profile"] && diffAll.last?.change.isActiveProfile == true && !diffAll.contains { $0.profile == 1 }, "restore all: untouched profile 1 and the equal globals are not written, the active profile only if it differs")
    // Dongle LED: written after the active profile (it lands on the baseline's profile), also when another profile was active.
    func indexOf(_ ch: [(profile: UInt8?, change: Change)], _ f: (Change) -> Bool) -> Int? { ch.firstIndex { f($0.change) } }
    let ledAfter = restoreChanges(sx, x2a, onlyProfile: nil, have: changedNow)
    check((indexOf(ledAfter) { $0.isActiveProfile } ?? 99) < (indexOf(ledAfter, isDongleLED) ?? -1), "restore: the active profile is restored before the dongle LED")
    check(indexOf(restoreChanges(sx, x2a, onlyProfile: nil, have: sameNow), isDongleLED) == nil, "restore: the dongle LED is not rewritten when nothing differs")
    // A baseline with a dongle LED is only fully checked on a connection that reads it.
    check(restoreUnchecked(sx, x2, onlyProfile: nil).count == 1 && restoreUnchecked(sx, x2a, onlyProfile: nil).isEmpty && restoreUnchecked(sx, x2, onlyProfile: 5).isEmpty
          && restoreUnchecked(snapWith(sx) { $0.dongleLED = nil }, x2, onlyProfile: nil).isEmpty, "restore: unchecked dongle LED keeps the baseline (cable or 5402 only)")
    // The window's edits are bound to the mouse they were made for, and a connection change drops them.
    do {
        let m = SettingsModel(queue: DispatchQueue(label: "xmc-selftest"))
        m.link = x2
        m.commit("a", profile: 1, delay: 60, .lod(10))
        m.link = x2a
        m.commit("b", profile: 1, delay: 60, .lod(20))
        check(m.pendingMice.compactMap { $0 }.sorted() == [0x3402, 0x3404], "window: a pending edit keeps the PID of the mouse it was made for")
        m.linkRead(x2a)
        check(m.pendingMice.count == 2, "window: the same connection keeps pending edits")
        m.linkRead(x2)
        check(m.pendingMice.isEmpty, "window: a connection change drops pending edits instead of sending them")
    }
    check(pendingFate(from: realXlite, to: identify(linkPID: 0x3401, reportedPID: 0)) == (true, false) && pendingFate(from: x2, to: x2a) == (false, true)
          && pendingFate(from: x2, to: x2) == (false, false) && pendingFate(from: nil, to: x2) == (false, false), "window: same mouse on another connection sends its edits, another mouse drops them")
    check(mouseExpected(nil, x2) && mouseExpected(0x3402, x2) && !mouseExpected(0x3404, x2) && mouseExpected(0x3401, realXlite), "expected mouse: nil accepts any, another mouse is refused")
    // withDongle falls through only to the same device: a failed body is final for another connection or another mouse.
    check(mayFallThrough(after: nil, linkPID: 0x5403, mousePID: nil) && mayFallThrough(after: (0x5402, 0x3401), linkPID: 0x5402, mousePID: nil)
          && mayFallThrough(after: (0x5402, 0x3401), linkPID: 0x5402, mousePID: 0x3401), "fall-through: nothing failed yet, or another instance of the same device")
    check(!mayFallThrough(after: (0x3402, 0x3402), linkPID: 0x3401, mousePID: nil) && !mayFallThrough(after: (0x5402, 0x3401), linkPID: 0x5403, mousePID: nil)
          && !mayFallThrough(after: (0x5402, 0x3401), linkPID: 0x5402, mousePID: 0x3402) && !mayFallThrough(after: (0x5402, 0x3401), linkPID: 0x3401, mousePID: 0x3401), "fall-through: no other mouse or connection after a body failed")
    check(!connectionChanged(from: nil, to: x2) && !connectionChanged(from: x2, to: x2) && connectionChanged(from: x2, to: x2a) && connectionChanged(from: realXlite, to: x2), "window: a mouse or connection change makes the cache stale")
    check(restoreChanges(sx, x2, onlyProfile: 5, have: snapWith(sx) { $0.profiles.removeAll { $0.profile == 5 } }).count == restoreChanges(sx, x2, onlyProfile: 5).count, "restore: a profile missing on the mouse is written whole")
    check(restoreChanges(sx, x2, onlyProfile: 5, have: snapWith(sx) { $0.profiles[1].buttons["04"] = [4, 1, 0, 9] }).count == 1 && restoreChanges(snapWith(sx) { $0.profiles[1].buttons["04"] = [4, 1, 0, 2] }, x2, onlyProfile: 5, have: snapWith(sx) { $0.profiles[1].buttons["04"] = [4, 1, 0, 9] }).count == 1, "restore: a button differs by type and arguments, the run count only for type 04")
    // Lift-off verified against the raw reply, never against a decode that fills gaps.
    check(lodVerified(raw: [2, 10], wrote: 10, .tenths) && !lodVerified(raw: [1, 10], wrote: 10, .tenths) && !lodVerified(raw: [0, 0], wrote: 10, .tenths) && !lodVerified(raw: [2, 20], wrote: 10, .tenths), "tenths: 1 mm taken only when the reply is mode 2, value 10")
    check(lodVerified(raw: [0, 0], wrote: 10, .mm) && lodVerified(raw: [1, 0], wrote: 20, .mm) && !lodVerified(raw: [1, 0], wrote: 10, .mm) && !lodVerified(raw: [7, 0], wrote: 10, .mm) && !lodVerified(raw: [2, 10], wrote: 7, .tenths), "mm replies, and a value the kind cannot write")
    // LED preferences are per mouse; the Xlite v4 keeps the plain keys.
    let suite = "xmc-selftest-\(getpid())", prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    prefs.register(defaults: ["colorByCharge": true])
    check(ledPrefKey("colorByCharge", mousePID: 0x3401) == "colorByCharge" && ledPrefKey("colorByCharge", mousePID: 0x3402) == "colorByCharge.3402", "LED pref keys: Xlite plain, others by PID")
    check(colorByChargeOn(mousePID: 0x3401, prefs) && !colorByChargeOn(mousePID: 0x3402, prefs), "colour by charge: the Xlite's registered default stays, another mouse starts off")
    rememberBrightness(.ledBrightness(40), profile: 5, global: true, mousePID: 0x3401, prefs)
    check(wantedBrightness(5, mousePID: 0x3401, prefs) == 40 && wantedBrightness(2, mousePID: 0x3401, prefs) == 40 && prefs.object(forKey: "ledBrightness.5") as? Int == 40, "Xlite brightness stays under its plain keys")
    check(wantedBrightness(5, mousePID: 0x3402, prefs) == nil && wantedBrightness(1, mousePID: 0x3404, prefs) == nil, "another mouse inherits no brightness from the Xlite")
    rememberBrightness(.ledBrightness(90), profile: 5, global: false, mousePID: 0x3402, prefs)
    setChargePainted(5, true, mousePID: 0x3402, prefs)
    check(wantedBrightness(5, mousePID: 0x3402, prefs) == 90 && wantedBrightness(5, mousePID: 0x3401, prefs) == 40 && chargePainted(mousePID: 0x3402, prefs) == [5] && chargePainted(mousePID: 0x3401, prefs).isEmpty, "brightness and charge paint are kept per mouse")
    forgetLED(profiles: [5], mousePID: 0x3402, prefs)
    check(wantedBrightness(5, mousePID: 0x3402, prefs) == nil && chargePainted(mousePID: 0x3402, prefs).isEmpty && wantedBrightness(5, mousePID: 0x3401, prefs) == 40, "a restore forgets this mouse's remembered LED, not the Xlite's")
    setColorByChargePref(true, mousePID: 0x3402, prefs)
    check(colorByChargeOn(mousePID: 0x3402, prefs) && !colorByChargeOn(mousePID: 0x3404, prefs), "colour by charge set for one mouse only")
    check(debounceChoices(tested).contains(20) && !debounceChoices(x2).contains(20) && debounceChoices(x2).max() == 15 && !debounceChoices(nil).contains(20), "debounce picker: 16-20 ms only for the Xlite")
    print(failed == 0 ? "PASS" : "FAILED: \(failed)")
    return failed == 0
}

func printMacro(_ m: Macro) {
    print("macro \(m.id) \"\(m.name)\" (\(encodeMacro(m.events).count) bytes, \(m.events.count) steps)")
    for e in m.events { print("   \(macroEventText(e))") }
}

/// `--macro-bind-test`: binds a throwaway macro to button 04 of profile 5 (never the active profile) in the three
/// modes, re-saves the macro while it is bound "run 3 times" (the id must move and the binding follow it, the old
/// id must be gone), restores the button to what it was, then deletes every macro the test left.
/// A test run cut short (the mouse fell asleep, the process was killed) can leave its "XB test" macro behind, which
/// blocks the next run's save of the same name: delete such leftovers first.
func deleteLeftoverTestMacros(_ d: Dongle) -> Bool {
    guard case .success(let found) = listMacros(d) else { print("cannot list macros"); return false }
    for old in found where old.name == "XB test" {
        guard case .success = deleteMacro(d, id: old.id) else { print("cannot delete the leftover test macro \(old.id)"); return false }
        print("deleted leftover test macro \(old.id)")
    }
    return true
}

func macroBindTest() -> Bool {
    let profile: UInt8 = 5, button: UInt8 = 0x04
    let r = withDongle(once: true) { d, name -> Result<Bool, HIDError> in
        print("mouse: \(name)")
        guard case .success(let active) = readActiveProfile(d), active != profile else { print("profile 5 is active or unreadable, not touching it"); return .success(false) }
        // First: a leftover bound to this button (a cut run) is unbound by its delete, and `before` must not name it.
        guard deleteLeftoverTestMacros(d) else { return .success(false) }
        guard case .success(let orig) = d.readButton(button, profile: profile), orig[7] == button else { return .failure(.noAnswer) }
        let before = [orig[8], orig[9], orig[10], orig[11]]
        print("profile \(profile) button 04 before: \(before.map { String(format: "%02x", $0) }.joined(separator: " "))")
        guard case .success(let existing) = listMacros(d) else { return .failure(.noAnswer) }
        guard case .success(let saved) = saveMacroOnMouse(d, Macro(id: 0, name: "XB test", events: [.wheel(up: false), .delay(ms: 10)]), existing: existing, progress: nil) else {
            print("could not create the test macro"); return .success(false)
        }
        let first = saved.macro.id
        print("test macro id \(first)")
        let lo = UInt8(first & 0xFF), hi = UInt8(first >> 8)
        var ok = true
        for (type, n) in [(UInt8(5), UInt8(0)), (6, 0), (4, 3)] {
            let want: [UInt8] = [type, lo, hi, n]
            guard case .success = d.write(0x04, 0x01, 0x06, profile: profile, [button] + want) else { print("write failed"); ok = false; break }
            guard case .success(let r) = d.readButton(button, profile: profile), r[7] == button else { ok = false; break }
            let got = [r[8], r[9], r[10], r[11]]
            let good = got == want
            print("bound \(want.map { String(format: "%02x", $0) }.joined(separator: " ")) -> read back \(got.map { String(format: "%02x", $0) }.joined(separator: " ")) \(good ? "ok" : "MISMATCH")")
            ok = ok && good
        }
        if ok, case .success(let list) = listMacros(d) {
            // Re-save while bound: new id, the binding follows it (mode and count kept), the old id is gone.
            var edit = saved.macro
            edit.events = [.wheel(up: false), .delay(ms: 20)]
            switch saveMacroOnMouse(d, edit, existing: list, progress: nil) {
            case .failure(let e): print("re-save failed: \(e.text)"); ok = false
            case .success(let again):
                let nid = again.macro.id
                let want: [UInt8] = [4, UInt8(nid & 0xFF), UInt8(nid >> 8), 3]
                var got: [UInt8] = []
                if case .success(let r) = d.readButton(button, profile: profile), r[7] == button { got = [r[8], r[9], r[10], r[11]] }
                let ids = (try? listMacroIDs(d).get()) ?? []
                let good = nid != first && got == want && !again.oldLeft && !ids.contains(first) && ids.contains(nid)
                print("re-saved: id \(first) -> \(nid), button reads \(got.map { String(format: "%02x", $0) }.joined(separator: " ")), ids \(ids.map { Int($0) }) \(good ? "ok" : "MISMATCH")")
                ok = ok && good
            }
        } else if ok {
            print("cannot list macros before the re-save"); ok = false   // the re-save path was not tested
        }
        // Restore what was there, even after a mismatch.
        let restored = d.write(0x04, 0x01, 0x06, profile: profile, [button] + before)
        var back: [UInt8] = []
        if case .success = restored, case .success(let r) = d.readButton(button, profile: profile) { back = [r[8], r[9], r[10], r[11]] }
        print("restored: \(back.map { String(format: "%02x", $0) }.joined(separator: " ")) \(back == before ? "ok" : "MISMATCH")")
        ok = ok && back == before
        // Every macro the test made (a failed re-save can leave both copies).
        guard case .success(let now) = listMacroIDs(d) else { print("cannot list macros"); return .success(false) }
        for id in now where !existing.contains(where: { $0.id == id }) {
            guard case .success = deleteMacro(d, id: id) else { print("delete \(id) failed"); return .success(false) }
        }
        guard case .success(let after) = listMacros(d) else { return .success(false) }
        print("after delete: ids \(after.map { Int($0.id) })")
        return .success(ok && after == existing)
    }
    switch r {
    case .success(let ok): print(ok ? "BIND TEST PASS" : "BIND TEST FAIL"); return ok
    case .failure(let e): print("error: \(e.text)"); return false
    }
}

/// `--macro-test-write`: a throwaway macro on the next free id: create, read back, save again with another
/// delay (it moves to a new id, the old one is deleted), read back, delete, list. Stops at the first mismatch
/// and still deletes every macro the test made.
func macroTestWrite() -> Bool {
    let r = withDongle(once: true) { d, name -> Result<Bool, HIDError> in
        print("mouse: \(name)")
        guard deleteLeftoverTestMacros(d) else { return .success(false) }
        guard case .success(let before) = listMacros(d) else { print("cannot list macros"); return .failure(.noAnswer) }
        print("before: ids \(before.map { Int($0.id) })")
        func cleanup() {
            guard case .success(let now) = listMacroIDs(d) else { print("cleanup: cannot list macros"); return }
            for id in now where !before.contains(where: { $0.id == id }) { print("cleanup: deleting \(id) -> \(deleteMacroID(d, id: id))") }
        }
        let test = Macro(id: 0, name: "XB test", events: [.wheel(up: false), .delay(ms: 10)])
        guard case .success(let saved) = saveMacro(d, test, existing: before) else {
            print("first save failed")
            // the failed save deleted its partial macro; make sure nothing of ours is left
            cleanup()
            if case .success(let now) = listMacros(d) { print("after failure: ids \(now.map { Int($0.id) })") }
            return .success(false)
        }
        let id = saved.macro.id
        print("saved id \(id) (name delay \(macroNameDelay) s)")
        guard case .success(let a) = listMacros(d), let got = a.first(where: { $0.id == id }) else { print("read back: not listed"); cleanup(); return .success(false) }
        print("read back 1: \"\(got.name)\" \(got.events.map(macroEventText))")
        var ok = got == saved.macro && got.events == test.events
        if !ok { print("MISMATCH after first save"); cleanup(); return .success(false) }
        var second = got
        second.events = [.wheel(up: false), .delay(ms: 20)]
        guard case .success(let again) = saveMacro(d, second, existing: a) else { print("second save failed"); cleanup(); return .success(false) }
        let id2 = again.macro.id
        print("saved again, id \(id) -> \(id2), old copy left: \(again.oldLeft)")
        ok = id2 != id && !again.oldLeft
        guard case .success(let b) = listMacros(d), let got2 = b.first(where: { $0.id == id2 }) else { print("read back 2: not listed"); cleanup(); return .success(false) }
        print("read back 2: \"\(got2.name)\" \(got2.events.map(macroEventText)), ids \(b.map { Int($0.id) })")
        ok = ok && got2.events == [.wheel(up: false), .delay(ms: 20)] && got2.name == "XB test" && !b.contains { $0.id == id }
        guard case .success = deleteMacro(d, id: id2) else { print("delete failed"); cleanup(); return .success(false) }
        guard case .success(let after) = listMacros(d) else { return .success(false) }
        print("after delete: ids \(after.map { Int($0.id) })")
        ok = ok && after == before
        return .success(ok)
    }
    switch r {
    case .success(let ok): print(ok ? "TEST WRITE PASS" : "TEST WRITE FAIL"); return ok
    case .failure(let e): print("error: \(e.text)"); return false
    }
}

// MARK: - Formatting

func fmtSleep(_ s: Int) -> String {
    let sec = L("с", "s"), min = L("мин", "min")
    return s < 60 ? "\(s) \(sec)" : (s % 60 == 0 ? "\(s / 60) \(min)" : "\(s / 60) \(min) \(s % 60) \(sec)")
}
func fmtLOD(_ t: UInt8) -> String {
    if t == 0 { return "?" }
    let mm = L("мм", "mm")
    if t % 10 == 0 { return "\(t / 10) \(mm)" }
    let v = String(format: "%.1f", Double(t) / 10)
    return (lang == .ru ? v.replacingOccurrences(of: ".", with: ",") : v) + " " + mm
}
func fmtPolling(_ c: UInt8) -> String { allPollingRates.first { $0.code == c }.map { "\($0.hz) \(L("Гц", "Hz"))" } ?? String(format: "0x%02x", c) }

// MARK: - CLI

func cli() -> Never {
    let args = CommandLine.arguments
    if args.contains("--macro-selftest") { exit(macroSelfTest() ? 0 : 1) }
    if args.contains("--model-selftest") { exit(modelSelfTest() ? 0 : 1) }
    if args.contains("--macros") {
        switch retrying(3, { withDongle { d, _ in listMacros(d) } }) {
        case .success(let list):
            print("macros on the mouse: \(list.count)")
            list.forEach(printMacro)
            exit(0)
        case .failure(let e): print("error: \(e.text)"); exit(1)
        }
    }
    if args.contains("--macro-bind-test") { exit(macroBindTest() ? 0 : 1) }
    if args.contains("--macro-test-write") {
        if args.contains("--slow") { macroNameDelay = 2 }
        exit(macroTestWrite() ? 0 : 1)
    }
    if args.contains("--once") {
        switch retrying(4, { withDongle(readBattery) }) {
        case .success(let b): print("\(b.name)" + (b.percent.map { ": \($0)%" } ?? "") + (b.charging ? " (charging)" : "")); exit(0)
        case .failure(let e): print("error: \(e.text)"); exit(1)
        }
    }
    if args.contains("--diagnostics") { print(collectDiagnostics(), terminator: ""); exit(0) }
    if args.contains("--settings") {
        switch retrying(4, { withDongle { d, _ in readSettings(d).map { ($0, d.link) } } }) {
        case .success(let (s, link)):
            settingsLines(s, link).forEach { print($0) }
            exit(0)
        case .failure(let e): print("error: \(e.text)"); exit(1)
        }
    }
    if args.contains("--profiles") {
        // All profiles: buttons, DPI steps, lift-off, LED (and the colour of every stage).
        let r = retrying(4) { withDongle { d, _ in profileLines(d) } }
        switch r {
        case .success(let lines): lines.forEach { print($0) }; exit(0)
        case .failure(let e): print("error: \(e.text)"); exit(1)
        }
    }
    if args.contains("--restore") {
        // --restore [--profile N]: write the baseline of this mouse back (one profile, or everything that differs).
        var only: UInt8? = nil
        if let pi = args.firstIndex(of: "--profile") {
            guard pi + 1 < args.count, let p = UInt8(args[pi + 1]), (1...6).contains(p) else { print("usage: --profile 1...6"); exit(2) }
            only = p
        }
        let r = retrying(3) { withDongle(once: true) { d, _ in restoreBaseline(d, onlyProfile: only) } }
        switch r {
        case .success(let failed?): print(failed.isEmpty ? "ok" : "still differs: " + failed.joined(separator: ", ")); exit(failed.isEmpty ? 0 : 1)
        case .success(nil): print("no baseline"); exit(1)
        case .failure(let e): print("error: \(e.text)"); exit(1)
        }
    }
    if let i = args.firstIndex(of: "--set"), i + 1 < args.count {
        // --set key=value [--profile N]: per-profile keys go to profile N (default: the active one).
        let kv = args[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
        guard kv.count == 2 else { print("usage: --set key=value"); exit(2) }
        var target: UInt8? = nil
        if let pi = args.firstIndex(of: "--profile") {
            guard pi + 1 < args.count, let p = UInt8(args[pi + 1]), (1...6).contains(p) else { print("usage: --profile 1...6"); exit(2) }
            target = p
        }
        // Numeric keys: a value that is not an integer (or does not fit) is refused, never written as 0.
        func num() -> Int { guard let n = Int(kv[1]) else { print("usage: --set \(kv[0])=int"); exit(2) }; return n }
        func byte() -> UInt8 { guard let b = UInt8(exactly: num()) else { print("usage: --set \(kv[0])=0...255"); exit(2) }; return b }
        let change: Change
        switch kv[0] {
        case "dpi": change = .dpi(num())
        case "polling": let n = num(); guard let c = allPollingRates.first(where: { $0.hz == n })?.code else { print("usage: --set polling=125|250|500|1000|2000|4000|8000"); exit(2) }; change = .polling(c)
        case "dongle_led": change = .dongleLED(byte())   // 1 connection status, 2 battery warning only
        case "lod": change = .lod(byte())              // tenths of a mm: 7, 10, 20
        case "angle_snap": change = .angleSnap(num() != 0)
        case "ripple": change = .ripple(num() != 0)
        case "motion_sync": change = .motionSync(num() != 0)
        case "debounce": change = .debounce(byte())
        case "sleep": change = .sleep(num())           // seconds
        case "low_power": change = .lowPower(byte())
        case "led": change = .ledEffect(byte())        // 0 off, 1 steady, 2 breathe
        case "led_brightness": change = .ledBrightness(byte())
        case "led_charge": let n = num(); change = .stageColor(n < 0 ? [255, 255, 255] : batteryColor(n))  // colour for n %, -1 = white
        case "active_profile": change = .activeProfile(byte())
        case "steps":   // active:dpi,dpi,... e.g. steps=2:400,800,1600
            let parts = kv[1].split(separator: ":").map(String.init)
            let raw = parts.count == 2 ? parts[1].split(separator: ",", omittingEmptySubsequences: false) : []
            let values = raw.compactMap { Int($0) }
            guard parts.count == 2, let a = Int(parts[0]), !raw.isEmpty, values.count == raw.count else {
                print("usage: steps=active:dpi,dpi"); exit(2)
            }
            change = .dpiSteps(active: a, values: values)
        case "button":  // id,type,a1,a2[,count] in hex, e.g. button=04,01,04,00; type 04 (run macro N times) needs the count
            let raw = kv[1].split(separator: ",", omittingEmptySubsequences: false)
            let v = raw.compactMap { UInt8($0, radix: 16) }
            guard v.count == raw.count, v.count == (v.count > 1 && v[1] == 4 ? 5 : 4), v.count == 4 || v[4] > 0 else {
                print("usage: button=id,type,a1,a2 (hex), type 04: button=id,04,lo,hi,count"); exit(2)
            }
            change = .button(v[0], ButtonBinding(type: v[1], a1: v[2], a2: v[3], a3: v.count == 5 ? v[4] : 0))
        default: print("unknown key"); exit(2)
        }
        var c = change
        switch retrying(3, { withDongle { d, _ in apply(&c, d, profile: target) } }) {
        case .success: print("ok"); exit(0)
        case .failure(let e): print("error: \(e.text)"); exit(1)
        }
    }
    print("usage: XliteMouseControl [--once | --settings | --profiles | --macros | --macro-selftest | --macro-test-write | --macro-bind-test | --set key=value [--profile N] | --restore [--profile N] | --settings-window]"); exit(2)
}

// MARK: - Button actions

/// One entry of the button action picker: the register triple (type, a1, a2) with its names.
struct ButtonAction {
    let id: String, ru: String, en: String
    let binding: ButtonBinding
    var title: String { L(ru, en) }
}

/// Picker groups, separated by dividers. Codes: pulsar-mouse-linux hid.py; the mouse click,
/// DPI and profile ones are confirmed by the factory profiles of this mouse.
let buttonActionGroups: [[ButtonAction]] = [
    [ButtonAction(id: "left", ru: "Левая кнопка", en: "Left click", binding: .init(type: 1, a1: 1, a2: 0)),
     ButtonAction(id: "right", ru: "Правая кнопка", en: "Right click", binding: .init(type: 1, a1: 2, a2: 0)),
     ButtonAction(id: "middle", ru: "Средняя кнопка", en: "Middle click", binding: .init(type: 1, a1: 3, a2: 0)),
     ButtonAction(id: "back", ru: "Назад", en: "Back", binding: .init(type: 1, a1: 4, a2: 0)),
     ButtonAction(id: "forward", ru: "Вперёд", en: "Forward", binding: .init(type: 1, a1: 5, a2: 0)),
     // Fusion GetFunctionID: scroll 03 01 / 03 FF, double-click 0E + button (left = 01).
     ButtonAction(id: "doubleClick", ru: "Двойной клик", en: "Double-click", binding: .init(type: 0x0e, a1: 1, a2: 0)),
     ButtonAction(id: "scrollUp", ru: "Прокрутка вверх", en: "Scroll up", binding: .init(type: 3, a1: 1, a2: 0)),
     ButtonAction(id: "scrollDown", ru: "Прокрутка вниз", en: "Scroll down", binding: .init(type: 3, a1: 0xff, a2: 0))],
    [ButtonAction(id: "dpiCycle", ru: "Переключить DPI по кругу", en: "Cycle DPI", binding: .init(type: 9, a1: 3, a2: 0)),
     ButtonAction(id: "dpiUp", ru: "DPI выше", en: "DPI up", binding: .init(type: 9, a1: 1, a2: 0)),
     ButtonAction(id: "dpiDown", ru: "DPI ниже", en: "DPI down", binding: .init(type: 9, a1: 2, a2: 0))],
    [ButtonAction(id: "profileNext", ru: "Профиль+ (след., по кругу)", en: "Profile+ (next, wraps around)", binding: .init(type: 8, a1: 3, a2: 0)),
     ButtonAction(id: "profilePrev", ru: "Профиль− (пред., по кругу)", en: "Profile− (previous, wraps around)", binding: .init(type: 8, a1: 4, a2: 0))],
    // Media: type 0d, HID consumer usage as a1 = low byte, a2 = high byte.
    [ButtonAction(id: "play", ru: "Пуск / пауза", en: "Play / Pause", binding: .init(type: 0x0d, a1: 0xcd, a2: 0)),
     ButtonAction(id: "next", ru: "Следующий трек", en: "Next track", binding: .init(type: 0x0d, a1: 0xb5, a2: 0)),
     ButtonAction(id: "prev", ru: "Предыдущий трек", en: "Previous track", binding: .init(type: 0x0d, a1: 0xb6, a2: 0)),
     ButtonAction(id: "volUp", ru: "Громкость выше", en: "Volume up", binding: .init(type: 0x0d, a1: 0xe9, a2: 0)),
     ButtonAction(id: "volDown", ru: "Громкость ниже", en: "Volume down", binding: .init(type: 0x0d, a1: 0xea, a2: 0)),
     ButtonAction(id: "mute", ru: "Без звука", en: "Mute", binding: .init(type: 0x0d, a1: 0xe2, a2: 0))],
    [ButtonAction(id: "disabled", ru: "Отключена", en: "Disabled", binding: .init(type: 0, a1: 0, a2: 0))],
]
let buttonActions = buttonActionGroups.flatMap { $0 }

/// Picker id of a stored binding: a table entry, "key" (type 02, any modifiers and key), "macro:type:id[:n]"
/// (Fusion types 04 run n times, 05 repeat while held, 06 toggle repeat: id lo, id hi [, count]) or "custom".
func actionID(_ b: ButtonBinding) -> String {
    if let a = buttonActions.first(where: { $0.binding == b }) { return a.id }
    if b.type == 2 { return "key" }
    if (4...6).contains(b.type) { return macroTag(b.type, Int(b.a1) | Int(b.a2) << 8, count: Int(b.a3)) }
    return "custom"
}

func macroTag(_ type: UInt8, _ id: Int, count: Int = 0) -> String { "macro:\(type):\(id)" + (type == 4 ? ":\(count)" : "") }

/// Mode wording of a macro binding: "repeat while held", "toggle repeat", "run 3 times".
func macroModeText(_ type: UInt8, count: Int = 0) -> String {
    switch type {
    case 4: return L("запуск \(count) раз", "run \(count) times")
    case 5: return L("пока зажата", "repeat while held")
    default: return L("по переключению", "toggle repeat")
    }
}

/// "scroll down — repeat while held"; the macro's number when its name is not known.
func macroText(_ b: ButtonBinding, names: [UInt16: String] = [:]) -> String {
    let id = UInt16(b.a1) | UInt16(b.a2) << 8
    return (names[id] ?? L("Макрос", "Macro") + " \(id)") + " — " + macroModeText(b.type, count: Int(b.a3))
}

func customText(_ b: ButtonBinding) -> String {
    L("Другое", "Custom") + String(format: " (%02x %02x %02x)", b.type, b.a1, b.a2)
}

/// macOS virtual key code (ANSI layout) -> HID keyboard usage.
let hidFromKeyCode: [UInt16: UInt8] = {
    var m: [UInt16: UInt8] = [:]
    let letters: [(UInt16, Character)] = [(0, "a"), (11, "b"), (8, "c"), (2, "d"), (14, "e"), (3, "f"), (5, "g"), (4, "h"),
        (34, "i"), (38, "j"), (40, "k"), (37, "l"), (46, "m"), (45, "n"), (31, "o"), (35, "p"), (12, "q"), (15, "r"),
        (1, "s"), (17, "t"), (32, "u"), (9, "v"), (13, "w"), (7, "x"), (16, "y"), (6, "z")]
    for (code, ch) in letters { m[code] = 0x04 + UInt8(ch.asciiValue! - 97) }
    // 1 2 3 4 5 6 7 8 9 0
    for (i, code) in ([18, 19, 20, 21, 23, 22, 26, 28, 25, 29] as [UInt16]).enumerated() { m[code] = 0x1e + UInt8(i) }
    // F1 ... F12
    for (i, code) in ([122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111] as [UInt16]).enumerated() { m[code] = 0x3a + UInt8(i) }
    let others: [UInt16: UInt8] = [36: 0x28, 53: 0x29, 51: 0x2a, 48: 0x2b, 49: 0x2c, 27: 0x2d, 24: 0x2e, 33: 0x2f, 30: 0x30,
        42: 0x31, 41: 0x33, 39: 0x34, 50: 0x35, 43: 0x36, 47: 0x37, 44: 0x38, 117: 0x4c, 115: 0x4a, 119: 0x4d, 116: 0x4b,
        121: 0x4e, 124: 0x4f, 123: 0x50, 125: 0x51, 126: 0x52, 76: 0x28]
    m.merge(others) { a, _ in a }
    return m
}()

/// HID usage -> text of the key on a Mac keyboard.
func hidName(_ u: UInt8) -> String {
    switch u {
    case 0x04...0x1d: return String(UnicodeScalar(UInt8(65) + (u - 0x04)))
    case 0x1e...0x26: return String(u - 0x1e + 1)
    case 0x27: return "0"
    case 0x3a...0x45: return "F\(u - 0x3a + 1)"
    default:
        let names: [UInt8: String] = [0x28: "↩", 0x29: "⎋", 0x2a: "⌫", 0x2b: "⇥", 0x2c: L("Пробел", "Space"), 0x2d: "-", 0x2e: "=",
            0x2f: "[", 0x30: "]", 0x31: "\\", 0x33: ";", 0x34: "'", 0x35: "`", 0x36: ",", 0x37: ".", 0x38: "/",
            0x49: "Ins", 0x4a: "↖", 0x4b: "⇞", 0x4c: "⌦", 0x4d: "↘", 0x4e: "⇟", 0x4f: "→", 0x50: "←", 0x51: "↓", 0x52: "↑"]
        return names[u] ?? String(format: "0x%02x", u)
    }
}

/// Modifier bitmask (ctrl 01, shift 02, alt 04, gui 08, right-hand 10/20/40/80) as ⌃⌥⇧⌘.
func shortcutText(_ b: ButtonBinding) -> String {
    let m = b.a1
    return (m & 0x11 != 0 ? "⌃" : "") + (m & 0x44 != 0 ? "⌥" : "") + (m & 0x22 != 0 ? "⇧" : "") + (m & 0x88 != 0 ? "⌘" : "") + hidName(b.a2)
}

func hidModifiers(_ f: NSEvent.ModifierFlags) -> UInt8 {
    (f.contains(.control) ? 0x01 : 0) | (f.contains(.shift) ? 0x02 : 0) | (f.contains(.option) ? 0x04 : 0) | (f.contains(.command) ? 0x08 : 0)
}

/// Brightness the user chose for a profile (the mouse resets it after sleep); falls back to
/// the app-wide last choice.
/// A TextField(value:format:) hands its value to the binding on every keystroke (macOS 27, twice on focus too) and once
/// more, synchronously, when editing ends. A click on a button does not take the focus: end editing before an action
/// that reads or reshapes the same data.
func endTextEditing() { NSApp.keyWindow?.makeFirstResponder(nil) }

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
    @Published var notice: String?                    // result of a restore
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
        if notice == HIDError.mouseChanged.text { notice = nil }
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
                case .success(nil): done([L("нет сохранённых настроек", "no saved settings")], nil)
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
        macros.contains { $0.id != mac.id && $0.name == mac.name } ? mac.name + L(" №\(mac.id)", " #\(mac.id)") : mac.name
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

    /// A write of this window was refused because another mouse answers: say so, forget the old mouse's data, read the new one.
    private func mouseChangedRefusal() {
        notice = HIDError.mouseChanged.text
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
                self.error = L("Эту клавишу нельзя назначить", "This key cannot be assigned")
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
                        self.macroNotice = L("Сохранено, но старую копию (№\(macro.id)) удалить не удалось: она ни к чему не привязана, её можно удалить из списка.",
                                             "Saved, but the old copy (#\(macro.id)) could not be deleted: it is not bound to anything and can be deleted from the list.")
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

// MARK: - Settings window views

/// Liquid Glass panel on macOS 26+, a regular material on older systems.
struct PanelBackground: ViewModifier {
    var radius: CGFloat = 20
    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

/// Glass button (prominent = tinted) or its bordered fallback.
struct GlassButton: ViewModifier {
    var prominent = false
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            if prominent { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
        }
    }
}

struct Card<Content: View>: View {
    let title: String
    var trailing: AnyView? = nil
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if let trailing { trailing }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(PanelBackground())
    }
}

/// Label on the left, control on the right.
struct Row<Content: View>: View {
    let label: String
    var detail: String? = nil
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                if let detail { Text(detail).font(.caption).foregroundColor(.secondary) }
            }
            Spacer(minLength: 12)
            content
        }
        .frame(minHeight: 26)
    }
}

/// Calm blue/indigo/teal wash behind the glass (the icon's blue): a 3x3 mesh gradient on macOS 15+,
/// a linear gradient before; deep and desaturated in dark mode, pastel in light mode.
struct WindowBackground: View {
    @Environment(\.colorScheme) private var scheme

    private var palette: [Color] {
        let rows: [[Double]] = scheme == .dark
            ? [[0.05, 0.10, 0.22], [0.08, 0.15, 0.33], [0.12, 0.11, 0.31],
               [0.06, 0.14, 0.30], [0.10, 0.23, 0.41], [0.15, 0.17, 0.39],
               [0.04, 0.12, 0.23], [0.06, 0.21, 0.33], [0.10, 0.15, 0.29]]
            : [[0.80, 0.89, 1.00], [0.76, 0.86, 1.00], [0.85, 0.84, 1.00],
               [0.78, 0.90, 1.00], [0.70, 0.86, 0.98], [0.81, 0.83, 0.98],
               [0.83, 0.93, 0.99], [0.74, 0.92, 0.96], [0.82, 0.87, 0.99]]
        return rows.map { Color(red: $0[0], green: $0[1], blue: $0[2]) }
    }

    var body: some View {
        ZStack {
            gradient
            // Two large blurred blobs give the glass something to refract.
            GeometryReader { g in
                Circle().fill(scheme == .dark ? Color.teal.opacity(0.22) : Color.cyan.opacity(0.30))
                    .frame(width: g.size.width * 0.45).blur(radius: 90)
                    .position(x: g.size.width * 0.82, y: g.size.height * 0.88)
                Circle().fill(scheme == .dark ? Color.indigo.opacity(0.30) : Color.purple.opacity(0.16))
                    .frame(width: g.size.width * 0.40).blur(radius: 90)
                    .position(x: g.size.width * 0.12, y: g.size.height * 0.10)
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder private var gradient: some View {
        if #available(macOS 15, *) {
            Rectangle().fill(MeshGradient(width: 3, height: 3,
                points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.55, 0.45], [1, 0.5], [0, 1], [0.5, 1], [1, 1]],
                colors: palette))
        } else {
            LinearGradient(colors: [palette[0], palette[4], palette[8]], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

/// The "i" next to an untested mouse's notice: the full explanation in a popover.
struct UntestedInfoButton: View {
    @State private var shown = false
    var body: some View {
        Button { shown.toggle() } label: { Image(systemName: "info.circle") }
            .buttonStyle(.borderless)
            .help(L("Подробнее", "Details"))
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Fusion использует те же команды, но изменение всё равно может пойти не так. Приложение сначала сохранит текущие настройки, и их можно будет вернуть кнопкой \"Вернуть сохранённые настройки\".",
                           "Fusion uses the same commands, but a change could still go wrong. The app saves your current settings first, so you can restore them with \"Restore saved settings\"."))
                    Text(L("Работает? Отправьте диагностику из окна \"О программе\".", "Works for you? Send diagnostics from the About window."))
                        .foregroundColor(.secondary)
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 320, alignment: .leading)
                .padding(16)
            }
    }
}

struct SettingsView: View {
    @ObservedObject var m: SettingsModel
    @State private var showMacros = CommandLine.arguments.contains("--macros-sheet")   // test aid: open the sheet at launch

    private let buttonRows: [(id: UInt8, ru: String, en: String)] = [
        (0x03, "Нажатие колеса", "Wheel click"), (0x04, "Боковая задняя", "Side rear"),
        (0x05, "Боковая передняя", "Side front"),
        (0x06, "Правая боковая задняя", "Right side rear"), (0x07, "Правая боковая передняя", "Right side front"),
        (0x0B, "Кнопка DPI", "DPI button"),
    ]

    var body: some View {
        ZStack {
            WindowBackground()
            content
        }
        .frame(minWidth: 1000, idealWidth: 1020, minHeight: 420, idealHeight: 600)
        .sheet(isPresented: $showMacros) {
            // The shortcut recorder's app-wide key monitor would take the sheet's typing: stop it first.
            MacrosSheet(m: m, close: { showMacros = false }).onAppear { m.stopRecording() }
        }
    }

    private var content: some View {
        GeometryReader { g in
        ScrollView(.vertical) {
            VStack(spacing: 16) {
                topBar
                if let e = m.error { banner(e) }
                if m.loadedOK, let l = m.link, m.viewOnly {
                    if let model = l.model {
                        infoBanner(L("\(model.name) ещё не проверялась с этим приложением: настройки только для просмотра.",
                                     "\(model.name) hasn't been tested with this app yet: settings are view-only."),
                                   button: (L("Понимаю риски, разрешить изменения", "I understand the risks, allow changes"), { m.allowUntested = true }),
                                   details: true)
                    } else {
                        infoBanner(L("Модель мыши не распознана, настройки только для просмотра", "Unknown mouse model, settings are view-only"))
                    }
                }
                if let n = m.notice { infoBanner(n) }
                if m.loadedOK, let s = m.current {
                    HStack(alignment: .top, spacing: 16) {
                        buttonsCard(s).frame(minWidth: 330, maxWidth: .infinity)
                        dpiCard(s).frame(width: 258)
                        globalCard.frame(width: 258)
                    }
                    .disabled(!m.canWrite)
                    ledStrip(s).disabled(!m.canWrite)
                } else if m.loading {
                    ProgressView().padding(40)
                }
            }
            .padding(20)
            .background(GeometryReader { p in Color.clear.preference(key: ContentHeightKey.self, value: p.size.height) })
            .frame(minHeight: g.size.height)
        }
        .onPreferenceChange(ContentHeightKey.self) { h in m.overflow = max(0, h - g.size.height) }
        }
    }

    // MARK: Top bar: mouse, profile chips

    private var topBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(m.battery?.name ?? m.mouseName ?? "Pulsar").font(.title3.weight(.semibold))
                HStack(spacing: 14) {
                    if let b = m.battery {
                        if let pct = b.percent {
                            Label("\(pct) %" + (b.charging ? " · " + L("заряжается", "charging") : ""),
                                  systemImage: b.charging ? "bolt.fill" : "battery.100")
                        }
                    }
                    if !m.connection.isEmpty { Label(m.connection, systemImage: m.battery?.wired == true ? "cable.connector" : "dot.radiowaves.left.and.right") }
                }
                .font(.callout).foregroundColor(.secondary)
                if m.link?.model?.tested == false && !m.viewOnly {   // consent given: the banner is gone, the hint stays small
                    HStack(spacing: 4) {
                        Text(L("Непроверенная мышь: диагностика в окне \"О программе\"", "Untested mouse: send diagnostics from About"))
                            .font(.caption).foregroundColor(.secondary)
                        UntestedInfoButton()
                    }
                }
            }
            if m.loading { ProgressView().controlSize(.small) }
            Spacer(minLength: 16)
            if m.active != 0 && m.selected != m.active {
                Button(L("Сделать активным", "Make active")) { m.makeActive() }
                    .modifier(GlassButton(prominent: true))
                    .disabled(!m.canWrite)
            }
            if m.link?.model?.tested == false && m.hasSnapshot {
                Button(L("Вернуть сохранённые настройки", "Restore saved settings")) {
                    m.notice = nil
                    m.restore { failed, err in
                        if let err { m.notice = err.text }
                        else if let f = failed, !f.isEmpty { m.notice = L("Не вернулось: ", "Still differs: ") + f.joined(separator: ", ") }
                        else { m.notice = L("Настройки восстановлены", "Settings restored") }
                    }
                }
                .modifier(GlassButton())
                .disabled(!m.canWrite)
            }
            Button { m.stopRecording(); showMacros = true } label: { Label(L("Макросы…", "Macros…"), systemImage: "list.bullet.rectangle") }
                .modifier(GlassButton())
                .disabled(m.loadedOK == false)
            Text(L("Профиль", "Profile")).foregroundColor(.secondary)
            chipRow
        }
    }

    @ViewBuilder private var chipRow: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 8) { chipButtons }
        } else {
            chipButtons
        }
    }

    private var chipButtons: some View {
        HStack(spacing: 6) {
            ForEach(1...max(1, m.globals.profileCount), id: \.self) { i in
                let n = UInt8(i)
                Button { m.select(n) } label: {
                    HStack(spacing: 5) {
                        Text("\(i)").font(.body.weight(.medium)).monospacedDigit()
                        if n == m.active {
                            Image(systemName: "circle.fill").font(.system(size: 6)).foregroundColor(m.selected == n ? .white : .green)
                        }
                    }
                    .frame(minWidth: 22)
                }
                .modifier(GlassButton(prominent: n == m.selected))
                .help(n == m.active ? L("Активный профиль", "Active profile") : L("Профиль", "Profile") + " \(i)")
            }
        }
    }

    /// A remark in the banner's look, with no Retry: the mouse answered, the window is just view-only.
    private func infoBanner(_ text: String, button: (title: String, action: () -> Void)? = nil, details: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundColor(.yellow)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            if details { UntestedInfoButton() }
            Spacer()
            if let button { Button(button.title, action: button.action).modifier(GlassButton()) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PanelBackground(radius: 16))
    }

    private func banner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(L("Повторить", "Retry")) { m.error = nil; m.reload(keepSelected: true) }.modifier(GlassButton())
            // Nothing loaded yet: closing the banner would leave an empty window with no way to retry.
            if m.loadedOK { Button { m.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PanelBackground(radius: 16))
    }

    // MARK: Buttons

    private func buttonsCard(_ s: Settings) -> some View {
        Card(title: L("Кнопки", "Buttons")) {
            VStack(spacing: 8) {
                ForEach(Array([(UInt8(1), L("Левая кнопка", "Left button")), (2, L("Правая кнопка", "Right button"))].enumerated()), id: \.offset) { _, r in
                    Row(label: r.1) {
                        Label(L("Не меняется", "Fixed"), systemImage: "lock.fill").font(.callout).foregroundColor(.secondary)
                    }
                    if r.0 == 1 { Divider() }
                }
                ForEach(Array(buttonRows.filter { (m.link?.buttonIDs ?? [0x01, 0x02, 0x03, 0x04, 0x05, 0x0B]).contains($0.id) }.enumerated()), id: \.offset) { _, r in
                    Divider()
                    buttonRow(r.id, L(r.ru, r.en), s.buttons[r.id] ?? ButtonBinding(type: 0, a1: 0, a2: 0))
                }
            }
        }
    }

    private func buttonRow(_ id: UInt8, _ name: String, _ b: ButtonBinding) -> some View {
        let macroNames = Dictionary(m.macros.map { ($0.id, m.macroLabel($0)) }, uniquingKeysWith: { a, _ in a })
        let runID = m.pendingRun[id]
        let sel = m.pendingKey.contains(id) ? "key" : runID.map { "runN:\($0)" } ?? actionID(b)
        let isMacro = sel.hasPrefix("macro:")
        // A list whose re-read failed may name a macro that is gone; during a save or delete a pick would be queued
        // behind it and could bind an id it moves or deletes.
        let listed = m.macrosLoaded && !m.macroBusy ? m.macros : []
        return VStack(spacing: 6) {
            Row(label: name) {
                Picker("", selection: Binding(get: { sel }, set: { m.chooseAction(id, $0) })) {
                    ForEach(Array(buttonActionGroups.enumerated()), id: \.offset) { gi, group in
                        if gi > 0 { Divider() }
                        ForEach(group, id: \.id) { Text($0.title).tag($0.id) }
                    }
                    Divider()
                    Text(L("Клавиша или сочетание", "Keyboard shortcut")).tag("key")
                    if !listed.isEmpty {
                        Divider()
                        ForEach(listed, id: \.id) { mac in
                            Text("\(m.macroLabel(mac)) — " + macroModeText(5)).tag(macroTag(5, Int(mac.id)))
                            Text("\(m.macroLabel(mac)) — " + macroModeText(6)).tag(macroTag(6, Int(mac.id)))
                            Text("\(m.macroLabel(mac)) — " + L("запуск N раз…", "run N times…")).tag("runN:\(mac.id)")
                        }
                    }
                    // A binding to a macro that is not in the list above (deleted, unread) or a count of its own.
                    if isMacro && !(listed.contains { macroTag(5, Int($0.id)) == sel || macroTag(6, Int($0.id)) == sel }) {
                        Text(macroText(b, names: macroNames)).tag(sel)
                    }
                    // A "run N times" still waiting for Assign while the list is not shown: the picker needs its tag.
                    if let rid = runID, sel == "runN:\(rid)", !listed.contains(where: { $0.id == rid }) {
                        Text((macroNames[rid] ?? L("Макрос", "Macro") + " \(rid)") + " — " + L("запуск N раз…", "run N times…")).tag(sel)
                    }
                    if sel == "custom" { Text(customText(b)).tag("custom") }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            if sel == "key" {
                HStack(spacing: 10) {
                    Spacer()
                    Text(m.recording == id ? L("Нажми сочетание…", "Press a shortcut…")
                         : (b.type == 2 && !m.pendingKey.contains(id) ? shortcutText(b) : L("Не задано", "Not set")))
                        .font(.system(.body, design: .rounded).weight(.medium))
                        .foregroundColor(m.recording == id || m.pendingKey.contains(id) ? .secondary : .primary)
                    Button(m.recording == id ? L("Отмена", "Cancel") : L("Записать…", "Record…")) { m.toggleRecording(id) }
                        .modifier(GlassButton(prominent: m.recording == id))
                }
            }
            if let mid = runID ?? (b.type == 4 && isMacro ? UInt16(b.a1) | UInt16(b.a2) << 8 : nil) {
                let count = Binding(get: { m.runCount[id] ?? max(Int(b.a3), 1) }, set: { m.runCount[id] = min(max($0, 1), 255) })
                HStack(spacing: 10) {
                    Spacer()
                    Text(L("Раз за нажатие", "Times per press"))
                    Text("\(count.wrappedValue)").monospacedDigit().frame(minWidth: 28, alignment: .trailing)
                    Stepper("", value: count, in: 1...255).labelsHidden()
                    Button(L("Назначить", "Assign")) { m.chooseAction(id, macroTag(4, Int(mid), count: count.wrappedValue)) }
                        .modifier(GlassButton(prominent: runID != nil))
                        .disabled(m.macroBusy)   // a save or delete may move or remove this id
                }
            }
        }
    }

    // MARK: DPI, lift-off, LED

    private func dpiCard(_ s: Settings) -> some View {
        let steps = s.steps
        return Card(title: L("Ступени DPI", "DPI steps")) {
            VStack(spacing: 8) {
                ForEach(Array(steps.enumerated()), id: \.offset) { i, v in
                    HStack(spacing: 8) {
                        Button { endTextEditing(); m.setSteps(m.current?.steps ?? steps, active: i + 1) } label: {
                            Image(systemName: s.activeStage == i + 1 ? "largecircle.fill.circle" : "circle").font(.title3)
                        }
                        .buttonStyle(.borderless)
                        .foregroundColor(s.activeStage == i + 1 ? .accentColor : .secondary)
                        .help(L("Сделать ступень активной", "Make this step active"))
                        Text("\(L("Ступень", "Step")) \(i + 1)").lineLimit(1).fixedSize()
                        Spacer(minLength: 4)
                        // Rows are keyed by position: a value committed after the table or the profile changed would land
                        // in another step or profile, so it is dropped (the actions above end editing first).
                        // The setter runs on every keystroke: the write waits for a pause in typing (each keystroke
                        // replaces it), Return sends it at once, and the step actions send the table with it right away.
                        TextField("", value: Binding(get: { v }, set: { if m.selected == s.profile && m.current?.steps == steps { setStep(steps, i, $0, delay: 1.5) } }),
                                  format: .number.grouping(.never))
                            .onSubmit { m.flushPending() }
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                            .textFieldStyle(.roundedBorder)
                        Stepper("", value: Binding(get: { v }, set: { setStep(steps, i, $0, delay: 0.5) }),
                                in: dpiMin...m.dpiMax, step: 100)
                            .labelsHidden()
                        Button { m.removeStep(i, of: steps.count) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .disabled(steps.count <= 1)
                            .help(L("Убрать ступень", "Remove step"))
                    }
                    if i < steps.count - 1 { Divider() }
                }
                if steps.count < 6 {
                    HStack {
                        Button { m.addStep() } label: { Label(L("Добавить ступень", "Add step"), systemImage: "plus") }
                            .modifier(GlassButton())
                        Spacer()
                    }
                    .padding(.top, 2)
                }
                Divider()
                Row(label: L("Высота отрыва", "Lift-off distance")) {
                    Picker("", selection: m.profileValue(\.lodTenths, 10, key: "lod", { Change.lod($0) })) {
                        ForEach(m.liftOffOptions(current: s.lodTenths), id: \.self) { Text(fmtLOD($0)).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
            }
        }
    }

    private func setStep(_ steps: [Int], _ i: Int, _ raw: Int, delay: TimeInterval) {
        var v = steps
        v[i] = clampDPI(raw, max: m.dpiMax, step: m.dpiStep)   // clamped first: no overflow
        guard v != steps else { return }   // the field also hands back the shown value (on focus, editing end): no write
        m.setSteps(v, active: nil, delay: delay)
    }

    private func ledStrip(_ s: Settings) -> some View {
        let names = [L("Выкл.", "Off"), L("Горит", "Steady"), L("Дышит", "Breathing")]
        let effect = m.profileValue(\.ledEffect, 0, key: "led", { Change.ledEffect($0) })
        let brightness = Binding<Double>(
            get: { Double(s.ledBrightness) / 255 * 100 },
            set: { pct in
                let raw = UInt8(min(max((pct * 2.55).rounded(), 1), 255))
                m.profileValue(\.ledBrightness, 0, key: "bright", delay: 0.4, { Change.ledBrightness($0) }).wrappedValue = raw
            })
        return HStack(spacing: 18) {
            Text(L("Подсветка", "LED")).font(.headline)
            Picker("", selection: effect) {
                ForEach(0..<3, id: \.self) { Text(names[$0]).tag(UInt8($0)) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
            if s.ledEffect != 0 {
                Text(L("Яркость", "Brightness"))
                Slider(value: brightness, in: 0...100).frame(minWidth: 120)
                Text("\(Int(brightness.wrappedValue.rounded())) %").monospacedDigit().frame(width: 44, alignment: .trailing)
            }
            Spacer(minLength: 12)
            if m.link?.hasBattery ?? true {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(L("Цвет по заряду", "Colour shows charge"))
                    Text(L("Для активного профиля", "For the active profile")).font(.caption).foregroundColor(.secondary)
                }
                Toggle("", isOn: Binding(get: { m.colorByCharge }, set: { m.setColorByCharge($0) }))
                    .labelsHidden().toggleStyle(.switch)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PanelBackground())
    }

    // MARK: All profiles

    private var globalCard: some View {
        let g = m.globals
        func menuList(_ base: [Int], _ cur: Int) -> [Int] { base.contains(cur) ? base : (base + [cur]).sorted() }
        return Card(title: L("Все профили", "All profiles")) {
            VStack(spacing: 8) {
                Row(label: L("Частота опроса", "Polling rate")) {
                    Picker("", selection: m.globalValue(\.polling, key: "polling", { Change.polling($0) })) {
                        ForEach(m.link.map { pollingChoices($0, current: g.polling) } ?? pollingRates(for: nil).map { $0.code }, id: \.self) { Text(fmtPolling($0)).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                Divider()
                if m.link?.dongle == .k8LED, let led = g.dongleLED {
                    Row(label: L("Индикатор донгла", "Dongle LED")) {
                        Picker("", selection: Binding(get: { led }, set: { v in
                            m.globals.dongleLED = v
                            m.commit("global.dongleled", profile: m.selected, .dongleLED(v))
                        })) {
                            ForEach(menuList([1, 2], Int(led)), id: \.self) { v in
                                Text(v == 1 ? L("Состояние связи", "Connection status") : v == 2 ? L("Только низкий заряд", "Battery warning only") : String(format: "0x%02x", v)).tag(UInt8(v))
                            }
                        }.labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                    Divider()
                }
                Row(label: "Motion sync") { Toggle("", isOn: m.globalValue(\.motionSync, key: "msync", { Change.motionSync($0) })).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row(label: "Angle snapping") { Toggle("", isOn: m.globalValue(\.angleSnap, key: "snap", { Change.angleSnap($0) })).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row(label: "Ripple control") { Toggle("", isOn: m.globalValue(\.ripple, key: "ripple", { Change.ripple($0) })).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row(label: "Debounce") {
                    Picker("", selection: m.globalValue(\.debounce, key: "debounce", { Change.debounce($0) })) {
                        ForEach(menuList(debounceChoices(m.link), Int(g.debounce)), id: \.self) { Text("\($0) \(L("мс", "ms"))").tag(UInt8($0)) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                if m.link?.hasBattery ?? true {
                Divider()
                Row(label: L("Сон через", "Sleep after")) {
                    Picker("", selection: m.globalValue(\.sleepSeconds, key: "sleep", { Change.sleep($0) })) {
                        ForEach(menuList([30, 60, 120, 180, 300, 600, 900], g.sleepSeconds), id: \.self) { Text(fmtSleep($0)).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                Divider()
                Row(label: L("Экономия при", "Power saving at")) {
                    Picker("", selection: m.globalValue(\.lowPower, key: "lowpower", { Change.lowPower($0) })) {
                        ForEach(menuList([5, 10, 15, 20, 25, 30], Int(g.lowPower)), id: \.self) { Text("\($0) %").tag(UInt8($0)) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                }
            }
        }
    }
}

// MARK: - Macros sheet and editor

/// One row of the editor: an event with a stable identity for selection.
struct MacroStep: Identifiable, Equatable {
    let id = UUID()
    var event: MacroEvent
}

/// What the key recorder of the editor is waiting for.
enum MacroRecordMode { case press, down, up }

/// Lets the glass panel show through the list (macOS 13+; older systems keep the list's own background).
struct HiddenListBackground: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 13, *) { content.scrollContentBackground(.hidden) } else { content }
    }
}

struct MacrosSheet: View {
    @ObservedObject var m: SettingsModel
    var close: () -> Void

    private enum Mode: Equatable { case list, new, edit(Macro) }
    @State private var mode = Mode.list
    @State private var toDelete: Macro?
    @State private var deleteError: String?

    var body: some View {
        Group {
            switch mode {
            case .list: list
            case .new: MacroEditor(m: m, original: nil, close: { mode = .list })
            case .edit(let macro): MacroEditor(m: m, original: macro, close: { mode = .list })
            }
        }
        .frame(width: 640, height: 560)
        .background(WindowBackground())
        .confirmationDialog(L("Удалить макрос?", "Delete this macro?"), isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
                            presenting: toDelete) { macro in
            Button(L("Удалить", "Delete"), role: .destructive) {
                m.deleteMacro(id: macro.id) { r in if case .failure(let e) = r { deleteError = e.text } }
            }
            Button(L("Отмена", "Cancel"), role: .cancel) {}
        } message: { macro in
            Text(L("Макрос \"\(macro.name)\" будет удалён с мыши, а кнопки с ним вернутся к обычному действию во всех профилях.",
                   "Macro \"\(macro.name)\" will be removed from the mouse, and buttons using it go back to their normal action on all profiles."))
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L("Макросы", "Macros")).font(.title2.weight(.semibold))
                if m.macrosLoading || m.macroBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("Новый макрос", "New macro")) { mode = .new }
                    .modifier(GlassButton(prominent: true))
                    .disabled(m.macroBusy || !m.macrosLoaded || !m.macrosWritable)
                Button(L("Готово", "Done")) { close() }.modifier(GlassButton())
                    .disabled(m.macroBusy)   // a delete still running reports its error in this sheet
            }
            if !m.macrosWritable {
                Text(L("Макросы непроверенных мышей пока только для просмотра", "Macros on untested mice are view-only for now"))
                    .font(.callout).foregroundColor(.secondary)
            }
            if let e = deleteError ?? m.macroError {
                HStack(spacing: 10) {
                    Text(e).font(.callout).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                    if m.macroError != nil && !m.macrosLoaded {   // the list could not be read: the rows below are stale
                        Button(L("Повторить", "Retry")) { deleteError = nil; m.loadMacros() }.modifier(GlassButton())
                            .disabled(m.macrosLoading || m.macroBusy)
                    }
                }
            } else if let n = m.macroNotice {
                Text(n).font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(spacing: 0) {
                    if m.macros.isEmpty {
                        Text(m.macrosLoaded ? L("На мыши нет макросов", "No macros on the mouse") : L("Читаю мышь…", "Reading the mouse…"))
                            .foregroundColor(.secondary).frame(maxWidth: .infinity).padding(30)
                    }
                    ForEach(Array(m.macros.enumerated()), id: \.element.id) { i, macro in
                        if i > 0 { Divider() }
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(macro.name).font(.body.weight(.medium)).lineLimit(1)
                                Text(macroSummary(macro.events)).font(.caption).foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            // Two macros of one name (a copy a failed save left): the number tells them apart, as the messages name it.
                            let twin = m.macros.contains { $0.id != macro.id && $0.name == macro.name }
                            Text((twin ? L("№\(macro.id) · ", "#\(macro.id) · ") : "") + L("\(macro.events.count) шагов", "\(macro.events.count) steps"))
                                .font(.caption).foregroundColor(.secondary)
                            Button(L("Изменить", "Edit")) { deleteError = nil; mode = .edit(macro) }.modifier(GlassButton())
                                .disabled(macro.unreadable || !m.macrosWritable)
                            Button { deleteError = nil; toDelete = macro } label: { Image(systemName: "trash") }
                                .modifier(GlassButton())
                                .disabled(!m.macrosWritable)
                                .help(L("Удалить", "Delete"))
                        }
                        .padding(.vertical, 8).padding(.horizontal, 12)
                        .disabled(m.macroBusy || !m.macrosLoaded)   // a list whose re-read failed: the macro may have moved or gone
                    }
                }
            }
            .modifier(PanelBackground(radius: 16))
        }
        .padding(20)
    }
}

struct MacroEditor: View {
    @ObservedObject var m: SettingsModel
    let original: Macro?
    var close: () -> Void

    @State private var name: String
    @State private var steps: [MacroStep]
    @State private var selection = Set<UUID>()
    @State private var repeatN = 2
    @State private var recording: MacroRecordMode?
    @State private var monitor: Any?
    @State private var saving = false
    @State private var progress = 0.0
    @State private var saveError: String?

    init(m: SettingsModel, original: Macro?, close: @escaping () -> Void) {
        self.m = m
        self.original = original
        self.close = close
        _name = State(initialValue: original?.name ?? "")
        _steps = State(initialValue: (original?.events ?? []).map { MacroStep(event: $0) })
    }

    private var problem: String? {
        let others = macroNameOthers(m.nameCheckMacros(editing: original?.id), editing: original?.id)
        return macroProblem(name: name, events: steps.map { $0.event }, others: others)
    }
    /// Name problems show under the field; "no steps" is only shown by the disabled button.
    private var nameProblem: String? {
        guard !name.isEmpty || original != nil else { return nil }
        let others = macroNameOthers(m.nameCheckMacros(editing: original?.id), editing: original?.id)
        return macroProblem(name: name, events: [.wheel(up: true)], others: others)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(original == nil ? L("Новый макрос", "New macro") : L("Макрос", "Macro")).font(.title2.weight(.semibold))
                Spacer()
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L("Имя", "Name"))
                    TextField(L("Например, прокрутка", "For example, scroll"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .disabled(saving)
                    Text("\(name.utf16.count) / \(macroMaxName)").font(.caption).monospacedDigit()
                        .foregroundColor(name.utf16.count > macroMaxName ? .red : .secondary)
                }
                if let p = nameProblem { Text(p).font(.caption).foregroundColor(.red) }
            }
            toolbar
            List(selection: $selection) {
                ForEach(steps) { step in
                    stepRow(step)
                }
            }
            .listStyle(.inset)
            .modifier(HiddenListBackground())
            .modifier(PanelBackground(radius: 12))
            .frame(minHeight: 200)
            .disabled(saving)
            HStack {
                Text(L("\(steps.count) / \(macroMaxEvents) шагов", "\(steps.count) / \(macroMaxEvents) steps"))
                    .font(.callout).monospacedDigit().foregroundColor(steps.count > macroMaxEvents ? .red : .secondary)
                Spacer()
                Stepper(value: $repeatN, in: 2...100) { Text("×\(repeatN)").monospacedDigit() }.fixedSize()
                Button(L("Повторить выделенное", "Repeat selection")) { repeatSelection() }
                    .modifier(GlassButton())
                    .disabled(selection.isEmpty || saving)
            }
            if let e = saveError { Text(e).font(.callout).foregroundColor(.red).fixedSize(horizontal: false, vertical: true) }
            if saving { ProgressView(value: progress) }
            HStack {
                if recording != nil {
                    Text(L("Нажми клавишу или сочетание (Esc отменяет)…", "Press a key or shortcut (Esc cancels)…")).foregroundColor(.secondary)
                } else if let p = problem, nameProblem == nil {
                    Text(p).font(.callout).foregroundColor(.secondary)
                }
                Spacer()
                Button(L("Отмена", "Cancel")) { stopRecording(); close() }.modifier(GlassButton()).disabled(saving)
                Button(L("Сохранить на мышь", "Save to mouse")) { save() }
                    .modifier(GlassButton(prominent: true))
                    .disabled(problem != nil || saving)
            }
        }
        .padding(20)
        .onDisappear { stopRecording() }
    }

    // MARK: Rows

    @ViewBuilder private func stepRow(_ step: MacroStep) -> some View {
        HStack(spacing: 8) {
            switch step.event {
            case .delay(let ms):
                let id = step.id
                Image(systemName: "clock").foregroundColor(.secondary).frame(width: 18)
                Text(L("Пауза", "Delay"))
                Spacer()
                TextField("", value: Binding(get: { ms }, set: { v in
                    if let i = steps.firstIndex(where: { $0.id == id }) { steps[i].event = .delay(ms: min(max(v, 0), macroMaxDelay)) }
                }), format: .number.grouping(.never))
                    .multilineTextAlignment(.trailing).frame(width: 70).textFieldStyle(.roundedBorder)
                Text(L("мс", "ms")).foregroundColor(.secondary)
            case .unknown:
                Image(systemName: "waveform.path").foregroundColor(.secondary).frame(width: 18)
                Text(macroEventText(step.event)).foregroundColor(.secondary)
            default:
                Image(systemName: icon(step.event)).foregroundColor(.accentColor).frame(width: 18)
                Text(macroEventText(step.event))
            }
        }
    }

    private func icon(_ e: MacroEvent) -> String {
        switch e {
        case .mouse: return "computermouse"
        case .key, .modifier: return "keyboard"
        case .wheel(let up): return up ? "arrow.up" : "arrow.down"
        case .delay: return "clock"
        case .unknown: return "waveform.path"
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Menu {
                Button(L("Клавиша (нажать и отпустить)…", "Key press…")) { startRecording(.press) }
                Button(L("Клавиша вниз…", "Key down…")) { startRecording(.down) }
                Button(L("Клавиша вверх…", "Key up…")) { startRecording(.up) }
                Divider()
                Menu(L("Клик мыши", "Mouse click")) {
                    ForEach(mouseButtonNames, id: \.mask) { b in
                        Button(L(b.ru, b.en)) { insert([.mouse(down: true, button: b.mask), .mouse(down: false, button: b.mask)]) }
                    }
                }
                Menu(L("Кнопка мыши вниз", "Mouse button down")) {
                    ForEach(mouseButtonNames, id: \.mask) { b in Button(L(b.ru, b.en)) { insert([.mouse(down: true, button: b.mask)]) } }
                }
                Menu(L("Кнопка мыши вверх", "Mouse button up")) {
                    ForEach(mouseButtonNames, id: \.mask) { b in Button(L(b.ru, b.en)) { insert([.mouse(down: false, button: b.mask)]) } }
                }
                Divider()
                Button(L("Прокрутка вверх", "Scroll up")) { insert([.wheel(up: true)]) }
                Button(L("Прокрутка вниз", "Scroll down")) { insert([.wheel(up: false)]) }
                Divider()
                Button(L("Пауза", "Delay")) { insert([.delay(ms: 50)]) }
            } label: {
                Label(L("Добавить шаг", "Add step"), systemImage: "plus")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .disabled(saving)
            Button(L("↑ Прокрутка", "↑ Scroll")) { insert([.wheel(up: true)]) }
            Button(L("↓ Прокрутка", "↓ Scroll")) { insert([.wheel(up: false)]) }
            Button(L("Пауза", "Delay")) { insert([.delay(ms: 50)]) }
            Spacer()
            Button { move(-1) } label: { Image(systemName: "arrow.up") }.help(L("Выше", "Move up"))
            Button { move(1) } label: { Image(systemName: "arrow.down") }.help(L("Ниже", "Move down"))
            Button { duplicate() } label: { Image(systemName: "plus.square.on.square") }.help(L("Дублировать", "Duplicate"))
            Button { deleteSelected() } label: { Image(systemName: "trash") }.help(L("Удалить шаги", "Delete steps"))
        }
        .buttonStyle(.borderless)
        .disabled(saving)
    }

    // MARK: Editing

    private func insertIndex() -> Int {
        let idx = steps.indices.filter { selection.contains(steps[$0].id) }
        return (idx.max() ?? (steps.count - 1)) + 1
    }

    private func insert(_ events: [MacroEvent]) {
        guard steps.count + events.count <= macroMaxEvents else {
            saveError = L("Не больше \(macroMaxEvents) шагов", "At most \(macroMaxEvents) steps"); return
        }
        saveError = nil
        let new = events.map { MacroStep(event: $0) }
        steps.insert(contentsOf: new, at: insertIndex())
        selection = Set(new.map { $0.id })
    }

    private func move(_ d: Int) {
        let sel = steps.indices.filter { selection.contains(steps[$0].id) }
        for i in (d < 0 ? sel : sel.reversed()) {
            let j = i + d
            guard steps.indices.contains(j), !selection.contains(steps[j].id) else { continue }
            steps.swapAt(i, j)
        }
    }

    /// Runs `f` once a delay field being edited has handed its value to `steps` (see endTextEditing).
    private func afterEditing(_ f: @escaping () -> Void) {
        endTextEditing()
        DispatchQueue.main.async(execute: f)
    }

    private func duplicate() { afterEditing {
        let sel = steps.indices.filter { selection.contains(steps[$0].id) }
        guard !sel.isEmpty else { return }
        guard steps.count + sel.count <= macroMaxEvents else {
            saveError = L("Не больше \(macroMaxEvents) шагов", "At most \(macroMaxEvents) steps"); return
        }
        saveError = nil
        let copies = sel.map { MacroStep(event: steps[$0].event) }
        steps.insert(contentsOf: copies, at: sel.max()! + 1)
        selection = Set(copies.map { $0.id })
    } }

    private func deleteSelected() {
        steps.removeAll { selection.contains($0.id) }
        selection = []
    }

    private func repeatSelection() { afterEditing {
        let sel = steps.indices.filter { selection.contains(steps[$0].id) }
        guard !sel.isEmpty else { return }
        let extra = sel.count * (repeatN - 1)
        guard steps.count + extra <= macroMaxEvents else {
            saveError = L("Не больше \(macroMaxEvents) шагов", "At most \(macroMaxEvents) steps"); return
        }
        saveError = nil
        let block = sel.map { steps[$0].event }
        let copies = (1..<repeatN).flatMap { _ in block }.map { MacroStep(event: $0) }
        steps.insert(contentsOf: copies, at: sel.max()! + 1)
    } }

    // MARK: Key recorder

    private func startRecording(_ mode: MacroRecordMode) {
        stopRecording()
        recording = mode
        // As the button recorder: only this sheet's keys outside a text field (the name field, other windows keep theirs).
        let win = NSApp.keyWindow
        win?.makeFirstResponder(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard recording != nil, e.window === win, !(win?.firstResponder is NSText) else { return e }
            let mode = recording
            stopRecording()
            guard let mode else { return e }
            if e.keyCode == 53 { return nil }   // Esc cancels
            guard let usage = hidFromKeyCode[e.keyCode] else {
                saveError = L("Эту клавишу нельзя записать", "This key cannot be recorded"); return nil
            }
            let mods = hidModifiers(e.modifierFlags)
            let bits: [UInt8] = [0x01, 0x02, 0x04, 0x08].filter { mods & $0 != 0 }
            switch mode {
            case .press:
                insert(bits.map { .modifier(down: true, mask: $0) } + [.key(down: true, usage: usage), .key(down: false, usage: usage)]
                       + bits.reversed().map { .modifier(down: false, mask: $0) })
            case .down: insert([.key(down: true, usage: usage)])
            case .up: insert([.key(down: false, usage: usage)])
            }
            return nil
        }
    }

    private func stopRecording() {
        recording = nil
        if let mon = monitor { NSEvent.removeMonitor(mon); monitor = nil }
    }

    // MARK: Save

    private func save() {
        guard problem == nil, !saving else { return }
        stopRecording()
        saving = true
        saveError = nil
        progress = 0
        afterEditing { saveNow() }   // a delay typed without Return reaches `steps` first
    }

    private func saveNow() {
        guard problem == nil else { saving = false; return }
        let macro = Macro(id: original?.id ?? 0, name: name.trimmingCharacters(in: .whitespaces), events: steps.map { $0.event })
        m.saveMacro(macro, progress: { progress = $0 }) { r in
            saving = false
            switch r {
            case .success: close()
            // Buttons are split between the old id and the new copy, which holds these steps: a save from this editor
            // would move only the old id's buttons. The list shows both copies (with their numbers) and the message.
            case .failure(.macroBothCopies): close()
            case .failure(let e): saveError = e.text   // the version on the mouse is never dropped before the new one works
            }
        }
    }
}

/// The natural height of the settings content (a banner or a footer row makes it taller than the window).
struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Owns the window; created on first use, kept for reuse (closing it does not quit the app).
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let model: SettingsModel
    private var window: NSWindow?
    private var growth: AnyCancellable?

    init(model: SettingsModel) { self.model = model }

    /// A banner or the footer row made the content taller than the window: grow the window downward (as far as the
    /// screen allows) instead of showing a scroll bar.
    private func grow(by extra: CGFloat) {
        guard extra > 1, let w = window, w.isVisible, !w.isMiniaturized else { return }
        let visible = (w.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var f = w.frame
        let height = min(f.height + extra, visible.height)
        f.origin.y -= height - f.height
        f.size.height = height
        f.origin.y = max(f.origin.y, visible.minY)
        if f.maxY > visible.maxY { f.origin.y = visible.maxY - f.height }
        w.setFrame(f, display: true, animate: true)
    }

    func show() {
        // Already open (maybe behind other windows or in the Dock): bring it forward, keep its profile and choices.
        let open = window.map { $0.isVisible || $0.isMiniaturized } ?? false
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(m: model))
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.setContentSize(NSSize(width: 1020, height: 600))
            w.contentMinSize = NSSize(width: 1000, height: 420)
            w.center()
            window = w
            growth = model.$overflow.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] in self?.grow(by: $0) }
        }
        retitle()
        if !open {
            model.clearMouseNotice()
            model.reload()
            model.startPolling()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func retitle() { window?.title = L("Настройки", "Settings") }

    func windowWillClose(_ notification: Notification) {
        model.stopPolling()
        model.stopRecording()
    }
}

// MARK: - About window

let issuesURL = URL(string: "https://github.com/AnyByte/XliteMouseControl/issues/new")!
let projectURL = URL(string: "https://github.com/AnyByte/XliteMouseControl")!

final class AboutModel: ObservableObject {
    @Published var mouse: (name: String, dongle: Bool, pid: Int)?
    @Published var notice: String?
    @Published var busy = false
    let queue: DispatchQueue
    init(queue: DispatchQueue) { self.queue = queue }

    /// Which mouse answers: read on the HID queue, never on the main thread; no answer, no line.
    func load() {
        queue.async(group: hidJobs) {
            let r = connectedMouseSummary()
            DispatchQueue.main.async { self.mouse = r }
        }
    }

    /// The diagnostics text goes to the clipboard only (never into a URL); `then` runs once it is there.
    func copy(then: (() -> Void)? = nil) {
        guard !busy else { return }
        busy = true
        notice = nil
        queue.async(group: hidJobs) {
            let text = collectDiagnostics()
            DispatchQueue.main.async {
                copyToPasteboard(text)
                self.busy = false
                self.notice = then == nil ? L("Диагностика скопирована", "Diagnostics copied")
                    : L("Диагностика скопирована: вставьте её в обращение", "Diagnostics copied: paste it into the issue")
                then?()
            }
        }
    }

    func report() { copy { NSWorkspace.shared.open(issuesURL) } }
}

struct AboutView: View {
    @ObservedObject var m: AboutModel

    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }

    private func connected(_ r: (name: String, dongle: Bool, pid: Int)) -> String {
        let how = (r.dongle ? L("ключ ", "dongle ") : L("кабель ", "cable ")) + String(format: "%04x", r.pid)
        return L("Подключено: ", "Connected: ") + "\(r.name) (\(how))"
    }

    var body: some View {
        ZStack {
            WindowBackground()
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
                Text("XliteMouseControl").font(.title2.weight(.semibold))
                Text(L("Версия ", "Version ") + version).font(.callout).foregroundColor(.secondary)
                if let r = m.mouse {
                    Text(connected(r)).font(.callout).multilineTextAlignment(.center).padding(.top, 4)
                }
                HStack(spacing: 10) {
                    Button(L("Скопировать диагностику", "Copy diagnostics")) { m.copy() }.modifier(GlassButton())
                    Button(L("Сообщить о проблеме", "Report an issue")) { m.report() }.modifier(GlassButton(prominent: true))
                }
                .disabled(m.busy)
                .padding(.top, 12)
                Text(m.notice ?? " ").font(.caption).foregroundColor(.secondary).frame(height: 16)
                SwiftUI.Link("GitHub", destination: projectURL).font(.callout)
                VStack(spacing: 2) {
                    Text(L("Лицензия MIT", "MIT License"))
                    Text(L("Не связано с Pulsar Gaming Gears.", "Not affiliated with Pulsar Gaming Gears."))
                }
                .font(.caption).foregroundColor(.secondary).padding(.top, 6)
            }
            .padding(.horizontal, 28).padding(.top, 34).padding(.bottom, 22)
        }
        .frame(width: 460)
    }
}

/// Closes on Esc as well as on Cmd-W.
final class AboutWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

/// One About window, created on first use and brought forward when it is already open.
final class AboutWindowController: NSObject {
    private let model: AboutModel
    private var window: NSWindow?

    init(queue: DispatchQueue) { model = AboutModel(queue: queue) }

    func show() {
        if window == nil {
            let w = AboutWindow(contentViewController: NSHostingController(rootView: AboutView(m: model)))
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        relocalize()
        if !(window?.isVisible ?? false) { model.notice = nil; model.mouse = nil }
        model.load()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func relocalize() {
        window?.title = L("О программе", "About")
        model.objectWillChange.send()
    }
}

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

/// Bundle ids of the app's earlier names (XliteBattery, MouseBattery), newest first.
let formerBundleIDs = ["org.anybyte.xlite-battery", "org.anybyte.mouse-battery"]
// One-time settings move from an earlier name for a copy not installed by install.sh (which moves them itself):
// only while this name has no settings of its own.
if let id = Bundle.main.bundleIdentifier, (UserDefaults.standard.persistentDomain(forName: id) ?? [:]).isEmpty,
   let old = formerBundleIDs.lazy.compactMap({ UserDefaults.standard.persistentDomain(forName: $0) }).first(where: { !$0.isEmpty }) {
    UserDefaults.standard.setPersistentDomain(old, forName: id)
}

if CommandLine.arguments.count > 1 && !CommandLine.arguments.contains("--settings-window") && !CommandLine.arguments.contains("--about-window") { cli() }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
