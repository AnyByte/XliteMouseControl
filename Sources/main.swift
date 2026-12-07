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
// --restore [--profile N] (write back what differs from the baseline snapshot), --macro-selftest, --model-selftest, --l10n-selftest, --macro-bind-test,
// --macro-test-write [--slow], --settings-window (open the settings window at launch), --macros-sheet (with it: open the
// macros sheet), and the test aid --pretend-model <hex PID> (the Xlite v4 reports as another table model, no other mouse
// does; writes whose encoding differs from the Xlite's are refused).

import Cocoa
import SwiftUI
import Combine
import IOKit.hid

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
