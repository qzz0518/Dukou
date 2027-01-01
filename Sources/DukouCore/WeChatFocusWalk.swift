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
    public init(index: Int?, count: Int, text: String, below: [String]) {
        self.index = index; self.count = count; self.text = text; self.below = below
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
        guard let index = next.index, index > 0, let text = WeChatRowText.compare(current.text, now: next.text),
              next.below.count >= min(1, current.below.count),
              zip(next.below, current.below).allSatisfy(==),
              // Translated meanwhile: then a row below has to vouch for it.
              text == .same || !next.below.isEmpty && !current.below.isEmpty else { return false }
        current = next
        return true
    }

    /// True when `next` is the row above `current`, which it then becomes.
    public mutating func accept(_ next: WeChatFocusReading) -> Bool {
        guard isStep(to: next) else { return false }
        current = next
        return true
    }

    private func isStep(to next: WeChatFocusReading) -> Bool {
        guard let index = next.index else { return false }
        // Rows below are let go as the focus moves up, so the count of a list
        // that was not rebuilt only ever falls, and the index moves by one.
        // Behind a row taller than the screen nothing may be left below; the
        // index vouches for the step then.
        if let from = current.index, next.count <= current.count {
            return index == from - 1 && (next.below.first.map { WeChatRowText.compare(current.text, now: $0) != nil } ?? true)
        }
        // After a rebuild the index says nothing, so the neighbour has to.
        guard let below = next.below.first else { return false }
        switch WeChatRowText.compare(current.text, now: below) {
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
