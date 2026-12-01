import Foundation

/// Remembers which store repository an app was last installed from (`bundleID -> repo id`).
/// The id is resolved against the current repo list, so a deleted source falls back cleanly.
@MainActor
final class SourceOriginStore {
    static let shared = SourceOriginStore()

    private let key = "kSourceOrigins"
    private var cache: [String: String]

    private init() {
        cache = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
    }

    func repoID(for bundleID: String) -> String? { cache[bundleID] }

    func set(_ repoID: String, for bundleID: String) {
        cache[bundleID] = repoID
        UserDefaults.standard.set(cache, forKey: key)
    }

    // downloadURL -> repoID, filled while repositories are decoded, so an install can record its
    // origin without walking the whole repo tree.
    private var urlKeys: [String: String] {
        get { (UserDefaults.standard.dictionary(forKey: "kSourceURLRepoMap") as? [String: String]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "kSourceURLRepoMap") }
    }

    func setURL(_ downloadURL: String, repoID: String) {
        var map = urlKeys
        map[downloadURL] = repoID
        urlKeys = map
    }

    func repoID(forDownloadURL url: String) -> String? { urlKeys[url] }

    func remove(_ bundleID: String) {
        cache.removeValue(forKey: bundleID)
        UserDefaults.standard.set(cache, forKey: key)
    }
}
