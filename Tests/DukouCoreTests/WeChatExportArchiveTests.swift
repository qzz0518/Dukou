import Foundation
import XCTest
import zlib
@testable import DukouCore

final class WeChatExportArchiveTests: XCTestCase {
    private var temporary: TemporaryInbox!
    override func setUp() { temporary = TemporaryInbox() }
    override func tearDown() { temporary.tearDown() }

    func testMergedZIPContainsChronologicalTextAndBothSameNamedAttachments() throws {
        let firstText = "·甲\n2026年9月8日 09:10\n重复\n\n·甲\n2026年9月8日 09:11\nimages/photo.png\n"
        let secondText = "·乙\n2026年9月8日 10:20\n重复\n\n·乙\n2026年9月8日 10:21\nimages/photo.png\n"
        let first = try batch([("聊天记录.txt", Data(firstText.utf8)), ("images/photo.png", Data([1, 2, 3]))])
        let second = try batch([("聊天记录.txt", Data(secondText.utf8)), ("images/photo.png", Data([4, 5, 6]))])
        let originalBytes = try [first, second].map { try Data(contentsOf: $0.items[0].url) }
        let ready = try WeChatExportArchive.merge([first, second], chat: "测试群", fallbackCounts: [99, 99], in: temporary.inbox)
        let merged = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: ready))
        XCTAssertEqual(merged.items.count, 1)
        let file = merged.items[0]
        XCTAssertTrue(file.displayName.contains("测试群"))
        XCTAssertTrue(file.displayName.contains("20260908"))
        XCTAssertTrue(file.displayName.contains("4条"))
        let extracted = try unzip(file.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("index.html").path))
        let text = try String(contentsOf: extracted.appendingPathComponent("聊天记录.txt"), encoding: .utf8)
        XCTAssertTrue(text.contains(firstText)); XCTAssertTrue(text.contains(secondText))
        XCTAssertLessThan(try XCTUnwrap(text.range(of: firstText)?.lowerBound), try XCTUnwrap(text.range(of: secondText)?.lowerBound))
        XCTAssertEqual(text.components(separatedBy: "重复").count - 1, 2, "Do not deduplicate repeated messages")
        for (index, value) in [Data([1, 2, 3]), Data([4, 5, 6])].enumerated() {
            let path = "batches/000\(index + 1)/images/photo.png"
            XCTAssertTrue(text.contains(path))
            XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(path)), value)
        }
        XCTAssertEqual(try String(contentsOf: extracted.appendingPathComponent("batches/0001/聊天记录.txt"), encoding: .utf8), firstText)
        XCTAssertEqual(try [first, second].map { try Data(contentsOf: $0.items[0].url) }, originalBytes)
        XCTAssertFalse(text.contains(temporary.root.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.staging.path), [])
    }

    func testRenamingUsesActualCountAndDatesWithoutChangingZIPBytes() throws {
        let text = "·甲\n2026年9月8日 11:25\n正文\n"
        let original = try batch([("聊天记录.txt", Data(text.utf8))])
        let data = try Data(contentsOf: original.items[0].url)
        try WeChatExportArchive.rename(original, chat: "客户/测试群", fallbackCount: 100)
        let renamed = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: original.directory))
        XCTAssertTrue(renamed.items[0].displayName.contains("1条"))
        XCTAssertTrue(renamed.items[0].displayName.contains("20260908"))
        XCTAssertFalse(renamed.items[0].displayName.contains("导出"))
        XCTAssertEqual(renamed.items[0].id, original.items[0].id)
        XCTAssertEqual(try Data(contentsOf: renamed.items[0].url), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.items[0].url.path))
    }

    func testRenamingAndMergingFollowTheNameTemplate() throws {
        let text = Data("·甲\n2026年9月8日 11:25\n正文\n".utf8)
        let first = try batch([("聊天记录.txt", text)])
        let second = try batch([("聊天记录.txt", text)])
        let ready = try WeChatExportArchive.merge([first, second], chat: "测试群", fallbackCounts: [1, 1], in: temporary.inbox,
                                                  nameTemplate: "{名称}-{条数}")
        XCTAssertEqual(InboxReader(inbox: temporary.inbox).batch(at: ready)?.items.first?.displayName, "测试群-2条.zip")
        try WeChatExportArchive.rename(first, chat: "测试群", fallbackCount: 1, part: 1, nameTemplate: "{名称}")
        XCTAssertEqual(InboxReader(inbox: temporary.inbox).batch(at: first.directory)?.items.first?.displayName, "测试群_第1批.zip")
    }

    func testUnknownTextAndAttachmentOnlyFormatsStillMergeWithoutBeingDiscarded() throws {
        let future = Data("新版格式\n[未知卡片]\n内容照常保留".utf8)
        let first = try batch([("聊天记录.txt", future), ("contact.vcf", Data("future card".utf8))])
        let second = try batch([("audio.dat", Data([7, 8]))])
        let ready = try WeChatExportArchive.merge([first, second], chat: "测试", fallbackCounts: [4, 2], in: temporary.inbox)
        let item = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: ready)?.items.first)
        XCTAssertTrue(item.displayName.contains("导出")); XCTAssertTrue(item.displayName.contains("6条"))
        let extracted = try unzip(item.url)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("batches/0001/聊天记录.txt")), future)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("batches/0002/audio.dat")), Data([7, 8]))
        try WeChatExportArchive.rename(first, chat: "测试", fallbackCount: 4)
        let renamed = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: first.directory)?.items.first)
        XCTAssertTrue(renamed.displayName.contains("导出")); XCTAssertTrue(renamed.displayName.contains("4条"))
    }

    func testUnmergedBatchesWithIdenticalTimesAndCountsKeepDistinctNames() throws {
        let text = Data("·甲\n2026年9月8日 11:25\n正文\n".utf8)
        let first = try batch([("聊天记录.txt", text)])
        let second = try batch([("聊天记录.txt", text)])
        let longChat = String(repeating: "很长的群名", count: 40)
        try WeChatExportArchive.rename(first, chat: longChat, fallbackCount: 1, part: 1)
        try WeChatExportArchive.rename(second, chat: longChat, fallbackCount: 1, part: 2)
        let reader = InboxReader(inbox: temporary.inbox)
        let names = try [first, second].map { try XCTUnwrap(reader.batch(at: $0.directory)?.items.first?.displayName) }
        XCTAssertNotEqual(names[0], names[1])
        XCTAssertTrue(names[0].hasSuffix("_1条_第1批.zip"))
        XCTAssertTrue(names[1].hasSuffix("_1条_第2批.zip"))
        XCTAssertTrue(names.allSatisfy { $0.utf8.count <= 200 })
    }

    func testPrepareKeepsHTMLPreviewIndependentFromMergingAndPreservesOriginalBytes() throws {
        for mergeArchives in [false, true] {
            for htmlPreview in [false, true] {
                let texts = ["·甲\n2026年9月8日 11:25\n第一条\n", "·乙\n2026年9月8日 11:25\n第二条\n"]
                let sources = try texts.map { try batch([("聊天记录.txt", Data($0.utf8))]) }
                let originalBytes = try sources.map { try Data(contentsOf: $0.items[0].url) }
                let directories = try WeChatExportArchive.prepare(sources, chat: "测试群", fallbackCounts: [1, 1],
                                                                 mergeArchives: mergeArchives, htmlPreview: htmlPreview,
                                                                 in: temporary.inbox, selfSender: "乙")
                XCTAssertEqual(directories.count, mergeArchives ? 1 : 2)
                let reader = InboxReader(inbox: temporary.inbox)
                var names: [String] = []
                for (index, directory) in directories.enumerated() {
                    let prepared = try XCTUnwrap(reader.batch(at: directory))
                    let item = try XCTUnwrap(prepared.items.first)
                    names.append(item.displayName)
                    let extracted = try unzip(item.url)
                    XCTAssertEqual(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("index.html").path), htmlPreview)
                    if htmlPreview {
                        let messages = try previewMessages(in: extracted)
                        XCTAssertEqual(messages.compactMap { $0["sender"] as? String }, mergeArchives ? ["甲", "乙"] : [index == 0 ? "甲" : "乙"])
                        let expectedSelfSender: String? = mergeArchives || index == 1 ? "乙" : nil
                        XCTAssertEqual(try previewDocument(in: extracted)["defaultSelfSender"] as? String, expectedSelfSender)
                    }
                }
                if !mergeArchives {
                    XCTAssertNotEqual(names[0], names[1])
                    XCTAssertTrue(names[0].hasSuffix("_1条_第1批.zip"))
                    XCTAssertTrue(names[1].hasSuffix("_1条_第2批.zip"))
                }
                let refreshedSources = try sources.map { try XCTUnwrap(reader.batch(at: $0.directory)) }
                XCTAssertEqual(try refreshedSources.map { try Data(contentsOf: $0.items[0].url) }, originalBytes)
                if !mergeArchives && !htmlPreview {
                    XCTAssertEqual(directories, sources.map(\.directory))
                } else {
                    XCTAssertTrue(Set(directories).isDisjoint(with: sources.map(\.directory)))
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.staging.path), [])
            }
        }
    }

    func testPrepareAddsRootHTMLToASingleBatchWithEitherMergeSetting() throws {
        for mergeArchives in [false, true] {
            let nickname = "  小林 <&> \"'  "
            let text = "·\(nickname)\n2026年9月8日 11:25\nimages/photo.png\n"
            let photo = Data([1, 2, 3])
            let source = try batch([("聊天记录.txt", Data(text.utf8)), ("images/photo.png", photo)])
            let originalBytes = try Data(contentsOf: source.items[0].url)
            let directories = try WeChatExportArchive.prepare([source], chat: "单批群聊", fallbackCounts: [1],
                                                             mergeArchives: mergeArchives, htmlPreview: true, in: temporary.inbox,
                                                             selfSender: nickname)
            XCTAssertEqual(directories.count, 1)
            let directory = try XCTUnwrap(directories.first)
            XCTAssertNotEqual(directory, source.directory)
            let item = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: directory)?.items.first)
            XCTAssertFalse(item.displayName.contains("第1批"))
            let extracted = try unzip(item.url)
            let messages = try previewMessages(in: extracted)
            XCTAssertEqual(messages.compactMap { $0["sender"] as? String }, [nickname])
            XCTAssertEqual(try previewDocument(in: extracted)["defaultSelfSender"] as? String, nickname)
            XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("batches/0001/images/photo.png")), photo)
            XCTAssertEqual(try Data(contentsOf: source.items[0].url), originalBytes)
        }
    }

    func testCancellingAfterHTMLGenerationLeavesOnlyNativeReceipts() throws {
        let source = try batch([("聊天记录.txt", Data("·甲\n2026年9月8日 11:25\n正文\n".utf8))])
        let originalBytes = try Data(contentsOf: source.items[0].url)
        var cancelledAfterHTML = false
        XCTAssertThrowsError(try WeChatExportArchive.prepare([source], chat: "测试", fallbackCounts: [1],
                                                           mergeArchives: false, htmlPreview: true, in: temporary.inbox) {
            let stages = try FileManager.default.contentsOfDirectory(at: self.temporary.inbox.staging, includingPropertiesForKeys: nil)
            if stages.contains(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("merge-work/payload/index.html").path) }) {
                cancelledAfterHTML = true
                throw CancellationError()
            }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(cancelledAfterHTML, "Cancel after the HTML has been written, before its ZIP is published")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.ready.path), [source.id.uuidString])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.staging.path), [])
        XCTAssertEqual(try Data(contentsOf: source.items[0].url), originalBytes)
    }

    func testCancellingBetweenPreviewPartsRemovesAlreadyPreparedReplacements() throws {
        let text = Data("·甲\n2026年9月8日 11:25\n正文\n".utf8)
        let sources = try [batch([("聊天记录.txt", text)]), batch([("聊天记录.txt", text)])]
        let originalBytes = try sources.map { try Data(contentsOf: $0.items[0].url) }
        let nativeReceipts = Set(sources.map { $0.id.uuidString })
        var cancelledAfterFirstPart = false
        XCTAssertThrowsError(try WeChatExportArchive.prepare(sources, chat: "测试", fallbackCounts: [1, 1],
                                                           mergeArchives: false, htmlPreview: true, in: temporary.inbox) {
            let ready = Set(try FileManager.default.contentsOfDirectory(atPath: self.temporary.inbox.ready.path))
            if !ready.subtracting(nativeReceipts).isEmpty {
                cancelledAfterFirstPart = true
                throw CancellationError()
            }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(cancelledAfterFirstPart, "Cancel when the next part starts with the first replacement already published")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.ready.path)), nativeReceipts)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.staging.path), [])
        XCTAssertEqual(try sources.map { try Data(contentsOf: $0.items[0].url) }, originalBytes)
    }

    func testMergeRejectsTraversalLinksAliasesAndCorruptionWithoutPublishingOrChangingSources() throws {
        let unsafe: [Data] = [
            zip([("../escape.txt", Data([1]), 0o100600)]),
            zip([("/absolute.txt", Data([1]), 0o100600)]),
            zip([("link", Data("../target".utf8), 0o120777)]),
            zip([("Images/a", Data([1]), 0o100600), ("images/b", Data([2]), 0o100600)]),
        ]
        var corrupted = zip([("file.bin", Data([1, 2, 3]), 0o100600)])
        corrupted[38] ^= 0xff
        for data in unsafe + [corrupted] {
            let source = try batch(data: data)
            let countBefore = try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.ready.path).count
            XCTAssertThrowsError(try WeChatExportArchive.merge([source], chat: "测试", fallbackCounts: [1], in: temporary.inbox))
            XCTAssertEqual(try Data(contentsOf: source.items[0].url), data)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.ready.path).count, countBefore)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.staging.path), [])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.root.appendingPathComponent("escape.txt").path))
    }

    func testCancellationDuringExtractionLeavesNativeSourcesAndNoPartialOutput() throws {
        let source = try batch([("large.bin", Data(repeating: 0x35, count: 2_000_000))])
        var checks = 0
        XCTAssertThrowsError(try WeChatExportArchive.merge([source], chat: "测试", fallbackCounts: [1], in: temporary.inbox) {
            checks += 1
            if checks == 15 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.ready.path), [source.id.uuidString])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.staging.path), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.items[0].url.path))
    }

    func testUnsavedImagesAndVideosLeaveOnlyTheirFilesAndEveryMessageStays() throws {
        let media = "聊天记录内的图片、视频和文件"
        let bodies = ["开会[捂脸]", "[图片] 图片_1.jpg", "[视频] 视频_1.mp4", "[文件] 截图.png", "[图片] 截图.png", "[动画表情]",
                      "[聊天记录]\n\n    ·乙\n    2026年9月7日 08:00\n    [图片] 图片_2.jpg", "[视频号] 标题 https://example.com/a"]
        let transcript = bodies.enumerated().map { "·甲\n2026年9月8日 09:\(10 + $0.offset)\n\($0.element)\n" }.joined(separator: "\n")
        let files = [("聊天记录.txt", Data(transcript.utf8)), ("\(media)/图片_1.jpg", Data([1])), ("\(media)/图片_2.jpg", Data([2])),
                     ("\(media)/视频_1.mp4", Data([3])), ("\(media)/截图.png", Data([4]))]
        for (saveImages, saveVideos, left) in [(false, true, ["截图.png", "视频_1.mp4"]), (true, false, ["图片_1.jpg", "图片_2.jpg", "截图.png"]),
                                               (false, false, ["截图.png"])] {
            let source = try batch(files)
            let originalBytes = try Data(contentsOf: source.items[0].url)
            let directories = try WeChatExportArchive.prepare([source], chat: "测试群", fallbackCounts: [100], mergeArchives: false, htmlPreview: true,
                                                             saveImages: saveImages, saveVideos: saveVideos, in: temporary.inbox)
            let item = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: XCTUnwrap(directories.first))?.items.first)
            XCTAssertTrue(item.displayName.contains("8条"), item.displayName)
            let extracted = try unzip(item.url)
            XCTAssertEqual(try String(contentsOf: extracted.appendingPathComponent("batches/0001/聊天记录.txt"), encoding: .utf8), transcript)
            let root = try String(contentsOf: extracted.appendingPathComponent("聊天记录.txt"), encoding: .utf8)
            XCTAssertTrue(root.contains(transcript))
            XCTAssertEqual(root.contains("未选择保存图片"), !saveImages)
            XCTAssertEqual(root.contains("未选择保存视频"), !saveVideos)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: extracted.appendingPathComponent("batches/0001/\(media)").path).sorted(), left)
            XCTAssertEqual(try previewMessages(in: extracted).count, bodies.count)
            XCTAssertEqual(try Data(contentsOf: source.items[0].url), originalBytes)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.staging.path), [])
    }

    func testUnsavedMediaRepackagesAPlainExportAndRemovesAnEmptiedFolder() throws {
        let text = "·甲\n2026年9月8日 11:25\n[图片] a.png\n"
        let sources = try [batch([("聊天记录.txt", Data(text.utf8)), ("聊天记录内的图片、视频和文件/a.png", Data([1]))]),
                           batch([("聊天记录.txt", Data(text.utf8)), ("聊天记录内的图片、视频和文件/a.png", Data([1]))])]
        let directories = try WeChatExportArchive.prepare(sources, chat: "测试群", fallbackCounts: [1, 1], mergeArchives: false, htmlPreview: false,
                                                         saveImages: false, in: temporary.inbox)
        XCTAssertEqual(directories.count, 2)
        XCTAssertTrue(Set(directories).isDisjoint(with: sources.map(\.directory)))
        let item = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: directories[1])?.items.first)
        XCTAssertTrue(item.displayName.hasSuffix("_1条_第2批.zip"), item.displayName)
        let extracted = try unzip(item.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("index.html").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: extracted.appendingPathComponent("batches/0001").path), ["聊天记录.txt"])
    }

    func testMediaInAnUnparsedTranscriptIsJudgedByExtension() throws {
        let future = Data("新版格式\n[图片] a.png".utf8)
        let source = try batch([("聊天记录.txt", future), ("a.png", Data([1])), ("clip.mov", Data([2])), ("notes.docx", Data([3]))])
        let ready = try WeChatExportArchive.merge([source], chat: "测试", fallbackCounts: [4], in: temporary.inbox, saveImages: false, saveVideos: false)
        let item = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: ready)?.items.first)
        XCTAssertTrue(item.displayName.contains("4条"))
        let extracted = try unzip(item.url)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("batches/0001/聊天记录.txt")), future)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: extracted.appendingPathComponent("batches/0001").path).sorted(),
                       ["notes.docx", "聊天记录.txt"])
    }

    func testMarkdownIsOneNoteAcrossBatchesWhateverMergingSays() throws {
        let first = try batch([("聊天记录.txt", Data("·甲\n2026年9月8日 09:10\n[图片] photo.png\n".utf8)), ("images/photo.png", Data([1, 2, 3]))])
        let second = try batch([("聊天记录.txt", Data("·乙\n2026年9月8日 10:20\n第二批\n".utf8))])
        let prepared = try WeChatExportArchive.prepare([first, second], chat: "测试群", fallbackCounts: [1, 1], mergeArchives: false,
                                                       htmlPreview: false, markdown: true, in: temporary.inbox)
        XCTAssertEqual(prepared.count, 1)
        let item = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: prepared[0])).items[0]
        let extracted = try unzip(item.url)
        let note = try String(contentsOf: extracted.appendingPathComponent("聊天记录.md"), encoding: .utf8)
        XCTAssertTrue(note.contains("messages: 2"))
        XCTAssertTrue(note.contains("![photo.png](batches/0001/images/photo.png)"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("batches/0001/images/photo.png").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("index.html").path))
    }

    func testAShareThatIsNotAChatExportKeepsItsName() throws {
        let file = try batch([("报告.docx", Data([1, 2, 3]))])
        try WeChatExportArchive.rename(file, chat: "测试群", fallbackCount: nil, requiringRecords: true)
        XCTAssertEqual(try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: file.directory)).items[0].displayName, "聊天记录.zip")

        let export = try batch([("聊天记录.txt", Data("·甲\n2026年9月8日 11:25\n正文\n".utf8))])
        try WeChatExportArchive.rename(export, chat: "测试群", fallbackCount: nil, requiringRecords: true)
        let renamed = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: export.directory))
        XCTAssertTrue(renamed.items[0].displayName.hasPrefix("测试群_20260908"))
    }

    func testChatNameSurvivesLaterStateChanges() throws {
        let export = try batch([("聊天记录.txt", Data("·甲\n2026年9月8日 11:25\n正文\n".utf8))])
        let reader = InboxReader(inbox: temporary.inbox)
        try reader.recordChatName("测试群", for: export.id)
        try reader.recordOutcome(BatchOutcome(kind: .delivered, at: Date()), targetName: "Claude", for: export.id)
        try reader.markConsumed(itemIDs: Set(export.items.map(\.id)), in: export.id)
        let read = try XCTUnwrap(reader.batch(at: export.directory))
        XCTAssertEqual(read.chatName, "测试群")
        XCTAssertEqual(read.targetName, "Claude")
    }

    func testSpanCoversNativeExportsAndIgnoresWhatHasNoDates() throws {
        let first = try batch([("聊天记录.txt", Data("·甲\n2026年9月8日 09:10\n一\n\n·甲\n2026年9月8日 09:40\n二\n".utf8))])
        let second = try batch([("聊天记录.txt", Data("·乙\n2026年9月9日 10:20\n三\n".utf8))])
        let other = try batch([("报告.docx", Data([1]))])
        let span = try XCTUnwrap(WeChatNativeArchive.span(of: [first, second, other].map { $0.items[0].url }))
        XCTAssertEqual(span.end.timeIntervalSince(span.start), 25 * 3600 + 10 * 60)
        XCTAssertNil(WeChatNativeArchive.span(of: [other.items[0].url]))
        let merged = try WeChatExportArchive.merge([first, second], chat: "测试群", fallbackCounts: [2, 1], in: temporary.inbox)
        let mergedURL = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: merged)).items[0].url
        XCTAssertNil(WeChatNativeArchive.span(of: [mergedURL]), "The combined TXT is not a native transcript")
    }

    /// Issue #18: one message stood for both, and either ended a quick forward
    /// at the batch it happened in.
    func testAnExportTheReaderStopsAtIsToldApartFromAnEmptyOne() throws {
        let text = Data("·甲\n2026年9月8日 11:25\n正文\n".utf8)
        let whole = zip([("聊天记录.txt", text, 0o100600), ("file.bin", Data([1, 2, 3]), 0o100600)])
        XCTAssertEqual(try WeChatNativeArchive.messageCount(whole), 1)

        var corrupted = whole
        corrupted[whole.count - 22 - 1] ^= 0xff // the last entry's name, in the directory
        var elsewhere = whole // where a ZIP64 archive says its directory is
        elsewhere.replaceSubrange(whole.count - 6..<whole.count - 2, with: [0xff, 0xff, 0xff, 0xff])
        var bomb = whole // an attachment claiming two gigabytes
        let size = try XCTUnwrap(bomb.lastRange(of: Data("file.bin".utf8))).lowerBound - 46 + 24
        bomb.replaceSubrange(size..<size + 4, with: [0, 0, 0, 0x80])
        let repeated = zip([("聊天记录.txt", text, 0o100600), ("同名.pdf", Data([1]), 0o100600), ("同名.pdf", Data([2]), 0o100600)])
        for data in [corrupted, elsewhere, bomb, repeated] {
            XCTAssertThrowsError(try WeChatNativeArchive.messageCount(data)) { error in
                guard case WeChatReadError.unreadableArchive = error else { return XCTFail("\(error)") }
            }
        }
        for data in [Data(whole.dropLast(8)), zip([("聊天记录.txt", Data(), 0o100600)])] {
            XCTAssertThrowsError(try WeChatNativeArchive.messageCount(data)) { error in
                XCTAssertEqual(error as? WeChatReadError, .invalidTranscript)
            }
        }
    }

    func testAnExportWithMoreThanAThousandFilesIsRead() throws {
        let text = Data("·甲\n2026年9月8日 11:25\n正文\n\n·乙\n2026年9月8日 11:26\n正文\n".utf8)
        let files = (1...1200).map { ("聊天记录内的图片、视频和文件/\($0).bin", Data([UInt8(truncatingIfNeeded: $0)])) }
        let source = try batch([("聊天记录.txt", text)] + files)
        XCTAssertEqual(try WeChatNativeArchive.messageCount(Data(contentsOf: source.items[0].url)), 2)
        let merged = try WeChatExportArchive.merge([source], chat: "测试", fallbackCounts: [2], in: temporary.inbox)
        let extracted = try unzip(XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: merged)).items[0].url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: extracted.appendingPathComponent("batches/0001/聊天记录内的图片、视频和文件").path).count, 1200)
    }

    func testAnUnreadableExportIsStillNamedAndOnlyRepackagingStops() throws {
        let data = zip([("同名.pdf", Data([1]), 0o100600), ("同名.pdf", Data([2]), 0o100600)])
        let source = try batch(data: data)
        XCTAssertThrowsError(try WeChatExportArchive.prepare([source], chat: "测试", fallbackCounts: [100],
                                                           mergeArchives: false, htmlPreview: true, in: temporary.inbox)) { error in
            guard case WeChatReadError.unreadableArchive = error else { return XCTFail("\(error)") }
            XCTAssertTrue(error.localizedDescription.contains("代码"), error.localizedDescription)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.inbox.ready.path), [source.id.uuidString])
        let directories = try WeChatExportArchive.prepare([source], chat: "测试", fallbackCounts: [100],
                                                         mergeArchives: false, htmlPreview: false, in: temporary.inbox)
        let item = try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: XCTUnwrap(directories.first))?.items.first)
        XCTAssertTrue(item.displayName.hasPrefix("测试_") && item.displayName.hasSuffix("_100条.zip"), item.displayName)
        XCTAssertEqual(try Data(contentsOf: item.url), data)
    }

    // MARK: Adding to a note

    /// Message `n` of a made-up chat: three a day, every fourth with a photo.
    private func entry(_ n: Int, photo: String = "p") -> String {
        let day = n / 3 + 1
        return "·\(n % 2 == 0 ? "甲" : "乙")\n2026-9-\(day) 0\(n % 3 + 1):00\n" + (n % 4 == 0 ? "[Photo] \(photo)\(n).jpg" : "message \(n)") + "\n"
    }
    private func export(_ range: Range<Int>, photo: String = "p") throws -> ReadyBatch {
        try batch([("Chat History.txt", Data(range.map { entry($0, photo: photo) }.joined(separator: "\n").utf8))]
            + range.filter { $0 % 4 == 0 }.map { ("media/\(photo)\($0).jpg", Data([UInt8($0)])) })
    }
    private func saved(_ batches: [ReadyBatch]) throws -> WeChatNote {
        let ready = try WeChatExportArchive.merge(batches, chat: "Test", fallbackCounts: batches.map { _ in 1 }, in: temporary.inbox, htmlPreview: true, markdown: true)
        let folder = try unzip(try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: ready)).items[0].url)
        return try XCTUnwrap(WeChatNote.latest(chat: "Test", in: folder))
    }
    private func text(_ note: WeChatNote, _ name: String = "聊天记录.md") throws -> String {
        try String(contentsOf: note.folder.appendingPathComponent(name), encoding: .utf8)
    }
    private func withoutPaths(_ note: String) -> String {
        note.replacingOccurrences(of: #"batches/\d+"#, with: "batches", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^exported: .*$"#, with: "", options: .regularExpression)
    }

    func testAddingToANoteGivesTheNoteAFullExportWouldHave() throws {
        let whole = try saved([export(0..<30), export(30..<60)])
        var note = try saved([export(0..<30)])
        XCTAssertEqual(try note.update(with: [export(5..<45), export(45..<60)]), 30)
        XCTAssertEqual(withoutPaths(try text(note)), withoutPaths(try text(whole)))
        for file in try text(note).matches(of: /\]\((batches[^)]+)\)/).map({ String($0.1) }) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: note.folder.appendingPathComponent(file).path), file)
        }
        let media = try FileManager.default.contentsOfDirectory(atPath: note.folder.appendingPathComponent("batches/0002/media").path)
        XCTAssertEqual(Set(media), ["p32.jpg", "p36.jpg", "p40.jpg", "p44.jpg"], "photos the note has are not saved twice")
        XCTAssertEqual(try previewMessages(in: note.folder).count, 60)
        let plain = try text(note, "聊天记录.txt")
        for n in 0..<60 where n % 4 != 0 { XCTAssertEqual(plain.components(separatedBy: "message \(n)\n").count, 2, "message \(n) once") }

        // And again, from where that left off.
        note = try XCTUnwrap(WeChatNote.latest(chat: "Test", in: note.folder))
        XCTAssertEqual(note.messages, 60)
        XCTAssertEqual(try note.update(with: [export(40..<63)]), 3)
        XCTAssertEqual(withoutPaths(try text(note)), withoutPaths(try text(saved([export(0..<63)]))))
    }

    func testAnUpToDateNoteIsNotTouched() throws {
        let note = try saved([export(0..<30)]), before = try text(note)
        XCTAssertEqual(try note.update(with: [export(5..<30)]), 0)
        XCTAssertEqual(try text(note), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: note.folder.appendingPathComponent("batches").path), ["0001"])
    }

    func testMessagesTheNoteDoesNotReachAreRefusedAndNothingChanges() throws {
        let note = try saved([export(0..<30)]), before = try text(note)
        XCTAssertThrowsError(try note.update(with: [export(40..<60)])) { XCTAssertEqual($0 as? WeChatNote.Failure, .endNotFound) }
        XCTAssertEqual(try text(note), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: note.folder.path).filter { $0.hasPrefix(".dukou") }, [])
    }

    func testTheUsersOwnWordsInANoteStay() throws {
        let note = try saved([export(0..<30)])
        let edited = try text(note).replacingOccurrences(of: "message 2", with: "**message 2** (my remark)")
        try Data(edited.utf8).write(to: note.file)
        XCTAssertEqual(try note.update(with: [export(10..<33)]), 3)
        XCTAssertTrue(try text(note).contains("**message 2** (my remark)"))
        XCTAssertTrue(try text(note).contains("message 31"))
    }

    /// WeChat names a photo anew in each export, and nicknames change.
    func testTheEndIsFoundUnderOtherFileNames() throws {
        let note = try saved([export(0..<30)])
        let renamedSenders = (5..<32).map { entry($0, photo: "other").replacingOccurrences(of: "·甲", with: "·Alice") }.joined(separator: "\n")
        let files = [("Chat History.txt", Data(renamedSenders.utf8))]
            + (5..<32).filter { $0 % 4 == 0 }.map { ("media/other\($0).jpg", Data([UInt8($0)])) }
        XCTAssertEqual(try note.update(with: [try batch(files)]), 2)
    }

    func testAMessageTakenBackSinceDoesNotHideTheEnd() throws {
        let note = try saved([export(0..<40)])
        let records = try WeChatTranscriptRecord.parse(((0..<33).map { $0 } + (34..<45).map { $0 }).map { entry($0) }.joined(separator: "\n"))
        XCTAssertEqual(note.covered(in: records), 39, "40 less the one taken back")
        XCTAssertNil(note.covered(in: Array(records.suffix(12))), "too little of it to be sure")
    }

    /// A chat is not gone through to its start for an end that is not there.
    func testBatchesOlderThanTheEndSayItIsNotThere() throws {
        let note = try saved([export(10..<40)])
        func records(_ range: Range<Int>) throws -> [WeChatTranscriptRecord] { try WeChatTranscriptRecord.parse(range.map { entry($0) }.joined(separator: "\n")) }
        XCTAssertFalse(note.isPassed(by: []))
        XCTAssertFalse(note.isPassed(by: try records(45..<60)))
        XCTAssertFalse(note.isPassed(by: try records(10..<60)), "the oldest message it is known by may be there itself")
        XCTAssertTrue(note.isPassed(by: try records(5..<9) + records(45..<60)))
    }

    func testOnlyThisChatsNoteIsFound() throws {
        let note = try saved([export(0..<30)])
        XCTAssertNil(WeChatNote.latest(chat: "Tes", in: note.folder))
        let renamed = note.folder.deletingLastPathComponent().appendingPathComponent("my chats/renamed")
        try FileManager.default.createDirectory(at: renamed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: note.folder, to: renamed)
        try FileManager.default.moveItem(at: renamed.appendingPathComponent("聊天记录.md"), to: renamed.appendingPathComponent("Friends.md"))
        XCTAssertEqual(WeChatNote.latest(chat: "Test", in: renamed.deletingLastPathComponent())?.file.lastPathComponent, "Friends.md")
    }

    func testObsidianReformattedYAMLAndCRLFFrontMatterAreFoundAndUpdated() throws {
        let initial = try saved([export(0..<25)])
        let raw = try text(initial)
            .replacingOccurrences(of: "chat: \"Test\"", with: "tags:\n  - wechat\nchat: Test")
            .replacingOccurrences(of: "source: WeChat", with: "source: 'WeChat'")
            .replacingOccurrences(of: "\n", with: "\r\n")
        try Data(("\u{feff}" + raw).utf8).write(to: initial.file)

        let rediscovered = try XCTUnwrap(WeChatNote.latest(chat: "Test", in: initial.folder))
        XCTAssertEqual(rediscovered.messages, 25)
        XCTAssertEqual(try rediscovered.update(with: [export(5..<28)]), 3)
        let updated = try text(rediscovered)
        XCTAssertTrue(updated.contains("messages: 28"))
        XCTAssertTrue(updated.contains("tags:\n  - wechat"))
        XCTAssertTrue(updated.contains("message 27"))

        // Escaped quotes/backslashes round-trip through double- and single-quoted YAML too.
        XCTAssertEqual(WeChatNote.unquotedYAML(WeChatMarkdown.quoted("Product \"A\\B\"")), "Product \"A\\B\"")
        XCTAssertEqual(WeChatNote.unquotedYAML("'Ann''s Chat'"), "Ann's Chat")
    }

    func testBracketedEmojiAndListLinesAreNotCollapsedInMarks() throws {
        let base = (0..<19).map { entry($0) }.joined(separator: "\n")
        let export1 = try batch([("Chat History.txt", Data((base + "\n·甲\n2026-9-10 09:00\n[捂脸] 今天太忙了\n[1] 方案A\n").utf8))])
        let note = try saved([export1])

        // Recalled and replaced in the same minute with different text after `[捂脸]` / `[1]`.
        let replaced = try WeChatTranscriptRecord.parse(base + "\n·甲\n2026-9-10 09:00\n[捂脸] 刚刚发错了\n[1] 方案B\n")
        XCTAssertEqual(note.covered(in: replaced), 19, "Non-attachment bracket prefixes must keep their text distinct")

        // Real attachment markers still ignore regenerated filenames (both same sender and renamed sender).
        let photoNote = try saved([try batch([("Chat History.txt", Data((base + "\n·甲\n2026-9-10 09:00\n[Sight] Weixin video_1.mp4\n").utf8))])])
        let renamedSight = try WeChatTranscriptRecord.parse(base + "\n·甲\n2026-9-10 09:00\n[Sight] Weixin video_999.mp4\n")
        XCTAssertEqual(photoNote.covered(in: renamedSight), 20)
        let renamedNicknameSight = try WeChatTranscriptRecord.parse(
            (base + "\n·甲\n2026-9-10 09:00\n[Sight] Weixin video_999.mp4\n").replacingOccurrences(of: "·甲", with: "·Alice")
        )
        XCTAssertEqual(photoNote.covered(in: renamedNicknameSight), 20)
    }

    func testRecalledAndReplacedMessageInSameMinuteDoesNotSwallowNewMessage() throws {
        let prefix = (0..<20).map { entry($0) }.joined(separator: "\n")
        // Two trailing messages at 2026-9-10 10:05 that will both be recalled.
        let beforeRecall = prefix
            + "\n·甲\n2026-9-10 10:05\nok\n"
            + "\n·甲\n2026-9-10 10:05\nwrong draft\n"
        let note = try saved([try batch([("Chat History.txt", Data(beforeRecall.utf8))])])

        // Both trailing messages were recalled, and someone sent a brand-new "ok" in the same minute 10:05.
        let afterRecallAndReply = try WeChatTranscriptRecord.parse(
            prefix + "\n·乙\n2026-9-10 10:05\nok\n\n·乙\n2026-9-10 10:06\nfollow-up\n"
        )
        XCTAssertEqual(note.covered(in: afterRecallAndReply), 20, "The recalled pivot message must not swallow a new same-minute reply")
    }

    func testSupplementalAttachmentsStayInBoundaryBatch() throws {
        let note = try saved([export(0..<25)])
        let boundaryTranscript = (5..<28).map { entry($0) }.joined(separator: "\n")
        var files: [(String, Data)] = [
            ("Chat History.txt", Data(boundaryTranscript.utf8)),
            ("cards/contact.vcf", Data("BEGIN:VCARD".utf8)),
        ]
        for n in (5..<28) where n % 4 == 0 {
            files.append(("media/p\(n).jpg", Data([UInt8(n)])))
        }
        let boundaryBatch = try batch(files)
        XCTAssertEqual(try note.update(with: [boundaryBatch]), 3)
        // Old photos (8, 12, 16, 20, 24) are dropped, while new photo p24 is old (<25) so media/ is cleaned up,
        // and the supplemental contact.vcf card is preserved and listed in 其他附件.
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.folder.appendingPathComponent("batches/0002/cards/contact.vcf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.folder.appendingPathComponent("batches/0002/media").path))
        let rendered = try text(note)
        XCTAssertTrue(rendered.contains("## 第 2 批 · 其他附件"))
        XCTAssertTrue(rendered.contains("[contact.vcf](batches/0002/cards/contact.vcf)"))
    }

    func testSmallLatestBatchBorrowsMarksFromEarlierBatches() throws {
        // Initial export whose newest batch only has 3 parsed messages while batch 1 has 25.
        let note = try saved([export(0..<25), export(25..<28)])
        XCTAssertEqual(note.known.count, 20, "Borrows 17 preceding marks from batch 0001 to complete a 20-message anchor")
        XCTAssertEqual(try note.update(with: [export(8..<31)]), 3)
        XCTAssertTrue(try text(note).contains("message 30"))

        // Overlapping short-chat incremental batches must not duplicate marks when borrowing.
        let shortInitial = try saved([export(0..<8)])
        XCTAssertEqual(try shortInitial.update(with: [export(0..<11)]), 3)
        let shortReloaded = try XCTUnwrap(WeChatNote.latest(chat: "Test", in: shortInitial.folder))
        XCTAssertEqual(shortReloaded.known.count, 11)
        XCTAssertEqual(try shortReloaded.update(with: [export(0..<13)]), 2)
    }

    func testUserTrailingHeadingPreservesDateHeadingOnSameDayAppend() throws {
        // Messages 0..<24 end at n=23 -> day = 23/3 + 1 = 8 (2026-09-08, 2 items on day 8: n=21, 22, 23 is all 3).
        // Use 0..<23 so n=23 (also 2026-09-08) arrives on the exact same calendar day!
        let note = try saved([export(0..<23)])
        let withSummary = try text(note) + "\n## Summary\n\n- Keep my summary intact\n"
        try Data(withSummary.utf8).write(to: note.file)

        // n=23 is still on 2026-09-08 (23 / 3 + 1 == 8).
        XCTAssertEqual(try note.update(with: [export(3..<25)]), 2)
        let updated = try text(note)
        let summaryRange = try XCTUnwrap(updated.range(of: "## Summary\n\n- Keep my summary intact"))
        let afterSummary = String(updated[summaryRange.upperBound...])
        XCTAssertTrue(afterSummary.contains("## 2026-09-08"), "Same-day messages appended after a user heading must re-open their date heading")
        XCTAssertTrue(afterSummary.contains("message 23"))
    }

    func testRootEnglishAndTraditionalTranscriptsTakePriorityOverAttachedTextFiles() throws {
        let attachedFake = (0..<10).map { "·Other\n2026年9月1日 09:0\($0)\nattached \($0)\n" }.joined(separator: "\n")
        let rootEnglish = "·Ann\n2026-12-31 23:58\nHappy New Year\n\n·Bob\n2027-1-1 00:02\n2027!\n"
        let englishZip = zip([
            ("Images, videos, and files in chat history/聊天记录.txt", Data(attachedFake.utf8), 0o100600),
            ("Chat History.txt", Data(rootEnglish.utf8), 0o100600),
        ])
        let parsedEnglish = try XCTUnwrap(WeChatNativeArchive.transcript(englishZip))
        XCTAssertEqual(parsedEnglish.path, "Chat History.txt")
        XCTAssertEqual(parsedEnglish.records?.count, 2)

        let traditionalZip = zip([
            ("聊天記錄內的圖片、影片和檔案/notes.txt", Data(attachedFake.utf8), 0o100600),
            ("聊天記錄.txt", Data("·甲\n2027年1月2日 08:05\n早安\n".utf8), 0o100600),
        ])
        let parsedTraditional = try XCTUnwrap(WeChatNativeArchive.transcript(traditionalZip))
        XCTAssertEqual(parsedTraditional.path, "聊天記錄.txt")
        XCTAssertEqual(parsedTraditional.records?.count, 1)
    }

    func testSelfSenderIsBackfilledWhenUserFirstSpeaksInIncrementalUpdate() throws {
        let initialText = (0..<20).map { "·Ann\n2026-9-1 09:\(String(format: "%02d", $0))\nhello \($0)\n" }.joined(separator: "\n")
        let note = try saved([try batch([("Chat History.txt", Data(initialText.utf8))])])
        XCTAssertTrue(note.needsSelfSender)

        let nextText = initialText + "\n·Me\n2026-9-1 09:25\nmy first reply\n"
        XCTAssertEqual(try note.update(with: [try batch([("Chat History.txt", Data(nextText.utf8))])], selfSender: "Me"), 1)
        XCTAssertFalse(note.needsSelfSender)
        let payload = try previewDocument(in: note.folder)
        XCTAssertEqual(payload["defaultSelfSender"] as? String, "Me")
    }

    func testSmallOverlappingBatchesSurviveNicknameChangeOnSubsequentUpdates() throws {
        // Case A: Short < 20-message chat (`0..<10` with `·甲`), then Update 1 (`0..<14` with `·Alice`) creates `batches/0002`.
        let initial = try saved([export(0..<10)])
        let update1Text = (0..<14).map { entry($0, photo: "u1").replacingOccurrences(of: "·甲", with: "·Alice") }.joined(separator: "\n")
        let update1Files = [("Chat History.txt", Data(update1Text.utf8))]
            + (0..<14).filter { $0 % 4 == 0 }.map { ("media/u1\($0).jpg", Data([UInt8($0)])) }
        XCTAssertEqual(try initial.update(with: [try batch(update1Files)]), 4)

        // Reload note: `collectKnownMarks` must deduplicate `0001` (`·甲`) and `0002` (`·Alice`) into 14 marks (not 20 duplicated marks).
        let reloaded = try XCTUnwrap(WeChatNote.latest(chat: "Test", in: initial.folder))
        XCTAssertEqual(reloaded.known.count, 14)

        // Update 2 (`0..<17` with `·Alice`) must add only the 3 genuinely new messages (`14..<17`), zero duplicates.
        let update2Text = (0..<17).map { entry($0, photo: "u2").replacingOccurrences(of: "·甲", with: "·Alice") }.joined(separator: "\n")
        let update2Files = [("Chat History.txt", Data(update2Text.utf8))]
            + (0..<17).filter { $0 % 4 == 0 }.map { ("media/u2\($0).jpg", Data([UInt8($0)])) }
        XCTAssertEqual(try reloaded.update(with: [try batch(update2Files)]), 3)
        let finalNote = try XCTUnwrap(WeChatNote.latest(chat: "Test", in: initial.folder))
        XCTAssertEqual(finalNote.messages, 17)
        let plain = try text(finalNote, "聊天记录.txt")
        for n in [11, 13, 14, 15] {
            XCTAssertEqual(plain.components(separatedBy: "message \(n)\n").count, 2, "message \(n) appears once")
        }

        // Case B: Partial overlap across `0001` (`0..<12` with `·甲`) and `0002` (`4..<16` with `·Alice`) borrows only `0..<4`.
        let partial2Text = (4..<16).map { entry($0, photo: "p2").replacingOccurrences(of: "·甲", with: "·Alice") }.joined(separator: "\n")
        let partial2Files = [("Chat History.txt", Data(partial2Text.utf8))]
            + (4..<16).filter { $0 % 4 == 0 }.map { ("media/p2\($0).jpg", Data([UInt8($0)])) }
        let partialNote = try saved([export(0..<12), try batch(partial2Files)])
        XCTAssertEqual(partialNote.known.count, 16)
    }

    func testSmallOverlappingBatchesSurviveRecallOnSubsequentUpdates() throws {
        // Initial < 20-message note (`0..<15`).
        let initial = try saved([export(0..<15)])
        // Message 13 is recalled before Update 1 (`[0..12, 14, 15, 16]` = 16 messages < 20).
        let indices1 = Array(0..<13) + [14, 15, 16]
        let update1Files = [("Chat History.txt", Data(indices1.map { entry($0, photo: "r1") }.joined(separator: "\n").utf8))]
            + indices1.filter { $0 % 4 == 0 }.map { ("media/r1\($0).jpg", Data([UInt8($0)])) }
        XCTAssertEqual(try initial.update(with: [try batch(update1Files)]), 2)

        // Reload note: `collectKnownMarks` must NOT resurrect recalled message 13 from `0001`.
        let reloaded = try XCTUnwrap(WeChatNote.latest(chat: "Test", in: initial.folder))
        XCTAssertEqual(reloaded.known.count, 16)

        // Update 2 (`[0..12, 14..18]`) must succeed cleanly and add 2 messages (`17, 18`).
        let indices2 = Array(0..<13) + Array(14..<19)
        let update2Files = [("Chat History.txt", Data(indices2.map { entry($0, photo: "r2") }.joined(separator: "\n").utf8))]
            + indices2.filter { $0 % 4 == 0 }.map { ("media/r2\($0).jpg", Data([UInt8($0)])) }
        XCTAssertEqual(try reloaded.update(with: [try batch(update2Files)]), 2)
    }

    func testTailSpeakerNicknameChangeAfterTwentyUnchangedMessagesIsNotDuplicated() throws {
        // 22 messages by `·乙` followed by 3 trailing messages by `·甲`.
        let unchangedHead = (0..<22).map { n in
            "·乙\n2026-9-\(n / 3 + 1) 0\(n % 3 + 1):00\nhead \(n)\n"
        }.joined(separator: "\n")
        let tailOriginal = (22..<25).map { n in
            "·甲\n2026-9-\(n / 3 + 1) 0\(n % 3 + 1):00\ntail \(n)\n"
        }.joined(separator: "\n")
        let note = try saved([try batch([("Chat History.txt", Data((unchangedHead + "\n" + tailOriginal).utf8))])])

        // `甲` renames to `Alice`, and 2 new messages (`25, 26`) arrive.
        let tailRenamed = (22..<25).map { n in
            "·Alice\n2026-9-\(n / 3 + 1) 0\(n % 3 + 1):00\ntail \(n)\n"
        }.joined(separator: "\n")
        let fresh = (25..<27).map { n in
            "·Alice\n2026-9-\(n / 3 + 1) 0\(n % 3 + 1):00\nfresh \(n)\n"
        }.joined(separator: "\n")
        let nextBatch = try batch([("Chat History.txt", Data((unchangedHead + "\n" + tailRenamed + "\n" + fresh).utf8))])
        XCTAssertEqual(try note.update(with: [nextBatch]), 2, "Renamed tail speaker's 3 old messages must not be duplicated")
    }

    private func batch(_ files: [(String, Data)]) throws -> ReadyBatch {
        try batch(data: zip(files.map { ($0.0, $0.1, 0o100600) }))
    }
    private func batch(data: Data) throws -> ReadyBatch {
        let stage = try BatchStaging.create(in: temporary.inbox)
        let id = UUID(), name = "聊天记录.zip"
        try data.write(to: stage.destination(for: id, displayName: name))
        let item = ManifestItem(id: id, displayName: name, relativePath: stage.relativePath(for: id, displayName: name),
                                contentType: "public.zip-archive", byteCount: Int64(data.count), itemIndex: 0, attachmentIndex: 0, loadStrategy: .fileURL)
        let ready = try stage.commit(manifest: BatchManifest(batchID: stage.batchID, createdAt: Date(), items: [item]), diagnostics: nil, intent: nil, in: temporary.inbox)
        return try XCTUnwrap(InboxReader(inbox: temporary.inbox).batch(at: ready))
    }
    private func unzip(_ file: URL) throws -> URL {
        let destination = temporary.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-xf", file.path, "-C", destination.path]
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return destination
    }
    private func previewMessages(in extracted: URL) throws -> [[String: Any]] {
        let payload = try previewDocument(in: extracted)
        return try XCTUnwrap(payload["messages"] as? [[String: Any]])
    }
    private func previewDocument(in extracted: URL) throws -> [String: Any] {
        let html = try String(contentsOf: extracted.appendingPathComponent("index.html"), encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: #"<script\b[^>]*\bid=["']chat-data["'][^>]*>([\s\S]*?)</script>"#)
        let match = try XCTUnwrap(pattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)))
        let range = try XCTUnwrap(Range(match.range(at: 1), in: html))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(html[range].utf8)) as? [String: Any])
    }
    /// Minimal stored ZIP fixtures, built independently of the production tar
    /// writer; the modes exercise the extraction boundary as well as CRC data.
    private func zip(_ entries: [(String, Data, UInt32)]) -> Data {
        var data = Data(), central = Data()
        func put(_ value: UInt32, _ bytes: Int, into output: inout Data) {
            for index in 0..<bytes { output.append(UInt8(truncatingIfNeeded: value >> (index * 8))) }
        }
        for (name, content, mode) in entries {
            let path = Data(name.utf8), offset = data.count
            let crc = content.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
            put(0x04034b50, 4, into: &data)
            for value: UInt32 in [20, 0x800, 0, 0, 0] { put(value, 2, into: &data) }
            for value in [crc, UInt32(content.count), UInt32(content.count)] { put(value, 4, into: &data) }
            put(UInt32(path.count), 2, into: &data); put(0, 2, into: &data)
            data.append(path); data.append(content)
            put(0x02014b50, 4, into: &central)
            for value: UInt32 in [0x0314, 20, 0x800, 0, 0, 0] { put(value, 2, into: &central) }
            for value in [crc, UInt32(content.count), UInt32(content.count)] { put(value, 4, into: &central) }
            for value in [UInt32(path.count), 0, 0, 0, 0] { put(value, 2, into: &central) }
            put(mode << 16, 4, into: &central); put(UInt32(offset), 4, into: &central); central.append(path)
        }
        let start = data.count
        data.append(central)
        put(0x06054b50, 4, into: &data)
        for value in [UInt32(0), 0, UInt32(entries.count), UInt32(entries.count)] { put(value, 2, into: &data) }
        put(UInt32(central.count), 4, into: &data); put(UInt32(start), 4, into: &data); put(0, 2, into: &data)
        return data
    }
}
