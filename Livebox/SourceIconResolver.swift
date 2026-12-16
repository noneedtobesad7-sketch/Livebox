import CryptoKit
import Foundation
import SwiftUI

/// Resolves an icon for an app in the bound store feed.
///
/// Order (first hit wins): repository image → icon extracted from the installed .app → owner
/// avatar. Repository probes are HEAD requests, cached for a week so a sync does not re-ask.
@MainActor
enum SourceIconResolver {
    private struct Entry: Codable {
        let value: String
        let date: Date
    }

    private static let lifetime: TimeInterval = 7 * 24 * 3600
    private static let resolvedKey = "kSourceIconCacheV1"
    private static let probeKey = "kSourceIconProbeCacheV1"

    private static var resolved: [String: Entry] = load(resolvedKey)
    private static var probes: [String: Entry] = load(probeKey)

    static func iconURLString(for ref: GitHubSourceRef,
                              bundleID: String,
                              installedApp: LocalApp?) async -> String? {
        let key = "\(ref.slug)|\(bundleID)"
        if let cached = resolved[key], Date().timeIntervalSince(cached.date) < lifetime {
            return cached.value
        }
        if let remote = await repoIconURL(ref) {
            remember(key, remote)
            Logger.shared.log("Icon: \(bundleID) ← repository")
            return remote
        }
        if let app = installedApp, let local = localIcon(app: app, bundleID: bundleID) {
            let value = local.absoluteString
            remember(key, value)
            Logger.shared.log("Icon: \(bundleID) ← installed app")
            return value
        }
        let fallback = "https://github.com/\(ref.owner).png?size=200"
        remember(key, fallback)
        Logger.shared.log("Icon: \(bundleID) ← owner avatar")
        return fallback
    }

    // MARK: - Repository images

    /// Icon for a feed entry that has no GitHub repository: copy the installed app's icon so the
    /// feed keeps working after the app is deleted.
    static func cachedIconURLString(for app: LocalApp) -> String? {
        localIcon(app: app, bundleID: app.bundleID)?.absoluteString
    }

    private static func repoIconURL(_ ref: GitHubSourceRef) async -> String? {
        let base = "https://raw.githubusercontent.com/\(ref.owner)/\(ref.repo)/HEAD/"
        for path in ["icon", "assets/icon", "screenshots/icon"] {
            for suffix in ["png", "jpg", "jpeg"] {
                let candidate = base + path + "." + suffix
                if await exists(candidate) { return candidate }
            }
        }
        for readme in ["README.md", "README.en.md"] {
            if let text = await fetchText(base + readme),
               let found = firstImageURL(in: text, ref: ref) {
                return found
            }
        }
        return nil
    }

    /// Only accept an image whose name mentions icon/logo, otherwise the first <img> in a README
    /// is usually a 1280x640 banner or a badge.
    private static func firstImageURL(in markdown: String, ref: GitHubSourceRef) -> String? {
        let patterns = [#"!\[[^\]]*\]\(([^)\s]+)"#, #"<img[^>]+src=\"([^\"]+)\""#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = markdown as NSString
            for match in regex.matches(in: markdown, range: NSRange(location: 0, length: ns.length)) {
                guard match.numberOfRanges > 1 else { continue }
                var raw = ns.substring(with: match.range(at: 1))
                if raw.hasPrefix("http") {
                    guard raw.contains("githubusercontent.com") else { continue }
                } else {
                    raw = "https://raw.githubusercontent.com/\(ref.owner)/\(ref.repo)/HEAD/"
                        + raw.trimmingCharacters(in: CharacterSet(charactersIn: "./"))
                }
                let lower = raw.lowercased()
                guard lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") else { continue }
                guard ["icon", "logo", "appicon"].contains(where: { lower.contains($0) }) else { continue }
                return raw
            }
        }
        return nil
    }

    private static func exists(_ urlString: String) async -> Bool {
        if let entry = probes[urlString], Date().timeIntervalSince(entry.date) < lifetime {
            return entry.value == "1"
        }
        guard let url = URL(string: urlString) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 10
        var ok = false
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            ok = (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            ok = false
        }
        probes[urlString] = Entry(value: ok ? "1" : "0", date: Date())
        save(probes, key: probeKey)
        return ok
    }

    private static func fetchText(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    // MARK: - Installed app

    private static func localIcon(app: LocalApp, bundleID: String) -> URL? {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("bound_icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("\(bundleID).png")

        let appDate = try? app.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let cached = try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           cached > (appDate ?? .distantPast) {
            return target
        }

        // DownloadManager already picks the best icon for an installed app; copy it so the feed
        // keeps working after the app is deleted.
        if let url = app.iconURL, let data = try? Data(contentsOf: url),
           (try? data.write(to: target, options: .atomic)) != nil {
            return target
        }

        let plist = app.url.appendingPathComponent("Info.plist")
        let icons = (NSDictionary(contentsOf: plist)?["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let files = icons?["CFBundleIconFiles"] as? [String] ?? []
        var best: URL?
        for base in files {
            for suffix in ["@3x.png", "@2x.png", ".png"] {
                let candidate = app.url.appendingPathComponent(base + suffix)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    best = candidate
                    break
                }
            }
            if best != nil { break }
        }
        if best == nil {
            let all = (try? FileManager.default.contentsOfDirectory(at: app.url, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            best = all
                .filter { $0.lastPathComponent.lowercased().hasPrefix("appicon") && $0.pathExtension.lowercased() == "png" }
                .max { lhs, rhs in
                    let left = (try? lhs.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    let right = (try? rhs.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    return left < right
                }
        }
        guard let source = best, let data = try? Data(contentsOf: source),
              (try? data.write(to: target, options: .atomic)) != nil else {
            Logger.shared.error("Icon extract failed: \(bundleID) (no CFBundleIconFiles)")
            return nil
        }
        return target
    }

    // MARK: - Cache

    private static func load(_ key: String) -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return decoded
    }

    private static func save(_ map: [String: Entry], key: String) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func remember(_ key: String, _ value: String) {
        resolved[key] = Entry(value: value, date: Date())
        save(resolved, key: resolvedKey)
    }
}

/// Store icon that can be a remote URL or a `file://` copy extracted from an installed app.
/// AsyncImage cannot load file URLs, so those are read directly.
struct StoreAppIcon: View {
    let urlString: String?
    var size: CGFloat
    var cornerRadius: CGFloat = 12

    var body: some View {
        Group {
            if let raw = urlString, let url = URL(string: raw), url.isFileURL,
               let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                Image(uiImage: image).resizable()
            } else {
                CachedImage(urlString: urlString) {
                    Color.gray.opacity(0.2)
                }
            }
        }
        .aspectRatio(contentMode: .fill)
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

/// In-memory image cache: switching tabs rebuilds views, and without this every AsyncImage
/// starts from its placeholder again and the icon visibly flashes.
@MainActor
final class RemoteImageCache {
    static let shared = RemoteImageCache()
    private let cache = NSCache<NSString, UIImage>()
    private let directory: URL

    private init() {
        cache.countLimit = 300
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = support.appendingPathComponent("image_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Memory first, then the on-disk copy: icons survive relaunches instead of being
    /// downloaded again every time Livebox opens.
    func image(for url: URL) -> UIImage? {
        let key = url.absoluteString as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let data = try? Data(contentsOf: fileURL(for: url)),
              let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    func store(_ image: UIImage, for url: URL) {
        cache.setObject(image, forKey: url.absoluteString as NSString)
        guard let data = image.pngData() else { return }
        try? data.write(to: fileURL(for: url), options: .atomic)
    }

    func removeAll() {
        cache.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func fileURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined() + ".img"
        return directory.appendingPathComponent(name)
    }
}

/// Drop-in replacement for `AsyncImage` that keeps the decoded bitmap in memory.
struct CachedImage<Placeholder: View>: View {
    let urlString: String?
    @ViewBuilder var placeholder: () -> Placeholder
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable()
            } else {
                placeholder()
            }
        }
        .task(id: urlString) { await load() }
    }

    private func load() async {
        guard let raw = urlString, !raw.isEmpty,
              let url = URL(string: raw), !url.isFileURL else {
            image = nil
            return
        }
        if let cached = RemoteImageCache.shared.image(for: url) {
            image = cached
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .returnCacheDataElseLoad
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let downloaded = UIImage(data: data) else { return }
        RemoteImageCache.shared.store(downloaded, for: url)
        image = downloaded
    }
}

/// Site favicon with fallbacks (Google s2 → DuckDuckGo → /favicon.ico). Shared by the saved
/// links list and the external-links section in source management.
struct FaviconView: View {
    let urlString: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable()
            } else {
                Image(systemName: "globe").foregroundColor(.secondary)
            }
        }
        .task(id: urlString) { await load() }
    }

    private func load() async {
        guard let host = URL(string: urlString)?.host, !host.isEmpty else { return }
        // Try the site's own icon first (subdomains like dl.example.com often have none, so
        // also try the parent domain), then the favicon services.
        var candidates: [String] = ["https://\(host)/favicon.ico"]
        let labels = host.split(separator: ".").map(String.init)
        if labels.count >= 3 {
            let parent = labels.suffix(2).joined(separator: ".")
            candidates.append("https://\(parent)/favicon.ico")
            candidates.append("https://icons.duckduckgo.com/ip3/\(parent).ico")
        }
        candidates.append("https://icons.duckduckgo.com/ip3/\(host).ico")
        candidates.append("https://www.google.com/s2/favicons?sz=64&domain=\(host)")
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            if let cached = RemoteImageCache.shared.image(for: url) {
                image = cached
                return
            }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode ?? 200 < 400,
                  let downloaded = UIImage(data: data) else { continue }
            RemoteImageCache.shared.store(downloaded, for: url)
            image = downloaded
            return
        }
    }
}
