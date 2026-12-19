import Combine
import Foundation
import WebKit

/// Sizes and clears the caches Livebox can rebuild: extracted app icons, repo icon URLs,
/// source-scan results, release lists, translation results, web/URLSession caches, temp working
/// folders and Library/Caches. Downloads, backups, logs and settings are never touched.
@MainActor
final class CacheManager: ObservableObject {
    static let shared = CacheManager()
    @Published private(set) var totalBytes: Int64 = 0

    private let fm = FileManager.default
    private var support: URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    private var cachesDirectory: URL {
        fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    func refresh() {
        var total: Int64 = 0
        total += directorySize(support.appendingPathComponent("bound_icons", isDirectory: true))
        total += fileSize(TranslationCache.shared.cacheFileURL)
        total += directorySize(cachesDirectory)
        total += Int64(URLCache.shared.currentMemoryUsage)
        total += Int64(TrendingStore.shared.cacheSizeBytes)
        for item in tempCandidates() {
            total += directorySize(item)
        }
        totalBytes = total
    }

    func clear() {
        let before = totalBytes
        try? fm.removeItem(at: support.appendingPathComponent("bound_icons", isDirectory: true))
        TranslationCache.shared.removeAll()
        URLCache.shared.removeAllCachedResponses()
        RemoteImageCache.shared.removeAll()
        RepoIconResolver.shared.clear()
        // WebView disk/memory cache only: cookies and local storage stay, so the browser stays
        // logged in.
        WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache],
                                                modifiedSince: .distantPast) {}
        for item in remainingCacheItems() {
            try? fm.removeItem(at: item)
        }
        GitHubSourceCenter.shared.clearDiskCaches()
        TrendingStore.shared.clear()
        UserDefaults.standard.removeObject(forKey: "kSourceIconCacheV1")
        UserDefaults.standard.removeObject(forKey: "kSourceIconProbeCacheV1")
        // Throttle timestamps: clearing them only means the next launch checks/syncs again.
        for key in ["kLastSelfUpdateCheck", "kSourceLastFetchDate", "kBoundFeedLastSync"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        for item in tempCandidates() {
            try? fm.removeItem(at: item)
        }
        Logger.shared.log("Cache cleared: \(before) bytes")
        refresh()
    }

    /// Children of Library/Caches we can remove ourselves; URLCache and WebKit use their own APIs.
    private func remainingCacheItems() -> [URL] {
        guard let items = try? fm.contentsOfDirectory(at: cachesDirectory, includingPropertiesForKeys: nil) else {
            return []
        }
        return items.filter {
            let name = $0.lastPathComponent.lowercased()
            return !name.contains("nsurlcache") && !name.contains("webkit") && !name.hasPrefix("com.apple")
        }
    }

    private func tempCandidates() -> [URL] {
        let tmp = fm.temporaryDirectory
        guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return [] }
        return items.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix("FileUpdate-") || name == "ShareStage"
        }
    }

    private func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = fm.enumerator(at: url,
                                             includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        return total
    }
}
