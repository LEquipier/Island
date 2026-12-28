import Foundation

public enum IslandText {
    public static var language: String {
        let value = UserDefaults.standard.string(forKey: "IslandLanguage") ?? "auto"
        return value == "auto" ? Locale.preferredLanguages.first ?? "en" : value
    }
    public static var isChinese: Bool { language.hasPrefix("zh") }

    public static func t(_ chinese: String, _ english: String) -> String {
        localized(chinese, english, language: language)
    }

    static func localized(_ chinese: String, _ english: String, language: String) -> String {
        if language.hasPrefix("zh") {
            if language.hasPrefix("zh-Hant") || language.hasPrefix("zh-TW") {
                return chinese.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? chinese
            }
            return chinese
        }
        guard let index = IslandTranslations.index(for: language) else { return english }
        return IslandTranslations.value(chinese, english, index: index) ?? english
    }
}
