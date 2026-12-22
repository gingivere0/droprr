import Foundation
import Observation

enum DroprrDefaults {
    static let port = 53318
    static let version = "0.3.3"
}

/// Another device running Droprr, addressed by its Tailscale (MagicDNS) name or 100.x address.
struct Peer: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var port: Int = DroprrDefaults.port
    /// "windows", "macos" or "ios", learned from /ping or set by hand. Sends to "ios" peers are queued.
    var platform: String?
    /// The name the device reports in /ping, which it also uses for /inbox?for=.
    var remoteName: String?
    /// The token this device sends to that peer (from pairing or entered by hand). Stored in the Keychain.
    /// Without one the peer is "not paired" and can't be sent to; this device's main token is never sent.
    var token: String?
    /// The device token this device minted for that peer in POST /pair and accepts from it. Keychain too.
    var acceptToken: String?

    // Protocol 2 (local network). All optional so older saved peers still decode.
    /// The peer's stable device id (from pairing, /ping or discovery).
    var deviceID: String?
    /// The pinned SHA-256 fingerprint of the peer's certificate; required for any LAN connection.
    var fingerprint: String?
    /// The peer's HTTPS port (its HTTP port + 1 unless it says otherwise).
    var tlsPort: Int?
    /// Its last known LAN addresses ("host:port" for HTTPS) and when discovery last saw them.
    var lan: [String]?
    var lanSeen: Date?
    /// "lan" or "tailscale": how the last send reached it.
    var lastPath: String?
    /// For a device reached over WebRTC (platform "web"): "ios" when it's an iPhone rather than a browser.
    var deviceKind: String?

    var isPaired: Bool { usesOutbox || !(token ?? "").isEmpty }

    /// A phone browser signed in through Browser access (platform "web"): queue-only, like a closed iPhone app.
    var isBrowser: Bool { platform == "web" }

    /// Devices that collect queued items from a computer's outbox (phones and browsers).
    var usesOutbox: Bool { isPhone || isBrowser }

    var isPhone: Bool {
        get { platform == "ios" }
        set { platform = newValue ? "ios" : (platform == "ios" ? nil : platform) }
    }

    func matches(deviceName: String) -> Bool {
        [name, remoteName].contains { $0?.caseInsensitiveCompare(deviceName) == .orderedSame }
    }

    var baseURL: URL? {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { return nil }
        let bracketed = h.contains(":") && !h.hasPrefix("[") ? "[\(h)]" : h
        return URL(string: "http://\(bracketed):\(port)")
    }

    /// What Settings shows under the name: the Tailscale address, or the Wi-Fi one for a device paired over the LAN.
    var addressLine: String {
        if !host.trimmingCharacters(in: .whitespaces).isEmpty { return "\(host):\(port)" }
        if let first = lan?.first { return "Wi-Fi · \(first)" }
        return "Wi-Fi"
    }

    /// HTTPS addresses to try first: with a pin and either an address seen in the last 2 minutes, or a Wi-Fi-only peer.
    var lanURLs: [URL] {
        guard DroprrSettings.shared.localNetwork, fingerprint != nil, let lan else { return [] }
        let fresh = lanSeen.map { Date().timeIntervalSince($0) < 120 } ?? false
        guard fresh || baseURL == nil else { return [] }
        return lan.compactMap { URL(string: "https://\($0)") }
    }
}

/// Local, per-device settings. Never committed. Names, ports and peers live in UserDefaults
/// (the shared app group so the share extensions can read them); every token lives in the Keychain.
@Observable
final class DroprrSettings {
    static let shared = DroprrSettings()

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let tokens: TokenStore
    @ObservationIgnored private let authLock = NSLock()
    @ObservationIgnored private var authSnapshot = AuthSnapshot()
    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private var loadedRevision = 0

    /// This device's main token: in its pairing QR code and accepted from anyone who has it (e.g. Shortcuts).
    var token: String {
        didSet {
            guard !isLoading else { refreshAuth(); return }
            tokens.set(token, for: "main")
            refreshAuth()
            bumpRevision()
        }
    }
    var deviceName: String {
        didSet {
            guard !isLoading else { return }
            defaults.set(deviceName, forKey: "deviceName")
            bumpRevision()
        }
    }
    /// 1024–65534, so the HTTPS port (port + 1) always fits.
    var port: Int {
        didSet {
            if !(1024...65534).contains(port) { port = min(max(port, 1024), 65534); return }
            guard !isLoading else { return }
            defaults.set(port, forKey: "port")
            bumpRevision()
        }
    }
    var peers: [Peer] {
        didSet {
            guard !isLoading else { refreshAuth(); return }
            savePeers(old: oldValue)
            bumpRevision()
        }
    }
    var lastPeerID: UUID? {
        didSet {
            guard !isLoading else { return }
            defaults.set(lastPeerID?.uuidString, forKey: "lastPeerID")
            bumpRevision()
        }
    }
    /// Copy every received item (text, links, images and files) to the clipboard. Off by default.
    var autoCopy: Bool {
        didSet {
            guard !isLoading else { return }
            defaults.set(autoCopy, forKey: "autoCopy")
            bumpRevision()
        }
    }
    /// The Bento color theme's ID (see ThemePalette). Sage by default.
    var theme: String {
        didSet {
            guard !isLoading else { return }
            defaults.set(theme, forKey: "theme")
            bumpRevision()
        }
    }
    /// The app icon's color (a ThemePalette ID): the home-screen icon on iPhone and the menu bar icon on the Mac.
    /// Chosen apart from the color theme, so changing colors never changes the icon.
    var appIcon: String {
        didSet {
            guard !isLoading else { return }
            defaults.set(appIcon, forKey: "appIcon")
            bumpRevision()
        }
    }
    /// The window style (see LookStyle). Atelier by default.
    var style: String {
        didSet {
            guard !isLoading else { return }
            defaults.set(style, forKey: "style")
            bumpRevision()
        }
    }
    /// Mac: copy received text and links to the clipboard. On by default.
    var copyTextAndLinks: Bool {
        didSet {
            guard !isLoading else { return }
            defaults.set(copyTextAndLinks, forKey: "copyTextAndLinks")
            bumpRevision()
        }
    }
    /// Mac: the folder received files are saved to, as a path. Empty means Downloads › Droprr (the default).
    var saveFolder: String {
        didSet {
            guard !isLoading else { return }
            defaults.set(saveFolder, forKey: "saveFolder")
            bumpRevision()
        }
    }
    /// "system", "light" or "dark" (Light by default). Spatial is always dark regardless.
    var colorMode: String {
        didSet {
            guard !isLoading else { return }
            defaults.set(colorMode, forKey: "colorMode")
            bumpRevision()
        }
    }
    /// Not saved: a device whose token Settings should open for editing ("Missing Token").
    var tokenRequest: UUID?
    /// Protocol 2: listen on the HTTPS port, advertise and browse with Bonjour, and send over Wi-Fi. On by default.
    var localNetwork: Bool {
        didSet {
            guard !isLoading else { return }
            defaults.set(localNetwork, forKey: "localNetwork")
            bumpRevision()
        }
    }
    /// This device's stable id: 16 random bytes, lowercase base32 without padding. Made once.
    @ObservationIgnored private(set) var deviceID = ""
    /// This device's certificate and key for HTTPS, made on first use.
    /// Made once at launch (never lazily from several request threads at once, which minted several).
    @ObservationIgnored private(set) var identity: DeviceIdentity?
    var tlsPort: Int { port + 1 }
    /// Whether the HTTPS listener is running right now (set by the receiver).
    @ObservationIgnored var secureListening = false

    /// Browser access over the internet: 32 random bytes (base64url), made once and kept with the tokens.
    /// The relay room is base64url(SHA-256(host key)).
    var browserHostKey: String {
        if let key = tokens.get("browser.hostkey"), !key.isEmpty { return key }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let key = Data(bytes).base64URL
        tokens.set(key, for: "browser.hostkey")
        return key
    }

    /// This device's protocol 2 fields for /pair requests (id, fp, tlsPort, lan).
    var ownIdentityFields: [String: Any] { identityFields(includeLAN: true) }

    /// tlsPort only while HTTPS is listening; LAN addresses for pairing, not for /ping.
    func identityFields(includeLAN: Bool) -> [String: Any] {
        var fields: [String: Any] = ["id": deviceID]
        if let fp = identity?.fingerprint { fields["fp"] = fp }
        if secureListening || DroprrSettings.platform == "ios" && localNetwork { fields["tlsPort"] = tlsPort }
        if includeLAN && localNetwork { fields["lan"] = LocalAddresses.lan(port: tlsPort) }
        return fields
    }

    /// Records what a peer said about itself in pairing or a Tailscale /ping. A pin is only set when
    /// there's none yet; replacing one takes pairing again (`replacePin`).
    func learn(_ peerID: UUID, deviceID: String?, fingerprint: String?, tlsPort: Int?, lan: [String]?,
               host: String? = nil, replacePin: Bool = false) {
        guard let i = peers.firstIndex(where: { $0.id == peerID }) else { return }
        var peer = peers[i]
        if let host, peer.host.isEmpty, PairingInfo.isTailscaleHost(host) { peer.host = host }
        // An id or certificate that already belongs to a different peer is never taken over: that would let one
        // paired device inherit another's tokens and pin.
        let others = peers.filter { $0.id != peerID }
        if let deviceID, !deviceID.isEmpty, !others.contains(where: { $0.deviceID == deviceID }),
           peer.deviceID == nil || replacePin { peer.deviceID = deviceID }
        if let fingerprint, fingerprint.count == 64, !others.contains(where: { $0.fingerprint == fingerprint.lowercased() }),
           replacePin || peer.fingerprint == nil { peer.fingerprint = fingerprint.lowercased() }
        if let tlsPort { peer.tlsPort = tlsPort }
        if let lan, !lan.isEmpty { peer.lan = lan; peer.lanSeen = Date() }
        if peer != peers[i] { peers[i] = peer }
        mergeDuplicates()
    }

    /// A name not yet used by another peer: "MacBook", then "MacBook (2)", "MacBook (3)"…
    func uniqueName(_ name: String) -> String {
        guard peers.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return name }
        var n = 2
        while peers.contains(where: { $0.name.caseInsensitiveCompare("\(name) (\(n))") == .orderedSame }) { n += 1 }
        return "\(name) (\(n))"
    }

    /// One device, one entry: peers that turn out to be the same device (same device id or same pinned
    /// fingerprint), say one added over Tailscale and one paired over Wi-Fi, become a
    /// single peer keeping both paths. The older entry's name and host stay; the newer pairing's tokens win,
    /// since that's the token the other device now accepts. Matches the Windows app.
    func mergeDuplicates() {
        func same(_ a: Peer, _ b: Peer) -> Bool {
            // Never merge two entries that each have their own, different identity.
            if let x = a.fingerprint, let y = b.fingerprint, x != y { return false }
            if let x = a.deviceID, let y = b.deviceID, x != y { return false }
            if let x = a.deviceID, x == b.deviceID { return true }
            if let x = a.fingerprint, x == b.fingerprint { return true }
            return false
        }
        var merged: [Peer] = []
        var changed = false
        for peer in peers {
            guard let k = merged.firstIndex(where: { same($0, peer) }) else {
                merged.append(peer)
                continue
            }
            changed = true
            var keep = merged[k]
            keep.deviceID = keep.deviceID ?? peer.deviceID
            if keep.host.trimmingCharacters(in: .whitespaces).isEmpty { keep.host = peer.host; keep.port = peer.port }
            if let token = peer.token, !token.isEmpty { keep.token = token }
            if let accept = peer.acceptToken, !accept.isEmpty { keep.acceptToken = accept }
            keep.fingerprint = peer.fingerprint ?? keep.fingerprint
            keep.tlsPort = peer.tlsPort ?? keep.tlsPort
            if let seen = peer.lanSeen, seen > (keep.lanSeen ?? .distantPast) { keep.lan = peer.lan; keep.lanSeen = seen }
            keep.platform = keep.platform ?? peer.platform
            keep.remoteName = keep.remoteName ?? peer.remoteName
            if lastPeerID == peer.id { lastPeerID = keep.id }
            merged[k] = keep
        }
        if changed { peers = merged }
    }

    convenience init() {
        let group = Bundle.main.object(forInfoDictionaryKey: "DroprrAppGroup") as? String
        let validGroup = group.flatMap { $0.isEmpty || $0.hasPrefix(".") ? nil : $0 }
        let suite = validGroup.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        let store = TokenStore(accessGroup: validGroup, fallback: suite)
        self.init(defaults: suite, tokens: store, migrateStandardDefaults: true, loadIdentity: true)
    }

    /// Hermetic settings backed by a dedicated UserDefaults suite (for unit tests).
    convenience init(testDefaults: UserDefaults, loadIdentity: Bool = false) {
        self.init(defaults: testDefaults,
                  tokens: TokenStore(accessGroup: nil, fallback: testDefaults, usingKeychain: false),
                  migrateStandardDefaults: false,
                  loadIdentity: loadIdentity)
    }

    init(defaults: UserDefaults, tokens: TokenStore, migrateStandardDefaults: Bool, loadIdentity: Bool) {
        self.defaults = defaults
        self.tokens = tokens
        // Earlier Mac builds kept settings in the app's own defaults; carry them into the shared group once.
        if migrateStandardDefaults, defaults !== UserDefaults.standard, defaults.string(forKey: "token") == nil,
           defaults.data(forKey: "peers") == nil, UserDefaults.standard.string(forKey: "token") != nil {
            for key in ["token", "deviceName", "port", "peers", "lastPeerID"] {
                if let value = UserDefaults.standard.object(forKey: key) { defaults.set(value, forKey: key) }
            }
        }

        #if DEBUG
        // Debug builds: DROPRR_SEED=<plist> preloads settings for simulator screenshots.
        if let seed = ProcessInfo.processInfo.environment["DROPRR_SEED"],
           let values = NSDictionary(contentsOfFile: seed) as? [String: Any] {
            for (key, value) in values {
                if key.hasPrefix("tokens."), let token = value as? String {
                    tokens.set(token, for: String(key.dropFirst("tokens.".count)))
                } else {
                    defaults.set(value, forKey: key)
                }
            }
        }
        #endif

        // Tokens: move any left in UserDefaults into the Keychain once, then delete them there.
        let legacyMain = defaults.string(forKey: "token")
        if let legacyMain, !legacyMain.isEmpty, tokens.get("main") == nil { tokens.set(legacyMain, for: "main") }
        var main = tokens.get("main") ?? ""
        // A fresh install gets its main token right away, so Pair a Phone can show a code (computers only;
        // the iPhone's default token is only for devices added by hand).
        if main.isEmpty, Self.platform != "ios", !tokens.hadReadError {
            main = Self.generateToken()
            tokens.set(main, for: "main")
        }
        token = main

        deviceName = defaults.string(forKey: "deviceName") ?? DroprrSettings.defaultDeviceName
        let storedPort = defaults.integer(forKey: "port")
        port = (1024...65534).contains(storedPort) ? storedPort : DroprrDefaults.port
        // One unreadable entry mustn't cost every other peer: decode them one by one.
        var loaded = (defaults.data(forKey: "peers").flatMap { try? JSONDecoder().decode([Lenient<Peer>].self, from: $0) })?
            .compactMap(\.value) ?? []
        for i in loaded.indices {
            let id = loaded[i].id.uuidString
            if let legacy = loaded[i].token, !legacy.isEmpty, tokens.get("send." + id) == nil { tokens.set(legacy, for: "send." + id) }
            loaded[i].token = tokens.get("send." + id)
            loaded[i].acceptToken = tokens.get("accept." + id)
            // Before per-device tokens, a computer without its own token was sent this device's main token.
            // Keep those working by storing that token as the peer's own.
            if !loaded[i].isPhone, (loaded[i].token ?? "").isEmpty, !main.isEmpty, legacyMain != nil {
                loaded[i].token = main
                tokens.set(main, for: "send." + id)
            }
        }
        peers = loaded
        lastPeerID = defaults.string(forKey: "lastPeerID").flatMap(UUID.init(uuidString:))
        autoCopy = defaults.bool(forKey: "autoCopy")
        copyTextAndLinks = defaults.object(forKey: "copyTextAndLinks") as? Bool ?? true
        saveFolder = defaults.string(forKey: "saveFolder") ?? ""
        let storedTheme = defaults.string(forKey: "theme") ?? ThemePalette.defaultID
        theme = storedTheme
        // Before the icon had its own setting it followed the theme, so keep whatever icon is showing now.
        appIcon = defaults.string(forKey: "appIcon") ?? storedTheme
        style = defaults.string(forKey: "style") ?? "atelier"
        colorMode = defaults.string(forKey: "colorMode") ?? "light"
        localNetwork = defaults.object(forKey: "localNetwork") as? Bool ?? true
        if let id = defaults.string(forKey: "deviceID"), !id.isEmpty {
            deviceID = id
        } else {
            deviceID = Self.generateDeviceID()
            defaults.set(deviceID, forKey: "deviceID")
        }

        if legacyMain != nil { defaults.removeObject(forKey: "token") }
        isLoading = true
        savePeers(old: peers)   // rewrites the peer list without tokens (tokens that didn't change aren't touched)
        if loadIdentity {
            identity = DeviceIdentity.load(from: tokens, name: "Droprr \(deviceID)")
        }
        mergeDuplicates()
        isLoading = false
        if defaults.object(forKey: "settingsRevision") == nil {
            defaults.set(1, forKey: "settingsRevision")
        }
        loadedRevision = defaults.integer(forKey: "settingsRevision")
        refreshAuth()
    }

    private func bumpRevision() {
        guard !isLoading else { return }
        let next = defaults.integer(forKey: "settingsRevision") &+ 1
        let rev = next == 0 ? 1 : next
        defaults.set(rev, forKey: "settingsRevision")
        loadedRevision = rev
    }

    /// Reloads settings and Keychain tokens when another process (main app or share extension) saved changes.
    func reloadIfNeeded() {
        guard defaults.integer(forKey: "settingsRevision") != loadedRevision else { return }
        reload()
    }

    /// Reloads peers (with Keychain tokens), lastPeerID, port, and appearance/device settings from shared storage.
    func reload() {
        isLoading = true
        defer {
            isLoading = false
            loadedRevision = defaults.integer(forKey: "settingsRevision")
            refreshAuth()
        }
        if let main = tokens.get("main"), !main.isEmpty, main != token {
            token = main
        }
        let newDeviceName = defaults.string(forKey: "deviceName") ?? DroprrSettings.defaultDeviceName
        if deviceName != newDeviceName { deviceName = newDeviceName }
        let storedPort = defaults.integer(forKey: "port")
        let newPort = (1024...65534).contains(storedPort) ? storedPort : DroprrDefaults.port
        if port != newPort { port = newPort }

        var loaded = (defaults.data(forKey: "peers").flatMap { try? JSONDecoder().decode([Lenient<Peer>].self, from: $0) })?
            .compactMap(\.value) ?? []
        for i in loaded.indices {
            let id = loaded[i].id.uuidString
            loaded[i].token = tokens.get("send." + id)
            loaded[i].acceptToken = tokens.get("accept." + id)
        }
        if peers != loaded { peers = loaded }

        let newLastPeerID = defaults.string(forKey: "lastPeerID").flatMap(UUID.init(uuidString:))
        if lastPeerID != newLastPeerID { lastPeerID = newLastPeerID }

        let newAutoCopy = defaults.bool(forKey: "autoCopy")
        if autoCopy != newAutoCopy { autoCopy = newAutoCopy }
        let newCopyTextAndLinks = defaults.object(forKey: "copyTextAndLinks") as? Bool ?? true
        if copyTextAndLinks != newCopyTextAndLinks { copyTextAndLinks = newCopyTextAndLinks }
        let newSaveFolder = defaults.string(forKey: "saveFolder") ?? ""
        if saveFolder != newSaveFolder { saveFolder = newSaveFolder }

        let newTheme = defaults.string(forKey: "theme") ?? ThemePalette.defaultID
        if theme != newTheme { theme = newTheme }
        let newAppIcon = defaults.string(forKey: "appIcon") ?? newTheme
        if appIcon != newAppIcon { appIcon = newAppIcon }
        let newStyle = defaults.string(forKey: "style") ?? "atelier"
        if style != newStyle { style = newStyle }
        let newColorMode = defaults.string(forKey: "colorMode") ?? "light"
        if colorMode != newColorMode { colorMode = newColorMode }
        let newLocalNetwork = defaults.object(forKey: "localNetwork") as? Bool ?? true
        if localNetwork != newLocalNetwork { localNetwork = newLocalNetwork }
    }

    var lastPeer: Peer? {
        peers.first { $0.id == lastPeerID } ?? peers.first
    }

    private func savePeers(old: [Peer]) {
        var stripped = peers
        for i in stripped.indices {
            stripped[i].token = nil
            stripped[i].acceptToken = nil
        }
        if let data = try? JSONEncoder().encode(stripped) { defaults.set(data, forKey: "peers") }
        // Only touch the Keychain for tokens that changed (discovery updates peers often).
        for peer in peers {
            let id = peer.id.uuidString
            let before = old.first { $0.id == peer.id }
            if before?.token != peer.token || before == nil { tokens.set(peer.token, for: "send." + id) }
            if before?.acceptToken != peer.acceptToken || before == nil { tokens.set(peer.acceptToken, for: "accept." + id) }
        }
        // A removed device's tokens are deleted, so its requests get 401.
        for gone in old where !peers.contains(where: { $0.id == gone.id }) {
            tokens.remove("send." + gone.id.uuidString)
            tokens.remove("accept." + gone.id.uuidString)
        }
        refreshAuth()
    }

    // MARK: Authorization (read from the receiver's queue)

    enum Authorization: Equatable {
        case main
        case device(UUID)
    }

    private struct AuthSnapshot {
        var main = ""
        var devices: [(token: String, id: UUID, web: Bool, fingerprint: String?)] = []
    }

    private func refreshAuth() {
        let snapshot = AuthSnapshot(
            main: token,
            devices: peers.compactMap { peer in
                guard let accept = peer.acceptToken, !accept.isEmpty else { return nil }
                return (accept, peer.id, peer.isBrowser, peer.fingerprint)
            }
        )
        authLock.withLock { authSnapshot = snapshot }
    }

    /// Thread-safe lookup of a device peer's pinned fingerprint and browser flag for HTTPS client-cert binding.
    func deviceAuthInfo(_ id: UUID) -> (web: Bool, fingerprint: String?)? {
        let snapshot = authLock.withLock { authSnapshot }
        guard let device = snapshot.devices.first(where: { $0.id == id }) else { return nil }
        return (device.web, device.fingerprint)
    }

    var hasMainToken: Bool { authLock.withLock { !authSnapshot.main.isEmpty } }

    /// Which token, if any, a bearer value is: the main token or a paired device's token. Constant-time compares.
    func authorize(_ bearer: String) -> Authorization? {
        let snapshot = authLock.withLock { authSnapshot }
        var result: Authorization?
        if !snapshot.main.isEmpty, Self.constantTimeEqual(bearer, snapshot.main) { result = .main }
        for device in snapshot.devices where Self.constantTimeEqual(bearer, device.token) {
            result = result ?? .device(device.id)
        }
        return result
    }

    /// True when the token belongs to a browser peer (its cookie value).
    func isBrowserToken(_ token: String) -> Bool {
        let snapshot = authLock.withLock { authSnapshot }
        var found = false
        for device in snapshot.devices where device.web && Self.constantTimeEqual(token, device.token) { found = true }
        return found
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// 32 random bytes, base64url without padding (the protocol's token format).
    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 16 random bytes as lowercase RFC 4648 base32 without padding (26 characters).
    static func generateDeviceID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var out = "", buffer = 0, bits = 0
        for byte in bytes {
            buffer = buffer << 8 | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    private static var defaultDeviceName: String {
        #if os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return "iPhone"
        #endif
    }

    static var platform: String {
        #if os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }
}

/// Decodes an element if it can, or nil instead of failing the whole array.
private struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}
