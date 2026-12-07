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

/// The language to use and its table: a language whose table is missing or empty (a broken or relocated bundle) is
/// English entirely, so the texts and the number format agree.
func loadLanguage(_ l: Lang, bundle: Bundle = .main) -> (Lang, [String: String]) {
    if l == .en { return (.en, [:]) }
    let table = loadStrings(l, bundle: bundle)
    return table.isEmpty ? (.en, [:]) : (l, table)
}

/// The current language and its table, read from the main thread (UI) and from the HID queue (error texts).
private let langLock = NSLock()
private var currentLang: Lang?
private var currentTable: [String: String] = [:]

private func state() -> (Lang, [String: String]) {
    langLock.lock()
    defer { langLock.unlock() }
    if currentLang == nil {
        let (l, table) = loadLanguage(resolveLang())
        currentLang = l
        currentTable = table
    }
    return (currentLang!, currentTable)
}

/// Current UI language.
var lang: Lang { state().0 }

/// The "language" default as stored: "system" or a `Lang` raw value (what the Language menu shows as chosen).
func languageSetting() -> String { UserDefaults.standard.string(forKey: "language") ?? "system" }

/// Picks the UI language: nil is "system". Stores the default and reloads the table; the caller redraws.
func setLang(_ l: Lang?) {
    UserDefaults.standard.set(l?.rawValue ?? "system", forKey: "language")
    useLang(loadLanguage(resolveLang()))
}

/// For the self-tests: the current language of this process only, nothing stored (a killed run leaves the user's
/// "language" default alone).
func setLangTransient(_ l: Lang) { useLang(loadLanguage(l)) }

private func useLang(_ loaded: (Lang, [String: String])) {
    let (resolved, table) = loaded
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
    let snapshot = state()
    return formatted(translate(key, context: context, language: language ?? snapshot.0, snapshot) ?? key, args)
}

/// The table text of `key` (with `context`) in `l`, nil when there is none (English has no table). `snapshot` is the
/// current language and table, read once by the caller.
private func translate(_ key: String, context: String?, language l: Lang, _ snapshot: (Lang, [String: String])) -> String? {
    if l == .en { return nil }
    let table = l == snapshot.0 ? snapshot.1 : loadStrings(l)
    return table[context.map { key + "##" + $0 } ?? key]
}

private func formatted(_ text: String, _ args: [CVarArg]) -> String {
    args.isEmpty ? text : String(format: text, arguments: args.map { String(describing: $0) as NSString })
}

// MARK: Plurals

/// The plural class of a count: Russian has one (1, 21, ...), few (2-4, 22-24, ...) and many (the rest, "other");
/// French counts 0 as one; English, German and Spanish have one (1) and other; Chinese, Japanese and Korean have a single
/// form (their two texts are the same).
enum PluralForm { case one, few, other }

func pluralForm(_ n: Int, _ l: Lang) -> PluralForm {
    switch l {
    case .ru:
        let m10 = n % 10, m100 = n % 100
        if m10 == 1 && m100 != 11 { return .one }
        if (2...4).contains(m10) && !(12...14).contains(m100) { return .few }
        return .other
    case .fr: return n == 0 || n == 1 ? .one : .other
    default: return n == 1 ? .one : .other
    }
}

/// A text with a count: `one` is the English text for 1 ("%@ step"), `other` for the rest ("%@ steps"); both are
/// table keys (Chinese, Japanese and Korean give them the same text), and Russian's few form is the key
/// "<other>##few". The count is the one argument.
func Lp(_ one: String, _ other: String, count: Int) -> String { localizedPlural(one, other, count: count) }

func localizedPlural(_ one: String, _ other: String, count: Int, language: Lang? = nil) -> String {
    let snapshot = state()   // the form and the lookup come from the same language and table
    let l = language ?? snapshot.0
    func text(_ key: String, _ context: String? = nil) -> String? { translate(key, context: context, language: l, snapshot) }
    let t: String
    switch pluralForm(count, l) {
    case .one: t = text(one) ?? one
    case .few: t = text(other, "few") ?? text(other) ?? other   // a missing few text falls back to the "many" form
    case .other: t = text(other) ?? other
    }
    return formatted(t, [count])
}
