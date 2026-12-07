import Cocoa
import IOKit.hid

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
    var name: String { model?.name ?? L("Pulsar (unknown model)") }
    /// The name in English (the log and the diagnostics).
    var englishName: String { model?.name ?? localized("Pulsar (unknown model)", context: nil, [], language: .en) }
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

