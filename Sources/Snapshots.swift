import Cocoa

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
        return .success(MouseSnapshot(model: link.englishName, mousePID: link.mousePID, linkPID: link.linkPID,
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
        let e = error as NSError
        logLine("snapshot not saved: \(e.domain) \(e.code)")   // not localizedDescription: the log stays English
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
func restoreUnchecked(_ s: MouseSnapshot, _ link: Link, onlyProfile: UInt8?, language: Lang? = nil) -> [String] {
    func L(_ key: String, _ args: CVarArg...) -> String { localized(key, context: nil, args, language: language) }   // shadows the global L
    return onlyProfile == nil && s.dongleLED != nil && link.dongle != .k8LED ? [L("dongle LED: not checked on this connection")] : []
}

/// Labels of the items that differ ("profile 5: lift-off", "polling"), without repeats, in order. The window shows them
/// in the UI language (`language` nil), the CLI in English.
func restoreLabels(_ changes: [(profile: UInt8?, change: Change)], language: Lang? = nil) -> [String] {
    func L(_ key: String, _ args: CVarArg...) -> String { localized(key, context: nil, args, language: language) }   // shadows the global L
    var seen = Set<String>()
    return changes.compactMap { c in
        let name = c.change.label(language: language)
        let l = c.profile.map { L("profile %1$@: %2$@", $0, name) } ?? name
        return seen.insert(l).inserted ? l : nil
    }
}

/// Puts the mouse back to the baseline `s`: reads the mouse, writes only what differs (each write read back by
/// `apply`), then reads everything once more. Returns the items that still differ (empty = everything restored and
/// verified). A restore never takes a snapshot of its own (the baseline exists).
func restoreSnapshot(_ d: Dongle, _ s: MouseSnapshot, onlyProfile: UInt8?, language: Lang? = nil) -> Result<[String], HIDError> {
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
        return .success(restoreLabels(restoreChanges(s, d.link, onlyProfile: onlyProfile, have: after), language: language)
                        + restoreUnchecked(s, d.link, onlyProfile: onlyProfile, language: language))
    case .failure(let e): return .failure(e)
    }
}

/// The restore both the CLI and the window run: the baseline of the connected mouse written back. nil = no baseline.
/// A full restore that verified deletes the baseline (the next experimental session takes a fresh one) and forgets the
/// LED choices remembered for this mouse; a single profile keeps it, the other profiles are not checked.
func restoreBaseline(_ d: Dongle, onlyProfile: UInt8?, language: Lang? = nil, in dir: URL = snapshotDir()) -> Result<[String]?, HIDError> {
    guard let base = baselineSnapshot(mousePID: d.link.mousePID, in: dir) else { return .success(nil) }
    let left = restoreSnapshot(d, base, onlyProfile: onlyProfile, language: language)
    if case .success(let items) = left {
        forgetLED(profiles: base.profiles.map { $0.profile }.filter { onlyProfile == nil || $0 == onlyProfile }, mousePID: base.mousePID)
        if items.isEmpty && onlyProfile == nil { deleteBaseline(mousePID: base.mousePID, in: dir) }
    }
    return left.map { Optional($0) }
}

