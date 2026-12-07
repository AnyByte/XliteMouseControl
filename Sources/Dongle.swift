import Cocoa
import IOKit.hid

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
            else { logLine("--pretend-model \(String(pm, radix: 16)) ignored: the connected mouse is \(d.link.englishName), not the Xlite v4") }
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

