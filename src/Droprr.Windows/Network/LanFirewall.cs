using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Droprr;

// The Windows Firewall rule the local network needs: inbound TCP on the HTTPS port, Private networks only.
// Reading rules needs no elevation; adding one takes a single UAC prompt, and only when the person asks.
// Droprr doesn't listen on the LAN until the rule exists, so Windows never asks about each new build itself
// (a "Cancel" there would create a block rule for that copy).
static class LanFirewall
{
    public const string RuleName = "Droprr (local network)";

    // Plain HTTP from Tailscale addresses only (README's manual setup step makes the same rule).
    public const string TailscaleRuleName = "Droprr (Tailscale)";

    const int ProfilePrivate = 2, DirectionIn = 1, ActionBlock = 0, ActionAllow = 1;

    public static bool HasRule(int port) => HasAllowRule(RuleName, port, privateOnly: true);

    public static bool HasTailscaleRule(int port) => HasAllowRule(TailscaleRuleName, port, privateOnly: false);

    static bool HasAllowRule(string name, int port, bool privateOnly)
    {
        try
        {
            foreach (dynamic rule in Policy().Rules)
            {
                if ((string)rule.Name == name && (bool)rule.Enabled && (int)rule.Direction == DirectionIn
                    && (int)rule.Action == ActionAllow && (!privateOnly || ((int)rule.Profiles & ProfilePrivate) != 0)
                    && ((string?)rule.LocalPorts ?? "").Split(',').Contains(port.ToString()))
                    return true;
            }
        }
        catch (Exception ex)
        {
            RequestLog.Note($"local network: couldn't read firewall rules: {ex.Message.ReplaceLineEndings(" ")}");
        }
        return false;
    }

    // Inbound block rules for any Droprr.exe, which Windows makes when someone answers "Cancel" to its
    // "allow access?" prompt. They'd override the allow rule for that copy.
    public static IReadOnlyList<(string Name, string Program)> BlockRules()
    {
        var found = new List<(string, string)>();
        try
        {
            foreach (dynamic rule in Policy().Rules)
            {
                var program = (string?)rule.ApplicationName ?? "";
                if ((int)rule.Direction == DirectionIn && (int)rule.Action == ActionBlock
                    && program.EndsWith("\\Droprr.exe", StringComparison.OrdinalIgnoreCase))
                    found.Add(((string)rule.Name, program));
            }
        }
        catch (Exception ex)
        {
            RequestLog.Note($"local network: couldn't read firewall rules: {ex.Message.ReplaceLineEndings(" ")}");
        }
        return found;
    }

    // Adds the rule (replacing an older one with the same name) and removes Droprr block rules, in one elevated
    // run. Returns whether the rule exists afterward; false if the person declined the UAC prompt.
    public static async Task<bool> AllowAsync(int port)
    {
        if (port is < 1 or > 65535)
            return false;
        List<string[]> commands =
        [
            ["advfirewall", "firewall", "delete", "rule", $"name={RuleName}"],
            ["advfirewall", "firewall", "add", "rule", $"name={RuleName}", "dir=in", "action=allow", "protocol=TCP", $"localport={port}", "profile=private"],
        ];
        AppendDeleteBlockRules(commands);
        if (!await RunElevatedNetshAsync(commands))
            return false;
        var ok = HasRule(port);
        RequestLog.Note($"local network: firewall rule for port {port} {(ok ? "added" : "not added")}");
        return ok;
    }

    // The installer's version: both rules, Tailscale (plain HTTP port, from Tailscale addresses only) and the local
    // network (HTTPS port, private networks only), added or removed in one elevated run. Returns false if the
    // person declined the UAC prompt.
    public static async Task<bool> SetRulesAsync(int port, bool allow)
    {
        if (port is < 1 or > 65535)
            return false;
        List<string[]> commands =
        [
            ["advfirewall", "firewall", "delete", "rule", $"name={RuleName}"],
            ["advfirewall", "firewall", "delete", "rule", $"name={TailscaleRuleName}"],
        ];
        if (allow)
        {
            commands.Add(["advfirewall", "firewall", "add", "rule", $"name={TailscaleRuleName}", "dir=in", "action=allow", "protocol=TCP", $"localport={port}", "remoteip=100.64.0.0/10,fd7a:115c:a1e0::/48"]);
            commands.Add(["advfirewall", "firewall", "add", "rule", $"name={RuleName}", "dir=in", "action=allow", "protocol=TCP", $"localport={LanNetwork.TlsPort(port)}", "profile=private"]);
            AppendDeleteBlockRules(commands);
        }
        if (!await RunElevatedNetshAsync(commands))
            return false;
        RequestLog.Note($"firewall rules {(allow ? "added" : "removed")} for port {port}");
        return !allow || (HasTailscaleRule(port) && HasRule(LanNetwork.TlsPort(port)));
    }

    static void AppendDeleteBlockRules(List<string[]> commands)
    {
        foreach (var (name, program) in BlockRules())
        {
            if (string.IsNullOrWhiteSpace(name) || name.Trim().Equals("all", StringComparison.OrdinalIgnoreCase)
                || string.IsNullOrWhiteSpace(program))
                continue;
            commands.Add(["advfirewall", "firewall", "delete", "rule", $"name={name}", "dir=in", $"program={program}"]);
        }
    }

    // Runs a batch of netsh commands under a single UAC prompt via UTF-16LE Base64 -EncodedCommand in PowerShell,
    // passing every argument as a single-quoted literal (no cmd.exe, no %VAR% or $env expansion) directly to netsh.exe.
    static async Task<bool> RunElevatedNetshAsync(IReadOnlyList<string[]> commands)
    {
        var script = new StringBuilder();
        script.AppendLine("$ErrorActionPreference = 'Continue'");
        script.AppendLine("$netsh = Join-Path $env:SystemRoot 'System32\\netsh.exe'");
        script.AppendLine("function Invoke-Netsh([string[]]$list) {");
        script.AppendLine("  $quoted = foreach ($a in $list) { '\"' + (($a -replace '(\\\\*)\\\"', '$1$1\\\"') -replace '(\\\\+)$', '$1$1') + '\"' }");
        script.AppendLine("  $psi = New-Object System.Diagnostics.ProcessStartInfo($netsh, ($quoted -join ' '))");
        script.AppendLine("  $psi.UseShellExecute = $false");
        script.AppendLine("  $psi.CreateNoWindow = $true");
        script.AppendLine("  $p = [System.Diagnostics.Process]::Start($psi)");
        script.AppendLine("  if ($null -ne $p) { $p.WaitForExit() }");
        script.AppendLine("}");
        foreach (var args in commands)
            script.AppendLine("Invoke-Netsh @(" + string.Join(", ", args.Select(PsSingleQuote)) + ")");

        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script.ToString()));
        var powerShellExe = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        if (!File.Exists(powerShellExe))
            powerShellExe = "powershell.exe";

        var start = new ProcessStartInfo(powerShellExe, $"-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand {encoded}")
        {
            UseShellExecute = true,
            Verb = "runas",
            WindowStyle = ProcessWindowStyle.Hidden,
        };
        try
        {
            using var process = Process.Start(start);
            if (process is not null)
                await process.WaitForExitAsync();
            return true;
        }
        catch (Win32Exception)
        {
            // The UAC prompt was declined.
            return false;
        }
    }

    static string PsSingleQuote(string value) =>
        "'" + value.Replace("\r", "").Replace("\n", "").Replace("'", "''") + "'";

    static dynamic Policy() => Activator.CreateInstance(Type.GetTypeFromProgID("HNetCfg.FwPolicy2", throwOnError: true)!)!;
}
