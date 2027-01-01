import CoreGraphics
import Foundation

/// Effective Accessibility state for Dukou across macOS 14 through macOS 27.3+.
///
/// Up to macOS 27.2, `AXIsProcessTrusted()` implies full control and takes
/// effect immediately. From macOS 27.3 on, Accessibility moved to System & App
/// Protection Override and can be granted for chosen apps only (where reads
/// succeed but synthesized clicks/keystrokes are dropped), and event posting
/// (`CGPreflightPostEventAccess()`) may stay false in an already-running
/// process until the app is reopened.
public enum AccessibilityStatus: Sendable, Equatable {
    case notTrusted
    /// macOS 27.3+: Accessibility is granted only for chosen apps, not all
    /// applications, so synthesized clicks and keystrokes are dropped.
    case partial
    /// macOS 27.3+: Full Accessibility override is granted, but the current
    /// process still cannot post HID events until relaunched.
    case needsRelaunch
    case granted

    public var isGranted: Bool { self == .granted }

    /// Reading the AX tree (e.g. current chat name, interface visibility) works
    /// whenever Accessibility is trusted, even before full override or relaunch.
    public var canReadAccessibility: Bool { self != .notTrusted }

    public static func resolve(
        usesOverridePage: Bool,
        axTrusted: Bool,
        allApplicationsTrusted: Bool,
        canPostEvents: Bool
    ) -> AccessibilityStatus {
        guard axTrusted else { return .notTrusted }
        guard usesOverridePage else { return .granted }
        guard allApplicationsTrusted else { return .partial }
        guard canPostEvents else { return .needsRelaunch }
        return .granted
    }
}

/// Pure rules for macOS 27.3+ System & App Protection Override detection,
/// live System Settings step tracking, and beside-window guide card placement.
public enum AccessibilityRules {
    /// macOS 27.3 replaces the Accessibility toggle list with System & App
    /// Protection Override (`+ › Recently Requested › Override System
    /// Protections`).
    public static func usesOverridePage(_ version: OperatingSystemVersion) -> Bool {
        version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
    }

    /// Maps an app localization identifier (e.g. `"zh-Hans"`, `"zh-Hant"`,
    /// `"en"`) to the keys used inside macOS `.loctable` files.
    public static func systemLanguageCodes(for localization: String) -> [String] {
        switch localization {
        case "zh-Hans":
            return ["zh_CN"]
        case "zh-Hant":
            return ["zh_TW"]
        default:
            let underscored = localization.replacingOccurrences(of: "-", with: "_")
            let base = String(localization.prefix { $0 != "-" })
            return underscored == base ? [underscored] : [underscored, base]
        }
    }

    // MARK: - Live System Settings surface & step tracking (macOS 27.3+)

    /// An on-screen window belonging to System Settings (`CGWindowListCopyWindowInfo`
    /// coordinates: top-left origin, Y downward, front-to-back order).
    public struct SettingsWindow: Sendable, Equatable {
        public let layer: Int
        public let frame: CGRect
        public let alpha: Double

        public init(layer: Int, frame: CGRect, alpha: Double = 1.0) {
            self.layer = layer
            self.frame = frame
            self.alpha = alpha
        }
    }

    public enum SettingsSurface: String, Sendable, Equatable {
        case main
        case sheet
        case tallSheet
        case auth
        case alert
        case filePanel
        case unknown
    }

    public struct GuideProgress: Sendable, Equatable {
        /// Active step index (`0...3`), or `nil` before System Settings is seen.
        public var current: Int?
        /// Monotonic timestamp (seconds) when the Touch ID / password auth sheet
        /// was last observed, so returning briefly to `.main` after confirming
        /// does not flash back to step 0 while `AXIsProcessTrusted` updates.
        public var sawAuthAt: Double?

        public init(current: Int? = nil, sawAuthAt: Double? = nil) {
            self.current = current
            self.sawAuthAt = sawAuthAt
        }
    }

    private static func isValid(_ window: SettingsWindow) -> Bool {
        window.alpha > 0.1 && window.frame.width > 200
    }

    /// Classifies System Settings' current visual state from its front-to-back
    /// window list without requiring Accessibility permission.
    ///
    /// 1. Any valid `layer == 8` window → `.filePanel`
    /// 2. No valid `layer == 0` window → `.unknown`
    /// 3. Backmost `layer == 0` window is main; windows in front of it are sheets
    /// 4. Frontmost sheet narrower than half the main window: `h/w >= 0.95` →
    ///    `.auth` (Touch ID / password), shorter → `.alert`
    /// 5. Single wider sheet: `h/w > 1.0` → `.tallSheet` (5-item approval),
    ///    otherwise → `.sheet` (Override System Protections choice)
    public static func classifySurface(_ windows: [SettingsWindow]) -> SettingsSurface {
        var hasFilePanel = false
        var layer0: [SettingsWindow] = []
        for window in windows where isValid(window) {
            if window.layer == 8 {
                hasFilePanel = true
            } else if window.layer == 0 {
                layer0.append(window)
            }
        }
        if hasFilePanel { return .filePanel }
        guard let main = layer0.last else { return .unknown }
        let sheets = layer0.dropLast()
        guard let front = sheets.first else { return .main }
        if front.frame.width < main.frame.width * 0.5 {
            return (front.frame.height / front.frame.width) >= 0.95 ? .auth : .alert
        }
        if sheets.count == 1 {
            return (front.frame.height / front.frame.width) > 1.0 ? .tallSheet : .sheet
        }
        return .unknown
    }

    /// Union of all valid System Settings windows and sheets (`layer == 0` or
    /// `layer == 8`), in the same coordinate space as the input frames.
    public static func anchorRect(_ windows: [SettingsWindow]) -> CGRect? {
        var union: CGRect?
        for window in windows where isValid(window) && (window.layer == 0 || window.layer == 8) {
            union = union.map { $0.union(window.frame) } ?? window.frame
        }
        return union
    }

    /// Maps a classified System Settings surface to its 0-based step in the
    /// 4-step macOS 27.3+ System & App Protection Override flow.
    public static func stepIndex(for surface: SettingsSurface) -> Int? {
        switch surface {
        case .main: 0
        case .sheet: 1
        case .tallSheet: 2
        case .auth: 3
        case .alert, .filePanel, .unknown: nil
        }
    }

    /// Advances or rewinds the 4-step guide state machine from the latest
    /// System Settings surface observation.
    public static func advance(
        _ progress: GuideProgress,
        surface: SettingsSurface?,
        now: Double,
        authHold: Double = 8
    ) -> GuideProgress {
        guard let surface, let nextStep = stepIndex(for: surface) else { return progress }
        switch surface {
        case .auth:
            return GuideProgress(current: nextStep, sawAuthAt: now)
        case .main:
            if let sawAuthAt = progress.sawAuthAt, now - sawAuthAt <= authHold {
                return progress
            }
            return GuideProgress(current: nextStep, sawAuthAt: nil)
        case .sheet, .tallSheet:
            return GuideProgress(current: nextStep, sawAuthAt: nil)
        case .alert, .filePanel, .unknown:
            return progress
        }
    }

    // MARK: - Beside-window guide card geometry (AppKit screen coordinates)

    /// Returns the index of the screen with the largest overlap with `rect`.
    public static func screenIndex(for rect: CGRect, among screens: [CGRect]) -> Int? {
        var best: (index: Int, area: CGFloat)?
        for (index, frame) in screens.enumerated() {
            let overlap = frame.intersection(rect)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            guard area > 0, area > (best?.area ?? 0) else { continue }
            best = (index, area)
        }
        return best?.index
    }

    /// Places the visible guide card beside System Settings' anchor rect
    /// (AppKit screen coordinates: bottom-left origin, Y upward).
    ///
    /// 1. Prefer the right edge of `anchor` with `gap`, top-aligned to `anchor`.
    /// 2. If that overflows `visible`, flip to the left edge of `anchor`.
    /// 3. If neither side fits, fall back to bottom-right inside `anchor`,
    ///    clamped inside `visible`.
    public static func perch(
        cardSize: CGSize,
        anchor: CGRect,
        screen visible: CGRect,
        gap: CGFloat = 12
    ) -> CGPoint {
        let maxY = max(visible.minY, visible.maxY - cardSize.height)
        let maxX = max(visible.minX, visible.maxX - cardSize.width)
        let topY = min(max(min(anchor.maxY, visible.maxY) - cardSize.height, visible.minY), maxY)

        let rightX = anchor.maxX + gap
        if rightX + cardSize.width <= visible.maxX {
            return CGPoint(x: max(rightX, visible.minX), y: topY)
        }

        let leftX = anchor.minX - gap - cardSize.width
        if leftX >= visible.minX {
            return CGPoint(x: min(leftX, maxX), y: topY)
        }

        let inset: CGFloat = 18
        let fallbackX = min(max(anchor.maxX - inset - cardSize.width, visible.minX), maxX)
        let fallbackY = min(max(anchor.minY + inset, visible.minY), maxY)
        return CGPoint(x: fallbackX, y: fallbackY)
    }
}
