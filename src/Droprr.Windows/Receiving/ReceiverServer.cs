using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.StaticFiles;
using Microsoft.Extensions.Logging;

namespace Droprr;

public enum ItemKind { File, Text, Url }

public sealed record ReceivedItem(ItemKind Kind, string Display, string? Path, string? Content, bool FromBrowser = false);

public sealed record TransferProgress(Guid Id, long Received, long? Total, bool Done);

// The receiver described in docs/PROTOCOL.md: plain HTTP on loopback and Tailscale addresses, plus HTTPS on the
// next port for the local network when it's turned on and the firewall allows it.
sealed partial class ReceiverServer : IAsyncDisposable
{
    static readonly string Version =
        typeof(ReceiverServer).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion.Split('+')[0]
        ?? "0.0.0";

    // Read on every request, so pairings and Settings changes apply without restarting the receiver.
    readonly Func<AppSettings> _settings;
    WebApplication? _app;

    public ReceiverServer(Func<AppSettings> settings) => _settings = settings;

    AppSettings Settings => _settings();

    // The peer whose device token authenticated the request; absent for the main token.
    const string DevicePeerKey = "droprr.devicePeer";
    const string BrowserPeerKey = "droprr.browserPeer";

    static string? DevicePeer(HttpContext context) => context.Items[DevicePeerKey] as string;

    bool IsFromBrowser(HttpContext context) =>
        context.Items[WebCookie] is string
        || context.Items[BrowserPeerKey] is true
        || (DevicePeer(context) is { } peerName
            && Settings.Peers.Find(p => p.IsBrowser && p.Name.Trim().Equals(peerName.Trim(), StringComparison.OrdinalIgnoreCase)) is not null);

    // Set when POST /pair authenticated with the one code's join secret instead of a token.
    const string JoinKey = "droprr.join";

    public event Action<ReceivedItem>? ItemReceived;

    // Raised on a server thread with the device name a phone asked for in GET /inbox.
    public event Action<string>? InboxPolled;

    // Raised on a server thread when a device calls POST /pair. Handlers must save the peer before
    // returning, since the caller may use its new token right away.
    public event Action<PairRequest>? PairRequested;

    // Raised on a server thread, at most every 200 ms per request, and once more when it ends.
    public event Action<TransferProgress>? ReceiveProgress;

    public IReadOnlyList<IPAddress> TailscaleAddresses { get; private set; } = [];

    // Whether HTTPS for the local network is listening, and on which port.
    public bool LanListening { get; private set; }
    public int TlsPort => LanNetwork.TlsPort(Settings.Port);

    // For tests: listen on loopback only (HTTP and HTTPS), without needing the firewall rule.
    internal bool LoopbackOnly { get; init; }

    // Plain HTTP only, even with Local network on (when the HTTPS port couldn't be opened).
    public bool WithoutLan { get; init; }

    public async Task StartAsync()
    {
        TailscaleAddresses = TailscaleNetwork.FindAddresses();
        if (TailscaleAddresses.Count > 0)
            _ = Task.Run(async () => _magicDns = await TailscaleNetwork.MagicDnsNameAsync());
        var port = Settings.Port;
        var tlsPort = TlsPort;
        var lan = Settings.LocalNetwork && !WithoutLan && tlsPort <= 65535 && (LoopbackOnly || LanFirewall.HasRule(tlsPort));
        var certificate = lan ? DeviceIdentity.Certificate(Settings) : null;

        var builder = WebApplication.CreateSlimBuilder(new WebApplicationOptions
        {
            ContentRootPath = AppContext.BaseDirectory,
        });
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(kestrel =>
        {
            kestrel.Limits.MaxRequestBodySize = null;
            kestrel.ListenLocalhost(port);
            foreach (var address in LoopbackOnly ? [] : TailscaleAddresses)
                kestrel.Listen(address, port);
            if (certificate is not null)
            {
                void Https(Microsoft.AspNetCore.Server.Kestrel.Core.ListenOptions listen)
                {
                    // Dropped before the TLS handshake: anything but loopback, Tailscale, and private LAN ranges.
                    listen.Use(next => connection =>
                    {
                        if (!LanNetwork.IsAllowedRemote((connection.RemoteEndPoint as IPEndPoint)?.Address))
                        {
                            connection.Abort();
                            return Task.CompletedTask;
                        }
                        return next(connection);
                    });
                    // Devices present their own certificate as a client certificate; LAN pairing takes the requester's
                    // identity from it. It's checked by fingerprint where it matters, not by a chain.
                    listen.UseHttps(new Microsoft.AspNetCore.Server.Kestrel.Https.HttpsConnectionAdapterOptions
                    {
                        ServerCertificate = certificate,
                        ClientCertificateMode = Microsoft.AspNetCore.Server.Kestrel.Https.ClientCertificateMode.AllowCertificate,
                        ClientCertificateValidation = (_, _, _) => true,
                        HandshakeTimeout = TimeSpan.FromSeconds(10),
                    });
                }
                if (LoopbackOnly)
                    kestrel.ListenLocalhost(tlsPort, Https);
                else
                    kestrel.ListenAnyIP(tlsPort, Https);
            }
        });

        var app = builder.Build();
        app.Use(async (context, next) =>
        {
            await next(context);
            RequestLog.Write(context);
        });
        app.Use(async (context, next) =>
        {
            // The local API has its own token, and answers only this PC.
            if (IsLocalPath(context.Request.Path))
            {
                IResult result;
                try
                {
                    result = await HandleLocalAsync(context);
                }
                catch (Exception ex) when (!context.RequestAborted.IsCancellationRequested)
                {
                    RequestLog.WriteError(context, ex);
                    result = Error("receiver error", StatusCodes.Status500InternalServerError);
                }
                await result.ExecuteAsync(context);
                return;
            }
            // LAN pairing is the one exchange without a token, and only over HTTPS.
            var pairRequest = context.Request.Path.Equals("/pair/request", StringComparison.OrdinalIgnoreCase);
            if (pairRequest || context.Request.Path.Equals("/pair/confirm", StringComparison.OrdinalIgnoreCase))
            {
                IResult result;
                try
                {
                    result = certificate is not null && context.Connection.LocalPort == tlsPort && HttpMethods.IsPost(context.Request.Method)
                        ? await (pairRequest ? LanPairRequestAsync(context) : LanPairConfirmAsync(context))
                        : Error("not found", StatusCodes.Status404NotFound);
                }
                catch (Exception ex) when (!context.RequestAborted.IsCancellationRequested)
                {
                    RequestLog.WriteError(context, ex);
                    result = Error("receiver error", StatusCodes.Status500InternalServerError);
                }
                await result.ExecuteAsync(context);
                return;
            }
            // Browser access: the page and its code exchange need no token.
            if (IsWebPath(context.Request.Path))
            {
                IResult result;
                try
                {
                    result = await HandleWebAsync(context);
                }
                catch (Exception ex) when (!context.RequestAborted.IsCancellationRequested)
                {
                    RequestLog.WriteError(context, ex);
                    result = Error("receiver error", StatusCodes.Status500InternalServerError);
                }
                await result.ExecuteAsync(context);
                return;
            }
            string? devicePeer;
            if (CookieAllowed(context.Request) && CookiePeer(context.Request) is { } browser)
            {
                devicePeer = browser;
                context.Items[WebCookie] = browser;
            }
            // The one code: POST /pair may use the open join secret instead of a token, so the code never needs
            // the main token. The caller still gets its own device token.
            else if (HttpMethods.IsPost(context.Request.Method) && context.Request.Path.Equals("/pair", StringComparison.OrdinalIgnoreCase)
                     && context.Request.Headers.Authorization.Count == 0 && BrowserAccess?.IsSecret(context.Request.Headers["X-Droprr-Join"].ToString()) == true)
            {
                devicePeer = null;
                context.Items[JoinKey] = true;
            }
            else if (!TryAuthenticate(context, certificate is not null && context.Connection.LocalPort == tlsPort, out devicePeer, out var isBrowserPeer))
            {
                context.Response.Headers.WWWAuthenticate = "Bearer";
                await Error("unauthorized", StatusCodes.Status401Unauthorized).ExecuteAsync(context);
                return;
            }
            else if (isBrowserPeer)
            {
                context.Items[BrowserPeerKey] = true;
            }
            if (devicePeer is not null)
                context.Items[DevicePeerKey] = devicePeer;
            try
            {
                await next(context);
            }
            catch (Exception ex) when (!context.Response.HasStarted && !context.RequestAborted.IsCancellationRequested)
            {
                // The detail stays in the local log; peers only learn that something failed.
                RequestLog.WriteError(context, ex);
                await Error("receiver error", StatusCodes.Status500InternalServerError).ExecuteAsync(context);
            }
        });
        app.MapGet("/ping", (HttpContext context) => context.Items[WebCookie] is string browser ? WebPing(context, browser) : Results.Json(new
        {
            name = Settings.DeviceName, version = Version, platform = OwnDevice.Platform.ToWire(), protocol = 2,
            id = Settings.DeviceId, fp = DeviceIdentity.Fingerprint(Settings), tlsPort = LanListening ? tlsPort : (int?)null,
        }));
        app.MapFallback(() => Error("not found", StatusCodes.Status404NotFound));
        app.MapPost("/send", (Func<HttpContext, Task<IResult>>)HandleSendAsync);
        app.MapPost("/pair", (Func<HttpContext, Task<IResult>>)PairAsync);
        app.MapGet("/inbox", (Func<HttpContext, IResult>)ListInbox);
        app.MapGet("/inbox/{id}", (Func<HttpContext, string, IResult>)DownloadInboxItem);
        app.MapDelete("/inbox/{id}", (Func<HttpContext, string, IResult>)DeleteInboxItem);

        await app.StartAsync();
        _app = app;
        LanListening = certificate is not null;
        WriteLocalConnectionFile();
    }

    // Accepts the main token or any peer's device token, comparing against every one in constant time.
    // devicePeer names the peer whose device token matched, or is null for the main token. Over the HTTPS LAN
    // listener, a non-browser peer with a pinned certificate must also present that certificate.
    bool TryAuthenticate(HttpContext context, bool isTlsListener, out string? devicePeer, out bool isBrowser)
    {
        devicePeer = null;
        isBrowser = false;
        var header = context.Request.Headers.Authorization.ToString();
        if (!header.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
            return false;
        var given = Encoding.UTF8.GetBytes(header["Bearer ".Length..].Trim());
        var settings = Settings;
        var clientFingerprint = isTlsListener ? ClientFingerprint(context) : null;
        var main = Matches(given, settings.Token);
        foreach (var peer in settings.Peers)
        {
            if (!Matches(given, peer.AcceptToken))
                continue;
            if (isTlsListener && !peer.IsBrowser && peer.Fingerprint.Length == 64
                && (clientFingerprint is null || !MatchesHex(clientFingerprint, peer.Fingerprint)))
                continue;
            if (devicePeer is null)
            {
                devicePeer = peer.Name;
                isBrowser = peer.IsBrowser;
            }
        }
        foreach (var (token, peerName) in _pendingTokens)
        {
            if (Matches(given, token))
                devicePeer ??= peerName;
        }
        if (main)
        {
            devicePeer = null;
            isBrowser = false;
        }
        return main || devicePeer is not null;
    }

    static bool MatchesHex(string a, string b) =>
        a.Length == b.Length
        && CryptographicOperations.FixedTimeEquals(
            Encoding.ASCII.GetBytes(a.ToLowerInvariant()),
            Encoding.ASCII.GetBytes(b.ToLowerInvariant()));

    // Device tokens offered in a LAN pairing this PC started, accepted while it's in progress (the device may call
    // back before it answers): token -> the name the peer will be saved under.
    readonly System.Collections.Concurrent.ConcurrentDictionary<string, string> _pendingTokens = new();

    public void AcceptPendingToken(string token, string peerName) => _pendingTokens[token] = peerName;

    public void ForgetPendingToken(string token) => _pendingTokens.TryRemove(token, out _);

    // Refuses bodies over `max` bytes (413), for requests that are small by nature.
    static void LimitBody(HttpContext context, long max)
    {
        if (context.Features.Get<Microsoft.AspNetCore.Http.Features.IHttpMaxRequestBodySizeFeature>() is { IsReadOnly: false } limit)
            limit.MaxRequestBodySize = max;
    }

    // A small JSON body (at most `max` bytes), or the 400 to answer with, which shows the expected `shape`.
    static async Task<(T? Body, IResult? Error)> ReadJsonAsync<T>(HttpContext context, long max, string shape) where T : class
    {
        try
        {
            LimitBody(context, max);
            return (await context.Request.ReadFromJsonAsync<T>(context.RequestAborted), null);
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException or BadHttpRequestException)
        {
            return (null, Error($"body must be JSON: {shape}", StatusCodes.Status400BadRequest));
        }
    }

    static bool Matches(byte[] given, string token) =>
        token.Length > 0 & CryptographicOperations.FixedTimeEquals(given, Encoding.UTF8.GetBytes(token));

    // With a device token, only that peer's queue (?for= is ignored); with the main token, the queue named by ?for=.
    IResult ListInbox(HttpContext context)
    {
        var device = DevicePeer(context);
        if (device is null)
        {
            device = context.Request.Query["for"].ToString().Trim();
            if (device.Length == 0)
                return Error("missing ?for=<device name>", StatusCodes.Status400BadRequest);
            InboxPolled?.Invoke(device);
        }

        // Different names can share a folder once cleaned up for the file system, so filter by the exact name too.
        var items = Outbox.List(device).Where(item => item.Peer.Trim().Equals(device.Trim(), StringComparison.OrdinalIgnoreCase)).Select(item => item.Type == "file"
            ? (object)new { id = item.Id, type = item.Type, name = item.Name, size = item.Size, created = Iso8601(item.Created) }
            : new { id = item.Id, type = item.Type, name = item.Name, size = item.Size, content = item.Content, created = Iso8601(item.Created) });
        return Results.Json(new { ok = true, items });
    }

    // An item visible to this request: any queue for the main token, only its own queue for a device token.
    static (OutboxItem Item, string DataPath)? FindInboxItem(HttpContext context, string id) =>
        Outbox.Find(id) is { } found
        && (DevicePeer(context) is not { } peer || found.Item.Peer.Trim().Equals(peer.Trim(), StringComparison.OrdinalIgnoreCase))
            ? found
            : null;

    static IResult DeleteInboxItem(HttpContext context, string id) =>
        FindInboxItem(context, id) is not null && Outbox.Delete(id)
            ? Results.Json(new { ok = true })
            : Error("unknown or expired item", StatusCodes.Status404NotFound);

    static IResult DownloadInboxItem(HttpContext context, string id)
    {
        if (FindInboxItem(context, id) is not { } found)
            return Error("unknown or expired item", StatusCodes.Status404NotFound);
        if (found.Item.Type != "file")
            return Results.Text(found.Item.Content, "text/plain; charset=utf-8");

        if (!ContentTypes.TryGetContentType(found.Item.Name, out var contentType))
            contentType = "application/octet-stream";
        var stream = new FileStream(found.DataPath, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete, 81920, useAsync: true);
        context.Response.Headers.XContentTypeOptions = "nosniff";
        // Browser access's View: photos and videos only, in a sandbox so nothing in the file can act as the page.
        if (context.Request.Query["inline"] == "1" && InlineTypes.Contains(contentType))
        {
            context.Response.Headers.ContentSecurityPolicy = "sandbox; default-src 'none'; img-src 'self'; media-src 'self'";
            return Results.Stream(stream, contentType, enableRangeProcessing: true);
        }
        return Results.Stream(stream, contentType, found.Item.Name, enableRangeProcessing: true);
    }

    static readonly FileExtensionContentTypeProvider ContentTypes = new();

    static string Iso8601(DateTime time) =>
        time.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);

    static IResult Error(string message, int status) => Results.Json(new { ok = false, error = message }, statusCode: status);

    public async ValueTask DisposeAsync()
    {
        if (_app is null)
            return;
        try { await _app.StopAsync(); } catch { /* already stopping */ }
        await _app.DisposeAsync();
        _app = null;
    }
}
