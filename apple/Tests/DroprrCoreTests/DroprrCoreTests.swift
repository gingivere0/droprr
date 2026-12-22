import CryptoKit
import Foundation
import XCTest
@testable import DroprrCore

final class DroprrCoreTests: XCTestCase {
    private var tempRoot: URL!
    private var testSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = URL(fileURLWithPath: "/tmp").appendingPathComponent("droprr-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        testSuiteName = "droprr.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: testSuiteName)!
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        if let testSuiteName {
            testDefaults?.removePersistentDomain(forName: testSuiteName)
        }
        try super.tearDownWithError()
    }

    // MARK: - 1.4 Links.singleWebURL

    func testSingleWebURLAcceptsValidSingleLinksAndRejectsMultilineOrInvalidText() {
        XCTAssertEqual(Links.singleWebURL("https://example.com/path?a=1&b=2#top")?.absoluteString,
                       "https://example.com/path?a=1&b=2#top")
        XCTAssertEqual(Links.singleWebURL("  \n http://100.64.0.12:53318/ping \t\n ")?.absoluteString,
                       "http://100.64.0.12:53318/ping")
        XCTAssertEqual(Links.singleWebURL("https://example.com/hello%20world")?.absoluteString,
                       "https://example.com/hello%20world")

        // Multi-line or whitespace-containing text must stay text, never auto-encoded into a broken link.
        XCTAssertNil(Links.singleWebURL("https://example.com\nsecond line"))
        XCTAssertNil(Links.singleWebURL("https://example.com\r\nsecond line"))
        XCTAssertNil(Links.singleWebURL("https://example.com some commentary"))
        XCTAssertNil(Links.singleWebURL("See https://example.com"))
        XCTAssertNil(Links.singleWebURL("https://example.com/unescaped<tag>"))
        XCTAssertNil(Links.singleWebURL("https://"))
        XCTAssertNil(Links.singleWebURL("http:///missing-host"))
        XCTAssertNil(Links.singleWebURL("javascript:alert(1)"))
        XCTAssertNil(Links.singleWebURL("file:///etc/passwd"))
        XCTAssertNil(Links.singleWebURL("droprr://pair?v=1&host=100.64.0.1&token=abc"))
        XCTAssertNil(Links.singleWebURL("   "))
    }

    func testReceiverClassifyTreatsMultilineURLTextAsPlainText() throws {
        let settings = DroprrSettings(testDefaults: testDefaults)
        let inbox = tempRoot.appendingPathComponent("inbox", isDirectory: true)
        let receiver = DroprrReceiver(settings: settings, inbox: inbox)

        let multi = "https://example.com/report\nHere are the notes"
        let item = try receiver.classify(multi, into: inbox)
        if case .text(let value) = item.kind {
            XCTAssertEqual(value, multi)
        } else {
            XCTFail("Expected multi-line text to stay .text, got \(item.kind)")
        }

        let single = try receiver.classify("  https://example.com/report  ", into: inbox)
        if case .url(let url) = single.kind {
            XCTAssertEqual(url.absoluteString, "https://example.com/report")
        } else {
            XCTFail("Expected single URL to classify as .url, got \(single.kind)")
        }
    }

    // MARK: - 1.5 & 3.1 Multipart Streaming & Truncation Rollback

    func testMultipartStreamAndStreamingParserRoundTripWithSmallChunks() throws {
        let srcDir = tempRoot.appendingPathComponent("src", isDirectory: true)
        let inbox = tempRoot.appendingPathComponent("inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let boundary = "droprr-test-boundary"
        let fileA = srcDir.appendingPathComponent("café \"quote\".txt")
        let dataA = Data("Hello from Droprr!\r\n--\(boundary)NOT_A_BOUNDARY\r\nMore bytes.".utf8)
        try dataA.write(to: fileA)

        let fileB = srcDir.appendingPathComponent("binary.bin")
        let dataB = Data((0..<90_000).map { UInt8($0 & 0xFF) })
        try dataB.write(to: fileB)

        let multipart = try MultipartBody(files: [fileA, fileB], boundary: boundary, chunkSize: 4096)
        let stream = multipart.makeInputStream()
        stream.open()
        defer { stream.close() }

        var produced = Data()
        var buffer = [UInt8](repeating: 0, count: 53)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            XCTAssertGreaterThanOrEqual(n, 0)
            if n == 0 { break }
            produced.append(buffer, count: n)
        }
        XCTAssertEqual(Int64(produced.count), multipart.totalLength)

        let settings = DroprrSettings(testDefaults: testDefaults)
        let receiver = DroprrReceiver(settings: settings, inbox: inbox)
        let parser = try MultipartStreamParser(boundary: boundary, stagingParent: inbox)

        // Feed in 11-byte network fragments so every boundary delimiter is split across chunks.
        var offset = 0
        while offset < produced.count {
            let end = min(offset + 11, produced.count)
            try parser.append(produced.subdata(in: offset..<end))
            offset = end
        }
        let box = try parser.finish()
        let items = try receiver.finalizeMultipart(box, into: inbox)

        XCTAssertEqual(items.count, 2)
        if case .file(let savedA) = items[0].kind {
            XCTAssertEqual(try Data(contentsOf: savedA), dataA)
        } else {
            XCTFail("Expected first item to be file")
        }
        if case .file(let savedB) = items[1].kind {
            XCTAssertEqual(savedB.lastPathComponent, "binary.bin")
            XCTAssertEqual(try Data(contentsOf: savedB), dataB)
        } else {
            XCTFail("Expected second item to be file")
        }
    }

    func testMultipartTransportPaddingAccepted() throws {
        let inbox = tempRoot.appendingPathComponent("inbox-pad", isDirectory: true)
        let settings = DroprrSettings(testDefaults: testDefaults)
        let receiver = DroprrReceiver(settings: settings, inbox: inbox)

        let boundary = "padbound"
        let raw = "--\(boundary)   \t \r\n"
            + "Content-Disposition: form-data; name=\"file\"; filename=\"note.txt\"\r\n\r\n"
            + "padded content\r\n"
            + "--\(boundary)-- \t  \r\n"

        let parser = try MultipartStreamParser(boundary: boundary, stagingParent: inbox)
        try parser.append(Data(raw.utf8))
        let box = try parser.finish()
        let items = try receiver.finalizeMultipart(box, into: inbox)
        XCTAssertEqual(items.count, 1)
        if case .file(let saved) = items[0].kind {
            XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "padded content")
        } else {
            XCTFail("Expected saved file")
        }
    }

    func testTruncatedMultipartRollsBackAllFilesAndThrows400() throws {
        let inbox = tempRoot.appendingPathComponent("inbox-trunc", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let settings = DroprrSettings(testDefaults: testDefaults)
        let receiver = DroprrReceiver(settings: settings, inbox: inbox)

        let boundary = "truncbound"
        // First part is complete, second part is truncated without closing `--truncbound--`.
        let truncated = "--\(boundary)\r\n"
            + "Content-Disposition: form-data; name=\"file\"; filename=\"first.txt\"\r\n\r\n"
            + "complete first file\r\n"
            + "--\(boundary)\r\n"
            + "Content-Disposition: form-data; name=\"file\"; filename=\"second.txt\"\r\n\r\n"
            + "cut off mid-transfer"

        let bodyFile = tempRoot.appendingPathComponent("truncated.body")
        try Data(truncated.utf8).write(to: bodyFile)

        XCTAssertThrowsError(try receiver.receiveMultipart(bodyFile, boundary: boundary, into: inbox)) { error in
            guard let failure = error as? DroprrReceiver.Failure else {
                return XCTFail("Expected DroprrReceiver.Failure, got \(error)")
            }
            XCTAssertEqual(failure.status, 400)
        }

        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []
        XCTAssertTrue(remaining.isEmpty, "Truncated multipart upload must leave zero files, found: \(remaining)")
    }

    func testLoopbackClientStreamingMultipartUploadEndToEnd() async throws {
        let srcDir = tempRoot.appendingPathComponent("loop-src", isDirectory: true)
        let inbox = tempRoot.appendingPathComponent("loop-inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let emptyFile = srcDir.appendingPathComponent("empty.txt")
        try Data().write(to: emptyFile)

        let unicodeFile = srcDir.appendingPathComponent("résumé 2026.txt")
        let unicodeData = Data("Streaming over URLSession bound CFReadStream!".utf8)
        try unicodeData.write(to: unicodeFile)

        let largeFile = srcDir.appendingPathComponent("payload.bin")
        let largeData = Data((0..<350_000).map { UInt8(($0 * 31) & 0xFF) })
        try largeData.write(to: largeFile)

        let settings = DroprrSettings(testDefaults: testDefaults)
        settings.localNetwork = false
        let receiver = DroprrReceiver(settings: settings, inbox: inbox)

        let receivedExp = expectation(description: "received all 3 streamed files")
        receivedExp.expectedFulfillmentCount = 3
        let itemLock = NSLock()
        var receivedFiles: [String: Data] = [:]
        receiver.onItem = { item in
            if case .file(let url) = item.kind, let bytes = try? Data(contentsOf: url) {
                itemLock.withLock { receivedFiles[url.lastPathComponent] = bytes }
            }
            receivedExp.fulfill()
        }

        let readyExp = expectation(description: "HTTP listener ready")
        var didSignalReady = false
        var chosenPort = 0
        receiver.onStateChange = { state in
            if case .listening(let port) = state, !didSignalReady {
                didSignalReady = true
                chosenPort = port
                readyExp.fulfill()
            }
        }

        let startPort = Int.random(in: 41000...48000)
        try receiver.server.start(port: startPort)
        defer { receiver.stop() }
        await fulfillment(of: [readyExp], timeout: 5.0)

        let peer = Peer(name: "Loopback", host: "127.0.0.1", port: chosenPort, token: settings.token)
        let client = DroprrClient(peer: peer)
        var lastProgress = 0.0
        try await client.send(files: [emptyFile, unicodeFile, largeFile]) { fraction in
            lastProgress = max(lastProgress, fraction)
        }

        await fulfillment(of: [receivedExp], timeout: 5.0)
        XCTAssertGreaterThan(lastProgress, 0.0)
        let snapshot = itemLock.withLock { receivedFiles }
        XCTAssertEqual(snapshot["empty.txt"], Data())
        XCTAssertEqual(snapshot["résumé 2026.txt"], unicodeData)
        XCTAssertEqual(snapshot["payload.bin"], largeData)
    }

    // MARK: - 2.3 Outbound Tailnet Resolution & Request Hardening

    func testTailnetHostResolutionValidatesLoopbackAndTailscaleRanges() {
        XCTAssertEqual(DroprrClient.resolveTailnetHostSync("127.0.0.1"), "127.0.0.1")
        XCTAssertEqual(DroprrClient.resolveTailnetHostSync("100.64.0.1"), "100.64.0.1")
        XCTAssertEqual(DroprrClient.resolveTailnetHostSync("100.100.50.25"), "100.100.50.25")
        XCTAssertEqual(DroprrClient.resolveTailnetHostSync("100.127.255.255"), "100.127.255.255")
        XCTAssertEqual(DroprrClient.resolveTailnetHostSync("::1"), "[::1]")
        XCTAssertEqual(DroprrClient.resolveTailnetHostSync("[fd7a:115c:a1e0::1]"), "[fd7a:115c:a1e0::1]")

        // Outside 100.64.0.0/10, private LAN, link-local, and public internet IPs must be rejected for plain HTTP.
        XCTAssertNil(DroprrClient.resolveTailnetHostSync("100.63.255.255"))
        XCTAssertNil(DroprrClient.resolveTailnetHostSync("100.128.0.0"))
        XCTAssertNil(DroprrClient.resolveTailnetHostSync("192.168.1.10"))
        XCTAssertNil(DroprrClient.resolveTailnetHostSync("10.0.0.5"))
        XCTAssertNil(DroprrClient.resolveTailnetHostSync("172.16.0.1"))
        XCTAssertNil(DroprrClient.resolveTailnetHostSync("8.8.8.8"))
        XCTAssertNil(DroprrClient.resolveTailnetHostSync("fd00::1"))
        XCTAssertNil(DroprrClient.resolveTailnetHostSync("fe80::1"))

        let badClient = DroprrClient(peer: Peer(name: "LANBox", host: "192.168.1.25", port: 53318, token: "secret"))
        XCTAssertThrowsError(try badClient.makeRequest(path: "/ping", method: "GET"))

        let okClient = DroprrClient(peer: Peer(name: "TailBox", host: "100.64.1.2", port: 53318, token: "secret"))
        let req = try? okClient.makeRequest(path: "/ping", method: "GET")
        XCTAssertEqual(req?.url?.absoluteString, "http://100.64.1.2:53318/ping")
        XCTAssertEqual(req?.value(forHTTPHeaderField: "Host"), "100.64.1.2:53318")
    }

    // MARK: - 2.4 Local API Sensitive Path Blocking

    func testLocalApiBlocksSensitivePathsAndSymlinksWhileAllowingSafeAndTempFiles() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("\(home)/.ssh/id_ed25519"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("\(home)/project/.env"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("\(home)/certs/server.pem"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("\(home)/certs/private.KEY"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("\(home)/certs/bundle.p12"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("\(home)/certs/vault.kdbx"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("\(home)/Library/Application Support/Droprr/local-api.json"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("\(home)/Library/Keychains/login.keychain-db"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("/etc/passwd"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("/private/etc/hosts"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("/System/Library/CoreServices/SystemVersion.plist"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("/private/var/db/dslocal"))
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath("/var/log/system.log"))

        // Normal file in FileManager.default.temporaryDirectory (used by MCP send_file_content) must be allowed.
        let mcpDir = FileManager.default.temporaryDirectory.appendingPathComponent("droprr-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mcpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: mcpDir) }
        let mcpFile = mcpDir.appendingPathComponent("shopping-list.md")
        try Data("- Milk\n".utf8).write(to: mcpFile)
        XCTAssertNil(DroprrReceiver.isBlockedLocalPath(mcpFile.path))

        // A symlink in /tmp pointing to a dotfile or secret file must be rejected via symlink resolution.
        let hiddenDir = tempRoot.appendingPathComponent(".secret", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        let secretTarget = hiddenDir.appendingPathComponent("config.txt")
        try Data("top-secret".utf8).write(to: secretTarget)
        let innocentSymlink = tempRoot.appendingPathComponent("innocent.txt")
        try FileManager.default.createSymbolicLink(at: innocentSymlink, withDestinationURL: secretTarget)
        XCTAssertNotNil(DroprrReceiver.isBlockedLocalPath(innocentSymlink.path))

        let peer = Peer(name: "iPhone", host: "", platform: "ios")
        let badBody = try JSONSerialization.data(withJSONObject: ["to": "iPhone", "files": [innocentSymlink.path]])
        switch DroprrReceiver.parseLocalApiSend(badBody, peers: [peer]) {
        case .success:
            XCTFail("Expected symlink to hidden file to be blocked")
        case .failure(let err):
            XCTAssertEqual(err.status, 403)
        }

        let okBody = try JSONSerialization.data(withJSONObject: ["to": "iPhone", "files": [mcpFile.path]])
        if case .failure(let err) = DroprrReceiver.parseLocalApiSend(okBody, peers: [peer]) {
            XCTFail("Expected temp MCP file to succeed, got \(err.status): \(err.message)")
        }
    }

    // MARK: - 2.6 & 4.4 Strike Buckets, Pending Pair Sessions & Port Validation

    func testStrikeBucketGroupsIPv6PrefixesAndPreventsRotationBypass() {
        XCTAssertEqual(DroprrReceiver.strikeBucket("192.168.1.42"), "192.168.1.42")
        XCTAssertEqual(DroprrReceiver.strikeBucket("::ffff:192.168.1.42"), "192.168.1.42")
        XCTAssertEqual(DroprrReceiver.strikeBucket("fe80::1a2b:3c4d%en0"), "fe80::/10")
        XCTAssertEqual(DroprrReceiver.strikeBucket("fe80::9999:aaaa:bbbb:cccc"), "fe80::/10")
        XCTAssertEqual(DroprrReceiver.strikeBucket("fd12:3456:789a:b:1111:2222:3333:4444"),
                       "fd12:3456:789a:000b::/64")
        XCTAssertEqual(DroprrReceiver.strikeBucket("fd12:3456:789a:000b:aaaa:bbbb:cccc:dddd"),
                       "fd12:3456:789a:000b::/64")

        let settings = DroprrSettings(testDefaults: testDefaults)
        let receiver = DroprrReceiver(settings: settings, inbox: tempRoot)
        receiver.strike("fd12:1:2:3::1")
        receiver.strike("fd12:1:2:3::2")
        XCTAssertFalse(receiver.isBlocked("fd12:1:2:3::3"))
        receiver.strike("fd12:1:2:3::3")
        XCTAssertTrue(receiver.isBlocked("fd12:1:2:3::9999"), "Rotating IID within the same /64 must share strikes")
        XCTAssertFalse(receiver.isBlocked("fd12:1:2:4::1"), "Different /64 must not be blocked")
    }

    func testPendingPairSessionPerBucketQuotaPreventsSinglePeerLockout() async throws {
        let settings = DroprrSettings(testDefaults: testDefaults, loadIdentity: true)
        let receiver = DroprrReceiver(settings: settings, inbox: tempRoot)
        receiver.onPair = { _ in }
        receiver.onPairRequest = { _ in false }

        func makePairReq(from host: String) throws -> HTTPServer.Request {
            let nonce = Data(repeating: 0x42, count: 32)
            let commit = Data(SHA256.hash(data: nonce)).map { String(format: "%02x", $0) }.joined()
            let fp = String(repeating: "a", count: 64)
            let body = try JSONSerialization.data(withJSONObject: [
                "id": String(repeating: "b", count: 26),
                "name": "Test Phone",
                "platform": "ios",
                "commit": commit,
                "fp": fp,
            ])
            let file = tempRoot.appendingPathComponent("req-\(UUID().uuidString).json")
            try body.write(to: file)
            return HTTPServer.Request(method: "POST", path: "/pair/request",
                                      headers: ["content-type": "application/json"],
                                      bodyFile: file, remoteHost: host, secure: true, clientFingerprint: fp)
        }

        let r1 = await receiver.handlePairRequest(try makePairReq(from: "192.168.1.10"))
        let r2 = await receiver.handlePairRequest(try makePairReq(from: "192.168.1.10"))
        let r3 = await receiver.handlePairRequest(try makePairReq(from: "192.168.1.10"))
        let other = await receiver.handlePairRequest(try makePairReq(from: "192.168.1.20"))

        XCTAssertEqual(r1.status, 200)
        XCTAssertEqual(r2.status, 200)
        XCTAssertEqual(r3.status, 429, "Same bucket must be capped at 2 open unconfirmed sessions")
        XCTAssertEqual(other.status, 200, "Another device must still be able to start pairing")
    }

    func testPortAndTlsPortValidation() throws {
        if case .failure = DroprrReceiver.validatedPort(nil) { XCTFail("nil should succeed") }
        if case .failure = DroprrReceiver.validatedPort(NSNull()) { XCTFail("NSNull should succeed") }
        XCTAssertEqual(try DroprrReceiver.validatedPort(1).get(), 1)
        XCTAssertEqual(try DroprrReceiver.validatedPort(53318).get(), 53318)
        XCTAssertEqual(try DroprrReceiver.validatedPort(65535).get(), 65535)

        for invalid: Any in [0, -1, 65536, 100_000, true, false, "53318", 53318.5] {
            switch DroprrReceiver.validatedPort(invalid) {
            case .success(let val):
                XCTFail("Expected \(invalid) to fail validation, got \(String(describing: val))")
            case .failure(let err):
                XCTAssertEqual(err.status, 400)
                XCTAssertEqual(err.message, "bad port")
            }
        }

        let settings = DroprrSettings(testDefaults: testDefaults)
        let receiver = DroprrReceiver(settings: settings, inbox: tempRoot)
        for badField in [["port": 0], ["port": 70000], ["tlsPort": 0], ["tlsPort": 99999]] {
            var payload: [String: Any] = ["name": "Mac", "platform": "macos", "host": "100.64.0.5"]
            payload.merge(badField) { _, new in new }
            let file = tempRoot.appendingPathComponent("pair-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: payload).write(to: file)
            let req = HTTPServer.Request(method: "POST", path: "/pair",
                                         headers: ["content-type": "application/json"], bodyFile: file)
            let resp = receiver.handlePair(req) { _ in XCTFail("onPair must not be called on bad port") }
            XCTAssertEqual(resp.status, 400)
        }
    }

    // MARK: - 2.2, 2.7c, 4.2, 4.3 PeerBook, Cert-Bound Auth, Browser Flag & Cross-Process Sync

    func testPeerBookMergingRepairUsesOutboxAndCrossProcessReload() {
        let appSettings = DroprrSettings(testDefaults: testDefaults)
        let extSettings = DroprrSettings(testDefaults: testDefaults)

        let devID = String(repeating: "c", count: 26)
        let fp1 = String(repeating: "1", count: 64)
        let fp2 = String(repeating: "2", count: 64)

        // Added over Tailscale first, then paired over Wi-Fi with the same deviceID -> merged into one peer.
        let idA = appSettings.applyPairing(PairRequest(
            name: "Work Mac", platform: "macos", host: "100.64.0.9", port: 53318,
            token: "tok-v1", acceptToken: "acc-v1", deviceID: devID, fingerprint: nil, target: .match
        ))
        _ = appSettings.applyPairing(PairRequest(
            name: "Work Mac", platform: "macos", host: "", port: 53318,
            token: "tok-v2", acceptToken: "acc-v2", deviceID: devID, fingerprint: fp1,
            tlsPort: 53319, lan: ["192.168.1.50:53319"], target: .match
        ))
        XCTAssertEqual(appSettings.peers.count, 1)
        XCTAssertEqual(appSettings.peers[0].id, idA)
        XCTAssertEqual(appSettings.peers[0].host, "100.64.0.9")
        XCTAssertEqual(appSettings.peers[0].token, "tok-v2")
        XCTAssertEqual(appSettings.peers[0].fingerprint, fp1)
        XCTAssertFalse(appSettings.peers[0].usesOutbox)

        // Repairing replaces the pinned fingerprint and tokens in place.
        let repairID = appSettings.repairablePeer(deviceID: devID, fingerprint: fp2, isPhone: false)
        XCTAssertEqual(repairID, idA)
        _ = appSettings.applyPairing(PairRequest(
            name: "Work Mac", platform: "macos", host: "", port: 53318,
            token: "tok-v3", acceptToken: "acc-v3", deviceID: devID, fingerprint: fp2, target: .repair(idA)
        ))
        XCTAssertEqual(appSettings.peers.count, 1)
        XCTAssertEqual(appSettings.peers[0].fingerprint, fp2)

        // Add phone and browser peers to verify usesOutbox and cross-process reloadIfNeeded().
        var browser = Peer(name: "Safari", host: "", platform: "web", acceptToken: "web-acc")
        browser.deviceID = String(repeating: "w", count: 22)
        let phone = Peer(name: "My iPhone", host: "", platform: "ios")
        appSettings.peers.append(contentsOf: [browser, phone])
        appSettings.lastPeerID = browser.id

        XCTAssertTrue(browser.usesOutbox)
        XCTAssertTrue(phone.usesOutbox)

        extSettings.reloadIfNeeded()
        XCTAssertEqual(extSettings.peers.count, 3)
        XCTAssertEqual(extSettings.lastPeerID, browser.id)
        XCTAssertEqual(extSettings.peers.first(where: { $0.id == idA })?.token, "tok-v3")
    }

    func testHttpsDeviceTokenRequiresMatchingClientCertificateAndMarksBrowserItems() async throws {
        let settings = DroprrSettings(testDefaults: testDefaults)
        let pinnedFP = String(repeating: "d", count: 64)
        let wrongFP = String(repeating: "e", count: 64)

        var macPeer = Peer(name: "Studio", host: "100.64.0.2", platform: "macos",
                           token: "send-tok", acceptToken: "mac-accept-tok")
        macPeer.fingerprint = pinnedFP
        let webPeer = Peer(name: "Chrome", host: "", platform: "web", acceptToken: "web-accept-tok")
        settings.peers = [macPeer, webPeer]

        let inbox = tempRoot.appendingPathComponent("inbox-auth", isDirectory: true)
        let receiver = DroprrReceiver(settings: settings, inbox: inbox)

        // HTTPS with wrong or missing client cert must reject a pinned peer's Bearer token (401).
        let stolenReq = HTTPServer.Request(method: "GET", path: "/ping",
                                           headers: ["authorization": "Bearer mac-accept-tok"],
                                           secure: true, browserPort: false, clientFingerprint: wrongFP)
        XCTAssertNil(receiver.authorization(stolenReq))
        XCTAssertEqual(receiver.precheck(stolenReq)?.status, 401)

        // HTTPS with matching pinned client cert succeeds.
        let validHttpsReq = HTTPServer.Request(method: "GET", path: "/ping",
                                               headers: ["authorization": "Bearer mac-accept-tok"],
                                               secure: true, browserPort: false, clientFingerprint: pinnedFP)
        XCTAssertEqual(receiver.authorization(validHttpsReq), .device(macPeer.id))

        // Plain HTTP over Tailscale (secure == false) still authorizes with the device token.
        let tailnetReq = HTTPServer.Request(method: "GET", path: "/ping",
                                            headers: ["authorization": "Bearer mac-accept-tok"],
                                            secure: false, browserPort: false, clientFingerprint: nil)
        XCTAssertEqual(receiver.authorization(tailnetReq), .device(macPeer.id))

        // POST /send authenticated with a browser token sets ReceivedItem.fromBrowser = true.
        let exp = expectation(description: "received browser item")
        var receivedItems: [ReceivedItem] = []
        receiver.onItem = { item in
            receivedItems.append(item)
            exp.fulfill()
        }
        let bodyFile = tempRoot.appendingPathComponent("browser-msg.json")
        try JSONSerialization.data(withJSONObject: ["type": "text", "content": "hello from web"]).write(to: bodyFile)
        let browserSend = HTTPServer.Request(method: "POST", path: "/send",
                                             headers: ["authorization": "Bearer web-accept-tok",
                                                       "content-type": "application/json"],
                                             bodyFile: bodyFile, remoteHost: "127.0.0.1", secure: false)
        let resp = await receiver.handle(browserSend)
        XCTAssertEqual(resp.status, 200)
        await fulfillment(of: [exp], timeout: 2.0)
        XCTAssertEqual(receivedItems.count, 1)
        XCTAssertTrue(receivedItems[0].fromBrowser)
    }
}
