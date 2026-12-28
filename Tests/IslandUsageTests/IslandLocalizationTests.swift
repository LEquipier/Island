import Foundation
import XCTest
@testable import IslandCore

final class IslandLocalizationTests: XCTestCase {
    func testEightTargetLanguagesAndRegionalSettings() {
        let expected = ["ja-JP":"設定", "ko-KR":"설정", "fr-FR":"Réglages", "pt-BR":"Ajustes", "ru-RU":"Настройки",
                        "de-AT":"Einstellungen", "he-IL":"הגדרות", "es-419":"Configuración"]
        for (language, label) in expected {
            XCTAssertEqual(IslandText.localized("设置", "Settings", language: language), label)
            XCTAssertEqual(IslandText.localized("无对应的测试文案", "A test string without a translation", language: language), "A test string without a translation")
        }
    }

    func testChineseEnglishAndUnknownLanguageBehavior() {
        XCTAssertEqual(IslandText.localized("设置", "Settings", language: "zh-Hans"), "设置")
        XCTAssertEqual(IslandText.localized("设置", "Settings", language: "zh-Hant"), "設置")
        XCTAssertEqual(IslandText.localized("设置", "Settings", language: "zh-TW"), "設置")
        XCTAssertEqual(IslandText.localized("设置", "Settings", language: "en-GB"), "Settings")
        XCTAssertEqual(IslandText.localized("设置", "Settings", language: "zz"), "Settings")
    }

    func testLiteralDynamicValuesAreNotReinterpreted() {
        let value = "A %1$@ \\\" {0} {2} שלום 👋"
        for language in IslandTranslations.languages {
            let result = IslandText.localized("前往\(value)处理", "Review in \(value)", language: language)
            XCTAssertNotEqual(result, "Review in \(value)")
            XCTAssertTrue(result.contains(value), result)
            XCTAssertEqual(IslandText.localized("未匹配", "Review in \(value)", language: language), "Review in \(value)")
        }
    }
}
