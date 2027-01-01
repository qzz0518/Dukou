import Foundation

/// A Markdown export saved earlier, and adding to it what was said since.
///
/// Nothing is kept about it anywhere else. The folder holds WeChat's own
/// transcript of every batch, so its newest one says where the note ends, and
/// goes on saying so when the folder is renamed, moved or copied to another
/// Mac. What the note itself says is never read back: it is the user's to
/// edit, and only its end is written to.
public struct WeChatNote: Sendable, Equatable {
    public enum Failure: Error, LocalizedError {
        case notFound, endNotFound
        public var errorDescription: String? {
            switch self {
            case .notFound: L10n.text("在所选文件夹里没有找到这个群聊的 Markdown 笔记。")
            case .endNotFound: L10n.text("没有找到上次导出结束的位置，笔记没有改动。")
            }
        }
    }

    public let folder: URL
    public let file: URL
    /// The time of its newest message, as the note has it.
    public let end: String
    public let messages: Int
    /// Its newest messages, oldest first.
    let known: [Mark]
    private let lastNumber: Int

    /// What tells one message from another across two exports. The sender is
    /// left out, a nickname can change; so is what follows a label, since
    /// WeChat names the same photo anew each time.
    struct Mark: Equatable, Sendable {
        let date: Date
        let text: String
        init(_ record: WeChatTranscriptRecord) {
            date = record.date
            text = record.text.components(separatedBy: "\n").map { line in
                guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return line }
                return String(line[...close])
            }.joined(separator: "\n")
        }
    }

    // MARK: Finding it

    /// The note of `chat` that reaches furthest, in `folder` or one level
    /// below: the folder a note was saved to, or the note's own.
    public static func latest(chat: String, in folder: URL) -> WeChatNote? {
        let inside = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        return ([folder] + inside.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true })
            .compactMap { read($0, chat: chat) }
            .max { ($0.end, $0.messages) < ($1.end, $1.messages) }
    }

    private static func read(_ folder: URL, chat: String) -> WeChatNote? {
        let batches = folder.appendingPathComponent("batches", isDirectory: true)
        guard let numbers = try? FileManager.default.contentsOfDirectory(atPath: batches.path).compactMap({ name in Int(name).map { ($0, name) } }),
              let newest = numbers.max(by: { $0.0 < $1.0 }),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return nil }
        for file in files where file.pathExtension.lowercased() == "md" {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let fields = header(of: text)
            guard fields["source"] == "WeChat", fields["chat"] == WeChatMarkdown.quoted(chat), let end = fields["end"] else { continue }
            let known = records(in: batches.appendingPathComponent(newest.1, isDirectory: true)).map(Mark.init)
            guard !known.isEmpty else { return nil }
            return WeChatNote(folder: folder, file: file, end: end, messages: fields["messages"].flatMap { Int($0) } ?? 0,
                              known: known, lastNumber: newest.0)
        }
        return nil
    }

    private static func header(of note: String) -> [String: String] {
        var lines = note.prefix(4096).components(separatedBy: "\n")[...]
        guard lines.popFirst() == "---" else { return [:] }
        var fields: [String: String] = [:]
        for line in lines.prefix(while: { $0 != "---" }) {
            guard let colon = line.range(of: ": ") else { continue }
            fields[String(line[..<colon.lowerBound])] = String(line[colon.upperBound...])
        }
        return fields
    }

    private static func records(in batch: URL) -> [WeChatTranscriptRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: batch, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "txt" }
            .compactMap { (try? String(contentsOf: $0, encoding: .utf8)).flatMap { try? WeChatTranscriptRecord.parse($0) } }
            .max { $0.count < $1.count } ?? []
    }

    // MARK: Where it ends

    /// How many of `records` the note already has, or nil when its end is not
    /// among them. Twenty messages in a row have to agree, or all there are.
    ///
    /// A message taken back since breaks that row. Then an earlier stretch is
    /// looked for, and the messages after it that the note has are passed by.
    public func covered(in records: [WeChatTranscriptRecord]) -> Int? {
        let marks = records.map(Mark.init)
        for dropped in 0..<known.count {
            let kept = known.dropLast(dropped)
            let row = Array(kept.suffix(20))
            guard row.count >= min(5, known.count) else { return nil }
            guard marks.count >= row.count,
                  let start = (0...(marks.count - row.count)).last(where: { marks[$0..<($0 + row.count)].elementsEqual(row) }) else { continue }
            var index = start + row.count
            var rest = known.suffix(dropped)
            while index < marks.count, let found = rest.firstIndex(of: marks[index]) {
                rest = rest[(found + 1)...]
                index += 1
            }
            return index
        }
        return nil
    }

    /// Whether `records` reach back past every message the end is known by.
    /// If it was not found among them, it will not be in anything older.
    public func isPassed(by records: [WeChatTranscriptRecord]) -> Bool {
        guard let oldest = records.map(\.date).min(), let first = known.map(\.date).min() else { return false }
        return oldest < first
    }

    /// The dated messages of native exports, given oldest first.
    public static func records(of batches: [ReadyBatch]) -> [WeChatTranscriptRecord] {
        batches.flatMap { batch -> [WeChatTranscriptRecord] in
            guard let (_, data) = try? WeChatExportArchive.source(batch) else { return [] }
            return (try? WeChatNativeArchive.transcript(data))?.records ?? []
        }
    }

    // MARK: Adding to it

    /// Adds what `batches` have beyond the note's end, and says how many
    /// messages that was. Oldest first, like everywhere here.
    ///
    /// The files the new messages name come along as further batches, and the
    /// text and the HTML preview beside the note are kept up with it when they
    /// are there. Either all of it happens or none.
    public func update(with batches: [ReadyBatch], saveImages: Bool = true, saveVideos: Bool = true, exportedAt: Date = Date(),
                       timeZone: TimeZone = .current, checkCancellation: () throws -> Void = {}) throws -> Int {
        let manager = FileManager.default
        var natives: [(data: Data, transcript: WeChatNativeArchive.Transcript, records: [WeChatTranscriptRecord])] = []
        for batch in batches {
            try checkCancellation()
            let (_, data) = try WeChatExportArchive.source(batch)
            guard let native = try WeChatNativeArchive.transcript(data, checkCancellation: checkCancellation), let records = native.records else {
                throw Failure.endNotFound
            }
            natives.append((data, native, records))
        }
        guard var old = covered(in: natives.flatMap(\.records)) else { throw Failure.endNotFound }
        let added = natives.reduce(0) { $0 + $1.records.count } - old
        guard added > 0 else { return 0 }

        let work = folder.appendingPathComponent(".dukou-update-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: work) }
        var fresh: [WeChatHTMLPreview.Batch] = [], names: [String] = [], plain = ""
        for native in natives {
            try checkCancellation()
            guard old < native.records.count else { old -= native.records.count; continue }
            let number = lastNumber + names.count + 1
            let name = String(repeating: "0", count: max(0, 4 - String(number).count)) + String(number)
            let target = work.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var paths = try WeChatNativeArchive.extract(native.data, to: target, checkCancellation: checkCancellation)
            if !saveImages || !saveVideos {
                paths = try WeChatExportArchive.removeMedia(images: !saveImages, videos: !saveVideos, from: paths, named: native.transcript,
                                                            in: target, checkCancellation: checkCancellation)
            }
            let all = native.transcript.records ?? []
            let records = Array(all.dropFirst(old))
            var body = WeChatTranscriptRecord.normalized(native.transcript.body)
            if old > 0 {
                body = (body as NSString).substring(from: try WeChatTranscriptRecord.heads(in: body)[old].range.location)
                // Files of messages the note already has are there already.
                // WeChat's own transcript stays whole: it is what the next
                // update finds the end by.
                let needed = Self.files(namedBy: records, among: paths)
                for path in paths where path != native.transcript.path && !needed.contains(path) {
                    try manager.removeItem(at: target.appendingPathComponent(path))
                }
                paths.removeAll { $0 != native.transcript.path && !needed.contains($0) }
            }
            old = 0
            let prefix = "batches/" + name
            plain += "【第 \(number) 批】\n本批文字中的文件路径相对于：\(prefix)/\n原始记录：\(prefix)/\(native.transcript.path)\n\n"
                + body + "\n\n本批文件：\n" + paths.map { "\(prefix)/\($0)\n" }.joined() + "\n"
            fresh.append(.init(transcript: .init(path: native.transcript.path, body: body, records: records), prefix: prefix, paths: paths))
            names.append(name)
        }

        // Read now, not when the run began: exporting takes minutes, and the
        // note may be open in an editor.
        let textFile = folder.appendingPathComponent("聊天记录.txt"), pageFile = folder.appendingPathComponent("index.html")
        let before = try Data(contentsOf: file)
        let textBefore = try? Data(contentsOf: textFile), pageBefore = try? Data(contentsOf: pageFile)
        let note = try appended(to: String(decoding: before, as: UTF8.self), fresh, exportedAt: exportedAt, timeZone: timeZone, checkCancellation: checkCancellation)
        var page: String?
        if let pageBefore, let held = WeChatHTMLPreview.document(in: String(decoding: pageBefore, as: UTF8.self)) {
            let more = try WeChatHTMLPreview.document(chat: held.chat, batches: fresh, numbered: lastNumber + 1, timeZone: timeZone, checkCancellation: checkCancellation)
            page = try WeChatHTMLPreview.page(.init(chat: held.chat, messages: held.messages + more.messages, supplements: held.supplements + more.supplements,
                                                    unparsedBatches: held.unparsedBatches + more.unparsedBatches,
                                                    defaultSelfSender: held.defaultSelfSender), checkCancellation: checkCancellation)
        }
        try checkCancellation()

        let home = folder.appendingPathComponent("batches", isDirectory: true)
        var moved: [URL] = []
        do {
            for name in names {
                let place = home.appendingPathComponent(name, isDirectory: true)
                try manager.moveItem(at: work.appendingPathComponent(name, isDirectory: true), to: place)
                moved.append(place)
            }
            if let textBefore { try (textBefore + Data(plain.utf8)).write(to: textFile, options: .atomic) }
            if let page { try Data(page.utf8).write(to: pageFile, options: .atomic) }
            // Last: the note is what says the update happened.
            try Data(note.utf8).write(to: file, options: .atomic)
        } catch {
            for place in moved { try? manager.removeItem(at: place) }
            if let textBefore { try? textBefore.write(to: textFile, options: .atomic) }
            if let pageBefore { try? pageBefore.write(to: pageFile, options: .atomic) }
            throw error
        }
        return added
    }

    private func appended(to note: String, _ batches: [WeChatHTMLPreview.Batch], exportedAt: Date, timeZone: TimeZone,
                          checkCancellation: () throws -> Void) throws -> String {
        let content = try WeChatMarkdown.collect(batches, numbered: lastNumber + 1, checkCancellation: checkCancellation)
        // Files no message named are listed after the last one.
        let appendix = note.range(of: #"(?m)^## 第 \d+ 批 · "#, options: .regularExpression)?.lowerBound ?? note.endIndex
        var timeline = String(note[..<appendix]), rest = String(note[appendix...])
        while timeline.last?.isNewline == true { timeline.removeLast() }
        while rest.last?.isNewline == true { rest.removeLast() }
        let days = try NSRegularExpression(pattern: #"(?m)^## (\d{4}-\d{2}-\d{2})[ \t]*$"#)
        let lastDay = days.matches(in: timeline, range: NSRange(timeline.startIndex..., in: timeline)).last
            .map { (timeline as NSString).substring(with: $0.range(at: 1)) } ?? ""
        let lines = try WeChatMarkdown.write(content.timeline, after: lastDay, timeZone: timeZone, checkCancellation: checkCancellation)
        var result = timeline + "\n" + lines.joined(separator: "\n") + "\n"
        for section in (rest.isEmpty ? [] : [rest]) + content.appendix { result += "\n" + section + "\n" }

        let stamp = WeChatMarkdown.formatter("yyyy-MM-dd HH:mm", timeZone)
        var parts = result.components(separatedBy: "\n")
        if parts.first == "---", let close = parts.dropFirst().firstIndex(of: "---") {
            for index in 1..<close {
                if parts[index].hasPrefix("end: "), let last = content.timeline.last { parts[index] = "end: " + stamp.string(from: last.date) }
                if parts[index].hasPrefix("messages: ") { parts[index] = "messages: \(messages + content.timeline.count)" }
                if parts[index].hasPrefix("exported: ") { parts[index] = "exported: " + stamp.string(from: exportedAt) }
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func files(namedBy records: [WeChatTranscriptRecord], among paths: [String]) -> Set<String> {
        let available = Set(paths), byName = Dictionary(grouping: paths, by: { ($0 as NSString).lastPathComponent })
        return Set(records.flatMap { $0.text.components(separatedBy: "\n") }
            .compactMap { WeChatAttachmentKind.attachment(in: $0, paths: available, byName: byName)?.path })
    }
}
