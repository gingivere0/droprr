using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Droprr;

public sealed record OutboxItem(string Id, string Peer, string Type, string Name, long Size, string? Content, DateTime Created);

// Items queued for phones and browsers, which pull them through the /inbox endpoints (docs/PROTOCOL.md, "Inbox").
// Lives in %APPDATA%\Droprr\outbox\<peer>\ as <id>.json metadata plus <id>.data for files, so the
// Send To process and the tray process can share it.
static class Outbox
{
    public static readonly TimeSpan Lifetime = TimeSpan.FromDays(7);

    static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    sealed record CachedItem(DateTime LastWriteUtc, long Length, OutboxItem Item);

    static readonly object CacheGate = new();
    static readonly Dictionary<string, CachedItem> Cache = new(StringComparer.OrdinalIgnoreCase);

    public static string Root => Path.Combine(SettingsStore.Folder, "outbox");

    static string PeerFolder(string peer) => Path.Combine(Root, FileNames.Sanitize(peer.Trim().ToLowerInvariant()));

    public static async Task<OutboxItem> EnqueueFileAsync(string peer, string sourcePath, IProgress<long>? progress = null, CancellationToken cancel = default)
    {
        var folder = PeerFolder(peer);
        Directory.CreateDirectory(folder);
        var id = Guid.NewGuid().ToString();
        var dataPath = Path.Combine(folder, id + ".data");
        try
        {
            await using var source = File.OpenRead(sourcePath);
            await using var target = File.Create(dataPath);
            await new ProgressStream(source, n => progress?.Report(n)).CopyToAsync(target, cancel);
        }
        catch
        {
            TryDelete(dataPath);
            throw;
        }

        var item = new OutboxItem(id, peer, "file", Path.GetFileName(sourcePath), new FileInfo(dataPath).Length, null, DateTime.UtcNow);
        WriteMetadata(folder, item);
        return item;
    }

    public static OutboxItem EnqueueText(string peer, string type, string content)
    {
        var folder = PeerFolder(peer);
        Directory.CreateDirectory(folder);
        var item = new OutboxItem(Guid.NewGuid().ToString(), peer, type, type == "url" ? "Link" : "Text",
            Encoding.UTF8.GetByteCount(content), content, DateTime.UtcNow);
        WriteMetadata(folder, item);
        return item;
    }

    // Oldest first, after dropping anything past its lifetime.
    public static IReadOnlyList<OutboxItem> List(string peer) =>
        ListFolder(PeerFolder(peer))
            .OrderBy(i => i.Created)
            .ThenBy(i => i.Id, StringComparer.Ordinal)
            .ToList();

    public static (OutboxItem Item, string DataPath)? Find(string id)
    {
        if (!Guid.TryParse(id, out var guid) || !Directory.Exists(Root))
            return null;
        id = guid.ToString();
        var suffix = Path.DirectorySeparatorChar + id + ".json";

        string? cachedPath = null;
        lock (CacheGate)
            cachedPath = Cache.Keys.FirstOrDefault(k => k.EndsWith(suffix, StringComparison.OrdinalIgnoreCase));

        if (cachedPath is not null)
        {
            var cachedFile = new FileInfo(cachedPath);
            if (cachedFile.Exists && ReadOrCachedLive(cachedFile) is { } hit)
                return (hit, Path.ChangeExtension(cachedPath, ".data"));
        }

        foreach (var folder in Directory.EnumerateDirectories(Root))
        {
            var metadata = Path.Combine(folder, id + ".json");
            var info = new FileInfo(metadata);
            if (info.Exists && ReadOrCachedLive(info) is { } item)
                return (item, Path.Combine(folder, id + ".data"));
        }
        return null;
    }

    public static bool Delete(string id)
    {
        if (Find(id) is not { } found)
            return false;
        var metadataPath = Path.ChangeExtension(found.DataPath, ".json");
        ForgetCachedFile(metadataPath);
        TryDelete(metadataPath);
        TryDelete(found.DataPath);
        return true;
    }

    // Removes everything waiting for one peer, files included. Returns how many items were removed.
    public static int Clear(string peer)
    {
        var folder = PeerFolder(peer);
        if (!Directory.Exists(folder))
        {
            PruneCachedFolder(folder, null);
            return 0;
        }
        var count = 0;
        foreach (var metadata in Directory.EnumerateFiles(folder, "*.json").ToList())
        {
            TryDelete(Path.ChangeExtension(metadata, ".data"));
            TryDelete(metadata);
            count++;
        }
        foreach (var leftover in Directory.EnumerateFiles(folder).ToList())
            TryDelete(leftover);
        PruneCachedFolder(folder, null);
        return count;
    }

    public static void PurgeExpired()
    {
        if (!Directory.Exists(Root))
        {
            lock (CacheGate)
                Cache.Clear();
            return;
        }
        foreach (var folder in Directory.EnumerateDirectories(Root))
        {
            ListFolder(folder);
            // Data left behind by an interrupted copy has no metadata.
            foreach (var data in Directory.EnumerateFiles(folder, "*.data"))
            {
                if (!File.Exists(Path.ChangeExtension(data, ".json")) && File.GetLastWriteTimeUtc(data) < DateTime.UtcNow.AddDays(-1))
                    TryDelete(data);
            }
        }
    }

    public static IReadOnlyList<(string Peer, int Count)> PendingByPeer()
    {
        if (!Directory.Exists(Root))
        {
            lock (CacheGate)
                Cache.Clear();
            return [];
        }
        return Directory.EnumerateDirectories(Root)
            .SelectMany(ListFolder)
            .GroupBy(i => i.Peer, StringComparer.OrdinalIgnoreCase)
            .Select(g => (g.First().Peer, g.Count()))
            .ToList();
    }

    static List<OutboxItem> ListFolder(string folder)
    {
        DirectoryInfo dir;
        try
        {
            dir = new DirectoryInfo(folder);
            if (!dir.Exists)
            {
                PruneCachedFolder(folder, null);
                return [];
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return [];
        }

        List<FileInfo> files;
        try
        {
            files = dir.EnumerateFiles("*.json").ToList();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return [];
        }

        var items = new List<OutboxItem>(files.Count);
        var seen = new HashSet<string>(files.Count, StringComparer.OrdinalIgnoreCase);
        foreach (var file in files)
        {
            seen.Add(file.FullName);
            if (ReadOrCachedLive(file) is { } item)
                items.Add(item);
        }
        PruneCachedFolder(dir.FullName, seen);
        return items;
    }

    static OutboxItem? ReadOrCachedLive(FileInfo file)
    {
        var fullPath = file.FullName;
        lock (CacheGate)
        {
            if (Cache.TryGetValue(fullPath, out var cached)
                && cached.LastWriteUtc == file.LastWriteTimeUtc
                && cached.Length == file.Length)
            {
                if (!IsExpired(cached.Item))
                    return cached.Item;
                Cache.Remove(fullPath);
            }
        }
        return ReadFromDiskLive(fullPath, file.LastWriteTimeUtc, file.Length);
    }

    static bool IsExpired(OutboxItem item) =>
        item.Created.ToUniversalTime() + Lifetime <= DateTime.UtcNow;

    // Reads one item from disk, caching it if live or deleting it if it has expired or can't be read.
    static OutboxItem? ReadFromDiskLive(string metadataPath, DateTime lastWriteUtc, long length)
    {
        var fullPath = Path.GetFullPath(metadataPath);
        OutboxItem? item = null;
        try
        {
            item = JsonSerializer.Deserialize<OutboxItem>(File.ReadAllText(fullPath), Json);
        }
        catch (Exception ex) when (ex is IOException or JsonException or UnauthorizedAccessException)
        {
            if (ex is IOException && !File.Exists(fullPath))
            {
                ForgetCachedFile(fullPath);
                return null;
            }
        }
        if (item is not null && !IsExpired(item))
        {
            lock (CacheGate)
                Cache[fullPath] = new CachedItem(lastWriteUtc, length, item);
            return item;
        }

        ForgetCachedFile(fullPath);
        TryDelete(fullPath);
        TryDelete(Path.ChangeExtension(fullPath, ".data"));
        return null;
    }

    static void WriteMetadata(string folder, OutboxItem item)
    {
        var metadataPath = Path.GetFullPath(Path.Combine(folder, item.Id + ".json"));
        var temporary = Path.Combine(folder, item.Id + ".tmp");
        File.WriteAllText(temporary, JsonSerializer.Serialize(item, Json));
        File.Move(temporary, metadataPath, overwrite: true);
        try
        {
            var info = new FileInfo(metadataPath);
            if (info.Exists)
            {
                lock (CacheGate)
                    Cache[info.FullName] = new CachedItem(info.LastWriteTimeUtc, info.Length, item);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }

    static void ForgetCachedFile(string metadataPath)
    {
        var fullPath = Path.GetFullPath(metadataPath);
        lock (CacheGate)
            Cache.Remove(fullPath);
    }

    static void PruneCachedFolder(string folder, HashSet<string>? keepFiles)
    {
        var prefix = Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder)) + Path.DirectorySeparatorChar;
        lock (CacheGate)
        {
            foreach (var key in Cache.Keys.Where(k => k.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
                                                      && (keepFiles is null || !keepFiles.Contains(k))).ToList())
            {
                Cache.Remove(key);
            }
        }
    }

    static void TryDelete(string path)
    {
        try { File.Delete(path); } catch (IOException) { } catch (UnauthorizedAccessException) { }
    }
}
