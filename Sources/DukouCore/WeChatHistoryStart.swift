/// The first *message* in a fully materialised list prefix. Time labels and
/// notices above it are not messages. Never persisted or written to diagnostics.
public struct WeChatHistoryStart: Equatable, Sendable {
    public let separators: [String]
    public let label: String

    public init(separators: [String], label: String) {
        self.separators = separators
        self.label = label
    }

    /// A status row can look like a time separator. Check only the prefix:
    /// a message whose body discusses a loading error is still a message.
    public var hasLoadPrompt: Bool {
        let prompts = ["加载中", "正在加载", "加载失败", "重新加载", "点击重试", "查看更多消息", "加载更多",
                       "loading", "failed to load", "try again", "load more", "view more messages"]
        return separators.contains { text in
            let lower = text.lowercased()
            return prompts.contains { lower.contains($0) }
        }
    }

    /// Entering multi-select can prepend the sender. A matching label (in
    /// particular "图片") alone says nothing about where in the list we are.
    public func matchesSelection(_ row: WeChatHistoryStart) -> Bool {
        separators == row.separators && (label == row.label || row.label.hasSuffix(" " + label))
    }

    /// Home can land on a temporary first row while WeChat reads from disk.
    /// Demand the same materialised prefix across a wheel probe and another
    /// Home. A moving, unreadable or still-virtual prefix invalidates the run
    /// of observations. A timeout is never a successful observation.
    public struct Probe {
        public enum Gesture { case home, scroll }
        public private(set) var next: Gesture = .home
        private var candidate: WeChatHistoryStart?

        public init() {}

        public mutating func observe(_ first: WeChatHistoryStart?) -> WeChatHistoryStart? {
            if let first, first == candidate {
                if next == .home { return first }
                next = .home
            } else if next == .scroll {
                candidate = nil
                next = .home
            } else {
                candidate = first
                next = first == nil ? .home : .scroll
            }
            return nil
        }
    }
}

/// A full batch can also be the last one. A short batch is possible only
/// after positively locating the oldest selectable row.
public struct WeChatBatchRange: Equatable, Sendable {
    public let count: Int
    public let reachedStart: Bool

    public init(count: Int, reachedStart: Bool) {
        self.count = count; self.reachedStart = reachedStart
    }

    public static func endpoint(messages: Int, limit: Int, reachedStart: Bool) -> Self? {
        guard reachedStart || messages == limit else { return nil }
        return Self(count: messages, reachedStart: reachedStart)
    }
}
