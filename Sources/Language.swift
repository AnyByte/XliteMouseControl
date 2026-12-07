import Foundation

// MARK: - Language

/// UI language: Russian or English. The "language" default holds "system", "ru" or "en";
/// "system" means Russian when the system's first preferred language is Russian, else English.
enum Lang: String { case ru, en }

var lang: Lang = resolveLang()

func resolveLang() -> Lang {
    switch UserDefaults.standard.string(forKey: "language") ?? "system" {
    case "ru": return .ru
    case "en": return .en
    default: return (Locale.preferredLanguages.first ?? "en").hasPrefix("ru") ? .ru : .en
    }
}

/// Inline translation: the Russian and English text side by side at each use.
func L(_ ru: String, _ en: String) -> String { lang == .ru ? ru : en }

