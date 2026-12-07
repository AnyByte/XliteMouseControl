import Cocoa
import IOKit.hid

// MARK: - Text dumps and diagnostics

/// The `--settings` text: the active profile's values and the global registers (no sleep/low power without a battery).
func settingsLines(_ s: Settings, _ link: Link) -> [String] {
    var out = ["profile \(s.profile), DPI \(s.activeDPI) (stage \(s.activeStage)/\(s.stageCount)), polling \(fmtPolling(s.polling, language: .en)), LOD \(fmtLOD(s.lodTenths, language: .en))"]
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
        lines.append("   DPI steps [\(steps)] active step \(s.activeStage), LOD \(fmtLOD(s.lodTenths, language: .en)), LED effect \(s.ledEffect) brightness \(s.ledBrightness) speed \(s.ledSpeed), stage colours \(colours.joined(separator: " "))")
        if raw { lines.append(String(format: "   lift-off raw %02x %02x", s.lodRaw.first ?? 0, s.lodRaw.last ?? 0)) }
    }
    return .success(lines)
}

/// The last `n` non-empty lines of a text.
func logTail(_ text: String, _ n: Int) -> [String] {
    Array(text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }.suffix(n))
}

/// "macOS 27.2.1 (26B131)": `operatingSystemVersionString` is localized once the bundle has lprojs, so it is built here.
func osVersionLine() -> String {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    var size = 0
    sysctlbyname("kern.osversion", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(size, 1))
    let build = sysctlbyname("kern.osversion", &buf, &size, nil, 0) == 0 ? String(cString: buf) : ""
    return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" + (build.isEmpty ? "" : " (\(build))")
}

/// The report's language line: the UI language in use and the setting behind it ("language: ko (setting: system)"). The
/// rest of the report and the log are English whatever it says.
func languageLine() -> String { "language: \(lang.rawValue) (setting: \(languageSetting()))" }

/// What a user pastes into an issue: app and macOS versions, the mouse's answers (or why there are none), the log tail.
func diagnosticsText(header: [String], mouse: Result<[String], HIDError>, log: [String]) -> String {
    var out = header
    switch mouse {
    case .success(let lines): out += lines
    case .failure(let e): out.append("mouse: no answer (\(e.englishText))")
    }
    out.append("log (last \(log.count) lines):")
    out += log
    return out.joined(separator: "\n") + "\n"
}

func logFileURL() -> URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XliteMouseControl.log") }

/// Diagnostics of the connected mouse. Runs on the HID queue. Reads only; never the serial (01/8F).
func collectDiagnostics() -> String {
    let header = ["XliteMouseControl \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")",
                  osVersionLine(),
                  languageLine()]
    let mouse = retrying(3) { withDongle(once: true) { d, _ -> Result<[String], HIDError> in
        let l = d.link
        var lines: [String] = []
        let kind = l.dongle.map { $0 == .k1 ? "1K" : $0 == .k8LED ? "8K" : "8K, no LED" }
        lines.append("connection: " + (kind.map { "dongle 3710:\(String(format: "%04x", l.linkPID)) (\($0))" } ?? "cable 3710:\(String(format: "%04x", l.linkPID))"))
        lines.append("mouse: \(String(format: "%04x", l.mousePID)) \(l.englishName), \(l.trusted ? "tested" : "untested"), untested-mice opt-in \(allowUntestedMice() ? "on" : "off")")
        if case .success(let f) = d.read(0x01, 0x07, 0x04), f.count >= 10 {
            lines.append("firmware 01/87: " + f[6..<10].map { String(format: "%02x", $0) }.joined(separator: " "))
        }
        switch readSettings(d) { case .success(let s): lines += settingsLines(s, l); case .failure(let e): lines.append("settings: \(e.englishText)") }
        switch profileLines(d, raw: true) { case .success(let p): lines += p; case .failure(let e): lines.append("profiles: \(e.englishText)") }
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

// MARK: - Formatting

/// The value formatters take a `language`: nil is the UI language, `.en` what the diagnostics and the CLI print.
func fmtSleep(_ s: Int, language: Lang? = nil) -> String {
    func L(_ key: String) -> String { localized(key, context: nil, [], language: language) }   // shadows the global L
    let sec = L("s"), min = L("min")
    return s < 60 ? "\(s) \(sec)" : (s % 60 == 0 ? "\(s / 60) \(min)" : "\(s / 60) \(min) \(s % 60) \(sec)")
}
func fmtLOD(_ t: UInt8, language: Lang? = nil) -> String {
    func L(_ key: String) -> String { localized(key, context: nil, [], language: language) }
    if t == 0 { return "?" }
    let mm = L("mm")
    if t % 10 == 0 { return "\(t / 10) \(mm)" }
    let v = String(format: "%.1f", Double(t) / 10)
    return (usesDecimalComma(language ?? lang) ? v.replacingOccurrences(of: ".", with: ",") : v) + " " + mm
}
func fmtPolling(_ c: UInt8, language: Lang? = nil) -> String {
    func L(_ key: String) -> String { localized(key, context: nil, [], language: language) }
    return allPollingRates.first { $0.code == c }.map { "\($0.hz) \(L("Hz"))" } ?? String(format: "0x%02x", c)
}
