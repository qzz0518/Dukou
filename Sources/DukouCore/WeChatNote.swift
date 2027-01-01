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

    private static let anchorLength = 20
    private static let minimumAnchorLength = 5
    /// Maximum consecutive recalled items skipped after an anchor match.
    private static let maximumRecalledSkip = 4
    private static let headerProbeBytes = 8192

    private static let appendixRegex = try! NSRegularExpression(pattern: #"(?m)^## 第 \d+ 批 · "#)
    private static let dayHeadingRegex = try! NSRegularExpression(pattern: #"(?m)^## (\d{4}-\d{2}-\d{2})[ \t]*$"#)
    private static let anyHeadingRegex = try! NSRegularExpression(pattern: #"(?m)^#{1,6}[ \t]+\S"#)

    public let folder: URL
    public let file: URL
    /// The time of its newest message, as the note has it.
    public let end: String
    public let messages: Int
    /// Its newest messages, oldest first.
    let known: [Mark]
    private let lastNumber: Int

    /// True when an accompanying `index.html` exists without a `defaultSelfSender`
    /// yet (e.g. the user had not spoken in the initial export).
    public var needsSelfSender: Bool {
        let pageFile = folder.appendingPathComponent("index.html")
        guard let data = try? Data(contentsOf: pageFile),
              let doc = WeChatHTMLPreview.document(in: String(decoding: data, as: UTF8.self)) else { return false }
        return doc.defaultSelfSender == nil
    }

    /// What tells one message from another across two exports. The sender is
    /// left out, a nickname can change; so is the filename after a known WeChat
    /// attachment marker, since WeChat names the same photo anew each time.
    /// Non-attachment bracketed lines (`[捂脸] …`, `[1] …`) stay verbatim.
    struct Mark: Equatable, Sendable {
        let sender: String
        let date: Date
        let text: String
        init(_ record: WeChatTranscriptRecord, includeSender: Bool = true) {
            sender = includeSender ? record.sender : ""
            date = record.date
            text = record.text.components(separatedBy: "\n").map { line in
                WeChatAttachmentKind.normalizedMarkerPrefix(in: line) ?? line
            }.joined(separator: "\n")
        }
        var withoutSender: Self {
            Self(sender: "", date: date, text: text)
        }
        private init(sender: String, date: Date, text: String) {
            self.sender = sender; self.date = date; self.text = text
        }
    }

    // MARK: Finding it

    /// The note of `chat` that reaches furthest, in `folder` or one level
    /// below: the folder a note was saved to, or the note's own.
    public static func latest(chat: String, in folder: URL) -> WeChatNote? {
        let inside = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        return ([folder] + inside.filter { (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true })
            .compactMap { read($0, chat: chat) }
            .max { ($0.end, $0.messages) < ($1.end, $1.messages) }
    }

    private static func read(_ folder: URL, chat: String) -> WeChatNote? {
        let batches = folder.appendingPathComponent("batches", isDirectory: true)
        guard let numbers = (try? FileManager.default.contentsOfDirectory(atPath: batches.path))?.compactMap({ name in Int(name).map { ($0, name) } }),
              !numbers.isEmpty,
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return nil }
        let sortedBatches = numbers.sorted { $0.0 < $1.0 }
        guard let newest = sortedBatches.last else { return nil }
        for file in files where file.pathExtension.lowercased() == "md" {
            guard let prefix = readHeaderPrefix(of: file, maxBytes: headerProbeBytes) else { continue }
            let fields = header(of: prefix)
            guard fields["source"].map(unquotedYAML) == "WeChat",
                  fields["chat"].map(unquotedYAML) == chat,
                  let rawEnd = fields["end"] else { continue }
            let end = unquotedYAML(rawEnd)
            guard !end.isEmpty else { continue }
            let known = collectKnownMarks(in: batches, ordered: sortedBatches)
            guard !known.isEmpty else { return nil }
            let count = fields["messages"].map(unquotedYAML).flatMap(Int.init) ?? 0
            return WeChatNote(folder: folder, file: file, end: end, messages: count,
                              known: known, lastNumber: newest.0)
        }
        return nil
    }

    /// Loads `known` from the newest batch, borrowing non-overlapping preceding
    /// marks from older batches when the newest batch alone holds fewer than
    /// `anchorLength` parsed messages.
    private static func collectKnownMarks(in batches: URL, ordered: [(Int, String)]) -> [Mark] {
        guard let newest = ordered.last else { return [] }
        var known = records(in: batches.appendingPathComponent(newest.1, isDirectory: true)).map { Mark($0) }
        guard !known.isEmpty else { return [] }
        if known.count < anchorLength, ordered.count > 1 {
            for (_, name) in ordered.dropLast().reversed() where known.count < anchorLength {
                let older = records(in: batches.appendingPathComponent(name, isDirectory: true)).map { Mark($0) }
                guard !older.isEmpty else { continue }
                let nonOverlapping = prefixBeforeOverlap(older: older, newer: known)
                guard !nonOverlapping.isEmpty else { continue }
                let needed = anchorLength - known.count
                known = Array(nonOverlapping.suffix(needed)) + known
            }
        }
        return known
    }

    /// Returns the prefix of `older` that precedes any overlap with `newer`,
    /// comparing without `sender` so nickname changes between exports never
    /// duplicate marks, and matching `newer`'s head anywhere in `older` so a
    /// recalled message near the tail of `older` never resurrects deleted marks.
    private static func prefixBeforeOverlap(older: [Mark], newer: [Mark]) -> [Mark] {
        guard !older.isEmpty, !newer.isEmpty else { return older }
        let olderPlain = older.map(\.withoutSender)
        let newerPlain = newer.map(\.withoutSender)
        let newestHeadDate = newer[0].date

        func bounded(_ slice: ArraySlice<Mark>) -> [Mark] {
            Array(slice.filter { $0.date <= newestHeadDate })
        }

        // 1. Contiguous head prefix of `newer` found anywhere inside `older`
        //    (handles full containment, partial overlap, and tail recalls in `older`).
        let maxPrefix = min(olderPlain.count, newerPlain.count)
        let minPrefix = min(minimumAnchorLength, newerPlain.count)
        if maxPrefix >= minPrefix {
            for k in stride(from: maxPrefix, through: minPrefix, by: -1) {
                let needle = newerPlain.prefix(k)
                if let matchAt = (0...(olderPlain.count - k)).last(where: { olderPlain[$0..<($0 + k)].elementsEqual(needle) }) {
                    return bounded(older[..<matchAt])
                }
            }
        }

        // 2. Short suffix-to-prefix overlap (< minimumAnchorLength).
        for length in stride(from: maxPrefix, through: 1, by: -1) {
            if olderPlain.suffix(length).elementsEqual(newerPlain.prefix(length)) {
                return bounded(older[..<(older.count - length)])
            }
        }

        // 3. Both batches start at the very same opening message of the chat
        //    (e.g. an early message right after index 0 was recalled).
        if olderPlain.first == newerPlain.first {
            return []
        }

        return bounded(older[...])
    }

    private static func readHeaderPrefix(of url: URL, maxBytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes), !data.isEmpty else { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        // Trim up to 3 trailing bytes in case maxBytes split a multi-byte UTF-8 scalar.
        for trim in 1...min(3, data.count - 1) where data.count > 1 {
            if let text = String(data: data.dropLast(trim), encoding: .utf8) { return text }
        }
        return nil
    }

    static func normalizedMarkdown(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if result.hasPrefix("\u{feff}") { result.removeFirst() }
        return result
    }

    static func header(of note: String) -> [String: String] {
        let clean = normalizedMarkdown(String(note.prefix(headerProbeBytes)))
        var lines = clean.components(separatedBy: "\n")[...]
        guard lines.popFirst()?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var fields: [String: String] = [:]
        for line in lines.prefix(while: { $0.trimmingCharacters(in: .whitespaces) != "---" }) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let afterColon = line[line.index(after: colon)...]
            guard afterColon.isEmpty || afterColon.first == " " || afterColon.first == "\t" else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            fields[key] = afterColon.trimmingCharacters(in: .whitespaces)
        }
        return fields
    }

    /// Parses a single-line YAML scalar in double-quoted (`"..."`), single-quoted
    /// (`'...'`), or plain unquoted form (as rewritten by Obsidian Properties).
    static func unquotedYAML(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"" {
            var out = ""
            var index = trimmed.index(after: trimmed.startIndex)
            let end = trimmed.index(before: trimmed.endIndex)
            while index < end {
                let ch = trimmed[index]
                if ch == "\\", trimmed.index(after: index) < end {
                    index = trimmed.index(after: index)
                    switch trimmed[index] {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case let other: out.append(other)
                    }
                } else {
                    out.append(ch)
                }
                index = trimmed.index(after: index)
            }
            return out
        }
        if trimmed.count >= 2, trimmed.first == "'", trimmed.last == "'" {
            let inner = trimmed[trimmed.index(after: trimmed.startIndex)..<trimmed.index(before: trimmed.endIndex)]
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        return trimmed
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
    /// looked for; the recalled message that broke the row is skipped, and any
    /// surviving messages after it that the note already holds are passed by.
    public func covered(in records: [WeChatTranscriptRecord]) -> Int? {
        let exact = Self.covered(known: known, in: records.map { Mark($0, includeSender: true) })
        if let exact, exact.dropped == 0 {
            return exact.covered
        }
        // Fallback when a participant changed their display name between exports
        // (including when only the trailing speaker(s) after >= 20 unchanged
        // messages changed to a new display name not already among `known` senders).
        let agnostic = Self.covered(known: known.map(\.withoutSender), in: records.map { Mark($0, includeSender: false) })
        if let exact {
            if let agnostic, agnostic.dropped < exact.dropped, agnostic.covered > exact.covered {
                let knownSenders = Set(known.map(\.sender))
                let extraSenders = records[exact.covered..<agnostic.covered].map(\.sender)
                if extraSenders.allSatisfy({ !knownSenders.contains($0) }) {
                    return agnostic.covered
                }
            }
            return exact.covered
        }
        return agnostic?.covered
    }

    private static func covered(known: [Mark], in marks: [Mark]) -> (covered: Int, dropped: Int)? {
        for dropped in 0..<known.count {
            let kept = known.dropLast(dropped)
            let row = Array(kept.suffix(anchorLength))
            guard row.count >= min(minimumAnchorLength, known.count) else { return nil }
            guard marks.count >= row.count,
                  let start = (0...(marks.count - row.count)).last(where: { marks[$0..<($0 + row.count)].elementsEqual(row) }) else { continue }
            var index = start + row.count
            // When `dropped > 0`, the first dropped item (`known[known.count - dropped]`)
            // is the missing/recalled message that broke the longer suffix, so it
            // must not be matched against a brand-new message arriving at `index`.
            var rest = known.suffix(dropped).dropFirst()
            while index < marks.count, !rest.isEmpty {
                if rest.first == marks[index] {
                    rest = rest.dropFirst()
                    index += 1
                    continue
                }
                // Skipping additional recalled messages in `rest` requires at
                // least two consecutive surviving messages to match so a single
                // short phrase cannot swallow a brand-new post-recall message.
                let lookahead = rest.prefix(maximumRecalledSkip + 1)
                guard index + 1 < marks.count,
                      let found = lookahead.firstIndex(of: marks[index]),
                      rest.index(after: found) < rest.endIndex,
                      rest[rest.index(after: found)] == marks[index + 1] else { break }
                rest = rest[rest.index(found, offsetBy: 2)...]
                index += 2
            }
            return (index, dropped)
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
    public func update(with batches: [ReadyBatch], saveImages: Bool = true, saveVideos: Bool = true,
                       selfSender: String? = nil, exportedAt: Date = Date(),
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
                // Only remove attachments referenced exclusively by the covered
                // prefix; supplemental files no message named stay for 其他附件,
                // and WeChat's own transcript stays whole for the next update.
                let droppedFiles = Self.files(namedBy: Array(all.prefix(old)), among: paths)
                let needed = Self.files(namedBy: records, among: paths)
                let obsolete = droppedFiles.subtracting(needed)
                for path in paths where path != native.transcript.path && obsolete.contains(path) {
                    try Self.removeExtractedFile(at: path, in: target, manager: manager)
                }
                paths.removeAll { $0 != native.transcript.path && obsolete.contains($0) }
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
            let more = try WeChatHTMLPreview.document(chat: held.chat, batches: fresh, numbered: lastNumber + 1,
                                                      selfSender: held.defaultSelfSender ?? selfSender, timeZone: timeZone,
                                                      checkCancellation: checkCancellation)
            page = try WeChatHTMLPreview.page(.init(chat: held.chat, messages: held.messages + more.messages,
                                                    supplements: held.supplements + more.supplements,
                                                    unparsedBatches: held.unparsedBatches + more.unparsedBatches,
                                                    defaultSelfSender: held.defaultSelfSender ?? more.defaultSelfSender),
                                              checkCancellation: checkCancellation)
        }
        try checkCancellation()

        // Stage all updated file payloads on disk inside `work` before mutating
        // `batches/` or live files so out-of-space errors fail before commit.
        let noteData = Data(note.utf8)
        let stagedNote = work.appendingPathComponent(".staged-note.md")
        try noteData.write(to: stagedNote, options: .atomic)
        let stagedText: URL?
        if let textBefore {
            let url = work.appendingPathComponent(".staged-text.txt")
            try (textBefore + Data(plain.utf8)).write(to: url, options: .atomic)
            stagedText = url
        } else { stagedText = nil }
        let stagedPage: URL?
        if let page {
            let url = work.appendingPathComponent(".staged-index.html")
            try Data(page.utf8).write(to: url, options: .atomic)
            stagedPage = url
        } else { stagedPage = nil }
        try checkCancellation()

        let home = folder.appendingPathComponent("batches", isDirectory: true)
        var moved: [URL] = []
        do {
            for name in names {
                let place = home.appendingPathComponent(name, isDirectory: true)
                try manager.moveItem(at: work.appendingPathComponent(name, isDirectory: true), to: place)
                moved.append(place)
            }
            if let stagedText {
                _ = try manager.replaceItemAt(textFile, withItemAt: stagedText)
            }
            if let stagedPage {
                _ = try manager.replaceItemAt(pageFile, withItemAt: stagedPage)
            }
            _ = try manager.replaceItemAt(file, withItemAt: stagedNote)
        } catch {
            try? before.write(to: file, options: .atomic)
            if let textBefore { try? textBefore.write(to: textFile, options: .atomic) }
            if let pageBefore { try? pageBefore.write(to: pageFile, options: .atomic) }
            for place in moved.reversed() { try? manager.removeItem(at: place) }
            throw error
        }
        return added
    }

    private func appended(to rawNote: String, _ batches: [WeChatHTMLPreview.Batch], exportedAt: Date, timeZone: TimeZone,
                          checkCancellation: () throws -> Void) throws -> String {
        let note = Self.normalizedMarkdown(rawNote)
        let currentMessages = Self.header(of: note)["messages"].map(Self.unquotedYAML).flatMap(Int.init) ?? messages
        let content = try WeChatMarkdown.collect(batches, numbered: lastNumber + 1, checkCancellation: checkCancellation)
        // Files no message named are listed after the last one.
        let fullRange = NSRange(note.startIndex..., in: note)
        let appendix = Self.appendixRegex.firstMatch(in: note, range: fullRange)
            .flatMap { Range($0.range, in: note)?.lowerBound } ?? note.endIndex
        var timeline = String(note[..<appendix]), rest = String(note[appendix...])
        while timeline.last?.isNewline == true { timeline.removeLast() }
        while rest.last?.isNewline == true { rest.removeLast() }

        let timelineRange = NSRange(timeline.startIndex..., in: timeline)
        let lastDay: String
        if let dayMatch = Self.dayHeadingRegex.matches(in: timeline, range: timelineRange).last,
           let matchRange = Range(dayMatch.range, in: timeline) {
            let trailing = String(timeline[matchRange.upperBound...])
            let hasCustomHeadingAfterDay = Self.anyHeadingRegex.firstMatch(
                in: trailing,
                range: NSRange(trailing.startIndex..., in: trailing)
            ) != nil
            lastDay = hasCustomHeadingAfterDay ? "" : (timeline as NSString).substring(with: dayMatch.range(at: 1))
        } else {
            lastDay = ""
        }

        let lines = try WeChatMarkdown.write(content.timeline, after: lastDay, timeZone: timeZone, checkCancellation: checkCancellation)
        var result = timeline + "\n" + lines.joined(separator: "\n") + "\n"
        for section in (rest.isEmpty ? [] : [rest]) + content.appendix { result += "\n" + section + "\n" }

        let stamp = WeChatMarkdown.formatter("yyyy-MM-dd HH:mm", timeZone)
        var parts = result.components(separatedBy: "\n")
        if parts.first?.trimmingCharacters(in: .whitespaces) == "---",
           let close = parts.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            for index in 1..<close {
                if parts[index].hasPrefix("end:"), let last = content.timeline.last { parts[index] = "end: " + stamp.string(from: last.date) }
                if parts[index].hasPrefix("messages:") { parts[index] = "messages: \(currentMessages + content.timeline.count)" }
                if parts[index].hasPrefix("exported:") { parts[index] = "exported: " + stamp.string(from: exportedAt) }
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func removeExtractedFile(at path: String, in folder: URL, manager: FileManager) throws {
        try manager.removeItem(at: folder.appendingPathComponent(path))
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty, (try? manager.contentsOfDirectory(atPath: folder.appendingPathComponent(parent).path))?.isEmpty == true {
            try manager.removeItem(at: folder.appendingPathComponent(parent))
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    private static func files(namedBy records: [WeChatTranscriptRecord], among paths: [String]) -> Set<String> {
        let available = Set(paths), byName = Dictionary(grouping: paths, by: { ($0 as NSString).lastPathComponent })
        return Set(records.flatMap { $0.text.components(separatedBy: "\n") }
            .compactMap { WeChatAttachmentKind.attachment(in: $0, paths: available, byName: byName)?.path })
    }
}
