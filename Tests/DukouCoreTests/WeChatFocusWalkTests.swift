import XCTest
@testable import DukouCore

/// The timings and indices are from a walk of a real 4.2.2 conversation,
/// 2026-12-28; the texts are not.
final class WeChatFocusWalkTests: XCTestCase {
    private func at(_ index: Int?, of count: Int, _ text: String, below: [String] = []) -> WeChatFocusReading {
        WeChatFocusReading(index: index, count: count, text: text, below: below)
    }

    func testAnOrdinaryStepIsTakenAtOnce() {
        var walk = WeChatFocusWalk(from: at(428, of: 440, "B", below: ["A"]))
        XCTAssertFalse(walk.accept(at(428, of: 440, "B", below: ["A"])), "the key has not been acted on yet")
        // Rows below are dropped as the focus moves up, so the count may fall.
        XCTAssertTrue(walk.accept(at(427, of: 435, "C", below: ["B", "A"])))
        XCTAssertEqual(walk.current.text, "C")
    }

    /// Four rebuilds in eighteen: the row in focus is in no list for a moment.
    /// This used to end the run with 「请让微信保持在前台」.
    func testARowThatIsInNoListIsWaitedOut() {
        var walk = WeChatFocusWalk(from: at(1, of: 2, "B"))
        XCTAssertFalse(walk.accept(at(nil, of: 49, "C")))
        XCTAssertTrue(walk.accept(at(47, of: 49, "C", below: ["B"])))
    }

    /// The miscount: another row, at the bottom of the screen, had the focus
    /// for a moment. It was counted, and so was the real one. However often it
    /// is read, it is not a step.
    func testARowNotAboveTheLastOneIsNeverCounted() {
        var walk = WeChatFocusWalk(from: at(1, of: 12, "B", below: ["A"]))
        for _ in 0..<1000 { XCTAssertFalse(walk.accept(at(49, of: 51, "stray", below: ["other"]))) }
        XCTAssertTrue(walk.accept(at(39, of: 51, "C", below: ["B", "A"])))
    }

    /// A rebuilt list hands the same row out as a new element. That is not a step.
    func testTheSameRowInARebuiltListIsNotAStep() {
        var walk = WeChatFocusWalk(from: at(0, of: 14, "B", below: ["A"]))
        XCTAssertFalse(walk.accept(at(47, of: 61, "B", below: ["A"])))
        XCTAssertTrue(walk.accept(at(46, of: 61, "C", below: ["B", "A"])))
    }

    /// Photos all read 图片. In a list that kept its shape the index tells them
    /// apart; across a rebuild nothing does, and guessing would lose a message.
    func testARunOfPhotosIsCountedByIndexAndNeverGuessedAcrossARebuild() {
        var walk = WeChatFocusWalk(from: at(5, of: 20, "图片", below: ["图片", "图片"]))
        XCTAssertTrue(walk.accept(at(4, of: 20, "图片", below: ["图片", "图片"])))
        XCTAssertFalse(walk.accept(at(43, of: 60, "图片", below: ["图片", "图片"])))
    }

    func testARebuiltListWithNothingBelowVouchesForNothing() {
        var walk = WeChatFocusWalk(from: at(0, of: 14, "B", below: ["A"]))
        XCTAssertFalse(walk.accept(at(60, of: 61, "C")))
    }

    /// Two rows gone by for one key: something was missed.
    func testASkippedRowIsNotAccepted() {
        var walk = WeChatFocusWalk(from: at(10, of: 20, "B", below: ["A"]))
        XCTAssertFalse(walk.accept(at(8, of: 20, "D", below: ["C", "B"])))
        XCTAssertFalse(walk.accept(at(50, of: 60, "D", below: ["C", "B"])))
    }

    /// Behind a row taller than the screen there may be nothing left below.
    func testNothingBelowIsNoContradictionInAListThatKeptItsShape() {
        var walk = WeChatFocusWalk(from: at(2, of: 4, "B", below: ["A"]))
        XCTAssertTrue(walk.accept(at(1, of: 2, "C")))
    }

    /// The lost key: pressed at the top of the page, while the page above was
    /// being put in. The step after it starts from the row's new place.
    func testTheRowIsFoundAgainInTheRebuiltListBeforeTheNextKey() {
        var walk = WeChatFocusWalk(from: at(0, of: 10, "图片", below: ["图片", "A"]))
        XCTAssertTrue(walk.isAtTopOfPage)
        XCTAssertFalse(walk.rebind(at(0, of: 10, "图片", below: ["图片", "A"])), "not rebuilt yet")
        XCTAssertFalse(walk.rebind(at(nil, of: 60, "图片")))
        XCTAssertFalse(walk.rebind(at(58, of: 60, "图片", below: ["other"])))
        XCTAssertFalse(walk.rebind(at(59, of: 60, "图片")), "a row with nothing under it is not the one that had something")
        XCTAssertTrue(walk.rebind(at(50, of: 60, "图片", below: ["图片", "A"])))
        XCTAssertFalse(walk.isAtTopOfPage)
        XCTAssertTrue(walk.accept(at(49, of: 60, "图片", below: ["图片", "图片", "A"])))
    }
}
