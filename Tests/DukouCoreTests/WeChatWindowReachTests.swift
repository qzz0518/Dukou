import CoreGraphics
import XCTest
@testable import DukouCore

final class WeChatWindowReachTests: XCTestCase {
    private let primary = WeChatDisplay(
        frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 0, y: 30, width: 2560, height: 1350)
    )

    /// Exact geometry captured in GitHub issue #21's latest.json:
    /// WeChat window `[347, 153, 2316, 1320]` (`maxX = 2663`, `maxY = 1473`) on
    /// a `2560 × 1440` display put right-side bubble clicks at `x = 2574` off-screen.
    func testIssue21RightOverhangDetectedAndClampedWithoutResizing() {
        let window = CGRect(x: 347, y: 153, width: 2316, height: 1320)
        let list = CGRect(x: 647, y: 205, width: 2012, height: 967)

        XCTAssertFalse(WeChatWindowReach.isPointOnScreen(CGPoint(x: 2574, y: 273), displays: [primary.frame]))
        XCTAssertFalse(WeChatWindowReach.isListReachable(list: list, window: window, displays: [primary.frame]))

        let clamped = WeChatWindowReach.clampedWindowFrame(window: window, displays: [primary])
        XCTAssertEqual(clamped, CGRect(x: 244, y: 60, width: 2316, height: 1320))

        // Shifting `list` by the same delta brings every required click point on-screen.
        let dx = clamped!.minX - window.minX
        let dy = clamped!.minY - window.minY
        let movedList = list.offsetBy(dx: dx, dy: dy)
        XCTAssertTrue(WeChatWindowReach.isListReachable(list: movedList, window: clamped, displays: [primary.frame]))
    }

    /// A full-screen WeChat window covers the menu bar and Dock; reachability
    /// must accept it against full display bounds without nudging.
    func testFullscreenWindowIsReachable() {
        let window = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let list = CGRect(x: 300, y: 48, width: 2260, height: 1120)
        XCTAssertTrue(WeChatWindowReach.isListReachable(list: list, window: window, displays: [primary.frame]))
    }

    func testAllFourEdgeOverhangsAreDetected() {
        // Left overhang: checkbox (`minX + 22`) and left bubble (`minX + 85`) off-screen.
        let leftClipped = CGRect(x: -100, y: 100, width: 900, height: 800)
        XCTAssertFalse(WeChatWindowReach.isListReachable(list: leftClipped, displays: [primary.frame]))

        // Right overhang: right bubble (`maxX - 85`) off-screen.
        let rightClipped = CGRect(x: 1800, y: 100, width: 900, height: 800)
        XCTAssertFalse(WeChatWindowReach.isListReachable(list: rightClipped, displays: [primary.frame]))

        // Top overhang: top row click (`minY + 24`) off-screen.
        let topClipped = CGRect(x: 400, y: -40, width: 900, height: 800)
        XCTAssertFalse(WeChatWindowReach.isListReachable(list: topClipped, displays: [primary.frame]))

        // Bottom overhang: bottom row click (`maxY - 24`) off-screen.
        let bottomClipped = CGRect(x: 400, y: 700, width: 900, height: 800)
        XCTAssertFalse(WeChatWindowReach.isListReachable(list: bottomClipped, displays: [primary.frame]))

        // Bottom action-bar overhang: list itself is on screen, but the composer /
        // multi-select action bar below it is pushed off the bottom of the display.
        let windowOffBottom = CGRect(x: 300, y: 700, width: 1200, height: 900)
        let listNearBottom = CGRect(x: 560, y: 750, width: 940, height: 630) // maxY = 1380, bar midY = 1490 > 1440
        XCTAssertTrue(WeChatWindowReach.isListReachable(list: listNearBottom, displays: [primary.frame]))
        XCTAssertFalse(WeChatWindowReach.isListReachable(list: listNearBottom, window: windowOffBottom, displays: [primary.frame]))
    }

    func testOversizedWindowClampsToVisibleFrame() {
        let oversized = CGRect(x: -50, y: -20, width: 2800, height: 1500)
        let clamped = WeChatWindowReach.clampedWindowFrame(window: oversized, displays: [primary])
        XCTAssertEqual(clamped, primary.visibleFrame)
    }

    func testMultiMonitorLayoutsAndSpanningWindow() {
        let left = WeChatDisplay(
            frame: CGRect(x: -1920, y: 360, width: 1920, height: 1080),
            visibleFrame: CGRect(x: -1920, y: 385, width: 1920, height: 1055)
        )
        let right = WeChatDisplay(
            frame: CGRect(x: 2560, y: 360, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 2560, y: 385, width: 1920, height: 1055)
        )
        let above = WeChatDisplay(
            frame: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: -1055, width: 1920, height: 1055)
        )
        let below = WeChatDisplay(
            frame: CGRect(x: 0, y: 1440, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 1440, width: 1920, height: 1020)
        )
        let allDisplays = [primary, left, right, above, below]
        let allFrames = allDisplays.map(\.frame)

        // Window cleanly spanning primary and right displays stays reachable without nudging.
        let spanningList = CGRect(x: 2000, y: 420, width: 1200, height: 800)
        XCTAssertTrue(WeChatWindowReach.isListReachable(list: spanningList, displays: allFrames))

        // Window overhanging off the far left of the left monitor clamps onto the left monitor.
        let offLeft = CGRect(x: -2100, y: 450, width: 1000, height: 800)
        XCTAssertEqual(
            WeChatWindowReach.clampedWindowFrame(window: offLeft, displays: allDisplays),
            CGRect(x: -1920, y: 450, width: 1000, height: 800)
        )

        // Window overhanging above the top monitor clamps onto the top monitor.
        let offTop = CGRect(x: 200, y: -1200, width: 1000, height: 800)
        XCTAssertEqual(
            WeChatWindowReach.clampedWindowFrame(window: offTop, displays: allDisplays),
            CGRect(x: 200, y: -1055, width: 1000, height: 800)
        )

        // Window overhanging below the bottom monitor clamps onto the bottom monitor.
        let offBottom = CGRect(x: 200, y: 1800, width: 1000, height: 800)
        XCTAssertEqual(
            WeChatWindowReach.clampedWindowFrame(window: offBottom, displays: allDisplays),
            CGRect(x: 200, y: 1660, width: 1000, height: 800)
        )
    }

    func testAppKitToCGConversionAcrossRelativePositions() {
        let primaryHeight: CGFloat = 1440
        // Primary display (0, 0, 2560, 1440) with 30pt menu bar and 60pt Dock.
        XCTAssertEqual(
            WeChatWindowReach.cgRect(fromAppKit: CGRect(x: 0, y: 0, width: 2560, height: 1440), primaryHeight: primaryHeight),
            CGRect(x: 0, y: 0, width: 2560, height: 1440)
        )
        XCTAssertEqual(
            WeChatWindowReach.cgRect(fromAppKit: CGRect(x: 0, y: 60, width: 2560, height: 1350), primaryHeight: primaryHeight),
            CGRect(x: 0, y: 30, width: 2560, height: 1350)
        )
        // Secondary display to the left, bottom-aligned with primary.
        XCTAssertEqual(
            WeChatWindowReach.cgRect(fromAppKit: CGRect(x: -1920, y: 0, width: 1920, height: 1080), primaryHeight: primaryHeight),
            CGRect(x: -1920, y: 360, width: 1920, height: 1080)
        )
        // Secondary display to the right, bottom-aligned with primary.
        XCTAssertEqual(
            WeChatWindowReach.cgRect(fromAppKit: CGRect(x: 2560, y: 0, width: 1920, height: 1080), primaryHeight: primaryHeight),
            CGRect(x: 2560, y: 360, width: 1920, height: 1080)
        )
        // Secondary display directly above primary.
        XCTAssertEqual(
            WeChatWindowReach.cgRect(fromAppKit: CGRect(x: 0, y: 1440, width: 1920, height: 1080), primaryHeight: primaryHeight),
            CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        )
        // Secondary display directly below primary.
        XCTAssertEqual(
            WeChatWindowReach.cgRect(fromAppKit: CGRect(x: 0, y: -1080, width: 1920, height: 1080), primaryHeight: primaryHeight),
            CGRect(x: 0, y: 1440, width: 1920, height: 1080)
        )
    }

    func testEmptyDisplaysFailsOpenAndEmptyListIsUnreachable() {
        let list = CGRect(x: 647, y: 205, width: 2012, height: 967)
        XCTAssertTrue(WeChatWindowReach.isListReachable(list: list, displays: []))
        XCTAssertFalse(WeChatWindowReach.isListReachable(list: .zero, displays: [primary.frame]))
        XCTAssertNil(WeChatWindowReach.clampedWindowFrame(window: .zero, displays: [primary]))
        XCTAssertNil(WeChatWindowReach.clampedWindowFrame(window: list, displays: []))
    }
}
