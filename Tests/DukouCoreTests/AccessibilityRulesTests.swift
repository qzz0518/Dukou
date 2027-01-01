import CoreGraphics
import Foundation
import XCTest
@testable import DukouCore

final class AccessibilityRulesTests: XCTestCase {
    func testUsesOverridePageVersionGate() {
        XCTAssertFalse(AccessibilityRules.usesOverridePage(.init(majorVersion: 14, minorVersion: 0, patchVersion: 0)))
        XCTAssertFalse(AccessibilityRules.usesOverridePage(.init(majorVersion: 26, minorVersion: 6, patchVersion: 2)))
        XCTAssertFalse(AccessibilityRules.usesOverridePage(.init(majorVersion: 27, minorVersion: 2, patchVersion: 1)))
        XCTAssertTrue(AccessibilityRules.usesOverridePage(.init(majorVersion: 27, minorVersion: 3, patchVersion: 0)))
        XCTAssertTrue(AccessibilityRules.usesOverridePage(.init(majorVersion: 27, minorVersion: 3, patchVersion: 1)))
        XCTAssertTrue(AccessibilityRules.usesOverridePage(.init(majorVersion: 28, minorVersion: 0, patchVersion: 0)))
    }

    func testAccessibilityStatusResolution() {
        // Legacy macOS (< 27.3): AXIsProcessTrusted is sufficient.
        XCTAssertEqual(
            AccessibilityStatus.resolve(usesOverridePage: false, axTrusted: false, allApplicationsTrusted: false, canPostEvents: false),
            .notTrusted
        )
        XCTAssertEqual(
            AccessibilityStatus.resolve(usesOverridePage: false, axTrusted: true, allApplicationsTrusted: false, canPostEvents: false),
            .granted
        )

        // macOS 27.3+: distinguishes notTrusted, partial, needsRelaunch, granted.
        XCTAssertEqual(
            AccessibilityStatus.resolve(usesOverridePage: true, axTrusted: false, allApplicationsTrusted: false, canPostEvents: false),
            .notTrusted
        )
        XCTAssertEqual(
            AccessibilityStatus.resolve(usesOverridePage: true, axTrusted: true, allApplicationsTrusted: false, canPostEvents: false),
            .partial
        )
        XCTAssertEqual(
            AccessibilityStatus.resolve(usesOverridePage: true, axTrusted: true, allApplicationsTrusted: true, canPostEvents: false),
            .needsRelaunch
        )
        XCTAssertEqual(
            AccessibilityStatus.resolve(usesOverridePage: true, axTrusted: true, allApplicationsTrusted: true, canPostEvents: true),
            .granted
        )

        XCTAssertFalse(AccessibilityStatus.notTrusted.canReadAccessibility)
        XCTAssertTrue(AccessibilityStatus.partial.canReadAccessibility)
        XCTAssertFalse(AccessibilityStatus.partial.isGranted)
        XCTAssertTrue(AccessibilityStatus.needsRelaunch.canReadAccessibility)
        XCTAssertFalse(AccessibilityStatus.needsRelaunch.isGranted)
        XCTAssertTrue(AccessibilityStatus.granted.isGranted)
    }

    func testSystemLanguageCodes() {
        XCTAssertEqual(AccessibilityRules.systemLanguageCodes(for: "zh-Hans"), ["zh_CN"])
        XCTAssertEqual(AccessibilityRules.systemLanguageCodes(for: "zh-Hant"), ["zh_TW"])
        XCTAssertEqual(AccessibilityRules.systemLanguageCodes(for: "en"), ["en"])
        XCTAssertEqual(AccessibilityRules.systemLanguageCodes(for: "pt-BR"), ["pt_BR", "pt"])
    }

    func testSurfaceClassificationForProtectionOverrideFlow() {
        let main = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 200, y: 100, width: 740, height: 780))
        let choiceSheet = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 320, y: 200, width: 500, height: 340))
        let tallApprovalSheet = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 320, y: 160, width: 480, height: 560))
        let touchIDAuth = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 440, y: 260, width: 260, height: 258))
        let passwordAuth = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 440, y: 220, width: 260, height: 338))
        let confirmAlert = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 440, y: 300, width: 260, height: 189))
        let filePanel = AccessibilityRules.SettingsWindow(layer: 8, frame: CGRect(x: 260, y: 140, width: 640, height: 480))
        let invisible = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 0, y: 0, width: 500, height: 500), alpha: 0.05)

        XCTAssertEqual(AccessibilityRules.classifySurface([]), .unknown)
        XCTAssertEqual(AccessibilityRules.classifySurface([invisible]), .unknown)
        XCTAssertEqual(AccessibilityRules.classifySurface([main]), .main)
        XCTAssertEqual(AccessibilityRules.classifySurface([choiceSheet, main]), .sheet)
        XCTAssertEqual(AccessibilityRules.classifySurface([tallApprovalSheet, main]), .tallSheet)
        XCTAssertEqual(AccessibilityRules.classifySurface([touchIDAuth, tallApprovalSheet, main]), .auth)
        XCTAssertEqual(AccessibilityRules.classifySurface([passwordAuth, tallApprovalSheet, main]), .auth)
        XCTAssertEqual(AccessibilityRules.classifySurface([confirmAlert, main]), .alert)
        XCTAssertEqual(AccessibilityRules.classifySurface([filePanel, main]), .filePanel)
    }

    func testStepProgressionAndAuthHold() {
        var progress = AccessibilityRules.GuideProgress()
        progress = AccessibilityRules.advance(progress, surface: .main, now: 1)
        XCTAssertEqual(progress.current, 0)

        progress = AccessibilityRules.advance(progress, surface: .sheet, now: 2)
        XCTAssertEqual(progress.current, 1)

        progress = AccessibilityRules.advance(progress, surface: .tallSheet, now: 3)
        XCTAssertEqual(progress.current, 2)

        progress = AccessibilityRules.advance(progress, surface: .auth, now: 4)
        XCTAssertEqual(progress.current, 3)
        XCTAssertEqual(progress.sawAuthAt, 4)

        // Immediately returning to main after Touch ID / password stays on step 3 within authHold.
        progress = AccessibilityRules.advance(progress, surface: .main, now: 6, authHold: 8)
        XCTAssertEqual(progress.current, 3)

        // After authHold expires without grant, rewinds cleanly to step 0.
        progress = AccessibilityRules.advance(progress, surface: .main, now: 13, authHold: 8)
        XCTAssertEqual(progress.current, 0)
        XCTAssertNil(progress.sawAuthAt)

        // Cancelling auth back to tallSheet immediately returns to step 2.
        progress = AccessibilityRules.advance(progress, surface: .auth, now: 20)
        progress = AccessibilityRules.advance(progress, surface: .tallSheet, now: 21)
        XCTAssertEqual(progress.current, 2)
        XCTAssertNil(progress.sawAuthAt)

        // File panel / unknown leaves progress untouched.
        progress = AccessibilityRules.advance(progress, surface: .filePanel, now: 22)
        XCTAssertEqual(progress.current, 2)
    }

    func testAnchorUnionAndBesideWindowPerch() {
        let main = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 300, y: 200, width: 700, height: 600))
        let widerSheet = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 280, y: 220, width: 760, height: 400))
        let tiny = AccessibilityRules.SettingsWindow(layer: 0, frame: CGRect(x: 0, y: 0, width: 40, height: 40))

        let anchor = AccessibilityRules.anchorRect([widerSheet, main, tiny])
        XCTAssertEqual(anchor, CGRect(x: 280, y: 200, width: 760, height: 600))

        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1080)
        let card = CGSize(width: 430, height: 180)

        // Plenty of space on right -> perches right, top-aligned with anchor.
        let rightPerch = AccessibilityRules.perch(
            cardSize: card,
            anchor: CGRect(x: 300, y: 200, width: 700, height: 600),
            screen: screen,
            gap: 12
        )
        XCTAssertEqual(rightPerch, CGPoint(x: 1012, y: 620))

        // Settings pushed near right edge -> flips to left of anchor.
        let leftPerch = AccessibilityRules.perch(
            cardSize: card,
            anchor: CGRect(x: 950, y: 200, width: 700, height: 600),
            screen: screen,
            gap: 12
        )
        XCTAssertEqual(leftPerch, CGPoint(x: 508, y: 620))

        // Too tight on both sides -> bottom-right inside anchor, clamped inside visible screen.
        let fallbackPerch = AccessibilityRules.perch(
            cardSize: card,
            anchor: CGRect(x: 100, y: 100, width: 1500, height: 800),
            screen: screen,
            gap: 12
        )
        XCTAssertEqual(fallbackPerch, CGPoint(x: 1152, y: 118))

        // Multi-monitor screen selection picks the largest overlap.
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: 0, width: 2560, height: 1440)]
        XCTAssertEqual(AccessibilityRules.screenIndex(for: CGRect(x: 1300, y: 100, width: 700, height: 600), among: screens), 1)
    }
}
