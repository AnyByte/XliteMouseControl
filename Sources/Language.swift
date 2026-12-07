import Foundation

// MARK: - Language

/// UI languages, the ones Pulsar Fusion offers. The raw value is the name of the `<raw>.lproj` folder in the app's
/// Resources and what the "language" default stores ("system" or one of these).
enum Lang: String, CaseIterable { case en, zhHans = "zh-Hans", ja, ko, fr, es, de, ru }

extension Lang {
    /// The language's own name for the Language menu; never translated.
    var nativeName: String {
        switch self {
        case .en: return "English"
        case .zhHans: return "简体中文"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .fr: return "Français"
        case .es: return "Español"
        case .de: return "Deutsch"
        case .ru: return "Русский"
        }
    }
}

/// The decimal comma languages: 0,7 mm. The others write 0.7 mm.
func usesDecimalComma(_ l: Lang) -> Bool { l == .ru || l == .fr || l == .es || l == .de }

/// "system" resolves to the best of our languages for the system's preferred languages (Apple's matching: de-AT
/// gives de, zh-Hant-TW gives English because Traditional and Simplified are different scripts), English when
/// nothing matches.
func systemLang(_ preferences: [String]) -> Lang {
    Bundle.preferredLocalizations(from: Lang.allCases.map(\.rawValue), forPreferences: preferences)
        .compactMap { Lang(rawValue: $0) }.first ?? .en
}

/// The language the "language" default asks for: "system" (also when absent or unknown) or a `Lang` raw value.
func resolveLang(setting: String? = UserDefaults.standard.string(forKey: "language"),
                 preferences: [String] = Locale.preferredLanguages) -> Lang {
    if let s = setting, s != "system", let l = Lang(rawValue: s) { return l }
    return systemLang(preferences)
}

/// The strings table of a language: `<code>.lproj/Localizable.strings` of the app bundle. English has no table (the
/// key is the text); a missing file or key falls back to the key.
func loadStrings(_ l: Lang, bundle: Bundle = .main) -> [String: String] {
    guard l != .en,
          let url = bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: l.rawValue),
          let d = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
    return d
}

/// The current language and its table, read from the main thread (UI) and from the HID queue (error texts).
private let langLock = NSLock()
private var currentLang: Lang?
private var currentTable: [String: String] = [:]

private func state() -> (Lang, [String: String]) {
    langLock.lock()
    defer { langLock.unlock() }
    if currentLang == nil {
        let l = resolveLang()
        currentLang = l
        currentTable = loadStrings(l)
    }
    return (currentLang!, currentTable)
}

/// Current UI language.
var lang: Lang { state().0 }

/// Picks the UI language: nil is "system". Stores the default and reloads the table; the caller redraws.
func setLang(_ l: Lang?) {
    UserDefaults.standard.set(l?.rawValue ?? "system", forKey: "language")
    let resolved = resolveLang()
    let table = loadStrings(resolved)
    langLock.lock()
    currentLang = resolved
    currentTable = table
    langLock.unlock()
}

/// The text in the current language. The English text is the key: English returns it as is, the other languages look it
/// up in their table and fall back to it. Interpolations are `%@` (one) or `%1$@`, `%2$@` (several, so a language can
/// reorder them) and `%%` is a literal percent sign; a text without arguments is never formatted.
func L(_ key: String, _ args: CVarArg...) -> String { localized(key, context: nil, args) }

/// The same English text with another meaning or another translation: the table key is "<key>##<context>", English
/// still shows `key`.
func L(_ key: String, context: String, _ args: CVarArg...) -> String { localized(key, context: context, args) }

func localized(_ key: String, context: String?, _ args: [CVarArg], language: Lang? = nil) -> String {
    let (current, table) = state()
    let l = language ?? current
    var text = key
    if l != .en {
        let t = language == nil || language == current ? table : loadStrings(l)
        text = t[context.map { key + "##" + $0 } ?? key] ?? key
    }
    if args.isEmpty { return text }
    return String(format: text, arguments: args.map { String(describing: $0) as NSString })
}
