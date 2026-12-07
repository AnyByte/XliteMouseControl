import Cocoa
import IOKit.hid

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
    if n.isEmpty { return L("Enter a name") }
    if name.utf16.count > macroMaxName { return L("Name is longer than %@ characters", macroMaxName) }
    if others.contains(where: { $0.lowercased() == n.lowercased() }) { return L("A macro with this name already exists") }
    if events.isEmpty { return L("Add at least one step") }
    if events.count > macroMaxEvents { return L("More than %@ steps", macroMaxEvents) }
    return nil
}

// MARK: Macro text

let mouseButtonNames: [(mask: UInt8, en: String)] = [
    (1, "left"), (2, "right"), (4, "middle"), (8, "back"), (16, "forward")]

func macroModifierText(_ m: UInt8) -> String {
    (m & 0x11 != 0 ? "⌃" : "") + (m & 0x44 != 0 ? "⌥" : "") + (m & 0x22 != 0 ? "⇧" : "") + (m & 0x88 != 0 ? "⌘" : "")
}

/// `language`: nil is the UI language; the CLI passes `.en`.
func macroEventText(_ e: MacroEvent, language: Lang? = nil) -> String {
    func L(_ key: String, context: String? = nil, _ args: CVarArg...) -> String { localized(key, context: context, args, language: language) }   // shadows the global L
    func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }
    switch e {
    case .mouse(let down, let b):
        let name = mouseButtonNames.first { $0.mask == b }.map { L($0.en) } ?? "\(b)"
        return L("Mouse: %@ button ", name) + (down ? L("down") : L("up"))
    case .key(let down, let u): return L("Key ") + hidName(u, language: language) + (down ? L(" down", context: "key") : L(" up", context: "key"))
    case .modifier(let down, let m): return L("Modifier ") + macroModifierText(m) + (down ? L(" down", context: "modifier") : L(" up", context: "modifier"))
    case .wheel(let up): return up ? L("Scroll up") : L("Scroll down")
    case .delay(let ms): return L("Delay ") + "\(ms) " + L("ms")
    case .unknown(let b): return L("Recorded step") + " (\(hex(b)))"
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
            parts.append(L("click %@", mouseButtonNames.first { $0.mask == b }.map { L($0.en) } ?? "\(b)")); i += 2; continue
        default: break
        }
        switch e {
        case .wheel(let up): parts.append(up ? "↑ " + L("scroll") : "↓ " + L("scroll"))
        case .delay(let ms): parts.append("\(ms) " + L("ms"))
        case .key(let down, let u): parts.append(hidName(u) + (down ? "↓" : "↑"))
        case .modifier(let down, let m): parts.append(macroModifierText(m) + (down ? "↓" : "↑"))
        case .mouse(let down, let b): parts.append((mouseButtonNames.first { $0.mask == b }.map { L($0.en) } ?? "\(b)") + (down ? "↓" : "↑"))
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

/// `language`: of the name given to an unreadable macro (nil: the UI language; the CLI passes `.en`).
func listMacros(_ d: Dongle, language: Lang? = nil) -> Result<[Macro], HIDError> {
    switch listMacroIDs(d) {
    case .failure(let e): return .failure(e)
    case .success(let ids):
        var out: [Macro] = []
        for id in ids {
            switch readMacroRaw(d, id: id) {
            case .failure(.badValue):   // one odd macro must not hide the others (or its own Delete)
                out.append(Macro(id: id, name: localized("Macro %@ (unreadable)", context: nil, [id], language: language), events: [], unreadable: true))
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
