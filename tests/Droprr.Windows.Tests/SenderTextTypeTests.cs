using Xunit;

namespace Droprr.Tests;

public class SenderTextTypeTests
{
    [Theory]
    [InlineData("https://example.com", "url")]
    [InlineData("http://100.64.1.2:53318/web", "url")]
    [InlineData("  https://example.com/path?x=1#top  ", "url")]
    [InlineData("\r\n\thttps://example.com/a\r\n", "url")]
    [InlineData("https://example.com\rsee above", "text")]
    [InlineData("https://example.com\tnote", "text")]
    [InlineData("https://example.com\nsecond line", "text")]
    [InlineData("Read this:\nhttps://example.com", "text")]
    [InlineData("https://example.com https://example.org", "text")]
    [InlineData("https://example.com\u00A0note", "text")]
    [InlineData("https://", "text")]
    [InlineData("http:///no-host", "text")]
    [InlineData("ftp://example.com/file.zip", "text")]
    [InlineData("javascript:alert(1)", "text")]
    [InlineData("file:///C:/Windows/win.ini", "text")]
    [InlineData("just some text", "text")]
    [InlineData("", "text")]
    [InlineData("   \r\n\t  ", "text")]
    public void Classifies_single_web_urls_and_rejects_embedded_whitespace_or_non_web_schemes(string input, string expected)
    {
        Assert.Equal(expected, Sender.TextType(input));
        Assert.Equal(expected == "url", Sender.IsSingleWebUrl(input));
    }
}
