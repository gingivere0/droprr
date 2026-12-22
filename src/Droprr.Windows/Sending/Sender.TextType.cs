using System;
using System.Linq;

namespace Droprr;

static partial class Sender
{
    // Whether `text` is a single http(s) link with a non-empty host and no whitespace inside it.
    public static bool IsSingleWebUrl(string? text)
    {
        if (string.IsNullOrWhiteSpace(text))
            return false;
        var trimmed = text.Trim();
        return !trimmed.Any(char.IsWhiteSpace)
            && Uri.TryCreate(trimmed, UriKind.Absolute, out var uri)
            && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps)
            && uri.Host.Length > 0;
    }

    // "url" for a single http(s) link, otherwise "text".
    public static string TextType(string text) => IsSingleWebUrl(text) ? "url" : "text";
}
