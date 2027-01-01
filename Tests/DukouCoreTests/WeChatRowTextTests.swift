import XCTest
@testable import DukouCore

/// WeChat can add a translation to a message after it has been read: the row
/// then reads 「original translation」 and is taller. It is still that message.
final class WeChatRowTextTests: XCTestCase {
    private func row(_ text: String, _ y: Double, _ height: Double = 57) -> WeChatViewportRow { .init(text: text, y: y, height: height) }

    func testATranslationAddedLaterIsTheSameMessage() {
        XCTAssertEqual(WeChatRowText.compare("你好", now: "你好"), .same)
        XCTAssertEqual(WeChatRowText.compare("你好", now: "你好 Hello"), .grown)
        XCTAssertEqual(WeChatRowText.compare("Ann 你好", now: "你好 Hello", named: true), .grown)
        XCTAssertEqual(WeChatRowText.compare("Ann 你好", now: "你好", named: true), .same)
        XCTAssertNil(WeChatRowText.compare("你好", now: "你好吗 How are you"))
        XCTAssertNil(WeChatRowText.compare("你好 Hello", now: "你好"))
        XCTAssertNil(WeChatRowText.compare("", now: " x"))
        XCTAssertTrue(WeChatRowText.isTranslated("你好", selecting: "Ann 你好 Hello"))
        XCTAssertTrue(WeChatRowText.isTranslated("你好", selecting: "你好 Hello"))
        XCTAssertFalse(WeChatRowText.isTranslated("你好", selecting: "Ann 早安 Morning"))
    }

    /// The failed run: the start message and the one above it were translated
    /// between the click and the next look, the rest were not.
    func testThePlaceIsKeptWhenTranslationsArrive() throws {
        var view = WeChatViewport(rows: [row("甲", 240), row("乙", 297), row("c", 395, 83), row("d", 478, 83)], anchorIndex: 1)
        try view.resume([row("甲 A", 43, 136), row("乙 B", 179, 136), row("c", 356, 83), row("d", 439, 83)])
        XCTAssertEqual(view.index(of: 0), 1)
    }

    func testThePlaceIsKeptWhenTranslationsArriveAfterSharing() throws {
        var view = WeChatViewport(rows: [row("Ann 甲", 240), row("Me 乙", 297), row("Ann c", 395)], anchorIndex: 1)
        try view.resume([row("甲 A", 43, 136), row("乙 B", 179, 136), row("c", 356)], afterLeavingSelection: true)
        XCTAssertEqual(view.index(of: 0), 1)
    }

    /// A reply carries what it quotes on a line of its own, and the
    /// translation goes in above that.
    func testATranslationGoesInBeforeTheQuotedMessage() {
        XCTAssertEqual(WeChatRowText.compare("好的\nBob : 早安", now: "好的 Fine\nBob : 早安"), .grown)
        XCTAssertEqual(WeChatRowText.compare("Ann 好的\nBob : 早安", now: "好的 Fine\nBob : 早安", named: true), .grown)
        XCTAssertEqual(WeChatRowText.compare("一\n二", now: "一\n二 One\nTwo"), .grown)
        XCTAssertNil(WeChatRowText.compare("好的\nBob : 早安", now: "好的 Fine\nBob : 晚安"))
        XCTAssertNil(WeChatRowText.compare("好的\nBob : 早安", now: "不行 No\nBob : 早安"))
        XCTAssertNil(WeChatRowText.compare("a\na", now: "a a"), "the two ends may not overlap")
        XCTAssertTrue(WeChatRowText.isTranslated("好的\nBob : 早安", selecting: "Ann 好的 Fine\nBob : 早安"))
    }

    /// The second failed run: heights as they were, after batch 111.
    func testThePlaceIsKeptWhenRepliesAreTranslatedAfterSharing() throws {
        var view = WeChatViewport(rows: [row("Ann p", -88, 183), row("Me 甲", 95, 57), row("Ann 乙\nMe : q", 152, 100), row("Me c", 252, 103), row("Ann d", 355, 203)], anchorIndex: 1, anchorOrdinal: 99)
        try view.resume([row("p", -88, 183), row("甲 A", 95, 156), row("乙 B\nMe : q", 251, 163), row("c", 414, 103), row("d", 517, 203)], afterLeavingSelection: true)
        XCTAssertEqual(view.index(of: 99), 1)
    }

    func testALongerMessageOfTheSameHeightIsAnotherMessage() {
        var view = WeChatViewport(rows: [row("ok", 100), row("c", 200)], anchorIndex: 0)
        XCTAssertThrowsError(try view.resume([row("ok then", 100), row("c", 200)]))
    }

    /// With nothing on screen unchanged there is nothing to hold on to.
    func testAnOverlapOfOnlyGrownRowsIsRefused() {
        var view = WeChatViewport(rows: [row("ok", 100)], anchorIndex: 0)
        XCTAssertThrowsError(try view.resume([row("ok then", 100, 136)]))
    }

    func testAnExactReadingWinsOverAGrownOne() throws {
        // Both base = 1 (growing "ok" -> "ok then", exact = 1) and base = -1
        // (matching "ok then" verbatim, exact = 2) overlap by 2 rows; the exact
        // match must win even though base = 1 is closer to firstOrdinal.
        var view = WeChatViewport(rows: [row("ok", 100), row("c", 157), row("ok then", 214, 136), row("c", 350)], anchorIndex: 1)
        try view.resume([row("ok then", 100, 136), row("c", 236)])
        XCTAssertEqual(view.firstOrdinal, -1)
        XCTAssertEqual(view.index(of: -1), 0)
        XCTAssertNil(view.index(of: 0))
    }

    func testAWalkGoesOnWhenTheRowBelowIsTranslated() {
        var walk = WeChatFocusWalk(from: .init(index: 9, count: 20, text: "乙", below: ["c", "d"]))
        XCTAssertTrue(walk.accept(.init(index: 8, count: 20, text: "甲", below: ["乙 B", "c", "d"])))
    }

    func testATranslationOfTheRowInFocusIsNotAStep() {
        var walk = WeChatFocusWalk(from: .init(index: 9, count: 20, text: "乙", below: ["c", "d"]))
        XCTAssertFalse(walk.accept(.init(index: 9, count: 20, text: "乙 B", below: ["c", "d"])))
    }

    func testAfterARebuildATranslatedRowNeedsAnUnchangedOneBelowIt() {
        var walk = WeChatFocusWalk(from: .init(index: 0, count: 20, text: "乙", below: ["c", "d"]))
        XCTAssertFalse(walk.accept(.init(index: 44, count: 65, text: "甲", below: ["乙 B", "other"])))
        XCTAssertTrue(walk.accept(.init(index: 44, count: 65, text: "甲", below: ["乙 B", "c"])))
    }

    func testARowTranslatedDuringARebuildIsFoundAgain() {
        var walk = WeChatFocusWalk(from: .init(index: 0, count: 20, text: "乙", below: ["c", "d"]))
        XCTAssertTrue(walk.rebind(.init(index: 45, count: 65, text: "乙 B", below: ["c", "d"])))
        XCTAssertEqual(walk.current.text, "乙 B")
    }
}
