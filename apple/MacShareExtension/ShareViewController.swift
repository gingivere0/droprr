import AppKit
import SwiftUI

/// "Droprr" in the Mac Share menu (Finder, Safari, Photos…): pick a device and the items go to it.
final class ShareViewController: NSViewController {
    override var nibName: NSNib.Name? { nil }

    override func loadView() {
        CrashLog.install()
        let model = MacShareModel(context: extensionContext)
        let host = NSHostingView(rootView: MacShareView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 300)
        view = host
        Task { await model.load() }
    }
}

@Observable
@MainActor
final class MacShareModel {
    let settings = DroprrSettings.shared
    var payloads: [SendPayload] = []
    var loading = true
    var status: String?
    var progress: Double?
    var sending = false
    var sentTo: UUID?

    @ObservationIgnored private weak var context: NSExtensionContext?

    init(context: NSExtensionContext?) {
        self.context = context
        settings.reloadIfNeeded()
    }

    var summary: String {
        if loading { return "Preparing…" }
        if payloads.isEmpty { return "Nothing Droprr can send was shared." }
        return payloads.map(\.label).joined(separator: ", ")
    }

    func load() async {
        settings.reload()
        payloads = await SharedItems.payloads(from: context?.inputItems as? [NSExtensionItem] ?? [])
        loading = false
    }

    func send(to peer: Peer) async {
        settings.lastPeerID = peer.id
        sending = true
        defer { sending = false }
        do {
            // An iPhone paired over Wi-Fi can receive directly when Droprr is open on it right now; otherwise
            // fall back to the Mac app's outbox so the item waits for it.
            if peer.isPhone, !peer.lanURLs.isEmpty, !(peer.token ?? "").isEmpty {
                status = "Sending to \(peer.name)…"
                if let direct = try? await DroprrClient.connect(peer).client {
                    var sentCount = 0
                    do {
                        for payload in payloads {
                            try await payload.send(with: direct) { [weak self] in self?.progress = $0 }
                            sentCount += 1
                        }
                        progress = nil
                        sentTo = peer.id
                        status = "Sent to \(peer.name) (\(direct.path.label))"
                        try? await Task.sleep(for: .milliseconds(700))
                        context?.completeRequest(returningItems: nil)
                        return
                    } catch {
                        if sentCount > 0 { throw error }
                        progress = nil
                    }
                }
            }

            let client: DroprrClient
            if peer.usesOutbox {
                // Phones and browsers collect from the Mac app's outbox on this Mac.
                status = "Queueing for \(peer.name)…"
                client = DroprrClient(peer: Peer(name: "This Mac", host: "127.0.0.1", port: settings.port, token: settings.token),
                                      sendPath: "/outbox/\(peer.id.uuidString)")
            } else {
                status = "Sending to \(peer.name)…"
                client = try await DroprrClient.connect(peer).client   // Wi-Fi first, then Tailscale
            }
            for payload in payloads {
                try await payload.send(with: client) { [weak self] in self?.progress = $0 }
            }
            progress = nil
            sentTo = peer.id
            if peer.isBrowser {
                status = "Waiting for \(peer.name). It arrives while its Droprr page is open."
            } else if peer.isPhone {
                status = "Waiting for \(peer.name). It arrives when Droprr opens there."
            } else {
                status = "Sent to \(peer.name) (\(client.path.label))"
            }
            try? await Task.sleep(for: .milliseconds(peer.usesOutbox ? 1400 : 700))
            context?.completeRequest(returningItems: nil)
        } catch {
            progress = nil
            let localUnreachable: Bool = {
                if error is URLError { return true }
                if case DroprrError.unreachable = error { return true }
                return false
            }()
            status = peer.usesOutbox && localUnreachable
                ? "Open the Droprr app on this Mac first, then try again."
                : "Couldn't send: \(error.localizedDescription)"
        }
    }

    func cancel() {
        context?.cancelRequest(withError: CocoaError(.userCancelled))
    }
}

struct MacShareView: View {
    @Bindable var model: MacShareModel
    @State private var selectedID: UUID?

    private var selected: Peer? {
        model.settings.peers.first { $0.id == selectedID } ?? model.settings.lastPeer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            VStack(alignment: .leading, spacing: Space.md) {
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if Look.isAtelier { Kicker("Droprr") }
                        Text("Send to").font(Look.display(28))
                    }
                    Spacer()
                    LogoBadge(size: 28).padding(.bottom, 4)
                }
                Text(model.summary).font(.system(size: 12)).foregroundStyle(Look.muted).lineLimit(2)
                Hairline()
            }

            if model.settings.peers.isEmpty {
                Text("Open Droprr from the menu bar and add a device first.")
                    .foregroundStyle(Look.muted)
            } else {
                VStack(alignment: .leading, spacing: Space.xs) {
                    VStack(spacing: 0) {
                        ForEach(model.settings.peers) { peer in
                            let isSelected = peer.id == selected?.id
                            Button { selectedID = peer.id } label: {
                                HStack(spacing: Space.md) {
                                    Image(systemName: model.sentTo == peer.id ? "checkmark" : Theme.symbol(for: peer))
                                        .font(.system(size: 13))
                                        .foregroundStyle(isSelected ? Look.ink : Look.muted)
                                        .frame(width: 18)
                                    Text(peer.name).font(Look.name(16)).lineLimit(1)
                                    Spacer()
                                    if isSelected { Circle().fill(Theme.end).frame(width: 6, height: 6) }
                                }
                                .padding(.vertical, 10)
                                .padding(.horizontal, Space.xs)
                                .background(isSelected ? Theme.secondaryTint.opacity(0.6) : .clear)
                                .overlay(alignment: .top) { RowSeparator() }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                        }
                    }
                    .lookCard(list: true, padding: 8)
                }
            }

            SendStatusView(message: model.status, progress: model.progress)

            HStack(spacing: Space.lg) {
                Spacer()
                Button("Cancel") { model.cancel() }
                    .buttonStyle(SecondaryStyle())
                    .keyboardShortcut(.cancelAction)
                Button {
                    guard let peer = selected else { return }
                    Task { await model.send(to: peer) }
                } label: {
                    HStack(spacing: Space.sm) {
                        Text("Send")
                        Image(systemName: "arrow.right").foregroundStyle(Theme.end)
                    }
                }
                .buttonStyle(PrimaryStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil || model.loading || model.sending || model.payloads.isEmpty)
            }
        }
        .foregroundStyle(Look.ink)
        .padding(22)
        .frame(width: 380)
        .lookRoot()
        .motion(Motion.standard, value: model.status)
    }
}
