import CoreFoundation
import Foundation
import UniformTypeIdentifiers

struct PingInfo: Codable {
    var name: String
    var version: String
    var platform: String
    // Protocol 2
    var id: String?
    var fp: String?
    var tlsPort: Int?
    var proto: Int?

    enum CodingKeys: String, CodingKey {
        case name, version, platform, id, fp, tlsPort
        case proto = "protocol"
    }
}

enum DroprrError: LocalizedError {
    case notPaired
    case badPeer
    case server(Int, String)
    case identityChanged(String)
    case unreachable(String)

    var errorDescription: String? {
        switch self {
        case .notPaired: return "Not paired: scan its code or enter its token."
        case .badPeer: return "That device's address isn't valid."
        case .server(let code, let message): return "The device answered \(code): \(message)"
        case .identityChanged(let name): return "\(name)'s identity changed. Pair again."
        case .unreachable(let name): return "\(name) isn't reachable on this Wi-Fi or over Tailscale. Is Droprr running on it?"
        }
    }
}

/// Sends to another Droprr device. See docs/PROTOCOL.md.
struct DroprrClient {
    /// Requests carry `peer.token` only. This device's main token is never sent to another device.
    var peer: Peer
    /// "/send" normally; the Mac share extension uses "/outbox/<peer id>" on its own Mac to queue for a phone.
    var sendPath = "/send"

    enum Path: String {
        /// HTTPS to a LAN address, pinned to the peer's certificate (protocol 2).
        case lan
        /// Plain HTTP to the Tailscale host (protocol 1).
        case tailscale

        /// How a status message names it, as in "Sent to MacBook (Wi-Fi)".
        var label: String { self == .lan ? "Wi-Fi" : "Tailscale" }
    }

    /// The address requests go to; Tailscale unless `connect` found the peer on the LAN.
    private(set) var path = Path.tailscale
    private var lanBase: URL?
    private var resolvedTailnetBase: URL?
    private var originalHostHeader: String?

    init(peer: Peer, sendPath: String = "/send") {
        self.peer = peer
        self.sendPath = sendPath
    }

    /// Picks the path for a send: the fresh LAN addresses over pinned HTTPS (probed together, about 1.5 s
    /// in all; only a /ping, so no body is sent twice), then Tailscale. Never both, so a body is never sent twice. Throws `identityChanged` only when the
    /// LAN answered with the wrong certificate and there's no Tailscale host to fall back to.
    static func connect(_ peer: Peer) async throws -> (client: DroprrClient, identityChanged: Bool) {
        var client = DroprrClient(peer: peer)
        guard let token = peer.token, !token.isEmpty else { return (client, false) }
        guard let fp = peer.fingerprint else {
            try await client.checkReachable(token: token)
            return (client, false)
        }
        var mismatch = false
        let answered: URL? = await withTaskGroup(of: (URL?, Bool).self) { group in
            for base in peer.lanURLs {
                group.addTask {
                    guard let url = URL(string: base.absoluteString + "/ping") else { return (nil, false) }
                    var request = URLRequest(url: url, timeoutInterval: 1.5)
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    let trust = PinnedTrust(fingerprint: fp)
                    let probe = URLSession(configuration: .ephemeral, delegate: trust, delegateQueue: nil)
                    defer { probe.finishTasksAndInvalidate() }
                    if let (_, response) = try? await probe.data(for: request),
                       let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                        return (base, false)
                    }
                    return (nil, trust.mismatch)
                }
            }
            for await (base, wrongCert) in group {
                if let base {
                    group.cancelAll()
                    return base
                }
                mismatch = mismatch || wrongCert
            }
            return nil
        }
        if let answered {
            client.path = .lan
            client.lanBase = answered
            return (client, false)
        }
        // None answered: forget the LAN addresses until discovery sees the peer again, so the next
        // send away from home goes straight to Tailscale.
        if !peer.lanURLs.isEmpty {
            await MainActor.run {
                let settings = DroprrSettings.shared
                if let i = settings.peers.firstIndex(where: { $0.id == peer.id }) { settings.peers[i].lanSeen = nil }
            }
        }
        if mismatch && peer.baseURL == nil { throw DroprrError.identityChanged(peer.name) }
        try await client.checkReachable(token: token)
        return (client, mismatch)
    }

    /// The plain HTTP path, checked before any token goes out: the host is resolved once to Tailscale
    /// (100.64.0.0/10, fd7a:115c:a1e0::/48) or loopback, pinned to that literal IP with the original Host header
    /// so DNS rebinding cannot redirect subsequent requests, and must answer /ping with a 2xx within about 3 s.
    /// "Tokens and file contents never travel over plain HTTP outside Tailscale."
    private mutating func checkReachable(token: String) async throws {
        let rawHost = peer.host.trimmingCharacters(in: .whitespaces)
        guard !rawHost.isEmpty,
              let literal = await Self.resolveTailnetHost(rawHost),
              let resolvedBase = URL(string: "http://\(literal):\(peer.port)"),
              let url = URL(string: resolvedBase.absoluteString + "/ping") else {
            throw DroprrError.unreachable(peer.name)
        }
        let hostHeader = Self.hostHeaderValue(host: rawHost, port: peer.port)
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let response: URLResponse
        do {
            (_, response) = try await Self.session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw DroprrError.unreachable(peer.name)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw DroprrError.unreachable(peer.name)
        }
        self.path = .tailscale
        self.resolvedTailnetBase = resolvedBase
        self.originalHostHeader = hostHeader
    }

    static func hostHeaderValue(host: String, port: Int) -> String {
        let clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]").union(.whitespacesAndNewlines))
        let bracketed = clean.contains(":") ? "[\(clean)]" : clean
        return "\(bracketed):\(port)"
    }

    static func isTailnetOrLoopbackIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        return b[0] == 127 || (b[0] == 100 && (b[1] & 0xc0) == 64)
    }

    static func isTailnetOrLoopbackIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        let loopback = b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
        let tailscale = b[0] == 0xfd && b[1] == 0x7a && b[2] == 0x11 && b[3] == 0x5c && b[4] == 0xa1 && b[5] == 0xe0
        let mappedV4 = b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xff && b[11] == 0xff
            && isTailnetOrLoopbackIPv4(Array(b[12..<16]))
        return loopback || tailscale || mappedV4
    }

    static func resolveTailnetHostSync(_ host: String) -> String? {
        let raw = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]").union(.whitespacesAndNewlines))
        guard !raw.isEmpty else { return nil }

        var v4 = in_addr()
        if inet_pton(AF_INET, raw, &v4) == 1 {
            let b = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            return isTailnetOrLoopbackIPv4(b) ? "\(b[0]).\(b[1]).\(b[2]).\(b[3])" : nil
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, raw, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            guard isTailnetOrLoopbackIPv6(b) else { return nil }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &v6, &buf, socklen_t(buf.count)) != nil else { return nil }
            return "[\(String(cString: buf))]"
        }

        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(raw, nil, &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(list) }
        var firstLiteral: String?
        for entry in sequence(first: first, next: { $0.pointee.ai_next }) {
            guard let addr = entry.pointee.ai_addr else { continue }
            switch Int32(addr.pointee.sa_family) {
            case AF_INET:
                let sinAddr = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let b = withUnsafeBytes(of: sinAddr) { Array($0) }
                guard isTailnetOrLoopbackIPv4(b) else { return nil }
                if firstLiteral == nil {
                    firstLiteral = "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
                }
            case AF_INET6:
                var sin6Addr = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let b = withUnsafeBytes(of: sin6Addr) { Array($0) }
                guard isTailnetOrLoopbackIPv6(b) else { return nil }
                if firstLiteral == nil {
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &sin6Addr, &buf, socklen_t(buf.count)) != nil {
                        firstLiteral = "[\(String(cString: buf))]"
                    }
                }
            default:
                return nil
            }
        }
        return firstLiteral
    }

    /// Resolves `host` once, verifies every returned address is loopback (127.0.0.0/8, ::1) or Tailscale
    /// (100.64.0.0/10, fd7a:115c:a1e0::/48), and returns the first resolved literal IP string (bracketing IPv6).
    static func resolveTailnetHost(_ host: String) async -> String? {
        await Task.detached { resolveTailnetHostSync(host) }.value
    }

    /// True when every address `host` resolves to is Tailscale or loopback (and there is at least one).
    static func resolvesInsideTailnet(_ host: String) async -> Bool {
        await resolveTailnetHost(host) != nil
    }

    private static let noRedirectDelegate = NoRedirectDelegate()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: config, delegate: noRedirectDelegate, delegateQueue: nil)
    }()

    /// One pinned HTTPS session per peer certificate.
    private static var pinnedSessions: [String: URLSession] = [:]
    private static let pinnedLock = NSLock()

    private var session: URLSession {
        guard path == .lan, let fp = peer.fingerprint else { return Self.session }
        return Self.pinnedLock.withLock {
            if let existing = Self.pinnedSessions[fp] { return existing }
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60 * 60
            let made = URLSession(configuration: config, delegate: PinnedTrust(fingerprint: fp), delegateQueue: nil)
            Self.pinnedSessions[fp] = made
            return made
        }
    }

    func ping() async throws -> PingInfo {
        var request = try makeRequest(path: "/ping", method: "GET")
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        return try JSONDecoder().decode(PingInfo.self, from: data)
    }

    func send(text: String) async throws {
        try await sendJSON(type: "text", content: text)
    }

    func send(url: URL) async throws {
        try await sendJSON(type: "url", content: url.absoluteString)
    }

    func send(files: [URL], progress: ((Double) -> Void)? = nil) async throws {
        guard !files.isEmpty else { return }
        let boundary = "droprr-\(UUID().uuidString)"
        let multipart = try MultipartBody(files: files, boundary: boundary)

        var request = try makeRequest(path: sendPath, method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(multipart.totalLength), forHTTPHeaderField: "Content-Length")
        request.httpBodyStream = multipart.makeInputStream()
        let delegate = MultipartUploadDelegate(body: multipart, report: progress)
        let (data, response) = try await session.data(for: request, delegate: delegate)
        try check(response, data)
    }

    struct PairResult {
        var name: String
        /// The device token the desktop minted for this device; use it instead of the QR token from now on.
        var token: String?
        // Protocol 2: the desktop's identity, to pin.
        var deviceID: String?
        var fingerprint: String?
        var tlsPort: Int?
        var lan: [String]?
        /// The desktop's Tailscale host, for a fallback when paired over the LAN.
        var host: String?
    }

    /// Introduces this device to a desktop (POST /pair) so pairing works both ways.
    /// Computers pass their own address and a token they minted for that desktop; phones omit them.
    func pair(name: String, platform: String, host: String? = nil, port: Int? = nil, token: String? = nil) async throws -> PairResult {
        var request = try makeRequest(path: "/pair", method: "POST")
        request.timeoutInterval = 5
        try Self.pairBody(&request, name: name, platform: platform, host: host, port: port, token: token)
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        return Self.pairResult(data, peer: peer)
    }

    /// The one code (docs/PROTOCOL.md, "One code"): POST /pair with the computer's open join secret and no token,
    /// over the LAN pinned to the code's fingerprint first, then Tailscale. A device that answers decides: its
    /// error (wrong secret, already paired) isn't retried on another path.
    static func join(_ peer: Peer, secret: String, name: String, platform: String, token: String?) async throws -> PairResult {
        var bases: [(base: URL, hostHeader: String?, session: URLSession)] = []
        var pinnedSession: URLSession?
        defer { pinnedSession?.finishTasksAndInvalidate() }
        if let fp = peer.fingerprint {
            let pinned = URLSession(configuration: .ephemeral, delegate: PinnedTrust(fingerprint: fp), delegateQueue: nil)
            pinnedSession = pinned
            bases += peer.lanURLs.map { ($0, nil, pinned) }
        }
        let rawHost = peer.host.trimmingCharacters(in: .whitespaces)
        if !rawHost.isEmpty,
           let literal = await resolveTailnetHost(rawHost),
           let resolvedBase = URL(string: "http://\(literal):\(peer.port)") {
            bases.append((resolvedBase, hostHeaderValue(host: rawHost, port: peer.port), session))
        }
        for (base, hostHeader, session) in bases {
            guard let url = URL(string: base.absoluteString + "/pair") else { continue }
            var request = URLRequest(url: url, timeoutInterval: base.scheme == "https" ? 3 : 6)
            request.httpMethod = "POST"
            if let hostHeader { request.setValue(hostHeader, forHTTPHeaderField: "Host") }
            request.setValue(secret, forHTTPHeaderField: "X-Droprr-Join")
            try pairBody(&request, name: name, platform: platform, host: nil, port: nil, token: token)
            guard let (data, response) = try? await session.data(for: request) else { continue }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String ?? ""
                throw DroprrError.server(http.statusCode, message)
            }
            return pairResult(data, peer: peer)
        }
        throw DroprrError.unreachable(peer.name)
    }

    private static func pairBody(_ request: inout URLRequest, name: String, platform: String, host: String?, port: Int?,
                                 token: String?) throws {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["name": name, "platform": platform]
        if let host { body["host"] = host }
        if let port { body["port"] = port }
        if let token { body["token"] = token }
        body.merge(DroprrSettings.shared.ownIdentityFields) { a, _ in a }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }

    private static func pairResult(_ data: Data, peer: Peer) -> PairResult {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return PairResult(name: json?["name"] as? String ?? peer.name,
                          token: (json?["token"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                          deviceID: json?["id"] as? String, fingerprint: (json?["fp"] as? String)?.lowercased(),
                          tlsPort: json?["tlsPort"] as? Int, lan: json?["lan"] as? [String],
                          host: (json?["host"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    // MARK: Inbox (phone pull, see docs/PROTOCOL.md)

    struct InboxItem: Decodable, Identifiable {
        var id: String
        var type: String
        var name: String
        var size: Int
        var content: String?
    }

    func inbox(for deviceName: String) async throws -> [InboxItem] {
        let name = deviceName.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? deviceName
        var request = try makeRequest(path: "/inbox?for=\(name)", method: "GET")
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        struct Listing: Decodable { var items: [InboxItem] }
        return try JSONDecoder().decode(Listing.self, from: data).items
    }

    /// Downloads a file item to a temporary location; the caller moves it into place.
    /// `progress` gets (bytes so far, total when known) on the main queue while the download runs.
    func download(_ item: InboxItem, progress: ((Int, Int?) -> Void)? = nil) async throws -> URL {
        let request = try makeRequest(path: "/inbox/\(item.id)", method: "GET")
        let delegate = progress.map(DownloadProgress.init)
        defer { delegate?.stop() }
        let (temp, response) = try await session.download(for: request, delegate: delegate)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DroprrError.server(http.statusCode, (try? String(contentsOf: temp, encoding: .utf8)) ?? "")
        }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("droprr-inbox-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: temp, to: kept)
        return kept
    }

    func acknowledge(_ item: InboxItem) async throws {
        let request = try makeRequest(path: "/inbox/\(item.id)", method: "DELETE")
        let (data, response) = try await session.data(for: request)
        try check(response, data)
    }

    private func sendJSON(type: String, content: String) async throws {
        var request = try makeRequest(path: sendPath, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["type": type, "content": content])
        let (data, response) = try await session.data(for: request)
        try check(response, data)
    }

    func makeRequest(path: String, method: String) throws -> URLRequest {
        guard let token = peer.token, !token.isEmpty else { throw DroprrError.notPaired }
        let base: URL
        var hostHeader: String?
        if self.path == .lan {
            guard let lanBase else { throw DroprrError.badPeer }
            base = lanBase
        } else if let resolved = resolvedTailnetBase {
            base = resolved
            hostHeader = originalHostHeader
        } else {
            let rawHost = peer.host.trimmingCharacters(in: .whitespaces)
            guard !rawHost.isEmpty else { throw DroprrError.badPeer }
            guard let literal = Self.resolveTailnetHostSync(rawHost),
                  let resolved = URL(string: "http://\(literal):\(peer.port)") else {
                throw DroprrError.unreachable(peer.name)
            }
            base = resolved
            hostHeader = Self.hostHeaderValue(host: rawHost, port: peer.port)
        }
        guard let url = URL(string: base.absoluteString + path) else { throw DroprrError.badPeer }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let hostHeader { request.setValue(hostHeader, forHTTPHeaderField: "Host") }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                ?? String(data: data, encoding: .utf8) ?? ""
            throw DroprrError.server(http.statusCode, message)
        }
    }
}

/// Streams a multipart/form-data upload body directly from each source FileHandle into a native bound CFReadStream
/// pair (`Stream.getBoundStreams`) without writing temporary copies or relying on Swift `InputStream` subclassing.
struct MultipartBody {
    enum Segment {
        case data(Data)
        case file(url: URL, expectedSize: Int64)
    }

    let totalLength: Int64
    private let segments: [Segment]
    private let chunkSize: Int

    init(files: [URL], boundary: String, chunkSize: Int = 256 * 1024) throws {
        var built: [Segment] = []
        var total: Int64 = 0
        for file in files {
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

            let name = file.lastPathComponent.replacingOccurrences(of: "\"", with: "'")
            let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            // An ASCII fallback in filename (no quotes or backslashes) plus the exact name in filename* (RFC 5987).
            let ascii = String(String.UnicodeScalarView(name.unicodeScalars.filter { $0.isASCII && $0 != "\"" && $0 != "\\" && $0.value >= 0x20 }))
            let encoded = name.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ascii
            let header = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(ascii.isEmpty ? "file" : ascii)\"; filename*=UTF-8''\(encoded)\r\nContent-Type: \(mime)\r\n\r\n".utf8)
            built.append(.data(header))
            total += Int64(header.count)

            if fileSize > 0 {
                built.append(.file(url: file, expectedSize: fileSize))
                total += fileSize
            }
            let crlf = Data("\r\n".utf8)
            built.append(.data(crlf))
            total += Int64(crlf.count)
        }
        let footer = Data("--\(boundary)--\r\n".utf8)
        built.append(.data(footer))
        total += Int64(footer.count)

        self.segments = built
        self.totalLength = total
        self.chunkSize = max(4096, min(chunkSize, 1 << 20))
    }

    func makeInputStream() -> InputStream {
        var readStream: InputStream?
        var writeStream: OutputStream?
        Stream.getBoundStreams(withBufferSize: max(64 * 1024, chunkSize),
                               inputStream: &readStream,
                               outputStream: &writeStream)
        guard let input = readStream, let output = writeStream else {
            return InputStream(data: Data())
        }
        let segments = self.segments
        let chunkSize = self.chunkSize
        DispatchQueue.global(qos: .userInitiated).async {
            Self.pump(segments: segments, chunkSize: chunkSize, to: output)
        }
        return input
    }

    private static func pump(segments: [Segment], chunkSize: Int, to output: OutputStream) {
        output.open()
        defer { output.close() }

        for segment in segments {
            switch segment {
            case .data(let data):
                guard writeAll(data, to: output) else { return }
            case .file(let url, let expectedSize):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let handle = try? FileHandle(forReadingFrom: url) else { return }
                defer { try? handle.close() }
                var remaining = expectedSize
                while remaining > 0 {
                    let want = Int(min(Int64(chunkSize), remaining))
                    let ok: Bool = autoreleasepool {
                        guard let chunk = try? handle.read(upToCount: want), !chunk.isEmpty else {
                            return false
                        }
                        remaining -= Int64(chunk.count)
                        return writeAll(chunk, to: output)
                    }
                    if !ok { return }
                }
            }
        }
    }

    private static func writeAll(_ data: Data, to output: OutputStream) -> Bool {
        if data.isEmpty { return true }
        return data.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return true }
            var offset = 0
            var zeroSpins = 0
            while offset < data.count {
                let status = output.streamStatus
                if status == .closed || status == .error || status == .atEnd {
                    return false
                }
                let written = output.write(base.advanced(by: offset), maxLength: data.count - offset)
                if written > 0 {
                    offset += written
                    zeroSpins = 0
                } else if written == 0 {
                    let after = output.streamStatus
                    if after == .closed || after == .error || after == .atEnd {
                        return false
                    }
                    zeroSpins += 1
                    if zeroSpins > 30_000 { return false }
                    Thread.sleep(forTimeInterval: 0.002)
                } else {
                    return false
                }
            }
            return true
        }
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class MultipartUploadDelegate: NSObject, URLSessionTaskDelegate {
    let body: MultipartBody
    let report: ((Double) -> Void)?

    init(body: MultipartBody, report: ((Double) -> Void)?) {
        self.body = body
        self.report = report
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        completionHandler(body.makeInputStream())
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let report else { return }
        let expected = totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : body.totalLength
        guard expected > 0 else { return }
        let fraction = min(1, Double(totalBytesSent) / Double(expected))
        DispatchQueue.main.async { report(fraction) }
    }
}

/// Reports a download's bytes while it runs. The async download API doesn't call the per-task
/// didWriteData callback, so this reads the task's counters a few times a second instead.
private final class DownloadProgress: NSObject, URLSessionTaskDelegate {
    let report: (Int, Int?) -> Void
    private var timer: DispatchSourceTimer?
    init(_ report: @escaping (Int, Int?) -> Void) { self.report = report }

    /// Downloads never follow redirects, on pinned LAN sessions too. No auth-challenge method here,
    /// so certificate pinning stays with the session's delegate.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(200))
        timer.setEventHandler { [weak self, weak task] in
            guard let self, let task else { return }
            let expected = task.countOfBytesExpectedToReceive
            self.report(Int(task.countOfBytesReceived), expected > 0 ? Int(expected) : nil)
        }
        DispatchQueue.main.async {
            self.timer?.cancel()
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        DispatchQueue.main.async { self.timer?.cancel(); self.timer = nil }
    }
}
