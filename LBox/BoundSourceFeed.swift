import Foundation

/// Turns the confirmed GitHub bindings into a normal AltStore style source, so bound apps also
/// show up in the store and can be reinstalled after being deleted.
///
/// The feed is a local JSON file registered as a regular repository, placed above the built-in
/// "Recommended" folder. Only *confirmed* bindings are included; when a binding disappears the
/// entry disappears on the next sync.
@MainActor
enum BoundSourceFeed {
    /// Shop and app list must agree with "检查更新包含预发行版".
    private static var includePrereleases: Bool {
        UserDefaults.standard.object(forKey: "kIncludePrereleaseUpdates") as? Bool ?? true
    }

    static let identifier = "livebox.bound"

    static var displayName: String {
        L10n.t("我的绑定", "My Bindings")
    }

    /// Cache of release lookups so a sync does not hit the API for every page visit.
    private static var releaseCache: [String: (date: Date, releases: [GitHubRelease])] = [:]
    private static let cacheLifetime: TimeInterval = 6 * 3600

    /// Resolved path of the generated feed, used to recognise the repo entry.
    private static var feedPath: String {
        fileURL.standardizedFileURL.path
    }

    private static func isFeedRepo(_ repo: SavedRepo) -> Bool {
        guard let url = repo.url, url.isFileURL else { return false }
        // Compare by file name: an overwrite install moves the data container, so the stored
        // absolute path becomes stale and a fresh entry was added next to it.
        return url.lastPathComponent == fileURL.lastPathComponent
    }

    /// Earlier builds could insert the feed twice (two syncs racing); keep one entry and enable it.
    /// Keeps one entry for the bound feed, heals its URL and removes stale duplicates.
    /// Safe to call on every launch.
    static func repair(viewModel: AppStoreViewModel) {
        dedupe(viewModel: viewModel)
    }

    private static func dedupe(viewModel: AppStoreViewModel) {
        let matches = viewModel.savedRepos.filter(isFeedRepo)
        guard !matches.isEmpty else { return }
        let keep = matches.max(by: { ($0.cachedApps?.count ?? 0) < ($1.cachedApps?.count ?? 0) }) ?? matches[0]
        let keepID = keep.id
        let removed = matches.count - 1
        viewModel.savedRepos.removeAll { isFeedRepo($0) && $0.id != keepID }
        if let index = viewModel.savedRepos.firstIndex(where: { $0.id == keepID }) {
            viewModel.savedRepos[index].isEnabled = true
            viewModel.savedRepos[index].url = fileURL
        }
        viewModel.saveRepos()
        if removed > 0 {
            Logger.shared.log("BoundSourceFeed: removed \(removed) duplicate source entr(ies)")
        }
    }

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("bound_feed.json")
    }

    private static func token() -> String? {
        let value = (UserDefaults.standard.string(forKey: "kGitHubToken") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func releases(for ref: GitHubSourceRef) async -> [GitHubRelease] {
        if let cached = releaseCache[ref.slug],
           Date().timeIntervalSince(cached.date) < cacheLifetime {
            return cached.releases
        }
        do {
            let list = try await GitHubAPI.fetchReleases(ref, token: token())
            releaseCache[ref.slug] = (Date(), list)
            return list
        } catch {
            return releaseCache[ref.slug]?.releases ?? []
        }
    }

    /// Rebuilds `bound_feed.json` and refreshes the repository entry. Returns the app count.
    private static var isSyncing = false

    @discardableResult
    static func sync(viewModel: AppStoreViewModel, installedApps: [LocalApp], force: Bool = false) async -> Int {
        // The bound feed has its own refresh interval (设置 › 源 › 刷新频率 · 我的绑定).
        if !force, let last = UserDefaults.standard.object(forKey: "kBoundFeedLastSync") as? Date {
            let days = max(1, UserDefaults.standard.integer(forKey: "kBoundFeedRefreshDays"))
            if Date().timeIntervalSince(last) < Double(days * 24 * 3600) { return 0 }
        }
        // Two views can call sync at the same time; the awaits below used to interleave and both
        // inserted the feed as a new repository.
        guard !isSyncing else { return 0 }
        isSyncing = true
        defer { isSyncing = false }

        let bindings = GitHubProvenanceStore.shared.sources.filter { $0.value.state == .confirmed }
        guard !bindings.isEmpty else { return 0 }

        var apps: [[String: Any]] = []
        for (bundleID, bound) in bindings {
            let appName = installedApps.first(where: { $0.bundleID == bundleID })?.name
            let list = await releases(for: bound.ref)
            let usable = list.filter { !$0.draft && (includePrereleases || !$0.prerelease) && $0.ipaAsset(matching: appName) != nil }
            // Prefer real version numbers: a repo can keep a non-numeric tag ("test-pre",
            // "nightly") whose asset is older than its latest numbered release.
            let numeric = usable.filter { VersionText.isNumeric($0.version) }
            let pool = numeric.isEmpty ? usable : numeric
            guard let latest = pool.max(by: { VersionText.isNewer($1.version, than: $0.version) }),
                  let asset = latest.ipaAsset(matching: appName) else {
                // Keep the app visible with a note instead of dropping it from the store: a failed
                // request (rate limit, offline) is not the same as "not bound any more".
                let installed = installedApps.first { $0.bundleID == bundleID }
                let known = GitHubSourceCenter.shared.updates[bundleID]
                var entry: [String: Any] = [
                    "name": appName ?? installed?.name ?? bundleID,
                    "bundleIdentifier": bundleID,
                    "version": known?.version ?? installed?.version ?? "?",
                    "downloadURL": known?.downloadURL ?? "",
                    "localizedDescription": L10n.t("无法检查更新（API 限额或网络）",
                                                   "Update check unavailable (rate limit or network)")
                ]
                if let date = known?.publishedAt { entry["versionDate"] = ISO8601DateFormatter().string(from: date) }
                apps.append(entry)
                continue
            }

            var entry: [String: Any] = [
                "name": appName ?? bundleID,
                "bundleIdentifier": bundleID,
                "version": latest.version,
                "downloadURL": asset.browserDownloadURL,
                "localizedDescription": L10n.t("来自绑定的 GitHub 源（\(bound.ref.slug)）",
                                               "From the bound GitHub source (\(bound.ref.slug))")
            ]
            if let date = latest.publishedAt { entry["versionDate"] = date }
            if let size = asset.size { entry["size"] = size }
            apps.append(entry)
        }

        let payload: [String: Any] = [
            "name": displayName,
            "identifier": identifier,
            "apps": apps
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return 0 }
        UserDefaults.standard.set(Date(), forKey: "kBoundFeedLastSync")
        try? data.write(to: fileURL, options: .atomic)

        await ensureRepo(viewModel: viewModel, data: data)
        return apps.count
    }

    private static func ensureRepo(viewModel: AppStoreViewModel, data: Data) async {
        dedupe(viewModel: viewModel)

        if let existing = viewModel.savedRepos.first(where: isFeedRepo) {
            await viewModel.fetchRepo(id: existing.id)
            // sync() just rewrote the JSON, so re-inject unconditionally.
            applyLocally(viewModel: viewModel, repoID: existing.id, data: data)
            if let index = viewModel.savedRepos.firstIndex(where: { $0.id == existing.id }),
               viewModel.savedRepos[index].isEnabled == false {
                viewModel.savedRepos[index].isEnabled = true
                viewModel.saveRepos()
            }
            return
        }

        let repo = SavedRepo(url: fileURL, name: displayName, isEnabled: true)
        viewModel.savedRepos.insert(repo, at: 0)
        viewModel.saveRepos()
        await viewModel.fetchRepo(id: repo.id)
        applyLocally(viewModel: viewModel, repoID: repo.id, data: data)
    }

    /// Fallback when URLSession refuses the file URL: decode ourselves and inject the result.
    private static func applyLocally(viewModel: AppStoreViewModel, repoID: String, data: Data) {
        guard var repo = viewModel.getRepo(repoID),
              let decoded = try? JSONDecoder().decode(RepoResponse.self, from: data) else { return }
        repo.name = displayName
        repo.cachedApps = decoded.apps.map { app in
            var copy = app
            copy.sourceRepoName = displayName
            return copy
        }
        for app in decoded.apps { SourceOriginStore.shared.setURL(app.downloadURL, repoID: repoID) }
        repo.appCount = decoded.apps.count
        repo.fetchStatus = .success
        repo.isEnabled = true
        viewModel.updateNode(repo)
        viewModel.saveRepos()
        Task { await viewModel.refreshDisplayApps() }
    }
}
