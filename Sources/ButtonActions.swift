import Cocoa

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
