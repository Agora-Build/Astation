/// One's own words, then the latest five texts that took their place. What one changes by hand in between is one of them.
/// The phones' twin is `TextSteps` in `rewrite.dart`.
struct TextSteps: Equatable {
    static let most = 5
    private(set) var all: [String]
    private var at = 0

    init(own: String) { all = [own] }

    /// Where `text` stands, the nearest first. Nil when it was changed by hand. Command-Z leads to other steps too.
    private func place(of text: String) -> Int? {
        all.indices.filter { all[$0] == text }.min { abs($0 - at) < abs($1 - at) }
    }

    func canGoBack(from text: String) -> Bool { place(of: text) != 0 }
    func canGoForward(from text: String) -> Bool { place(of: text).map { $0 < all.count - 1 } ?? false }

    mutating func keep(_ text: String) {
        if let place = place(of: text) { at = place; return }
        all = all[...at] + [text]
        if all.count > Self.most + 1 { all.remove(at: 1) }
        at = all.count - 1
    }

    mutating func back(from text: String) -> String { keep(text); at -= 1; return all[at] }
    mutating func forward(from text: String) -> String { keep(text); at += 1; return all[at] }

    /// More was said: `shown` became `text`. `own` is that with the words as they were heard, `ending` those words at the
    /// end of one's own, or nil when they took the place of others.
    mutating func said(_ text: String, after shown: String, own: String, ending: (String) -> String?) {
        let place = place(of: shown)
        guard all.count > 1, place != 0 else {
            self = TextSteps(own: own)
            return keep(text)
        }
        guard let ownWords = ending(all[0]) else { return }
        all[0] = ownWords
        guard let place else { return }
        all = all[..<place] + [text]
        at = place
    }
}

/// The phones' twin is `translationLanguages` in `rewrite.dart`.
enum TranslationLanguage: String, CaseIterable {
    case en, zhHans = "zh-Hans", zhHant = "zh-Hant", ja, ko, es, fr, de, pt, it, ru, vi, id, hi, ar

    var name: String {
        switch self {
        case .en: "English"
        case .zhHans: "简体中文"
        case .zhHant: "繁體中文"
        case .ja: "日本語"
        case .ko: "한국어"
        case .es: "Español"
        case .fr: "Français"
        case .de: "Deutsch"
        case .pt: "Português"
        case .it: "Italiano"
        case .ru: "Русский"
        case .vi: "Tiếng Việt"
        case .id: "Bahasa Indonesia"
        case .hi: "हिन्दी"
        case .ar: "العربية"
        }
    }
}
