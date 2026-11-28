import Foundation

/// Remembers which release date Livebox installed, so a repo whose tag is not a version number
/// (`nightly`, `build-42`) can still be compared: the only thing that changes there is the date.
@MainActor
final class InstalledReleaseStore {
    static let shared = InstalledReleaseStore()

    private let key = "kInstalledReleaseDates"
    private var cache: [String: Double]

    private init() {
        cache = (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
    }

    func date(for bundleID: String) -> Date? {
        cache[bundleID].map { Date(timeIntervalSince1970: $0) }
    }

    func set(_ bundleID: String, publishedAt: Date) {
        cache[bundleID] = publishedAt.timeIntervalSince1970
        UserDefaults.standard.set(cache, forKey: key)
    }

    func remove(_ bundleID: String) {
        cache.removeValue(forKey: bundleID)
        UserDefaults.standard.set(cache, forKey: key)
    }
}
