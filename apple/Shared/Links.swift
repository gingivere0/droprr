import Foundation
#if os(macOS)
import AppKit
import Darwin
#endif

/// Safety rules for received links and files (see "Links are http and https only" in PROTOCOL.md).
enum Links {
    /// Only http and https links are treated as links; everything else is text.
    static func isWeb(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Returns an http or https URL when `text` (ignoring surrounding whitespace) is a single valid web URL with a
    /// non-empty host — never auto-encoding multi-line or whitespace-separated text into a broken link.
    static func singleWebURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              !trimmed.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }),
              let url = URL(string: trimmed, encodingInvalidCharacters: false),
              isWeb(url),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    #if os(macOS)
    /// Opens a web link; anything else is copied as text instead of being opened.
    static func open(_ url: URL) {
        guard isWeb(url) else {
            Clipboard.copy(text: url.absoluteString, concealed: true)
            return
        }
        NSWorkspace.shared.open(url)
    }
    #endif

    /// Marks a received file as downloaded from the internet, so macOS shows its usual warning
    /// before opening it (com.apple.quarantine). No-op on iOS.
    @discardableResult
    static func quarantine(_ file: URL) -> Bool {
        #if os(macOS)
        let value = String(format: "0083;%llx;Droprr;", UInt64(Date().timeIntervalSince1970))
        let result = file.path.withCString { path in
            value.withCString { setxattr(path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
        }
        if result != 0 { NSLog("Droprr: couldn't quarantine %@ (errno %d)", file.lastPathComponent, errno) }
        return result == 0
        #else
        return true
        #endif
    }
}
