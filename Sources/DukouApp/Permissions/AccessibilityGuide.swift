import AppKit
import DukouCore
import SwiftUI

/// Walks the user through granting Accessibility / System & App Protection Override.
///
/// - On macOS 27.3+, Accessibility moved to System & App Protection Override
///   with a 4-step flow (`+ › Recently Requested › Override System Protections ›
///   OK × 5 + Allow › Touch ID / password`). Dukou pre-registers via
///   `AutoPaste.requestAccessibilityAccess()`, opens the page, tracks System
///   Settings' live sheets via zero-permission `CGWindowListCopyWindowInfo`,
///   and perches a step-highlighted card *beside* System Settings so it never
///   covers the `+` button or approval sheets. If event posting needs a
///   relaunch after full override is granted, the card flips to a reopen
///   button.
/// - On macOS 14 through 27.2, Dukou keeps its classic drag-to-list card
///   holding a draggable copy of its own app icon.
@MainActor
final class AccessibilityGuide {
    /// Transparent margin around the drawn card so its shadow is not clipped by
    /// the borderless panel. All positioning accounts for it.
    static let shadowPadding: CGFloat = 24

    private var panel: NSPanel?
    private var hosting: NSHostingView<AnyView>?
    private var targetSize: NSSize = .zero
    private var model = GuideModel()
    private var watcher: Task<Void, Never>?
    private var progress = AccessibilityRules.GuideProgress()
    private var seenSettings = false
    private var missingSettingsBeats = 0
    /// True while the user is dragging the row out on pre-27.3 macOS.
    private var followSuspended = false

    func present(relaunchOnly: Bool = false) {
        let overridePage = AutoPaste.usesOverridePage
        if overridePage {
            presentOverride(relaunchOnly: relaunchOnly)
        } else {
            presentLegacy()
        }
    }

    func dismiss() {
        watcher?.cancel()
        watcher = nil
        panel?.orderOut(nil)
        panel = nil
        hosting = nil
        targetSize = .zero
        progress = AccessibilityRules.GuideProgress()
        seenSettings = false
        missingSettingsBeats = 0
    }

    // MARK: - macOS 27.3+ System & App Protection Override flow

    private func presentOverride(relaunchOnly: Bool) {
        if !relaunchOnly {
            AutoPaste.requestAccessibilityAccess()
            AutoPaste.openAccessibilitySettings()
        }

        let targetStage: GuideModel.OverrideStage = relaunchOnly ? .reopen : .steps
        if let panel {
            model.overrideStage = targetStage
            scheduleFitPanel()
            panel.orderFrontRegardless()
            return
        }

        progress = AccessibilityRules.GuideProgress()
        seenSettings = false
        missingSettingsBeats = 0

        model = GuideModel()
        model.usesOverridePage = true
        model.overrideStage = targetStage
        model.close = { [weak self] in self?.dismiss() }
        model.reopen = { AutoPaste.relaunch() }

        let view = AnyView(OverrideGuideCard(model: model))
        let hosting = NSHostingView(rootView: view)
        let initialSize = hosting.fittingSize
        hosting.frame.size = initialSize
        targetSize = initialSize

        let panel = makePanel(size: initialSize, movable: true)
        panel.contentView = hosting
        self.panel = panel
        self.hosting = hosting

        let initialAnchor = Self.systemSettingsAnchor(from: Self.readSettingsWindows())
        let origin = initialAnchor.map { Self.overridePanelOrigin(beside: $0, panelSize: initialSize) }
            ?? fallbackPerch(size: initialSize)
        panel.setFrameOrigin(origin)
        panel.alphaValue = Motion.systemReducesMotion ? 1 : 0
        panel.orderFrontRegardless()
        appear(panel)
    }

    // MARK: - Legacy macOS (< 27.3) drag-to-list flow

    private func presentLegacy() {
        AutoPaste.openAccessibilitySettings()
        if let panel {
            panel.orderFrontRegardless()
            return
        }

        model = GuideModel()
        model.usesOverridePage = false
        model.close = { [weak self] in self?.dismiss() }
        model.dragBegan = { [weak self] in self?.followSuspended = true }
        model.dragEnded = { [weak self] operation, endPoint in
            guard let self else { return }
            self.followSuspended = false
            // Letting go is the card's cue to leave: macOS may put an
            // administrator prompt right there, and a floating card has no
            // business sitting on top of it. Settings does not reliably report
            // an operation for this drop, so landing on its window counts too.
            let accepted = !operation.isEmpty
            let overSettings = Self.legacySystemSettingsFrame()?.contains(endPoint) ?? false
            if accepted || overSettings { self.dismiss() }
        }

        let hosting = NSHostingView(rootView: AnyView(LegacyGuideCard(model: model)))
        let initialSize = hosting.fittingSize
        hosting.frame.size = initialSize
        targetSize = initialSize

        let panel = makePanel(size: initialSize, movable: false)
        panel.contentView = hosting
        self.panel = panel
        self.hosting = hosting

        let perch = Self.legacySystemSettingsFrame().map { self.legacyPerch(beside: $0, size: initialSize) }
        panel.setFrameOrigin(perch ?? fallbackPerch(size: initialSize))
        panel.alphaValue = Motion.systemReducesMotion ? 1 : 0
        panel.orderFrontRegardless()
        appear(panel)
    }

    // MARK: - Shared panel lifecycle

    private func makePanel(size: NSSize, movable: Bool) -> NSPanel {
        // Borderless and non-activating: interacting with the card must not
        // steal focus from System Settings.
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // the SwiftUI card draws its own
        panel.level = .floating
        // Not `.transient`: Stage Manager treats a transient window as part of
        // its owner's stage and sweeps it away the moment Settings activates.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovable = movable
        panel.isMovableByWindowBackground = movable
        // The card pretends to be a strip of System Settings, so it follows the
        // system appearance rather than Dukou's.
        let globals = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let systemDark = (globals?["AppleInterfaceStyle"] as? String) == "Dark"
        panel.appearance = NSAppearance(named: systemDark ? .darkAqua : .aqua)
        return panel
    }

    private func appear(_ panel: NSPanel) {
        model.appeared = true
        guard !Motion.systemReducesMotion else {
            startWatcher()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.panelIn
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        startWatcher()
    }

    private func scheduleFitPanel() {
        fitPanel()
        // SwiftUI `@Published` stage flips may flush on the next run-loop turn;
        // re-measure once layout has caught up so the panel never keeps stale height.
        DispatchQueue.main.async { [weak self] in
            self?.fitPanel()
        }
    }

    private func fitPanel() {
        guard let panel, let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let current = targetSize == .zero ? panel.frame.size : targetSize
        guard abs(size.width - current.width) > 0.5 || abs(size.height - current.height) > 0.5 else { return }
        targetSize = size
        let frame = NSRect(x: panel.frame.minX, y: panel.frame.maxY - size.height, width: size.width, height: size.height)
        hosting.frame.size = size
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.duration(Motion.panelIn)
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(frame, display: true)
        }
    }

    private func startWatcher() {
        watcher?.cancel()
        watcher = Task { [weak self] in
            var beat = 0
            while let self, self.panel != nil, !Task.isCancelled {
                if self.model.usesOverridePage {
                    await self.tickOverride(probing: beat.isMultiple(of: 5))
                } else {
                    self.tickLegacy(probing: beat.isMultiple(of: 5))
                }
                beat += 1
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }

    private func tickOverride(probing: Bool) async {
        let windows = await Task.detached(priority: .userInitiated) {
            Self.readSettingsWindows()
        }.value
        guard let panel, !Task.isCancelled else { return }

        fitPanel()
        if let windows, let anchor = Self.systemSettingsAnchor(from: windows) {
            seenSettings = true
            missingSettingsBeats = 0
            if model.overrideStage == .steps {
                let surface = AccessibilityRules.classifySurface(windows)
                progress = AccessibilityRules.advance(
                    progress,
                    surface: surface,
                    now: ProcessInfo.processInfo.systemUptime
                )
                if model.currentStep != progress.current {
                    model.currentStep = progress.current
                }
            }
            let size = targetSize == .zero ? panel.frame.size : targetSize
            let target = Self.overridePanelOrigin(beside: anchor, panelSize: size)
            glide(panel, to: target, size: size)
        } else if model.overrideStage == .steps {
            missingSettingsBeats += 1
            // Dismiss once Settings closes after being seen (~1.5 s), or if it
            // never opened after ~10 s. Never dismiss the `.reopen` card when
            // Settings closes: the user still needs the Reopen button.
            if (seenSettings && missingSettingsBeats > 10) || missingSettingsBeats > 66 {
                dismiss()
                return
            }
        }

        guard probing, model.overrideStage != .granted else { return }
        switch AutoPaste.accessibilityStatus {
        case .granted:
            model.overrideStage = .granted
            scheduleFitPanel()
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                self?.dismiss()
            }
        case .needsRelaunch:
            if model.overrideStage != .reopen {
                model.overrideStage = .reopen
                scheduleFitPanel()
            }
        case .notTrusted, .partial:
            break
        }
    }

    private func tickLegacy(probing: Bool) {
        if !followSuspended, let panel, let settings = Self.legacySystemSettingsFrame() {
            let size = targetSize == .zero ? panel.frame.size : targetSize
            glide(panel, to: legacyPerch(beside: settings, size: size), size: size)
        }
        guard probing, !model.granted, AutoPaste.isTrusted else { return }
        model.granted = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            self?.dismiss()
        }
    }

    private func glide(_ panel: NSPanel, to target: NSPoint, size: NSSize) {
        guard abs(panel.frame.origin.x - target.x) > 1
            || abs(panel.frame.origin.y - target.y) > 1
            || abs(panel.frame.width - size.width) > 0.5
            || abs(panel.frame.height - size.height) > 0.5
        else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.duration(Motion.follow)
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(NSRect(origin: target, size: size), display: true)
        }
    }

    // MARK: - Positioning & System Settings window inspection

    private static func overridePanelOrigin(beside anchor: NSRect, panelSize: NSSize) -> NSPoint {
        let pad = Self.shadowPadding
        let cardSize = CGSize(width: max(0, panelSize.width - 2 * pad), height: max(0, panelSize.height - 2 * pad))
        let screens = NSScreen.screens
        let screen = AccessibilityRules.screenIndex(for: anchor, among: screens.map(\.frame)).map { screens[$0] } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? anchor
        let cardOrigin = AccessibilityRules.perch(cardSize: cardSize, anchor: anchor, screen: visible, gap: 12)
        return NSPoint(x: cardOrigin.x - pad, y: cardOrigin.y - pad)
    }

    /// Legacy placement: bottom-right corner inside the Settings window.
    private func legacyPerch(beside settings: NSRect, size: NSSize) -> NSPoint {
        let screen = NSScreen.screens.first { $0.frame.intersects(settings) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? settings
        let inset: CGFloat = 18
        var x = settings.maxX - inset + Self.shadowPadding - size.width
        var y = settings.minY + inset - Self.shadowPadding
        x = max(visible.minX - Self.shadowPadding, min(x, visible.maxX + Self.shadowPadding - size.width))
        y = max(visible.minY - Self.shadowPadding, min(y, visible.maxY + Self.shadowPadding - size.height))
        return NSPoint(x: x, y: y)
    }

    private func fallbackPerch(size: NSSize) -> NSPoint {
        guard let visible = NSScreen.main?.visibleFrame else { return .zero }
        return NSPoint(
            x: visible.maxX + Self.shadowPadding - size.width - 24,
            y: visible.minY - Self.shadowPadding + 24
        )
    }

    private nonisolated static func readSettingsWindows() -> [AccessibilityRules.SettingsWindow]? {
        let pids = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
                .map(\.processIdentifier)
        )
        guard !pids.isEmpty else { return nil }
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        var result: [AccessibilityRules.SettingsWindow] = []
        for entry in raw {
            guard let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pids.contains(pid),
                  let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let dict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: dict)
            else { continue }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            result.append(AccessibilityRules.SettingsWindow(layer: layer, frame: frame, alpha: alpha))
        }
        return result
    }

    private static func systemSettingsAnchor(from windows: [AccessibilityRules.SettingsWindow]?) -> NSRect? {
        guard let windows, let global = AccessibilityRules.anchorRect(windows) else { return nil }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return NSRect(x: global.minX, y: top - global.maxY, width: global.width, height: global.height)
    }

    private static func legacySystemSettingsFrame() -> NSRect? {
        guard let app = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.systempreferences"
        ).first else { return nil }
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        var best: NSRect?
        for entry in windows {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid == app.processIdentifier,
                  (entry[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let width = bounds["Width"], let height = bounds["Height"],
                  width > 200, height > 200
            else { continue }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let rect = NSRect(x: x, y: top - y - height, width: width, height: height)
            if rect.width * rect.height > (best.map { $0.width * $0.height } ?? 0) {
                best = rect
            }
        }
        return best
    }
}

@MainActor
private final class GuideModel: ObservableObject {
    enum OverrideStage: Equatable { case steps, reopen, granted }

    @Published var usesOverridePage = false
    @Published var overrideStage: OverrideStage = .steps
    @Published var currentStep: Int?
    @Published var granted = false
    @Published var appeared = false
    var close: () -> Void = {}
    var reopen: () -> Void = {}
    var dragBegan: () -> Void = {}
    var dragEnded: (NSDragOperation, NSPoint) -> Void = { _, _ in }
}

// MARK: - macOS 27.3+ 4-step live guide card

private struct OverrideGuideCard: View {
    @ObservedObject var model: GuideModel
    @Namespace private var stepPlate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var steps: [String] {
        [
            L10n.text("点「+」，在「最近请求」里选「Dukou」"),
            L10n.text("点左边的「覆盖系统保护」"),
            L10n.text("往下滚，每项都点「好」，再点「允许系统与App保护覆盖」"),
            L10n.text("用触控 ID 或登录密码确认"),
        ]
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Group {
                switch model.overrideStage {
                case .steps:
                    stepList
                case .reopen:
                    reopenView
                case .granted:
                    grantedView
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button { model.close() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, -2)
            .accessibilityLabel(Text(L10n.text("关闭引导")))
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 14)
        .frame(width: 430, alignment: .leading)
        .background(
            Color(nsColor: .windowBackgroundColor),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: Stroke.hairline)
        )
        .shadow(color: .black.opacity(0.28), radius: 18, y: 6)
        .padding(AccessibilityGuide.shadowPadding)
        .scaleEffect(model.appeared ? 1 : 0.96, anchor: .center)
        .animation(.easeOut(duration: Motion.duration(Motion.panelIn)), value: model.appeared)
        .animation(Motion.reduced(Motion.ui, reduceMotion), value: model.overrideStage)
        .onChange(of: model.currentStep) { oldValue, newValue in
            guard oldValue != newValue, let index = newValue, steps.indices.contains(index) else { return }
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: steps[index],
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    private enum RowState { case plainActive, current, done, upcoming }

    private func rowState(for index: Int) -> RowState {
        guard let current = model.currentStep else { return .plainActive }
        if index == current { return .current }
        return index < current ? .done : .upcoming
    }

    private var stepList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, text in
                let state = rowState(for: index)
                let active = state == .plainActive || state == .current
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(active ? Color(nsColor: .systemBlue) : Color.primary.opacity(0.10))
                        if state == .done {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        } else {
                            Text(verbatim: "\(index + 1)")
                                .font(.system(size: 11, weight: .bold).monospacedDigit())
                                .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                        }
                    }
                    .frame(width: 18, height: 18)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }

                    Text(verbatim: text)
                        .font(.system(size: 13))
                        .foregroundStyle(active ? .primary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background {
                    if state == .current {
                        let plate = RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                        if reduceMotion {
                            plate
                        } else {
                            plate.matchedGeometryEffect(id: "dukou.override.step.plate", in: stepPlate)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(state == .current ? .isSelected : [])
            }
        }
        .padding(.horizontal, -8)
        .animation(Motion.reduced(Motion.ui, reduceMotion), value: model.currentStep)
    }

    private var reopenView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .systemGreen))
                    .accessibilityHidden(true)
                Text(L10n.text("权限已开启，需要重新打开 Dukou 生效。"))
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(L10n.text("重新打开 Dukou")) { model.reopen() }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
        }
    }

    private var grantedView: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemGreen))
                .accessibilityHidden(true)
            Text(L10n.text("已授权，转发时可以自动粘贴了。"))
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
        }
    }
}

// MARK: - Legacy macOS (< 27.3) drag-to-list guide card

/// A strip drawn in System Settings' own visual language — system colours, not
/// Dukou's — holding one instruction and the row the user is about to create.
private struct LegacyGuideCard: View {
    @ObservedObject var model: GuideModel

    private var instruction: AttributedString {
        let markdown = L10n.text("把 **Dukou** 拖进上方列表，然后打开它的开关")
        return (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button { model.close() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(L10n.text("关闭引导")))

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    Image(systemName: model.granted ? "checkmark.circle.fill" : "arrow.up")
                        .font(.system(size: 14, weight: model.granted ? .semibold : .bold))
                        .foregroundStyle(Color(nsColor: model.granted ? .systemGreen : .systemBlue))
                        .accessibilityHidden(true)
                    if model.granted {
                        Text(L10n.text("已授权，转发时可以自动粘贴了。"))
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                    } else {
                        Text(instruction)
                            .font(.system(size: 13))
                            .lineLimit(1)
                    }
                }

                // The draggable payload, dressed as the row it becomes once
                // dropped.
                HStack(spacing: 9) {
                    Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                        .resizable()
                        .frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                    Text(verbatim: "Dukou")
                        .font(.system(size: 13))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    Color.primary.opacity(0.065),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(AppDragHandle(began: model.dragBegan, ended: model.dragEnded))
                .accessibilityLabel(Text(L10n.text("Dukou 应用，拖到辅助功能列表")))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 18)
        .padding(.vertical, 14)
        .frame(width: 460)
        .background(
            Color(nsColor: .windowBackgroundColor),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: Stroke.hairline)
        )
        .shadow(color: .black.opacity(0.28), radius: 18, y: 6)
        .padding(AccessibilityGuide.shadowPadding)
        .scaleEffect(model.appeared ? 1 : 0.96, anchor: .center)
        .animation(.easeOut(duration: Motion.duration(Motion.panelIn)), value: model.appeared)
        .animation(Motion.reduced(.easeOut(duration: 0.2)), value: model.granted)
    }
}

/// An AppKit drag source laid over the row: it starts a file drag after a few
/// points of movement (SwiftUI's `.onDrag` has a perceptible hold delay) and —
/// which SwiftUI cannot do at all — reports where the drag ended and whether it
/// was accepted, which is how the card knows to get out of the way.
private struct AppDragHandle: NSViewRepresentable {
    let began: () -> Void
    let ended: (NSDragOperation, NSPoint) -> Void

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.began = began
        view.ended = ended
        return view
    }

    func updateNSView(_ nsView: DragView, context: Context) {
        nsView.began = began
        nsView.ended = ended
    }

    final class DragView: NSView, NSDraggingSource {
        var began: () -> Void = {}
        var ended: (NSDragOperation, NSPoint) -> Void = { _, _ in }
        private var mouseDownLocation: NSPoint?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            mouseDownLocation = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = mouseDownLocation else { return }
            let dx = event.locationInWindow.x - start.x
            let dy = event.locationInWindow.y - start.y
            guard (dx * dx + dy * dy).squareRoot() > 3 else { return }
            mouseDownLocation = nil

            let bundleURL = Bundle.main.bundleURL
            guard bundleURL.pathExtension == "app" else { return }

            let item = NSDraggingItem(pasteboardWriter: bundleURL as NSURL)
            let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
            icon.size = NSSize(width: 32, height: 32)
            let origin = convert(event.locationInWindow, from: nil)
            item.setDraggingFrame(
                NSRect(x: origin.x - 16, y: origin.y - 16, width: 32, height: 32),
                contents: icon
            )
            began()
            beginDraggingSession(with: [item], event: event, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownLocation = nil
        }

        func draggingSession(
            _ session: NSDraggingSession,
            sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            [.copy, .generic]
        }

        func draggingSession(
            _ session: NSDraggingSession,
            endedAt screenPoint: NSPoint,
            operation: NSDragOperation
        ) {
            ended(operation, screenPoint)
        }
    }
}
