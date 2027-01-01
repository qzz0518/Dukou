import Darwin
import Foundation

/// Names verified native receipts and optionally packages their extracted
/// contents together. Originals stay in history if merging or delivery stops.
public enum WeChatExportArchive {
    public enum Failure: Error, LocalizedError {
        case mergeFailed
        public var errorDescription: String? {
            L10n.text("聊天记录合并失败，原始 ZIP 已保留在暂存架。")
        }
    }

    /// The preview and leaving out media are independent of merging: a single
    /// native receipt and each unmerged part are repackaged the same way.
    /// Publish all replacements before the caller consumes any original receipt.
    ///
    /// A Markdown note is one note however many batches it took to collect, so
    /// asking for one merges them whatever `mergeArchives` says.
    public static func prepare(_ batches: [ReadyBatch], chat: String, fallbackCounts: [Int],
                               mergeArchives: Bool, htmlPreview: Bool, markdown: Bool = false,
                               saveImages: Bool = true, saveVideos: Bool = true, in inbox: Inbox,
                               selfSender: String? = nil, exportedAt: Date = Date(), nameTemplate: String = ForwardArchiveName.defaultTemplate,
                               checkCancellation: () throws -> Void = {}) throws -> [URL] {
        guard !batches.isEmpty, batches.count == fallbackCounts.count else { throw Failure.mergeFailed }
        if (mergeArchives && batches.count > 1) || markdown {
            return [try merge(batches, chat: chat, fallbackCounts: fallbackCounts, in: inbox, htmlPreview: htmlPreview, markdown: markdown,
                              saveImages: saveImages, saveVideos: saveVideos, selfSender: selfSender, exportedAt: exportedAt,
                              nameTemplate: nameTemplate, checkCancellation: checkCancellation)]
        }
        let repackaging = htmlPreview || !saveImages || !saveVideos
        var prepared: [URL] = []
        do {
            for (index, batch) in batches.enumerated() {
                let part = batches.count > 1 ? index + 1 : nil
                if repackaging {
                    prepared.append(try merge([batch], chat: chat, fallbackCounts: [fallbackCounts[index]], in: inbox,
                                              htmlPreview: htmlPreview, saveImages: saveImages, saveVideos: saveVideos,
                                              selfSender: selfSender, part: part, exportedAt: exportedAt,
                                              nameTemplate: nameTemplate, checkCancellation: checkCancellation))
                } else {
                    try rename(batch, chat: chat, fallbackCount: fallbackCounts[index], part: part,
                               exportedAt: exportedAt, nameTemplate: nameTemplate, checkCancellation: checkCancellation)
                    prepared.append(batch.directory)
                }
            }
            return prepared
        } catch {
            // These replacements have no delivery side effects yet. Keep only
            // native receipts on failure, including cancellation between parts.
            if repackaging { for directory in prepared { try? FileManager.default.removeItem(at: directory) } }
            throw error
        }
    }

    /// A rename within the item's own directory changes no ZIP bytes. Commit
    /// its manifest before observing another cancellation; roll back on error.
    ///
    /// `requiringRecords` is for a share Dukou did not drive itself: WeChat
    /// forwards a single file message through the same menu, and a ZIP somebody
    /// sent in the chat is not a chat export to be named after the group.
    public static func rename(_ batch: ReadyBatch, chat: String, fallbackCount: Int?, part: Int? = nil, exportedAt: Date = Date(),
                              nameTemplate: String = ForwardArchiveName.defaultTemplate, requiringRecords: Bool = false,
                              checkCancellation: () throws -> Void = {}) throws {
        try checkCancellation()
        let (item, data) = try source(batch)
        let transcript: WeChatNativeArchive.Transcript?
        do { transcript = try WeChatNativeArchive.transcript(data, checkCancellation: checkCancellation) }
        catch is CancellationError { throw CancellationError() }
        catch { transcript = nil }
        guard !requiringRecords || transcript?.records?.isEmpty == false else { return }
        let name = ForwardArchiveName.make(source: chat, count: transcript?.records?.count ?? fallbackCount,
                                           start: transcript?.start, end: transcript?.end, part: part, exportedAt: exportedAt,
                                           template: nameTemplate)
        guard item.displayName != name else { return }
        let destination = item.url.deletingLastPathComponent().appendingPathComponent(name)
        let manifestURL = batch.directory.appendingPathComponent(BatchStaging.manifestFileName)
        let manifest = try BatchManifest.decoder().decode(BatchManifest.self, from: Data(contentsOf: manifestURL))
        guard manifest.batchID == batch.id, manifest.items.count == 1, let original = manifest.items.first,
              original.id == item.id else { throw WeChatReadError.invalidTranscript }
        let renamed = ManifestItem(id: original.id, displayName: name,
                                   relativePath: (original.relativePath as NSString).deletingLastPathComponent + "/" + name,
                                   contentType: original.contentType, byteCount: original.byteCount,
                                   itemIndex: original.itemIndex, attachmentIndex: original.attachmentIndex, loadStrategy: original.loadStrategy)
        let updated = BatchManifest(batchID: manifest.batchID, createdAt: manifest.createdAt, items: [renamed],
                                    action: manifest.action, schemaVersion: manifest.schemaVersion)
        let encoded = try BatchManifest.encoder().encode(updated)
        try checkCancellation()
        try FileManager.default.moveItem(at: item.url, to: destination)
        do { try encoded.write(to: manifestURL, options: .atomic) }
        catch {
            try FileManager.default.moveItem(at: destination, to: item.url)
            throw error
        }
    }

    /// Batches arrive oldest first. Each keeps a separate directory, preventing
    /// identically named attachments from overwriting one another. The root TXT
    /// combines their texts and supplies explicit paths to all original files.
    /// Unsaved images and videos leave only their files; every message stays.
    public static func merge(_ batches: [ReadyBatch], chat: String, fallbackCounts: [Int], in inbox: Inbox,
                             htmlPreview: Bool = false, markdown: Bool = false, saveImages: Bool = true, saveVideos: Bool = true, selfSender: String? = nil, part: Int? = nil,
                             exportedAt: Date = Date(), nameTemplate: String = ForwardArchiveName.defaultTemplate,
                             checkCancellation: () throws -> Void = {}) throws -> URL {
        try checkCancellation()
        guard !batches.isEmpty, batches.count == fallbackCounts.count else { throw Failure.mergeFailed }
        let staging = try BatchStaging.create(in: inbox)
        defer { staging.discard() }
        let work = staging.directory.appendingPathComponent("merge-work", isDirectory: true)
        let payload = work.appendingPathComponent("payload", isDirectory: true)
        let originals = payload.appendingPathComponent("batches", isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let textURL = payload.appendingPathComponent("聊天记录.txt")
        guard FileManager.default.createFile(atPath: textURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Failure.mergeFailed }
        let text = try FileHandle(forWritingTo: textURL)
        defer { try? text.close() }
        var header = "聊天：\(chat)\n说明：按导出批次从早到晚排列，原始文字和附件保留在各批次目录。\n"
        if !saveImages { header += "未选择保存图片，文字中的图片只有文件名。\n" }
        if !saveVideos { header += "未选择保存视频，文字中的视频只有文件名。\n" }
        try write(header + "\n", to: text, checkCancellation: checkCancellation)
        var first: Date?, last: Date?, count = 0, allDatesKnown = true
        var previewBatches: [WeChatHTMLPreview.Batch] = []
        for (index, batch) in batches.enumerated() {
            try checkCancellation()
            let (_, data) = try source(batch)
            let transcript = try WeChatNativeArchive.transcript(data, checkCancellation: checkCancellation)
            let batchCount = transcript?.records?.count ?? fallbackCounts[index]
            let sum = count.addingReportingOverflow(batchCount)
            guard batchCount >= 0, !sum.overflow else { throw Failure.mergeFailed }
            count = sum.partialValue
            if let start = transcript?.start, let end = transcript?.end {
                first = min(first ?? start, start); last = max(last ?? end, end)
            } else { allDatesKnown = false }
            let number = String(index + 1)
            let prefix = "batches/" + String(repeating: "0", count: max(0, 4 - number.count)) + number
            let folder = payload.appendingPathComponent(prefix, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var paths = try WeChatNativeArchive.extract(data, to: folder, checkCancellation: checkCancellation)
            if !saveImages || !saveVideos {
                paths = try removeMedia(images: !saveImages, videos: !saveVideos, from: paths, named: transcript, in: folder,
                                        checkCancellation: checkCancellation)
            }
            if htmlPreview || markdown {
                previewBatches.append(.init(transcript: transcript, prefix: prefix, paths: paths))
            }
            try write("【第 \(index + 1) 批】\n本批文字中的文件路径相对于：\(prefix)/\n", to: text, checkCancellation: checkCancellation)
            if let transcript {
                try write("原始记录：\(prefix)/\(transcript.path)\n\n", to: text, checkCancellation: checkCancellation)
                try write(transcript.body.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}")), to: text, checkCancellation: checkCancellation)
            }
            try write("\n\n本批文件：\n", to: text, checkCancellation: checkCancellation)
            for path in paths { try write("\(prefix)/\(path)\n", to: text, checkCancellation: checkCancellation) }
            try write("\n", to: text, checkCancellation: checkCancellation)
        }
        try text.close()
        if htmlPreview {
            let html = try WeChatHTMLPreview.render(chat: chat, batches: previewBatches, selfSender: selfSender, checkCancellation: checkCancellation)
            try checkCancellation()
            try Data(html.utf8).write(to: payload.appendingPathComponent("index.html"), options: .atomic)
        }
        if markdown {
            let note = try WeChatMarkdown.render(chat: chat, batches: previewBatches, exportedAt: exportedAt, checkCancellation: checkCancellation)
            try checkCancellation()
            try Data(note.utf8).write(to: payload.appendingPathComponent(WeChatMarkdown.fileName), options: .atomic)
        }
        let name = ForwardArchiveName.make(source: chat, count: count, start: allDatesKnown ? first : nil,
                                           end: allDatesKnown ? last : nil, part: part, exportedAt: exportedAt, template: nameTemplate)
        let itemID = UUID()
        let archive = try staging.destination(for: itemID, displayName: name)
        try compress(payload, to: archive, work: work, htmlPreview: htmlPreview, markdown: markdown, checkCancellation: checkCancellation)
        let attributes = try FileManager.default.attributesOfItem(atPath: archive.path)
        guard let bytes = attributes[.size] as? NSNumber, bytes.int64Value > 0 else { throw Failure.mergeFailed }
        try FileManager.default.removeItem(at: work)
        let item = ManifestItem(id: itemID, displayName: name, relativePath: staging.relativePath(for: itemID, displayName: name),
                                contentType: "public.zip-archive", byteCount: bytes.int64Value,
                                itemIndex: 0, attachmentIndex: 0, loadStrategy: .fileURL)
        let manifest = BatchManifest(batchID: staging.batchID, createdAt: exportedAt, items: [item], action: .shelf)
        try checkCancellation()
        return try staging.commit(manifest: manifest, diagnostics: nil, intent: nil, in: inbox)
    }

    /// Like Moments without its media: the TXT is untouched and only the files
    /// leave. A file takes the kind of the marker on the line naming it, else
    /// its extension; a file any line sends as `[文件]` is never an image or a video.
    static func removeMedia(images: Bool, videos: Bool, from paths: [String], named transcript: WeChatNativeArchive.Transcript?,
                                    in folder: URL, checkCancellation: () throws -> Void) throws -> [String] {
        let candidates = paths.filter { $0 != transcript?.path }
        let available = Set(candidates)
        let byName = Dictionary(grouping: candidates, by: { ($0 as NSString).lastPathComponent })
        var marked: [String: WeChatAttachmentKind] = [:]
        for line in transcript?.body.components(separatedBy: .newlines) ?? [] {
            try checkCancellation()
            if let named = WeChatAttachmentKind.attachment(in: line, paths: available, byName: byName), let kind = named.marked,
               marked[named.path] != .other {
                marked[named.path] = kind
            }
        }
        var remaining: [String] = []
        for path in paths {
            try checkCancellation()
            let kind = path == transcript?.path ? .other : marked[path] ?? WeChatAttachmentKind.of(path: path)
            guard (kind == .image && images) || (kind == .video && videos) else { remaining.append(path); continue }
            try FileManager.default.removeItem(at: folder.appendingPathComponent(path))
            // An emptied 聊天记录内的图片、视频和文件/ would only suggest something went missing.
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty, (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(parent).path))?.isEmpty == true {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(parent))
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return remaining
    }

    static func source(_ batch: ReadyBatch) throws -> (ReadyItem, Data) {
        guard batch.items.count == 1, let item = batch.items.first, item.url.pathExtension.lowercased() == "zip",
              item.url.resolvingSymlinksInPath().path.hasPrefix(batch.directory.resolvingSymlinksInPath().path + "/") else {
            throw WeChatReadError.invalidTranscript
        }
        let data = try Data(contentsOf: item.url, options: .mappedIfSafe)
        guard data.count == item.byteCount else { throw WeChatReadError.invalidTranscript }
        return (item, data)
    }

    private static func write(_ value: String, to file: FileHandle, checkCancellation: () throws -> Void) throws {
        let bytes = value.utf8
        var position = bytes.startIndex
        while position != bytes.endIndex {
            try checkCancellation()
            let end = bytes.index(position, offsetBy: 65_536, limitedBy: bytes.endIndex) ?? bytes.endIndex
            try file.write(contentsOf: Data(bytes[position..<end]))
            position = end
        }
    }

    private static func compress(_ payload: URL, to archive: URL, work: URL, htmlPreview: Bool, markdown: Bool, checkCancellation: () throws -> Void) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-c", "--format=zip", "--options=zip:hdrcharset=UTF-8", "-f", archive.path,
                             "--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags",
                             "--uid", "0", "--gid", "0", "--uname", "", "--gname", "",
                             "-C", payload.path, "--", "聊天记录.txt", "batches"]
        if htmlPreview { process.arguments?.append("index.html") }
        if markdown { process.arguments?.append(WeChatMarkdown.fileName) }
        process.currentDirectoryURL = work
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
                               "TMPDIR": work.path + "/", "COPYFILE_DISABLE": "1"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try checkCancellation()
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                let deadline = ProcessInfo.processInfo.systemUptime + 0.2
                while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.01) }
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
        }
        while process.isRunning {
            try checkCancellation()
            Thread.sleep(forTimeInterval: 0.02)
        }
        process.waitUntilExit()
        try checkCancellation()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw Failure.mergeFailed }
    }
}
