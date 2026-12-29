import XCTest
@testable import DukouCore

final class WeChatHistoryStartTests: XCTestCase {
    private let first = WeChatHistoryStart(separators: ["Monday"], label: "图片")
    private let older = WeChatHistoryStart(separators: ["Sunday"], label: "图片")

    func testHomeAloneCannotEndTheSearch() {
        var probe = WeChatHistoryStart.Probe()
        XCTAssertEqual(probe.next, .home)
        XCTAssertNil(probe.observe(first))
        XCTAssertEqual(probe.next, .scroll)
        XCTAssertNil(probe.observe(first))
        XCTAssertEqual(probe.next, .home)
        XCTAssertEqual(probe.observe(first), first)
    }

    func testLoadingOrPrependedHistoryRestartsVerification() {
        for changed in [nil, older] {
            var probe = WeChatHistoryStart.Probe()
            XCTAssertNil(probe.observe(first))
            XCTAssertNil(probe.observe(changed))
            XCTAssertEqual(probe.next, .home)
            XCTAssertNil(probe.observe(older))
            XCTAssertNil(probe.observe(older))
            XCTAssertEqual(probe.observe(older), older)
        }
        var probe = WeChatHistoryStart.Probe()
        for _ in 0..<10 { XCTAssertNil(probe.observe(nil)) }
        XCTAssertNil(probe.observe(first))
        XCTAssertNil(probe.observe(first))
        XCTAssertNil(probe.observe(older))
        XCTAssertEqual(probe.next, .scroll)
    }

    func testAStatusRowNeverCertifiesTheStartButMessageBodiesArePreserved() {
        for status in ["加载中…", "消息加载失败，点击重试", "Load more messages"] {
            XCTAssertTrue(WeChatHistoryStart(separators: [status, "Monday"], label: "图片").hasLoadPrompt)
            XCTAssertFalse(WeChatHistoryStart(separators: ["Monday"], label: status).hasLoadPrompt)
        }
    }

    func testSelectionRequiresTheSamePrefixAndMessage() {
        XCTAssertTrue(first.matchesSelection(first))
        XCTAssertTrue(first.matchesSelection(.init(separators: ["Monday"], label: "Alice 图片")))
        XCTAssertFalse(first.matchesSelection(older))
        XCTAssertFalse(first.matchesSelection(.init(separators: [], label: "图片")))
        XCTAssertFalse(first.matchesSelection(.init(separators: ["Monday"], label: "Alice 新图片")))
    }

    func testTerminalBatchesIncludeTheOldestRowEvenOnAnExactHundred() {
        for total in [1, 2, 99, 100, 101, 199, 200, 201, 12_345] {
            var ranges: [WeChatBatchRange] = []
            var count = 0
            for ordinal in 1...total {
                count += 1
                if let batch = WeChatBatchRange.endpoint(messages: count, limit: 100, reachedStart: ordinal == total) {
                    ranges.append(batch)
                    count = 0
                }
            }
            XCTAssertEqual(ranges.count, (total + 99) / 100)
            XCTAssertEqual(ranges.last, WeChatBatchRange(count: (total - 1) % 100 + 1, reachedStart: true))
            XCTAssertTrue(ranges.dropLast().allSatisfy { $0.count == 100 && !$0.reachedStart })
            XCTAssertEqual(ranges.map(\.count).reduce(0, +), total)
        }
        XCTAssertNil(WeChatBatchRange.endpoint(messages: 99, limit: 100, reachedStart: false))
        XCTAssertEqual(WeChatBatchRange.endpoint(messages: 7, limit: 7, reachedStart: false),
                       WeChatBatchRange(count: 7, reachedStart: false))
    }

    func testOnlyCompleteFullHistoryCheckpointsCanResumeIntoFullHistory() throws {
        let all = WeChatForwardRange(unit: .all, value: 1)
        let fixed = WeChatForwardRange(value: 300)
        var record = WeChatForwardInterruption(chat: "Chat", exported: 200, newest: [.init(hash: "a", height: 50)],
                                               batches: ["a", "b"], counts: [98, 100])
        XCTAssertTrue(record.canResume(fixed))
        XCTAssertFalse(record.canResume(all))
        record.allMessages = true
        let saved = try JSONDecoder().decode(WeChatForwardInterruption.self, from: JSONEncoder().encode(record))
        XCTAssertTrue(saved.canResume(all))
        XCTAssertFalse(saved.canResume(fixed))
        record.batches.removeLast()
        XCTAssertFalse(record.canResume(all))
        record.counts.removeLast()
        XCTAssertFalse(record.canResume(all))
    }
}
