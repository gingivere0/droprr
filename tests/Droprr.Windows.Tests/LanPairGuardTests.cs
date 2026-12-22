using System;
using System.Net;
using System.Security.Cryptography;
using Xunit;

namespace Droprr.Tests;

public class LanPairGuardTests
{
    const string FpA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const string FpB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const string NonceA = "1111111111111111111111111111111111111111111111111111111111111111";
    static readonly string CommitA = Convert.ToHexStringLower(SHA256.HashData(Convert.FromHexString(NonceA)));

    static PairSession NewSession(string id, IPAddress remote, DateTime created, string fp = FpA) =>
        new(id, LanPairGuard.StrikeBucket(remote), fp, "dev-" + id, "Phone " + id, DevicePlatform.IOS, CommitA, NonceA, created);

    [Fact]
    public void Link_local_ipv6_addresses_share_one_strike_bucket()
    {
        var a = LanPairGuard.StrikeBucket(IPAddress.Parse("fe80::1"));
        var b = LanPairGuard.StrikeBucket(IPAddress.Parse("fe80::abcd:1234"));
        var scoped = LanPairGuard.StrikeBucket(IPAddress.Parse("fe80::9999:1%7"));
        var upperLinkLocal = LanPairGuard.StrikeBucket(IPAddress.Parse("febf::ffff:1234"));

        Assert.Equal("fe80::/10", a);
        Assert.Equal(a, b);
        Assert.Equal(a, scoped);
        Assert.Equal(a, upperLinkLocal);
    }

    [Fact]
    public void Ula_and_tailscale_ipv6_group_by_64_prefix_while_ipv4s_stay_distinct()
    {
        var ula1 = LanPairGuard.StrikeBucket(IPAddress.Parse("fd12:3456:789a:bcde::1"));
        var ula2 = LanPairGuard.StrikeBucket(IPAddress.Parse("fd12:3456:789a:bcde:aaaa:bbbb:cccc:dddd"));
        var otherSubnet = LanPairGuard.StrikeBucket(IPAddress.Parse("fd12:3456:789a:bcdf::1"));
        Assert.Equal(ula1, ula2);
        Assert.NotEqual(ula1, otherSubnet);

        var ts1 = LanPairGuard.StrikeBucket(IPAddress.Parse("fd7a:115c:a1e0:ab12:0001:0002:0003:0004"));
        var ts2 = LanPairGuard.StrikeBucket(IPAddress.Parse("fd7a:115c:a1e0:ab12:9999:8888:7777:6666"));
        Assert.Equal(ts1, ts2);

        var v4A = LanPairGuard.StrikeBucket(IPAddress.Parse("192.168.1.10"));
        var v4B = LanPairGuard.StrikeBucket(IPAddress.Parse("192.168.1.11"));
        var mappedA = LanPairGuard.StrikeBucket(IPAddress.Parse("::ffff:192.168.1.10"));
        Assert.NotEqual(v4A, v4B);
        Assert.Equal(v4A, mappedA);
    }

    [Fact]
    public void Rotating_link_local_ipv6_cannot_bypass_three_strike_backoff()
    {
        var guard = new LanPairGuard();
        var now = new DateTime(2026, 12, 22, 9, 0, 0, DateTimeKind.Utc);

        guard.RecordRefusal(IPAddress.Parse("fe80::1"), nowUtc: now);
        guard.RecordRefusal(IPAddress.Parse("fe80::2222:3333"), nowUtc: now.AddSeconds(5));
        Assert.False(guard.IsBackedOff(IPAddress.Parse("fe80::9999"), nowUtc: now.AddSeconds(6)));

        guard.RecordRefusal(IPAddress.Parse("fe80::aaaa:bbbb"), nowUtc: now.AddSeconds(10));
        Assert.True(guard.IsBackedOff(IPAddress.Parse("fe80::cccc:dddd"), nowUtc: now.AddSeconds(11)));
        Assert.False(guard.IsBackedOff(IPAddress.Parse("192.168.1.50"), nowUtc: now.AddSeconds(11)));

        // Expires after the 10-minute backoff window.
        Assert.False(guard.IsBackedOff(IPAddress.Parse("fe80::cccc:dddd"), nowUtc: now.AddMinutes(11)));
    }

    [Fact]
    public void Unconfirmed_request_spam_cannot_lock_out_other_devices_and_only_one_prompt_opens()
    {
        var guard = new LanPairGuard();
        var t0 = new DateTime(2026, 12, 22, 9, 0, 0, DateTimeKind.Utc);
        var spammer = IPAddress.Parse("192.168.1.99");
        var legitimate = IPAddress.Parse("192.168.1.20");

        // Spammer opens 2 unconfirmed sessions (the per-bucket limit), then gets 429 on the 3rd.
        Assert.True(guard.TryOpenSession(spammer, NewSession("s1", spammer, t0), out _));
        Assert.True(guard.TryOpenSession(spammer, NewSession("s2", spammer, t0.AddSeconds(1)), out _));
        Assert.False(guard.TryOpenSession(spammer, NewSession("s3", spammer, t0.AddSeconds(2)), out _));

        // Legitimate device on another address is NOT locked out!
        Assert.True(guard.TryOpenSession(legitimate, NewSession("legit", legitimate, t0.AddSeconds(3), FpB), out _));

        // Once the legitimate device confirms, _prompting is true so no other prompt or request can slip in.
        var claim = guard.TryClaimSession(legitimate, "legit", FpB, CommitA, portsValid: true, out var claimed, t0.AddSeconds(4));
        Assert.Equal(LanPairClaim.Ok, claim);
        Assert.Equal("legit", claimed!.Id);
        Assert.False(guard.TryOpenSession(IPAddress.Parse("192.168.1.30"), NewSession("s4", IPAddress.Parse("192.168.1.30"), t0.AddSeconds(5)), out _));
        Assert.Equal(LanPairClaim.Busy, guard.TryClaimSession(spammer, "s1", FpA, CommitA, portsValid: true, out _, t0.AddSeconds(5)));

        guard.EndPrompt();

        // After 30s, unconfirmed sessions expire automatically.
        Assert.Equal(LanPairClaim.NotFound, guard.TryClaimSession(spammer, "s1", FpA, CommitA, portsValid: true, out _, t0.AddSeconds(35)));
        Assert.True(guard.TryOpenSession(spammer, NewSession("s5", spammer, t0.AddSeconds(35)), out _));
    }
}
