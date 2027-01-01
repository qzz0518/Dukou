import Foundation

/// Where the list's keyboard row is, in one look: its place among the list's
/// children, what it reads, and what the rows just below it read.
public struct WeChatFocusReading: Equatable, Sendable {
    /// Nil when the row in focus is not one of the list's children.
    public let index: Int?
    public let count: Int
    public let text: String
    /// Nearest first. Empty when nothing below is left to read.
    public let below: [String]
    /// True when the previously focused `AXUIElement` sits directly below this
    /// row (or separated only by non-message rows).
    public let previousBelow: Bool
    public init(index: Int?, count: Int, text: String, below: [String], previousBelow: Bool = false) {
        self.index = index; self.count = count; self.text = text; self.below = below; self.previousBelow = previousBelow
    }
}

/// Decides when one press of Up has moved the keyboard row by one row.
///
/// WeChat keeps a page of about 45 rows and fetches the one above when the
/// keyboard row reaches the top of it. That rebuilds the list. Measured on
/// 4.2.2 over 18 rebuilds: for 5–20 ms the row in focus may be in no list at
/// all, or be some other row — one at the bottom of the screen — and
/// afterwards the same row is a new element at a new index. "The focused
/// element changed" was the whole test for a step, so a rebuild either ended
/// the run or counted a message that was not there, and the batch then ended
/// on the wrong one.
///
/// So a step is awaited by what it leaves behind, not by the clock: the row
/// moved off has to be the one directly below. A reading taken halfway
/// through a rebuild fails that however long the rebuild lasts, and a finished
/// step passes the moment it can be read. Whatever cannot be vouched for is
/// never accepted, which ends the batch with an error, not with a gap.
public struct WeChatFocusWalk: Sendable {
    public private(set) var current: WeChatFocusReading

    public init(from start: WeChatFocusReading) { current = start }

    /// Whether the keyboard row is at the top of what WeChat has loaded. Being
    /// there is what makes it fetch the page above, and a key pressed while
    /// the list is being rebuilt for that is lost: the next one has to wait
    /// for `rebind`.
    public var isAtTopOfPage: Bool { current.index == 0 }

    /// The same row, found again further down a rebuilt list. For use with no
    /// key outstanding: the focus has nowhere else to have gone.
    public mutating func rebind(_ next: WeChatFocusReading) -> Bool {
        guard let index = next.index, index > 0, let text = Self.sameOrGrown(current.text, now: next.text),
              next.below.count >= min(1, current.below.count) else { return false }
        var exactBelow = 0
        for (before, after) in zip(current.below, next.below) {
            guard let match = Self.sameOrGrown(before, now: after) else { return false }
            if match == .same { exactBelow += 1 }
        }
        // At least one row (this one or a neighbour below it) must still match
        // verbatim so translated growth alone cannot false-match an unrelated spot.
        guard text == .same || exactBelow > 0 else { return false }
        current = next
        return true
    }

    /// True when `next` is the row above `current`, which it then becomes.
    public mutating func accept(_ next: WeChatFocusReading) -> Bool {
        guard isStep(to: next) else { return false }
        current = next
        return true
    }

    private static func sameOrGrown(_ before: String, now: String) -> WeChatRowText.Match? {
        if before.isEmpty && now.isEmpty { return .same }
        return WeChatRowText.compare(before, now: now)
    }

    private func isStep(to next: WeChatFocusReading) -> Bool {
        guard let index = next.index else { return false }
        // Exact AXUIElement identity proof: the element we just stepped off of
        // sits directly below `next` (with no message rows skipped in between).
        if next.previousBelow { return true }
        // A top-of-page prepend rebuild always shifts indices upward
        // (`index >= from`). Landing at `from - 1` therefore means the top of
        // the list kept its indexing even if `count` grew at the bottom (e.g.
        // a newly materialized row let another row fit into the viewport).
        if let from = current.index {
            if index == from - 1 {
                return next.below.first.map { Self.sameOrGrown(current.text, now: $0) != nil } ?? true
            }
            if next.count <= current.count {
                return false
            }
        }
        // After a rebuild the index says nothing, so the neighbour has to.
        guard let below = next.below.first else { return false }
        switch Self.sameOrGrown(current.text, now: below) {
        case .same: break
        // Translated meanwhile: the row under it has to be the same one too.
        case .grown where next.below.count > 1 && next.below[1] == current.below.first: break
        default: return false
        }
        // In a run of rows that all read the same, the same row in the new
        // list cannot be told from the next one, and is not guessed.
        return next.text != current.text || next.below != current.below
    }
}

/// Classifies a focused AX node seen during a normal-mode `walkToBoundary`
/// keyboard walk.
///
/// Outside multi-select, pressing `Up` in WeChat's `chat_message_list` can
/// stop on interactive sub-elements inside a message row (sender avatar, link,
/// quote card, fold/action buttons) that are not listed in `list.AXChildren`.
/// Meanwhile, during a Qt page-prepend rebuild a real `chat_bubble_item_view`
/// can transiently read `index == nil` for 5–20 ms. Separating those two cases
/// lets `walkToBoundary` step past any in-row sub-element without ever
/// mis-skipping a detached message row or losing `WeChatFocusWalk`'s row proof.
public enum WeChatResumeWalkStep: Equatable, Sendable {
    /// Focus moved to a materialised child of `list.AXChildren` that satisfied
    /// `WeChatFocusWalk.accept` (or landed on the first list child at startup).
    case row
    /// Focus moved to a distinct in-row sub-element inside `list` (not `list`
    /// itself and not a detached `chat_bubble_item_view`). Step `Up` again
    /// without advancing `WeChatFocusWalk` or counting a message.
    case subElement
    /// Key has not landed yet, focus is transient (`virtual_cell`, empty rect,
    /// detached `chat_bubble_item_view`), or `WeChatFocusWalk` rejected a stray
    /// row. Keep polling until deadline.
    case wait

    /// Maximum consecutive sub-element stops allowed between two real list rows
    /// before treating the walk as stalled.
    public static let maximumConsecutiveSubElements = 12

    /// Classifies a candidate focused node during `walkToBoundary` startup
    /// (after `End`, before the first list-child row is established).
    public static func classifyStart(
        id: String,
        isEmptyRect: Bool,
        isList: Bool,
        withinList: Bool,
        sameAsPrevious: Bool,
        readingIndex: Int?
    ) -> Self {
        guard id != "virtual_cell", !isEmptyRect else { return .wait }
        if readingIndex != nil { return .row }
        guard withinList, !isList, id != "chat_bubble_item_view", !sameAsPrevious else { return .wait }
        return .subElement
    }

    /// Classifies a candidate focused node during `walkToBoundary`'s `Up` loop,
    /// advancing `walk` when and only when `.row` is returned.
    public static func classifyStep(
        walk: inout WeChatFocusWalk,
        reading: WeChatFocusReading,
        id: String,
        isEmptyRect: Bool,
        isList: Bool,
        withinList: Bool,
        sameAsLastFocused: Bool,
        sameAsCurrentRow: Bool,
        sameRowStrings: Bool,
        consecutiveSubElements: Int
    ) -> Self {
        guard id != "virtual_cell", !isEmptyRect else { return .wait }
        if reading.index != nil {
            guard !sameAsCurrentRow || !sameRowStrings else { return .wait }
            return walk.accept(reading) ? .row : .wait
        }
        guard withinList,
              !isList,
              id != "chat_bubble_item_view",
              !sameAsLastFocused,
              consecutiveSubElements < maximumConsecutiveSubElements else {
            return .wait
        }
        return .subElement
    }
}

/// Decides how `keyboardRange` proceeds after multi-select keyboard focus
/// either started on a non-selected row or had to be woken off `AXList` (`Up`).
public enum WeChatKeyboardRecovery: Equatable, Sendable {
    /// Focus is already on the selected anchor checkbox; begin `WeChatFocusWalk`.
    case ready
    /// Focus is on an on-screen row within `maximumAlignmentDistance` of the
    /// anchor and boundary safety holds; step `Up`/`Down` to the selected anchor.
    case alignToAnchor
    /// Boundary was already verified visually (`!anchorFillsScreen`), and focus
    /// is absent or >20 rows away; return `nil` for wheel range fallback.
    case fallbackToWheel
    /// Boundary proof depended on the keyboard row (`anchorFillsScreen` or a
    /// moved anchor with an existing active row), and focus contradicted it;
    /// abort with `.selection`.
    case reject

    public static let maximumAlignmentDistance = 20

    public static func classify(
        isBubble: Bool,
        isSelected: Bool,
        endpointFocus: Bool,
        anchorKeptItsPlace: Bool,
        anchorFillsScreen: Bool,
        wokeFromList: Bool,
        onScreen: Bool,
        anchorIndex: Int?,
        focusIndex: Int?,
        onlySeparatorsBetweenAnchorAndFocus: Bool
    ) -> Self {
        if isBubble && isSelected {
            return .ready
        }
        // A screen-tall anchor pushed the previous endpoint off-screen below,
        // so `selectBatch` skipped `previous == index + 1` and deferred the
        // adjacency proof to `Up` landing directly on the ticked anchor.
        if endpointFocus && anchorFillsScreen {
            return .reject
        }
        let withinRange: Bool = {
            guard onScreen, let anchorIndex, let focusIndex else { return false }
            return abs(anchorIndex - focusIndex) <= maximumAlignmentDistance
        }()
        // When Qt already had a focused row (`!wokeFromList`) and the anchor moved
        // during `beginSelection` (`!anchorKeptItsPlace`), that focused row must
        // still be the previous endpoint right below the anchor.
        if endpointFocus && !anchorKeptItsPlace && !wokeFromList {
            guard withinRange,
                  isBubble,
                  let anchorIndex,
                  let focusIndex,
                  focusIndex > anchorIndex,
                  onlySeparatorsBetweenAnchorAndFocus else {
                return .reject
            }
            return .alignToAnchor
        }
        return withinRange ? .alignToAnchor : .fallbackToWheel
    }
}
