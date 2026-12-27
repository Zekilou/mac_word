import Foundation
import CryptoKit

/// Feed GUIDs are scoped to a feed URL, never to a mutable UI subscription ID.
/// Normalize only safe URI equivalences. In particular path/query and HTTP vs
/// HTTPS remain distinct; do not guess tracking parameters or redirected sites.
/// Hash the canonical URL/GUID so credentials and raw arbitrary GUID strings
/// are not copied into region identifiers.
enum RSSArticleIdentity {
    static func canonicalFeedURL(_ input: String) -> String? {
        guard var components = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        components.scheme = scheme
        components.host = host
        if (scheme == "http" && components.port == 80) ||
           (scheme == "https" && components.port == 443) {
            components.port = nil
        }
        if components.percentEncodedPath.isEmpty { components.percentEncodedPath = "/" }
        components.fragment = nil
        return components.url?.absoluteString
    }

    static func region(feedURL: String, item: RSSItem) -> RegionRef? {
        guard let feed = canonicalFeedURL(feedURL), !item.id.isEmpty else { return nil }
        let key = "feed-v2-\(digest(feed))-\(digest(item.id))"
        return RegionRef.rss(articleId: key, title: item.title)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
