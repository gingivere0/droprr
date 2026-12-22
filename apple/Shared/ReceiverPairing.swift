import CoreFoundation
import CryptoKit
import Foundation
import Network

// Pairing (docs/PROTOCOL.md): POST /pair, and LAN pairing v2 (POST /pair/request, POST /pair/confirm).
extension DroprrReceiver {
    /// POST /pair: a device that scanned this device's code (or a computer pairing with it) introduces itself.
    /// This device mints a device token for it and keeps the token the caller minted, if any.
    func handlePair(_ request: HTTPServer.Request, onPair: (PairRequest) -> Void) -> HTTPServer.Response {
        guard let body = request.bodyFile, let data = try? Data(contentsOf: body),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .json(400, ["ok": false, "error": "expected a JSON body"])
        }
        guard let name = (json["name"] as? String).map(PairRequest.displayName), !name.isEmpty else {
            return .json(400, ["ok": false, "error": "missing name"])
        }
        guard let platform = (json["platform"] as? String)?.lowercased(), ["ios", "macos", "windows"].contains(platform) else {
            return .json(400, ["ok": false, "error": "platform must be ios, macos or windows"])
        }
        var host = (json["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if platform != "ios" && host.isEmpty {
            return .json(400, ["ok": false, "error": "computers must send host"])
        }
        // Plain HTTP only ever goes to Tailscale, so only keep a Tailscale host.
        if !PairingInfo.isTailscaleHost(host) { host = "" }
        let port: Int
        switch Self.validatedPort(json["port"]) {
        case .success(let value): port = value ?? DroprrDefaults.port
        case .failure(let err): return .json(err.status, ["ok": false, "error": err.message])
        }
        let tlsPort: Int?
        switch Self.validatedPort(json["tlsPort"]) {
        case .success(let value): tlsPort = value
        case .failure(let err): return .json(err.status, ["ok": false, "error": err.message])
        }
        // With the join secret, like LAN pairing: a new peer, or the same device pairing again (below).
        let joined = isJoin(request)
        let deviceID = Self.deviceID(json["id"])
        let fingerprint = request.clientFingerprint ?? Self.fingerprint(json["fp"])
        // Pairing again just works (docs/PROTOCOL.md, "Pairing rules"): the open code is the authorization, so a
        // peer of the same kind with the caller's id or certificate gets fresh tokens and the caller's current id
        // and pin. A match of another kind (or a browser) is left alone and the caller is added as a new peer.
        var repairID: UUID?
        if joined {
            repairID = DispatchQueue.main.sync {
                settings.repairablePeer(deviceID: deviceID, fingerprint: fingerprint, isPhone: platform == "ios")
            }
        }
        let callerToken = (json["token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let minted = DroprrSettings.generateToken()
        // Store before answering, so the caller's very next request with the new token is accepted.
        // Protocol 2 phones also mint a token, for direct sends while Droprr is open on them.
        let target: PairTarget
        if let repairID {
            target = .repair(repairID)
        } else if case .device(let id) = authorization(request) {
            target = .update(id)
        } else {
            target = joined ? .new : .match
        }
        let pair = PairRequest(name: name, platform: platform, host: host, port: port,
                               token: callerToken, acceptToken: minted,
                               deviceID: deviceID, fingerprint: fingerprint,
                               tlsPort: tlsPort, lan: json["lan"] as? [String], target: target)
        DispatchQueue.main.sync { onPair(pair) }
        return .json(200, responseFields(token: minted))
    }

    // MARK: - LAN pairing v2 (POST /pair/request, POST /pair/confirm)

    /// An open pairing: the requester's commitment and certificate, and this device's nonce.
    struct PairSession {
        var id: String
        var bucket: String
        var requesterID: String
        var name: String
        var platform: String
        var commit: Data
        var clientFingerprint: String
        var nonceS: Data
        var created: Date
    }

    /// Validates an optional JSON port or tlsPort field: nil/NSNull returns nil; otherwise must be an Int in 1...65535.
    static func validatedPort(_ raw: Any?) -> Result<Int?, Failure> {
        guard let raw, !(raw is NSNull) else { return .success(nil) }
        if let num = raw as? NSNumber {
            guard CFGetTypeID(num) != CFBooleanGetTypeID() else {
                return .failure(Failure(400, "bad port"))
            }
            let doubleVal = num.doubleValue
            guard doubleVal.isFinite, doubleVal == doubleVal.rounded(.towardZero),
                  doubleVal >= 1, doubleVal <= 65535 else {
                return .failure(Failure(400, "bad port"))
            }
            let intVal = num.intValue
            guard (1...65535).contains(intVal) else {
                return .failure(Failure(400, "bad port"))
            }
            return .success(intVal)
        }
        return .failure(Failure(400, "bad port"))
    }

    /// Normalizes a client address for pairing rate-limiting and pending session quotas:
    /// IPv4 exact, link-local IPv6 -> "fe80::/10", other IPv6 -> normalized /64 prefix (first 4 hextets).
    static func strikeBucket(_ address: String) -> String {
        let clean = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]").union(.whitespacesAndNewlines))
            .split(separator: "%").first.map(String.init) ?? ""
        guard !clean.isEmpty else { return "" }
        var v4 = in_addr()
        if inet_pton(AF_INET, clean, &v4) == 1 {
            let b = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            return "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, clean, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 {
                return "::1"
            }
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
                return "\(b[12]).\(b[13]).\(b[14]).\(b[15])"
            }
            if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 {
                return "fe80::/10"
            }
            let h0 = UInt16(b[0]) << 8 | UInt16(b[1])
            let h1 = UInt16(b[2]) << 8 | UInt16(b[3])
            let h2 = UInt16(b[4]) << 8 | UInt16(b[5])
            let h3 = UInt16(b[6]) << 8 | UInt16(b[7])
            return String(format: "%04x:%04x:%04x:%04x::/64", h0, h1, h2, h3)
        }
        return clean.lowercased()
    }

    /// A protocol device id: 26 lowercase base32 characters.
    static func deviceID(_ value: Any?) -> String? {
        guard let text = (value as? String)?.lowercased(), text.count == 26,
              text.allSatisfy({ ("a"..."z").contains($0) || ("2"..."7").contains($0) }) else { return nil }
        return text
    }

    static func fingerprint(_ value: Any?) -> String? {
        guard let text = (value as? String)?.lowercased(), text.count == 64, text.allSatisfy(\.isHexDigit) else { return nil }
        return text
    }

    /// The six digits both devices show: SHA-256 of "fpLow:fpHigh:nonceR:nonceS" (lowercase hex),
    /// first 4 bytes as a big-endian integer, modulo 1,000,000.
    static func pairingCode(fpA: String, fpB: String, nonceR: Data, nonceS: Data) -> String {
        let fps = [fpA.lowercased(), fpB.lowercased()].sorted()
        let text = "\(fps[0]):\(fps[1]):\(nonceR.hexString):\(nonceS.hexString)"
        let digest = Array(SHA256.hash(data: Data(text.utf8)))
        let value = UInt32(digest[0]) << 24 | UInt32(digest[1]) << 16 | UInt32(digest[2]) << 8 | UInt32(digest[3])
        return String(format: "%06u", value % 1_000_000)
    }

    func readJSON(_ request: HTTPServer.Request) -> [String: Any]? {
        guard let body = request.bodyFile, let data = try? Data(contentsOf: body) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Three declines, timeouts or wrong reveals from one address bucket within 10 minutes: 429 for 10 minutes.
    func isBlocked(_ address: String) -> Bool {
        let bucket = Self.strikeBucket(address)
        return pairLock.withLock {
            let now = Date()
            pairStrikes[bucket] = pairStrikes[bucket]?.filter { now.timeIntervalSince($0) < 600 }
            return (pairStrikes[bucket]?.count ?? 0) >= 3
        }
    }

    func strike(_ address: String) {
        let bucket = Self.strikeBucket(address)
        pairLock.withLock { pairStrikes[bucket, default: []].append(Date()) }
    }

    /// Step 1: the requester commits to its nonce; this device answers with its own right away.
    func handlePairRequest(_ request: HTTPServer.Request) async -> HTTPServer.Response {
        guard onPairRequest != nil, onPair != nil, settings.identity != nil else { return .json(404, ["ok": false, "error": "not found"]) }
        let address = request.remoteHost ?? ""
        guard let clientFP = request.clientFingerprint else {
            return .json(400, ["ok": false, "error": "a client certificate is required"])
        }
        guard let json = readJSON(request),
              let id = Self.deviceID(json["id"]),
              let name = (json["name"] as? String).map(PairRequest.displayName), !name.isEmpty,
              let platform = (json["platform"] as? String)?.lowercased(), ["ios", "macos", "windows"].contains(platform),
              let commitHex = (json["commit"] as? String)?.lowercased(), let commit = Data(hex: commitHex), commit.count == 32 else {
            return .json(400, ["ok": false, "error": "expected id, name, platform and commit"])
        }
        if let bodyFP = json["fp"] { guard Self.fingerprint(bodyFP) == clientFP else {
            return .json(400, ["ok": false, "error": "fp doesn't match the client certificate"])
        } }
        if isBlocked(address) { return .json(429, ["ok": false, "error": "try again later"]) }

        let bucket = Self.strikeBucket(address)
        var nonceS = Data(count: 32)
        _ = nonceS.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        let now = Date()
        let session = PairSession(id: UUID().uuidString.lowercased(), bucket: bucket, requesterID: id, name: name,
                                  platform: platform, commit: commit, clientFingerprint: clientFP,
                                  nonceS: nonceS, created: now)
        let opened: Bool = pairLock.withLock {
            pairSessions = pairSessions.filter { now.timeIntervalSince($0.value.created) < 30 }
            if pairPrompting { return false }
            if pairSessions.values.filter({ $0.bucket == bucket }).count >= 2 { return false }
            if pairSessions.count >= 8, let oldest = pairSessions.min(by: { $0.value.created < $1.value.created })?.key {
                pairSessions.removeValue(forKey: oldest)
            }
            pairSessions[session.id] = session
            return true
        }
        guard opened else { return .json(429, ["ok": false, "error": "another pairing is in progress"]) }
        return .json(200, ["ok": true, "session": session.id, "nonce": nonceS.hexString])
    }

    /// Step 2: the requester reveals its nonce; check it, ask the person, and pair on Pair.
    func handlePairConfirm(_ request: HTTPServer.Request) async -> HTTPServer.Response {
        guard let ask = onPairRequest, let onPair, let ownFP = settings.identity?.fingerprint else {
            return .json(404, ["ok": false, "error": "not found"])
        }
        let address = request.remoteHost ?? ""
        if isBlocked(address) { return .json(429, ["ok": false, "error": "try again later"]) }
        let notFound = HTTPServer.Response.json(404, ["ok": false, "error": "no such pairing"])
        guard let clientFP = request.clientFingerprint, let json = readJSON(request),
              let sessionID = json["session"] as? String else { return notFound }
        // The open session, from the same certificate, not expired.
        let session: PairSession? = pairLock.withLock {
            let now = Date()
            pairSessions = pairSessions.filter { now.timeIntervalSince($0.value.created) < 30 }
            guard let open = pairSessions[sessionID], open.clientFingerprint == clientFP else { return nil }
            pairSessions.removeValue(forKey: sessionID)
            return open
        }
        guard let session else { return notFound }

        guard let nonceHex = (json["nonce"] as? String)?.lowercased(), let nonceR = Data(hex: nonceHex), nonceR.count == 32,
              Data(SHA256.hash(data: nonceR)) == session.commit else {
            strike(address)
            return .json(400, ["ok": false, "error": "the nonce doesn't match the commitment"])
        }
        let port: Int
        switch Self.validatedPort(json["port"]) {
        case .success(let value): port = value ?? DroprrDefaults.port
        case .failure(let err): return .json(err.status, ["ok": false, "error": err.message])
        }
        let tlsPort: Int?
        switch Self.validatedPort(json["tlsPort"]) {
        case .success(let value): tlsPort = value
        case .failure(let err): return .json(err.status, ["ok": false, "error": err.message])
        }

        let canPrompt: Bool = pairLock.withLock {
            guard !pairPrompting else { return false }
            pairPrompting = true
            return true
        }
        guard canPrompt else { return .json(429, ["ok": false, "error": "another pairing is in progress"]) }
        defer { pairLock.withLock { pairPrompting = false } }

        let code = Self.pairingCode(fpA: ownFP, fpB: session.clientFingerprint, nonceR: nonceR, nonceS: session.nonceS)
        let question = LANPairRequest(name: session.name, platform: session.platform, code: code)
        let answer: Bool? = await withTaskGroup(of: Bool?.self) { group in
            group.addTask { @MainActor in await ask(question) }
            group.addTask {
                try? await Task.sleep(for: .seconds(60))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard answer == true else {
            strike(address)
            return answer == nil ? .json(408, ["ok": false, "error": "timed out"]) : .json(403, ["ok": false, "error": "declined"])
        }
        let minted = DroprrSettings.generateToken()
        let host = (json["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var pair = PairRequest(name: session.name, platform: session.platform,
                               host: PairingInfo.isTailscaleHost(host) ? host : "",
                               port: port, token: (json["token"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                               acceptToken: minted, deviceID: session.requesterID, fingerprint: session.clientFingerprint,
                               tlsPort: tlsPort, lan: json["lan"] as? [String], target: .new)
        // Pairing again (the person just confirmed the code): a peer of the same kind with this id or certificate gets
        // the fresh tokens and the caller's current id and pin, instead of a second entry.
        let existing = await MainActor.run { [settings] in
            settings.repairablePeer(deviceID: session.requesterID, fingerprint: session.clientFingerprint,
                                    isPhone: session.platform == "ios")
        }
        if let existing { pair.target = .repair(existing) }
        let confirmed = pair
        await MainActor.run { onPair(confirmed) }
        return .json(200, responseFields(token: minted))
    }
}
