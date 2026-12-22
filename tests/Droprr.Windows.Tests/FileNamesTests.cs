using System;
using System.IO;
using Xunit;

namespace Droprr.Tests;

public sealed class FileNamesTests : IDisposable
{
    readonly string _folder = Path.Combine(Path.GetTempPath(), "droprr-filenames-" + Guid.NewGuid().ToString("N"));

    public FileNamesTests() => Directory.CreateDirectory(_folder);

    public void Dispose() => Directory.Delete(_folder, recursive: true);

    [Theory]
    [InlineData("invoice.lnk", "invoice.lnk.download")]
    [InlineData("Shortcut.LNK", "Shortcut.LNK.download")]
    [InlineData("portal.url", "portal.url.download")]
    [InlineData("share.scf", "share.scf.download")]
    [InlineData("docs.library-ms", "docs.library-ms.download")]
    [InlineData("corp.searchConnector-ms", "corp.searchConnector-ms.download")]
    [InlineData("legacy.pif", "legacy.pif.download")]
    [InlineData("tweak.settingcontent-ms", "tweak.settingcontent-ms.download")]
    [InlineData("invoice.lnk.   ", "invoice.lnk.download")]
    [InlineData("invoice.lnk\u200B", "invoice.lnk.download")]
    public void Uploaded_shell_shortcuts_and_connectors_are_neutralized(string raw, string expected)
    {
        Assert.Equal(expected, FileNames.SanitizeUploaded(raw));
    }

    [Theory]
    [InlineData("photo.jpg", "photo.jpg")]
    [InlineData("archive.tar.gz", "archive.tar.gz")]
    [InlineData("report.pdf", "report.pdf")]
    [InlineData("notes.txt", "notes.txt")]
    [InlineData("clip.mp4", "clip.mp4")]
    public void Normal_extensions_stay_unchanged(string raw, string expected)
    {
        Assert.Equal(expected, FileNames.SanitizeUploaded(raw));
    }

    [Fact]
    public void Long_uploaded_shortcut_names_stay_neutralized_within_max_length()
    {
        var longName = new string('a', 160) + ".lnk";
        var clean = FileNames.SanitizeUploaded(longName);

        Assert.True(clean.Length <= 150);
        Assert.EndsWith(".lnk.download", clean, StringComparison.Ordinal);
    }

    [Fact]
    public void CreateUnique_neutralizes_uploads_while_allowing_internal_link_shortcuts()
    {
        var (s1, p1) = FileNames.CreateUnique(_folder, "evil.lnk", neutralizeShellShortcuts: true);
        s1.Dispose();
        var (s2, p2) = FileNames.CreateUnique(_folder, "evil.lnk", neutralizeShellShortcuts: true);
        s2.Dispose();
        var (s3, p3) = FileNames.CreateUnique(_folder, "Link 2026-12-22 090000.url");
        s3.Dispose();

        Assert.Equal("evil.lnk.download", Path.GetFileName(p1));
        Assert.Equal("evil.lnk (1).download", Path.GetFileName(p2));
        Assert.Equal("Link 2026-12-22 090000.url", Path.GetFileName(p3));
    }
}
