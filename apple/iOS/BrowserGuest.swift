import UIKit
import UniformTypeIdentifiers
import WebKit

/// Browsers as hosts (docs/PROTOCOL.md): talks to browsers that showed their own code, as a WebRTC guest. The
/// shared site/rtc.js and guest/guest.js run in a hidden web view, served from this app's own scheme (so the page
/// can fetch files to send from it); this class turns its messages into joins, sends and received items.
/// Connections only last while both the app and the browser's page are open.
@MainActor
final class BrowserGuest: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = BrowserGuest()
    static let scheme = "droprr-guest"

    struct Welcome {
        var name: String
        var token: String
        var kind: String
    }

    enum GuestError: LocalizedError {
        case failed(String)
        case denied(String)

        var errorDescription: String? {
            switch self {
            case .denied(let reason): return reason.isEmpty ? "The browser didn't accept this iPhone." : "The browser didn't accept this iPhone (\(reason))."
            case .failed("offline"): return "It isn't open right now. Open Droprr or its page there and try again."
            case .failed("wrong key"): return "That isn't the device whose code you scanned. Scan its code again."
            case .failed("refused"): return "It refused this iPhone. Scan its code again."
            case .failed("the connection was lost"), .failed("disconnected"), .failed("not connected"), .failed("closed"):
                return "The connection dropped. Keep Droprr open on both devices and try again."
            case .failed("the other device stopped responding"):
                return "The other device stopped responding. Keep Droprr open on both devices and try again."
            case .failed(let reason): return "Couldn't reach it (\(reason)). Both need to be online."
            }
        }
    }

    /// An item a browser sent: text or a link, or a file saved to a temporary location.
    var onReceive: (_ room: String, _ item: ReceivedItem) -> Void = { _, _ in }
    /// A browser disconnected this phone on purpose and forgot its token.
    var onBye: (_ room: String) -> Void = { _ in }
    /// A browser's connection ended (its page closed or the network dropped).
    var onClosed: (_ room: String) -> Void = { _ in }
    var onProgress: (Double) -> Void = { _ in }
    /// A file arriving from a connected device: how much of it is here (done once it's saved or given up).
    var onReceiveProgress: (_ room: String, _ progress: ReceiveProgress) -> Void = { _, _ in }
    /// A file that started arriving but didn't finish: its connection ended or the other side gave up.
    var onReceiveFailed: (_ room: String, _ name: String, _ reason: String) -> Void = { _, _, _ in }
    /// A device connected to this phone's own room: new (it scanned the code) or back with its token.
    var onGuest: (_ id: String, _ name: String, _ token: String, _ kind: String, _ isNew: Bool) -> Void = { _, _, _, _, _ in }

    private var webView: WKWebView?
    private var ready = false
    private var waitingForReady: [CheckedContinuation<Void, Never>] = []
    private var waitingForHost: [CheckedContinuation<String, Never>] = []
    private var joins: [String: CheckedContinuation<Welcome, Error>] = [:]
    private var sends: [String: CheckedContinuation<Void, Error>] = [:]
    private(set) var connected: Set<String> = []
    private let files = OutgoingFiles()
    private var incoming: [String: Incoming] = [:]

    private struct Incoming {
        var id = UUID()
        var url: URL
        var handle: FileHandle
        var name: String
        var room: String
        var size: Int
        var received = 0
    }

    /// This phone's id toward browsers (16 random bytes, base64url), the same for every browser.
    private var guestID: String {
        if let id = UserDefaults.standard.string(forKey: "browserGuestID"), id.count == 22 { return id }
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let id = Data(bytes).base64URL
        UserDefaults.standard.set(id, forKey: "browserGuestID")
        return id
    }

    private func start() {
        guard webView == nil else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // keeps the page's DTLS certificate, so this phone's code stays valid
        config.setURLSchemeHandler(files, forURLScheme: Self.scheme)
        config.userContentController.add(WeakHandler(self), name: "droprr")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        webView.navigationDelegate = self
        // In the window (invisible), so iOS keeps the page running while the app is open.
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        window?.addSubview(webView)
        self.webView = webView
        if let url = URL(string: "\(Self.scheme)://app/guest.html") { webView.load(URLRequest(url: url)) }
    }

    private func whenReady() async {
        start()
        if ready { return }
        await withCheckedContinuation { waitingForReady.append($0) }
    }

    private func call(_ function: String, _ arguments: [Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: arguments),
              let json = String(data: data, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.droprrGuest.\(function)(...\(json))")
    }

    /// Connects to a browser's room: with the secret from its code, or later with the token it gave this phone.
    func join(room: String, fingerprint: String, secret: String?, token: String?, name: String) async throws -> Welcome {
        await whenReady()
        joins[room]?.resume(throwing: GuestError.failed("replaced"))
        return try await withCheckedThrowingContinuation { continuation in
            joins[room] = continuation
            var options: [String: Any] = ["relay": DroprrWeb.relay, "room": room, "fp": fingerprint, "id": guestID, "name": name]
            if let secret { options["secret"] = secret } else if let token { options["token"] = token }
            call("connect", [options])
        }
    }

    /// Sends items to a connected browser, one after another; each finishes once the browser saved it.
    func send(_ payload: SendPayload, to room: String) async throws {
        var items: [[String: Any]] = []
        switch payload {
        case .text(let text): items.append(["kind": "text", "content": text])
        case .url(let url): items.append(["kind": "url", "content": url.absoluteString])
        case .files(let urls):
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if scoped { url.stopAccessingSecurityScopedResource() }
                let id = files.add(url)
                items.append([
                    "kind": "file",
                    "out": id,
                    "name": url.lastPathComponent,
                    "type": UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream",
                    "size": size,
                ])
            }
        }
        for var item in items {
            try Task.checkCancellation()
            let req = UUID().uuidString
            item["req"] = req
            defer { if let out = item["out"] as? String { files.remove(out) } }
            // Cancel (on the status line) ends the wait at once; the page's late answer is then ignored.
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    sends[req] = continuation
                    call("send", [room, item])
                }
            } onCancel: {
                Task { @MainActor in self.sends.removeValue(forKey: req)?.resume(throwing: CancellationError()) }
            }
        }
    }

    /// Hosts this phone's room on the relay (docs/PROTOCOL.md, "Phones as hosts"). `known` maps device ids to the
    /// tokens they may reconnect with. Returns the page's DTLS fingerprint for the code.
    func host(key: String, room: String, name: String, known: [String: String]) async -> String {
        await whenReady()
        return await withCheckedContinuation { continuation in
            waitingForHost.append(continuation)
            call("host", [["relay": DroprrWeb.relay, "key": key, "room": room, "name": name, "known": known]])
        }
    }

    func openCode(secret: String) { call("openCode", [secret]) }
    func closeCode() { call("closeCode", []) }

    /// Removes a device that connected to this phone: it's told, and its token stops working.
    func forget(_ id: String) {
        connected.remove(id)
        call("forget", [id])
    }

    func disconnect(_ room: String) {
        connected.remove(room)
        call("disconnect", [room])
    }

    // MARK: The page's process

    /// iOS ended the page's process (memory pressure, or it crashed): every connection and pending call went with it.
    /// Fail what's waiting, so nothing hangs, and load the page again; it reports ready once it's back.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        NSLog("Droprr guest: page process ended; loading it again")
        ready = false
        let gone = GuestError.failed("the connection was lost")
        joins.values.forEach { $0.resume(throwing: gone) }
        joins = [:]
        sends.values.forEach { $0.resume(throwing: gone) }
        sends = [:]
        waitingForHost.forEach { $0.resume(returning: "") }
        waitingForHost = []
        let rooms = connected
        connected = []
        for key in incoming.keys { dropIncoming(key: key, reason: "the connection was lost") }
        rooms.forEach { onClosed($0) }
        if let url = URL(string: "\(Self.scheme)://app/guest.html") { webView.load(URLRequest(url: url)) }
    }

    /// A file that was still arriving when its connection ended: close and delete it, and say so.
    private func dropIncoming(room: String, reason: String) {
        for (key, part) in incoming where part.room == room { dropIncoming(key: key, reason: reason) }
    }

    private func dropIncoming(key: String, reason: String) {
        guard let part = incoming.removeValue(forKey: key) else { return }
        try? part.handle.close()
        try? FileManager.default.removeItem(at: part.url)
        onReceiveProgress(part.room, ReceiveProgress(id: part.id, received: part.received, total: part.size, done: true))
        onReceiveFailed(part.room, part.name, reason)
    }

    /// Why a file stopped arriving, from the page's words.
    private static func abortReason(_ reason: String) -> String {
        switch reason {
        case "interrupted": return "another item started before it finished"
        case "incomplete", "disconnected", "the connection was lost", "": return "the connection was lost"
        default: return reason
        }
    }

    // MARK: Messages from the page

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["t"] as? String else { return }
        let room = body["room"] as? String ?? ""
        #if DEBUG
        if type != "filePart" && type != "progress" { NSLog("Droprr guest: %@", type) }
        #endif
        switch type {
        case "ready":
            ready = true
            waitingForReady.forEach { $0.resume() }
            waitingForReady = []
        case "welcome":
            connected.insert(room)
            joins.removeValue(forKey: room)?.resume(returning: Welcome(name: body["name"] as? String ?? "", token: body["token"] as? String ?? "",
                                                                       kind: body["kind"] as? String ?? "web"))
        case "hosting":
            let fingerprint = body["fp"] as? String ?? ""
            waitingForHost.forEach { $0.resume(returning: fingerprint) }
            waitingForHost = []
        case "guest":
            connected.insert(room)
            onGuest(room, body["name"] as? String ?? "", body["token"] as? String ?? "", body["kind"] as? String ?? "web",
                    body["isNew"] as? Bool ?? false)
        case "bye":
            connected.remove(room)
            onBye(room)
        case "denied":
            connected.remove(room)
            joins.removeValue(forKey: room)?.resume(throwing: GuestError.denied(body["e"] as? String ?? ""))
        case "failed":
            connected.remove(room)
            joins.removeValue(forKey: room)?.resume(throwing: GuestError.failed(body["e"] as? String ?? ""))
        case "closed":
            connected.remove(room)
            dropIncoming(room: room, reason: "the connection was lost")
            joins.removeValue(forKey: room)?.resume(throwing: GuestError.failed("closed"))
            onClosed(room)
        case "sent":
            guard let req = body["req"] as? String, let continuation = sends.removeValue(forKey: req) else { return }
            if let error = body["e"] as? String { continuation.resume(throwing: GuestError.failed(error)) } else { continuation.resume() }
        case "progress":
            guard let done = body["done"] as? Double, let total = body["total"] as? Double, total > 0 else { return }
            if body["direction"] as? String == "out" {
                onProgress(done / total)
            } else if let key = incoming.first(where: { $0.value.room == room })?.key, var part = incoming[key] {
                part.received = Int(done)
                incoming[key] = part
                onReceiveProgress(room, ReceiveProgress(id: part.id, received: part.received, total: part.size, done: false))
            }
        case "text":
            let content = body["content"] as? String ?? ""
            if body["kind"] as? String == "url", let url = URL(string: content), Links.isWeb(url) {
                onReceive(room, ReceivedItem(kind: .url(url), fromBrowser: true))
            } else {
                onReceive(room, ReceivedItem(kind: .text(content), fromBrowser: true))
            }
        case "fileStart":
            guard let key = body["key"] as? String else { return }
            // Keys start over after a reconnect: a part still open under this one is from the old connection.
            dropIncoming(key: key, reason: "the connection was lost")
            let name = body["name"] as? String ?? "File"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("droprr-browser-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: url) else {
                onReceiveFailed(room, name, "this iPhone couldn't save it")
                return
            }
            let part = Incoming(url: url, handle: handle, name: name, room: room, size: (body["size"] as? NSNumber)?.intValue ?? 0)
            incoming[key] = part
            onReceiveProgress(room, ReceiveProgress(id: part.id, received: 0, total: part.size, done: false))
        case "filePart":
            guard let key = body["key"] as? String, let part = incoming[key], let text = body["data"] as? String,
                  let data = Data(base64Encoded: text) else { return }
            do {
                try part.handle.write(contentsOf: data)
            } catch {
                dropIncoming(key: key, reason: "this iPhone couldn't save it (\(error.localizedDescription))")
            }
        case "fileAbort":
            guard let key = body["key"] as? String else { return }
            dropIncoming(key: key, reason: Self.abortReason(body["e"] as? String ?? ""))
        case "fileEnd":
            guard let key = body["key"] as? String, let part = incoming.removeValue(forKey: key) else { return }
            try? part.handle.close()
            onReceiveProgress(part.room, ReceiveProgress(id: part.id, received: part.size, total: part.size, done: true))
            // The name rides along in the temporary file's name; the model moves it into Received.
            let named = part.url.deletingLastPathComponent().appendingPathComponent("droprr-browser-\(UUID().uuidString)")
                .appendingPathComponent(part.name.isEmpty ? "File" : (part.name as NSString).lastPathComponent)
            try? FileManager.default.createDirectory(at: named.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try FileManager.default.moveItem(at: part.url, to: named)
                onReceive(part.room, ReceivedItem(kind: .file(named), fromBrowser: true))
            } catch {
                try? FileManager.default.removeItem(at: part.url)
                onReceiveFailed(part.room, part.name, "this iPhone couldn't save it (\(error.localizedDescription))")
            }
        default:
            break
        }
    }
}

/// Serves the guest page from the app bundle (guest/) and files being sent (out/<id>) on droprr-guest://app.
private final class OutgoingFiles: NSObject, WKURLSchemeHandler {
    private let lock = NSLock()
    private var files: [String: URL] = [:]

    func add(_ url: URL) -> String {
        let id = UUID().uuidString
        lock.withLock { files[id] = url }
        return id
    }

    func remove(_ id: String) {
        lock.withLock { files[id] = nil }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let path = task.request.url?.path ?? ""
        let types = ["guest.html": "text/html", "guest.js": "text/javascript", "rtc.js": "text/javascript"]
        var data: Data?
        var type = "application/octet-stream"
        if path.hasPrefix("/out/") {
            let id = String(path.dropFirst(5)).removingPercentEncoding ?? ""
            guard let fileURL = lock.withLock({ files[id] }), let requestURL = task.request.url else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            let queryItems = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.queryItems
            let offsetParam = queryItems?.first(where: { $0.name == "offset" })?.value
            let lengthParam = queryItems?.first(where: { $0.name == "length" })?.value
            let scoped = fileURL.startAccessingSecurityScopedResource()
            defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
            if offsetParam != nil || lengthParam != nil {
                guard let offset = offsetParam.flatMap(Int64.init), offset >= 0,
                      let length = lengthParam.flatMap(Int.init), length >= 0,
                      let handle = try? FileHandle(forReadingFrom: fileURL) else {
                    task.didFailWithError(URLError(.cannotOpenFile))
                    return
                }
                defer { try? handle.close() }
                let fileSize = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                let maxSlice = min(length, 4 << 20)
                let slice: Data
                if maxSlice == 0 || offset >= fileSize {
                    slice = Data()
                } else {
                    do {
                        try handle.seek(toOffset: UInt64(offset))
                        slice = try handle.read(upToCount: maxSlice) ?? Data()
                    } catch {
                        task.didFailWithError(URLError(.cannotDecodeRawData))
                        return
                    }
                }
                guard let response = HTTPURLResponse(url: requestURL, statusCode: 200, httpVersion: "HTTP/1.1",
                                                     headerFields: ["Content-Type": "application/octet-stream",
                                                                    "Content-Length": String(slice.count)]) else {
                    task.didFailWithError(URLError(.badServerResponse))
                    return
                }
                task.didReceive(response)
                task.didReceive(slice)
                task.didFinish()
                return
            }
            data = try? Data(contentsOf: fileURL, options: .mappedIfSafe)
        } else {
            let name = (path as NSString).lastPathComponent
            if let mime = types[name], let url = Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "guest") {
                data = try? Data(contentsOf: url)
                type = mime
            }
        }
        guard let data, let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": type, "Content-Length": String(data.count)]) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// The content controller keeps its handlers alive; this breaks the cycle with the shared guest.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?
    init(_ target: any WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
