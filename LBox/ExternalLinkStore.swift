import Foundation
import Combine

/// One third-party ipa URL bound to an app. Update checks only compare HEAD metadata on the same
/// URL, so ETag / Last-Modified / Content-Length are the whole state.
struct ExternalLink: Codable, Identifiable, Hashable {
    enum State: String, Codable {
        case active
        case ignored
    }

    var bundleID: String
    var appName: String
    var url: String
    var version: String?
    var etag: String?
    var lastModified: String?
    var size: Int64?
    var updatedAt: Date
    var lastCheckedAt: Date?
    var state: State

    var id: String { bundleID }
}

/// `{ "version": 1, "links": { bundleID: { url, version, state, appName } } }`
struct ExternalLinksExport: Codable {
    struct Entry: Codable {
        var url: String
        var version: String?
        var state: String?
        var appName: String?
    }

    var version: Int
    var links: [String: Entry]
}

/// Local store for external ipa links (`Application Support/external_links.json`). The feed the
/// store writes lives next to `bound_feed.json`.
@MainActor
final class ExternalLinkStore: ObservableObject {
    static let shared = ExternalLinkStore()

    @Published private(set) var links: [String: ExternalLink] = [:]

    private let storageURL: URL
    /// Where the external-link feed will be written once the feature is enabled.
    let feedURL: URL

    private init() {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        storageURL = folder.appendingPathComponent("external_links.json")
        feedURL = folder.appendingPathComponent("external_feed.json")
        load()
    }

    func binding(for bundleID: String) -> ExternalLink? { links[bundleID] }

    var activeLinks: [ExternalLink] {
        links.values
            .filter { $0.state == .active }
            .sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
    }

    var count: Int { links.count }

    func set(_ link: ExternalLink) {
        links[link.bundleID] = link
        save()
    }

    func remove(bundleID: String) {
        guard links.removeValue(forKey: bundleID) != nil else { return }
        save()
        Logger.shared.log("ExternalLink: unbind \(bundleID)")
    }

    // MARK: - Transfer

    func exportJSON() -> String {
        let entries = links.mapValues { link in
            ExternalLinksExport.Entry(url: link.url, version: link.version, state: link.state.rawValue, appName: link.appName)
        }
        let payload = ExternalLinksExport(version: 1, links: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload), let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    /// Replaces entries by bundle ID. ETag / Last-Modified / size are dropped on purpose: the
    /// link is re-checked with a HEAD request after importing.
    func importJSON(_ text: String) -> RestoreSummary {
        var summary = RestoreSummary()
        guard let data = text.data(using: .utf8),
              let payload = try? JSONDecoder().decode(ExternalLinksExport.self, from: data) else {
            summary.skipped = 1
            return summary
        }

        for (rawID, entry) in payload.links {
            let bundleID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawURL = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundleID.isEmpty, bundleID != "unknown",
                  let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.path.lowercased().hasSuffix(".ipa") else {
                summary.skipped += 1
                continue
            }
            if links[bundleID] != nil { summary.replaced += 1 } else { summary.added += 1 }
            links[bundleID] = ExternalLink(
                bundleID: bundleID,
                appName: (entry.appName?.isEmpty == false) ? entry.appName! : bundleID,
                url: rawURL,
                version: entry.version,
                etag: nil,
                lastModified: nil,
                size: nil,
                updatedAt: Date(),
                lastCheckedAt: nil,
                state: ExternalLink.State(rawValue: entry.state ?? "") ?? .active
            )
        }
        if summary.added + summary.replaced > 0 {
            save()
            Logger.shared.log("ExternalLink import: added \(summary.added), replaced \(summary.replaced), skipped \(summary.skipped)")
        }
        return summary
    }

    // MARK: - Storage

    private func load() {
        guard let data = try? Data(contentsOf: storageURL) else { return }
        if let decoded = try? JSONDecoder().decode([String: ExternalLink].self, from: data) {
            links = decoded
        }
    }

    private func save() {
        let folder = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(links) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }
}
