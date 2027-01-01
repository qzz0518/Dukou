import CoreGraphics
import XCTest
@testable import DukouCore

final class WeChatRowReachTests: XCTestCase {
    private let list = CGRect(x: 867, y: 86, width: 631, height: 841)
    private func reach(_ y: CGFloat, _ height: CGFloat) -> WeChatRowReach {
        .of(row: CGRect(x: 867, y: y, width: 631, height: height), in: list)
    }

    /// The two positions a real run went back and forth between.
    func testTallMessageKeepsComingDownUntilItsTopIsInView() {
        XCTAssertEqual(reach(-22, 877), .above)
        XCTAssertEqual(reach(68, 877), .above)
        XCTAssertEqual(reach(158, 877), .reachable)
    }

    func testShortMessage() {
        XCTAssertEqual(reach(60, 57), .above)
        XCTAssertEqual(reach(90, 57), .reachable)
        XCTAssertEqual(reach(866, 57), .reachable)
        XCTAssertEqual(reach(867, 57), .below)
    }

    /// Full-history export can land on a flush-top first message with no
    /// separator above it; with `inset: 0` that row is already reachable.
    func testFlushTopRowIsReachableWithoutTopInset() {
        let flush = CGRect(x: 867, y: list.minY, width: 631, height: 57)
        let clipped = CGRect(x: 867, y: list.minY - 1, width: 631, height: 57)
        XCTAssertEqual(WeChatRowReach.of(row: flush, in: list), .above)
        XCTAssertEqual(WeChatRowReach.of(row: flush, in: list, inset: 0), .reachable)
        XCTAssertEqual(WeChatRowReach.of(row: clipped, in: list, inset: 0), .above)
    }

    /// Whatever is off the edge is never sent further off it.
    func testDirectionAlwaysLeadsTowardsReach() {
        for height in stride(from: CGFloat(41), through: 2000, by: 37) {
            for y in stride(from: CGFloat(-2100), through: 1000, by: 13) {
                switch reach(y, height) {
                case .above: XCTAssertLessThan(y, 90)
                case .below: XCTAssertGreaterThan(y, 90)
                case .reachable: XCTAssertGreaterThanOrEqual(y, 90)
                }
            }
        }
    }
}
