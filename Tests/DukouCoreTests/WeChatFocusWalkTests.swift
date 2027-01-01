import XCTest
@testable import DukouCore

/// The timings and indices are from a walk of a real 4.2.2 conversation,
/// 2026-12-28; the texts are not.
final class WeChatFocusWalkTests: XCTestCase {
    private func at(_ index: Int?, of count: Int, _ text: String, below: [String] = [], previousBelow: Bool = false) -> WeChatFocusReading {
        WeChatFocusReading(index: index, count: count, text: text, below: below, previousBelow: previousBelow)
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

    /// A row stepping from `from` to `from - 1` cannot be a top-of-page prepend
    /// rebuild even when `count` grows at the bottom of the viewport. Consecutive
    /// identical messages (`[动画表情]` / `图片`) and tall rows with nothing below
    /// must still advance.
    func testGrowingChildCountAtBottomStillAcceptsConsecutiveIdenticalRowsAndEmptyBelow() {
        var stickers = WeChatFocusWalk(from: at(509, of: 520, "[动画表情]", below: ["[动画表情]", "[动画表情]"]))
        XCTAssertTrue(stickers.accept(at(508, of: 521, "[动画表情]", below: ["[动画表情]", "[动画表情]"])))
        XCTAssertEqual(stickers.current.index, 508)

        var tall = WeChatFocusWalk(from: at(508, of: 521, "图片", below: ["[动画表情]"]))
        XCTAssertTrue(tall.accept(at(507, of: 523, "tall message", below: [])))
        XCTAssertEqual(tall.current.index, 507)
    }

    /// Stepping onto and off a separator or notice with empty text must not
    /// stall when `WeChatRowText.compare` refuses empty strings.
    func testEmptyTextRowCanBeSteppedOntoAndOff() {
        var walk = WeChatFocusWalk(from: at(510, of: 520, "msg-below", below: ["older"]))
        XCTAssertTrue(walk.accept(at(509, of: 520, "", below: ["msg-below"])))
        XCTAssertTrue(walk.accept(at(508, of: 520, "msg-above", below: ["", "msg-below"])))
        XCTAssertEqual(walk.current.text, "msg-above")

        // Also holds on a top-of-page rebind if an empty row lands at index 0.
        var topEmpty = WeChatFocusWalk(from: at(0, of: 10, "", below: ["A"]))
        XCTAssertTrue(topEmpty.rebind(at(45, of: 55, "", below: ["A"])))
    }

    /// Exact `AXUIElement` identity (`previousBelow: true`) accepts dynamic
    /// label changes and skipped non-message separators, while skipped message
    /// rows (`previousBelow: false`), stray jumps, and ambiguous rebuilds stay
    /// rejected.
    func testPreviousBelowAcceptsDynamicTextAndSeparatorSkipWhileRejectingAmbiguousJumps() {
        // Dynamic label update on the row stepped off of (`刚刚` -> `1分钟前`).
        var dynamic = WeChatFocusWalk(from: at(509, of: 520, "刚刚", below: ["A"]))
        XCTAssertTrue(dynamic.accept(at(508, of: 521, "B", below: ["1分钟前", "A"], previousBelow: true)))

        // Qt skipped an unfocusable non-message separator (index 507 -> 505),
        // verified via AXUIElement identity with no message row between them.
        var sepSkip = WeChatFocusWalk(from: at(507, of: 520, "B", below: ["A"]))
        XCTAssertTrue(sepSkip.accept(at(505, of: 520, "C", below: ["divider", "B"], previousBelow: true)))

        // Without `previousBelow`, skipping a row or jumping ambiguously across
        // a rebuild stays rejected.
        var strict = WeChatFocusWalk(from: at(507, of: 520, "图片", below: ["图片", "图片"]))
        XCTAssertFalse(strict.accept(at(505, of: 520, "图片", below: ["图片", "图片"])))
        XCTAssertFalse(strict.accept(at(550, of: 565, "图片", below: ["图片", "图片"])))
        XCTAssertFalse(strict.accept(at(560, of: 565, "stray", below: ["other"])))
    }

    /// `rebind` tolerates a row below gaining an inline translation during a
    /// page fetch while still requiring at least one exact match among `text`
    /// and `below`.
    func testRebindToleratesTranslatedBelowRowWhileRequiringOneExactMatch() {
        // Row below translated while `current.text` stayed exact -> accepted.
        var belowTranslated = WeChatFocusWalk(from: at(0, of: 10, "Hello", below: ["World", "Next"]))
        XCTAssertTrue(belowTranslated.rebind(at(45, of: 55, "Hello", below: ["World 世界", "Next"])))
        XCTAssertEqual(belowTranslated.current.index, 45)

        // `current.text` translated while a row below stayed exact -> accepted.
        var currentTranslated = WeChatFocusWalk(from: at(0, of: 10, "Hello", below: ["World", "Next"]))
        XCTAssertTrue(currentTranslated.rebind(at(45, of: 55, "Hello 你好", below: ["World", "Next"])))

        // Zero exact matches (both `text` and `below` only grew) -> rejected.
        var allGrown = WeChatFocusWalk(from: at(0, of: 10, "ok", below: ["yes"]))
        XCTAssertFalse(allGrown.rebind(at(45, of: 55, "ok then", below: ["yes indeed"])))

        // Unrelated below row -> still rejected.
        var mismatch = WeChatFocusWalk(from: at(0, of: 10, "Hello", below: ["World"]))
        XCTAssertFalse(mismatch.rebind(at(45, of: 55, "Hello", below: ["Other"])))
    }

    func testResumeWalkStartupClassifiesListSubElementsDetachedBubblesAndRows() {
        // Focus stayed on the list itself -> keep waiting.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStart(
                id: "chat_message_list", isEmptyRect: false, isList: true,
                withinList: true, sameAsPrevious: false, readingIndex: nil
            ),
            .wait
        )
        // Focus moved from list onto an avatar or non-avatar in-row sub-element -> step past.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStart(
                id: "msg_bub_fold_btn", isEmptyRect: false, isList: false,
                withinList: true, sameAsPrevious: false, readingIndex: nil
            ),
            .subElement
        )
        // Unchanged sub-element -> keep waiting for the key to take effect.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStart(
                id: "avatar", isEmptyRect: false, isList: false,
                withinList: true, sameAsPrevious: true, readingIndex: nil
            ),
            .wait
        )
        // Detached message bubble during Qt rebuild -> wait, never treat as sub-element.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStart(
                id: "chat_bubble_item_view", isEmptyRect: false, isList: false,
                withinList: true, sameAsPrevious: false, readingIndex: nil
            ),
            .wait
        )
        // Landed on a real list child -> row ready to initialize WeChatFocusWalk.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStart(
                id: "chat_bubble_item_view", isEmptyRect: false, isList: false,
                withinList: true, sameAsPrevious: false, readingIndex: 1884
            ),
            .row
        )
    }

    func testResumeWalkStepHandlesNonAvatarAndConsecutiveSubElementsWithoutSkippingDetachedBubbles() {
        var walk = WeChatFocusWalk(from: at(500, of: 520, "msg-1", below: ["msg-0"]))

        // 1. Non-avatar interactive sub-element inside a row (e.g. fold button / link / quote card) -> .subElement.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStep(
                walk: &walk,
                reading: at(nil, of: 520, "Expand"),
                id: "msg_bub_fold_btn",
                isEmptyRect: false,
                isList: false,
                withinList: true,
                sameAsLastFocused: false,
                sameAsCurrentRow: false,
                sameRowStrings: false,
                consecutiveSubElements: 0
            ),
            .subElement
        )
        XCTAssertEqual(walk.current.index, 500, "sub-element must not advance walk")

        // 2. Same sub-element still focused (key hasn't landed yet) -> .wait.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStep(
                walk: &walk,
                reading: at(nil, of: 520, "Expand"),
                id: "msg_bub_fold_btn",
                isEmptyRect: false,
                isList: false,
                withinList: true,
                sameAsLastFocused: true,
                sameAsCurrentRow: false,
                sameRowStrings: false,
                consecutiveSubElements: 1
            ),
            .wait
        )

        // 3. Consecutive distinct sub-element (e.g. avatar right after a button) -> .subElement.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStep(
                walk: &walk,
                reading: at(nil, of: 520, ""),
                id: "avatar",
                isEmptyRect: false,
                isList: false,
                withinList: true,
                sameAsLastFocused: false,
                sameAsCurrentRow: false,
                sameRowStrings: false,
                consecutiveSubElements: 1
            ),
            .subElement
        )

        // 4. Detached chat_bubble_item_view during Qt rebuild (index == nil) -> .wait (never mis-skipped).
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStep(
                walk: &walk,
                reading: at(nil, of: 560, "msg-2"),
                id: "chat_bubble_item_view",
                isEmptyRect: false,
                isList: false,
                withinList: true,
                sameAsLastFocused: false,
                sameAsCurrentRow: false,
                sameRowStrings: false,
                consecutiveSubElements: 2
            ),
            .wait
        )
        XCTAssertEqual(walk.current.index, 500)

        // 5. Real next row reattached to AXChildren -> .row and advances walk.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStep(
                walk: &walk,
                reading: at(499, of: 520, "msg-2", below: ["msg-1"], previousBelow: true),
                id: "chat_bubble_item_view",
                isEmptyRect: false,
                isList: false,
                withinList: true,
                sameAsLastFocused: false,
                sameAsCurrentRow: false,
                sameRowStrings: false,
                consecutiveSubElements: 2
            ),
            .row
        )
        XCTAssertEqual(walk.current.index, 499)

        // 6. Sub-element cap reached -> .wait (prevents infinite spin inside a broken widget).
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStep(
                walk: &walk,
                reading: at(nil, of: 520, "button"),
                id: "",
                isEmptyRect: false,
                isList: false,
                withinList: true,
                sameAsLastFocused: false,
                sameAsCurrentRow: false,
                sameRowStrings: false,
                consecutiveSubElements: WeChatResumeWalkStep.maximumConsecutiveSubElements
            ),
            .wait
        )

        // 7. Element outside list or virtual_cell / empty rect -> .wait.
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStep(
                walk: &walk,
                reading: at(nil, of: 520, "input"),
                id: "input_field_",
                isEmptyRect: false,
                isList: false,
                withinList: false,
                sameAsLastFocused: false,
                sameAsCurrentRow: false,
                sameRowStrings: false,
                consecutiveSubElements: 0
            ),
            .wait
        )
        XCTAssertEqual(
            WeChatResumeWalkStep.classifyStep(
                walk: &walk,
                reading: at(498, of: 520, "msg-3", below: ["msg-2"], previousBelow: true),
                id: "virtual_cell",
                isEmptyRect: false,
                isList: false,
                withinList: true,
                sameAsLastFocused: false,
                sameAsCurrentRow: false,
                sameRowStrings: false,
                consecutiveSubElements: 0
            ),
            .wait
        )
    }

    func testKeyboardRecoveryHandlesWokenResumeListTallAnchorAndMovedAnchor() {
        // 1. Selected anchor bubble -> .ready immediately (including screen-tall anchor recovery).
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: true,
                isSelected: true,
                endpointFocus: true,
                anchorKeptItsPlace: false,
                anchorFillsScreen: true,
                wokeFromList: true,
                onScreen: true,
                anchorIndex: 1626,
                focusIndex: 1626,
                onlySeparatorsBetweenAnchorAndFocus: false
            ),
            .ready
        )

        // 2. Screen-tall anchor (`anchorFillsScreen == true`) where Up did NOT land on the selected anchor -> .reject.
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: true,
                isSelected: false,
                endpointFocus: true,
                anchorKeptItsPlace: true,
                anchorFillsScreen: true,
                wokeFromList: true,
                onScreen: true,
                anchorIndex: 1626,
                focusIndex: 1627,
                onlySeparatorsBetweenAnchorAndFocus: true
            ),
            .reject
        )

        // 3. Resume from normal-mode walk (`wokeFromList == true`, `!anchorFillsScreen`):
        //    Up woke Qt's cursor on an unselected bubble 7 rows below `anchorIndex` (exact `last-failure.json` scenario) -> .alignToAnchor.
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: true,
                isSelected: false,
                endpointFocus: true,
                anchorKeptItsPlace: true,
                anchorFillsScreen: false,
                wokeFromList: true,
                onScreen: true,
                anchorIndex: 1626,
                focusIndex: 1633,
                onlySeparatorsBetweenAnchorAndFocus: false
            ),
            .alignToAnchor
        )
        //    Also aligns when woken above the anchor or even if `anchorKeptItsPlace` was false while `!anchorFillsScreen`.
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: true,
                isSelected: false,
                endpointFocus: true,
                anchorKeptItsPlace: false,
                anchorFillsScreen: false,
                wokeFromList: true,
                onScreen: true,
                anchorIndex: 1626,
                focusIndex: 1623,
                onlySeparatorsBetweenAnchorAndFocus: false
            ),
            .alignToAnchor
        )

        // 4. Visually verified anchor (`!anchorFillsScreen`), but focus woke >20 rows away or off-screen -> .fallbackToWheel (never throws .selection).
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: true,
                isSelected: false,
                endpointFocus: true,
                anchorKeptItsPlace: true,
                anchorFillsScreen: false,
                wokeFromList: true,
                onScreen: true,
                anchorIndex: 1626,
                focusIndex: 1884,
                onlySeparatorsBetweenAnchorAndFocus: false
            ),
            .fallbackToWheel
        )
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: false,
                isSelected: false,
                endpointFocus: true,
                anchorKeptItsPlace: true,
                anchorFillsScreen: false,
                wokeFromList: true,
                onScreen: false,
                anchorIndex: 1626,
                focusIndex: nil,
                onlySeparatorsBetweenAnchorAndFocus: false
            ),
            .fallbackToWheel
        )

        // 5. Existing active row (`!wokeFromList`) with moved anchor (`!anchorKeptItsPlace`):
        //    Adjacent endpoint below anchor over separators -> .alignToAnchor; elsewhere/above -> .reject.
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: true,
                isSelected: false,
                endpointFocus: true,
                anchorKeptItsPlace: false,
                anchorFillsScreen: false,
                wokeFromList: false,
                onScreen: true,
                anchorIndex: 1626,
                focusIndex: 1628,
                onlySeparatorsBetweenAnchorAndFocus: true
            ),
            .alignToAnchor
        )
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: true,
                isSelected: false,
                endpointFocus: true,
                anchorKeptItsPlace: false,
                anchorFillsScreen: false,
                wokeFromList: false,
                onScreen: true,
                anchorIndex: 1626,
                focusIndex: 1624,
                onlySeparatorsBetweenAnchorAndFocus: false
            ),
            .reject
        )
        XCTAssertEqual(
            WeChatKeyboardRecovery.classify(
                isBubble: true,
                isSelected: false,
                endpointFocus: true,
                anchorKeptItsPlace: false,
                anchorFillsScreen: false,
                wokeFromList: false,
                onScreen: true,
                anchorIndex: 1626,
                focusIndex: 1628,
                onlySeparatorsBetweenAnchorAndFocus: false
            ),
            .reject
        )
    }
}
