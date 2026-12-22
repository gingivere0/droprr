using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.IO;
using System.Linq;
using System.Net.NetworkInformation;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Threading;

namespace Droprr;

public partial class App : Application
{
    const int MaxRecent = 20;
    const long LargeTransferBytes = 8 * 1024 * 1024;

    // Running state
    Mutex? _instanceMutex;
    readonly CancellationTokenSource _stopListening = new();
    ReceiverServer? _receiver;
    TrayIcon? _tray;

    // Windows
    SendWindow? _sendWindow;
    SettingsWindow? _settingsWindow;
    readonly Dictionary<Guid, ReceiveProgressWindow> _receiving = new();

    // Received items and the clipboard
    DispatcherTimer? _recentRefresh;
    readonly List<string> _clipboardFiles = new();
    DispatcherTimer? _clipboardBatch;

    // Background checks
    FileSystemWatcher? _outboxWatcher;
    DispatcherTimer? _outboxRefresh;
    DispatcherTimer? _outboxPurge;
    DispatcherTimer? _networkDebounce;
    DispatcherTimer? _updateCheck;

    volatile AppSettings _settings = null!;

    // Treated as an immutable snapshot once published; SettingsStore.Load and SettingsStore.Update always produce a
    // fresh deserialized object graph, so Kestrel and UI threads read it concurrently without locks.
    internal AppSettings Settings
    {
        get => _settings;
        private set => _settings = value;
    }

    internal void PublishSettings(AppSettings settings) => _settings = settings;

    // Sends in progress from the Send window or the local API; an update waits for them (and for anything arriving).
    internal int ActiveSends { get; set; }

    // Raised on the UI thread after settings change (saved in Settings, or a device paired), so open windows can refresh.
    internal event Action? SettingsSaved;

    // Raised on the UI thread after items are queued for a phone or a phone fetched them.
    internal event Action? OutboxChanged;

    // Raised on the UI thread after a device pairs, with its saved peer entry.
    internal event Action<Peer>? DevicePaired;

    // Raised on the UI thread after a browser connects with the one code, with its saved peer entry.
    internal event Action<Peer>? BrowserConnected;

    // Received items, newest first: the Send window's Received tile and the tray's Recent menu.
    internal ObservableCollection<RecentItem> Recent { get; } = new();

    // Removes an item from the list only; its file stays where it is.
    internal void RemoveRecent(RecentItem item)
    {
        Recent.Remove(item);
        _tray?.UpdateRecent(Recent);
    }

    // Empties the list only; received files stay where they are.
    internal void ClearRecent()
    {
        Recent.Clear();
        _tray?.UpdateRecent(Recent);
    }

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        CrashLog.Install(this);
        // Installing or uninstalling instead of running (see Installer), in the default look.
        if (Installer.IsSetupLaunch(e.Args) || Installer.IsUninstallLaunch(e.Args))
        {
            AppTheme.Initialize(ThemeCatalog.DefaultId, AppTheme.LightMode, LookCatalog.DefaultId);
            int code;
            try
            {
                code = await Installer.RunAsync(e.Args);
            }
            catch (Exception ex)
            {
                await AppTheme.ShowMessageAsync("Droprr setup failed", ex.Message);
                code = 1;
            }
            Shutdown(code);
            return;
        }
        try { Shortcuts.SetProcessAppId(); } catch { /* only affects taskbar grouping and notification branding */ }
        try
        {
            Settings = SettingsStore.Load();
            AppTheme.Initialize(Settings.Theme, Settings.Mode, Settings.Style);
            AppIcon.Set(Settings.IconId);
        }
        catch (Exception ex)
        {
            AppTheme.Initialize(null);
            await AppTheme.ShowMessageAsync("Droprr couldn't start", $"Couldn't read {SettingsStore.FilePath}:\n{ex.Message}");
            Shutdown(1);
            return;
        }

        // When taking over from an older build, let it finish exiting and release the lock and port first.
        await Task.Run(() => LiveUpdate.WaitForReplaced(e.Args));

        // Ownership decides, not whether the lock exists: a handle left open by another launch keeps it
        // existing after the old tray exits, and an exited owner leaves it abandoned, which counts as free.
        _instanceMutex = new Mutex(false, @"Local\Droprr.Tray");
        bool isFirstInstance;
        try
        {
            isFirstInstance = _instanceMutex.WaitOne(0);
        }
        catch (AbandonedMutexException)
        {
            isFirstInstance = true;
        }
        if (!isFirstInstance)
        {
            // Already running: hand this launch to it (open Send, with any Send To files), then exit quietly.
            if (!SingleInstance.TryForward(e.Args))
                await AppTheme.ShowMessageAsync("Droprr", "Droprr is already running in the system tray.");
            Shutdown();
            return;
        }
        SingleInstance.Listen(args => Dispatcher.BeginInvoke(() => HandleLaunch(args)), _stopListening.Token);

        // Conveniences: Droprr keeps running without them. Once Droprr is installed, only the installed copy
        // manages them, so running a development build doesn't point them at it.
        if (!Installer.IsInstalled || Installer.IsInstalledCopy)
        {
            try { Shortcuts.RegisterSendTo(); } catch { }
            try { Shortcuts.SyncStartMenu(Settings.AddToStartMenu); } catch { }
            // Shortcuts show the saved theme's logo: at startup and after each save (not during Settings' live preview).
            SyncShortcutIcons();
            SettingsSaved += SyncShortcutIcons;
            // Keep the sign-in entry pointing at this exe if Droprr was moved or rebuilt elsewhere.
            try { if (StartWithWindows.IsEnabled) StartWithWindows.Set(true); } catch { /* not fatal */ }
        }

        _tray = new TrayIcon(this);
        // Keeps "2 min ago" current and notices files moved or deleted since they arrived.
        _recentRefresh = new DispatcherTimer(TimeSpan.FromSeconds(30), DispatcherPriority.Background, (_, _) =>
        {
            foreach (var item in Recent)
                item.Refresh();
        }, Dispatcher);
        WatchOutbox();
        if (LiveUpdate.IsActive)
            _updateCheck = new DispatcherTimer(TimeSpan.FromSeconds(5), DispatcherPriority.Background, (_, _) => CheckForUpdate(), Dispatcher);
        await StartReceiverAsync();
        NetworkChange.NetworkAddressChanged += OnNetworkAddressChanged;
        await StartBrowserHostAsync();

        foreach (var window in LiveUpdate.WindowsToReopen(e.Args))
        {
            if (window == "send")
                ShowSendWindow([]);
            else if (window == "settings")
                ShowSettings();
        }
        // Started by the user rather than at sign-in or by an update: show something.
        if (!e.Args.Contains("--background") && !e.Args.Contains("--replace"))
            HandleLaunch(e.Args);
        if (LiveUpdate.IsActive)
            try { LiveUpdate.RemoveOldVersions(); } catch { /* old folders are only clutter */ }
    }

    // A launch's command line: "--send <files>" from Explorer's Send To, "--settings", or nothing (Search,
    // the Start menu, a double-click), which opens the Send window.
    void HandleLaunch(string[] args)
    {
        if (args.Contains("--background"))
            return;
        // The installer replacing this copy. Anything arriving finishes first.
        if (args.Contains("--quit"))
        {
            QuitWhenIdle();
            return;
        }
        if (args.Contains("--settings"))
        {
            ShowSettings();
            return;
        }
        var sendIndex = Array.IndexOf(args, "--send");
        ShowSendWindow(sendIndex >= 0 ? args.Skip(sendIndex + 1) : []);
    }

    // Keeps the tray's and the Send window's pending counts current, whichever Droprr process queued or a phone
    // fetched an item.
    void WatchOutbox()
    {
        Directory.CreateDirectory(Outbox.Root);
        _outboxRefresh = new DispatcherTimer(TimeSpan.FromMilliseconds(500), DispatcherPriority.Background, (_, _) =>
        {
            _outboxRefresh!.Stop();
            _tray?.SetPending(Outbox.PendingByPeer());
            OutboxChanged?.Invoke();
        }, Dispatcher);
        _outboxWatcher = new FileSystemWatcher(Outbox.Root, "*.json") { IncludeSubdirectories = true, EnableRaisingEvents = true };
        FileSystemEventHandler changed = (_, _) => Dispatcher.BeginInvoke(() =>
        {
            BrowserHost?.OutboxChanged();
            _outboxRefresh.Stop();
            _outboxRefresh.Start();
        });
        _outboxWatcher.Created += changed;
        _outboxWatcher.Deleted += changed;
        _outboxWatcher.Renamed += (s, e) => changed(s, e);

        // Expired items are also dropped whenever a phone lists its inbox; this catches phones that never return.
        _outboxPurge = new DispatcherTimer(TimeSpan.FromHours(1), DispatcherPriority.Background, (_, _) =>
        {
            Outbox.PurgeExpired();
            _tray?.SetPending(Outbox.PendingByPeer());
        }, Dispatcher);
        Outbox.PurgeExpired();
        _tray?.SetPending(Outbox.PendingByPeer());
    }

    async void QuitWhenIdle()
    {
        for (var waited = 0; (_receiving.Count > 0 || ActiveSends > 0) && waited < 15; waited++)
            await Task.Delay(1000);
        ExitApp();
    }

    // Hands over to a newer deployed build (see LiveUpdate), waiting until nothing is being received.
    void CheckForUpdate()
    {
        if (_receiving.Count > 0 || ActiveSends > 0 || LiveUpdate.NewerVersion() is not { } exe)
            return;
        _updateCheck?.Stop();
        var reopen = new List<string>();
        if (_sendWindow is { IsLoaded: true })
            reopen.Add("send");
        if (_settingsWindow is { IsLoaded: true })
            reopen.Add("settings");
        try
        {
            LiveUpdate.StartReplacement(exe, reopen);
        }
        catch (Exception ex)
        {
            _tray?.Notify("Couldn't update Droprr", ex.Message);
            return;
        }
        ExitApp();
    }

    // Large or unknown-size transfers get a progress window; small ones finish before it would be useful.
    void OnReceiveProgress(TransferProgress progress)
    {
        _receiving.TryGetValue(progress.Id, out var window);
        if (progress.Done)
        {
            window?.Close();
            _receiving.Remove(progress.Id);
            return;
        }
        if (window is null)
        {
            if (progress.Total is { } total && total < LargeTransferBytes)
                return;
            window = new ReceiveProgressWindow();
            _receiving[progress.Id] = window;
            window.Show();
        }
        window.Update(progress);
    }

    // focusPeerToken: a device whose token field should be ready to type into.
    void SyncShortcutIcons()
    {
        var (theme, ico) = (AppIcon.Id, AppIcon.IcoFile);
        System.Threading.Tasks.Task.Run(() =>
        {
            try { Shortcuts.ApplyThemeIcon(theme, ico); }
            catch (Exception ex) { RequestLog.Note($"theme icon {theme} failed: {ex.Message.ReplaceLineEndings(" ")}"); }
        });
    }

    internal void ShowSettings(string? focusPeerToken = null)
    {
        if (_settingsWindow is not { IsLoaded: true })
        {
            var window = new SettingsWindow(this);
            window.Closed += (_, _) =>
            {
                if (_settingsWindow == window)
                    _settingsWindow = null;
                UpdateDiscoveryActivity();
            };
            _settingsWindow = window;
            window.Show();
            UpdateDiscoveryActivity();
        }
        BringToFront(_settingsWindow);
        if (focusPeerToken is not null)
            _settingsWindow.FocusPeerToken(focusPeerToken);
    }

    // Fallback for phones that never called POST /pair (PeerBook.AddCheckedInPhone).
    void OnInboxPolled(string device)
    {
        device = FileNames.DeviceName(device);
        if (!Settings.Peers.CanAddCheckedInPhone(device))
            return;
        Settings = SettingsStore.Update(s => s.Peers.AddCheckedInPhone(device));
        SettingsSaved?.Invoke();
        _tray?.Notify("New device", $"{device} checked in and can now receive from this PC.");
    }

    // Removes everything waiting for the phone (files too) and updates the tray at once.
    internal void ClearWaiting(string peer)
    {
        Outbox.Clear(peer);
        _tray?.SetPending(Outbox.PendingByPeer());
    }

    // A device scanned this PC's pairing QR and introduced itself, so pairing works in both directions.
    void OnPairRequested(PairRequest request)
    {
        var peer = SavePeer(request);
        // It may be the same device as one paired over Tailscale whose id this PC hadn't learned yet.
        Dispatcher.BeginInvoke(async () => await LearnAndMergePeersAsync());
        _tray?.Notify($"{peer.Name} paired", peer.IsQueueOnly
            ? "Items you send to it wait here until it checks in."
            : "You can now send to it from this PC.");
        DevicePaired?.Invoke(peer);
    }

    // Browser access: the one code's join secret, kept across receiver restarts.
    internal BrowserAccess BrowserAccess { get; } = new();

    PairWindow? _pairWindow;

    // The one code, from the tray: phones with the app pair, and any phone's browser connects.
    internal void ShowPairWindow()
    {
        if (_pairWindow is not { IsLoaded: true })
        {
            var window = new PairWindow(SettingsStore.Load()) { WindowStartupLocation = WindowStartupLocation.CenterScreen };
            window.Closed += (_, _) =>
            {
                if (_pairWindow == window)
                    _pairWindow = null;
                UpdateDiscoveryActivity();
            };
            _pairWindow = window;
            window.Show();
            UpdateDiscoveryActivity();
        }
        BringToFront(_pairWindow);
    }

    void UpdateDiscoveryActivity() =>
        LanDiscovery.SetInteractive(_sendWindow is not null || _settingsWindow is not null || _pairWindow is not null);

    // Browser access over the internet: the hidden page that connects browsers through the relay. Null when
    // WebView2 isn't available, in which case only the PC's own page works.
    internal BrowserHost? BrowserHost { get; private set; }

    // Retried a few times, a minute apart: WebView2 can briefly fail to start (for example, while it updates).
    async Task StartBrowserHostAsync(int attempt = 1)
    {
        var host = new BrowserHost(() => Settings, BrowserAccess, OnBrowserHello);
        host.ItemReceived += item => Dispatcher.BeginInvoke(() => OnItemReceived(item));
        try
        {
            await host.StartAsync();
            BrowserHost = host;
        }
        catch (Exception ex)
        {
            host.Dispose();
            RequestLog.Note($"browser host: couldn't start WebView2, attempt {attempt} ({ex.Message.ReplaceLineEndings(" ")})");
            if (attempt < 5)
            {
                await Task.Delay(TimeSpan.FromMinutes(1));
                await StartBrowserHostAsync(attempt + 1);
            }
        }
    }

    // A browser on the website introduced itself over its data channel. With a token from an earlier visit, it's the
    // browser peer it was given to; with the open join secret, it's added (or, for a
    // browser seen before, given a new token). Anything else is refused.
    BrowserHelloResult OnBrowserHello(BrowserHello hello)
    {
        if (hello.Id.Length != 22 || !hello.Id.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_'))
            return new BrowserHelloResult(false, Error: "bad browser id");
        var existing = Settings.Peers.FindBrowser(hello.Id);
        if (hello.Token is { Length: > 0 } token && existing is { AcceptToken.Length: > 0 }
            && System.Security.Cryptography.CryptographicOperations.FixedTimeEquals(
                System.Text.Encoding.UTF8.GetBytes(token), System.Text.Encoding.UTF8.GetBytes(existing.AcceptToken)))
            return new BrowserHelloResult(true, existing.Id, existing.AcceptToken);
        if (!BrowserAccess.IsSecret(hello.Secret))
            return new BrowserHelloResult(false, Error: existing is null ? "scan the code on the computer" : "this browser was removed: scan the code again");

        var minted = SettingsStore.NewToken();
        var name = FileNames.DeviceName(hello.Name);
        Settings = SettingsStore.Update(s => s.Peers.ConnectBrowser(hello.Id, name, minted));
        SettingsSaved?.Invoke();
        var saved = Settings.Peers.FindBrowser(hello.Id)!;
        _tray?.Notify($"{saved.Name} connected", "It can send to this PC, and what you send to it goes to its Droprr page.");
        BrowserConnected?.Invoke(saved);
        return new BrowserHelloResult(true, saved.Id, minted);
    }

    // A browser disconnected itself: its access and anything waiting for it go.
    void RemoveBrowser(string name)
    {
        Settings = SettingsStore.Update(s => s.Peers.RemoveBrowser(name));
        ClearWaiting(name);
        SettingsSaved?.Invoke();
    }

    // Adds the peer or updates an existing one (PeerBook.ApplyPairing), and returns it as saved.
    Peer SavePeer(PairRequest request)
    {
        var name = request.Name;
        Settings = SettingsStore.Update(s => name = s.Peers.ApplyPairing(request).Name);
        SettingsSaved?.Invoke();
        return Settings.Peers.FindByName(name)!;
    }

    // Pairs with computers just added or given a new token in Settings: mints a device token for each, calls
    // its POST /pair with the token the user entered, and from then on uses the token it returns. If that
    // fails (for example, an older app), the entered token keeps working.
    internal async Task PairWithComputersAsync(IEnumerable<string> names)
    {
        if (await TailscaleNetwork.OwnHostAsync() is not { } host)
            return;
        foreach (var name in names)
        {
            if (Settings.Peers.FindByName(name) is not { IsQueueOnly: false } peer || peer.Token.Length == 0 || peer.Host.Length == 0)
                continue;
            var minted = SettingsStore.NewToken();
            // Accept the new token while asking, since the computer may call back right away. The previous one
            // keeps working unless this pairing succeeds.
            _receiver?.AcceptPendingToken(minted, name);
            var returned = await Sender.PairAsync(peer, peer.Token, Settings, host, minted);
            Settings = SettingsStore.Update(s =>
            {
                if (returned is not null && s.Peers.FindByName(name) is { } p)
                    s.Peers.ApplyTailscalePairing(p, minted, returned);
            });
            _receiver?.ForgetPendingToken(minted);
            SettingsSaved?.Invoke();
            _tray?.Notify(returned is null ? $"Couldn't pair with {name}" : $"{name} paired",
                returned is null ? "Using the token you entered instead." : "Each of you can now send to the other.");
        }
    }

    // After pairing from the one code: the Send window, with the new device selected and the usual success tile.
    internal void ShowAdded(Peer peer)
    {
        ShowSendWindow([]);
        _sendWindow?.ShowAdded(peer);
    }

    // There's one Send window: opening it again adds any files to it and brings it to the front.
    internal void ShowSendWindow(IEnumerable<string> files)
    {
        var paths = files.ToList();
        if (_sendWindow is { IsLoaded: true })
        {
            _sendWindow.AddPaths(paths);
        }
        else
        {
            var window = new SendWindow(SettingsStore.Load(), paths);
            window.Closed += (_, _) =>
            {
                if (_sendWindow == window)
                    _sendWindow = null;
                UpdateDiscoveryActivity();
            };
            _sendWindow = window;
            window.Show();
            UpdateDiscoveryActivity();
        }
        BringToFront(_sendWindow);
    }

    static void BringToFront(Window window)
    {
        if (window.WindowState == WindowState.Minimized)
            window.WindowState = WindowState.Normal;
        window.Activate();
        // Flipping Topmost raises it even when Windows declines to give it focus.
        window.Topmost = true;
        window.Topmost = false;
        window.Focus();
    }

    // Called after Settings saves: picks up the new settings. The receiver reads tokens, names, and devices on every
    // request, so it's restarted (which ends transfers in progress) only when the port or Local network changed.
    internal async Task ReloadAsync()
    {
        try
        {
            Settings = SettingsStore.Load();
        }
        catch (Exception ex)
        {
            _tray?.Notify("Settings error", ex.Message);
            return;
        }
        SettingsSaved?.Invoke();
        if (_receiver is { } receiver && _receiverPort == Settings.Port && _receiverLan == Settings.LocalNetwork)
            StartLocalNetwork(receiver);
        else
            await StartReceiverAsync();
    }

    // What the running receiver was started with.
    int _receiverPort;
    bool _receiverLan;

    // One restart at a time: network changes can come in quick succession.
    readonly SemaphoreSlim _receiverGate = new(1, 1);

    internal async Task StartReceiverAsync()
    {
        await _receiverGate.WaitAsync();
        try
        {
            await RestartReceiverAsync();
        }
        finally
        {
            _receiverGate.Release();
        }
    }

    async Task RestartReceiverAsync()
    {
        if (_receiver is not null)
        {
            await _receiver.DisposeAsync();
            _receiver = null;
        }

        ReceiverServer Create(bool withoutLan)
        {
            var created = new ReceiverServer(() => Settings) { WithoutLan = withoutLan, BrowserAccess = BrowserAccess, LocalApiSend = LocalApiSendAsync };
            created.BrowserRemoved += name => Dispatcher.BeginInvoke(() => RemoveBrowser(name));
            created.ItemReceived += item => Dispatcher.BeginInvoke(() => OnItemReceived(item));
            created.InboxPolled += device => Dispatcher.BeginInvoke(() => OnInboxPolled(device));
            // Saved before /pair responds, so the caller can use its new token immediately.
            created.PairRequested += request => Dispatcher.Invoke(() => OnPairRequested(request));
            created.ReceiveProgress += progress => Dispatcher.BeginInvoke(() => OnReceiveProgress(progress));
            created.ConfirmLanPair = ConfirmLanPairAsync;
            return created;
        }

        _receiverPort = Settings.Port;
        _receiverLan = Settings.LocalNetwork;
        var receiver = Create(withoutLan: false);
        try
        {
            try
            {
                await receiver.StartAsync();
            }
            catch (Exception ex) when (receiver.LanListening || Settings.LocalNetwork)
            {
                // The HTTPS port may be taken: keep receiving over Tailscale rather than not at all.
                RequestLog.Note($"receiver: couldn't start with the local network ({ex.Message.ReplaceLineEndings(" ")}); starting without it");
                await receiver.DisposeAsync();
                receiver = Create(withoutLan: true);
                await receiver.StartAsync();
            }
            _receiver = receiver;
            _tray?.SetStatus((receiver.TailscaleAddresses.Count > 0
                ? $"Receiving on port {Settings.Port}"
                : $"Tailscale not found; localhost only (port {Settings.Port})")
                + (receiver.LanListening ? " and Wi-Fi" : ""));
            StartLocalNetwork(receiver);
            _ = LearnAndMergePeersAsync();
        }
        catch (Exception ex)
        {
            await receiver.DisposeAsync();
            LanDiscovery.Stop();
            _tray?.SetStatus("Receiver stopped");
            _tray?.Notify("Droprr couldn't start receiving", ex.Message);
        }
    }

    // A send through the local API (an AI assistant using the MCP server, for example), the same as one from the
    // Send window. An update waits for it too.
    async Task<DeliveryResult> LocalApiSendAsync(Peer peer, IReadOnlyList<string> paths, string text, CancellationToken cancel)
    {
        await Dispatcher.InvokeAsync(() => ActiveSends++);
        try
        {
            return await new Delivery(peer, paths, text).RunAsync(cancel: cancel);
        }
        finally
        {
            _ = Dispatcher.InvokeAsync(() => ActiveSends--);
        }
    }

    void OnItemReceived(ReceivedItem item)
    {
        var copyText = !item.FromBrowser && Settings.CopyTextToClipboard;
        var copyFiles = !item.FromBrowser && Settings.CopyFilesToClipboard;
        if (item.Kind is ItemKind.Text or ItemKind.Url)
        {
            if (copyText)
                ClipboardHelper.TrySetText(item.Content!);
        }
        else if (copyFiles && item.Path is not null)
            QueueFileForClipboard(item.Path);

        Recent.Insert(0, new RecentItem(item));
        while (Recent.Count > MaxRecent)
            Recent.RemoveAt(Recent.Count - 1);
        _tray?.UpdateRecent(Recent);

        var title = item.Kind switch
        {
            ItemKind.File => copyFiles ? "File received and copied" : "File received",
            ItemKind.Url => copyText ? "Link received and copied" : "Link received",
            _ => copyText ? "Text received and copied" : "Text received",
        };
        _tray?.Notify(title, item.Display, item);
    }

    // Files from one request are announced one after another once all of them are on disk, so gather them
    // briefly and put them on the clipboard together.
    void QueueFileForClipboard(string path)
    {
        _clipboardFiles.Add(path);
        _clipboardBatch ??= new DispatcherTimer(TimeSpan.FromMilliseconds(400), DispatcherPriority.Normal, (_, _) =>
        {
            _clipboardBatch!.Stop();
            ClipboardHelper.TrySetFiles(_clipboardFiles.ToList());
            _clipboardFiles.Clear();
        }, Dispatcher);
        _clipboardBatch.Stop();
        _clipboardBatch.Start();
    }

    // Tailscale's address can appear or change after startup (sign-in, reconnect), so rebind when it does.
    void OnNetworkAddressChanged(object? sender, EventArgs e)
    {
        TailscaleNetwork.InvalidateCache();
        Dispatcher.BeginInvoke(() =>
        {
            _networkDebounce ??= new DispatcherTimer(TimeSpan.FromSeconds(2), DispatcherPriority.Background, OnNetworkSettled, Dispatcher);
            _networkDebounce.Stop();
            _networkDebounce.Start();
        });
    }

    async void OnNetworkSettled(object? sender, EventArgs e)
    {
        _networkDebounce!.Stop();
        var current = TailscaleNetwork.FindAddresses();
        var bound = _receiver?.TailscaleAddresses ?? [];
        if (_receiver is null || !current.OrderBy(a => a.ToString()).SequenceEqual(bound.OrderBy(a => a.ToString())))
            await StartReceiverAsync();
        else if (_receiver is { } receiver)
            RefreshLocalNetwork(receiver);
    }

    internal async void ExitApp()
    {
        NetworkChange.NetworkAddressChanged -= OnNetworkAddressChanged;
        _stopListening.Cancel();
        _outboxWatcher?.Dispose();
        _outboxPurge?.Stop();
        _tray?.Dispose();
        _tray = null;
        LanDiscovery.Stop();
        BrowserHost?.Dispose();
        if (_receiver is not null)
            await _receiver.DisposeAsync();
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        LanDiscovery.Stop();
        _tray?.Dispose();
        _instanceMutex?.Dispose();
        base.OnExit(e);
    }
}
