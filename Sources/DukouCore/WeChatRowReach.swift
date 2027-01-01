import CoreGraphics

/// Whether a batch's first message can be right-clicked where it stands, and
/// which way to scroll if not.
///
/// Both answers are about the row's top, where the click goes. Choosing the
/// direction by the row's middle disagreed with that for a message taller than
/// the window: its middle met the window's while its top was still just above
/// the edge, so the list was sent back and forth over the same two positions
/// until the run gave up.
public enum WeChatRowReach: Equatable, Sendable {
    case reachable
    /// The top is above the list: bring older content down.
    case above
    /// Too little of the row shows at the bottom: bring it up.
    case below

    public static func of(row: CGRect, in list: CGRect, inset: CGFloat = 4) -> WeChatRowReach {
        if row.minY < list.minY + inset { return .above }
        return row.minY + min(70, row.height) <= list.maxY - 4 ? .reachable : .below
    }
}
