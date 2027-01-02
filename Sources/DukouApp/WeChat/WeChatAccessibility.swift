import AppKit
import ApplicationServices
import CryptoKit
import DukouCore
import Foundation
import Vision

enum WeChatAutomationError: Error, LocalizedError {
    case notRunning, interfaceHidden, wrongChat, busyChat, focusChanged, historyIncomplete, noMessages
    case selection, loading, unreadable, screenRecording, unsupportedLayout, missingShare, ambiguousReceipt, receiptTimeout, invalidArchive, timeRangeUnavailable
    case noSelectionMenu, notificationInTheWay, resumeLost, historyUnconfirmed, termsNotAccepted, clicksNotAllowed, windowOffScreen
    case control(String)

    var errorDescription: String? {
        switch self {
        case .notRunning: L10n.text("请先打开并登录微信。")
        case .interfaceHidden: L10n.text("微信没有向这个账号开放界面控件，快捷转发用不了，重装或重新授权无效。请在微信里手动多选后转发到 Dukou。")
        case .wrongChat: L10n.text("没有找到唯一匹配的群聊。请先在微信中打开这个群，再重新执行。")
        case .busyChat: L10n.text("请先关闭微信的聊天记录窗口，或退出正在进行的多选、转发。")
        case .focusChanged: L10n.text("前台应用或群聊发生了变化，已停止微信操作。")
        case .historyUnconfirmed: L10n.text("无法确认本机聊天记录的起点。请在微信中检查历史消息是否加载完成后重试。")
        case .historyIncomplete: L10n.text("未能读到范围起点。请缩小范围，或先在微信中加载更早的聊天记录。")
        case .noMessages: L10n.text("这个时间范围内没有消息。")
        case .selection: L10n.text("无法准确选中这一批消息，已停止。请缩小范围后重试。")
        case .loading: L10n.text("微信消息列表尚未稳定。请等待加载完成后重试。")
        case .unreadable: L10n.text("微信显示的消息中有渡口读不出的条目，重试也不会好转，已停止。请把 ~/Library/Logs/Dukou/WeChat/latest.json 附到 GitHub 反馈中。")
        case .screenRecording: L10n.text("这个转发界面需要识别按钮位置。请在系统设置中为渡口开启屏幕录制权限后重试。")
        case .unsupportedLayout: L10n.text("没有定位到“其他应用”按钮，已停止。请保持微信转发窗口完整可见。")
        case .missingShare: L10n.text("没有找到「暂存到渡口」分享入口。请在设置的「入口」中启用它。")
        case .ambiguousReceipt: L10n.text("同时收到了多次分享，无法确认本次文件，已停止自动粘贴。")
        case .receiptTimeout: L10n.text("等待微信导出超时。已收到的文件会保留在暂存架。")
        case .invalidArchive: L10n.text("微信导出的文件为空或无法完整读取，文件已保留。")
        case .timeRangeUnavailable: L10n.text("按时间选取暂未开放，请改用条数。")
        case .noSelectionMenu: L10n.text("右键这一批的起点消息和它相邻的消息，微信都没有弹出“多选”，已停止。请把 ~/Library/Logs/Dukou/WeChat/latest.json 附到 GitHub 反馈中。")
        case .notificationInTheWay: L10n.text("一条系统通知挡住了微信，已停止。请关掉通知后重试。")
        case .resumeLost: L10n.text("没能找回上次中断的位置，可能这期间聊天记录有变动。请从头重新导出，之前已导出的文件仍保留在暂存架。")
        case .clicksNotAllowed: L10n.text("macOS 只允许 Dukou 控制个别应用，这样它能读到微信，但它的鼠标点击会被系统丢弃，所以没有开始。完整权限在「系统设置 › 隐私与安全性 › 系统与App保护覆盖」，是否开启请自行决定。")
        case .termsNotAccepted: L10n.text("微信的《功能使用须知》没有被接受，所以没有导出任何内容。需要导出时请重新执行，并在微信里选择“确定”。")
        case .windowOffScreen: L10n.text("微信窗口有一部分超出了屏幕边缘，无法右键点击消息，已停止。请把微信窗口完整移回屏幕内后重试。")
        case .control(let label): L10n.format("微信没有显示“%@”。请回到普通聊天窗口后重试。", label)
        }
    }
}

/// A worker owns all AX references. Cancelling never releases the forward
/// queue until that worker has stopped posting events and cleaned up its UI.
final class WeChatCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw CancellationError() }
    }
}

private func wcAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

/// One cross-process read per node. Message contents stay in memory; only the
/// external-share control may use a cropped visual fallback.
private struct WCNode {
    /// AXChildren last, so that a row can be read without it.
    static let keys = ["AXRole", "AXIdentifier", "AXTitle", "AXValue", "AXDescription", "AXHelp", "AXPosition", "AXSize", "AXEnabled", "AXChildren"]
    static let rowKeys = Array(keys.dropLast())
    let element: AXUIElement
    let role: String, id: String
    let strings: [String]
    let value: Any?
    /// Always empty for `WCNode.row`.
    /// Asking a message row for its children makes WeChat scroll it into view
    /// (measured on 4.2.2: AXChildren moved the list 33 times in 33 reads,
    /// every other attribute never), so every path that reads list rows must
    /// go through `WCNode.row`.
    let children: [AXUIElement]
    let rect: CGRect
    let enabled: Bool
    let readError: AXError

    init(_ element: AXUIElement) { self.init(element, keys: Self.keys) }

    /// A message row (or any node whose children are not needed), read without
    /// `AXChildren`. Asking a row cut by the edge of the list for them makes
    /// WeChat scroll it into view — measured on 4.1.15, 58 points a read, and
    /// 33/33 reads on 4.2.2 — so a page read that way moves under itself and
    /// its rows come back overlapping.
    static func row(_ element: AXUIElement) -> WCNode { WCNode(element, keys: rowKeys) }

    private init(_ element: AXUIElement, keys: [String]) {
        self.element = element
        var copied: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &copied)
        readError = error
        let values: [Any] = error == .success ? (copied as? [Any] ?? []) : keys.map { wcAttribute(element, $0) ?? NSNull() }
        func get(_ index: Int) -> Any? { values.indices.contains(index) ? values[index] : nil }
        role = get(0) as? String ?? ""
        id = get(1) as? String ?? ""
        value = get(3)
        strings = [2, 3, 4, 5].compactMap { get($0) as? String }.filter { !$0.isEmpty }
        children = get(9) as? [AXUIElement] ?? []
        var point = CGPoint.zero, size = CGSize.zero
        if let p = get(6), CFGetTypeID(p as CFTypeRef) == AXValueGetTypeID() { AXValueGetValue(p as! AXValue, .cgPoint, &point) }
        if let s = get(7), CFGetTypeID(s as CFTypeRef) == AXValueGetTypeID() { AXValueGetValue(s as! AXValue, .cgSize, &size) }
        rect = CGRect(origin: point, size: size)
        enabled = get(8) as? Bool ?? true
    }
    var selected: Bool { (value as? NSNumber)?.boolValue == true }
}

struct WeChatCapture: Sendable {
    /// Newest batch first. Delivery reverses this so attached ZIPs read forward.
    let directories: [URL]
    let batchMessageCounts: [Int]
    let selectedCount: Int
    let messageCount: Int
    /// False when the whole history was exported but its first message could
    /// not be checked a second time afterwards.
    let startRechecked: Bool
    let readSeconds: Double
    let captureSeconds: Double
    let selfSender: String?
}

final class WeChatAccessibility {
    static let bundleIdentifier = "com.tencent.xinWeChat"
    private let app: NSRunningApplication
    private let root: AXUIElement
    private let chat: String
    private let cancellation: WeChatCancellation
    private let progress: (String) -> Void
    /// Asks Dukou's progress capsule to move off a point about to be clicked.
    /// True when it moved. See `makeReachable`.
    private let makeRoom: (CGPoint) -> Bool
    /// For asking what is on top at a point. Never posted to.
    private let systemWide: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, 0.5)
        return element
    }()
    /// What `diagnostics` says of a run, once it is over.
    private var report: (started: Double, outcome: String, count: Int)?
    private var failureName = ""
    /// Where the last click went, and when: a run ended by another app coming
    /// to the front has to say whether that was this click's doing.
    private var lastClick: (point: CGPoint, at: Double)?
    /// Active keyboard-walk state while stepping up through messages, frozen
    /// into `failureContext` if a walk stalls or loses focus before completing.
    private var activeWalk: (current: WeChatFocusReading, element: AXUIElement, messages: Int, keys: Int)?
    private var failureContext: [String: Any] = [:]
    private var ownsSelection = false
    /// The message ticked on entering multi-select is, by its place in the
    /// list, the one that was found and clicked. See `beginSelection`.
    private var anchorKeptItsPlace = false
    private var cleaningUp = false
    private let clock = { ProcessInfo.processInfo.systemUptime }
    private var phase = "open"
    private var scrollCount = 0
    private var scrollSeconds = 0.0
    private var scanSeconds = 0.0
    private var scanCalls = 0
    private var stableSeconds = 0.0
    private var exportSeconds = 0.0
    /// When the last scroll gesture ended, and where the wheel was left.
    /// WeChat needs a beat between gestures or two of them coalesce into one
    /// much smaller movement; spending that beat on the snapshot the engine
    /// needs anyway is free, sleeping through it is not.
    private var lastGestureEnded = 0.0
    private var lastHover: CGPoint?
    /// What this run has learned about the list it is navigating: how far a
    /// unit of scroll moves it, and the shortest gap between gestures WeChat
    /// keeps up with. Kept for the whole run — a second batch of 100 in the
    /// same conversation should not have to feel its way again.
    private var gain = 1.5
    private var gainMeasured = false
    private var gesturePause = WeChatScrollStep.baseGesturePause
    private var deltaCeiling = WeChatScrollStep.maximumDelta
    /// The message list, kept across stability checks. Re-found whenever it
    /// stops answering as itself.
    private var settledList: AXUIElement?
    /// The window this run works in, see `bindChatWindow`.
    private var chatWindow: AXUIElement?
    private var checksSinceChatVerified = 0
    /// One entry per navigation step: requested units, the points the content
    /// actually moved, and how far the target still was. Local diagnostics only.
    private var steps: [[String: Any]] = []
    private var scrollsByPhase: [String: Int] = [:]
    private var clickCount = 0
    private var exportCount = 0
    private var receiptReadRetries = 0
    private var navigationKeys = 0
    private var keyboardMessages = 0
    private var rangeClicks = 0
    private var shiftRangeClicks = 0
    private var locator = ""
    private var visualMilliseconds = 0.0
    private var lastNodeCount = 0
    private var scanTruncated = false
    private var controlFailure: [String: Any]?
    private var resumedBatches = 0
    private var keyboardPins: [String: Int] = [:]
    /// What the prefetch pass cost and what it loaded, for diagnostics only.
    private var prefetchSeconds = 0.0
    private var prefetchRows = 0
    private var prefetchLoaded = 0
    private var prefetchExhausted = false
    private var snapshots: [[String: Any]] = []
    private var unsettled: [String: Any]?
    private var notedOverlays: Set<String> = []
    private var notedListCovers: Set<String> = []
    /// What asking the system what is under each click costs, for the report.
    private var hitTestSeconds = 0.0
    private var hitTests = 0

    init(chat: String, cancellation: WeChatCancellation, progress: @escaping (String) -> Void,
         makeRoom: @escaping (CGPoint) -> Bool = { _ in false }) throws {
        guard AXIsProcessTrusted() else { throw AutoPaste.Failure.notTrusted }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier).first else { throw WeChatAutomationError.notRunning }
        self.app = app
        self.chat = WeChatForwardPreset.normalizedChat(chat)
        self.cancellation = cancellation
        self.progress = progress
        self.makeRoom = makeRoom
        root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1)
    }

    /// Whether macOS lets this process click anywhere at all.
    ///
    /// From 27.3 on Accessibility can be given for chosen apps only, and
    /// `AXIsProcessTrusted` says yes to that. WeChat can then be read, and
    /// every click posted is dropped without an error: a run saw six right
    /// clicks open no menu and reported it as WeChat's doing. Posting to
    /// WeChat's process instead is no way round, its list ignores such clicks.
    private static var mayClick: Bool { AutoPaste.allApplicationsTrusted }

    static func currentChat() throws -> String {
        let probe = try WeChatAccessibility(chat: "", cancellation: WeChatCancellation(), progress: { _ in })
        guard let node = try probe.scan().first(where: { $0.id == "current_chat_name_label" }), let name = node.strings.first else {
            throw probe.interfaceIsHidden ? WeChatAutomationError.interfaceHidden : WeChatAutomationError.wrongChat
        }
        return WeChatForwardPreset.normalizedChat(name)
    }

    /// See `WeChatInterfaceVisibility`. A handful of reads — the windows and
    /// their first level — so the settings panes can ask before the user has
    /// filled anything in. A hidden or minimised WeChat is not judged: what Qt
    /// publishes for a window nobody can see is not evidence about the account.
    static func interfaceVisibility() -> WeChatInterfaceVisibility {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first,
              !app.isHidden else { return .unknown }
        return interfaceVisibility(pid: app.processIdentifier)
    }

    static func interfaceVisibility(pid: pid_t) -> WeChatInterfaceVisibility {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 1)
        let windows = (wcAttribute(root, "AXWindows") as? [AXUIElement] ?? []).filter {
            (wcAttribute($0, "AXMinimized") as? Bool) != true
        }
        return .evaluate(windows.map { window in
            (wcAttribute(window, "AXChildren") as? [AXUIElement] ?? []).map {
                .init(role: wcAttribute($0, "AXRole") as? String ?? "",
                      childCount: (wcAttribute($0, "AXChildren") as? [AXUIElement])?.count ?? 0)
            }
        })
    }

    private var interfaceIsHidden: Bool { Self.interfaceVisibility(pid: app.processIdentifier) == .hidden }

    /// Opens the account pane only for HTML exports and closes only the
    /// settings window this probe created. It never touches account controls,
    /// reads a database, or keeps an identity across account switches.
    func currentAccountNickname() throws -> String? {
        try frontmost()
        let settingsTitles = ["设置", "設定", "Settings", "Preferences", "偏好设置"]
        func settingsWindows() -> [WCNode] {
            (wcAttribute(root, "AXWindows") as? [AXUIElement] ?? []).map(WCNode.init).filter {
                $0.role == "AXWindow" && $0.strings.contains(where: settingsTitles.contains)
            }
        }
        func nickname(_ window: WCNode) -> String? {
            let fields = window.children.map(WCNode.init).map {
                WeChatAccountIdentity.Field(role: $0.role, text: $0.strings.first ?? "")
            }
            return WeChatAccountIdentity.nickname(in: fields)
        }
        // An already-open settings window belongs to the user. Read it as-is;
        // never switch its tab or close it for an optional preview feature.
        let existing = settingsWindows()
        if !existing.isEmpty { return existing.count == 1 ? nickname(existing[0]) : nil }
        guard let menu = wcAttribute(root, "AXMenuBar"), CFGetTypeID(menu) == AXUIElementGetTypeID() else { return nil }
        var queue = [menu as! AXUIElement], index = 0
        var settings: WCNode?
        while index < queue.count && index < 300 {
            if index % 16 == 0 { try check() }
            let node = WCNode(queue[index]); index += 1
            if node.role == "AXMenuItem", node.enabled,
               node.strings.contains(where: settingsTitles.contains),
               wcAttribute(node.element, "AXMenuItemCmdChar") as? String == "," {
                settings = node
                break
            }
            queue.append(contentsOf: node.children)
        }
        guard let settings else { return nil }
        try frontmost()
        // The real menu item supports AXPress even while the menu is closed.
        // No keyboard shortcut can reach the conversation's draft by mistake.
        let result = AXUIElementPerformAction(settings.element, "AXPress" as CFString)
        var ownedWindow: AXUIElement?
        var closed = false
        func closeOwnedSettings() throws {
            if let ownedWindow, let window = settingsWindows().first(where: { CFEqual($0.element, ownedWindow) }) {
                guard let button = wcAttribute(window.element, "AXCloseButton"),
                      CFGetTypeID(button) == AXUIElementGetTypeID(),
                      AXUIElementPerformAction(button as! AXUIElement, "AXPress" as CFString) == .success else {
                    throw WeChatAutomationError.control("关闭设置")
                }
            }
            let deadline = clock() + 0.5
            func isOpen() -> Bool { ownedWindow.map { owned in settingsWindows().contains { CFEqual($0.element, owned) } } ?? false }
            while isOpen(), clock() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            guard !isOpen() else { throw WeChatAutomationError.control("关闭设置") }
            closed = true
            settledList = nil
        }
        defer { if !closed { try? closeOwnedSettings() } }
        var value: String?
        if result == .success || result == .cannotComplete {
            let deadline = clock() + 1
            var window: WCNode?
            repeat {
                let found = settingsWindows()
                if found.count == 1 { window = found[0]; ownedWindow = found[0].element; break }
                // A menu action may already have opened a window when ESC or
                // a focus change arrives. Bind its cleanup target before
                // propagating cancellation; this wait is bounded to one second.
                Thread.sleep(forTimeInterval: 0.02)
            } while clock() < deadline
            try frontmost()
            if let window {
                value = nickname(window)
                if value == nil {
                    let accountTabs = ["账号与存储", "帳號與儲存空間", "Account & Storage", "Account and Storage"]
                    if settingsWindows().contains(where: { CFEqual($0.element, window.element) }),
                       let tab = WCNode(window.element).children.map(WCNode.init).first(where: {
                        $0.role == "AXButton" && $0.strings.contains(where: accountTabs.contains)
                    }), AXUIElementPerformAction(tab.element, "AXPress" as CFString) == .success {
                        // No coordinate fallback for this optional probe: an
                        // unsupported tab leaves identity unknown.
                        let deadline = clock() + 0.6
                        repeat {
                            try frontmost()
                            value = nickname(WCNode(window.element))
                            if value != nil { break }
                            try pause(0.02)
                        } while clock() < deadline
                    }
                }
            }
        }
        try closeOwnedSettings()
        try verifyChat()
        return value
    }

    private func check() throws { if !cleaningUp { try cancellation.check() } }
    private func pause(_ seconds: Double = 0.06) throws {
        try check()
        Thread.sleep(forTimeInterval: seconds)
        try check()
    }
    /// `window` limits the walk to one window; without it all of WeChat is read.
    private func scan(window: AXUIElement? = nil) throws -> [WCNode] {
        let started = clock()
        defer { scanSeconds += clock() - started; scanCalls += 1 }
        var queue = [window ?? root], index = 0, nodes: [WCNode] = []
        while index < queue.count && nodes.count < 2000 {
            if index % 32 == 0 { try check() }
            let node = WCNode(queue[index]); index += 1
            nodes.append(node)
            // Controls are outside the virtualised message subtree. Reading
            // hundreds of empty cells cannot help locate a toolbar or menu.
            if node.role != "AXMenuBar", node.id != "chat_message_list" { queue.append(contentsOf: node.children) }
        }
        lastNodeCount = nodes.count
        // A tree larger than the walk would mean the control being looked for
        // may simply never have been visited.
        scanTruncated = nodes.count >= 2000
        return nodes
    }
    private func matches(_ name: String) -> Bool { WeChatForwardPreset.normalizedChat(name) == chat }
    private func chatMatches(_ nodes: [WCNode]) -> Bool {
        nodes.contains { $0.id == "current_chat_name_label" && $0.strings.contains(where: matches) }
    }
    private func frontmost() throws {
        try check()
        guard !app.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { throw WeChatAutomationError.focusChanged }
    }
    private func verifyChat() throws {
        try frontmost()
        guard chatMatches(try scan(window: chatWindow)) else { throw WeChatAutomationError.focusChanged }
    }
    /// The process whose window would take a click at `point`, asked of the
    /// system rather than assumed. Nil when the system cannot say.
    private func hitTest(_ point: CGPoint) -> (pid: pid_t, element: AXUIElement)? {
        let started = clock()
        defer { hitTestSeconds += clock() - started; hitTests += 1 }
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return (pid, element)
    }

    /// A posted click goes to whatever window is on top at its point, and
    /// nothing about posting it says whether that was WeChat. Two things are
    /// known to sit over WeChat there, both in the top-right corner: Dukou's
    /// own progress capsule — over WeChat whenever WeChat reaches that corner of
    /// the menu-bar screen, which the developer's setup, with WeChat on another
    /// display, never did — and notification banners. The capsule steps aside;
    /// a banner is waited out, and an alert that stays is reported rather than
    /// clicked. Any other window that does not go away is clicked through: not every
    /// window drawn over another takes its clicks.
    private func makeReachable(_ point: CGPoint) throws {
        if makeRoom(point) {
            steps.append(["kind": "capsule-stepped-aside", "phase": phase])
            // Let the window server see the capsule's new frame.
            try pause(0.05)
        }
        let started = clock(), deadline = started + 8
        while let hit = hitTest(point), hit.pid != app.processIdentifier {
            let owner = hit.pid == getpid() ? "dukou" : NSRunningApplication(processIdentifier: hit.pid)?.bundleIdentifier ?? "pid \(hit.pid)"
            guard owner == "com.apple.notificationcenterui" else {
                // WeChat is the active app a moment before its window is on
                // top: brought back from the Dock, it had its first click go
                // into the window still drawn over it. That one leaves by
                // itself. One that does not is waited for once per stage.
                let overlay = owner + "@" + phase
                if !notedOverlays.contains(overlay), clock() - started < 2 { try pause(0.02); try frontmost(); continue }
                if notedOverlays.insert(overlay).inserted {
                    steps.append(["kind": "click-under-other-window", "owner": owner, "phase": phase])
                }
                return
            }
            guard clock() < deadline else {
                steps.append(["kind": "notification-in-the-way", "phase": phase])
                throw WeChatAutomationError.notificationInTheWay
            }
            try pause(0.25)
        }
    }

    /// Waits until the message list is what an event at `point` would reach.
    ///
    /// After a share, WeChat's sheet is gone from the AX tree while its window
    /// still covers the list: the rows read as settled, and a hit test there
    /// answers with the bare window. Measured on 4.2.2, three wheel gestures
    /// went into that cover, the list did not move, and the next batch was
    /// given up as impossible to select. The same gesture works as soon as the
    /// hit test reaches the list, so that is what is waited for.
    ///
    /// A list that is never reached is tried anyway: a build whose hit test
    /// cannot see it must behave as before, and the callers check the outcome.
    private func awaitList(_ list: AXUIElement, at point: CGPoint) throws {
        let started = clock()
        func coverKey() -> String? {
            guard let hit = hitTest(point), hit.pid == app.processIdentifier else { return nil }
            var current: AXUIElement? = hit.element
            for _ in 0..<20 {
                guard let element = current else { break }
                if CFEqual(element, list) { return nil }
                current = parent(of: element)
            }
            let node = WCNode.row(hit.element)
            return "\(phase):\(node.role):\(node.id)"
        }
        guard let initialKey = coverKey() else { return }
        // A persistent cover that already refused to clear in this phase (e.g.
        // a floating group banner, "back to bottom" pill, scrollbar, or a build
        // whose hit test returns AXWindow) must not burn 5 s on every scroll/click.
        guard !notedListCovers.contains(initialKey) else { return }
        var cleared = false
        var lastKey = initialKey
        while !cleared, clock() - started < 5 {
            try pause(0.02)
            try frontmost()
            if let key = coverKey() {
                lastKey = key
            } else {
                cleared = true
            }
        }
        if !cleared {
            notedListCovers.insert(initialKey)
            notedListCovers.insert(lastKey)
        }
        steps.append(["kind": "list-covered", "phase": phase, "cover": lastKey, "cleared": cleared, "seconds": clock() - started])
    }

    private func click(_ point: CGPoint, right: Bool = false, modifiers: CGEventFlags = []) throws {
        try frontmost()
        try makeReachable(point)
        try frontmost()
        let source = CGEventSource(stateID: .privateState)
        let button: CGMouseButton = right ? .right : .left
        guard let down = CGEvent(mouseEventSource: source, mouseType: right ? .rightMouseDown : .leftMouseDown, mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: source, mouseType: right ? .rightMouseUp : .leftMouseUp, mouseCursorPosition: point, mouseButton: button) else { throw AutoPaste.Failure.eventCreationFailed }
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        down.flags = modifiers; up.flags = modifiers
        clickCount += 1
        lastHover = nil
        if !cleaningUp { lastClick = (point, clock()) }
        settledList = nil
        down.post(tap: .cghidEventTap)
        // Always release a posted button, including when cancellation arrives.
        Thread.sleep(forTimeInterval: 0.025)
        up.post(tap: .cghidEventTap)
        try pause()
    }
    private func press(_ node: WCNode) throws {
        try frontmost()
        guard node.enabled else { throw WeChatAutomationError.selection }
        var copied: CFArray?
        AXUIElementCopyActionNames(node.element, &copied)
        if (copied as? [String] ?? []).contains("AXPress") {
            let result = AXUIElementPerformAction(node.element, "AXPress" as CFString)
            if result == .success { try pause(); return }
            // An unacknowledged action may already have happened. Only an
            // explicitly unsupported action permits a synthetic fallback.
            guard result == .actionUnsupported || result == .notImplemented else { throw WeChatAutomationError.selection }
        }
        guard !node.rect.isEmpty else { throw WeChatAutomationError.selection }
        try click(CGPoint(x: node.rect.midX, y: node.rect.midY))
    }
    private func control(_ label: String, in nodes: [WCNode]) -> WCNode? {
        control(in: nodes) { $0 == label || $0 == label + "…" || $0 == label + "..." }
    }
    private func control(_ label: WeChatLabel, in nodes: [WCNode]) -> WCNode? {
        control(in: nodes, matching: label.matches)
    }
    private func control(in nodes: [WCNode], matching: (String) -> Bool) -> WCNode? {
        nodes.first { node in
            ["AXButton", "AXMenuItem", "AXStaticText"].contains(node.role) && node.enabled && !node.rect.isEmpty &&
            node.id != "current_chat_name_label" && !node.id.hasPrefix("session_item_") &&
            node.strings.contains(where: matching)
        }
    }

    /// The same control, found without assuming what kind of thing it is.
    ///
    /// `control` asks for one of the three roles WeChat's own buttons have
    /// answered as. A build that dresses the same row as something else — a
    /// cell, a group, a plain image with a label — puts it out of reach while
    /// it sits on screen, pressable, in front of the user; 选择电脑中的应用 on
    /// macOS 26 is that report. So the fallback drops the role entirely and
    /// keeps only what makes a control a control: enabled, on screen, and
    /// carrying this exact text once spacing is ignored.
    ///
    /// It must also be the only such thing in the tree. Labels like 取消 repeat
    /// across a sheet and its parent window, and pressing the wrong one is
    /// worse than reporting that this could not be found.
    private func looseControl(_ label: WeChatLabel, in nodes: [WCNode]) -> WCNode? {
        let matches = nodes.filter { node in
            node.enabled && !node.rect.isEmpty && node.role != "AXWindow" &&
            node.id != "current_chat_name_label" && !node.id.hasPrefix("session_item_") &&
            node.strings.contains(where: label.matches)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func waitControl(_ label: WeChatLabel, timeout: Double = 2, settled: Bool = false) throws -> WCNode {
        let deadline = clock() + timeout
        var relaxed: WCNode?
        var previous: WCNode?
        var graced = false
        while true {
            try frontmost()
            let nodes = try scan()
            guard chatMatches(nodes) else { throw WeChatAutomationError.focusChanged }
            if let node = control(label, in: nodes) {
                if !settled || previous.map({ CFEqual($0.element, node.element) && $0.rect == node.rect }) == true { return node }
                previous = node
            } else { previous = nil }
            // Kept, not taken: the strict match may still be a frame away, and
            // it is the one that has been verified against this UI.
            relaxed = looseControl(label, in: nodes)
            try pause(0.02)
            guard clock() >= deadline else { continue }
            // A control seen once, on the last look before the deadline, gets
            // the second look that settles it. When a tree walk takes a few
            // hundred milliseconds two of them may not fit in the time at all,
            // and a menu that is plainly up would be reported missing.
            guard settled, previous != nil, !graced else { break }
            graced = true
        }
        if !settled, let relaxed {
            locator = locator.isEmpty ? "loose-control" : locator + "+loose-control"
            return relaxed
        }
        recordControlFailure(label.texts[0])
        throw WeChatAutomationError.control(label.texts[0])
    }

    /// What was on screen when a control could not be found.
    ///
    /// A layout that moves under a new macOS or WeChat build cannot be taught
    /// in advance, and whoever hits it first is not holding a debugger. One
    /// reproduction now leaves behind the role, label and geometry of
    /// everything that was pressable, which is what a fix is made from.
    ///
    /// Message bodies, conversation names and the placeholder cells behind them
    /// are left out: this is a report about controls, and it is a file the user
    /// may well send someone.
    private func recordControlFailure(_ label: String) {
        let nodes = (try? scan()) ?? []
        controlFailure = [
            "label": label,
            "nodeCount": lastNodeCount,
            "scanTruncated": scanTruncated,
            "candidates": nodes.filter {
                // AXCheckBox is a person in the recipient list or a message in
                // the transcript — never a control this searches for, and both
                // carry names this file should not.
                $0.enabled && !$0.rect.isEmpty && $0.role != "AXCheckBox" && $0.role != "AXWindow" &&
                $0.id != "chat_bubble_item_view" && $0.id != "virtual_cell" && !$0.id.hasPrefix("session_item_")
            }.prefix(80).map { node -> [String: Any] in
                ["role": node.role, "id": node.id, "strings": node.strings.map { String($0.prefix(24)) },
                 "rect": [Int(node.rect.minX), Int(node.rect.minY), Int(node.rect.width), Int(node.rect.height)]]
            },
        ]
    }
    private func scroll(_ list: AXUIElement, delta: Int32, settle: Double = WeChatScrollStep.baseGesturePause) throws {
        let started = clock()
        defer { scrollSeconds += clock() - started }
        try frontmost()
        let rect = WCNode.row(list).rect
        guard !rect.isEmpty else { throw WeChatAutomationError.selection }
        let point = CGPoint(x: rect.midX, y: rect.midY)
        let source = CGEventSource(stateID: .privateState)
        // Whatever is left of the gap between gestures, minus everything the
        // caller already spent looking at the result of the last one.
        let remaining = settle - (clock() - lastGestureEnded)
        if remaining > 0 { try pause(remaining) }
        try awaitList(list, at: point)
        // The wheel is already over this list unless something else moved it.
        if lastHover != point {
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            lastHover = point
            try pause(0.025)
        }
        try frontmost()
        func event(_ phase: CGScrollPhase, _ amount: Int32) -> CGEvent? {
            let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: amount, wheel2: 0, wheel3: 0)
            event?.location = point
            event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            return event
        }
        guard let began = event(.began, 0), let changed = event(.changed, delta), let ended = event(.ended, 0) else { throw AutoPaste.Failure.eventCreationFailed }
        // Without gesture phases this WeChat build turns even a 1-unit wheel
        // event into a ~298-point jump. Gesture scrolls retain fine movement.
        began.post(tap: .cghidEventTap)
        do {
            try frontmost()
            scrollCount += 1
            scrollsByPhase[phase, default: 0] += 1
            changed.post(tap: .cghidEventTap)
        } catch { ended.post(tap: .cghidEventTap); throw error }
        ended.post(tap: .cghidEventTap)
        lastGestureEnded = clock()
    }

    /// Qt's list has native Home/End and row-by-row keyboard navigation.
    /// These events go to this process, after verifying the list owns focus;
    /// they must never reach a draft in the composer.
    private func focusList(_ page: Page) throws -> Bool {
        try verifyChat()
        guard AXUIElementSetAttributeValue(page.list.element, "AXFocused" as CFString, kCFBooleanTrue) == .success else { return false }
        let deadline = clock() + 0.3
        repeat {
            if let focused = focusedNode(), CFEqual(focused.element, page.list.element) || page.list.children.contains(where: { CFEqual($0, focused.element) }) { return true }
            try pause(0.002)
        } while clock() < deadline
        return false
    }

    private func parent(of element: AXUIElement) -> AXUIElement? {
        guard let value = wcAttribute(element, "AXParent"), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// True when `element` is `list` itself or a descendant within `maxDepth`
    /// `AXParent` hops. In normal mode, interactive sub-elements inside a
    /// message row can be parented either directly to `list` or to their row.
    private func isInList(_ element: AXUIElement, list: AXUIElement, maxDepth: Int = 6) -> Bool {
        var cursor: AXUIElement? = element
        for _ in 0...maxDepth {
            guard let node = cursor else { return false }
            if CFEqual(node, list) { return true }
            cursor = parent(of: node)
        }
        return false
    }

    private func focusedNode() -> WCNode? {
        guard let value = wcAttribute(root, "AXFocusedUIElement"), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let node = WCNode.row(value as! AXUIElement)
        return node.readError == .success ? node : nil
    }

    /// Where a row in focus stands in the list as it is right now. The list is
    /// read afresh each time: a rebuild leaves nothing of an earlier copy.
    ///
    /// `near` is where it is expected. The rows around it are asked for first,
    /// and all of them only when it is not there: the list grows by every page
    /// a run goes back, and copying a thousand rows for each key doubled the
    /// time a batch took.
    private func focusReading(_ node: WCNode, near: Int? = nil, previous: AXUIElement? = nil) -> WeChatFocusReading {
        guard let list = settledList else { return WeChatFocusReading(index: nil, count: 0, text: node.strings.first ?? "", below: []) }
        func reading(_ rows: [AXUIElement], from start: Int, count: Int) -> WeChatFocusReading? {
            guard let offset = rows.firstIndex(where: { CFEqual($0, node.element) }) else { return nil }
            let trailing = Array(rows[(offset + 1)...].prefix(3))
            let belowNodes = trailing.map(WCNode.row)
            let previousBelow: Bool = {
                guard let previous else { return false }
                for (index, element) in trailing.enumerated() {
                    if CFEqual(element, previous) { return true }
                    // Never skip past a message row, checkbox, virtual cell, or
                    // unreadable row — only a confirmed non-message separator.
                    let candidate = belowNodes[index]
                    if candidate.id == "chat_bubble_item_view" || candidate.id == "virtual_cell" ||
                       candidate.role == "AXCheckBox" || candidate.readError != .success { return false }
                }
                return false
            }()
            return WeChatFocusReading(
                index: start + offset,
                count: count,
                text: node.strings.first ?? "",
                below: belowNodes.prefix { $0.id != "virtual_cell" && $0.readError == .success }.map { $0.strings.first ?? "" },
                previousBelow: previousBelow
            )
        }
        if let near {
            var count: CFIndex = 0, window: CFArray?
            let start = max(0, near - 2)
            // Eight rows: two above the expected one, and the three below
            // whichever of the next few it turns out to be.
            if AXUIElementGetAttributeValueCount(list, "AXChildren" as CFString, &count) == .success, count > start,
               AXUIElementCopyAttributeValues(list, "AXChildren" as CFString, start, 8, &window) == .success,
               let rows = window as? [AXUIElement],
               let found = reading(rows, from: start, count: count), found.index.map({ $0 <= near + 2 }) == true { return found }
        }
        let children = wcAttribute(list, "AXChildren") as? [AXUIElement] ?? []
        return reading(children, from: 0, count: children.count)
            ?? WeChatFocusReading(index: nil, count: children.count, text: node.strings.first ?? "", below: [])
    }

    private func walkSnapshot(_ state: (current: WeChatFocusReading, element: AXUIElement, messages: Int, keys: Int)) -> [String: Any] {
        let focused = focusedNode()
        let seen = focused.map { focusReading($0, near: state.current.index, previous: state.element) }
        return [
            "messages": state.messages,
            "keys": state.keys,
            "walkIndex": state.current.index ?? -1,
            "walkCount": state.current.count,
            "currentEmpty": state.current.text.isEmpty,
            "belowCount": state.current.below.count,
            "seenIndex": seen?.index ?? -1,
            "seenCount": seen?.count ?? -1,
            "sameElement": focused.map { CFEqual($0.element, state.element) } ?? false,
            "sameText": seen.map { $0.text == state.current.text } ?? false,
            "previousBelow": seen?.previousBelow ?? false,
            "seenRole": focused?.role ?? "",
            "seenID": focused?.id ?? "",
        ]
    }

    /// Whether `element` is one of the list's rows, looking where it was last
    /// seen before looking everywhere.
    private func holds(_ list: AXUIElement, _ element: AXUIElement, near: Int?) -> Bool {
        var window: CFArray?
        if let near, AXUIElementCopyAttributeValues(list, "AXChildren" as CFString, max(0, near - 2), 8, &window) == .success,
           (window as? [AXUIElement])?.contains(where: { CFEqual($0, element) }) == true { return true }
        return (wcAttribute(list, "AXChildren") as? [AXUIElement] ?? []).contains { CFEqual($0, element) }
    }

    /// `anywhereInList` also takes focus on what a row holds: outside
    /// multi-select interactive sub-elements (sender avatar, links, quotes,
    /// buttons) take focus on the way up, parented to the list or their row
    /// without appearing in `list.AXChildren`.
    ///
    /// `near` is the index the row in focus was last seen at. With a long
    /// chat loaded the list has many thousand children, and copying them all
    /// for every key was most of the time a batch took.
    private func navigationKey(_ code: CGKeyCode, anywhereInList: Bool = false, near: Int? = nil) throws {
        try frontmost()
        guard let list = settledList, let focused = focusedNode(),
              CFEqual(focused.element, list) || (anywhereInList && isInList(focused.element, list: list))
                || holds(list, focused.element, near: near) else { throw WeChatAutomationError.focusChanged }
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { throw AutoPaste.Failure.eventCreationFailed }
        down.flags = []; up.flags = []
        down.postToPid(app.processIdentifier)
        // A posted key is always released, including on cancellation.
        up.postToPid(app.processIdentifier)
        navigationKeys += 1
    }

    /// Brings WeChat forward from this worker thread.
    ///
    /// Same finding as `AutoPaste.bringToFront`: on macOS 14+
    /// `NSRunningApplication.activate(options:)` is ignored when the caller is
    /// not the frontmost app, and it never restores a minimized window.
    /// Measured from a background process (2026-09-06), only the LaunchServices
    /// door changed the foreground and un-minimized. The completion-handler
    /// form is used because this engine is synchronous and runs on
    /// `WeChatQuickForward.worker` — the semaphore is waited on there, never on
    /// the main thread, which is where the completion may be delivered.
    private func activate() throws {
        try check()
        guard let url = app.bundleURL else { throw WeChatAutomationError.notRunning }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        let opened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in opened.signal() }
        // Capped rather than trusted: the frontmost poll below is the real
        // check, and a LaunchServices call that never calls back must not hang
        // a forward the user can no longer cancel.
        _ = opened.wait(timeout: .now() + 3)
        AutoPaste.restoreWindows(pid: app.processIdentifier)
    }

    /// Finds the window that shows the chat, and brings it to the front.
    ///
    /// A chat can be open in a window of its own beside the main one. The name
    /// used to be looked for in all of WeChat and the message list as well, so
    /// the name could come from one window and the list from another — another
    /// chat's list. And a window behind another is not laid out: its rows read
    /// empty and overlapping (`empty-text+order`), and a click meant for it
    /// goes to the one in front. So a run holds on to one window, and starts
    /// once that window has the keyboard and nothing of WeChat's covers it.
    private static func activeDisplayFrames() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = Array(repeating: CGDirectDisplayID(0), count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }.filter { !$0.isEmpty }
    }

    private static func activeDisplays() -> [WeChatDisplay] {
        let read: () -> [WeChatDisplay] = {
            let screens = NSScreen.screens
            guard let primaryHeight = screens.first?.frame.height, primaryHeight > 0 else { return [] }
            return screens.map { screen in
                WeChatDisplay(
                    frame: WeChatWindowReach.cgRect(fromAppKit: screen.frame, primaryHeight: primaryHeight),
                    visibleFrame: WeChatWindowReach.cgRect(fromAppKit: screen.visibleFrame, primaryHeight: primaryHeight)
                )
            }
        }
        let displays = Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        return displays.isEmpty ? activeDisplayFrames().map { WeChatDisplay(frame: $0, visibleFrame: $0) } : displays
    }

    /// Ensures the chat window's message list is clickable on active displays
    /// before any batch checkpoint is recorded. If a non-fullscreen window
    /// overhangs a screen edge (e.g. putting right-aligned bubble clicks
    /// off-screen), nudges it into its display's visible frame and re-checks.
    private func ensureWindowReachable(window: AXUIElement, list: WCNode) throws -> WCNode {
        let displays = Self.activeDisplays()
        let frames = displays.map(\.frame)
        let initialWindow = WCNode.row(window).rect
        if WeChatWindowReach.isListReachable(list: list.rect, window: initialWindow, displays: frames) {
            return list
        }
        let fullScreen = (wcAttribute(window, "AXFullScreen") as? Bool) == true
        if !fullScreen, !initialWindow.isEmpty,
           let target = WeChatWindowReach.clampedWindowFrame(window: initialWindow, displays: displays) {
            func setPosition(_ origin: CGPoint) {
                var point = origin
                if let value = AXValueCreate(.cgPoint, &point) {
                    AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
                }
            }
            func setSize(_ size: CGSize) {
                var dimensions = size
                if let value = AXValueCreate(.cgSize, &dimensions) {
                    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
                }
            }
            setPosition(target.origin)
            if abs(target.width - initialWindow.width) > 1 || abs(target.height - initialWindow.height) > 1 {
                setSize(target.size)
                setPosition(target.origin)
            }
            let deadline = clock() + 0.5
            var previousListRect: CGRect?
            var latestList = list
            var latestWindowRect = WCNode.row(window).rect
            while clock() < deadline {
                try pause(0.03)
                try frontmost()
                latestWindowRect = WCNode.row(window).rect
                let fresh = WCNode.row(list.element)
                if fresh.readError == .success, !fresh.rect.isEmpty {
                    latestList = fresh
                } else if let refound = (try? scan(window: window))?.first(where: { $0.id == "chat_message_list" && !$0.rect.isEmpty }) {
                    latestList = refound
                }
                let settled = previousListRect == latestList.rect
                previousListRect = latestList.rect
                if settled, WeChatWindowReach.isListReachable(list: latestList.rect, window: latestWindowRect, displays: frames) {
                    break
                }
            }
            let rectArray: (CGRect) -> [Int] = { [Int($0.minX), Int($0.minY), Int($0.width), Int($0.height)] }
            steps.append([
                "kind": "window-nudged",
                "from": rectArray(initialWindow),
                "to": rectArray(target),
                "actual": rectArray(latestWindowRect),
            ])
            settledList = nil
            if WeChatWindowReach.isListReachable(list: latestList.rect, window: latestWindowRect, displays: frames) {
                return latestList
            }
        }
        throw WeChatAutomationError.windowOffScreen
    }

    private func bindChatWindow() throws -> Bool {
        for window in wcAttribute(root, "AXWindows") as? [AXUIElement] ?? [] {
            guard (wcAttribute(window, "AXMinimized") as? Bool) != true else { continue }
            let nodes = try scan(window: window)
            guard chatMatches(nodes), let list = nodes.first(where: { $0.id == "chat_message_list" && !$0.rect.isEmpty }) else { continue }
            chatWindow = window
            settledList = nil
            func inFront() -> Bool {
                guard let focused = wcAttribute(root, "AXFocusedWindow") else { return false }
                return CFEqual(focused, window)
            }
            if !inFront() {
                let started = clock()
                AXUIElementSetAttributeValue(window, "AXMain" as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(window, "AXRaise" as CFString)
                while !inFront(), clock() - started < 3 { try pause(0.02); try frontmost() }
                steps.append(["kind": "chat-window-raised", "inFront": inFront(), "seconds": clock() - started])
            }
            let reachableList = try ensureWindowReachable(window: window, list: list)
            try awaitList(reachableList.element, at: CGPoint(x: reachableList.rect.midX, y: reachableList.rect.midY))
            return true
        }
        return false
    }

    private func openChat() throws {
        try check()
        let wasFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        try activate()
        let deadline = clock() + 3
        while NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier && clock() < deadline { try pause(0.04) }
        try frontmost()
        if !wasFrontmost { try pause(0.15) }
        // Before anything is looked for: an account WeChat shows no controls
        // for fails every search below, and 「没有找到群聊」 would send the user
        // off to fix a name that was never the problem.
        guard !interfaceIsHidden else { throw WeChatAutomationError.interfaceHidden }
        let nodes = try scan()
        guard !nodes.contains(where: { $0.id == "chat_log_message_list" || $0.id == "cancel_btn" }), control(.combineAndForward, in: nodes) == nil else { throw WeChatAutomationError.busyChat }
        if try bindChatWindow() { return }
        let candidates = nodes.filter { node in
            guard node.id.hasPrefix("session_item_"), !node.rect.isEmpty else { return false }
            return matches(String(node.id.dropFirst("session_item_".count))) || node.strings.contains {
                matches($0.components(separatedBy: "\n").first ?? "") || matches($0.components(separatedBy: ",").first ?? "")
            }
        }
        guard candidates.count == 1, let node = candidates.first else { throw WeChatAutomationError.wrongChat }
        try press(node)
        let opened = clock() + 2
        repeat {
            if try bindChatWindow() { return }
            try pause()
        } while clock() < opened
        throw WeChatAutomationError.wrongChat
    }

    private struct Page {
        let list: WCNode
        let rows: [WCNode]
        var signature: String {
            // New messages can change the off-screen child count while this
            // history viewport stays still. Only visible rows need to settle.
            "\(list.rect):" + rows.map { "\($0.role):\($0.rect):\($0.selected):\($0.strings)" }.joined(separator: "|")
        }
        func canCheck(_ row: WCNode) -> Bool {
            list.rect.insetBy(dx: 0, dy: 5).contains(CGPoint(x: row.rect.minX + 22, y: row.rect.midY))
        }
        var data: [WeChatViewportRow] {
            rows.map { WeChatViewportRow(text: $0.strings.first ?? "", y: $0.rect.minY, height: $0.rect.height) }
        }
    }

    /// Require two equal materialized snapshots. An empty/loading AX page is
    /// retried; it is never interpreted as a changed conversation or its end.
    private func stablePage(timeout: Double = 3) throws -> Page {
        let started = clock()
        defer { stableSeconds += clock() - started; checksSinceChatVerified += 1 }
        let deadline = clock() + timeout
        var previous: String?
        // Walking WeChat's whole tree is most of what a navigation step costs,
        // and a step only needs to know whether the list has come to rest — the
        // list answers that itself. The walk is kept for the case where the
        // cached list stops answering, and for one check in eight of the
        // conversation's identity. Content is not left to that check: every
        // step also re-matches the rows it already knew through
        // `WeChatViewport`, which no other conversation can satisfy.
        var verifiedHere = false
        // What the last look saw, and since when the same unreadable rows
        // have held still. Rows that keep an empty label or overlap for a
        // second are how WeChat draws them, not a load waiting to finish.
        var lastLook: (list: WCNode, rows: [WCNode])?
        var stuck: (signature: String, since: Double)?
        repeat {
            try frontmost()
            var found: WCNode?
            if let settledList, checksSinceChatVerified < 8 || verifiedHere {
                let node = WCNode(settledList)
                if node.readError == .success, node.id == "chat_message_list" { found = node }
            }
            if found == nil {
                let nodes = try scan(window: chatWindow)
                guard chatMatches(nodes) else { throw WeChatAutomationError.focusChanged }
                found = nodes.first { $0.id == "chat_message_list" }
                settledList = found?.element
                checksSinceChatVerified = 0
                verifiedHere = true
            }
            if let list = found, list.readError == .success {
                // WeChat exposes an empty virtual_cell prefix, followed by
                // materialised rows ending at the viewport's bottom. Walk
                // that suffix, not every previously loaded placeholder.
                var materialized: [WCNode] = []
                for child in list.children.reversed() {
                    let node = WCNode.row(child)
                    if node.id == "virtual_cell", node.rect.isEmpty { break }
                    materialized.append(node)
                }
                var rows = materialized.reversed().filter {
                    $0.id == "chat_bubble_item_view" && !$0.rect.intersection(list.rect).isNull
                }
                // Keep the general reader for a version with virtual cells
                // after, or interspersed among, its materialised children.
                if rows.isEmpty {
                    rows = list.children.map(WCNode.row).filter {
                        $0.id == "chat_bubble_item_view" && !$0.rect.intersection(list.rect).isNull
                    }
                }
                lastLook = (list, rows)
                let page = Page(list: list, rows: rows)
                if !rows.isEmpty, rows.allSatisfy({ $0.readError == .success && !$0.strings.isEmpty }),
                   zip(rows, rows.dropFirst()).allSatisfy({ $0.rect.minY < $1.rect.minY }) {
                    stuck = nil
                    if page.signature == previous { return page }
                    previous = page.signature
                } else {
                    previous = nil; settledList = nil
                    if rows.isEmpty { stuck = nil }
                    else if stuck?.signature != page.signature { stuck = (page.signature, clock()) }
                }
            } else { settledList = nil; lastLook = nil; stuck = nil }
            // The list settles on its own; this only paces the next look.
            try pause(0.02)
        } while clock() < deadline
        recordUnsettled(lastLook)
        if let stuck, clock() - stuck.since >= 1 { throw WeChatAutomationError.unreadable }
        throw WeChatAutomationError.loading
    }

    /// Which rows kept `stablePage` from returning, so a report's latest.json
    /// says why. Same privacy as `observe`: geometry and hashes, no text.
    private func recordUnsettled(_ look: (list: WCNode, rows: [WCNode])?) {
        guard let look else { unsettled = ["phase": phase, "reason": "no-list"]; return }
        let rows = look.rows
        var reasons: [String] = []
        if rows.isEmpty { reasons.append("no-rows") }
        if rows.contains(where: { $0.strings.isEmpty }) { reasons.append("empty-text") }
        if rows.contains(where: { $0.readError != .success }) { reasons.append("read-error") }
        if zip(rows, rows.dropFirst()).contains(where: { $0.rect.minY >= $1.rect.minY }) { reasons.append("order") }
        unsettled = ["phase": phase, "reason": reasons.isEmpty ? "moving" : reasons.joined(separator: "+"),
            "listY": look.list.rect.minY, "listHeight": look.list.rect.height,
            "rows": rows.prefix(40).map { row -> [String: Any] in
                ["hash": textHash(row), "role": row.role, "y": row.rect.minY, "height": row.rect.height,
                                            "empty": row.strings.isEmpty, "readError": Int(row.readError.rawValue)]
            }]
    }

    private func checkedMessage(_ node: WCNode) throws -> String {
        guard node.role == "AXCheckBox", let label = node.strings.first else { throw WeChatAutomationError.selection }
        return label.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One message read twice: as a plain row, and as a checkbox in
    /// multi-select, where WeChat puts the sender's name in front of it.
    private func sameMessage(normal: WCNode, selecting: WCNode) -> Bool {
        normal.strings.contains { plain in selecting.strings.contains { $0 == plain || $0.hasSuffix(" " + plain) } }
    }

    /// The same message with a translation that arrived between the two looks.
    private func wasTranslated(normal: WCNode, selecting: WCNode) -> Bool {
        normal.strings.contains { plain in selecting.strings.contains { WeChatRowText.isTranslated(plain, selecting: $0) } }
    }

    /// How many rows are below this one in the whole list. WeChat adds and
    /// drops rows at the top, so this stays put when a row's index does not.
    private func rowsBelow(_ node: WCNode, in page: Page) -> Int? {
        page.list.children.lastIndex { CFEqual($0, node.element) }.map { page.list.children.count - $0 - 1 }
    }

    /// Puts WeChat in multi-select with exactly the anchor checked. Also says
    /// whether that took a neighbour's menu: the keyboard row is then wherever
    /// the last checkbox click left it, not on the previous batch's endpoint.
    private func beginSelection(at index: Int, in initialPage: Page) throws -> (String, Page, Bool) {
        phase = "select-anchor-menu"
        anchorKeptItsPlace = false
        guard initialPage.rows.indices.contains(index) else { throw WeChatAutomationError.selection }
        var page = initialPage
        var tracked = WeChatViewport(rows: page.data, anchorIndex: index)
        var failure: Error = WeChatAutomationError.selection
        var menuSeen = false, menuMissed = false
        // Goes straight to the neighbour: the only way to exercise that path
        // on a chat whose messages all have menus. Off unless set by hand —
        // defaults write ~/Library/Preferences/dev.dukou.Dukou.plist
        //   dev.dukou.wechat.forceNeighbourEntry -bool true
        let forceNeighbour = UserDefaults.standard.bool(forKey: "dev.dukou.wechat.forceNeighbourEntry")
        if forceNeighbour { steps.append(["kind": "forced-neighbour-entry"]) }
        // A menu can appear without its click taking effect immediately after
        // scrolling. Retry the whole transition, not just finding the label.
        // Both sides get another chance, using the current boundary geometry.
        for attempt in 0..<(forceNeighbour ? 0 : 4) {
            if attempt > 0 {
                try verifyChat()
                if ownsSelection { try restoreSelection() }
                page = try stablePage()
                do { try tracked.resume(page.data) } catch {
                    steps.append(["kind": "anchor-lost", "attempt": attempt + 1, "rows": page.rows.count])
                    throw WeChatAutomationError.selection
                }
            }
            guard let current = tracked.index(of: 0), page.rows.indices.contains(current) else { throw WeChatAutomationError.selection }
            let node = page.rows[current]
            do {
                let multi: WCNode
                do { multi = try openSelectionMenu(on: node, in: page, attempt: attempt) }
                catch WeChatAutomationError.control { menuMissed = true; throw WeChatAutomationError.control("多选") }
                menuSeen = true
                steps.append(["kind": "selection-menu", "attempt": attempt + 1, "rowY": node.rect.minY,
                              "menuY": multi.rect.minY, "menuX": multi.rect.minX, "menuRole": multi.role])
                // Qt's menu items expose no AXPress. Their popup coordinates
                // must have settled before the synthetic click is posted.
                ownsSelection = true
                try press(multi)
                _ = try waitControl(.combineAndForward, timeout: attempt == 3 ? 2 : 0.5)
                let selectedPage = try stablePage()
                let selected = selectedPage.rows.filter(\.selected)
                guard selected.count == 1, let first = selected.first else { throw WeChatAutomationError.selection }
                // The same row of the list, whatever WeChat has added above it — or
                // at the same screen Y when entering multi-select shrinks the bottom
                // bar and materialises an extra row at the bottom of `AXChildren`.
                let below = rowsBelow(node, in: page)
                let samePlace = abs(node.rect.minY - first.rect.minY) < 3 || (below != nil && below == rowsBelow(first, in: selectedPage))
                guard sameMessage(normal: node, selecting: first) || (samePlace && wasTranslated(normal: node, selecting: first)) else {
                    throw WeChatAutomationError.selection
                }
                anchorKeptItsPlace = samePlace
                observe("anchor-selected", selectedPage)
                return (try checkedMessage(first), selectedPage, false)
            }
            catch is CancellationError { throw CancellationError() }
            catch let error as WeChatAutomationError {
                switch error {
                case .control, .selection: failure = error
                default: throw error
                }
                // A miss of the menu has a step of its own.
                if ownsSelection { steps.append(["kind": "anchor-retry", "attempt": attempt + 1, "reason": "\(error)"]) }
            }
        }
        // Four right clicks on the anchor and not one menu with 多选 — issue
        // #16, the 1601st message of a private chat, no menu at all. A fifth
        // will not differ; the messages either side have menus of their own.
        guard forceNeighbour || (menuMissed && !menuSeen) else { throw failure }
        if let (label, selected) = try enterThroughNeighbour(&tracked) { return (label, selected, true) }
        throw WeChatAutomationError.noSelectionMenu
    }

    /// Right-clicks a message and waits for 多选 in the menu that opens.
    ///
    /// A miss is written down — where on the row the click went, what the
    /// system says is under that point, which menu came up if any — because
    /// "no 多选" alone cannot tell a click beside a bubble from one on another
    /// window or on a message that has no menu. A menu that came up without
    /// 多选 is closed again: left open, it would swallow the next right click.
    private func openSelectionMenu(on node: WCNode, in page: Page, attempt: Int) throws -> WCNode {
        let viewport = page.list.rect
        // Stay in the main body, above a quoted-message preview.
        // A translated message has a second part under the first, with a menu
        // of its own that lacks 多选. Under a one-line message that part is
        // already at 50, so the later tries stay on the first line.
        let depth: CGFloat = attempt < 2 ? 50 : 24
        let y = node.rect.minY + min(depth, node.rect.height / 2)
        guard y > viewport.minY + 4, y < viewport.maxY - 4 else { throw WeChatAutomationError.selection }
        let inset = min(WeChatWindowReach.defaultBubbleInset, node.rect.width / 2)
        let left = attempt.isMultiple(of: 2)
        let point = CGPoint(x: left ? node.rect.minX + inset : node.rect.maxX - inset, y: y)
        let displays = Self.activeDisplayFrames()
        if !displays.isEmpty, !WeChatWindowReach.isPointOnScreen(point, displays: displays) {
            steps.append([
                "kind": "selection-menu-miss", "phase": phase, "attempt": attempt + 1, "side": left ? "left" : "right",
                "dx": Int(point.x - node.rect.minX), "dy": Int(point.y - node.rect.minY),
                "row": [Int(node.rect.minX), Int(node.rect.minY), Int(node.rect.width), Int(node.rect.height)],
                "under": ["owner": "off-screen"],
                "menu": [],
            ])
            throw WeChatAutomationError.windowOffScreen
        }
        try awaitList(page.list.element, at: point)
        try click(point, right: true)
        // Later attempts wait longer. A WeChat holding a couple of thousand
        // loaded rows can be slow to put a menu up, and a menu that turns up
        // after the wait gave up is dismissed, unseen, by the next right click.
        do { return try waitControl(.selectMessages, timeout: [0.5, 0.8, 1.2, 1.6][min(attempt, 3)], settled: true) }
        catch WeChatAutomationError.control {}
        var nodes = try scan()
        if control(.selectMessages, in: nodes) != nil {
            do { return try waitControl(.selectMessages, timeout: 0.3, settled: true) }
            catch WeChatAutomationError.control { nodes = try scan() }
        }
        let menu = openMenuItems(in: nodes, near: point)
        if !menu.isEmpty { try dismissMenu(near: point) }
        steps.append([
            "kind": "selection-menu-miss", "phase": phase, "attempt": attempt + 1, "side": left ? "left" : "right",
            "dx": Int(point.x - node.rect.minX), "dy": Int(point.y - node.rect.minY),
            "row": [Int(node.rect.minX), Int(node.rect.minY), Int(node.rect.width), Int(node.rect.height)],
            "under": describeHit(at: point, row: node),
            // Menu labels are WeChat's, not the user's; kept short regardless.
            "menu": menu.prefix(16).map { item -> [String: Any] in ["label": String((item.strings.first ?? "").prefix(12)), "enabled": item.enabled] },
        ])
        throw WeChatAutomationError.control("多选")
    }

    /// The items of a context menu open near `point` — one opens at the
    /// pointer. Read off the menu itself where WeChat exposes one, so a
    /// build that dresses its items as something other than menu items is
    /// still seen; the scan never enters the menu bar, so its menus are not.
    private func openMenuItems(in nodes: [WCNode], near point: CGPoint) -> [WCNode] {
        func near(_ node: WCNode) -> Bool {
            !node.rect.isEmpty && abs(node.rect.midX - point.x) < 600 && abs(node.rect.midY - point.y) < 800
        }
        let menus = nodes.filter { $0.role == "AXMenu" && near($0) }
        let items = menus.flatMap { $0.children.prefix(24).map(WCNode.init) }
        return items.isEmpty ? nodes.filter { $0.role == "AXMenuItem" && near($0) } : items
    }

    /// Closes a menu a right click opened. Escape, posted as if typed in
    /// WeChat and tagged so the capsule's Escape watch does not take it for
    /// the user stopping the run. Only ever sent with a menu seen open.
    private func dismissMenu(near point: CGPoint) throws {
        try frontmost()
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false) else { throw AutoPaste.Failure.eventCreationFailed }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: MomentsAccessibility.eventTag)
        }
        down.post(tap: .cghidEventTap)
        // A posted key is always released, including on cancellation.
        up.post(tap: .cghidEventTap)
        let deadline = clock() + 0.6
        while clock() < deadline {
            guard !openMenuItems(in: try scan(), near: point).isEmpty else { break }
            try pause(0.03)
        }
    }

    /// What a click at `point` landed on, relative to the row it was aimed at.
    /// Roles, identifiers and geometry only, as everywhere in latest.json.
    private func describeHit(at point: CGPoint, row: WCNode) -> [String: Any] {
        guard let hit = hitTest(point) else {
            let displays = Self.activeDisplayFrames()
            let offScreen = !displays.isEmpty && !WeChatWindowReach.isPointOnScreen(point, displays: displays)
            return ["owner": offScreen ? "off-screen" : "unknown"]
        }
        guard hit.pid == app.processIdentifier else {
            return ["owner": hit.pid == getpid() ? "dukou" : NSRunningApplication(processIdentifier: hit.pid)?.bundleIdentifier ?? "pid \(hit.pid)"]
        }
        var relation = "elsewhere"
        var current: AXUIElement? = hit.element
        for depth in 0..<8 {
            guard let element = current else { break }
            let id = wcAttribute(element, "AXIdentifier") as? String
            if CFEqual(element, row.element) || (id == "chat_bubble_item_view" && WCNode.row(element).rect == row.rect) {
                relation = depth == 0 ? "row" : "inside-row"; break
            }
            if id == "chat_bubble_item_view" { relation = "another-row"; break }
            if id == "chat_message_list" { relation = "list"; break }
            current = wcAttribute(element, "AXParent").flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        }
        let node = WCNode.row(hit.element)
        return ["owner": "wechat", "relation": relation, "role": node.role,
                "id": node.id.hasPrefix("session_item_") ? "session_item_*" : node.id,
                "rect": [Int(node.rect.minX - row.rect.minX), Int(node.rect.minY - row.rect.minY), Int(node.rect.width), Int(node.rect.height)]]
    }

    /// Multi-select entered from the message beside the anchor, then the two
    /// checkboxes swapped: the anchor ticked, the neighbour cleared. Nil when
    /// no neighbour on screen brings up 多选 either.
    private func enterThroughNeighbour(_ tracked: inout WeChatViewport) throws -> (String, Page)? {
        phase = "select-anchor-neighbour"
        // Below first. On a resumed batch that is the previous batch's
        // endpoint, on screen under an anchor scrolled up to the top; the
        // newest message, which starts the first batch, only has one above.
        for offset in [1, -1] {
            let below = offset > 0
            for attempt in 0..<4 {
                // Each try reads the list afresh, as the anchor's own do: a
                // right click that opened nothing may still have moved it.
                try verifyChat()
                if ownsSelection { try restoreSelection() }
                let page = try stablePage()
                do { try tracked.resume(page.data) } catch { throw WeChatAutomationError.selection }
                guard let anchorIndex = tracked.index(of: 0), page.rows.indices.contains(anchorIndex) else { throw WeChatAutomationError.selection }
                guard page.rows.indices.contains(anchorIndex + offset) else {
                    steps.append(["kind": "neighbour-off-screen", "below": below])
                    break
                }
                let anchor = page.rows[anchorIndex], neighbour = page.rows[anchorIndex + offset]
                let multi: WCNode
                do { multi = try openSelectionMenu(on: neighbour, in: page, attempt: attempt) }
                catch WeChatAutomationError.control { continue }
                catch WeChatAutomationError.selection {
                    steps.append(["kind": "neighbour-off-screen", "below": below])
                    break
                }
                ownsSelection = true
                try press(multi)
                _ = try waitControl(.combineAndForward, timeout: 2)
                // The neighbour is the one checked; the anchor is next to it.
                var selecting = try stablePage()
                let checked = selecting.rows.indices.filter { selecting.rows[$0].selected }
                guard checked.count == 1, let at = checked.first, sameMessage(normal: neighbour, selecting: selecting.rows[at]),
                      selecting.rows.indices.contains(below ? at - 1 : at + 1) else { throw WeChatAutomationError.selection }
                let target = selecting.rows[below ? at - 1 : at + 1]
                guard sameMessage(normal: anchor, selecting: target), selecting.canCheck(target) else { throw WeChatAutomationError.selection }
                try toggle(target)
                selecting = try checkedPage(count: 2)
                let pair = selecting.rows.indices.filter { selecting.rows[$0].selected }
                guard pair[1] == pair[0] + 1 else { throw WeChatAutomationError.selection }
                let ticked = selecting.rows[below ? pair[0] : pair[1]], cleared = selecting.rows[below ? pair[1] : pair[0]]
                guard sameMessage(normal: anchor, selecting: ticked), sameMessage(normal: neighbour, selecting: cleared),
                      selecting.canCheck(cleared) else { throw WeChatAutomationError.selection }
                try toggle(cleared)
                selecting = try checkedPage(count: 1)
                guard let first = selecting.rows.first(where: \.selected), sameMessage(normal: anchor, selecting: first) else {
                    throw WeChatAutomationError.selection
                }
                steps.append(["kind": "selection-menu", "via": below ? "newer-neighbour" : "older-neighbour",
                              "attempt": attempt + 1, "rowY": anchor.rect.minY, "menuRole": multi.role])
                observe("anchor-selected", selecting)
                return (try checkedMessage(first), selecting)
            }
        }
        return nil
    }

    /// Ticks or clears one message in multi-select at its checkbox, the spot
    /// the Shift range click uses.
    private func toggle(_ row: WCNode) throws {
        try click(CGPoint(x: row.rect.minX + 22, y: row.rect.midY))
    }

    /// The page once exactly `count` visible messages are ticked. A settled
    /// page can still be the one from before the click: two equal looks only
    /// say nothing moved between them.
    private func checkedPage(count: Int) throws -> Page {
        let deadline = clock() + 1
        while true {
            let page = try stablePage()
            if page.rows.filter(\.selected).count == count { return page }
            guard clock() < deadline else { throw WeChatAutomationError.selection }
            try pause(0.05)
        }
    }

    private struct Selection {
        let range: WeChatBatchRange
        let checkpoint: Checkpoint
    }
    private struct Checkpoint {
        let viewport: WeChatViewport
        let window: AXUIElement
        let windowRect: CGRect
        /// The ordinal the keyboard row was left on, when this batch walked there.
        let keyboardOrdinal: Int?
    }
    private enum SelectionStart { case latest, resume(Checkpoint, ordinal: Int) }

    /// Every navigation stage is bounded in both time and input events. A
    /// repeated viewport also catches oscillation across two different pages.
    private struct NavigationBudget {
        let deadline: Double
        let maximumSteps: Int
        var steps = 0
        var visits: [String: Int] = [:]
        mutating func observe(_ page: Page) throws {
            steps += 1
            visits[page.signature, default: 0] += 1
            guard ProcessInfo.processInfo.systemUptime < deadline, steps <= maximumSteps,
                  visits[page.signature, default: 0] <= 3 else { throw WeChatAutomationError.selection }
        }
    }

    private func window(of page: Page) throws -> WCNode {
        // WeChat's list does not expose AXWindow; its AXParent chain does.
        var current = page.list.element
        for _ in 0..<20 {
            let node = WCNode.row(current)
            if node.role == "AXWindow" { return node }
            guard let parent = wcAttribute(current, "AXParent"), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            current = parent as! AXUIElement
        }
        throw WeChatAutomationError.selection
    }

    private func checkpoint(_ tracked: WeChatViewport, page: Page, keyboardOrdinal: Int? = nil) throws -> Checkpoint {
        let owner = try window(of: page)
        return Checkpoint(viewport: tracked, window: owner.element, windowRect: owner.rect, keyboardOrdinal: keyboardOrdinal)
    }

    /// Rebinds `tracked` by the keyboard row sitting on `ordinal`. A wheel
    /// scroll and a share sheet both leave that row where it was, and unlike a
    /// label it tells one photo from the next. False when the row is off screen
    /// or the shared rows contradict it; the caller then matches content.
    private func pinKeyboardRow(_ tracked: inout WeChatViewport, page: Page, ordinal: Int?, afterLeavingSelection: Bool = false) -> Bool {
        guard let ordinal, let focused = focusedNode(), focused.id == "chat_bubble_item_view",
              let index = page.rows.firstIndex(where: { CFEqual($0.element, focused.element) && $0.strings == focused.strings }) else { return false }
        do { try tracked.pin(page.data, index: index, ordinal: ordinal, afterLeavingSelection: afterLeavingSelection) } catch { return false }
        keyboardPins[phase, default: 0] += 1
        return true
    }

    private func observe(_ label: String, _ page: Page) {
        snapshots.append(["stage": label, "firstY": page.list.rect.minY, "height": page.list.rect.height,
            "rows": page.rows.map { row -> [String: Any] in
                ["hash": textHash(row), "y": row.rect.minY, "height": row.rect.height, "selected": row.selected, "role": row.role]
            }])
        if snapshots.count > 8 { snapshots.removeFirst() }
    }

    private func textHash(_ row: WCNode) -> String {
        SHA256.hash(data: Data((row.strings.first ?? "").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func rangeControl() throws -> WCNode? {
        try scan(window: chatWindow).first { node in
            node.enabled && !node.rect.isEmpty && ["AXStaticText", "AXButton"].contains(node.role) &&
            node.id != "current_chat_name_label" && !node.id.hasPrefix("session_item_") &&
            node.strings.contains {
                WeChatLabel.selectToHere.matches($0) || WeChatLabel.selectionLimit.matches($0)
            }
        }
    }

    private func leaveSelection(page: Page, index: Int) throws -> (Int, Page) {
        let context = try page.rows.map { try checkedMessage($0) }
        try restoreSelection()
        let normal = try stablePage()
        let rebound: Int
        do { rebound = try WeChatMessageContext.resolve(selected: context, target: index, normal: normal.rows.map { $0.strings.first ?? "" }) }
        catch { throw WeChatAutomationError.selection }
        return (rebound, normal)
    }

    /// At the latest message, AXChildren counts loaded slots, including time
    /// separators and system notices. Above the bottom it counts only the
    /// prefix through the visible rows, so it is never a message ordinal.
    private func loadedSlots(_ list: AXUIElement) -> Int {
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(list, "AXChildren" as CFString, &count) == .success else { return 0 }
        return Int(count)
    }

    /// The first `count` rows of `list.AXChildren`, read without copying the
    /// rest of the list. Falls back to the full attribute when a slice fails.
    private func leadingChildren(_ list: AXUIElement, count: Int) -> [AXUIElement] {
        guard count > 0 else { return [] }
        var head: CFArray?
        if AXUIElementCopyAttributeValues(list, "AXChildren" as CFString, 0, count, &head) == .success,
           let rows = head as? [AXUIElement] { return rows }
        return wcAttribute(list, "AXChildren") as? [AXUIElement] ?? []
    }

    /// AXChildren above the viewport are virtual cells. At the top the only
    /// rows allowed before the first bubble are concrete time/notice rows.
    /// A spinner, failed read or placeholder cannot stand in for that prefix.
    private func historyStart(at bubble: WCNode, in children: [AXUIElement]) -> WeChatHistoryStart? {
        guard bubble.id == "chat_bubble_item_view", let label = bubble.strings.first,
              let index = children.firstIndex(where: { CFEqual($0, bubble.element) }) else { return nil }
        var separators: [String] = []
        for child in children.prefix(index) {
            let node = WCNode.row(child)
            guard node.readError == .success, !node.rect.isEmpty, node.role == "AXStaticText",
                  node.id != "virtual_cell", node.id != "chat_bubble_item_view",
                  let text = node.strings.first else { return nil }
            separators.append(text)
        }
        return WeChatHistoryStart(separators: separators, label: label)
    }

    /// Home asks WeChat for another page. Up alone stops at the top of
    /// whatever is already loaded. Probe in normal mode, where an upward
    /// gesture can still fetch history, and check the same edge again after
    /// the final share. No deadline or lack of motion counts as success.
    private func findHistoryStart() throws -> WeChatHistoryStart {
        phase = "history-start"
        progress(L10n.text("正在确认这台 Mac 上最早的消息…"))
        var page = try stablePage()
        // As a share sheet closes WeChat hands focus back to the input field,
        // and can take it off the list again just after it was put there.
        let focusDeadline = clock() + 3
        var refocused = 0
        while try !focusList(page) {
            guard clock() < focusDeadline else { throw WeChatAutomationError.historyUnconfirmed }
            refocused += 1
            try pause(0.1)
            page = try stablePage()
        }
        if refocused > 0 { steps.append(["kind": "history-start-refocus", "tries": refocused]) }
        let owner = try window(of: page)
        var probe = WeChatHistoryStart.Probe()
        var stalled = 0
        let deadline = clock() + 600
        while clock() < deadline {
            try verifyChat()
            let previous = page.signature
            switch probe.next {
            case .home: try navigationKey(115, anywhereInList: true)
            case .scroll: try scroll(page.list.element, delta: WeChatScrollStep.maximumDelta)
            }
            try pause(0.1)
            page = try stablePage(timeout: 5)
            guard CFEqual(try window(of: page).element, owner.element) else { throw WeChatAutomationError.focusChanged }
            func candidate(_ page: Page) -> WeChatHistoryStart? {
                guard let focused = focusedNode(), let first = page.list.children.first,
                      CFEqual(focused.element, first), !focused.rect.isEmpty,
                      focused.rect.minY >= page.list.rect.minY - 2,
                      !focused.rect.intersection(page.list.rect).isNull,
                      let bubble = page.rows.first, bubble.role == "AXStaticText",
                      (wcAttribute(page.list.element, kAXElementBusyAttribute) as? Bool) != true else { return nil }
                return historyStart(at: bubble, in: page.list.children)
            }
            if let edge = candidate(page), !edge.hasLoadPrompt {
                // Give a pending disk load time to prepend rows, even on a
                // short chat where neither the wheel nor Home moves a pixel.
                try pause(1)
                page = try stablePage(timeout: 5)
                try verifyChat()
                guard CFEqual(try window(of: page).element, owner.element) else { throw WeChatAutomationError.focusChanged }
                if candidate(page) == edge {
                    if let confirmed = probe.observe(edge) { return confirmed }
                    stalled = 0
                    continue
                }
            }
            _ = probe.observe(nil)
            stalled = previous == page.signature ? stalled + 1 : 0
            guard stalled < 5 else { throw WeChatAutomationError.historyUnconfirmed }
            if stalled > 0 { try pause(0.5) }
        }
        throw WeChatAutomationError.historyUnconfirmed
    }

    /// Keep requesting the top until history is loaded, then return once. The
    /// wheel fallback is for a list that does not support keyboard focus.
    private func prefetchHistory(target: Int) throws -> Page {
        phase = "prefetch"
        let started = clock()
        defer { prefetchSeconds = clock() - started }
        let deadline = started + WeChatPrefetch.budget(messages: target)
        var page = try returnToLatest(from: try stablePage())
        // A conversation dragged back this far before — earlier in this run, or
        // by the user reading it — has nothing to fetch, and the pass costs
        // nothing beyond the count it just read.
        var loaded = loadedSlots(page.list.element)
        prefetchExhausted = false
        // Home focuses the old first row. Once Qt prepends the next history
        // page, that same focused row moves to index N: N is the number of
        // added slots. This acknowledges loading without an End round trip.
        // Slots are only a prefetch estimate; selection still counts messages.
        if try focusList(page) {
            let padded = target.addingReportingOverflow(max(32, target / 4))
            let slots = padded.overflow ? Int.max : padded.partialValue
            var homes = 0
            while loaded < slots, clock() < deadline, homes < 120 {
                progress(L10n.text("正在加载更早的聊天记录…"))
                guard let previous = focusedNode() else { throw WeChatAutomationError.focusChanged }
                try navigationKey(115) // Home
                homes += 1
                let loadingDeadline = min(deadline, clock() + 2)
                var added = 0
                repeat {
                    try frontmost()
                    // Focus can briefly be a recycled virtual cell while Qt
                    // replaces its children. Wait for a materialised row and
                    // resolve it in this fresh array, never a cached index.
                    if let focused = focusedNode(), focused.id != "virtual_cell", !focused.rect.isEmpty,
                       abs(focused.rect.minY - page.list.rect.minY) < 2,
                       !CFEqual(previous.element, focused.element) || previous.strings != focused.strings,
                       let children = wcAttribute(page.list.element, "AXChildren") as? [AXUIElement],
                       let index = children.firstIndex(where: { CFEqual($0, focused.element) }), index > 0 {
                        added = index
                        break
                    }
                    try pause(0.001)
                } while clock() < loadingDeadline
                guard added > 0 else {
                    if clock() < deadline { prefetchExhausted = true }
                    break
                }
                loaded += added
            }
            if homes > 0 {
                page = try returnToLatest(from: try stablePage(timeout: 5))
                loaded = loadedSlots(page.list.element)
                steps.append(["kind": "prefetch-home", "keys": homes, "loaded": loaded, "exhausted": prefetchExhausted])
            }
            prefetchLoaded = loaded
            return page
        }
        var rounds = 0
        while loaded < target, clock() < deadline, rounds < 3 {
            rounds += 1
            page = try dragBack(from: page, loaded: loaded, target: target, deadline: deadline)
            // The count only means anything back at the newest message, so
            // this is both the return leg and the measurement.
            page = try returnToLatest(from: page)
            let reached = loadedSlots(page.list.element)
            // A round that loaded nothing is at the start of the conversation.
            guard reached > loaded else {
                if clock() < deadline { prefetchExhausted = true }
                break
            }
            loaded = reached
        }
        prefetchLoaded = loaded
        // A gap the pass had to stretch belongs to the history it was reading
        // off disk, not to the loaded rows the batches now scroll over. What it
        // managed to tighten is worth keeping.
        gesturePause = min(gesturePause, WeChatScrollStep.baseGesturePause)
        return page
    }

    /// One climb back through the conversation, from the newest message.
    ///
    /// Nothing here is tracked, clicked or selected — the climb only needs
    /// WeChat to fetch the rows — so gestures go out in bursts with one settled
    /// snapshot per burst instead of per gesture, and the rows a burst covered
    /// are counted from the overlap it left, or estimated past it when it left
    /// none. That estimate is why the caller checks the loaded count afterwards
    /// rather than trusting this to have gone far enough.
    private func dragBack(from start: Page, loaded: Int, target: Int, deadline: Double) throws -> Page {
        phase = "prefetch"
        var page = start
        var travelled = page.rows.count
        var burst = WeChatPrefetch.firstBurst
        var perGesture = WeChatPrefetch.reach(delta: deltaCeiling)
        var idle = 0
        while travelled < target, clock() < deadline {
            progress(L10n.format("正在加载更早的聊天记录 · 已加载 %d 条", max(loaded, travelled)))
            let before = page
            for _ in 0..<burst { try scroll(before.list.element, delta: deltaCeiling, settle: gesturePause) }
            // A conversation being read off disk settles later than one in
            // memory, and this is the pass that meets it there.
            page = try stablePage(timeout: 5)
            guard page.signature != before.signature else {
                // Either the conversation has no more history, or WeChat is
                // still fetching it. One more burst, spaced further apart,
                // tells the two apart.
                idle += 1
                gesturePause = WeChatScrollStep.lengthened(gesturePause)
                if idle >= 2 { break }
                continue
            }
            idle = 0
            let step = WeChatPrefetch.burst(from: before.data, to: page.data,
                                            gestures: burst, delta: deltaCeiling, reach: perGesture)
            travelled += step.rows
            prefetchRows += step.rows
            // A burst that left overlap is one WeChat clamped, and that is the
            // only kind whose reach can be measured. Keeping a plausible one
            // also hands the first batch a measured step instead of a careful.
            if let measured = step.pointsPerGesture {
                let gained = measured / Double(deltaCeiling)
                if WeChatScrollStep.isPlausible(gain: gained) { perGesture = measured; gain = gained; gainMeasured = true }
            }
            burst = WeChatPrefetch.nextBurst(burst, clamped: step.clamped)
            gesturePause = WeChatPrefetch.nextPause(gesturePause, clamped: step.clamped)
        }
        return page
    }

    /// End, for as long as it still gets anywhere.
    ///
    /// A chat left scrolled up reopens there, holding only the messages around
    /// that spot. End then stops on the last row of that window and WeChat
    /// fetches some thirty newer ones under it, so one End looks exactly like
    /// having arrived. It has when neither another End nor a downward wheel
    /// changes anything, twice over. AXChildren only extends to the bottom of
    /// the viewport, so its count tells apart two screens that read the same.
    private func pressEnd(from start: Page) throws -> Page {
        func mark(_ page: Page) -> String { "\(page.list.children.count):" + page.signature }
        var page = start, seen = mark(start), quiet = 0, keys = 0
        let deadline = clock() + 600
        while quiet < 2, clock() < deadline {
            try navigationKey(119)
            keys += 1
            page = try stablePage(timeout: 5)
            if mark(page) == seen {
                try scroll(page.list.element, delta: -WeChatScrollStep.maximumDelta)
                try pause(0.1)
                page = try stablePage(timeout: 5)
            }
            let now = mark(page)
            quiet = now == seen ? quiet + 1 : 0
            seen = now
        }
        if keys > 3 { steps.append(["kind": "return-to-latest", "keys": keys, "settled": quiet == 2]) }
        guard quiet == 2 else { throw WeChatAutomationError.historyIncomplete }
        return page
    }

    /// End jumps through the loaded history immediately. Verified wheel
    /// bursts remain the fallback when native keyboard navigation is absent.
    private func returnToLatest(from start: Page, requireEnd: Bool = false) throws -> Page {
        let resuming = phase
        phase = "return-to-latest"
        defer { phase = resuming }
        var page = start
        if try focusList(page) {
            page = try pressEnd(from: page)
            // Verify End actually focused the final child; a successful key
            // post alone does not establish that this is the latest message.
            // The final row can also be a timestamp or a "拍了拍" notice.
            // End has still reached the bottom when that row has focus and
            // the newest selectable message is visible above it.
            if let last = page.list.children.last, let focused = focusedNode(),
               CFEqual(last, focused.element), !focused.rect.intersection(page.list.rect).isNull,
               let newest = page.rows.last, page.canCheck(newest) { return page }
        }
        guard !requireEnd else { throw WeChatAutomationError.historyUnconfirmed }
        // Usually the list is already where this wants it — every batch anchor
        // comes through here — so the first burst is small enough to find that
        // out cheaply, and doubles only while there is still distance to cover.
        var burst = 2
        var idle = 0
        let deadline = clock() + 45
        while clock() < deadline {
            let before = page.signature
            for _ in 0..<burst {
                try scroll(page.list.element, delta: -WeChatScrollStep.maximumDelta, settle: WeChatScrollStep.minimumGesturePause)
            }
            page = try stablePage(timeout: 5)
            if page.signature == before {
                idle += 1
                if idle >= 2 { return page }
            } else {
                idle = 0
                burst = min(8, burst * 2)
            }
        }
        throw WeChatAutomationError.selection
    }

    /// Walk native row focus, not pixels. One Up crosses even a screen-height
    /// bubble; non-message rows (timestamps/system notices) are not counted.
    /// Wait only until that particular key has changed focus, never a fixed
    /// gesture delay. Count message rows without interpreting their contents.
    private func keyboardRange(from start: Page, limit: Int, endpointFocus: Bool, anchorFillsScreen: Bool, oldest: WeChatHistoryStart?, allowPartialAtStart: Bool = false) throws -> (Page, WeChatViewport, WeChatBatchRange)? {
        guard try focusList(start), var first = focusedNode() else { return nil }
        steps.append(["kind": "keyboard-setup", "focusID": first.id, "role": first.role,
                      "selected": first.selected,
                      "focusIndex": start.list.children.firstIndex(where: { CFEqual($0, first.element) }) ?? -1,
                      "anchorIndex": start.list.children.firstIndex(where: { child in start.rows.contains(where: { $0.selected && CFEqual($0.element, child) }) }) ?? -1])
        // When `AXFocusedUIElement` reports `chat_message_list` (`AXList`), either
        // a screen-tall start message pushed the previous endpoint off-screen
        // below (`anchorFillsScreen`), or entering multi-select for the first
        // time after a normal-mode resume walk cleared Qt's active row. Step Up
        // over non-bubble separators until reaching the first message bubble,
        // then classify according to whether visual boundary adjacency was
        // already verified in `selectBatch`.
        let wokeFromList = CFEqual(first.element, start.list.element)
        var alignPage = start
        if wokeFromList {
            var landed = false
            for _ in 0..<5 {
                let last = first
                try navigationKey(126)
                let deadline = clock() + 2
                var next: WCNode?
                repeat {
                    try frontmost()
                    if let node = focusedNode(), !CFEqual(node.element, start.list.element), !CFEqual(node.element, last.element),
                       node.id != "virtual_cell", !node.rect.isEmpty { next = node; break }
                    try pause(0.001)
                } while clock() < deadline
                guard let next else { break }
                first = next
                if first.id == "chat_bubble_item_view" {
                    landed = first.selected
                    break
                }
            }
            alignPage = try stablePage()
            let wokeAnchorIndex = alignPage.rows.first(where: \.selected).flatMap { anchor in
                alignPage.list.children.firstIndex(where: { CFEqual($0, anchor.element) })
            }
            let wokeFocusIndex = alignPage.list.children.firstIndex(where: { CFEqual($0, first.element) })
            steps.append([
                "kind": "keyboard-row-recovered",
                "landed": landed,
                "endpointFocus": endpointFocus,
                "anchorKeptItsPlace": anchorKeptItsPlace,
                "anchorFillsScreen": anchorFillsScreen,
                "focusID": first.id,
                "focusSelected": first.selected,
                "focusIndex": wokeFocusIndex ?? -1,
                "anchorIndex": wokeAnchorIndex ?? -1,
            ])
        }
        // A native share or multi-select transition rebuilds the list. Align
        // within the live child array, recomputing indices on each step so an
        // unfocusable separator skipped by Qt stops immediately on `first.selected`
        // without overshooting.
        let anchor = alignPage.rows.first(where: \.selected)
        let anchorIndex = anchor.flatMap { anchor in
            alignPage.list.children.firstIndex(where: { CFEqual($0, anchor.element) })
        }
        let focusIndex = alignPage.list.children.firstIndex(where: { CFEqual($0, first.element) })
        let onScreen = !first.rect.isEmpty && !first.rect.intersection(alignPage.list.rect).isNull
        let onlySeparatorsBetween: Bool = {
            guard let anchorIndex, let focusIndex, focusIndex > anchorIndex else { return false }
            return alignPage.list.children[(anchorIndex + 1)..<focusIndex].allSatisfy { WCNode.row($0).id != "chat_bubble_item_view" }
        }()
        switch WeChatKeyboardRecovery.classify(
            isBubble: first.id == "chat_bubble_item_view",
            isSelected: first.selected,
            endpointFocus: endpointFocus,
            anchorKeptItsPlace: anchorKeptItsPlace,
            anchorFillsScreen: anchorFillsScreen,
            wokeFromList: wokeFromList,
            onScreen: onScreen,
            anchorIndex: anchorIndex,
            focusIndex: focusIndex,
            onlySeparatorsBetweenAnchorAndFocus: onlySeparatorsBetween
        ) {
        case .ready:
            break
        case .fallbackToWheel:
            return nil
        case .reject:
            throw WeChatAutomationError.selection
        case .alignToAnchor:
            guard var liveAnchorIndex = anchorIndex, var currentFocusIndex = focusIndex else { return nil }
            let maxSteps = abs(liveAnchorIndex - currentFocusIndex)
            for _ in 0..<maxSteps where !first.selected {
                guard liveAnchorIndex != currentFocusIndex else { break }
                try navigationKey(liveAnchorIndex < currentFocusIndex ? 126 : 125)
                let deadline = clock() + 0.5
                var next: WCNode?
                repeat {
                    try frontmost()
                    if let node = focusedNode(), node.id != "virtual_cell", !node.rect.isEmpty,
                       !CFEqual(node.element, first.element) || node.strings != first.strings { next = node; break }
                    try pause(0.001)
                } while clock() < deadline
                guard let next else {
                    if anchorFillsScreen { throw WeChatAutomationError.selection }
                    return nil
                }
                first = next
                if first.selected { break }
                let liveChildren = (wcAttribute(alignPage.list.element, "AXChildren") as? [AXUIElement]) ?? alignPage.list.children
                guard let updatedFocus = liveChildren.firstIndex(where: { CFEqual($0, first.element) }) else {
                    if anchorFillsScreen { throw WeChatAutomationError.selection }
                    return nil
                }
                currentFocusIndex = updatedFocus
                if let anchor, let updatedAnchor = liveChildren.firstIndex(where: { CFEqual($0, anchor.element) }) {
                    liveAnchorIndex = updatedAnchor
                }
            }
        }
        guard first.selected, first.id == "chat_bubble_item_view", first.role == "AXCheckBox" else { return nil }
        phase = "keyboard-range"
        var previous = first
        var lastBubble = first
        var walk = WeChatFocusWalk(from: focusReading(first))
        var count = 1, rebuilds = 0
        let deadline = clock() + 35
        var keys = 0
        // Only the first materialised bubble after the known separators can
        // finish an all-history batch, even for one row or an exact hundred.
        func endpoint(_ row: WCNode, in children: [AXUIElement]) throws -> WeChatBatchRange? {
            let atStart: Bool
            if let oldest, children.indices.contains(oldest.separators.count),
               CFEqual(children[oldest.separators.count], row.element) {
                // Up seats the bubble against the top, leaving the timestamp
                // virtual. The wheel exposes it without moving keyboard focus.
                var prefix = historyStart(at: row, in: children)
                if prefix == nil, let list = settledList {
                    try scroll(list, delta: WeChatScrollStep.maximumDelta)
                    let top = try stablePage()
                    guard let focused = focusedNode(), CFEqual(focused.element, row.element),
                          let first = top.rows.first, CFEqual(first.element, row.element) else {
                        throw WeChatAutomationError.historyUnconfirmed
                    }
                    prefix = historyStart(at: first, in: top.list.children)
                }
                guard let prefix, oldest.matchesSelection(prefix) else { throw WeChatAutomationError.historyUnconfirmed }
                atStart = true
            } else { atStart = false }
            return WeChatBatchRange.endpoint(messages: count, limit: limit, reachedStart: atStart)
        }
        /// When `.sinceLast` walks back past the initial prefetch without a
        /// pre-probed `oldest` and reaches row 0 with zero child growth, confirm
        /// we sit on the true top of local history and finish the partial batch.
        func confirmUnprobedHistoryStart() throws -> WCNode? {
            guard allowPartialAtStart else { return nil }
            var top = try stablePage()
            guard (wcAttribute(top.list.element, kAXElementBusyAttribute) as? Bool) != true,
                  var firstBubble = top.rows.first, CFEqual(firstBubble.element, lastBubble.element) else { return nil }
            var edge = historyStart(at: firstBubble, in: top.list.children)
            if edge == nil {
                try scroll(top.list.element, delta: WeChatScrollStep.maximumDelta)
                top = try stablePage()
                guard (wcAttribute(top.list.element, kAXElementBusyAttribute) as? Bool) != true,
                      let refreshed = top.rows.first, CFEqual(refreshed.element, lastBubble.element) else { return nil }
                firstBubble = refreshed
                edge = historyStart(at: firstBubble, in: top.list.children)
            }
            guard let edge, !edge.hasLoadPrompt else { return nil }
            // If `Up` stepped onto a leading timestamp separator above the
            // first bubble, step `Down` back onto `firstBubble` so focus pins
            // to the batch endpoint bubble as usual.
            if !CFEqual(previous.element, firstBubble.element) {
                for _ in 0..<max(1, edge.separators.count) {
                    if let focused = focusedNode(), CFEqual(focused.element, firstBubble.element) { break }
                    try navigationKey(125)
                    let downDeadline = clock() + 0.5
                    while clock() < downDeadline {
                        if let focused = focusedNode(), CFEqual(focused.element, firstBubble.element) { break }
                        try pause(0.002)
                    }
                }
            }
            steps.append(["kind": "keyboard-unprobed-history-start", "messages": count, "separators": edge.separators.count])
            return firstBubble
        }
        var batch = try endpoint(first, in: alignPage.list.children)
        while batch == nil {
            guard clock() < deadline, keys < 600 else { throw WeChatAutomationError.selection }
            activeWalk = (walk.current, previous.element, count, keys)
            var topOfPageUnrebound = false
            if walk.isAtTopOfPage {
                // At the very first message no page comes; cap the wait so a
                // short chat doesn't stall for 10 s before trying Up.
                let fetched = min(deadline, clock() + 4)
                var rebound = false
                while clock() < fetched {
                    try frontmost()
                    if let same = focusedNode(), walk.rebind(focusReading(same)) {
                        previous = same
                        if same.id == "chat_bubble_item_view" { lastBubble = same }
                        rebuilds += 1
                        rebound = true
                        activeWalk = (walk.current, previous.element, count, keys)
                        break
                    }
                    try pause(0.002)
                }
                topOfPageUnrebound = !rebound
            }
            try navigationKey(126, near: walk.current.index)
            keys += 1
            activeWalk = (walk.current, previous.element, count, keys)
            // Awaits the step itself, see `WeChatFocusWalk`. The deadline only
            // bounds how long a page of history may take to come off the disk.
            let stepBudget = (allowPartialAtStart && topOfPageUnrebound) ? 1.5 : 10.0
            let changedDeadline = min(deadline, clock() + stepBudget)
            let countBefore = walk.current.count
            let indexBefore = walk.current.index
            var moved: WCNode?
            repeat {
                try frontmost()
                if let next = focusedNode(), next.id != "virtual_cell", !next.rect.isEmpty,
                   !CFEqual(previous.element, next.element) || previous.strings != next.strings,
                   walk.accept(focusReading(next, near: walk.current.index, previous: previous.element)) {
                    moved = next; break
                }
                try pause(0.001)
            } while clock() < changedDeadline
            guard let next = moved else {
                if topOfPageUnrebound, let startBubble = try confirmUnprobedHistoryStart() {
                    previous = startBubble
                    batch = WeChatBatchRange(count: count, reachedStart: true)
                    break
                }
                var detail = walkSnapshot((walk.current, previous.element, count, keys))
                detail["kind"] = "keyboard-stalled"
                steps.append(detail)
                // AX focus support does not imply Up support. Only a first
                // key that left the entire anchor viewport unchanged can
                // fall back; partial traversal must not silently restart.
                if count == 1 {
                    let fresh = try stablePage()
                    if fresh.signature == alignPage.signature { activeWalk = nil; return nil }
                }
                throw WeChatAutomationError.historyIncomplete
            }
            if walk.current.count > countBefore, let before = indexBefore, let after = walk.current.index, after >= before { rebuilds += 1 }
            if next.id == "chat_bubble_item_view" {
                guard next.role == "AXCheckBox", !next.selected else { throw WeChatAutomationError.selection }
                count += 1
                lastBubble = next
                let children = oldest.flatMap { oldest in
                    settledList.map { leadingChildren($0, count: oldest.separators.count + 1) }
                } ?? []
                batch = try endpoint(next, in: children)
            } else {
                guard next.role == "AXStaticText" else { throw WeChatAutomationError.selection }
            }
            previous = next
        }
        activeWalk = nil
        let page = try stablePage()
        phase = "keyboard-arrived"
        observe("keyboard-arrived", page)
        steps.append(["kind": "keyboard", "messages": count, "keys": keys, "rebuilds": rebuilds,
                      "focusIndex": page.rows.firstIndex(where: { CFEqual($0.element, previous.element) }) ?? -1,
                      "labelMatch": page.rows.contains(where: { $0.strings == previous.strings }),
                      "focusedY": previous.rect.minY, "focusedHeight": previous.rect.height])
        guard let index = page.rows.firstIndex(where: { CFEqual($0.element, previous.element) }),
              // Found by element; only the text may have gained a translation.
              page.rows[index].strings == previous.strings ||
                  WeChatRowText.compare(previous.strings.first ?? "", now: page.rows[index].strings.first ?? "") != nil else { throw WeChatAutomationError.selection }
        guard let batch else { throw WeChatAutomationError.selection }
        let tracked = WeChatViewport(rows: page.data, anchorIndex: index, anchorOrdinal: batch.count - 1)
        keyboardMessages += count
        return (page, tracked, batch)
    }

    /// Picks up an interrupted run where it stopped.
    ///
    /// Walks the keyboard row up from the newest message, counting messages as
    /// `keyboardRange` does, until it sits on the last one that run exported.
    /// Outside multi-select, measured on 4.2.0, Up steps through every row of
    /// the list in order, with a stop on the sender's avatar besides. Messages
    /// that arrived in between are counted on the way, by finding the rows
    /// that were newest when that run began. Ends as a batch that had just
    /// exported up to that row would: its endpoint ordinal 0, the next start
    /// one above it.
    private func walkToBoundary(_ earlier: WeChatForwardInterruption, from latest: Page) throws -> SelectionStart {
        phase = "resume-walk"
        let started = clock()
        guard try focusList(latest), let list = settledList else { throw WeChatAutomationError.selection }
        try navigationKey(119, anywhereInList: true) // End
        // The final row can be a time or a notice; counting starts at the
        // first message above it.
        let settled = clock() + 1
        while clock() < settled {
            if let last = (wcAttribute(list, "AXChildren") as? [AXUIElement])?.last, let focused = focusedNode(), CFEqual(last, focused.element) { break }
            try pause(0.01)
        }
        guard var current = focusedNode() else { throw WeChatAutomationError.focusChanged }
        var keys = 0
        var search = WeChatResumeSearch(window: earlier.newest)
        var ordinal = -1
        func count(_ node: WCNode) {
            guard node.id == "chat_bubble_item_view" else { return }
            ordinal += 1
            search.add(WeChatMessageMark(hash: textHash(node), height: node.rect.height))
        }
        func report(_ outcome: String, arrivals: Int? = nil, extra: [String: Any] = [:]) {
            var entry: [String: Any] = [
                "kind": "resume-walk", "outcome": outcome, "exported": earlier.exported, "arrivals": arrivals ?? -1,
                "messages": ordinal + 1, "keys": keys, "candidates": search.candidates.count,
                "window": earlier.newest.count, "seconds": clock() - started,
            ]
            for (k, v) in extra { entry[k] = v }
            steps.append(entry)
        }
        // If `End` left focus on the list itself or on an in-row sub-element
        // (sender avatar, link, button, etc. — none of which appear in
        // `list.AXChildren`), step Up until landing on the first real list
        // child so `WeChatFocusWalk` always starts with a valid index.
        var startReading = focusReading(current)
        if startReading.index == nil {
            var lastStart = current.element
            for _ in 0..<8 where startReading.index == nil {
                guard isInList(lastStart, list: list) else { throw WeChatAutomationError.focusChanged }
                try navigationKey(126, anywhereInList: true)
                keys += 1
                let landedDeadline = clock() + 1
                var landed: (node: WCNode, reading: WeChatFocusReading, kind: WeChatResumeWalkStep)?
                while clock() < landedDeadline {
                    try frontmost()
                    if let next = focusedNode() {
                        let reading = focusReading(next)
                        let kind = WeChatResumeWalkStep.classifyStart(
                            id: next.id,
                            isEmptyRect: next.rect.isEmpty,
                            isList: CFEqual(next.element, list),
                            withinList: isInList(next.element, list: list),
                            sameAsPrevious: CFEqual(lastStart, next.element),
                            readingIndex: reading.index
                        )
                        if kind != .wait {
                            landed = (next, reading, kind)
                            break
                        }
                    }
                    try pause(0.002)
                }
                guard let landed else {
                    let seen = focusedNode()
                    report("start-stalled", extra: [
                        "seenRole": seen?.role ?? "",
                        "seenID": seen?.id ?? "",
                        "withinList": seen.map { isInList($0.element, list: list) } ?? false,
                    ])
                    throw WeChatAutomationError.historyIncomplete
                }
                guard isInList(landed.node.element, list: list) else { throw WeChatAutomationError.focusChanged }
                lastStart = landed.node.element
                if landed.kind == .row {
                    current = landed.node
                    startReading = landed.reading
                }
            }
            guard startReading.index != nil else {
                let seen = focusedNode()
                report("start-stalled", extra: [
                    "seenRole": seen?.role ?? "",
                    "seenID": seen?.id ?? "",
                    "withinList": seen.map { isInList($0.element, list: list) } ?? false,
                ])
                throw WeChatAutomationError.historyIncomplete
            }
        }
        // Outside multi-select, Up may stop on interactive sub-elements inside
        // a message row (sender avatar, links, quotes, fold/action buttons)
        // that are not in `list.AXChildren`. Pass those by while holding every
        // real list row to the same `WeChatFocusWalk` proof as `keyboardRange`.
        var walk = WeChatFocusWalk(from: startReading)
        var lastFocused = current
        var onSubElement = false
        var consecutiveSubElements = 0
        count(current)
        let deadline = started + 30 + Double(earlier.exported + WeChatResumeSearch.maximumArrivals) * 0.05
        var found: Int?
        while true {
            do { found = try search.arrivals() } catch { report("\(error)"); throw WeChatAutomationError.resumeLost }
            if let found, ordinal >= found + earlier.exported - 1 {
                guard ordinal == found + earlier.exported - 1 else { report("overshot", arrivals: found); throw WeChatAutomationError.resumeLost }
                break
            }
            guard clock() < deadline else { report("deadline"); throw WeChatAutomationError.selection }
            if keys % 100 == 0 { progress(L10n.format("正在定位上次中断的位置 · 已数过 %d 条", max(0, ordinal + 1))) }
            activeWalk = (walk.current, current.element, ordinal + 1, keys)
            if !onSubElement, walk.isAtTopOfPage {
                let fetched = min(deadline, clock() + 4)
                while clock() < fetched {
                    try frontmost()
                    if let same = focusedNode(), same.id != "virtual_cell", isInList(same.element, list: list), walk.rebind(focusReading(same)) {
                        current = same
                        lastFocused = same
                        activeWalk = (walk.current, current.element, ordinal + 1, keys)
                        break
                    }
                    try pause(0.002)
                }
            }
            try navigationKey(126, anywhereInList: true)
            keys += 1
            activeWalk = (walk.current, current.element, ordinal + 1, keys)
            // Longer than `keyboardRange` gives a key: over a walk of a
            // thousand keys WeChat was seen to go quiet for more than two
            // seconds. A key not acted on yet is waited for, never pressed
            // again — two that both land move two rows for one counted.
            let changed = min(deadline, clock() + 5)
            var moved: (node: WCNode, kind: WeChatResumeWalkStep)?
            repeat {
                try frontmost()
                if let next = focusedNode(), next.id != "virtual_cell", !next.rect.isEmpty, !CFEqual(next.element, list),
                   !CFEqual(lastFocused.element, next.element) || lastFocused.strings != next.strings {
                    let reading = focusReading(next, near: walk.current.index, previous: current.element)
                    let kind = WeChatResumeWalkStep.classifyStep(
                        walk: &walk,
                        reading: reading,
                        id: next.id,
                        isEmptyRect: next.rect.isEmpty,
                        isList: CFEqual(next.element, list),
                        withinList: isInList(next.element, list: list),
                        sameAsLastFocused: CFEqual(lastFocused.element, next.element),
                        sameAsCurrentRow: CFEqual(current.element, next.element),
                        sameRowStrings: current.strings == next.strings,
                        consecutiveSubElements: consecutiveSubElements
                    )
                    if kind != .wait {
                        moved = (next, kind)
                        break
                    }
                }
                try pause(0.001)
            } while clock() < changed
            // Up does not fetch history the way Home does: this is the top of
            // what WeChat has loaded.
            guard let moved else {
                var extra = walkSnapshot((walk.current, current.element, ordinal + 1, keys))
                extra["onSubElement"] = onSubElement
                extra["consecutiveSubElements"] = consecutiveSubElements
                extra["withinList"] = focusedNode().map { isInList($0.element, list: list) } ?? false
                report("stalled", extra: extra)
                throw WeChatAutomationError.historyIncomplete
            }
            guard isInList(moved.node.element, list: list) else { throw WeChatAutomationError.focusChanged }
            lastFocused = moved.node
            if moved.kind == .subElement {
                onSubElement = true
                consecutiveSubElements += 1
                continue
            }
            onSubElement = false
            consecutiveSubElements = 0
            count(moved.node)
            current = moved.node
        }
        activeWalk = nil
        let page = try stablePage()
        guard current.id == "chat_bubble_item_view",
              let endpoint = page.rows.firstIndex(where: {
                  CFEqual($0.element, current.element) &&
                      ($0.strings == current.strings || WeChatRowText.compare(current.strings.first ?? "", now: $0.strings.first ?? "") != nil)
              }) else {
            report("endpoint-off-page", arrivals: found)
            throw WeChatAutomationError.selection
        }
        report("found", arrivals: found)
        observe("resume-walk", page)
        return .resume(try checkpoint(WeChatViewport(rows: page.data, anchorIndex: endpoint), page: page, keyboardOrdinal: 0), ordinal: 1)
    }

    private func selectBatch(limit requested: Int, start: SelectionStart, latestPage: Page?, oldest: WeChatHistoryStart?, allowPartialAtStart: Bool = false) throws -> Selection {
        phase = "select-anchor"
        let anchorIndex: Int, anchorPage: Page
        var resumedFromKeyboard = false
        var anchorFillsScreen = false
        switch start {
        case .resume(let saved, let ordinal):
            phase = ordinal == 0 ? "time-boundary-anchor" : "next-batch-anchor"
            var page = try stablePage(), tracked = saved.viewport
            // Only a focused list reports its keyboard row, and the share sheet
            // may have taken focus with it. Focusing moves no row on 4.1.13.
            if saved.keyboardOrdinal != nil, try focusList(page) { page = try stablePage() }
            let owner = try window(of: page)
            observe("resume", page)
            let stillSelecting = page.rows.allSatisfy { $0.role == "AXCheckBox" }
            guard CFEqual(owner.element, saved.window), owner.rect == saved.windowRect,
                  stillSelecting || page.rows.allSatisfy({ $0.role == "AXStaticText" }) else { throw WeChatAutomationError.selection }
            // A sheet creates a new observation boundary. No cached AX message
            // handles survive it, and no search starts from an unknown position.
            // External sharing in WeChat 4.1.13 exits multi-select, and the
            // sender prefix disappears. New arrivals may also add or push out
            // visible rows. Reuse the remaining ordered context to continue
            // from the saved boundary, not from the current newest message.
            do { try tracked.resume(page.data, afterLeavingSelection: !stillSelecting) } catch {
                steps.append(["kind": "place-lost-after-share", "rows": page.rows.count, "stillSelecting": stillSelecting])
                throw WeChatAutomationError.selection
            }
            // The previous batch left the keyboard row on its endpoint, one
            // message newer than this anchor. After sharing every photo reads
            // 图片 whoever sent it, and a scroll step over photos reads the same
            // as none; that row does not. The share itself moves nothing, so
            // here the row and the content must agree — if they do not, one of
            // those two premises is gone and neither can be trusted.
            var proof = saved.viewport
            var pinned = pinKeyboardRow(&proof, page: page, ordinal: saved.keyboardOrdinal, afterLeavingSelection: !stillSelecting)
            guard !pinned || proof.firstOrdinal == tracked.firstOrdinal else { throw WeChatAutomationError.selection }
            if !stillSelecting { ownsSelection = false }
            var budget = NavigationBudget(deadline: clock() + 15, maximumSteps: 60)
            while true {
                do { try budget.observe(page) } catch {
                    steps.append(["kind": "anchor-out-of-reach", "steps": budget.steps, "stoodStill": budget.visits[page.signature] ?? 0,
                                  "wanted": ordinal, "first": tracked.firstOrdinal, "rows": page.rows.count,
                                  "topY": page.rows.first?.rect.minY ?? -1, "topHeight": page.rows.first?.rect.height ?? -1])
                    throw error
                }
                let topInset: CGFloat = (oldest != nil || allowPartialAtStart) ? 0 : 4
                if let index = tracked.index(of: ordinal) {
                    let row = page.rows[index]
                    if WeChatRowReach.of(row: row.rect, in: page.list.rect, inset: topInset) == .reachable {
                        // For next batch, the exact adjacent ordinal must be
                        // unchecked; a time trim instead reuses selected newest.
                        guard !stillSelecting || row.selected == (ordinal == 0) else { throw WeChatAutomationError.selection }
                        if ordinal > 0 {
                            // A message as tall as the window pushes the
                            // previous endpoint off it: with its top in view
                            // the two are never on screen together. It has been
                            // followed row by row from beside that endpoint.
                            let previous = tracked.index(of: ordinal - 1)
                            let fillsScreen = previous == nil && index == page.rows.count - 1 && row.rect.maxY >= page.list.rect.maxY - 4
                            guard fillsScreen || previous == index + 1,
                                  !stillSelecting || previous.map({ page.rows[$0].selected }) == true else {
                                steps.append(["kind": "anchor-refused", "index": index, "previous": previous ?? -1, "rows": page.rows.count,
                                              "rowY": row.rect.minY, "rowHeight": row.rect.height, "listY": page.list.rect.minY,
                                              "listHeight": page.list.rect.height])
                                throw WeChatAutomationError.selection
                            }
                            if fillsScreen {
                                anchorFillsScreen = true
                                steps.append(["kind": "anchor-fills-screen", "rowHeight": row.rect.height])
                            }
                        }
                        observe("confirmed-anchor", page)
                        if stillSelecting { (anchorIndex, anchorPage) = try leaveSelection(page: page, index: index) }
                        else { anchorIndex = index; anchorPage = page }
                        resumedBatches += 1
                        resumedFromKeyboard = pinned && ordinal > 0
                        break
                    }
                }
                let delta: Int32
                if let index = tracked.index(of: ordinal) {
                    delta = WeChatRowReach.of(row: page.rows[index].rect, in: page.list.rect, inset: topInset) == .above ? 60 : -60
                } else {
                    // Small enough steps that the keyboard row stays on screen.
                    let step: Int32 = pinned ? 60 : 250
                    delta = ordinal > tracked.firstOrdinal ? step : -step
                }
                try scroll(page.list.element, delta: delta)
                page = try stablePage()
                if pinKeyboardRow(&tracked, page: page, ordinal: saved.keyboardOrdinal) { pinned = true; continue }
                do { try tracked.advance(page.data, older: delta > 0) } catch { throw WeChatAutomationError.selection }
            }
        case .latest:
            // This used to open with one -10_000 gesture. Measured twice on
            // 2026-09-07 against 4.1.13, WeChat clamps a gesture that large to
            // about 50 points — a single message — so it only ever looked like
            // it worked, because the list is normally already at the newest
            // message and the loop stopped on the first unchanged snapshot. A
            // user who had scrolled up first found it could not get home.
            let page: Page
            if let latestPage { page = latestPage }
            else { page = try returnToLatest(from: try stablePage()) }
            guard let latest = page.rows.last, page.canCheck(latest) else { throw WeChatAutomationError.selection }
            anchorIndex = page.rows.count - 1; anchorPage = page
        }
        let (newest, selectedPage, viaNeighbour) = try beginSelection(at: anchorIndex, in: anchorPage)
        phase = "select-range"
        // Every batch needs the exact first visible message before pressing
        // the range button. Track overlapping content and measured motion,
        // never AX child indices. The ZIP itself supplies all message content.
        var page = selectedPage
        guard let index = page.rows.firstIndex(where: \.selected) else { throw WeChatAutomationError.selection }
        var tracked = WeChatViewport(rows: page.data, anchorIndex: index)
        var batch = WeChatBatchRange(count: requested, reachedStart: false)
        if requested == 1 { return Selection(range: batch, checkpoint: try checkpoint(tracked, page: page)) }
        var usedKeyboard = false
        if let (arrived, positioned, actual) = try keyboardRange(
            from: page,
            limit: requested,
            endpointFocus: resumedFromKeyboard && !viaNeighbour,
            anchorFillsScreen: anchorFillsScreen && !viaNeighbour,
            oldest: oldest,
            allowPartialAtStart: allowPartialAtStart
        ) {
            page = arrived; tracked = positioned; batch = actual; usedKeyboard = true
            if batch.count == 1 { return Selection(range: batch, checkpoint: try checkpoint(tracked, page: page)) }
        } else {
            // The wheel path tracks a known ordinal but cannot prove a list boundary.
            guard oldest == nil else { throw WeChatAutomationError.historyUnconfirmed }
            // Setting AXFocused may itself scroll in another Qt version.
            // Rebind before using the wheel fallback's initial ordinal.
            page = try stablePage()
            let selected = page.rows.indices.filter { page.rows[$0].selected }
            guard selected.count == 1, let anchor = selected.first,
                  try checkedMessage(page.rows[anchor]) == newest else { throw WeChatAutomationError.selection }
            tracked = WeChatViewport(rows: page.data, anchorIndex: anchor)
        }
        let limit = batch.count
        phase = "select-range"
        var unchanged = 0
        // Backed off by half whenever a step outruns the viewport tracker.
        var reachFactor = 1.0, overshoots = 0, healthySteps = 0
        var budget = NavigationBudget(deadline: clock() + 35, maximumSteps: 120)
        func capped(_ button: WCNode?) -> Bool {
            button?.strings.contains(where: WeChatLabel.selectionLimit.matches) == true
        }
        while true {
            try budget.observe(page)
            let tallest = page.rows.map(\.rect.height).max() ?? page.list.rect.height
            var delta = WeChatScrollStep.delta(
                reach: WeChatScrollStep.reach(listHeight: page.list.rect.height, tallestRow: tallest,
                                              gainMeasured: gainMeasured, reachFactor: reachFactor),
                gain: gain, ceiling: deltaCeiling
            )
            if let target = tracked.index(of: limit - 1) {
                let row = page.rows[target]
                // A first bubble with no separator can sit flush at the top.
                // There is then no space for the range control's inset. Use
                // the native Shift range and verify every visible checkbox.
                if batch.reachedStart, !viaNeighbour, page.canCheck(row),
                   row.rect.minY < page.list.rect.minY + 4 {
                    try click(CGPoint(x: row.rect.minX + 22, y: row.rect.midY), modifiers: .maskShift)
                    shiftRangeClicks += 1
                    page = try stablePage()
                    guard pinKeyboardRow(&tracked, page: page, ordinal: limit - 1),
                          tracked.index(of: limit - 1) == 0,
                          page.rows.indices.filter({ page.rows[$0].selected }) == Array(0..<min(limit, page.rows.count)) else {
                        throw WeChatAutomationError.selection
                    }
                    return Selection(range: batch, checkpoint: try checkpoint(tracked, page: page))
                }
                // A short interval at the live bottom cannot be scrolled to
                // the top range button. WeChat's native Shift-click selects
                // the visible interval in one action, including quoted rows.
                if unchanged > 0, limit < 100, let newestIndex = tracked.index(of: 0),
                   target < newestIndex, page.canCheck(row), page.canCheck(page.rows[newestIndex]) {
                    if viaNeighbour {
                        // Shift ranges from the last checkbox clicked, and here
                        // that is the neighbour's, cleared: measured on 4.2.0,
                        // it then ticks the one row and nothing between. The
                        // rows are all on screen, so tick them one by one.
                        for index in target..<newestIndex { try toggle(page.rows[index]) }
                    } else {
                        try click(CGPoint(x: row.rect.minX + 22, y: row.rect.midY), modifiers: .maskShift)
                        shiftRangeClicks += 1
                    }
                    page = try stablePage()
                    observe("after-shift-range", page)
                    do { try tracked.resume(page.data) } catch { throw WeChatAutomationError.selection }
                    guard page.rows.indices.filter({ page.rows[$0].selected }) == Array(target...newestIndex) else { throw WeChatAutomationError.selection }
                    return Selection(range: batch, checkpoint: try checkpoint(tracked, page: page))
                }
                // Qt's range button excludes a row flush against its top
                // edge. Native Up aligns exactly there; give it the same
                // small inset as the wheel locator before pressing range.
                if tracked.canSelectRange(endingAt: limit - 1, listTop: page.list.rect.minY,
                                          listHeight: page.list.rect.height, keyboardVerified: usedKeyboard),
                   let button = try rangeControl() {
                    // With the row above cut by the top edge, WeChat counts from
                    // the row taken as the endpoint and still finds more than
                    // this batch. The one-point nudge below cannot change that;
                    // it used to run the budget out a point at a time. A row
                    // above that is whole is WeChat's start instead, and the
                    // nudge does fix that.
                    if capped(button) {
                        if target == 0 || page.rows[target - 1].rect.minY < page.list.rect.minY {
                            try pause(0.15)
                            if capped(try rangeControl()) { observe("range-cap", page); throw WeChatAutomationError.selection }
                            continue
                        }
                    } else if button.strings.contains(where: WeChatLabel.selectToHere.matches) {
                        observe("before-range", page)
                        try press(button)
                        rangeClicks += 1
                        page = try stablePage()
                        observe("after-range", page)
                        if !pinKeyboardRow(&tracked, page: page, ordinal: usedKeyboard ? limit - 1 : nil) {
                            do { try tracked.resume(page.data) } catch { throw WeChatAutomationError.selection }
                        }
                        guard let endpoint = tracked.index(of: limit - 1), page.rows[endpoint].selected else { throw WeChatAutomationError.selection }
                        return Selection(range: batch, checkpoint: try checkpoint(tracked, page: page, keyboardOrdinal: usedKeyboard ? limit - 1 : nil))
                    }
                }
                let distance = page.list.rect.minY + 8 - row.rect.minY
                let amount = Int((distance / max(1, gain)).rounded())
                delta = Int32(max(-250, min(250, amount == 0 ? (distance >= 0 ? 1 : -1) : amount)))
            }
            let before = page
            try scroll(page.list.element, delta: delta, settle: gesturePause)
            page = try stablePage()
            unchanged = page.signature == before.signature ? unchanged + 1 : 0
            guard unchanged < 3 else { throw WeChatAutomationError.historyIncomplete }
            // The keyboard row is this batch's endpoint. A burst of photos from
            // one sender reads the same whether the nudge moved the list or not,
            // and taking it as unmoved counted the batch past a hundred.
            if !pinKeyboardRow(&tracked, page: page, ordinal: usedKeyboard ? limit - 1 : nil) {
                do { try tracked.advance(page.data, older: delta > 0) }
                catch {
                    // The step outran the tracker: nothing in the new view is also
                    // in the old one. Scrolling back the same amount returns to a
                    // view the tracker still recognises, so a step that reached too
                    // far costs one extra step instead of the whole selection.
                    guard overshoots < 2 else { throw WeChatAutomationError.selection }
                    overshoots += 1
                    reachFactor = max(0.4, reachFactor / 2)
                    try scroll(page.list.element, delta: -delta)
                    page = try stablePage()
                    do { try tracked.advance(page.data, older: delta < 0) }
                    catch { throw WeChatAutomationError.selection }
                    continue
                }
            }
            let measured = abs(tracked.lastDisplacement / Double(delta))
            if steps.count < 200 {
                steps.append(["delta": Int(delta), "moved": Int(tracked.lastDisplacement.rounded()),
                              "gain": (measured * 100).rounded() / 100, "pause": (gesturePause * 100).rounded() / 100,
                              "ordinal": tracked.firstOrdinal, "want": limit - 1])
            }
            if WeChatScrollStep.isPlausible(gain: measured) {
                gain = measured; gainMeasured = true
                reachFactor = min(1, reachFactor * 1.5)
                healthySteps += 1
                gesturePause = WeChatScrollStep.shortened(gesturePause, healthySteps: healthySteps)
            } else if measured < 0.4 {
                // The gesture was clamped — WeChat is loading older history.
                // Steering by this would ask for a larger gesture and clamp
                // harder; wait longer for the load instead.
                healthySteps = 0
                gesturePause = WeChatScrollStep.lengthened(gesturePause)
                deltaCeiling = max(300, deltaCeiling / 2)
            }
        }
    }

    /// The forward sheet, once it has finished arriving.
    ///
    /// Waited for rather than sampled: 取消 is up before the sheet has settled,
    /// and one look immediately after it has been seen to find no 确定 at all
    /// and call the layout unsupported for a sheet that was merely animating.
    ///
    /// 确定 must still be disabled. It enables the moment a recipient is
    /// selected, so requiring it off is also the check that nothing has been
    /// selected by accident before this clicks anything.
    private func recipientSheet(timeout: Double = 2) throws -> (WCNode, WCNode, WCNode) {
        let deadline = clock() + timeout
        repeat {
            let nodes = try scan()
            if let cancel = nodes.first(where: { $0.id == "cancel_btn" }),
               let confirm = nodes.first(where: { $0.id == "confirm_btn" }), !confirm.enabled {
                var current = cancel.element
                for _ in 0..<10 {
                    let node = WCNode.row(current)
                    if node.role == "AXSheet", node.rect.contains(cancel.rect), node.rect.contains(confirm.rect) { return (node, cancel, confirm) }
                    guard let parent = wcAttribute(current, "AXParent"), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                    current = parent as! AXUIElement
                }
            }
            try pause(0.04)
        } while clock() < deadline
        recordControlFailure("recipient-sheet")
        throw WeChatAutomationError.unsupportedLayout
    }

    /// Where 其他应用 is, from the shape of the list it lives in.
    ///
    /// The row sits in the recipient list, below whatever promotions WeChat is
    /// showing and above the contacts. There is one promotion per companion app
    /// installed — 企业微信, WorkBuddy — so there may be none, one or two of
    /// them, and the row moves down by one strip for each. A fixed offset from
    /// the sheet could only ever match one of those: this machine has one
    /// promotion, macOS 26 with none put the row 125 points higher, and the old
    /// offset landed in the contact list, which is a click that selects a
    /// person rather than one that misses.
    ///
    /// What does hold across all three is the order and the labels. Promotions
    /// and the tab row carry no accessibility label; every contact carries its
    /// name. So the tab row is the last unlabelled row before the first labelled
    /// one, however many strips are stacked above it — checked against this
    /// machine, where it lands on exactly the point the old offset computed.
    ///
    /// Horizontally the row is 最近聊天 | 创建聊天 | 其他应用 and this is the
    /// third of them. On 4.1.13 the text of 转发到其他应用 spans 0.62–0.95 of a
    /// 320-point list; 4.1.15 widened the list to 344 and shortened the label,
    /// whose button spans 258–320, or 0.75–0.93. The old 0.766 hit that button 5
    /// points from its left edge. 0.84 is the middle of where the two bands
    /// overlap, 34 points short of the end of the longer label. The proportion
    /// does not move with the promotions; only the row does.
    private func externalShareRow(in nodes: [WCNode]) -> CGPoint? {
        guard let list = nodes.first(where: { $0.id == "sp_to_select_contact_list" }), !list.rect.isEmpty else { return nil }
        // Only the head of the list matters, and reading every contact would be
        // one cross-process read per person in the address book.
        let rows = list.children.prefix(12).map(WCNode.row)
            .filter { $0.role == "AXCheckBox" && !$0.rect.isEmpty }
            .sorted { $0.rect.minY < $1.rect.minY }
        guard let firstNamed = rows.firstIndex(where: { !$0.strings.isEmpty }), firstNamed > 0 else { return nil }
        let tabs = rows[firstNamed - 1]
        guard tabs.rect.width > 0, list.rect.contains(tabs.rect) else { return nil }
        return CGPoint(x: tabs.rect.minX + tabs.rect.width * 0.84, y: tabs.rect.midY)
    }

    /// Where 其他应用 is, read off the sheet.
    ///
    /// WeChat draws this row itself: it is in neither of the two conversations
    /// this has been tried against, by role or by text, so there is nothing to
    /// press and nothing to measure from. It has to be looked at.
    ///
    /// It used to be a measured offset from the sheet's corner, which cost no
    /// permission and was only ever right by luck. What sits above the row is a
    /// stack of promotions for whatever else the user has installed — 企业微信,
    /// WorkBuddy — so the row moves down by one strip per promotion, and the
    /// developer's own machine happened to have exactly one. macOS 26 with none
    /// of them put the row 125 points above where the offset aimed, which on
    /// that layout is inside the recipient list: not a click that misses, a
    /// click that selects somebody. The sheet's outer size and its buttons stay
    /// where they were through all of it, so no check on the outline can tell
    /// the layouts apart.
    private func externalSharePoint(_ sheet: WCNode) throws -> CGPoint {
        guard CGPreflightScreenCaptureAccess() else { throw WeChatAutomationError.screenRecording }
        let started = clock()
        // The left column, down far enough to still contain the row when the
        // promotions above it are at their tallest. Each installed companion
        // app (企业微信, WorkBuddy) adds a strip of about 125 points, and two of
        // them push the row to roughly 330 — past the 269 this used to read,
        // which would have found nothing and reported an unsupported layout.
        // Reading more costs a few milliseconds; the recipient names it takes
        // in cannot be mistaken for the label being searched for.
        let crop = CGRect(x: floor(sheet.rect.minX), y: floor(sheet.rect.minY),
                          width: floor(sheet.rect.width * 0.45), height: floor(sheet.rect.height * 0.78))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dukou-control-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("control.png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-R\(Int(crop.minX)),\(Int(crop.minY)),\(Int(crop.width)),\(Int(crop.height))", url.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try frontmost()
        try process.run()
        let deadline = clock() + 5
        while process.isRunning && clock() < deadline {
            do { try pause(0.04) } catch { process.terminate(); throw error }
        }
        if process.isRunning { process.terminate(); throw WeChatAutomationError.unsupportedLayout }
        guard process.terminationStatus == 0 else { throw WeChatAutomationError.unsupportedLayout }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Fixed labels. Latin script and the language model that
        // second-guesses words are both work for a phrase that is either there
        // exactly or is not the one being looked for.
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = false
        request.customWords = WeChatLabel.otherApps.texts
        try VNImageRequestHandler(url: url).perform([request])
        let matches = (request.results ?? []).filter { observation in
            observation.topCandidates(3).contains { WeChatLabel.otherApps.matches($0.string) }
        }
        guard matches.count == 1, let match = matches.first,
              try recipientSheet().0.rect == sheet.rect else { throw WeChatAutomationError.unsupportedLayout }
        visualMilliseconds += (clock() - started) * 1000
        locator = "cropped-vision"
        return CGPoint(x: crop.minX + match.boundingBox.midX * crop.width, y: crop.minY + (1 - match.boundingBox.midY) * crop.height)
    }

    private func shareEntry(in nodes: [WCNode]) -> WCNode? {
        control("暂存到渡口", in: nodes) ?? control("添加到 Dukou", in: nodes) ?? control("Stash in Dukou", in: nodes)
    }

    /// Dukou's row in whatever 其他应用 opened.
    ///
    /// 4.1.13 opens a short menu first — a promotion or two above 选择电脑中的应用,
    /// whose submenu is the list of apps. 4.1.15 dropped that layer and lists the
    /// apps straight away, so waiting for 选择电脑中的应用 there timed out with
    /// Dukou's row already on screen (issue #10). Every scan looks for both, and
    /// whichever turns up decides: neither build waits out the other's timeout.
    /// Whether WeChat owns the window drawn on top at `point`. The AX tree and
    /// its hit test know a menu before the window server shows it, and a click
    /// posted in between goes to whatever is behind: on 4.2.2 a browser came to
    /// the front 22 ms after the share menu appeared, and that ended the run.
    private func isOnTop(at point: CGPoint) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return true }
        for window in windows where (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 {
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.contains(point) else { continue }
            let owner = window[kCGWindowOwnerPID as String] as? pid_t
            if owner == app.processIdentifier { return true }
            // Dukou's own capsule steps aside when the click is made; the Dock
            // keeps a clear full-screen window whose localized name varies.
            if owner == getpid() { continue }
            if let owner, NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == "com.apple.dock" { continue }
            return false
        }
        return true
    }

    /// The share entry, once its menu is on screen and has stopped moving.
    private func waitShareEntry() throws -> WCNode {
        let started = clock()
        var last: CGRect?, seen: Double?, waited = false
        var deadline = started + 4
        var submenu = false
        // Two looks that agree, both with WeChat's menu on top. Some windows
        // stay over everything and let clicks through: after a while the menu
        // is clicked as it always was.
        func settled(_ node: WCNode) -> Bool {
            let now = clock()
            let first = seen ?? now
            if seen == nil {
                seen = first
                // Once the item is in the tree, give the 1.5s on-top grace room
                // to finish even if the item appeared near the search deadline.
                deadline = max(deadline, first + 2)
            }
            let onTop = isOnTop(at: CGPoint(x: node.rect.midX, y: node.rect.midY))
            if !onTop, !waited { waited = true; steps.append(["kind": "share-menu-not-on-top-yet"]) }
            defer { last = node.rect }
            return last == node.rect && (onTop || now - first > 1.5)
        }
        repeat {
            try frontmost()
            let nodes = try scan()
            if let share = shareEntry(in: nodes) {
                if settled(share) { return share }
                try pause(0.02)
                continue
            }
            if !submenu {
                guard chatMatches(nodes) else { throw WeChatAutomationError.focusChanged }
                // The loose match only once the strict one has had the two
                // seconds `waitControl` always gave it: that one has been
                // verified against this UI.
                var more = control(.chooseApp, in: nodes)
                if more == nil, clock() - started >= 2, let relaxed = looseControl(.chooseApp, in: nodes) {
                    locator = locator.isEmpty ? "loose-control" : locator + "+loose-control"
                    more = relaxed
                }
                if let more {
                    guard settled(more) else { try pause(0.02); continue }
                    try press(more)
                    last = nil; seen = nil; waited = false
                    submenu = true
                    deadline = clock() + 4
                }
            }
            try pause(0.02)
        } while clock() < deadline
        if submenu { throw WeChatAutomationError.missingShare }
        recordControlFailure("暂存到渡口")
        throw WeChatAutomationError.control("暂存到渡口")
    }

    /// 确定 on the sheet 4.1.15 puts up once Dukou's row is pressed —
    /// 即将离开微信，打开其他应用 — without which nothing is handed over and the
    /// receipt wait runs out. AXPress on its buttons reports success and changes
    /// nothing, so it is clicked where it is drawn.
    private func leaveConfirmation(in nodes: [WCNode]) -> WCNode? {
        guard let prompt = nodes.first(where: { $0.role == "AXStaticText" && $0.strings.contains(where: WeChatLabel.isLeavingPrompt) }),
              let sheet = nodes.first(where: { $0.role == "AXSheet" && $0.rect.contains(prompt.rect) }) else { return nil }
        let ok = nodes.filter { $0.role == "AXButton" && $0.enabled && sheet.rect.contains($0.rect) && $0.strings.contains(where: WeChatLabel.confirm.matches) }
        return ok.count == 1 ? ok.first : nil
    }

    /// The only button of the ZIP notice; nil if it ever has a choice to make.
    private func zipNoticeButton(in nodes: [WCNode]) -> WCNode? {
        guard let notice = nodes.first(where: { $0.role == "AXStaticText" && $0.strings.contains(where: WeChatLabel.isZipNotice) }),
              let sheet = nodes.first(where: { $0.role == "AXSheet" && $0.rect.contains(notice.rect) }) else { return nil }
        let buttons = nodes.filter { $0.role == "AXButton" && $0.enabled && sheet.rect.contains($0.rect) }
        return buttons.count == 1 ? buttons.first : nil
    }

    private func hasUsageNotice(_ nodes: [WCNode]) -> Bool {
        nodes.contains { notice in
            notice.role == "AXStaticText" && notice.strings.contains(where: WeChatLabel.isUsageNotice) &&
            nodes.contains { $0.role == "AXSheet" && $0.rect.contains(notice.rect) }
        }
    }

    private func readyIDs(at ready: URL) throws -> Set<String> {
        var retries = 0
        while true {
            try check()
            do {
                return Set(try FileManager.default.contentsOfDirectory(at: ready, includingPropertiesForKeys: nil).map(\.lastPathComponent).filter { UUID(uuidString: $0) != nil })
            } catch {
                let cocoa = error as NSError
                let causes = [cocoa, cocoa.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }
                // Foundation can wrap readdir's EINTR in NSFileReadUnknownError.
                // Retrying this read does not repeat any sharing UI action.
                guard retries < 3, causes.contains(where: { $0.domain == NSPOSIXErrorDomain && $0.code == Int(EINTR) }) else { throw error }
                retries += 1
                receiptReadRetries += 1
                try pause(0.002)
            }
        }
    }

    private func nativeExport(ready: URL, shelfExtension: URL) throws -> URL {
        phase = "export"
        let exportStarted = clock()
        defer { exportSeconds += clock() - exportStarted }
        func ids() throws -> Set<String> {
            try readyIDs(at: ready)
        }
        let baseline = try ids()
        let installed = Bundle(url: shelfExtension)
        guard installed?.bundleIdentifier == "dev.dukou.Dukou.Share", installed?.object(forInfoDictionaryKey: "DKShareAction") as? String == "shelf" else { throw WeChatAutomationError.missingShare }
        // Switched off, the entry is installed but missing from WeChat's list,
        // and on 4.1.15 that list opens with nothing to tell it from a missed
        // click. Only a definite off stops here: a pkd too slow to answer is no
        // reason to refuse a forward that would have worked.
        guard ShareEntryProbe.probe("dev.dukou.Dukou.Share") != .disabled else { throw WeChatAutomationError.missingShare }
        try press(try waitControl(.combineAndForward))
        let sheetNodes = try forwardSheet()
        // Worth asking twice before falling back to geometry: whatever the row
        // is dressed as, being able to press it directly beats aiming at it.
        if let external = control(.otherApps, in: sheetNodes) ?? looseControl(.otherApps, in: sheetNodes) {
            locator = "accessibility"
            try press(external)
        } else if let row = externalShareRow(in: sheetNodes) {
            locator = "list-row"
            try click(row)
        } else {
            // Last resort, and the only path that costs a permission: the list
            // is not shaped the way any build so far has shaped it.
            // recipientSheet also asserts 确定 is still disabled, so a stray
            // selection would be caught before anything is clicked.
            let (sheet, _, _) = try recipientSheet()
            try click(try externalSharePoint(sheet))
        }
        // Never retry a possibly successful click. Verify the next UI state.
        try press(try waitShareEntry())
        var confirmed = false, lastLook = 0.0, askedTerms = false
        var receiptDeadline = clock() + 45
        repeat {
            // Looked for every quarter second rather than every turn: this loop
            // also waits out WeChat packing a large export, and older builds
            // never ask at all.
            if !confirmed, clock() - lastLook >= 0.25 {
                lastLook = clock()
                var nodes = try scan()
                if hasUsageNotice(nodes) {
                    // Accepting terms is the user's to do. Nothing goes on
                    // behind the notice, so reading it costs no waiting time.
                    askedTerms = true
                    steps.append(["kind": "usage-notice"])
                    progress(L10n.text("微信弹出了《功能使用须知》，请阅读后自行选择，Dukou 会等你。"))
                    while hasUsageNotice(nodes) { try pause(0.2); nodes = try scan() }
                    progress(L10n.text("正在等待微信导出…"))
                    receiptDeadline = clock() + 45
                }
                if let button = zipNoticeButton(in: nodes) {
                    try click(CGPoint(x: button.rect.midX, y: button.rect.midY))
                    steps.append(["kind": "zip-notice"])
                    // The same sheet is not clicked twice while it closes.
                    while zipNoticeButton(in: nodes) != nil, clock() < receiptDeadline { try pause(0.05); nodes = try scan() }
                }
                if let ok = leaveConfirmation(in: nodes) {
                    try click(CGPoint(x: ok.rect.midX, y: ok.rect.midY))
                    steps.append(["kind": "leave-confirmation"])
                    confirmed = true
                }
            }
            let candidates = try ids().subtracting(baseline)
            guard candidates.count <= 1 else { throw WeChatAutomationError.ambiguousReceipt }
            if let id = candidates.first {
                let directory = ready.appendingPathComponent(id)
                if FileManager.default.fileExists(atPath: directory.appendingPathComponent("manifest.json").path) {
                    exportCount += 1
                    // Close a remaining recipient sheet. External sharing may
                    // also exit multi-select; the next stage observes that
                    // transition and rebinds the saved ordered viewport.
                    if let cancel = try scan().first(where: { $0.id == "cancel_btn" }) { try press(cancel) }
                    return directory
                }
            }
            try pause(0.02)
        } while clock() < receiptDeadline
        // Declining the terms brings the forward sheet back, and nothing after
        // it. Only read here: whether that sheet also shows for a moment after
        // accepting is not known, and a run must not be ended on a guess.
        if askedTerms, !confirmed, try scan().contains(where: { $0.id == "cancel_btn" }) {
            throw WeChatAutomationError.termsNotAccepted
        }
        throw WeChatAutomationError.receiptTimeout
    }

    /// The tree once the forward sheet is in it. Known by the sheet's own
    /// button and not by the word on it: in English, multi-select has a
    /// 「Cancel」 of its own, up before the sheet is.
    private func forwardSheet() throws -> [WCNode] {
        let deadline = clock() + 5
        var seenCancelAt: Double?
        repeat {
            try frontmost()
            let nodes = try scan()
            if nodes.contains(where: { $0.id == "cancel_btn" && !$0.rect.isEmpty }) {
                if control(.otherApps, in: nodes) != nil || looseControl(.otherApps, in: nodes) != nil || externalShareRow(in: nodes) != nil {
                    return nodes
                }
                let now = clock()
                let first = seenCancelAt ?? now
                seenCancelAt = first
                // Give `sp_to_select_contact_list` a short grace to populate
                // after `cancel_btn` appears before falling back to OCR.
                if now - first >= 0.5 { return nodes }
            }
            try pause(0.02)
        } while clock() < deadline
        recordControlFailure("forward-sheet")
        throw WeChatAutomationError.unsupportedLayout
    }

    private func restoreSelection() throws {
        try verifyChat()
        if let cancel = try scan().first(where: { $0.id == "cancel_btn" }) { try press(cancel) }
        if let cancel = control(.cancelSelection, in: try scan(window: chatWindow)) { try press(cancel) }
        let deadline = clock() + 2
        while control(.combineAndForward, in: try scan(window: chatWindow)) != nil && clock() < deadline { try pause(0.05) }
        guard control(.combineAndForward, in: try scan(window: chatWindow)) == nil else { throw WeChatAutomationError.selection }
        ownsSelection = false
    }

    private func cleanup() {
        cleaningUp = true
        defer { cleaningUp = false }
        guard ownsSelection, (try? verifyChat()) != nil else { return }
        try? restoreSelection()
    }

    private func diagnostics(started: Double, outcome: String, count: Int) {
        var report: [String: Any] = ["schemaVersion": 8, "strategy": "native-keyboard-range", "at": ISO8601DateFormatter().string(from: Date()),
            "outcome": outcome, "error": failureName, "failureContext": failureContext, "phase": phase, "seconds": clock() - started, "messageCount": count,
            "navigationKeys": navigationKeys, "keyboardMessages": keyboardMessages, "scrolls": scrollCount, "scrollSeconds": scrollSeconds, "scanSeconds": scanSeconds, "scanCalls": scanCalls, "hitTestSeconds": hitTestSeconds, "hitTests": hitTests, "stableSeconds": stableSeconds, "exportSeconds": exportSeconds, "prefetchSeconds": prefetchSeconds, "prefetchRows": prefetchRows, "prefetchLoaded": prefetchLoaded, "scrollsByPhase": scrollsByPhase, "steps": steps, "clicks": clickCount, "rangeClicks": rangeClicks, "shiftRangeClicks": shiftRangeClicks, "exports": exportCount, "resumedBatches": resumedBatches, "keyboardPins": keyboardPins,
            "snapshots": snapshots, "unsettled": unsettled ?? [:], "receiptReadRetries": receiptReadRetries,
            "locator": locator, "visualMilliseconds": visualMilliseconds, "lastNodeCount": lastNodeCount,
            "scanTruncated": scanTruncated, "controlFailure": controlFailure ?? [:],
            "dukouVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "wechatVersion": app.bundleURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String } ?? "unknown"]
        if let chatWindow {
            let rect = WCNode.row(chatWindow).rect
            if !rect.isEmpty { report["windowRect"] = [Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height)] }
        }
        let displays = Self.activeDisplayFrames()
        if !displays.isEmpty {
            report["displays"] = displays.map { [Int($0.minX), Int($0.minY), Int($0.width), Int($0.height)] }
        }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Dukou/WeChat")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: folder.appendingPathComponent("latest.json"), options: .atomic)
            if outcome != "exported" {
                try? data.write(to: folder.appendingPathComponent("last-failure.json"), options: .atomic)
            }
        }
    }

    private func captureFailureContext() {
        failureContext = ["front": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""]
        if let lastClick { failureContext["lastClick"] = [Int(lastClick.point.x), Int(lastClick.point.y)]; failureContext["secondsSinceClick"] = clock() - lastClick.at }
        if let activeWalk { failureContext["walk"] = walkSnapshot(activeWalk) }
        if let chatWindow {
            let rect = WCNode.row(chatWindow).rect
            if !rect.isEmpty { failureContext["windowRect"] = [Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height)] }
        }
        let displays = Self.activeDisplayFrames()
        if !displays.isEmpty {
            failureContext["displays"] = displays.map { [Int($0.minX), Int($0.minY), Int($0.width), Int($0.height)] }
        }
    }

    /// `earlier` carries an interrupted run on: its exports are counted in and
    /// returned with the new ones. `onBatch` hears, after every batch, what a
    /// later run would need to carry this one on. `enough` is asked about every
    /// batch as it arrives, and ends the run there by saying yes.
    func capture(range: WeChatForwardRange, ready: URL, shelfExtension: URL, identifySelf: Bool = false,
                 resuming earlier: WeChatForwardInterruption? = nil,
                 enough: ((URL) throws -> Bool)? = nil,
                 onBatch: (WeChatForwardInterruption) -> Void = { _ in }) throws -> WeChatCapture {
        report = nil
        failureName = ""
        failureContext = [:]
        lastClick = nil
        activeWalk = nil
        prefetchExhausted = false
        notedListCovers.removeAll()
        // Written out here, where what ended the run is known. A report used
        // to say 「failed」 and a stage, and leave the error itself to guess.
        defer { if let report { diagnostics(started: report.started, outcome: report.outcome, count: report.count) } }
        do {
            return try exportBatches(range: range, ready: ready, shelfExtension: shelfExtension, identifySelf: identifySelf,
                                     resuming: earlier, enough: enough, onBatch: onBatch)
        } catch {
            // Other errors may name a file, and with it a chat: their kind only.
            if failureContext.isEmpty { captureFailureContext() }
            failureName = error is WeChatAutomationError ? "\(error)" : "\(type(of: error))"
            throw error
        }
    }

    /// How much history a run for new messages loads before it starts.
    private static let recentSlots = 400

    private func exportBatches(range: WeChatForwardRange, ready: URL, shelfExtension: URL, identifySelf: Bool,
                               resuming earlier: WeChatForwardInterruption?, enough: ((URL) throws -> Bool)?,
                               onBatch: (WeChatForwardInterruption) -> Void) throws -> WeChatCapture {
        guard range.unit == .messages || range.unit.isOpenEnded else { throw WeChatAutomationError.timeRangeUnavailable }
        guard range.isValid else { throw WeChatAutomationError.selection }
        guard Self.mayClick else { throw WeChatAutomationError.clicksNotAllowed }
        guard AutoPaste.accessibilityStatus != .needsRelaunch else { throw AutoPaste.Failure.needsRelaunch }
        if let earlier {
            guard earlier.chat == chat, earlier.canResume(range), earlier.batches.count == earlier.counts.count else { throw WeChatAutomationError.resumeLost }
        }
        let started = clock()
        var count = 0, selectedCount = 0, outcome = "failed"
        defer {
            // Freeze failureContext before cleanup() clicks Cancel in WeChat.
            if outcome != "exported" { captureFailureContext() }
            cleanup()
            report = (started, outcome, count)
        }
        progress(L10n.text("正在打开微信群聊…"))
        try openChat()
        let selfSender = identifySelf ? try currentAccountNickname() : nil
        // Anything past one native batch reaches history WeChat has not
        // materialised yet. Load it in one pass now rather than a gesture at a
        // time inside every batch's budget. Carrying a run on reaches past
        // whatever has arrived since, too.
        let latestPage: Page?
        let oldest: WeChatHistoryStart?
        if range.unit == .all {
            oldest = try findHistoryStart()
            latestPage = try returnToLatest(from: stablePage(), requireEnd: true)
        } else if range.unit == .sinceLast {
            // What is new is usually little, and the whole history may be
            // years: load some of it, and the walk fetches more if it must.
            // Whenever prefetch already reached the top of local history (even
            // past `recentSlots`), confirm `oldest` up front so the final batch
            // ends cleanly on the first bubble.
            let recent = try prefetchHistory(target: Self.recentSlots)
            if prefetchExhausted || prefetchLoaded < Self.recentSlots {
                oldest = try findHistoryStart()
                latestPage = try returnToLatest(from: stablePage(), requireEnd: true)
            } else { oldest = nil; latestPage = recent }
        } else {
            oldest = nil
            if range.value > WeChatPrefetch.threshold {
                let reach = range.value.addingReportingOverflow(earlier == nil ? 0 : WeChatResumeSearch.maximumArrivals)
                latestPage = try prefetchHistory(target: reach.overflow ? Int.max : reach.partialValue)
            } else { latestPage = nil }
        }
        var directories = earlier?.batches.map { ready.appendingPathComponent($0) } ?? []
        var batchMessageCounts = earlier?.counts ?? []
        selectedCount = earlier?.exported ?? 0
        count = batchMessageCounts.reduce(0, +)
        // What a later run would look for to carry this one on: the rows on
        // screen at the newest message, before anything else moves.
        let newest = earlier?.newest ?? latestPage.map { page in
            page.rows.reversed().map { WeChatMessageMark(hash: textHash($0), height: $0.rect.height) }
        } ?? []
        var start = SelectionStart.latest
        var startRechecked = true
        if let earlier {
            guard let latestPage else { throw WeChatAutomationError.resumeLost }
            start = try walkToBoundary(earlier, from: latestPage)
        }
        // A count of messages is the only range that ends at a number.
        let wanted = range.unit == .messages ? range.value : .max
        while selectedCount < wanted {
            try verifyChat()
            let limit = min(100, wanted - selectedCount)
            progress(L10n.format("正在选择并导出消息 · 已完成约 %d 条", count))
            let selection = try selectBatch(limit: limit, start: start, latestPage: selectedCount == 0 ? latestPage : nil,
                                            oldest: oldest, allowPartialAtStart: range.unit == .sinceLast && oldest == nil)
            let selected = selection.range
            let directory = try nativeExport(ready: ready, shelfExtension: shelfExtension)
            start = .resume(selection.checkpoint, ordinal: selected.count)
            phase = "archive"
            let archive = try WeChatArchive.messageCount(directory: directory, cancellation: cancellation)
            let exportedCount = archive.count
            var step: [String: Any] = ["kind": "archive", "selected": selected.count,
                                       "messages": exportedCount ?? selected.count, "estimated": exportedCount == nil]
            if let line = archive.unreadAt { step["unreadAt"] = line }
            steps.append(step)
            directories.append(directory)
            batchMessageCounts.append(exportedCount ?? selected.count)
            // Selection controls navigation and when to stop. Parsed counts
            // only describe the exported payload, so small differences never
            // trigger extra selection, retries or a discarded native ZIP.
            selectedCount += selected.count
            count += exportedCount ?? selected.count
            // Before the chat's start is looked at: both can be true at once.
            if try enough?(directory) == true { break }
            if selected.reachedStart {
                // The native share may already have left multi-select. Confirm
                // the oldest row once more without the sender prefix when
                // `oldest` was probed up front. Every batch is exported by now,
                // and the last one ended on that row: a check that cannot be
                // repeated is something to tell the user, not a reason to
                // withhold the files.
                if let oldest {
                    do {
                        if ownsSelection { try restoreSelection() }
                        startRechecked = try findHistoryStart() == oldest
                    }
                    catch is CancellationError { throw CancellationError() }
                    catch { startRechecked = false }
                    if !startRechecked { steps.append(["kind": "history-start-recheck-failed", "phase": phase]) }
                }
                break
            }
            if !newest.isEmpty {
                onBatch(WeChatForwardInterruption(chat: chat, exported: selectedCount, newest: newest,
                                                  batches: directories.map(\.lastPathComponent), counts: batchMessageCounts,
                                                  allMessages: oldest == nil ? nil : true))
            }
        }
        phase = "complete"; outcome = "exported"
        return WeChatCapture(directories: directories, batchMessageCounts: batchMessageCounts, selectedCount: selectedCount, messageCount: count, startRechecked: startRechecked, readSeconds: 0, captureSeconds: clock() - started,
                             selfSender: selfSender)
    }
}
