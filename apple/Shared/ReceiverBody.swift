import CryptoKit
import Foundation
import Network

// Reading what a POST /send carries (docs/PROTOCOL.md, "POST /send"): multipart, JSON, forms, plain text, and raw
// files, saved into the inbox.

/// Holds temporary file parts produced by `MultipartStreamParser` until `DroprrReceiver` moves them into place.
/// Any unclaimed files and the staging folder are automatically removed on cleanup or deallocation.
final class MultipartUploadBox {
    enum Part {
        case file(tempURL: URL, filename: String)
        case text(String)
    }

    private let lock = NSLock()
    private var parts: [Part]
    private var stagingDir: URL?

    init(parts: [Part], stagingDir: URL) {
        self.parts = parts
        self.stagingDir = stagingDir
    }

    deinit {
        cleanup()
    }

    func takeParts() -> [Part] {
        lock.withLock {
            let taken = parts
            parts = []
            return taken
        }
    }

    func cleanup() {
        let (remaining, dir) = lock.withLock { () -> ([Part], URL?) in
            let p = parts
            let d = stagingDir
            parts = []
            stagingDir = nil
            return (p, d)
        }
        for case .file(let url, _) in remaining {
            try? FileManager.default.removeItem(at: url)
        }
        if let dir {
            try? FileManager.default.removeItem(at: dir)
        }
    }
}

/// Incremental RFC 2046 `multipart/form-data` stream parser.
/// Writes file parts straight to disk on the target volume with <1 MB RAM, caps text parts at 16 MB (413),
/// supports RFC 2046 horizontal transport padding (`[ \t]*`), and strictly requires the closing `--boundary--`
/// delimiter — rolling back and deleting every file written in the request on any truncation or syntax error.
final class MultipartStreamParser {
    private enum State {
        case preamble
        case partHeaders
        case partFile(handle: FileHandle, url: URL, filename: String)
        case partText(Data)
        case partDiscard
        case epilogue
        case failed
    }

    private enum BoundaryFollow {
        case needMore
        case notBoundary
        case nextPart(Int)
        case closing(Int)
    }

    private static let maxHeaderBytes = 64 * 1024
    private static let maxPreambleBytes = 64 * 1024
    private static let maxTransportPadding = 1024
    private static let maxTextPartBytes = 16 << 20
    private static let headerEnd = Data("\r\n\r\n".utf8)

    private let firstDelimiter: Data
    private let nextDelimiter: Data
    private let stagingDir: URL
    private var buf = Data()
    private var preambleConsumed = 0
    private var state: State = .preamble
    private var completedParts: [MultipartUploadBox.Part] = []
    private var stagedFileURLs: [URL] = []

    init(boundary: String, stagingParent: URL) throws {
        guard !boundary.isEmpty else {
            throw DroprrReceiver.Failure(400, "missing multipart boundary")
        }
        self.firstDelimiter = Data("--\(boundary)".utf8)
        self.nextDelimiter = Data("\r\n--\(boundary)".utf8)
        try? FileManager.default.createDirectory(at: stagingParent, withIntermediateDirectories: true)
        if let repl = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                   appropriateFor: stagingParent, create: true) {
            self.stagingDir = repl
        } else {
            let fallback = stagingParent.appendingPathComponent(".droprr-mp-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
            self.stagingDir = fallback
        }
    }

    deinit {
        if case .partFile(let handle, _, _) = state {
            try? handle.close()
        }
        if case .failed = state {
            try? FileManager.default.removeItem(at: stagingDir)
        }
    }

    func append(_ data: Data) throws {
        guard !data.isEmpty else { return }
        if case .failed = state {
            throw DroprrReceiver.Failure(400, "malformed multipart body")
        }
        buf.append(data)
        try step(isEOF: false)
    }

    func finish() throws -> MultipartUploadBox {
        if case .failed = state {
            throw DroprrReceiver.Failure(400, "malformed multipart body")
        }
        try step(isEOF: true)
        guard case .epilogue = state else {
            rollback()
            throw DroprrReceiver.Failure(400, "malformed multipart body")
        }
        let parts = completedParts
        completedParts = []
        stagedFileURLs = []
        return MultipartUploadBox(parts: parts, stagingDir: stagingDir)
    }

    func rollback() {
        if case .partFile(let handle, _, _) = state {
            try? handle.close()
        }
        state = .failed
        buf.removeAll(keepingCapacity: false)
        completedParts.removeAll()
        for url in stagedFileURLs {
            try? FileManager.default.removeItem(at: url)
        }
        stagedFileURLs.removeAll()
        try? FileManager.default.removeItem(at: stagingDir)
    }

    private func fail(_ status: Int = 400, _ message: String = "malformed multipart body") throws -> Never {
        rollback()
        throw DroprrReceiver.Failure(status, message)
    }

    private func byte(at offset: Int) -> UInt8 {
        buf[buf.startIndex + offset]
    }

    private func slice(_ startOffset: Int, _ endOffset: Int) -> Data {
        let base = buf.startIndex
        return buf.subdata(in: (base + startOffset)..<(base + endOffset))
    }

    private func consumePrefix(_ count: Int) {
        if count >= buf.count {
            buf.removeAll(keepingCapacity: false)
        } else if count > 0 {
            let start = buf.startIndex + count
            buf = buf.subdata(in: start..<buf.endIndex)
        }
    }

    private func step(isEOF: Bool) throws {
        while true {
            switch state {
            case .failed:
                throw DroprrReceiver.Failure(400, "malformed multipart body")

            case .epilogue:
                buf.removeAll(keepingCapacity: false)
                return

            case .preamble:
                let checkLen = min(buf.count, firstDelimiter.count)
                if preambleConsumed == 0 && buf.prefix(checkLen) == firstDelimiter.prefix(checkLen) {
                    if buf.count < firstDelimiter.count {
                        if isEOF { try fail() }
                        return
                    }
                    switch try inspectAfterBoundary(afterOffset: firstDelimiter.count, isEOF: isEOF, strict: true) {
                    case .needMore:
                        return
                    case .notBoundary:
                        try fail()
                    case .nextPart(let end):
                        consumePrefix(end)
                        state = .partHeaders
                    case .closing(let end):
                        consumePrefix(end)
                        state = .epilogue
                    }
                } else if let range = buf.range(of: nextDelimiter) {
                    let prefixCount = range.lowerBound - buf.startIndex
                    if preambleConsumed + prefixCount > Self.maxPreambleBytes {
                        try fail()
                    }
                    if prefixCount > 0 {
                        preambleConsumed += prefixCount
                        consumePrefix(prefixCount)
                    }
                    switch try inspectAfterBoundary(afterOffset: nextDelimiter.count, isEOF: isEOF, strict: false) {
                    case .needMore:
                        return
                    case .notBoundary:
                        preambleConsumed += 2
                        if preambleConsumed > Self.maxPreambleBytes { try fail() }
                        consumePrefix(2)
                    case .nextPart(let end):
                        consumePrefix(end)
                        state = .partHeaders
                    case .closing(let end):
                        consumePrefix(end)
                        state = .epilogue
                    }
                } else {
                    if isEOF || preambleConsumed + buf.count > Self.maxPreambleBytes {
                        try fail()
                    }
                    let keep = nextDelimiter.count - 1
                    if buf.count > keep {
                        let drop = buf.count - keep
                        preambleConsumed += drop
                        if preambleConsumed > Self.maxPreambleBytes { try fail() }
                        consumePrefix(drop)
                    }
                    return
                }

            case .partHeaders:
                let head: String
                if buf.count >= 2 && byte(at: 0) == 0x0D && byte(at: 1) == 0x0A {
                    head = ""
                    consumePrefix(2)
                } else if let range = buf.range(of: Self.headerEnd) {
                    let headLen = range.lowerBound - buf.startIndex
                    head = String(decoding: slice(0, headLen), as: UTF8.self)
                    consumePrefix(range.upperBound - buf.startIndex)
                } else {
                    if isEOF || buf.count > Self.maxHeaderBytes {
                        try fail()
                    }
                    return
                }

                var disposition = ""
                for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-disposition:") {
                    disposition = line
                }
                if let filename = DroprrReceiver.filename(in: disposition) {
                    if filename.isEmpty {
                        state = .partDiscard
                    } else {
                        let tempURL = stagingDir.appendingPathComponent("part-\(UUID().uuidString)")
                        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil),
                              let handle = try? FileHandle(forWritingTo: tempURL) else {
                            try fail(507, "not enough disk space")
                        }
                        stagedFileURLs.append(tempURL)
                        state = .partFile(handle: handle, url: tempURL, filename: filename)
                    }
                } else {
                    state = .partText(Data())
                }

            case .partFile, .partText, .partDiscard:
                if let range = buf.range(of: nextDelimiter) {
                    let prefixCount = range.lowerBound - buf.startIndex
                    if prefixCount > 0 {
                        try writeCurrentPart(slice(0, prefixCount))
                        consumePrefix(prefixCount)
                    }
                    switch try inspectAfterBoundary(afterOffset: nextDelimiter.count, isEOF: isEOF, strict: false) {
                    case .needMore:
                        return
                    case .notBoundary:
                        // False boundary prefix inside body bytes: write the leading CRLF and continue scanning.
                        try writeCurrentPart(slice(0, 2))
                        consumePrefix(2)
                    case .nextPart(let end):
                        completeCurrentPart()
                        consumePrefix(end)
                        state = .partHeaders
                    case .closing(let end):
                        completeCurrentPart()
                        consumePrefix(end)
                        state = .epilogue
                    }
                } else {
                    if isEOF {
                        try fail()
                    }
                    let keep = nextDelimiter.count - 1
                    if buf.count > keep {
                        let flushCount = buf.count - keep
                        try writeCurrentPart(slice(0, flushCount))
                        consumePrefix(flushCount)
                    }
                    return
                }
            }
        }
    }

    /// Checks bytes after `--boundary` (at `afterOffset` from `buf.startIndex`):
    /// - `--[ \t]*(\r\n|$)` -> `.closing`
    /// - `[ \t]*\r\n` -> `.nextPart`
    private func inspectAfterBoundary(afterOffset: Int, isEOF: Bool, strict: Bool) throws -> BoundaryFollow {
        let rem = buf.count - afterOffset
        if rem <= 0 {
            if isEOF { try fail() }
            return .needMore
        }
        if byte(at: afterOffset) == 0x2D {   // '-'
            if rem < 2 {
                if isEOF { try fail() }
                return .needMore
            }
            guard byte(at: afterOffset + 1) == 0x2D else {
                if strict { try fail() }
                return .notBoundary
            }
            var p = afterOffset + 2
            while p < buf.count && (byte(at: p) == 0x20 || byte(at: p) == 0x09) { p += 1 }
            if p - (afterOffset + 2) > Self.maxTransportPadding { try fail() }
            if p == buf.count {
                return isEOF ? .closing(p) : .needMore
            }
            if byte(at: p) == 0x0D {
                if p + 1 == buf.count {
                    if isEOF { try fail() }
                    return .needMore
                }
                guard byte(at: p + 1) == 0x0A else {
                    if strict { try fail() }
                    return .notBoundary
                }
                return .closing(p + 2)
            }
            if strict { try fail() }
            return .notBoundary
        }

        var p = afterOffset
        while p < buf.count && (byte(at: p) == 0x20 || byte(at: p) == 0x09) { p += 1 }
        if p - afterOffset > Self.maxTransportPadding { try fail() }
        if p == buf.count {
            if isEOF { try fail() }
            return .needMore
        }
        guard byte(at: p) == 0x0D else {
            if strict { try fail() }
            return .notBoundary
        }
        if p + 1 == buf.count {
            if isEOF { try fail() }
            return .needMore
        }
        guard byte(at: p + 1) == 0x0A else {
            if strict { try fail() }
            return .notBoundary
        }
        return .nextPart(p + 2)
    }

    private func writeCurrentPart(_ slice: Data) throws {
        guard !slice.isEmpty else { return }
        switch state {
        case .partFile(let handle, _, _):
            do {
                try handle.write(contentsOf: slice)
            } catch {
                try fail(507, "not enough disk space")
            }
        case .partText(var data):
            if data.count + slice.count > Self.maxTextPartBytes {
                try fail(413, "request too large")
            }
            data.append(slice)
            state = .partText(data)
        case .partDiscard:
            break
        default:
            break
        }
    }

    private func completeCurrentPart() {
        switch state {
        case .partFile(let handle, let url, let filename):
            try? handle.close()
            completedParts.append(.file(tempURL: url, filename: filename))
        case .partText(let data):
            if !data.isEmpty {
                completedParts.append(.text(String(decoding: data, as: UTF8.self)))
            }
        case .partDiscard:
            break
        default:
            break
        }
    }
}

extension DroprrReceiver {
    struct Failure: Error {
        let status: Int
        let message: String
        init(_ status: Int, _ message: String) { self.status = status; self.message = message }
    }

    func receive(_ request: HTTPServer.Request, into dir: URL) throws -> [ReceivedItem] {
        let contentType = request.header("content-type") ?? ""
        let mime = contentType.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""

        if mime == "multipart/form-data" {
            if let box = request.multipartBox {
                return try finalizeMultipart(box, into: dir)
            }
            guard let bodyFile = request.bodyFile else { throw Failure(400, "empty body") }
            guard let boundary = Self.parameter("boundary", in: contentType), !boundary.isEmpty else {
                throw Failure(400, "missing multipart boundary")
            }
            return try receiveMultipart(bodyFile, boundary: boundary, into: dir)
        }

        guard let bodyFile = request.bodyFile else { throw Failure(400, "empty body") }

        switch mime {
        case "application/json":
            break
        case "application/x-www-form-urlencoded":
            return try receiveForm(bodyFile, into: dir)
        default:
            let suppliedName = request.header("x-droprr-filename").map { $0.removingPercentEncoding ?? $0 }
                ?? request.header("content-disposition").flatMap(Self.filename(in:))
                ?? ""
            if mime == "text/plain" && suppliedName.isEmpty {
                return [try classify(String(decoding: try Data(contentsOf: bodyFile), as: UTF8.self), into: dir)]
            }
            // Lenient input: any other body is a raw file (iOS Shortcuts "File" request bodies).
            var filename = suppliedName.isEmpty ? Self.fallbackName() : suppliedName
            if (filename as NSString).pathExtension.isEmpty { filename += ".\(Self.rawExtensions[mime] ?? "bin")" }
            let dest = try saveUnique(filename, in: dir) { try FileManager.default.moveItem(at: bodyFile, to: $0) }
            Links.quarantine(dest)
            return [ReceivedItem(kind: .file(dest))]
        }

        let data = try Data(contentsOf: bodyFile)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure(400, "malformed JSON")
        }
        guard let type = object["type"] as? String, type == "text" || type == "url" else {
            throw Failure(400, "type must be \"text\" or \"url\"")
        }
        return [try textItem(type: type, content: object["content"] as? String ?? "", into: dir)]
    }

    func receiveForm(_ bodyFile: URL, into dir: URL) throws -> [ReceivedItem] {
        var fields: [String: String] = [:]
        for pair in String(decoding: try Data(contentsOf: bodyFile), as: UTF8.self).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ s: Substring) -> String {
                let spaced = s.replacingOccurrences(of: "+", with: " ")
                return spaced.removingPercentEncoding ?? spaced
            }
            let name = decode(kv[0])
            if fields[name] == nil { fields[name] = kv.count > 1 ? decode(kv[1]) : "" }
        }
        var items: [ReceivedItem] = []
        for name in ["url", "content", "text", "file"] {
            guard let value = fields[name], !value.isEmpty else { continue }
            items.append(name == "url" ? try textItem(type: "url", content: value, into: dir) : try classify(value, into: dir))
        }
        return items
    }

    func receiveMultipart(_ bodyFile: URL, boundary: String, into dir: URL) throws -> [ReceivedItem] {
        let parser = try MultipartStreamParser(boundary: boundary, stagingParent: dir)
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: bodyFile)
        } catch {
            parser.rollback()
            throw Failure(400, "empty body")
        }
        defer { try? input.close() }
        do {
            while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try parser.append(chunk)
            }
            let box = try parser.finish()
            return try finalizeMultipart(box, into: dir)
        } catch {
            parser.rollback()
            throw error
        }
    }

    func finalizeMultipart(_ box: MultipartUploadBox, into dir: URL) throws -> [ReceivedItem] {
        var items: [ReceivedItem] = []
        var committedFiles: [URL] = []
        defer { box.cleanup() }
        do {
            for part in box.takeParts() {
                switch part {
                case .file(let tempURL, let filename):
                    let dest = try saveUnique(filename, in: dir) {
                        try FileManager.default.moveItem(at: tempURL, to: $0)
                    }
                    Links.quarantine(dest)
                    committedFiles.append(dest)
                    items.append(ReceivedItem(kind: .file(dest)))
                case .text(let value):
                    let (item, savedURL) = try classifyWithFile(value, into: dir)
                    committedFiles.append(savedURL)
                    items.append(item)
                }
            }
            return items
        } catch {
            for file in committedFiles {
                try? FileManager.default.removeItem(at: file)
            }
            throw error
        }
    }

    /// Text, or a url item when the value is a single web URL (see "Lenient inputs" in PROTOCOL.md).
    func classify(_ value: String, into dir: URL) throws -> ReceivedItem {
        try classifyWithFile(value, into: dir).item
    }

    private func classifyWithFile(_ value: String, into dir: URL) throws -> (item: ReceivedItem, savedFile: URL) {
        if let url = Links.singleWebURL(value) {
            return try textItemWithFile(type: "url", content: url.absoluteString, into: dir)
        }
        return try textItemWithFile(type: "text", content: value, into: dir)
    }

    /// Validates a text or url item and saves a copy next to received files, as the protocol asks.
    func textItem(type: String, content: String, into dir: URL) throws -> ReceivedItem {
        try textItemWithFile(type: type, content: content, into: dir).item
    }

    private func textItemWithFile(type: String, content: String, into dir: URL) throws -> (item: ReceivedItem, savedFile: URL) {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure(400, "empty content") }
        if type == "url" {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
                  !trimmed.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }),
                  let url = URL(string: trimmed, encodingInvalidCharacters: false),
                  let scheme = url.scheme, !scheme.isEmpty else {
                throw Failure(400, "invalid URL")
            }
            // Links are http and https only; anything else (file:, javascript:) is kept as text.
            guard Links.isWeb(url) else { return try textItemWithFile(type: "text", content: content, into: dir) }
            guard let host = url.host, !host.isEmpty else { throw Failure(400, "invalid URL") }
            let plist: [String: Any] = ["URL": url.absoluteString]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let saved = try saveUnique("Link \(Self.stamp()).webloc", in: dir) { try data.write(to: $0, options: .withoutOverwriting) }
            Links.quarantine(saved)
            return (ReceivedItem(kind: .url(url)), saved)
        }
        let saved = try saveUnique("Text \(Self.stamp()).txt", in: dir) { try Data(content.utf8).write(to: $0, options: .withoutOverwriting) }
        Links.quarantine(saved)
        return (ReceivedItem(kind: .text(content)), saved)
    }

    // MARK: - Helpers

    /// Saves under a free name, never overwriting: if another transfer takes the name first, the next
    /// " (n)" is tried.
    func saveUnique(_ name: String, in dir: URL, _ write: (URL) throws -> Void) throws -> URL {
        try Self.saveUnique(name, in: dir, write)
    }

    static func saveUnique(_ name: String, in dir: URL, _ write: (URL) throws -> Void) throws -> URL {
        for _ in 0..<20 {
            let dest = uniqueDestination(for: name, in: dir)
            do {
                try write(dest)
                return dest
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
        throw Failure(500, "receiver error")
    }

    func uniqueDestination(for rawName: String, in inbox: URL) -> URL {
        Self.uniqueDestination(for: rawName, in: inbox)
    }

    static func uniqueDestination(for rawName: String, in inbox: URL) -> URL {
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        var name = (rawName as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        // No hidden files and no names made only of dots ("..", "..."): drop leading dots.
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "Droprr \(Self.stamp())" }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = inbox.appendingPathComponent(name)
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = inbox.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    /// Reads `key="value"` or `key=value` out of a header value.
    static func parameter(_ key: String, in header: String) -> String? {
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == key else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            return value
        }
        return nil
    }

    static let rawExtensions = [
        "image/jpeg": "jpg", "image/png": "png", "image/heic": "heic", "image/heif": "heif",
        "image/gif": "gif", "image/webp": "webp", "video/quicktime": "mov", "video/mp4": "mp4",
        "audio/mpeg": "mp3", "audio/mp4": "m4a", "application/pdf": "pdf", "application/zip": "zip",
        "text/plain": "txt",
    ]

    /// `filename*` (RFC 5987, e.g. UTF-8''My%20File.jpg) wins over `filename`.
    static func filename(in disposition: String) -> String? {
        if let extended = parameter("filename*", in: disposition) {
            let value = extended.components(separatedBy: "''").last ?? extended
            if let decoded = value.removingPercentEncoding, !decoded.isEmpty { return decoded }
        }
        return parameter("filename", in: disposition)
    }

    /// "Droprr yyyy-MM-dd HHmmss", without an extension.
    static func fallbackName() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmmss"
        return "Droprr \(f.string(from: Date()))"
    }

    static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }
}
