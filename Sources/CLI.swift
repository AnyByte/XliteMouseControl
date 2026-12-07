import Cocoa
import IOKit.hid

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
    check(unk.model == nil && unk.name == L("Pulsar (unknown model)") && !unk.canWrite(allowUntested: true), "unpaired dongle: unknown, never writable")
    check(identify(linkPID: 0x5402, reportedPID: 0x3414).model == nil, "a v1.32 mouse PID is unknown")
    check(identify(linkPID: 0x5402, reportedPID: 0x3401).canWrite(allowUntested: false) && !x2a.canWrite(allowUntested: false) && x2a.canWrite(allowUntested: true), "trust")
    let xl1 = identify(linkPID: 0x5402, reportedPID: 0x3401), xl8 = identify(linkPID: 0x5403, reportedPID: 0x3401)
    check(readRegisters(xl1) == [0x0881, 0x0883, 0x0885, 0x0888], "Xlite on 5402: battery, sleep, low power, no dongle LED")
    check(readRegisters(xl8) == [0x0881, 0x0883, 0x0885, 0x0888, 0x0889], "on 5403: dongle LED too")
    check(logTail("a\nb\n\nc\n", 2) == ["b", "c"], "log tail skips empty lines")
    let diag = diagnosticsText(header: ["app 9.9"], mouse: .failure(.asleep), log: ["l1"])
    check(diag.contains("app 9.9") && diag.contains(HIDError.asleep.englishText) && diag.contains("l1"), "diagnostics without an answering mouse")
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
    check(restoreLabels(diff5, language: .en) == ["profile 5: lift-off", "profile 5: LED brightness", "profile 5: button 04"], "restore one profile: only the three items that differ")
    let diffAll = restoreChanges(sx, x2, onlyProfile: nil, have: changedNow)
    check(restoreLabels(diffAll, language: .en) == ["profile 5: lift-off", "profile 5: LED brightness", "profile 5: button 04", "polling", "active profile"] && diffAll.last?.change.isActiveProfile == true && !diffAll.contains { $0.profile == 1 }, "restore all: untouched profile 1 and the equal globals are not written, the active profile only if it differs")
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

/// The `--macros` text of one macro: English whatever the UI language is.
func macroLines(_ m: Macro) -> [String] {
    ["macro \(m.id) \"\(m.name)\" (\(encodeMacro(m.events).count) bytes, \(m.events.count) steps)"]
        + m.events.map { "   \(macroEventText($0, language: .en))" }
}
func printMacro(_ m: Macro) { macroLines(m).forEach { print($0) } }

/// `--macro-bind-test`: binds a throwaway macro to button 04 of profile 5 (never the active profile) in the three
/// modes, re-saves the macro while it is bound "run 3 times" (the id must move and the binding follow it, the old
/// id must be gone), restores the button to what it was, then deletes every macro the test left.
/// A test run cut short (the mouse fell asleep, the process was killed) can leave its "XB test" macro behind, which
/// blocks the next run's save of the same name: delete such leftovers first.
func deleteLeftoverTestMacros(_ d: Dongle) -> Bool {
    guard case .success(let found) = listMacros(d, language: .en) else { print("cannot list macros"); return false }
    for old in found where old.name == "XB test" {
        guard case .success = deleteMacro(d, id: old.id) else { print("cannot delete the leftover test macro \(old.id)"); return false }
        print("deleted leftover test macro \(old.id)")
    }
    return true
}

func macroBindTest() -> Bool {
    let profile: UInt8 = 5, button: UInt8 = 0x04
    let r = withDongle(once: true) { d, _ -> Result<Bool, HIDError> in
        print("mouse: \(d.link.englishName)")
        guard case .success(let active) = readActiveProfile(d), active != profile else { print("profile 5 is active or unreadable, not touching it"); return .success(false) }
        // First: a leftover bound to this button (a cut run) is unbound by its delete, and `before` must not name it.
        guard deleteLeftoverTestMacros(d) else { return .success(false) }
        guard case .success(let orig) = d.readButton(button, profile: profile), orig[7] == button else { return .failure(.noAnswer) }
        let before = [orig[8], orig[9], orig[10], orig[11]]
        print("profile \(profile) button 04 before: \(before.map { String(format: "%02x", $0) }.joined(separator: " "))")
        guard case .success(let existing) = listMacros(d, language: .en) else { return .failure(.noAnswer) }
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
        if ok, case .success(let list) = listMacros(d, language: .en) {
            // Re-save while bound: new id, the binding follows it (mode and count kept), the old id is gone.
            var edit = saved.macro
            edit.events = [.wheel(up: false), .delay(ms: 20)]
            switch saveMacroOnMouse(d, edit, existing: list, progress: nil) {
            case .failure(let e): print("re-save failed: \(e.englishText)"); ok = false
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
        guard case .success(let after) = listMacros(d, language: .en) else { return .success(false) }
        print("after delete: ids \(after.map { Int($0.id) })")
        return .success(ok && after == existing)
    }
    switch r {
    case .success(let ok): print(ok ? "BIND TEST PASS" : "BIND TEST FAIL"); return ok
    case .failure(let e): print("error: \(e.englishText)"); return false
    }
}

/// `--macro-test-write`: a throwaway macro on the next free id: create, read back, save again with another
/// delay (it moves to a new id, the old one is deleted), read back, delete, list. Stops at the first mismatch
/// and still deletes every macro the test made.
func macroTestWrite() -> Bool {
    let r = withDongle(once: true) { d, _ -> Result<Bool, HIDError> in
        print("mouse: \(d.link.englishName)")
        guard deleteLeftoverTestMacros(d) else { return .success(false) }
        guard case .success(let before) = listMacros(d, language: .en) else { print("cannot list macros"); return .failure(.noAnswer) }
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
            if case .success(let now) = listMacros(d, language: .en) { print("after failure: ids \(now.map { Int($0.id) })") }
            return .success(false)
        }
        let id = saved.macro.id
        print("saved id \(id) (name delay \(macroNameDelay) s)")
        guard case .success(let a) = listMacros(d, language: .en), let got = a.first(where: { $0.id == id }) else { print("read back: not listed"); cleanup(); return .success(false) }
        print("read back 1: \"\(got.name)\" \(got.events.map { macroEventText($0, language: .en) })")
        var ok = got == saved.macro && got.events == test.events
        if !ok { print("MISMATCH after first save"); cleanup(); return .success(false) }
        var second = got
        second.events = [.wheel(up: false), .delay(ms: 20)]
        guard case .success(let again) = saveMacro(d, second, existing: a) else { print("second save failed"); cleanup(); return .success(false) }
        let id2 = again.macro.id
        print("saved again, id \(id) -> \(id2), old copy left: \(again.oldLeft)")
        ok = id2 != id && !again.oldLeft
        guard case .success(let b) = listMacros(d, language: .en), let got2 = b.first(where: { $0.id == id2 }) else { print("read back 2: not listed"); cleanup(); return .success(false) }
        print("read back 2: \"\(got2.name)\" \(got2.events.map { macroEventText($0, language: .en) }), ids \(b.map { Int($0.id) })")
        ok = ok && got2.events == [.wheel(up: false), .delay(ms: 20)] && got2.name == "XB test" && !b.contains { $0.id == id }
        guard case .success = deleteMacro(d, id: id2) else { print("delete failed"); cleanup(); return .success(false) }
        guard case .success(let after) = listMacros(d, language: .en) else { return .success(false) }
        print("after delete: ids \(after.map { Int($0.id) })")
        ok = ok && after == before
        return .success(ok)
    }
    switch r {
    case .success(let ok): print(ok ? "TEST WRITE PASS" : "TEST WRITE FAIL"); return ok
    case .failure(let e): print("error: \(e.englishText)"); return false
    }
}

// MARK: - CLI

func cli() -> Never {
    let args = CommandLine.arguments
    if args.contains("--macro-selftest") { exit(macroSelfTest() ? 0 : 1) }
    if args.contains("--model-selftest") { exit(modelSelfTest() ? 0 : 1) }
    if args.contains("--l10n-selftest") { exit(l10nSelfTest() ? 0 : 1) }
    if args.contains("--macros") {
        switch retrying(3, { withDongle { d, _ in listMacros(d, language: .en) } }) {
        case .success(let list):
            print("macros on the mouse: \(list.count)")
            list.forEach(printMacro)
            exit(0)
        case .failure(let e): print("error: \(e.englishText)"); exit(1)
        }
    }
    if args.contains("--macro-bind-test") { exit(macroBindTest() ? 0 : 1) }
    if args.contains("--macro-test-write") {
        if args.contains("--slow") { macroNameDelay = 2 }
        exit(macroTestWrite() ? 0 : 1)
    }
    if args.contains("--once") {
        switch retrying(4, { withDongle(readBattery) }) {
        case .success(let b): print("\(b.link.englishName)" + (b.percent.map { ": \($0)%" } ?? "") + (b.charging ? " (charging)" : "")); exit(0)
        case .failure(let e): print("error: \(e.englishText)"); exit(1)
        }
    }
    if args.contains("--diagnostics") { print(collectDiagnostics(), terminator: ""); exit(0) }
    if args.contains("--settings") {
        switch retrying(4, { withDongle { d, _ in readSettings(d).map { ($0, d.link) } } }) {
        case .success(let (s, link)):
            settingsLines(s, link).forEach { print($0) }
            exit(0)
        case .failure(let e): print("error: \(e.englishText)"); exit(1)
        }
    }
    if args.contains("--profiles") {
        // All profiles: buttons, DPI steps, lift-off, LED (and the colour of every stage).
        let r = retrying(4) { withDongle { d, _ in profileLines(d) } }
        switch r {
        case .success(let lines): lines.forEach { print($0) }; exit(0)
        case .failure(let e): print("error: \(e.englishText)"); exit(1)
        }
    }
    if args.contains("--restore") {
        // --restore [--profile N]: write the baseline of this mouse back (one profile, or everything that differs).
        var only: UInt8? = nil
        if let pi = args.firstIndex(of: "--profile") {
            guard pi + 1 < args.count, let p = UInt8(args[pi + 1]), (1...6).contains(p) else { print("usage: --profile 1...6"); exit(2) }
            only = p
        }
        let r = retrying(3) { withDongle(once: true) { d, _ in restoreBaseline(d, onlyProfile: only, language: .en) } }
        switch r {
        case .success(let failed?): print(failed.isEmpty ? "ok" : "still differs: " + failed.joined(separator: ", ")); exit(failed.isEmpty ? 0 : 1)
        case .success(nil): print("no baseline"); exit(1)
        case .failure(let e): print("error: \(e.englishText)"); exit(1)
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
        case .failure(let e): print("error: \(e.englishText)"); exit(1)
        }
    }
    print("usage: XliteMouseControl [--once | --settings | --profiles | --macros | --macro-selftest | --macro-test-write | --macro-bind-test | --set key=value [--profile N] | --restore [--profile N] | --settings-window]"); exit(2)
}


/// `--l10n-selftest`: the language machinery, no hardware. Reads the tables from the app bundle, so run it from the
/// built .app.
func l10nSelfTest() -> Bool {
    var failed = 0
    func check(_ ok: Bool, _ what: String) {
        if !ok { failed += 1 }
        print((ok ? "ok   " : "FAIL ") + what)
    }
    let ru = loadStrings(.ru)
    check(!ru.isEmpty, "the ru table loads from the bundle (\(ru.count) keys)")
    check(ru["Language"] == "Язык" && ru["Language"]?.unicodeScalars.contains { $0.value > 0x400 } == true, "a non-ASCII ru value round-trips")
    check(loadStrings(.en).isEmpty, "English has no table content (the key is the text)")
    check(localized("%1$@ / %2$@ steps", context: nil, ["3", "5"], language: .en) == "3 / 5 steps", "two positional arguments in en")
    check(localized("%1$@ / %2$@ steps", context: nil, ["3", "5"], language: .ru) == "3 / 5 шагов", "two positional arguments in ru")
    check(localized("%1$@ to %2$@, step %3$@", context: nil, [100, 8000, 2], language: .ru) == "От 100 до 8000, шаг 2", "three arguments (Int) in ru")
    check(localized("%@ steps", context: nil, [7], language: .en) == "7 steps", "an Int argument")
    let pctKey = "Battery %@%%", plainPctKey = "90 %", missingKey = "No such key in any table"   // variables: test texts that belong in no table
    check(localized(pctKey, context: nil, ["90"], language: .en) == "Battery 90%", "%% is a literal percent sign in a formatted text")
    check(localized(plainPctKey, context: nil, [], language: .en) == "90 %", "a text without arguments is never formatted")
    check(localized("Edit", context: "menu", [], language: .en) == "Edit", "context: English returns the text before ##")
    check(localized("Edit", context: "menu", [], language: .ru) == "Правка" && localized("Edit", context: nil, [], language: .ru) == "Изменить",
          "context: the same English text, two ru texts")
    check(localized(missingKey, context: nil, [], language: .ru) == missingKey, "a missing key falls back to English")
    check(systemLang(["ru-RU"]) == .ru, "system [ru-RU] -> ru")
    check(systemLang(["zh-Hant-TW"]) == .en, "system [zh-Hant-TW] -> en (Apple's matching treats Traditional and Simplified as different)")
    check(systemLang(["zh-Hans-CN"]) == .zhHans, "system [zh-Hans-CN] -> zh-Hans")
    check(systemLang(["pt-BR"]) == .en, "system [pt-BR] -> en")
    check(systemLang(["de-AT", "en"]) == .de && systemLang(["fr-CA"]) == .fr && systemLang(["es-419"]) == .es && systemLang([]) == .en, "system de-AT/fr-CA/es-419/none")
    check(resolveLang(setting: "ja", preferences: ["ru-RU"]) == .ja && resolveLang(setting: "bogus", preferences: ["ru-RU"]) == .ru
          && resolveLang(setting: nil, preferences: ["ko-KR"]) == .ko, "the default overrides the system; unknown values mean system")
    check(Lang.allCases.filter(usesDecimalComma) == [.fr, .es, .de, .ru], "decimal comma: ru fr es de only")
    // Plurals: one text for 1, one for the rest, Russian has a third (2-4) form.
    func plural(_ n: Int, _ l: Lang) -> String { localizedPlural("%@ step", "%@ steps", count: n, language: l) }
    check(plural(1, .en) == "1 step" && plural(0, .en) == "0 steps" && plural(2, .en) == "2 steps", "plural en: 1 step, 0 and 2 steps")
    check([1, 2, 5, 11, 21, 22, 25, 111, 112].map { plural($0, .ru) } == ["1 шаг", "2 шага", "5 шагов", "11 шагов", "21 шаг", "22 шага", "25 шагов", "111 шагов", "112 шагов"],
          "plural ru: one, few and many forms")
    check(localizedPlural("run %@ time", "run %@ times", count: 3, language: .ru) == "запуск 3 раза" && localizedPlural("run %@ time", "run %@ times", count: 1, language: .ru) == "запуск 1 раз"
          && localizedPlural("run %@ time", "run %@ times", count: 7, language: .ru) == "запуск 7 раз", "plural ru: run N times")
    check(plural(1, .de) == "1 Schritt" && plural(3, .de) == "3 Schritte" && plural(0, .fr) == "0 étape" && plural(1, .fr) == "1 étape" && plural(2, .fr) == "2 étapes"
          && plural(1, .es) == "1 paso" && plural(4, .es) == "4 pasos", "plural de, fr, es")
    check(localizedPlural("run %@ time", "run %@ times", count: 1, language: .es) == "ejecutar 1 vez" && localizedPlural("run %@ time", "run %@ times", count: 1, language: .en) == "run 1 time",
          "plural: run 1 time")
    check(plural(1, .ja) == "1ステップ" && plural(5, .ja) == "5ステップ" && plural(1, .ko) == "단계 1개" && plural(1, .zhHans) == "1 个步骤", "plural ja, ko, zh: one wording for every count")
    check(pluralForm(0, .en) == .other && pluralForm(1, .en) == .one && pluralForm(0, .fr) == .one && pluralForm(2, .fr) == .other && pluralForm(12, .ru) == .other, "plural classes")
    // Word order of the macro summary and the restore labels come from the tables.
    check(localized("click %@", context: nil, ["левая"], language: .ru) == "клик левая" && localized("click %@", context: nil, ["左"], language: .ja) == "左クリック"
          && localized("click %@", context: nil, ["왼쪽"], language: .ko) == "왼쪽 클릭" && localized("click %@", context: nil, ["左"], language: .zhHans) == "左键点击", "click %@: word order per language")
    check(Change.lod(10).label(language: .en) == "lift-off" && Change.lod(10).label(language: .de) == "Abhebedistanz" && Change.dpiSteps(active: nil, values: [800]).label(language: .en) == "DPI steps"
          && Change.dpiSteps(active: nil, values: [800]).label(language: .ru) == "ступени DPI" && Change.button(4, ButtonBinding(type: 1, a1: 1, a2: 0, a3: 0)).label(language: .ru) == "кнопка 04"
          && restoreLabels([(5, .lod(10)), (nil, .polling(1))], language: .ja) == ["プロファイル5: リフトオフ距離", "ポーリングレート"], "restore labels are localized, English with .en")
    // A table that does not load: English entirely.
    check(loadLanguage(.ru).0 == .ru && loadLanguage(.ru, bundle: Bundle(path: "/tmp")!).0 == .en && loadLanguage(.ru, bundle: Bundle(path: "/tmp")!).1.isEmpty, "a language without a table falls back to English")
    // Diagnostics, the log and the CLI stay English whatever the UI language is.
    setLangTransient(.ko)   // this process only: the "language" default is never written by a self-test
    check(lang == .ko && HIDError.asleep.text != HIDError.asleep.englishText && HIDError.asleep.englishText == "Mouse is asleep", "ko UI: the error text is Korean, its English form is Mouse is asleep")
    check(HIDError.macroCopyLeft(7).englishText.hasPrefix("Saving failed, and an unfinished copy (#7)"), "English error text keeps its argument")
    let koDiag = diagnosticsText(header: ["app 9.9", languageLine()], mouse: .failure(.asleep), log: ["l1"])
    check(koDiag.contains("mouse: no answer (Mouse is asleep)") && koDiag.contains("language: ko (setting: ") && !koDiag.contains(HIDError.asleep.text), "diagnostics under ko: English reason and the language line")
    var koSettings = Settings(); koSettings.dpi = [1, 1, 1, 0x90, 0x01, 0x90, 0x01] + [UInt8](repeating: 0, count: 25); koSettings.lodTenths = 7; koSettings.polling = 0x01
    let koLines = settingsLines(koSettings, identify(linkPID: 0x3401, reportedPID: 0)).joined(separator: "\n")
    check(koLines.contains("LOD 0.7 mm") && koLines.contains("polling 125 Hz"), "settings lines under ko: English units and decimal point")
    check(identify(linkPID: 0x5402, reportedPID: 0).englishName == "Pulsar (unknown model)" && identify(linkPID: 0x5402, reportedPID: 0).name != "Pulsar (unknown model)", "unknown model: Korean name in the UI, English in the log")
    check(macroSummary([.mouse(down: true, button: 1), .mouse(down: false, button: 1)]) == "왼쪽 클릭", "macro summary under ko: natural word order")
    check(macroLines(Macro(id: 3, name: "m", events: [.mouse(down: true, button: 1), .key(down: true, usage: 0x2c), .wheel(up: true)])) == ["macro 3 \"m\" (6 bytes, 3 steps)", "   Mouse: left button down", "   Key Space down", "   Scroll up"],
          "CLI macro lines under ko: English")
    check(macroEventText(.delay(ms: 40), language: .en) == "Delay 40 ms" && macroEventText(.delay(ms: 40)) != "Delay 40 ms", "macro step text: English with .en, Korean otherwise")
    let notice = SettingsModel(queue: DispatchQueue(label: "xmc-selftest-notice"))
    notice.showMouseChangedNotice()
    check(notice.notice == HIDError.mouseChanged.text, "mouse-change notice shown (ko)")
    setLangTransient(.de)
    notice.relocalizeNotice()
    check(notice.notice == HIDError.mouseChanged.text && notice.notice != HIDError.mouseChanged.englishText, "mouse-change notice follows a language switch (de)")
    notice.clearMouseNotice()
    check(notice.notice == nil, "mouse-change notice clears (next write, window opening) after a language switch (flag, not text)")
    notice.showMouseChangedNotice(); notice.notice = "Settings restored"; notice.clearMouseNotice()
    check(notice.notice == "Settings restored", "a restore result is not taken for the mouse-change notice")
    notice.notice = nil
    notice.showRestoreResult(failed: nil, error: .mouseChanged)
    check(notice.notice == HIDError.mouseChanged.text, "restore refused for another mouse: the mouse-change notice")
    setLangTransient(.fr)
    notice.relocalizeNotice()
    check(notice.notice == HIDError.mouseChanged.text, "restore refusal notice follows a language switch (fr)")
    notice.clearMouseNotice()
    check(notice.notice == nil, "restore refusal notice goes with the next write or the window opening")
    notice.showRestoreResult(failed: ["x"], error: nil)
    check(notice.notice == L("Still differs: ") + "x", "restore result: still differs")
    notice.showRestoreResult(failed: nil, error: .asleep)
    notice.clearMouseNotice()
    check(notice.notice == HIDError.asleep.text, "another restore error stays until the next restore")
    // A Russian plural without its few text falls back to the many form; form and lookup come from one language.
    setLangTransient(.ru)
    let manyKey = "More than %@ steps"   // a ru text without a ##few form
    check(localizedPlural("%@ step", manyKey, count: 3) == localized(manyKey, context: nil, [3]) && localizedPlural("%@ step", manyKey, count: 3) != "More than 3 steps"
          && localizedPlural("%@ step", "%@ steps", count: 3) == "3 шага", "plural few: its own text, else the Russian many form (not English)")
    print(failed == 0 ? "PASS" : "FAILED: \(failed)")
    return failed == 0
}
