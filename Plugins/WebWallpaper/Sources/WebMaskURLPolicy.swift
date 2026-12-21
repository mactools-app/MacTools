import Foundation

/// Navigation rules for an already loaded page.
///
/// The initial address is validated by `WebMaskURLPolicy`. Links and redirects
/// inside the page get the same treatment: public plain HTTP is never allowed,
/// and a remote page cannot navigate to `file:` URLs. A local page keeps access
/// to its own directory because that is how it loads subresources, but `file:`
/// navigation is confined to that directory so links, redirects, scripts, and
/// iframes cannot read arbitrary files on disk.
enum WebMaskNavigationPolicy {
    /// Canonical parent directory granted to a local page, or nil when the file
    /// has no usable read-access root (for example a file at `/`).
    static func localReadAccessDirectory(for fileURL: URL) -> URL? {
        let canonical = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        let directory = canonical.deletingLastPathComponent()
        let path = directory.standardizedFileURL.path
        guard !path.isEmpty, path != "/" else { return nil }
        return directory
    }

    static func allows(
        _ url: URL?,
        isLocalPage: Bool,
        localDirectory: URL? = nil
    ) -> Bool {
        guard let url else { return false }
        let resolved = url.scheme == nil ? url.absoluteURL : url
        guard let scheme = resolved.scheme?.lowercased() else { return false }
        switch scheme {
        case "https":
            return true
        case "http":
            return WebMaskURLPolicy.isLoopbackOrPrivateLiteral(resolved.host ?? "")
        case "file":
            guard isLocalPage, let localDirectory else { return false }
            return isConfinedFileURL(resolved, to: localDirectory)
        case "about":
            return true
        default:
            return false
        }
    }

    /// True when `url` resolves to a file inside `directory`, after
    /// standardizing relative path components and resolving symlinks.
    static func isConfinedFileURL(_ url: URL, to directory: URL) -> Bool {
        guard url.isFileURL,
              url.host == nil || url.host == "" || url.host?.lowercased() == "localhost"
        else { return false }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path.hasSuffix("/") && root.path.count > 1
            ? String(root.path.dropLast())
            : root.path
        // `/` must never be a read-access root.
        guard !rootPath.isEmpty, rootPath != "/" else { return false }
        let candidatePath = url.absoluteURL.standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPath + "/")
    }
}

/// Remote URL policy for mask pages.
///
/// The host does not enable a global `NSAllowsArbitraryLoads`. Remote pages
/// therefore require HTTPS. Plain HTTP is accepted only for loopback and literal
/// private IP ranges that the host's Info.plist already exempts from ATS; a DNS
/// name is never trusted just because it resolves to a private address.
enum WebMaskURLPolicy {
    /// Returns the URL to load, or nil when the address is not allowed.
    static func allowedRemoteURL(from string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty
        else { return nil }

        switch scheme {
        case "https":
            return url
        case "http":
            return isLoopbackOrPrivateLiteral(host) ? url : nil
        default:
            return nil
        }
    }

    /// True for `localhost`, `*.localhost`, and literal IPv4/IPv6 addresses in
    /// loopback or private ranges. Host names are not resolved.
    static func isLoopbackOrPrivateLiteral(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") {
            name = String(name.dropFirst().dropLast())
        }
        // Zone identifiers (fe80::1%en0) are never accepted.
        guard !name.contains("%") else { return false }
        if name == "localhost" || name.hasSuffix(".localhost") { return true }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, name, &ipv4) == 1 {
            // inet_pton writes the address in wire order, so the bytes read in
            // memory are already the four octets.
            let octets = withUnsafeBytes(of: ipv4.s_addr) { Array($0) }
            guard octets.count == 4 else { return false }
            switch octets[0] {
            case 10:
                return true
            case 127:
                return true
            case 172:
                return (16...31).contains(Int(octets[1]))
            case 192:
                return octets[1] == 168
            default:
                return false
            }
        }

        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, name, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            guard bytes.count == 16 else { return false }
            // ::1 loopback
            if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 {
                return true
            }
            // fc00::/7 unique local addresses. First byte 0xfc or 0xfd.
            if bytes[0] & 0xfe == 0xfc {
                return true
            }
            return false
        }
        return false
    }
}
