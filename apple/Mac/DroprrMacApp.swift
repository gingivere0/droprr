import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

@main
struct DroprrMacApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model = MacModel()

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("Send with Droprr", id: "send") {
            SendView(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        Window("Pair a Phone", id: "pair") {
            PairView(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        Settings {
            MacSettingsView(model: model)
                .onChange(of: model.settings.port) { model.restartIfNeeded() }
        }
    }
}

/// The menu bar icon. It's the one view that always exists, so it also captures `openWindow`
/// and opens the Send window when Droprr starts.
private struct MenuBarLabel: View {
    var model: MacModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Seth prefers the colored logo over a monochrome template icon. While a large item arrives, the
        // percentage shows next to it, so receiving is visible without opening the panel.
        HStack(spacing: 4) {
            Image(nsImage: {
                let image = NSImage(named: "MenuBarIcon-\(model.settings.appIcon)") ?? NSImage()
                image.isTemplate = false
                image.size = NSSize(width: 18, height: 18)
                return image
            }())
            if let receiving = model.receiving {
                Text(receiving.fraction.map { "\(Int($0 * 100))%" } ?? "↓").monospacedDigit()
            }
        }
        .onAppear {
            guard model.showSendWindow == nil else { return }
            model.showSendWindow = {
                openWindow(id: "send")
                bringToFront()
            }
            model.showSendWindow?()
        }
    }
}

/// Opening Droprr again from Finder, Spotlight or the Dock while it's running shows the Send window.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        CrashLog.install()
        CrashLog.cleanTemporaryFiles()
        Look.applyAppAppearance()
        // No title bar strip on any Droprr window (Settings included): content runs to the top edge,
        // with just the window buttons in the corner.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.didUpdateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated { AppDelegate.hideTitleBar(window) }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                DroprrSettings.shared.reloadIfNeeded()
                Look.applyAppAppearance()
                MacModel.current?.restartIfNeeded()
            }
        }
    }

    @MainActor
    static func hideTitleBar(_ window: NSWindow) {
        guard window.styleMask.contains(.titled), !(window is NSPanel) else { return }
        window.backgroundColor = Look.windowColor
        window.isOpaque = !Look.forcesDark
        window.appearance = Look.forcesDark ? NSAppearance(named: .darkAqua) : nil
        applyGlass(window)
        if window.titlebarAppearsTransparent && window.titleVisibility == .hidden
            && window.styleMask.contains(.fullSizeContentView) && window.toolbar == nil { return }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.styleMask.insert(.fullSizeContentView)
        window.toolbar = nil
        window.isMovableByWindowBackground = true
        // Match the theme surface so nothing of the default window color peeks out at the edges.
        window.backgroundColor = Look.windowColor
    }

    /// Spatial: frosted glass behind the whole window, title bar strip included, so nothing
    /// behind the window shows through unblurred where the SwiftUI content doesn't reach.
    @MainActor
    private static func applyGlass(_ window: NSWindow) {
        let id = NSUserInterfaceItemIdentifier("droprr.glass")
        guard let content = window.contentView, let frame = content.superview else { return }
        let existing = frame.subviews.first { $0.identifier == id }
        // A see-through window still draws the title bar's own (light) material, even with a
        // transparent title bar; hide it so the glass shows through.
        func titlebarMaterials(in view: NSView) -> [NSVisualEffectView] {
            view.subviews.flatMap { sub -> [NSVisualEffectView] in
                (sub as? NSVisualEffectView).map { [$0] } ?? titlebarMaterials(in: sub)
            }
        }
        for container in frame.subviews where String(describing: type(of: container)).contains("Titlebar") {
            for material in titlebarMaterials(in: container) { material.isHidden = Look.forcesDark }
        }
        if Look.forcesDark {
            guard existing == nil else { return }
            let glass = NSVisualEffectView(frame: frame.bounds)
            glass.identifier = id
            glass.material = .hudWindow
            glass.blendingMode = .behindWindow
            glass.state = .active
            glass.autoresizingMask = [.width, .height]
            frame.addSubview(glass, positioned: .below, relativeTo: content)
        } else {
            existing?.removeFromSuperview()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { MacModel.current?.showSendWindow?() }
        return false
    }
}

@Observable
@MainActor
final class MacModel {
    /// The running app's model, for the app delegate.
    static weak var current: MacModel?
    @ObservationIgnored var showSendWindow: (() -> Void)?

    let settings = DroprrSettings.shared
    var status = "Starting…"
    var isListening = false
    var recent: [ReceivedItem] = []
    var lastSendResult: String?
    var progress: Double?
    var isSending = false
    /// A large item arriving right now (shown in the menu bar, the panel, and the Send window).
    var receiving: ReceiveProgress?
    /// Bumped whenever the outbox changes so views re-read counts.
    var outboxVersion = 0

    @ObservationIgnored private var receiver: DroprrReceiver!
    @ObservationIgnored let outbox: Outbox
    @ObservationIgnored private var listeningPort = 0

    /// Downloads › Droprr, where received files go unless Settings picks another folder.
    static var defaultInbox: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("Droprr")
    }

    /// Where received files are saved: the folder chosen in Settings, or Downloads › Droprr.
    static var inbox: URL {
        let custom = DroprrSettings.shared.saveFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !custom.isEmpty else { return defaultInbox }
        return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Settings picked a save folder (nil goes back to Downloads › Droprr). Takes effect for the next item.
    func setSaveFolder(_ folder: URL?) {
        settings.saveFolder = folder.map { $0.standardizedFileURL.path } ?? ""
        receiver.inbox = Self.inbox
    }

    init() {
        outbox = Outbox(settings: settings)
        defer { Self.current = self }
        receiver = DroprrReceiver(settings: settings, inbox: Self.inbox)
        receiver.outbox = outbox
        receiver.onPair = { [weak self] in self?.paired($0) }
        receiver.onPairRequest = { [weak self] in await self?.confirmPairing($0) ?? false }
        receiver.onStateChange = { [weak self] state in
            self?.status = state.label
            self?.isListening = state.isListening
        }
        receiver.onItem = { [weak self] in self?.received($0) }
        receiver.onReceiveProgress = { [weak self] in self?.receiveProgress($0) }
        receiver.localApiSend = { [weak self] peer, payloads in
            guard let self else { throw CancellationError() }
            return try await self.deliver(payloads, to: peer)
        }
        receiver.browserAccess = browserAccess
        browserHost = BrowserHost(settings: settings, access: browserAccess, outbox: outbox)
        let host = browserHost!
        receiver.hostBridge = { request in await host.handle(request) }
        host.onChange = { [weak self] in self?.browserHostVersion += 1 }
        host.onItem = { [weak self] in self?.received($0) }
        host.onBrowserJoined = { [weak self] name in
            guard let self else { return }
            self.connectedBrowser = name
            if let peer = self.settings.peers.first(where: { $0.isBrowser && $0.name == name }) { self.added(peer.id) }
        }
        host.appInfo = { [weak self] in self?.appInfo }
        receiver.onBrowserRemoved = { [weak self] id in
            guard let self, let peer = self.settings.peers.first(where: { $0.id == id }) else { return }
            self.remove(peer)
        }
        #if DEBUG
        // Tests: DROPRR_BROWSER_CODE=1 opens the one code's join secret at launch (the link is logged once ready).
        if ProcessInfo.processInfo.environment["DROPRR_BROWSER_CODE"] != nil { browserAccess.openJoin() }
        #endif
        outbox.onChange = { [weak self] in
            self?.outboxVersion += 1
            self?.browserHost.outboxChanged()
        }
        Notifier.shared.onOpen = { url in
            if url.isFileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { Links.open(url) }
        }
        Notifier.shared.requestPermission()
        restartIfNeeded()
        LANDiscovery.shared.start()
        // Computers paired before protocol 2: a /ping over Tailscale gives their id and certificate to pin.
        Task { [settings] in
            for peer in settings.peers where !peer.isPhone && (peer.fingerprint == nil || peer.deviceID == nil) && peer.isPaired {
                _ = await settings.ping(peer)
            }
        }
        #if DEBUG
        SnapshotSupport.runIfRequested(model: self)
        #endif
    }

    /// The Local network setting or the device name changed: restart HTTPS, Bonjour and browsing.
    func localNetworkChanged() {
        receiver.startSecure()
        if settings.localNetwork { LANDiscovery.shared.start() } else { LANDiscovery.shared.stop() }
    }

    func deviceNameChanged() {
        receiver.refreshAdvertisement()
    }

    /// Starts the receiver, or restarts it when the port setting changed.
    func restartIfNeeded() {
        guard settings.port != listeningPort else { return }
        listeningPort = settings.port
        receiver.start()
        // The host page's origin includes the port, so it starts (again) once the listener is up.
        browserHost.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.browserHost.start() }
    }

    private func received(_ item: ReceivedItem) {
        // Like Windows: text and links are copied unless turned off; auto-copy adds files and images.
        // Items sent from a browser are never auto-copied to the clipboard (manual Copy in RecentRow still works).
        if !item.fromBrowser {
            switch item.kind {
            case .text, .url: if settings.copyTextAndLinks || settings.autoCopy { Clipboard.copy(item) }
            case .file: if settings.autoCopy { Clipboard.copy(item) }
            }
        }
        Motion.perform { recent.insert(item, at: 0) }
        recent = Array(recent.prefix(8))
        Notifier.shared.notify(item)
    }

    /// The name of the last device that paired, so an open Pair window can confirm and close.
    var lastPaired: String?

    /// A device paired with this Mac (POST /pair): add it, or update its peer (DroprrSettings.applyPairing).
    private func paired(_ request: PairRequest) {
        let peerID = settings.applyPairing(request)
        // A phone upgrading an existing pairing to protocol 2 isn't news.
        if case .update = request.target { return }
        lastPaired = request.name
        added(peerID)
        let content = UNMutableNotificationContent()
        content.title = "\(request.name) paired"
        if request.platform == "ios" { content.body = "Items you send to it wait here until Droprr opens on the phone." }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    @ObservationIgnored private var activePairPrompt: PairPromptController?

    /// LAN pairing (POST /pair/request): ask before pairing in a non-blocking floating window, showing the shared code.
    private func confirmPairing(_ request: LANPairRequest) async -> Bool {
        #if DEBUG
        // Tests: DROPRR_AUTO_PAIR=accept|decline answers without a dialog.
        if let auto = ProcessInfo.processInfo.environment["DROPRR_AUTO_PAIR"] { return auto == "accept" }
        #endif
        activePairPrompt?.resolve(false)
        let controller = PairPromptController(request: request) { [weak self] controller in
            if self?.activePairPrompt === controller { self?.activePairPrompt = nil }
        }
        activePairPrompt = controller
        return await withTaskCancellationHandler {
            await controller.wait()
        } onCancel: {
            Task { @MainActor in controller.resolve(false) }
        }
    }

    func open(_ item: ReceivedItem) {
        switch item.kind {
        case .file(let url): NSWorkspace.shared.open(url)   // quarantined, so macOS warns before risky files run
        case .url(let url): Links.open(url)
        case .text: Clipboard.copy(item)
        }
    }

    /// Removes an item from the Received list; the file itself stays in Downloads › Droprr.
    func removeRecent(_ item: ReceivedItem) {
        Motion.perform { recent.removeAll { $0.id == item.id } }
    }

    /// Large or unknown-size transfers show progress until they finish; small ones never flash a bar.
    func receiveProgress(_ progress: ReceiveProgress) {
        if progress.done {
            if receiving?.id == progress.id { receiving = nil }
        } else if progress.isWorthShowing {
            receiving = progress
        }
    }

    /// Clear all: empties the list only; received files stay in their folder.
    func clearRecent() {
        Motion.perform { recent.removeAll() }
    }

    func waiting(for peer: Peer) -> Int {
        _ = outboxVersion
        return peer.usesOutbox ? outbox.count(for: peer) : 0
    }

    // MARK: Browser access

    /// The one code's join secret; only open while Pair a phone is.
    @ObservationIgnored let browserAccess = BrowserAccess()
    /// Pair a phone's hold on the join secret while it's open.
    @ObservationIgnored private var oneCodeLease: BrowserAccess.JoinLease?
    /// Browser access over the internet: the hidden host page (website, relay and WebRTC).
    @ObservationIgnored private(set) var browserHost: BrowserHost!
    /// Bumped when the host page reports its fingerprint or who's connected.
    var browserHostVersion = 0
    /// The browser that just connected (Pair a phone says so, then closes).
    var connectedBrowser: String?

    /// The one code's <app> part: what the Droprr app needs to pair, and never a token. Packed small
    /// (docs/PROTOCOL.md, "App details"); the name, id, and MagicDNS name come in the /pair answer.
    var appInfo: String? {
        PairingInfo.computerAppDetails(platform: 2, fingerprint: settings.identity?.fingerprint,
                                       tailscale: PairingInfo.tailscaleAddress(), port: settings.port,
                                       lan: settings.localNetwork ? LocalAddresses.lan(port: settings.tlsPort) : [])
    }

    /// Opens the one code (Pair a phone): the join secret for browsers and the app.
    func openOneCode() {
        connectedBrowser = nil
        lastPaired = nil
        browserAccess.closeJoin(oneCodeLease)
        oneCodeLease = browserAccess.openJoin()
        browserHost.configChanged()   // the host page learns the new join secret
        browserHostVersion += 1       // and Pair a phone shows the code at once (the secret isn't observable)
    }

    func closeOneCode() {
        browserAccess.closeJoin(oneCodeLease)
        oneCodeLease = nil
        browserHost.configChanged()
        browserHostVersion += 1
    }

    /// The device that was just added, for the Send window to select.
    var justAdded: UUID?

    /// A device was added (paired, or a browser joined): the Send window comes forward with it selected and shows
    /// its usual success line, "<name> added".
    private func added(_ id: UUID) {
        guard let peer = settings.peers.first(where: { $0.id == id }) else { return }
        settings.lastPeerID = id
        justAdded = id
        lastSendResult = "\(peer.name) added"
        showSendWindow?()
    }

    /// Removes a paired device and anything still waiting for it.
    func remove(_ peer: Peer) {
        outbox.clear(for: peer)
        settings.removePeer(peer.id)
    }

    func clearWaiting(for peer: Peer) {
        outbox.clear(for: peer)
        lastSendResult = "Cleared the items waiting for \(peer.name)."
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                lastSendResult = "Couldn't change Launch at Login: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Sending

    static let skippedFoldersMessage = "Folders aren't supported yet, so they were skipped."

    static func isDirectory(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return true }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func filterOutFolders(_ urls: [URL]) -> (files: [URL], skippedFolders: Bool) {
        var files: [URL] = []
        var skipped = false
        for url in urls {
            if isDirectory(url) {
                skipped = true
            } else {
                files.append(url)
            }
        }
        return (files, skipped)
    }

    func clipboardPayload() -> SendPayload? {
        clipboardPayloadWithFolderCheck().payload
    }

    private func clipboardPayloadWithFolderCheck() -> (payload: SendPayload?, skippedFolders: Bool) {
        let pb = NSPasteboard.general
        if let rawURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !rawURLs.isEmpty {
            let (files, skipped) = Self.filterOutFolders(rawURLs)
            return (files.isEmpty ? nil : .files(files), skipped)
        }
        if let string = pb.string(forType: .string), !string.isEmpty {
            if let url = Links.singleWebURL(string) {
                return (.url(url), false)
            }
            return (.text(string), false)
        }
        if let image = NSImage(pasteboard: pb), let png = image.pngData {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("Clipboard \(UUID().uuidString.prefix(6)).png")
            try? png.write(to: file)
            return (.files([file]), false)
        }
        return (nil, false)
    }

    func sendClipboard(to peer: Peer) async {
        let (payload, skippedFolders) = clipboardPayloadWithFolderCheck()
        guard let payload else {
            lastSendResult = skippedFolders ? Self.skippedFoldersMessage : "The clipboard is empty."
            return
        }
        await send(payload, to: peer)
        if skippedFolders, !(lastSendResult?.hasPrefix("Couldn't") ?? false) {
            lastSendResult = Self.skippedFoldersMessage
        }
    }

    func chooseFiles(for peer: Peer) {
        let urls = pickFiles(prompt: "Send", message: "Choose files to send to \(peer.name)")
        guard !urls.isEmpty else { return }
        Task { await send(.files(urls), to: peer) }
    }

    /// Shows an open panel and returns the chosen files (empty if cancelled).
    func pickFiles(prompt: String = "Add", message: String = "Choose files to send") -> [URL] {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = prompt
        panel.message = message
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return [] }
        let (files, skipped) = Self.filterOutFolders(panel.urls)
        if skipped { lastSendResult = Self.skippedFoldersMessage }
        return files
    }

    /// Sends several payloads in order, stopping at the first failure. Returns true if all arrived.
    @discardableResult
    func send(_ payloads: [SendPayload], to peer: Peer) async -> Bool {
        for payload in payloads {
            await send(payload, to: peer)
            if Task.isCancelled { return false }
            if let result = lastSendResult, result.hasPrefix("Couldn't") || result.hasPrefix("Canceled") { return false }
        }
        return true
    }

    /// A send through the local API (an AI assistant using the MCP server, for example): the same rules as the
    /// Send window, without its status line. Returns the path it took: "wifi", "tailscale", or "queued".
    func deliver(_ payloads: [SendPayload], to peer: Peer) async throws -> String {
        func queue() throws -> String {
            for payload in payloads { try outbox.enqueue(payload, for: peer) }
            return "queued"
        }
        if peer.usesOutbox && !(peer.isPhone && LANDiscovery.shared.isAdvertising(peer) && !(peer.token ?? "").isEmpty) {
            return try queue()
        }
        var sentAny = false
        do {
            let (client, _) = try await DroprrClient.connect(peer)
            for payload in payloads {
                try await payload.send(with: client)
                sentAny = true
            }
            if let i = settings.peers.firstIndex(where: { $0.id == peer.id }) { settings.peers[i].lastPath = client.path.rawValue }
            return client.path == .lan ? "wifi" : "tailscale"
        } catch {
            // A phone that stopped answering (Droprr closed) still gets it, as from the Send window.
            if peer.isPhone, !sentAny, !Task.isCancelled { return try queue() }
            throw error
        }
    }

    @ObservationIgnored private var sendTask: Task<Void, Never>?

    /// Stops the send in progress (Cancel on the status line).
    func cancelSend() {
        sendTask?.cancel()
    }

    func send(_ payload: SendPayload, to peer: Peer) async {
        settings.lastPeerID = peer.id
        // Phones and browsers collect from the outbox, unless an iPhone is open on this network right now
        // and has given this Mac a token (protocol 2).
        if peer.usesOutbox && !(peer.isPhone && LANDiscovery.shared.isAdvertising(peer) && !(peer.token ?? "").isEmpty) {
            do {
                try outbox.enqueue(payload, for: peer)
                lastSendResult = nil   // the tile's "waiting" badge already shows it
            } catch {
                lastSendResult = "Couldn't queue for \(peer.name): \(error.localizedDescription)"
            }
            return
        }
        isSending = true
        progress = nil
        lastSendResult = "Sending \(payload.label) to \(peer.name)…"
        defer { isSending = false; progress = nil; sendTask = nil }
        let work = Task { @MainActor in
            do {
                let (client, identityChanged) = try await DroprrClient.connect(peer)
                try Task.checkCancellation()
                try await payload.send(with: client) { [weak self] in self?.progress = $0 }
                if let i = settings.peers.firstIndex(where: { $0.id == peer.id }) { settings.peers[i].lastPath = client.path.rawValue }
                lastSendResult = identityChanged
                    ? "Sent \(payload.label) to \(peer.name) (Tailscale). \(peer.name)'s identity changed. Pair again."
                    : "Sent \(payload.label) to \(peer.name) (\(client.path.label))."
            } catch {
                if Task.isCancelled {
                    lastSendResult = "Canceled sending to \(peer.name)."
                } else if peer.isPhone, (try? outbox.enqueue(payload, for: peer)) != nil {
                    // A phone that stopped answering (Droprr closed) still gets it: queue it for its next check-in.
                    lastSendResult = nil
                } else {
                    lastSendResult = "Couldn't send to \(peer.name): \(error.localizedDescription)"
                }
            }
        }
        sendTask = work
        await work.value
    }
}

private extension NSImage {
    var pngData: Data? {
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

/// Non-blocking floating confirmation panel for incoming LAN pairing requests.
/// Never runs a nested modal runloop and never assigns a default Return key equivalent so background typing cannot accept.
@MainActor
private final class PairPromptController: NSObject, NSWindowDelegate {
    private let request: LANPairRequest
    private let onCleanup: (PairPromptController) -> Void
    private var panel: NSPanel?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var resolved = false

    init(request: LANPairRequest, onCleanup: @escaping (PairPromptController) -> Void) {
        self.request = request
        self.onCleanup = onCleanup
        super.init()
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            if resolved {
                continuation.resume(returning: false)
                return
            }
            self.continuation = continuation
            showPanel()
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(60))
                self?.resolve(false)
            }
        }
    }

    func resolve(_ accepted: Bool) {
        guard !resolved else { return }
        resolved = true
        timeoutTask?.cancel()
        timeoutTask = nil
        let window = panel
        panel = nil
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        let cont = continuation
        continuation = nil
        onCleanup(self)
        cont?.resume(returning: accepted)
    }

    func windowWillClose(_ notification: Notification) {
        resolve(false)
    }

    private func showPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 220),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.delegate = self

        let root = PairPromptView(request: request) { [weak self] accepted in
            self?.resolve(accepted)
        }
        let host = NSHostingView(rootView: root)
        panel.contentView = host
        let size = host.fittingSize
        if size.width > 0 && size.height > 0 {
            panel.setContentSize(size)
        }
        panel.center()
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

private struct PairPromptView: View {
    let request: LANPairRequest
    let onAnswer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            HStack(spacing: Space.md) {
                LogoBadge(size: 32)
                Text("Pair with \(request.name)?")
                    .font(Look.display(22))
                    .lineLimit(2)
            }
            Text(request.code)
                .font(.system(size: 28, weight: .bold, design: .monospaced))
                .tracking(3)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, Space.xs)
            Text("Make sure \(request.name) shows \(request.code). Only pair if you started this on that device.")
                .font(.system(size: 13))
                .foregroundStyle(Look.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.md) {
                Spacer()
                Button("Decline") { onAnswer(false) }
                    .buttonStyle(SecondaryStyle())
                Button("Pair") { onAnswer(true) }
                    .buttonStyle(PrimaryStyle())
            }
        }
        .padding(24)
        .frame(width: 380)
        .lookRoot()
    }
}
