import Combine
import Foundation

/// Sizes and clears the caches Livebox can rebuild: extracted app icons, repo icon URLs,
/// translation results, web/URLSession cache and temp working folders.
@MainActor
final class CacheManager: ObservableObject {
    static let shared = CacheManager()
    @Published private(set) var totalBytes: Int64 = 0

    private let fm = FileManager.default
    private var support: URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    func refresh() {
        var total: Int64 = 0
        total += directorySize(support.appendingPathComponent("bound_icons", isDirectory: true))
        total += fileSize(TranslationCache.shared.cacheFileURL)
        total += Int64(URLCache.shared.currentDiskUsage) + Int64(URLCache.shared.currentMemoryUsage)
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
        UserDefaults.standard.removeObject(forKey: "kSourceIconCacheV1")
        UserDefaults.standard.removeObject(forKey: "kSourceIconProbeCacheV1")
        for item in tempCandidates() {
            try? fm.removeItem(at: item)
        }
        Logger.shared.log("Cache cleared: \(before) bytes")
        refresh()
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
