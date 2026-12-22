using System;
using System.IO;
using System.Linq;
using System.Text.Json;
using Xunit;

namespace Droprr.Tests;

// The local API's requests and answers (docs/PROTOCOL.md, "Local API"), which the MCP server depends on.
public sealed class LocalApiTests : IDisposable
{
    readonly string _folder = Path.Combine(Path.GetTempPath(), "droprr-local-api-" + Guid.NewGuid().ToString("N"));
    readonly string _file;

    readonly PeerList _peers =
    [
        new Peer { Name = "Studio PC", Platform = DevicePlatform.Windows, Token = "t1" },
        new Peer { Name = "Phone", Platform = DevicePlatform.IOS },
        new Peer { Name = "Laptop", Platform = DevicePlatform.MacOS },
        new Peer { Name = "Browser 1", Platform = DevicePlatform.Web },
    ];

    public LocalApiTests()
    {
        Directory.CreateDirectory(_folder);
        _file = Path.Combine(_folder, "notes.txt");
        File.WriteAllText(_file, "hi");
    }

    public void Dispose() => Directory.Delete(_folder, recursive: true);

    (LocalApi.SendRequest? Request, LocalApi.Failure? Failure) Parse(string json)
    {
        using var document = JsonDocument.Parse(json);
        return LocalApi.ParseSend(document.RootElement, _peers);
    }

    static string Json(object value) => JsonSerializer.Serialize(value);

    [Fact]
    public void Text_and_files_go_to_the_named_device_ignoring_case()
    {
        var (request, failure) = Parse(Json(new { to = " phone ", text = "  hello  ", files = new[] { _file } }));

        Assert.Null(failure);
        Assert.Equal("Phone", request!.Peer.Name);
        Assert.Equal("hello", request.Text);
        Assert.Equal([_file], request.Files);
    }

    [Fact]
    public void Text_alone_or_files_alone_is_enough()
    {
        Assert.Null(Parse(Json(new { to = "Phone", text = "https://example.com" })).Failure);
        Assert.Null(Parse(Json(new { to = "Phone", files = new[] { _file }, text = (string?)null })).Failure);
    }

    [Theory]
    [InlineData("""{"to":"Phone"}""", 400, "nothing to send")]
    [InlineData("""{"to":"Phone","text":"   "}""", 400, "nothing to send")]
    [InlineData("""{"text":"hi"}""", 400, "missing \"to\"")]
    [InlineData("""{"to":"","text":"hi"}""", 400, "missing \"to\"")]
    [InlineData("""{"to":"Phone","text":5}""", 400, "\"text\" must be a string")]
    [InlineData("""{"to":"Phone","files":"a.txt"}""", 400, "\"files\" must be an array")]
    [InlineData("""{"to":"Phone","files":["notes.txt"]}""", 400, "absolute path")]
    [InlineData("""[1]""", 400, "body must be JSON")]
    [InlineData("""{"to":"Toaster","text":"hi"}""", 404, "Devices: Studio PC, Phone, Laptop, Browser 1")]
    [InlineData("""{"to":"Laptop","text":"hi"}""", 409, "Laptop isn't paired")]
    public void Bad_requests_say_what_is_wrong(string json, int status, string message)
    {
        var (request, failure) = Parse(json);

        Assert.Null(request);
        Assert.Equal(status, failure!.Status);
        Assert.Contains(message, failure.Error);
    }

    [Fact]
    public void Missing_files_and_folders_are_refused()
    {
        var missing = Path.Combine(_folder, "gone.txt");
        Assert.Contains("no file at", Parse(Json(new { to = "Phone", files = new[] { missing } })).Failure!.Error);
        Assert.Contains("is a folder", Parse(Json(new { to = "Phone", files = new[] { _folder } })).Failure!.Error);
    }

    [Fact]
    public void A_computer_with_no_devices_says_so()
    {
        using var document = JsonDocument.Parse("""{"to":"Phone","text":"hi"}""");
        var (_, failure) = LocalApi.ParseSend(document.RootElement, new PeerList());

        Assert.Equal(404, failure!.Status);
        Assert.Contains("no devices yet", failure.Error);
    }

    [Fact]
    public void Devices_list_says_how_each_is_reached()
    {
        using var document = JsonDocument.Parse(JsonSerializer.Serialize(LocalApi.Devices("Desk", _peers, peer => peer.Name == "Phone" ? 2 : 9)));
        var root = document.RootElement;
        var devices = root.GetProperty("devices").EnumerateArray().ToDictionary(d => d.GetProperty("name").GetString()!);

        Assert.True(root.GetProperty("ok").GetBoolean());
        Assert.Equal("Desk", root.GetProperty("name").GetString());
        Assert.Equal("computer", devices["Studio PC"].GetProperty("kind").GetString());
        Assert.Equal("windows", devices["Studio PC"].GetProperty("platform").GetString());
        Assert.Equal(0, devices["Studio PC"].GetProperty("waiting").GetInt32());
        Assert.Equal("phone", devices["Phone"].GetProperty("kind").GetString());
        Assert.Equal(2, devices["Phone"].GetProperty("waiting").GetInt32());
        Assert.False(devices["Laptop"].GetProperty("paired").GetBoolean());
        Assert.Equal("browser", devices["Browser 1"].GetProperty("kind").GetString());
        Assert.Equal("web", devices["Browser 1"].GetProperty("platform").GetString());
    }

    [Fact]
    public void Connection_file_has_the_loopback_address_and_token()
    {
        LocalApi.WriteConnectionFile(_folder, 53318, "secret");
        LocalApi.WriteConnectionFile(_folder, 53400, "secret2");

        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(_folder, LocalApi.ConnectionFileName)));
        Assert.Equal("http://127.0.0.1:53400", document.RootElement.GetProperty("url").GetString());
        Assert.Equal("secret2", document.RootElement.GetProperty("token").GetString());
    }

    [Theory]
    [InlineData(@"C:\Users\alice\.ssh\id_ed25519")]
    [InlineData(@"C:\Projects\app\.env")]
    [InlineData(@"C:\Projects\app\.env.local")]
    [InlineData(@"C:\Users\alice\.aws\credentials")]
    [InlineData(@"C:\Users\alice\.gnupg\private-keys-v1.d\key.gpg")]
    [InlineData(@"C:\Users\alice\.kube\config")]
    [InlineData(@"C:\Projects\app\.git\config")]
    [InlineData(@"C:\Users\alice\.npmrc")]
    [InlineData(@"C:\Users\alice\.netrc")]
    [InlineData(@"C:\Users\alice\Documents\cert.pfx")]
    [InlineData(@"C:\Users\alice\Documents\server.PEM")]
    [InlineData(@"C:\Users\alice\Documents\tls.key")]
    [InlineData(@"C:\Users\alice\Documents\client.p12")]
    [InlineData(@"C:\Users\alice\Documents\putty.ppk")]
    [InlineData(@"C:\Users\alice\Documents\vault.kdbx")]
    [InlineData(@"C:\Users\alice\Documents\signing.jks")]
    [InlineData(@"C:\Users\alice\Documents\android.keystore")]
    [InlineData(@"C:\Users\alice\NTUSER.DAT")]
    [InlineData(@"C:\Users\alice\ntuser.dat.LOG1")]
    public void Sensitive_dot_paths_keys_and_hives_are_blocked(string path)
    {
        Assert.True(LocalApi.IsBlockedLocalPath(path, out var reason), $"Expected blocked: {path}");
        Assert.NotEmpty(reason);

        var (request, failure) = Parse(Json(new { to = "Phone", files = new[] { path } }));
        Assert.Null(request);
        Assert.Equal(403, failure!.Status);
    }

    [Fact]
    public void Protected_windows_and_droprr_folders_are_blocked_while_temp_and_normal_files_are_allowed()
    {
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var windir = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        var programData = Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData);

        string[] blocked =
        [
            Path.Combine(appData, "Droprr", "settings.json"),
            Path.Combine(appData, "Droprr", LocalApi.ConnectionFileName),
            Path.Combine(appData, "OtherApp", "tokens.json"),
            Path.Combine(localAppData, "Droprr", "BrowserHost", "IndexedDB", "dtls.db"),
            Path.Combine(localAppData, "Google", "Chrome", "User Data", "Default", "Login Data"),
            Path.Combine(Path.GetTempPath(), "Droprr", "Clipboard", "clip.png"),
            Path.Combine(windir, "win.ini"),
            Path.Combine(windir, "System32", "drivers", "etc", "hosts"),
            Path.Combine(programData, "ssh", "ssh_host_ed25519_key"),
        ];

        foreach (var path in blocked)
        {
            Assert.True(LocalApi.IsBlockedLocalPath(path, out var reason), $"Expected blocked: {path}");
            Assert.NotEmpty(reason);
            Assert.Equal(403, Parse(Json(new { to = "Phone", files = new[] { path } })).Failure!.Status);
        }

        // Private-key extensions and dotfiles are still blocked even inside Path.GetTempPath().
        var tempKey = Path.Combine(_folder, "exported.key");
        File.WriteAllText(tempKey, "secret");
        Assert.True(LocalApi.IsBlockedLocalPath(tempKey, out _));
        Assert.Equal(403, Parse(Json(new { to = "Phone", files = new[] { tempKey } })).Failure!.Status);

        var tempEnv = Path.Combine(_folder, ".env");
        File.WriteAllText(tempEnv, "TOKEN=1");
        Assert.True(LocalApi.IsBlockedLocalPath(tempEnv, out _));

        // Normal files and MCP temp files under Path.GetTempPath() are allowed.
        Assert.False(LocalApi.IsBlockedLocalPath(_file, out _));
        Assert.False(LocalApi.IsBlockedLocalPath(@"C:\Users\alice\Documents\Q4.report.2026.pdf", out _));
        var mcpFile = Path.Combine(_folder, "shopping-list.md");
        File.WriteAllText(mcpFile, "# Groceries");
        Assert.Null(Parse(Json(new { to = "Phone", files = new[] { mcpFile } })).Failure);
    }

    [Fact]
    public void Symlinks_and_junctions_to_blocked_targets_are_refused()
    {
        var hiddenDir = Path.Combine(_folder, ".ssh");
        Directory.CreateDirectory(hiddenDir);
        var secretFile = Path.Combine(hiddenDir, "id_ed25519");
        File.WriteAllText(secretFile, "PRIVATE");

        // NTFS directory junctions need no elevated privileges on Windows.
        if (OperatingSystem.IsWindows())
        {
            var junctionDir = Path.Combine(_folder, "innocent-folder");
            using var mklink = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(
                "cmd.exe", $"/c mklink /J \"{junctionDir}\" \"{hiddenDir}\"")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
            });
            mklink?.WaitForExit(5000);
            if (Directory.Exists(junctionDir))
            {
                var viaJunction = Path.Combine(junctionDir, "id_ed25519");
                try
                {
                    Assert.True(File.Exists(viaJunction));
                    Assert.True(LocalApi.IsBlockedLocalPath(viaJunction, out _));
                    Assert.Equal(403, Parse(Json(new { to = "Phone", files = new[] { viaJunction } })).Failure!.Status);
                }
                finally
                {
                    // Delete the junction reparse point itself without deleting hiddenDir first.
                    Directory.Delete(junctionDir, recursive: false);
                }
            }
        }

        // File symbolic link, when the account has SeCreateSymbolicLinkPrivilege / Developer Mode.
        var symlinkPath = Path.Combine(_folder, "harmless.txt");
        try
        {
            File.CreateSymbolicLink(symlinkPath, secretFile);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return;
        }
        Assert.True(LocalApi.IsBlockedLocalPath(symlinkPath, out _));
        Assert.Equal(403, Parse(Json(new { to = "Phone", files = new[] { symlinkPath } })).Failure!.Status);
    }
}
