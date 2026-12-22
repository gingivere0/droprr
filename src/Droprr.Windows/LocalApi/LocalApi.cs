using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace Droprr;

// The local API (docs/PROTOCOL.md, "Local API"): tools on this computer, such as the Droprr MCP server for AI
// assistants, list this PC's devices and send to them through the app. It answers only this PC, and only with
// the local token, which works for nothing else. This file is the part that needs no app: the request's shape,
// the answers, and the connection file. ReceiverServer.Local.cs serves it.
public static class LocalApi
{
    // Where the app writes its address and the local token, next to settings.json. Readable only by this
    // Windows account, like the rest of %APPDATA%.
    public const string ConnectionFileName = "local-api.json";

    // A JSON text item may be up to 16 MB (docs/PROTOCOL.md, "Errors"); the rest of the request is small.
    public const long MaxSendBody = 17 * 1024 * 1024;

    public const string SendShape = """{"to": "<device name>", "text": "...", "files": ["<absolute path>"]}""";

    public sealed record SendRequest(Peer Peer, string Text, IReadOnlyList<string> Files);

    public sealed record Failure(int Status, string Error);

    // Writes the connection file the MCP server reads: the plain HTTP address on loopback and the local token.
    public static void WriteConnectionFile(string folder, int port, string token)
    {
        Directory.CreateDirectory(folder);
        var path = Path.Combine(folder, ConnectionFileName);
        var temp = path + ".tmp";
        File.WriteAllText(temp, JsonSerializer.Serialize(new { url = $"http://127.0.0.1:{port}", token }));
        File.Move(temp, path, overwrite: true);
    }

    // GET /local/devices: this device's name, and each device it knows. "kind" says how a send reaches it:
    // a computer directly, a phone or browser usually through its queue ("waiting" items so far).
    public static object Devices(string ownName, IEnumerable<Peer> peers, Func<Peer, int> waiting) => new
    {
        ok = true,
        name = ownName,
        devices = peers.Select(peer => new
        {
            name = peer.Name,
            platform = peer.Platform == DevicePlatform.Unknown ? "unknown" : peer.Platform.ToWire(),
            kind = peer.IsBrowser ? "browser" : peer.IsQueueOnly ? "phone" : "computer",
            paired = peer.IsPaired,
            waiting = peer.IsQueueOnly ? waiting(peer) : 0,
        }).ToList(),
    };

    static readonly HashSet<string> BlockedExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".pem", ".key", ".pfx", ".p12", ".ppk", ".kdbx", ".jks", ".keystore",
    };

    // Blocks hidden dot-paths, private keys / credential stores, Droprr's own data folders, and protected Windows
    // profile/system directories (except Path.GetTempPath(), which the MCP server's send_file_content uses),
    // checking both the requested path and any symlink or junction targets along it.
    public static bool IsBlockedLocalPath(string path, out string reason)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            reason = "invalid file path";
            return true;
        }
        var trimmed = path.Trim();
        if (trimmed.StartsWith(@"\\.\", StringComparison.Ordinal) || trimmed.StartsWith(@"\\?\", StringComparison.Ordinal))
        {
            reason = "device paths are not allowed";
            return true;
        }

        string fullPath;
        try
        {
            fullPath = Path.GetFullPath(path);
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            reason = "invalid file path";
            return true;
        }

        var tempRoots = AllowedTempRoots();
        foreach (var candidate in ResolveCandidatePaths(fullPath))
        {
            if (IsBlockedSinglePath(candidate, tempRoots, out reason))
                return true;
        }
        reason = "";
        return false;
    }

    static List<string> AllowedTempRoots()
    {
        var roots = new List<string>();
        try
        {
            var temp = Path.TrimEndingDirectorySeparator(Path.GetFullPath(Path.GetTempPath()));
            roots.Add(temp);
            foreach (var resolved in ResolveCandidatePaths(temp))
            {
                var clean = Path.TrimEndingDirectorySeparator(resolved);
                if (!roots.Contains(clean, StringComparer.OrdinalIgnoreCase))
                    roots.Add(clean);
            }
        }
        catch (Exception ex) when (ex is ArgumentException or IOException or UnauthorizedAccessException)
        {
        }
        return roots;
    }

    // Returns `fullPath` plus every intermediate and final path produced by resolving symlinks/junctions (and 8.3
    // short names when present) on ancestor directories and on the target file itself.
    static List<string> ResolveCandidatePaths(string fullPath)
    {
        var candidates = new List<string> { fullPath };
        var currentPath = fullPath;
        for (var hop = 0; hop < 16; hop++)
        {
            var nextPath = ResolveNextHop(currentPath, candidates);
            if (nextPath is null)
                break;
            if (!candidates.Contains(nextPath, StringComparer.OrdinalIgnoreCase))
                candidates.Add(nextPath);
            currentPath = nextPath;
        }
        return candidates;
    }

    static string? ResolveNextHop(string fullPath, List<string> candidates)
    {
        var root = Path.GetPathRoot(fullPath) ?? "";
        if (root.Length == 0 || fullPath.Length < root.Length)
            return null;
        var segments = fullPath[root.Length..].Split(
            [Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar],
            StringSplitOptions.RemoveEmptyEntries);
        var current = root;
        var expanded83 = false;
        for (var i = 0; i < segments.Length; i++)
        {
            var segment = segments[i];
            if (segment.Contains('~') && Directory.Exists(current))
            {
                try
                {
                    var actual = new DirectoryInfo(current).EnumerateFileSystemInfos(segment).FirstOrDefault()?.Name;
                    if (!string.IsNullOrEmpty(actual) && !actual.Equals(segment, StringComparison.OrdinalIgnoreCase))
                    {
                        segment = actual;
                        expanded83 = true;
                    }
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
                {
                }
            }

            var combined = Path.Combine(current, segment);
            var isLast = i == segments.Length - 1;
            try
            {
                FileSystemInfo? target = null;
                if (!isLast && Directory.Exists(combined))
                    target = new DirectoryInfo(combined).ResolveLinkTarget(returnFinalTarget: true);
                else if (isLast && File.Exists(combined))
                    target = new FileInfo(combined).ResolveLinkTarget(returnFinalTarget: true);
                else if (isLast && Directory.Exists(combined))
                    target = new DirectoryInfo(combined).ResolveLinkTarget(returnFinalTarget: true);

                if (target is not null)
                {
                    var resolved = Path.GetFullPath(target.FullName);
                    var rebuilt = isLast ? resolved : Path.Combine([resolved, .. segments[(i + 1)..]]);
                    if (!candidates.Contains(rebuilt, StringComparer.OrdinalIgnoreCase))
                        return rebuilt;
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
            {
            }
            current = combined;
        }
        return expanded83 && !candidates.Contains(current, StringComparer.OrdinalIgnoreCase) ? current : null;
    }

    static bool IsBlockedSinglePath(string fullPath, IReadOnlyList<string> tempRoots, out string reason)
    {
        var root = Path.GetPathRoot(fullPath) ?? "";
        var segments = fullPath[root.Length..].Split(
            [Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar],
            StringSplitOptions.RemoveEmptyEntries);
        foreach (var rawSegment in segments)
        {
            if (rawSegment.Contains(':'))
            {
                reason = "alternate data streams are not allowed";
                return true;
            }
            var segment = rawSegment.TrimEnd(' ');
            if (segment.StartsWith('.'))
            {
                reason = $"hidden or dot-prefixed paths cannot be sent through the local API ({segment})";
                return true;
            }
        }

        var fileName = (segments.Length > 0 ? segments[^1] : Path.GetFileName(fullPath)).TrimEnd('.', ' ');
        if (fileName.StartsWith("NTUSER.DAT", StringComparison.OrdinalIgnoreCase))
        {
            reason = "Windows user registry hive (NTUSER.DAT) cannot be sent through the local API";
            return true;
        }
        var extension = Path.GetExtension(fileName);
        if (BlockedExtensions.Contains(extension))
        {
            reason = $"private keys and credential stores ({extension}) cannot be sent through the local API";
            return true;
        }

        var appData = NonEmptyFolders(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            Environment.GetEnvironmentVariable("APPDATA"));
        var localAppData = NonEmptyFolders(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            Environment.GetEnvironmentVariable("LOCALAPPDATA"));

        // Droprr's own state and temp folders are always blocked, even under Path.GetTempPath().
        foreach (var folder in appData.Concat(localAppData).Concat(tempRoots))
        {
            if (IsSameOrUnder(fullPath, Path.Combine(folder, "Droprr")))
            {
                reason = "Droprr's own data files cannot be sent through the local API";
                return true;
            }
        }

        var inAllowedTemp = tempRoots.Any(temp => IsStrictlyUnder(fullPath, temp));
        if (!inAllowedTemp)
        {
            var protectedRoots = appData
                .Concat(localAppData)
                .Concat(NonEmptyFolders(
                    Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                    Environment.GetEnvironmentVariable("WINDIR"),
                    Environment.GetEnvironmentVariable("SystemRoot"),
                    Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
                    Environment.GetEnvironmentVariable("ProgramData")));
            foreach (var protectedRoot in protectedRoots)
            {
                if (IsSameOrUnder(fullPath, protectedRoot))
                {
                    reason = "files in system or application data folders cannot be sent through the local API";
                    return true;
                }
            }
        }

        reason = "";
        return false;
    }

    static IEnumerable<string> NonEmptyFolders(params string?[] paths)
    {
        var result = new List<string>();
        foreach (var path in paths)
        {
            if (string.IsNullOrWhiteSpace(path))
                continue;
            try
            {
                var full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
                if (!result.Contains(full, StringComparer.OrdinalIgnoreCase))
                    result.Add(full);
            }
            catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
            {
            }
        }
        return result;
    }

    static bool IsStrictlyUnder(string candidatePath, string folderPath)
    {
        var folder = Path.TrimEndingDirectorySeparator(folderPath);
        var candidate = Path.TrimEndingDirectorySeparator(candidatePath);
        return candidate.Length > folder.Length
            && candidate.StartsWith(folder, StringComparison.OrdinalIgnoreCase)
            && (candidate[folder.Length] == Path.DirectorySeparatorChar || candidate[folder.Length] == Path.AltDirectorySeparatorChar);
    }

    static bool IsSameOrUnder(string candidatePath, string folderPath) =>
        Path.TrimEndingDirectorySeparator(candidatePath).Equals(Path.TrimEndingDirectorySeparator(folderPath), StringComparison.OrdinalIgnoreCase)
        || IsStrictlyUnder(candidatePath, folderPath);

    // POST /local/send's body, {"to": "<device name>", "text": "...", "files": ["<absolute path>", ...]}, checked
    // against this PC's devices and files. Text that is a single http(s) link is sent as a link.
    public static (SendRequest? Request, Failure? Failure) ParseSend(JsonElement body, PeerList peers)
    {
        if (body.ValueKind != JsonValueKind.Object)
            return Fail(400, $"body must be JSON: {SendShape}");
        if (!body.TryGetProperty("to", out var to) || to.ValueKind != JsonValueKind.String || to.GetString()!.Trim().Length == 0)
            return Fail(400, "missing \"to\": the name of the device to send to");
        var name = to.GetString()!.Trim();
        if (peers.FindByName(name) is not { } peer)
            return Fail(404, peers.Count == 0
                ? $"no device named \"{name}\": this computer has no devices yet. Pair one in Droprr first."
                : $"no device named \"{name}\". Devices: {string.Join(", ", peers.Select(p => p.Name))}");
        if (!peer.IsPaired)
            return Fail(409, $"{peer.Name} isn't paired. Scan its code or enter its token in Droprr's Settings.");

        var text = "";
        if (body.TryGetProperty("text", out var textValue) && textValue.ValueKind != JsonValueKind.Null)
        {
            if (textValue.ValueKind != JsonValueKind.String)
                return Fail(400, "\"text\" must be a string");
            text = textValue.GetString()!.Trim();
        }

        var files = new List<string>();
        if (body.TryGetProperty("files", out var filesValue) && filesValue.ValueKind != JsonValueKind.Null)
        {
            if (filesValue.ValueKind != JsonValueKind.Array)
                return Fail(400, "\"files\" must be an array of absolute paths");
            foreach (var file in filesValue.EnumerateArray())
            {
                if (file.ValueKind != JsonValueKind.String || !Path.IsPathFullyQualified(file.GetString()!))
                    return Fail(400, "each of \"files\" must be an absolute path");
                var path = file.GetString()!;
                if (IsBlockedLocalPath(path, out var blockedReason))
                    return Fail(403, blockedReason);
                if (Directory.Exists(path))
                    return Fail(400, $"{path} is a folder. Only files can be sent.");
                if (!File.Exists(path))
                    return Fail(400, $"no file at {path}");
                files.Add(path);
            }
        }

        if (text.Length == 0 && files.Count == 0)
            return Fail(400, "nothing to send: give \"text\", \"files\", or both");
        return (new SendRequest(peer, text, files), null);
    }

    static (SendRequest?, Failure?) Fail(int status, string error) => (null, new Failure(status, error));
}
