import XCTest
@testable import IslandCore

final class TranslationCoverageTests: XCTestCase {
    func testCreditBalancesDoNotUseTheAcknowledgementLabels() {
        XCTAssertEqual(IslandText.localized("积分", "Credits", language: "de"), "Guthaben")
        XCTAssertEqual(IslandText.localized("致谢", "Credits", language: "de"), "Mitwirkende")
        XCTAssertEqual(IslandText.localized("积分", "Credits", language: "ru"), "Кредиты")
        XCTAssertEqual(IslandText.localized("致谢", "Credits", language: "ru"), "Авторы")
    }

    func testNavigationAndUsageValuesSurviveTranslation() {
        let host = "Editor {1} %s • 日本語"
        for language in IslandTranslations.languages {
            let navigation = IslandText.localized("已向 \(host) 发送定位请求，尚未确认选中的会话。",
                                                  "Navigation was sent to \(host). The selected session could not be verified.",
                                                  language: language)
            XCTAssertTrue(navigation.contains(host), language)
            XCTAssertFalse(navigation.hasPrefix("Navigation was sent"), language)
            let percentage = IslandText.localized("已使用 86%", "86% used", language: language)
            XCTAssertEqual(percentage.filter { $0 == "%" }.count, 1, language)
            XCTAssertTrue(percentage.contains("86"), language)
            XCTAssertNotEqual(percentage, "86% used", language)
            let remaining = IslandText.localized("还剩 3h 12m", "3h 12m left", language: language)
            XCTAssertTrue(remaining.contains("3h 12m"), language)
            XCTAssertNotEqual(remaining, "3h 12m left", language)
        }
    }

    func testImportInstructionsPreserveTheExactFieldAndFileNames() {
        let english = "Read only DEEPSEEK_API_KEY from .credentials.yaml or .env in the selected folder. Island won’t revisit it after saving."
        for language in IslandTranslations.languages {
            let text = IslandText.localized("仅读取所选目录中 .credentials.yaml 或 .env 的 DEEPSEEK_API_KEY。保存后不再访问该目录。",
                                            english, language: language)
            XCTAssertNotEqual(text, english, language)
            for token in ["DEEPSEEK_API_KEY", ".credentials.yaml", ".env"] {
                XCTAssertTrue(text.contains(token), language + " " + token)
            }
        }
    }
}
