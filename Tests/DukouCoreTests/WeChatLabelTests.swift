import XCTest
@testable import DukouCore

final class WeChatLabelTests: XCTestCase {
    func testMultiSelectIsFoundInEveryInterfaceLanguage() {
        for text in ["多选", "多選", "Select...", "Select…"] { XCTAssertTrue(WeChatLabel.selectMessages.matches(text), text) }
    }

    /// 「Select」 alone is the range button in multi-select, and 「Select All」 is
    /// neither: pressing the wrong one would select something else.
    func testTheEnglishLabelsAreNotConfusedWithEachOther() {
        XCTAssertFalse(WeChatLabel.selectMessages.matches("Select All"))
        XCTAssertFalse(WeChatLabel.selectMessages.matches("Delete"))
        XCTAssertFalse(WeChatLabel.selectToHere.matches("Select..."))
        XCTAssertTrue(WeChatLabel.selectToHere.matches("Select"))
        XCTAssertFalse(WeChatLabel.combineAndForward.matches("Forward"))
        XCTAssertFalse(WeChatLabel.combineAndForward.matches("逐条转发"))
    }

    func testSpacingInsideALabelDoesNotMatter() {
        XCTAssertTrue(WeChatLabel.selectionLimit.matches("最多选择 100 条"))
        XCTAssertTrue(WeChatLabel.selectionLimit.matches("Max. selection count: 100"))
    }

    /// The app calls itself WeChat for some accounts, in Chinese as well.
    func testTheLeavingPromptIsRecognisedUnderBothNames() {
        for text in ["即将离开微信，打开其他应用", "即将离开WeChat，打开其他应用", "即將離開 WeChat，開啟其他應用程式。",
                     "Leaving Weixin and opening another app...", "Leaving WeChat and opening another app..."] {
            XCTAssertTrue(WeChatLabel.isLeavingPrompt(text), text)
        }
        XCTAssertFalse(WeChatLabel.isLeavingPrompt("Leave Group"))
    }

    /// The title alone: the body and its link name the same terms.
    func testTheUsageNoticeIsKnownByItsTitle() {
        for text in ["功能使用须知", "功能使用須知", "Feature Usage Guidelines"] { XCTAssertTrue(WeChatLabel.isUsageNotice(text), text) }
        XCTAssertFalse(WeChatLabel.isUsageNotice("《功能使用须知》"))
        XCTAssertFalse(WeChatLabel.isUsageNotice("即将离开微信，打开其他应用"))
    }
}
