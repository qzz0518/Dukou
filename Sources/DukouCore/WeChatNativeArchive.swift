import Darwin
import Foundation
import zlib

/// Reads the original ZIP in memory, without extracting paths or launching a
/// helper. WeChat currently writes ordinary UTF-8, deflated ZIP entries. ZIP64,
/// encryption and unknown compression methods fail closed.
///
/// Failing closed is this reader declining, not the export being bad, and the
/// two are thrown apart. `invalidTranscript` is a file with nothing in it or
/// cut short: no closing record at its end, no entries, or only empty ones.
/// Everything else is `unreadableArchive`, carrying the line that refused, and
/// callers that only pass the ZIP along must not stop for it.
public enum WeChatNativeArchive {
    private static func unreadable(_ line: Int = #line) -> WeChatReadError { .unreadableArchive(line: line) }

    public struct Transcript: Sendable {
        public let path: String
        public let body: String
        public let records: [WeChatTranscriptRecord]?
        public var start: Date? { records?.map(\.date).min() }
        public var end: Date? { records?.map(\.date).max() }
    }

    private static let nativeTranscriptNames: Set<String> = ["聊天记录.txt", "Chat History.txt", "聊天記錄.txt"]

    /// Metadata is optional. A new text format can still be named and merged,
    /// and its original bytes remain available alongside the combined text.
    public static func transcript(_ data: Data, checkCancellation: () throws -> Void = {}) throws -> Transcript? {
        var candidates: [Transcript] = []
        // What is held at once, however many TXT files a ZIP somebody sent in
        // a chat claims to contain.
        var budget = 67_108_864
        for entry in try directory(data) where entry.name.lowercased().hasSuffix(".txt") && entry.expanded <= 16_777_216 {
            try checkCancellation()
            budget -= entry.expanded
            guard budget >= 0 else { break }
            let body = try read(entry, from: data, collect: true, checkCancellation: checkCancellation)
            guard let text = String(data: body, encoding: .utf8) else { continue }
            candidates.append(Transcript(path: entry.name, body: text, records: try? WeChatTranscriptRecord.parse(text)))
        }
        if let root = candidates.first(where: { nativeTranscriptNames.contains($0.path) }) { return root }
        if let named = candidates.first(where: { nativeTranscriptNames.contains(($0.path as NSString).lastPathComponent) }) { return named }
        return candidates.max { ($0.records?.count ?? 0) < ($1.records?.count ?? 0) }
    }

    /// The first and last message time across these exports, for 续聊. Nil
    /// when none of them carries a transcript whose dates can be read — a
    /// merged ZIP Dukou built itself among them — which simply means no note
    /// is added and no cursor moves.
    public static func span(of urls: [URL]) -> (start: Date, end: Date)? {
        var start: Date?, end: Date?
        for url in urls where url.pathExtension.lowercased() == "zip" {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let transcript = try? transcript(data),
                  let first = transcript.start, let last = transcript.end else { continue }
            start = min(start ?? first, first)
            end = max(end ?? last, last)
        }
        guard let start, let end else { return nil }
        return (start, end)
    }

    /// Only called for the optional merge. The destination is an empty, private
    /// staging directory, and each entry is streamed with its size/CRC checked.
    /// No ZIP path or symlink is passed to an external extraction tool.
    public static func extract(_ data: Data, to destination: URL, checkCancellation: () throws -> Void = {}) throws -> [String] {
        let entries = try directory(data)
        guard try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty else { throw WeChatReadError.invalidTranscript }
        var seen: [String: String] = [:]
        for entry in entries {
            try checkCancellation()
            let path = entry.name.hasSuffix("/") ? String(entry.name.dropLast()) : entry.name
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !path.contains("\\"), !path.contains(":"),
                  !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
                  entry.fileType == 0 || entry.fileType == (entry.name.hasSuffix("/") ? 0o040000 : 0o100000) else {
                throw unreadable()
            }
            // Catch case/normalization aliases in parent directories too.
            for end in 1...parts.count {
                let prefix = parts.prefix(end).joined(separator: "/")
                let key = prefix.precomposedStringWithCanonicalMapping.lowercased()
                if let prior = seen[key], !prior.utf8.elementsEqual(prefix.utf8) { throw unreadable() }
                seen[key] = prefix
            }
        }
        for entry in entries {
            try checkCancellation()
            let output = destination.appendingPathComponent(entry.name)
            if entry.name.hasSuffix("/") {
                guard entry.expanded == 0 else { throw unreadable() }
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } else {
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let descriptor = output.withUnsafeFileSystemRepresentation { Darwin.open($0!, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
                guard descriptor >= 0 else { throw unreadable() }
                let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                defer { try? file.close() }
                _ = try read(entry, from: data, collect: false, checkCancellation: checkCancellation) { try file.write(contentsOf: $0) }
                try file.close()
            }
        }
        return entries.filter { !$0.name.hasSuffix("/") }.map(\.name)
    }

    /// Checks the complete ZIP and estimates its message count when a native
    /// TXT is recognizable. Bodies, card types, dates and the selected count
    /// do not decide whether the original archive can be delivered.
    ///
    /// A future TXT format (or an attachment-only archive) has no estimate;
    /// callers can report the number selected in WeChat instead. Multiple
    /// recognizable TXT files use the largest count rather than summing
    /// attached or duplicate transcripts.
    public static func messageCount(_ data: Data, checkCancellation: () throws -> Void = {}) throws -> Int? {
        try checkCancellation()
        let entries = try directory(data)
        guard entries.contains(where: { !$0.name.hasSuffix("/") && $0.expanded > 0 }) else { throw WeChatReadError.invalidTranscript }
        var count: Int?
        for entry in entries where !entry.name.hasSuffix("/") {
            try checkCancellation()
            // Large TXT files still receive the same streaming CRC check.
            // Estimating a count must not require collecting them in memory.
            let isText = entry.name.lowercased().hasSuffix(".txt") && entry.expanded <= 16_777_216
            let body = try read(entry, from: data, collect: isText, checkCancellation: checkCancellation)
            guard isText, let text = String(data: body, encoding: .utf8), let records = try? WeChatTranscriptRecord.parse(text) else { continue }
            count = max(count ?? 0, records.count)
        }
        try checkCancellation()
        return count
    }

    private struct Entry {
        let name: String
        let method: Int
        let crc: UInt32
        let compressed: Int
        let expanded: Int
        let offset: Int
        let fileType: Int
    }
    private static func number(_ data: Data, _ offset: Int, _ bytes: Int, line: Int = #line) throws -> Int {
        guard offset >= 0, offset <= data.count - bytes else { throw unreadable(line) }
        return (0..<bytes).reduce(0) { $0 | (Int(data[offset + $1]) << ($1 * 8)) }
    }
    private static func directory(_ data: Data) throws -> [Entry] {
        guard data.count >= 22 else { throw WeChatReadError.invalidTranscript }
        let end = try stride(from: data.count - 22, through: max(0, data.count - 65_557), by: -1).first {
            try number(data, $0, 4) == 0x06054b50 && $0 + 22 + number(data, $0 + 20, 2) == data.count
        }
        guard let end else { throw WeChatReadError.invalidTranscript }
        let count = try number(data, end + 10, 2)
        guard count > 0 else { throw WeChatReadError.invalidTranscript }
        let size = try number(data, end + 12, 4)
        var cursor = try number(data, end + 16, 4)
        let start = cursor
        // A ZIP64 archive ends in the same record, with its real directory
        // somewhere these fields cannot point: it stops here, unread.
        guard try number(data, end + 4, 2) == 0, try number(data, end + 6, 2) == 0,
              try number(data, end + 8, 2) == count, cursor + size == end else { throw unreadable() }
        var entries: [Entry] = [], seen = Set<String>(), total = 0
        for _ in 0..<count {
            guard try number(data, cursor, 4) == 0x02014b50 else { throw unreadable() }
            let flags = try number(data, cursor + 8, 2), method = try number(data, cursor + 10, 2)
            let nameLength = try number(data, cursor + 28, 2), extra = try number(data, cursor + 30, 2), comment = try number(data, cursor + 32, 2)
            guard flags & 1 == 0, [0, 8].contains(method), try number(data, cursor + 34, 2) == 0,
                  cursor + 46 + nameLength + extra + comment <= end else { throw unreadable() }
            let rawName = data.subdata(in: cursor + 46..<cursor + 46 + nameLength)
            guard let name = String(data: rawName, encoding: .utf8), !name.isEmpty, seen.insert(name).inserted else { throw unreadable() }
            let entry = Entry(name: name, method: method, crc: UInt32(try number(data, cursor + 16, 4)),
                              compressed: try number(data, cursor + 20, 4), expanded: try number(data, cursor + 24, 4), offset: try number(data, cursor + 42, 4),
                              fileType: try (number(data, cursor + 38, 4) >> 16) & 0o170000)
            total += entry.expanded
            // WeChat stores what it packs, so an export unpacks to about its
            // own size, and a hundred messages with videos and files among
            // them can weigh more than a gigabyte. Refused is only what
            // unpacks to several times itself.
            guard total <= max(1_073_741_824, 4 * data.count), entry.offset < start else { throw unreadable() }
            entries.append(entry)
            cursor += 46 + nameLength + extra + comment
        }
        guard cursor == end else { throw unreadable() }
        return entries
    }
    private static func read(_ entry: Entry, from data: Data, collect: Bool, checkCancellation: () throws -> Void, write: ((Data) throws -> Void)? = nil) throws -> Data {
        guard !collect || entry.expanded <= 16_777_216,
              try number(data, entry.offset, 4) == 0x04034b50,
              try number(data, entry.offset + 8, 2) == entry.method else { throw unreadable() }
        let start = try entry.offset + 30 + number(data, entry.offset + 26, 2) + number(data, entry.offset + 28, 2)
        guard start <= data.count, entry.compressed <= data.count - start else { throw unreadable() }
        var result = Data(), crc = crc32(0, nil, 0), expanded = 0
        if collect { result.reserveCapacity(entry.expanded) }
        try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            let source = input.bindMemory(to: Bytef.self).baseAddress!.advanced(by: start)
            if entry.method == 0 {
                guard entry.expanded == entry.compressed else { throw unreadable() }
                for offset in stride(from: 0, to: entry.compressed, by: 65_536) {
                    try checkCancellation()
                    let count = min(65_536, entry.compressed - offset)
                    crc = crc32(crc, source.advanced(by: offset), uInt(count))
                    if collect { result.append(source.advanced(by: offset), count: count) }
                    if let write { try write(Data(bytes: source.advanced(by: offset), count: count)) }
                }
                expanded = entry.compressed
            } else {
                var stream = z_stream()
                guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw unreadable() }
                defer { inflateEnd(&stream) }
                stream.next_in = UnsafeMutablePointer(mutating: source)
                stream.avail_in = uInt(entry.compressed)
                var buffer = [UInt8](repeating: 0, count: 65_536)
                var status: Int32 = Z_OK
                repeat {
                    try checkCancellation()
                    let produced: Int = try buffer.withUnsafeMutableBufferPointer { output in
                        stream.next_out = output.baseAddress!
                        stream.avail_out = uInt(output.count)
                        status = inflate(&stream, Z_NO_FLUSH)
                        let count = output.count - Int(stream.avail_out)
                        crc = crc32(crc, output.baseAddress!, uInt(count))
                        if collect { result.append(output.baseAddress!, count: count) }
                        if let write, count > 0 { try write(Data(bytes: output.baseAddress!, count: count)) }
                        return count
                    }
                    expanded += produced
                    guard expanded <= entry.expanded, status == Z_OK || status == Z_STREAM_END,
                          produced > 0 || status == Z_STREAM_END else { throw unreadable() }
                } while status != Z_STREAM_END
                guard stream.avail_in == 0 else { throw unreadable() }
            }
        }
        guard expanded == entry.expanded, UInt32(crc) == entry.crc else { throw unreadable() }
        return result
    }
}
