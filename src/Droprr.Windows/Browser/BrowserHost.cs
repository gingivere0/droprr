using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Interop;
using Microsoft.AspNetCore.WebUtilities;
using Microsoft.Web.WebView2.Core;

namespace Droprr;

// Browser access over the internet (docs/PROTOCOL.md): runs host/host.html, hidden, in WebView2 (the browser engine
// built into Windows), which keeps this PC in its room on the relay and talks WebRTC to the browsers that scanned
// its code. The page reaches this class through requests to its own origin under /api, which never leave the PC.
sealed class BrowserHost : IDisposable
{
    public const string DefaultRelay = "wss://droprr-relay.droprr-domain.workers.dev";
    public const string DefaultSite = "https://gingivere0.github.io/droprr/";
    const string Origin = "https://host.droprr.example";
    const int MaxInboxSliceBytes = 4 * 1024 * 1024;
    static readonly TimeSpan UploadStaleTimeout = TimeSpan.FromMinutes(30);

    readonly Func<AppSettings> _settings;
    readonly BrowserAccess _access;
    readonly Func<BrowserHello, BrowserHelloResult> _hello;
    readonly ConcurrentDictionary<string, ActiveUpload> _uploads = new();
    Window? _window;
    CoreWebView2Controller? _controller;
    CoreWebView2? _core;
    static readonly HttpClient Loopback = new() { Timeout = Timeout.InfiniteTimeSpan };

    sealed class ActiveUpload
    {
        public required string Id { get; init; }
        public required string PeerId { get; init; }
        public required string PeerName { get; init; }
        public required string Folder { get; init; }
        public string? FileName { get; set; }
        public required string TempPath { get; init; }
        public required FileStream Stream { get; init; }
        public long? ExpectedSize { get; init; }
        public long Written { get; set; }
        public DateTime LastActivityUtc { get; set; } = DateTime.UtcNow;
        public SemaphoreSlim Gate { get; } = new(1, 1);
        public bool Closed { get; set; }
    }

    public BrowserHost(Func<AppSettings> settings, BrowserAccess access, Func<BrowserHello, BrowserHelloResult> hello)
    {
        _settings = settings;
        _access = access;
        _hello = hello;
    }

    AppSettings Settings => _settings();

    // The page's DTLS fingerprint (base64url), once it has reported it.
    public string? Fingerprint { get; private set; }

    public event Action? Ready;

    // Raised when a streamed WebRTC file upload completes directly into the save folder.
    public event Action<ReceivedItem>? ItemReceived;

    // Peer ids of the browsers connected right now.
    public IReadOnlyCollection<string> Online { get; private set; } = [];

    public event Action? OnlineChanged;

    public static string Relay(AppSettings settings) =>
        string.IsNullOrWhiteSpace(settings.RelayUrl) ? DefaultRelay : settings.RelayUrl.Trim().TrimEnd('/');

    public static string Site(AppSettings settings) =>
        string.IsNullOrWhiteSpace(settings.SiteUrl) ? DefaultSite : settings.SiteUrl.Trim();

    // SHA-256 of the host key: the room browsers join.
    public static string Room(string hostKey) => Base64Url(SHA256.HashData(FromBase64Url(hostKey)));

    // The link in the QR code, while a code is open and the page is ready: the room's and the DTLS key's first 22
    // characters, to keep the code small (docs/PROTOCOL.md, "The code"). appInfo adds what the iPhone app needs to
    // pair from the same code.
    public string? JoinLink(string? appInfo = null) =>
        Fingerprint is { } fp && _access.Secret is { } secret
            ? $"{Site(Settings)}#{Codes.OneCode.Short(Room(Settings.HostKey))}.{secret}.{Codes.OneCode.Short(fp)}"
                + (appInfo is null ? "" : "." + appInfo)
            : null;

    // Tells the page to read its config again (a code opened or closed, or the relay changed).
    public void ConfigChanged() => _core?.PostWebMessageAsJson("{\"t\":\"config\"}");

    // Tells the page something was queued, so it sends it now rather than at its next check.
    public void OutboxChanged() => _core?.PostWebMessageAsJson("{\"t\":\"outbox\"}");

    public async Task StartAsync()
    {
        // A window that's never shown, just for the handle WebView2 needs.
        _window = new Window { Width = 0, Height = 0, ShowInTaskbar = false, WindowStyle = WindowStyle.None, Style = new Style(typeof(Window)) };
        var handle = new WindowInteropHelper(_window).EnsureHandle();
        // Its own profile folder, so the DTLS certificate (and so the code's fingerprint) survives updates. Background
        // throttling is off because nobody ever sees this page, but it must answer promptly. The GPU is off because the
        // page draws nothing and data channels don't use it, which saves about 50 MB.
        var options = new CoreWebView2EnvironmentOptions
        {
            AdditionalBrowserArguments = "--disable-background-timer-throttling --disable-renderer-backgrounding --disable-features=IntensiveWakeUpThrottling --disable-gpu --disable-software-rasterizer",
        };
        var profile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Droprr", "BrowserHost");
        var environment = await CoreWebView2Environment.CreateAsync(null, profile, options);
        _controller = await environment.CreateCoreWebView2ControllerAsync(handle);
        _controller.IsVisible = false;
        _core = _controller.CoreWebView2;
        _core.Settings.AreDevToolsEnabled = false;
        _core.Settings.AreDefaultContextMenusEnabled = false;
        _core.Settings.IsStatusBarEnabled = false;
        _core.AddWebResourceRequestedFilter(Origin + "/*", CoreWebView2WebResourceContext.All);
        _core.WebResourceRequested += OnRequest;
        // Only this PC's own page, never anything else.
        _core.NavigationStarting += (_, e) => e.Cancel = !e.Uri.StartsWith(Origin + "/", StringComparison.Ordinal);
        _core.NewWindowRequested += (_, e) => e.Handled = true;
        _core.WebMessageReceived += (_, _) => { };
        _core.ProcessFailed += OnProcessFailed;
        _core.Navigate(Origin + "/host.html");
        // If the page never reports ready (it failed to load, or its script stopped), load it again.
        _watchdog = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(20) };
        _watchdog.Tick += (_, _) =>
        {
            PruneStaleUploads();
            if (Fingerprint is not null)
                _watchdog.Stop();
            else
                _core?.Navigate(Origin + "/host.html");
        };
        _watchdog.Start();
    }

    // The page's process crashed or was killed: it's no longer in the room or talking to any browser, so it's not
    // ready until it reports again. The watchdog reloads it until it does; if the whole browser engine went away,
    // it starts over.
    async void OnProcessFailed(object? sender, CoreWebView2ProcessFailedEventArgs e)
    {
        RequestLog.Note($"browser host: page process failed ({e.ProcessFailedKind}); loading it again");
        ClearUploads();
        Fingerprint = null;
        if (Online.Count > 0)
        {
            Online = [];
            OnlineChanged?.Invoke();
        }
        if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.BrowserProcessExited)
        {
            Dispose();
            try
            {
                await StartAsync();
            }
            catch (Exception ex)
            {
                RequestLog.Note($"browser host: couldn't start again: {ex.Message.ReplaceLineEndings(" ")}");
            }
            return;
        }
        if (e.ProcessFailedKind is CoreWebView2ProcessFailedKind.RenderProcessExited or CoreWebView2ProcessFailedKind.RenderProcessUnresponsive)
            _core?.Navigate(Origin + "/host.html");
        _watchdog?.Start();
    }

    System.Windows.Threading.DispatcherTimer? _watchdog;

    static readonly Dictionary<string, (string Resource, string Type)> Files = new()
    {
        ["/host.html"] = ("Droprr.host.host.html", "text/html; charset=utf-8"),
        ["/host.js"] = ("Droprr.host.host.js", "text/javascript; charset=utf-8"),
        ["/rtc.js"] = ("Droprr.host.rtc.js", "text/javascript; charset=utf-8"),
    };

    async void OnRequest(object? sender, CoreWebView2WebResourceRequestedEventArgs e)
    {
        var deferral = e.GetDeferral();
        Stream? body = null;
        try
        {
            var uri = new Uri(e.Request.Uri);
            var (status, type, responseBody) = await HandleAsync(e.Request.Method, uri, e.Request);
            body = responseBody;
            if (_core?.Environment is { } env)
            {
                e.Response = env.CreateWebResourceResponse(body, status, status == 200 ? "OK" : "Error",
                    $"Content-Type: {type}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff");
                body = null;
            }
        }
        catch (Exception ex)
        {
            RequestLog.Note($"browser host: {e.Request.Method} {new Uri(e.Request.Uri).AbsolutePath} failed: {ex.Message.ReplaceLineEndings(" ")}");
            if (_core?.Environment is { } env)
            {
                try
                {
                    e.Response = env.CreateWebResourceResponse(Json(new { ok = false, error = "error" }), 500, "Error", "Content-Type: application/json");
                }
                catch
                {
                }
            }
        }
        finally
        {
            body?.Dispose();
            try { deferral.Complete(); } catch { }
        }
    }

    static Stream Json(object value) => new MemoryStream(JsonSerializer.SerializeToUtf8Bytes(value, JsonOptions));

    static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    async Task<T?> ReadJsonAsync<T>(CoreWebView2WebResourceRequest request)
    {
        if (request.Content is null)
            return default;
        using var buffer = new MemoryStream();
        await request.Content.CopyToAsync(buffer);
        if (buffer.Length == 0)
            return default;
        return JsonSerializer.Deserialize<T>(buffer.ToArray(), JsonOptions);
    }

    sealed record ReadyBody(string? Fp);
    sealed record StatusBody(List<string>? Browsers);
    sealed record HelloBody(string? Id, string? Name, string? Secret, string? Token);
    sealed record UploadStartBody(string? Name, long? Size, string? Type);

    async Task<(int Status, string Type, Stream Body)> HandleAsync(string method, Uri uri, CoreWebView2WebResourceRequest request)
    {
        const string json = "application/json; charset=utf-8";
        var path = uri.AbsolutePath;
        if (method == "GET" && Files.TryGetValue(path, out var file))
            return (200, file.Type, typeof(BrowserHost).Assembly.GetManifestResourceStream(file.Resource)!);

        var settings = Settings;
        switch (method, path)
        {
            case ("GET", "/api/config"):
                return (200, json, Json(new { relay = Relay(settings), key = settings.HostKey, name = settings.DeviceName, secret = _access.Secret }));
            case ("POST", "/api/ready"):
                var ready = await ReadJsonAsync<ReadyBody>(request);
                if (ready?.Fp is { Length: 43 } fp)
                {
                    Fingerprint = fp;
                    Ready?.Invoke();
                }
                return (200, json, Json(new { ok = true }));
            case ("POST", "/api/status"):
                Online = (await ReadJsonAsync<StatusBody>(request))?.Browsers?.ToList() ?? [];
                OnlineChanged?.Invoke();
                return (200, json, Json(new { ok = true }));
            case ("POST", "/api/invite"):
                // A connected browser's Show QR code: only works when Add a device (PairWindow) is already open here;
                // never opens a new join lease remotely.
                return _access.Secret is not null && JoinLink() is { } invite
                    ? (200, json, Json(new { ok = true, link = invite }))
                    : (200, json, Json(new { ok = false, error = "open Add a device on the computer first" }));
            case ("POST", "/api/hello"):
                var hello = await ReadJsonAsync<HelloBody>(request);
                var result = _hello(new BrowserHello(hello?.Id ?? "", hello?.Name ?? "", hello?.Secret, hello?.Token));
                return (200, json, result.Ok
                    ? Json(new { ok = true, peer = result.PeerId, token = result.Token })
                    : Json(new { ok = false, error = result.Error }));
        }

        // /api/p/<peer id>/...: one browser's sends, streamed uploads, and queue.
        var parts = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length >= 4 && parts[0] == "api" && parts[1] == "p"
            && settings.Peers.Find(p => p.IsBrowser && p.Id == Uri.UnescapeDataString(parts[2])) is { } peer)
        {
            var rest = parts[3..];
            if (method == "POST" && rest is ["send"])
                return await ForwardSendAsync(peer, request);
            if (method == "POST" && rest is ["upload"])
                return await StartUploadAsync(peer, settings, request);
            if (method == "POST" && rest is ["upload", var chunkUploadId])
                return await WriteUploadChunkAsync(peer, Uri.UnescapeDataString(chunkUploadId), request);
            if (method == "POST" && rest is ["upload", var finishUploadId, "finish"])
                return await FinishUploadAsync(peer, Uri.UnescapeDataString(finishUploadId), request);
            if (method == "DELETE" && rest is ["upload", var deleteUploadId])
                return await DeleteUploadAsync(peer, Uri.UnescapeDataString(deleteUploadId));
            if (method == "GET" && rest is ["inbox"])
            {
                var items = Outbox.List(peer.Name).Where(i => i.Peer.Trim().Equals(peer.Name.Trim(), StringComparison.OrdinalIgnoreCase))
                    .Select(i => new { id = i.Id, type = i.Type, name = i.Name, size = i.Size, content = i.Content });
                return (200, json, Json(new { ok = true, items }));
            }
            if (rest is ["inbox", var id] && Outbox.Find(id) is { } found
                && found.Item.Peer.Trim().Equals(peer.Name.Trim(), StringComparison.OrdinalIgnoreCase))
            {
                if (method == "DELETE")
                {
                    Outbox.Delete(id);
                    return (200, json, Json(new { ok = true }));
                }
                if (method == "GET")
                    return await ReadInboxItemAsync(found, uri.Query);
            }
        }
        return (404, json, Json(new { ok = false, error = "not found" }));
    }

    static async Task<(int Status, string Type, Stream Body)> ReadInboxItemAsync((OutboxItem Item, string DataPath) found, string queryString)
    {
        const string json = "application/json; charset=utf-8";
        if (found.Item.Type != "file")
            return (200, "text/plain; charset=utf-8", new MemoryStream(Encoding.UTF8.GetBytes(found.Item.Content ?? "")));

        if (!string.IsNullOrEmpty(queryString))
        {
            var query = QueryHelpers.ParseQuery(queryString);
            if (query.TryGetValue("offset", out var rawOffset) || query.TryGetValue("length", out var rawLength))
            {
                query.TryGetValue("length", out rawLength);
                if (!long.TryParse(rawOffset.ToString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var offset) || offset < 0
                    || !long.TryParse(rawLength.ToString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var length) || length < 0)
                    return (400, json, Json(new { ok = false, error = "invalid offset or length" }));

                var maxRead = (int)Math.Min(length, MaxInboxSliceBytes);
                await using var fileStream = new FileStream(found.DataPath, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete, 81920, useAsync: true);
                if (offset >= fileStream.Length || maxRead == 0)
                    return (200, "application/octet-stream", new MemoryStream(Array.Empty<byte>(), writable: false));

                var toRead = (int)Math.Min(maxRead, fileStream.Length - offset);
                fileStream.Seek(offset, SeekOrigin.Begin);
                var slice = new byte[toRead];
                await fileStream.ReadExactlyAsync(slice);
                return (200, "application/octet-stream", new MemoryStream(slice, writable: false));
            }
        }

        return (200, "application/octet-stream", new FileStream(found.DataPath, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete));
    }

    async Task<(int Status, string Type, Stream Body)> StartUploadAsync(Peer peer, AppSettings settings, CoreWebView2WebResourceRequest request)
    {
        const string json = "application/json; charset=utf-8";
        PruneStaleUploads();

        var headers = request.Headers;
        string? fileName = headers.Contains("X-Droprr-Filename")
            ? Uri.UnescapeDataString(headers.GetHeader("X-Droprr-Filename"))
            : null;
        long? expectedSize = null;
        if (headers.Contains("X-Droprr-Size"))
        {
            if (!long.TryParse(headers.GetHeader("X-Droprr-Size"), NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed) || parsed < 0)
                return (400, json, Json(new { ok = false, error = "invalid X-Droprr-Size" }));
            expectedSize = parsed;
        }
        var mediaType = headers.Contains("Content-Type") ? headers.GetHeader("Content-Type").Split(';')[0].Trim() : "";

        if (request.Content is not null && (string.IsNullOrWhiteSpace(fileName) || expectedSize is null))
        {
            try
            {
                if (await ReadJsonAsync<UploadStartBody>(request) is { } body)
                {
                    if (string.IsNullOrWhiteSpace(fileName) && !string.IsNullOrWhiteSpace(body.Name))
                        fileName = body.Name;
                    if (expectedSize is null && body.Size is { } bodySize)
                    {
                        if (bodySize < 0)
                            return (400, json, Json(new { ok = false, error = "invalid size" }));
                        expectedSize = bodySize;
                    }
                    if (!string.IsNullOrWhiteSpace(body.Type) && (mediaType.Length == 0 || mediaType.Equals("application/json", StringComparison.OrdinalIgnoreCase)))
                        mediaType = body.Type.Split(';')[0].Trim();
                }
            }
            catch (JsonException)
            {
            }
        }

        var folder = settings.ResolveSaveFolder();
        Directory.CreateDirectory(folder);
        if (ReceiverServer.FreeSpace(folder) is { } free && free - (expectedSize ?? 0) < ReceiverServer.MinimumFreeBytes)
            return (507, json, Json(new { ok = false, error = "not enough disk space" }));

        if (!string.IsNullOrWhiteSpace(fileName) && !Path.HasExtension(fileName)
            && ReceiverServer.ExtensionsByMediaType.TryGetValue(mediaType, out var inferredExt))
            fileName += inferredExt;

        var uploadId = Guid.NewGuid().ToString("N");
        var tempPath = Path.Combine(folder, $".droprr-upload-{uploadId}.part");
        var stream = new FileStream(tempPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, useAsync: true);
        _uploads[uploadId] = new ActiveUpload
        {
            Id = uploadId,
            PeerId = peer.Id,
            PeerName = peer.Name,
            Folder = folder,
            FileName = string.IsNullOrWhiteSpace(fileName) ? null : fileName,
            TempPath = tempPath,
            Stream = stream,
            ExpectedSize = expectedSize,
        };
        return (200, json, Json(new { ok = true, upload = uploadId }));
    }

    async Task<(int Status, string Type, Stream Body)> WriteUploadChunkAsync(Peer peer, string uploadId, CoreWebView2WebResourceRequest request)
    {
        const string json = "application/json; charset=utf-8";
        if (!_uploads.TryGetValue(uploadId, out var upload) || upload.PeerId != peer.Id)
            return (404, json, Json(new { ok = false, error = "unknown upload" }));

        var abortReason = "";
        var abortStatus = 400;
        await upload.Gate.WaitAsync();
        try
        {
            if (upload.Closed)
                return (404, json, Json(new { ok = false, error = "unknown upload" }));
            upload.LastActivityUtc = DateTime.UtcNow;
            if (request.Content is not null)
            {
                var buffer = new byte[81920];
                int read;
                while ((read = await request.Content.ReadAsync(buffer)) > 0)
                {
                    if (upload.ExpectedSize is { } expected && upload.Written + read > expected)
                    {
                        abortReason = "upload exceeded expected size";
                        abortStatus = 400;
                        break;
                    }
                    if (upload.ExpectedSize is null
                        && (upload.Written >> 24) != ((upload.Written + read) >> 24)
                        && ReceiverServer.FreeSpace(upload.Folder) is { } free && free < ReceiverServer.MinimumFreeBytes)
                    {
                        abortReason = "not enough disk space";
                        abortStatus = 507;
                        break;
                    }
                    await upload.Stream.WriteAsync(buffer.AsMemory(0, read));
                    upload.Written += read;
                    upload.LastActivityUtc = DateTime.UtcNow;
                }
            }
            if (abortReason.Length > 0)
            {
                _uploads.TryRemove(uploadId, out _);
                await CloseAndDeleteUploadLockedAsync(upload);
                return (abortStatus, json, Json(new { ok = false, error = abortReason }));
            }
        }
        finally
        {
            upload.Gate.Release();
        }
        return (200, json, Json(new { ok = true }));
    }

    async Task<(int Status, string Type, Stream Body)> FinishUploadAsync(Peer peer, string uploadId, CoreWebView2WebResourceRequest request)
    {
        const string json = "application/json; charset=utf-8";
        if (!_uploads.TryGetValue(uploadId, out var upload) || upload.PeerId != peer.Id || !_uploads.TryRemove(uploadId, out _))
            return (404, json, Json(new { ok = false, error = "unknown upload" }));

        string destPath;
        await upload.Gate.WaitAsync();
        try
        {
            if (upload.Closed)
                return (404, json, Json(new { ok = false, error = "unknown upload" }));
            upload.Closed = true;
            await upload.Stream.DisposeAsync();

            if (string.IsNullOrWhiteSpace(upload.FileName))
            {
                if (request.Headers.Contains("X-Droprr-Filename"))
                    upload.FileName = Uri.UnescapeDataString(request.Headers.GetHeader("X-Droprr-Filename"));
                else if (request.Content is not null)
                {
                    try
                    {
                        if (await ReadJsonAsync<UploadStartBody>(request) is { Name.Length: > 0 } body)
                            upload.FileName = body.Name;
                    }
                    catch (JsonException)
                    {
                    }
                }
            }

            var invalidZero = upload.Written <= 0 && upload.ExpectedSize != 0;
            var sizeMismatch = upload.ExpectedSize is { } expected && upload.Written != expected;
            if (invalidZero || sizeMismatch)
            {
                TryDeleteFile(upload.TempPath);
                return (400, json, Json(new { ok = false, error = invalidZero ? "empty body" : "incomplete upload" }));
            }

            Directory.CreateDirectory(upload.Folder);
            var desiredName = string.IsNullOrWhiteSpace(upload.FileName)
                ? $"Droprr {DateTime.Now:yyyy-MM-dd HHmmss}.bin"
                : upload.FileName;
            var (placeholder, uniquePath) = FileNames.CreateUnique(upload.Folder, desiredName, neutralizeShellShortcuts: true);
            destPath = uniquePath;
            await placeholder.DisposeAsync();
            try
            {
                File.Move(upload.TempPath, destPath, overwrite: true);
            }
            catch
            {
                TryDeleteFile(destPath);
                TryDeleteFile(upload.TempPath);
                throw;
            }
        }
        finally
        {
            upload.Gate.Release();
        }

        ReceiverServer.MarkFromInternet(destPath);
        ItemReceived?.Invoke(new ReceivedItem(ItemKind.File, Path.GetFileName(destPath), destPath, null, FromBrowser: true));
        return (200, json, Json(new { ok = true }));
    }

    async Task<(int Status, string Type, Stream Body)> DeleteUploadAsync(Peer peer, string uploadId)
    {
        const string json = "application/json; charset=utf-8";
        if (_uploads.TryGetValue(uploadId, out var upload) && upload.PeerId == peer.Id && _uploads.TryRemove(uploadId, out _))
        {
            await upload.Gate.WaitAsync();
            try
            {
                await CloseAndDeleteUploadLockedAsync(upload);
            }
            finally
            {
                upload.Gate.Release();
            }
        }
        return (200, json, Json(new { ok = true }));
    }

    void PruneStaleUploads()
    {
        var now = DateTime.UtcNow;
        foreach (var (id, upload) in _uploads)
        {
            if (now - upload.LastActivityUtc <= UploadStaleTimeout)
                continue;
            if (_uploads.TryRemove(id, out var stale))
                DisposeUploadBestEffort(stale);
        }
    }

    void ClearUploads()
    {
        foreach (var id in _uploads.Keys.ToList())
        {
            if (_uploads.TryRemove(id, out var upload))
                DisposeUploadBestEffort(upload);
        }
    }

    static async Task CloseAndDeleteUploadLockedAsync(ActiveUpload upload)
    {
        upload.Closed = true;
        try { await upload.Stream.DisposeAsync(); } catch { }
        TryDeleteFile(upload.TempPath);
    }

    static void DisposeUploadBestEffort(ActiveUpload upload)
    {
        if (upload.Gate.Wait(0))
        {
            try
            {
                upload.Closed = true;
                try { upload.Stream.Dispose(); } catch { }
                TryDeleteFile(upload.TempPath);
            }
            finally
            {
                upload.Gate.Release();
            }
            return;
        }

        _ = Task.Run(async () =>
        {
            await upload.Gate.WaitAsync();
            try
            {
                await CloseAndDeleteUploadLockedAsync(upload);
            }
            finally
            {
                upload.Gate.Release();
            }
        });
    }

    static void TryDeleteFile(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); } catch { }
    }

    // Text and small sends from a browser go through this PC's own receiver over loopback, authenticated as that
    // browser, so they're saved, announced, and checked like anything else that arrives.
    async Task<(int, string, Stream)> ForwardSendAsync(Peer peer, CoreWebView2WebResourceRequest request)
    {
        var temp = Path.Combine(Path.GetTempPath(), $"droprr-{Guid.NewGuid():N}.part");
        try
        {
            await using (var target = File.Create(temp))
            {
                if (request.Content is not null)
                    await request.Content.CopyToAsync(target);
            }
            var headers = request.Headers;
            using var message = new HttpRequestMessage(HttpMethod.Post, $"http://localhost:{Settings.Port}/send");
            message.Headers.Authorization = new AuthenticationHeaderValue("Bearer", peer.AcceptToken);
            var content = new StreamContent(new FileStream(temp, FileMode.Open, FileAccess.Read, FileShare.Read, 81920, FileOptions.DeleteOnClose));
            if (headers.Contains("Content-Type"))
                content.Headers.TryAddWithoutValidation("Content-Type", headers.GetHeader("Content-Type"));
            if (headers.Contains("X-Droprr-Filename"))
                message.Headers.TryAddWithoutValidation("X-Droprr-Filename", headers.GetHeader("X-Droprr-Filename"));
            message.Content = content;
            using var response = await Loopback.SendAsync(message);
            var body = await response.Content.ReadAsByteArrayAsync();
            return ((int)response.StatusCode, "application/json; charset=utf-8", new MemoryStream(body));
        }
        finally
        {
            TryDeleteFile(temp);
        }
    }

    public static string NewHostKey() => Base64Url(RandomNumberGenerator.GetBytes(32));

    static string Base64Url(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    static byte[] FromBase64Url(string text)
    {
        var padded = text.Replace('-', '+').Replace('_', '/');
        return Convert.FromBase64String(padded + new string('=', (4 - padded.Length % 4) % 4));
    }

    public void Dispose()
    {
        _watchdog?.Stop();
        ClearUploads();
        _controller?.Close();
        _controller = null;
        _core = null;
        _window?.Close();
        _window = null;
    }
}

public sealed record BrowserHello(string Id, string Name, string? Secret, string? Token);

public sealed record BrowserHelloResult(bool Ok, string? PeerId = null, string? Token = null, string? Error = null);
