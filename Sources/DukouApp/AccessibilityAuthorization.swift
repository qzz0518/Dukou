import AppKit
import Combine
import DukouCore
import Foundation

/// Tracks whether Dukou may read WeChat and synthesise clicks/keystrokes.
///
/// The status has to be observed rather than remembered: the user grants it in
/// System Settings, in another process, at a moment Dukou is not involved in.
/// macOS broadcasts a distributed notification when the Accessibility list
/// changes, which makes the grant take effect immediately instead of at the next
/// launch; a slow timer covers the case where that notification is missed.
@MainActor
final class AccessibilityAuthorization: ObservableObject {
    /// Posted by the system whenever the Accessibility list changes.
    private static let changeNotification = Notification.Name("com.apple.accessibility.api")

    @Published private(set) var status: AccessibilityStatus
    private let guide = AccessibilityGuide()
    private var timer: Timer?

    var isTrusted: Bool { status.isGranted }
    var canRead: Bool { status.canReadAccessibility }
    var usesOverridePage: Bool { AutoPaste.usesOverridePage }
    var pageName: String { AutoPaste.accessibilityPageName }

    init() {
        status = AutoPaste.accessibilityStatus

        DistributedNotificationCenter.default().addObserver(
            forName: Self.changeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }

        // The notification is the fast path, not a guarantee. Two seconds is
        // slow enough to cost nothing and quick enough that a user toggling the
        // switch sees Dukou notice.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit {
        timer?.invalidate()
    }

    func refresh() {
        let current = AutoPaste.accessibilityStatus
        if current != status { status = current }
    }

    /// Opens the guided flow, unless full permission is already active.
    ///
    /// On macOS 27.3+, when full override has been granted but event posting
    /// still waits on a relaunch, presents the guide directly in its reopen
    /// state rather than reopening System Settings.
    func guideIfNeeded() {
        refresh()
        switch status {
        case .granted:
            return
        case .needsRelaunch:
            guide.present(relaunchOnly: true)
        case .notTrusted, .partial:
            guide.present(relaunchOnly: false)
        }
    }

    func relaunch() {
        AutoPaste.relaunch()
    }
}
