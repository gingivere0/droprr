using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Droprr;

static class TailscaleNetwork
{
    static readonly TimeSpan CacheTtl = TimeSpan.FromMinutes(2);
    static readonly object CacheGate = new();
    static string? _cachedDns;
    static DateTime _cachedAtUtc = DateTime.MinValue;
    static int _cacheGeneration;
    static Task<string?>? _inFlight;

    static TailscaleNetwork()
    {
        NetworkChange.NetworkAddressChanged += (_, _) => InvalidateCache();
    }

    public static void InvalidateCache()
    {
        lock (CacheGate)
        {
            _cachedDns = null;
            _cachedAtUtc = DateTime.MinValue;
            _inFlight = null;
            _cacheGeneration++;
        }
    }

    public static bool TryGetCachedMagicDnsName(out string? dns)
    {
        lock (CacheGate)
        {
            if (DateTime.UtcNow - _cachedAtUtc < CacheTtl)
            {
                dns = _cachedDns;
                return true;
            }
            dns = null;
            return false;
        }
    }

    // Tailscale hands out IPv4 addresses from the CGNAT range 100.64.0.0/10.
    public static IReadOnlyList<IPAddress> FindAddresses() => NetworkInterface.GetAllNetworkInterfaces()
        .Where(n => n.OperationalStatus == OperationalStatus.Up)
        .SelectMany(n => n.GetIPProperties().UnicastAddresses)
        .Select(u => u.Address)
        .Where(a => a.AddressFamily == AddressFamily.InterNetwork && LanNetwork.IsTailscale(a))
        .Distinct()
        .ToList();

    // How a peer reaches this PC over Tailscale: its MagicDNS name, else its Tailscale address, else null.
    public static string? OwnHost() => MagicDnsName() ?? FindAddresses().FirstOrDefault()?.ToString();

    public static async Task<string?> OwnHostAsync(CancellationToken cancel = default) =>
        await MagicDnsNameAsync(cancel) ?? FindAddresses().FirstOrDefault()?.ToString();

    // This PC's MagicDNS name from `tailscale status --json`, cached for 2 minutes, or null if unavailable.
    public static string? MagicDnsName()
    {
        if (TryGetCachedMagicDnsName(out var cached))
            return cached;
        return Task.Run(() => MagicDnsNameAsync()).GetAwaiter().GetResult();
    }

    public static async Task<string?> MagicDnsNameAsync(CancellationToken cancel = default)
    {
        Task<string?> lookup;
        lock (CacheGate)
        {
            if (DateTime.UtcNow - _cachedAtUtc < CacheTtl)
                return _cachedDns;
            lookup = _inFlight is { IsCompleted: false } running
                ? running
                : (_inFlight = QueryMagicDnsNameAsync(_cacheGeneration));
        }
        return cancel.CanBeCanceled ? await lookup.WaitAsync(cancel) : await lookup;
    }

    static async Task<string?> QueryMagicDnsNameAsync(int generation)
    {
        string? resolved = null;
        var cli = new[]
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Tailscale", "tailscale.exe"),
            "tailscale.exe",
        }.FirstOrDefault(p => !Path.IsPathRooted(p) || File.Exists(p));

        try
        {
            using var process = Process.Start(new ProcessStartInfo(cli!, "status --json")
            {
                RedirectStandardOutput = true,
                UseShellExecute = false,
                CreateNoWindow = true,
            });
            if (process is not null)
            {
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(3));
                try
                {
                    var outputTask = process.StandardOutput.ReadToEndAsync(cts.Token);
                    await process.WaitForExitAsync(cts.Token);
                    var output = await outputTask;
                    using var json = JsonDocument.Parse(output);
                    var name = json.RootElement.GetProperty("Self").GetProperty("DNSName").GetString()?.TrimEnd('.');
                    resolved = string.IsNullOrEmpty(name) ? null : name;
                }
                catch (OperationCanceledException)
                {
                    try { if (!process.HasExited) process.Kill(); } catch { }
                }
            }
        }
        catch (Exception ex) when (ex is Win32Exception or JsonException or KeyNotFoundException or InvalidOperationException)
        {
            resolved = null;
        }

        lock (CacheGate)
        {
            if (_cacheGeneration == generation)
            {
                _cachedDns = resolved;
                _cachedAtUtc = DateTime.UtcNow;
                _inFlight = null;
            }
        }
        return resolved;
    }
}
