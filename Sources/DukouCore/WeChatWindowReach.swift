import CoreGraphics

/// A display's full and usable rectangles in CoreGraphics global coordinates
/// (origin at the primary display's top-left corner, y growing downward).
public struct WeChatDisplay: Equatable, Sendable {
    public let frame: CGRect
    public let visibleFrame: CGRect

    public init(frame: CGRect, visibleFrame: CGRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// Checks whether WeChat's clickable message-list geometry lies on active
/// displays and computes a safe on-screen window frame when it overhangs an
/// edge.
///
/// Synthetic clicks posted outside every display's bounds (`CGDisplayBounds`)
/// cannot reach message bubbles — e.g. when a wide WeChat window extends past
/// the right edge of the screen and a right-aligned message's click lands
/// off-screen. Full-screen windows cover the menu bar and Dock, so reachability
/// tests against full display `frame`s, while nudging a non-fullscreen window
/// clamps into `visibleFrame`.
public enum WeChatWindowReach {
    /// Horizontal inset used by `openSelectionMenu` from either edge of a row.
    public static let defaultBubbleInset: CGFloat = 85
    /// Horizontal inset used by multi-select checkbox clicks from the row's left.
    public static let checkboxInset: CGFloat = 22

    /// Converts an AppKit screen rectangle (primary display bottom-left origin,
    /// y growing upward) into CoreGraphics global coordinates (primary display
    /// top-left origin, y growing downward). Works across all multi-monitor
    /// arrangements (left, right, above, below).
    public static func cgRect(fromAppKit rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// True when `point` falls inside at least one active display's bounds.
    public static func isPointOnScreen(_ point: CGPoint, displays: [CGRect]) -> Bool {
        displays.contains { !$0.isEmpty && $0.contains(point) }
    }

    /// Representative points that must be clickable on screen for a chat
    /// message list: both left/right bubble click columns and the checkbox
    /// column at the top and bottom of the list, the list's scroll midpoint,
    /// and (when `window` provides a bottom composer/multi-select strip) the
    /// center of the bottom multi-select action bar.
    public static func requiredClickPoints(
        list: CGRect,
        window: CGRect? = nil,
        inset: CGFloat = defaultBubbleInset
    ) -> [CGPoint] {
        guard !list.isEmpty else { return [] }
        let bubbleInset = min(inset, list.width / 2)
        let leftX = list.minX + bubbleInset
        let rightX = list.maxX - bubbleInset
        let checkX = list.minX + min(checkboxInset, list.width / 2)
        let verticalInset = min(24, list.height / 2)
        let topY = list.minY + verticalInset
        let bottomY = list.maxY - verticalInset

        var points: [CGPoint] = [
            CGPoint(x: leftX, y: topY),
            CGPoint(x: leftX, y: bottomY),
            CGPoint(x: rightX, y: topY),
            CGPoint(x: rightX, y: bottomY),
            CGPoint(x: checkX, y: topY),
            CGPoint(x: checkX, y: bottomY),
            CGPoint(x: list.midX, y: list.midY),
        ]
        if let window, !window.isEmpty, window.maxY > list.maxY + 20 {
            points.append(CGPoint(x: list.midX, y: (list.maxY + window.maxY) / 2))
        }
        return points
    }

    /// True when every required click point in `list` (and the multi-select bar
    /// below it, if `window` is given) falls on some active display.
    ///
    /// Checks each point against the union of full display `frame`s so both
    /// full-screen windows (extending under the menu bar / Dock) and windows
    /// cleanly spanning two displays are accepted without being moved.
    public static func isListReachable(
        list: CGRect,
        window: CGRect? = nil,
        displays: [CGRect],
        inset: CGFloat = defaultBubbleInset
    ) -> Bool {
        guard !list.isEmpty else { return false }
        guard !displays.isEmpty else { return true }
        return requiredClickPoints(list: list, window: window, inset: inset)
            .allSatisfy { isPointOnScreen($0, displays: displays) }
    }

    /// Computes a clamped window frame on the display holding the largest share
    /// of `window` (or the nearest display if completely off-screen). Preserves
    /// the window's size whenever it fits inside that display's `visibleFrame`,
    /// shrinking only dimensions that exceed the display.
    public static func clampedWindowFrame(window: CGRect, displays: [WeChatDisplay]) -> CGRect? {
        guard !window.isEmpty, !displays.isEmpty else { return nil }
        let target: WeChatDisplay
        if let best = displays
            .map({ ($0, intersectionArea(window, $0.frame)) })
            .filter({ $0.1 > 0 })
            .max(by: { $0.1 < $1.1 })?.0 {
            target = best
        } else {
            let center = CGPoint(x: window.midX, y: window.midY)
            target = displays.min {
                squaredDistance(from: center, to: $0.frame) < squaredDistance(from: center, to: $1.frame)
            } ?? displays[0]
        }
        let bounds = target.visibleFrame.isEmpty ? target.frame : target.visibleFrame
        guard !bounds.isEmpty else { return nil }
        let width = min(window.width, bounds.width)
        let height = min(window.height, bounds.height)
        let x = min(max(window.minX, bounds.minX), bounds.maxX - width)
        let y = min(max(window.minY, bounds.minY), bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = a.intersection(b)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}
