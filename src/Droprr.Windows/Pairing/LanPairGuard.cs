using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Sockets;

namespace Droprr;

sealed record PairSession(string Id, string Bucket, string Fingerprint, string DeviceId, string Name,
    DevicePlatform Platform, string Commit, string Nonce, DateTime Created);

enum LanPairClaim { Ok, NotFound, Busy, BackedOff, BadNonce, BadPorts }

// Rate limiting and unconfirmed-session tracking for tokenless LAN pairing (ReceiverServer.Pairing.cs).
// Pure BCL so unit tests can exercise IPv6 strike buckets and session limits directly.
sealed class LanPairGuard
{
    public const int MaxPendingSessions = 8;
    public const int MaxPendingPerBucket = 2;
    public const int MaxStrikes = 3;
    public static readonly TimeSpan SessionTimeout = TimeSpan.FromSeconds(30);
    public static readonly TimeSpan BackoffWindow = TimeSpan.FromMinutes(10);

    readonly object _gate = new();
    readonly Dictionary<string, PairSession> _sessions = new();
    readonly Dictionary<string, List<DateTime>> _refusals = new();
    bool _prompting;

    // Normalizes a remote address into a strike and pending-session bucket:
    // - IPv4 (or IPv4-mapped IPv6): exact IPv4 address;
    // - IPv6 link-local (fe80::/10): one shared "fe80::/10" bucket so rotating IIDs cannot bypass the 3-strike limit;
    // - Other IPv6 (fd00::/8 ULA, Tailscale IPv6, etc.): first 8 bytes (/64 prefix).
    public static string StrikeBucket(IPAddress address)
    {
        if (address.IsIPv4MappedToIPv6)
            address = address.MapToIPv4();
        if (address.AddressFamily == AddressFamily.InterNetwork)
            return address.ToString();
        if (address.AddressFamily == AddressFamily.InterNetworkV6)
        {
            var bytes = address.GetAddressBytes();
            if (bytes.Length == 16)
            {
                if (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80)
                    return "fe80::/10";
                return $"v6:{Convert.ToHexStringLower(bytes.AsSpan(0, 8))}/64";
            }
        }
        return address.ToString();
    }

    public bool IsBackedOff(IPAddress remote, DateTime? nowUtc = null)
    {
        var now = nowUtc ?? DateTime.UtcNow;
        var bucket = StrikeBucket(remote);
        lock (_gate)
            return IsBackedOffLocked(bucket, now);
    }

    // Stores an unconfirmed /pair/request session (up to 8 total, max 2 pending per strike bucket, pruning >= 30s).
    // Returns false (429) only when backed off, a confirmation prompt is currently open, or this bucket already has 2 pending.
    public bool TryOpenSession(IPAddress remote, PairSession session, out string? error, DateTime? nowUtc = null)
    {
        var now = nowUtc ?? session.Created;
        var bucket = StrikeBucket(remote);
        lock (_gate)
        {
            if (IsBackedOffLocked(bucket, now))
            {
                error = "too many requests";
                return false;
            }
            PruneSessionsLocked(now);
            if (_prompting)
            {
                error = "another pairing request is waiting";
                return false;
            }
            if (_sessions.Values.Count(s => s.Bucket == bucket) >= MaxPendingPerBucket)
            {
                error = "too many requests";
                return false;
            }
            if (_sessions.Count >= MaxPendingSessions)
            {
                var oldest = _sessions.Values.OrderBy(s => s.Created).First();
                _sessions.Remove(oldest.Id);
            }
            _sessions[session.Id] = session with { Bucket = bucket };
            error = null;
            return true;
        }
    }

    // Validates /pair/confirm under lock and marks _prompting = true so only one confirmation prompt can ever open.
    public LanPairClaim TryClaimSession(IPAddress remote, string? sessionId, string? clientFingerprint,
        string? revealedNonceCommit, bool portsValid, out PairSession? session, DateTime? nowUtc = null)
    {
        var now = nowUtc ?? DateTime.UtcNow;
        var bucket = StrikeBucket(remote);
        lock (_gate)
        {
            session = null;
            if (IsBackedOffLocked(bucket, now))
                return LanPairClaim.BackedOff;
            PruneSessionsLocked(now);
            if (string.IsNullOrEmpty(sessionId) || !_sessions.TryGetValue(sessionId, out var found)
                || clientFingerprint is null || !found.Fingerprint.Equals(clientFingerprint, StringComparison.OrdinalIgnoreCase))
                return LanPairClaim.NotFound;
            if (_prompting)
                return LanPairClaim.Busy;

            _sessions.Remove(sessionId);
            if (revealedNonceCommit is null || !revealedNonceCommit.Equals(found.Commit, StringComparison.OrdinalIgnoreCase))
            {
                AddStrikeLocked(bucket, now);
                if (found.Bucket != bucket)
                    AddStrikeLocked(found.Bucket, now);
                return LanPairClaim.BadNonce;
            }
            if (!portsValid)
                return LanPairClaim.BadPorts;

            _prompting = true;
            session = found;
            return LanPairClaim.Ok;
        }
    }

    public void EndPrompt()
    {
        lock (_gate)
            _prompting = false;
    }

    public void RecordRefusal(IPAddress remote, string? sessionBucket = null, DateTime? nowUtc = null)
    {
        var now = nowUtc ?? DateTime.UtcNow;
        var bucket = StrikeBucket(remote);
        lock (_gate)
        {
            AddStrikeLocked(bucket, now);
            if (sessionBucket is not null && sessionBucket != bucket)
                AddStrikeLocked(sessionBucket, now);
        }
    }

    void PruneSessionsLocked(DateTime now)
    {
        foreach (var expired in _sessions.Values.Where(s => now - s.Created >= SessionTimeout).Select(s => s.Id).ToList())
            _sessions.Remove(expired);
    }

    bool IsBackedOffLocked(string bucket, DateTime now)
    {
        if (!_refusals.TryGetValue(bucket, out var times))
            return false;
        times.RemoveAll(t => now - t > BackoffWindow);
        if (times.Count == 0)
        {
            _refusals.Remove(bucket);
            return false;
        }
        return times.Count >= MaxStrikes;
    }

    void AddStrikeLocked(string bucket, DateTime now)
    {
        if (!_refusals.TryGetValue(bucket, out var times))
            _refusals[bucket] = times = new List<DateTime>();
        times.RemoveAll(t => now - t > BackoffWindow);
        times.Add(now);
    }
}
