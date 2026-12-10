import SwiftUI

/// HEAD-only update detection for direct ipa links.
///
/// Only the same URL is watched: a repository that renames its file on every release cannot be
/// detected here, which is why the manual binding form says so explicitly.
enum ExternalLinkChecker {
    struct HeadInfo {
        let ok: Bool
        let status: Int
        let etag: String?
        let lastModified: String?
        let size: Int64?
    }

    struct Summary {
        var checked = 0
        var updates = 0
        var failed = 0
    }

    static func head(_ urlString: String) async -> HeadInfo {
        guard let url = URL(string: urlString) else {
            return HeadInfo(ok: false, status: 0, etag: nil, lastModified: nil, size: nil)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 10
        request.setValue("Livebox", forHTTPHeaderField: "User-Agent")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return HeadInfo(ok: false, status: 0, etag: nil, lastModified: nil, size: nil)
            }
            let length = http.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
            return HeadInfo(ok: http.statusCode < 400,
                            status: http.statusCode,
                            etag: http.value(forHTTPHeaderField: "ETag"),
                            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                            size: length)
        } catch {
            return HeadInfo(ok: false, status: 0, etag: nil, lastModified: nil, size: nil)
        }
    }

    @MainActor
    @discardableResult
    static func refreshAll(installedApps: [LocalApp], log: Bool = true) async -> Summary {
        var summary = Summary()
        for link in ExternalLinkStore.shared.activeLinks {
            let info = await head(link.url)
            summary.checked += 1
            guard info.ok else {
                summary.failed += 1
                Logger.shared.error("ExternalLink check failed: \(link.bundleID) HTTP \(info.status)")
                ExternalLinkStore.shared.markChecked(bundleID: link.bundleID)
                continue
            }

            let installedVersion = installedApps.first(where: { $0.bundleID == link.bundleID })?.version
            let hadBaseline = link.etag != nil || link.lastModified != nil || link.size != nil
            let changed = hadBaseline
                && (info.etag != link.etag || info.lastModified != link.lastModified || info.size != link.size)

            let hasUpdate: Bool
            if let offered = link.version, let installedVersion,
               VersionText.isNumeric(offered), VersionText.isNumeric(installedVersion) {
                hasUpdate = VersionText.isNewer(offered, than: installedVersion)
            } else {
                // No usable version in the file name: compare metadata only.
                hasUpdate = changed
            }

            ExternalLinkStore.shared.applyHead(bundleID: link.bundleID,
                                               etag: info.etag,
                                               lastModified: info.lastModified,
                                               size: info.size,
                                               hasUpdate: hasUpdate)
            if hasUpdate { summary.updates += 1 }
            if log {
                let why = changed ? "metadata changed" : "unchanged"
                let state = hasUpdate ? "update" : "latest"
                Logger.shared.log("ExternalLink check: \(link.bundleID) \(info.status) \(why) -> \(state)")
            }
        }
        if log {
            Logger.shared.log("External links: \(summary.checked) checked, \(summary.updates) update, \(summary.failed) failed")
        }
        return summary
    }

    /// `twoyi_1.5.0_968.ipa` -> `1.5.0`
    static func version(from urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        let pattern = #"(\d+(?:\.\d+){1,2})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = name as NSString
        guard let match = regex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }
}

/// Turns external links into a regular AltStore style source, registered next to the bound feed.
@MainActor
enum ExternalSourceFeed {
    static let identifier = "livebox.external"

    static var displayName: String {
        L10n.t("外链", "External links")
    }

    private static var isSyncing = false

    static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("external_feed.json")
    }

    private static func isFeedRepo(_ repo: SavedRepo) -> Bool {
        if let url = repo.url, url.isFileURL,
           url.lastPathComponent == fileURL.lastPathComponent {
            return true
        }
        return repo.name == displayName
    }

    /// Rebuilds `external_feed.json` and refreshes the repository entry. Returns the app count.
    @discardableResult
    static func sync(viewModel: AppStoreViewModel, installedApps: [LocalApp]) async -> Int {
        guard !isSyncing else { return 0 }
        isSyncing = true
        defer { isSyncing = false }

        let links = ExternalLinkStore.shared.activeLinks
        var apps: [[String: Any]] = []
        for link in links {
            let installed = installedApps.first(where: { $0.bundleID == link.bundleID })
            let host = ExternalLinkStore.shared.host(of: link.url)
            var entry: [String: Any] = [
                "name": installed?.name ?? link.appName,
                "bundleIdentifier": link.bundleID,
                "version": link.version ?? L10n.t("外链", "External"),
                "downloadURL": link.url,
                "localizedDescription": L10n.t("来自外部直链（\(host)）", "From an external link (\(host))")
            ]
            if let checked = link.lastCheckedAt {
                entry["versionDate"] = ISO8601DateFormatter().string(from: checked)
            }
            if let size = link.size { entry["size"] = size }
            if let app = installed, let icon = SourceIconResolver.cachedIconURLString(for: app) {
                entry["iconURL"] = icon
            }
            apps.append(entry)
        }

        let payload: [String: Any] = [
            "name": displayName,
            "identifier": identifier,
            "apps": apps
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return 0 }
        try? data.write(to: fileURL, options: .atomic)

        await ensureRepo(viewModel: viewModel, data: data)
        return apps.count
    }

    private static func ensureRepo(viewModel: AppStoreViewModel, data: Data) async {
        if let existing = viewModel.savedRepos.first(where: isFeedRepo) {
            await viewModel.fetchRepo(id: existing.id)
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

    private static func applyLocally(viewModel: AppStoreViewModel, repoID: String, data: Data) {
        guard var repo = viewModel.getRepo(repoID),
              let decoded = try? JSONDecoder().decode(RepoResponse.self, from: data) else { return }
        repo.name = displayName
        var seen = Set<String>()
        let unique = decoded.apps.filter { seen.insert($0.bundleIdentifier).inserted }
        repo.cachedApps = unique.map { app in
            var copy = app
            copy.sourceRepoName = displayName
            return copy
        }
        repo.appCount = unique.count
        repo.fetchStatus = .success
        repo.isEnabled = true
        viewModel.updateNode(repo)
        viewModel.saveRepos()
        Task { await viewModel.refreshDisplayApps() }
    }
}


// MARK: - Refresh sheet

/// `刷新外链` list: every active link with its last state and per-row actions.
struct ExternalLinksSheet: View {
    let installedApps: [LocalApp]
    @ObservedObject var viewModel: AppStoreViewModel
    @ObservedObject private var store = ExternalLinkStore.shared

    @Environment(\.dismiss) private var dismiss
    @State private var checking: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                if store.activeLinks.isEmpty {
                    Text(L10n.t("还没有外链", "No external links yet"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(store.activeLinks) { link in
                    row(link)
                }
            }
            .navigationTitle(L10n.t("外链", "External links"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
        }
    }

    private func row(_ link: ExternalLink) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(installedApps.first(where: { $0.bundleID == link.bundleID })?.name ?? link.appName)
                    .font(.headline)
                Spacer()
                if checking.contains(link.bundleID) {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Text(statusText(link))
                        .font(.caption)
                        .foregroundColor(statusColor(link))
                }
            }
            Text(link.bundleID)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(link.url)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
            HStack(spacing: 10) {
                if let version = link.version {
                    Text("v\(version)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                if let size = link.size {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            HStack(spacing: 10) {
                Button(L10n.t("更新", "Update")) {
                    Task { await check(link) }
                }
                Button(L10n.t("解绑", "Unbind"), role: .destructive) {
                    store.remove(bundleID: link.bundleID)
                    Task { await ExternalSourceFeed.sync(viewModel: viewModel, installedApps: installedApps) }
                }
                Button(L10n.t("打开", "Open")) {
                    if let url = URL(string: link.url) { UIApplication.shared.open(url) }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private func statusText(_ link: ExternalLink) -> String {
        if link.lastCheckedAt == nil { return L10n.t("未检测", "Not checked") }
        if link.hasUpdate == true { return L10n.t("有更新", "Update") }
        return L10n.t("最新", "Latest")
    }

    private func statusColor(_ link: ExternalLink) -> Color {
        if link.lastCheckedAt == nil { return .secondary }
        return link.hasUpdate == true ? .blue : .secondary
    }

    private func check(_ link: ExternalLink) async {
        checking.insert(link.bundleID)
        defer { checking.remove(link.bundleID) }
        let info = await ExternalLinkChecker.head(link.url)
        guard info.ok else {
            NotificationManager.shared.show(
                title: L10n.t("外链", "External link"),
                message: L10n.t("检查失败：链接无法访问（HTTP \(info.status)）", "Check failed: link unreachable (HTTP \(info.status))"),
                type: .error)
            return
        }
        let installedVersion = installedApps.first { $0.bundleID == link.bundleID }?.version
        let hadBaseline = link.etag != nil || link.lastModified != nil || link.size != nil
        let changed = hadBaseline && (info.etag != link.etag || info.lastModified != link.lastModified || info.size != link.size)
        let hasUpdate: Bool
        if let offered = link.version, let installedVersion,
           VersionText.isNumeric(offered), VersionText.isNumeric(installedVersion) {
            hasUpdate = VersionText.isNewer(offered, than: installedVersion)
        } else {
            hasUpdate = changed
        }
        store.applyHead(bundleID: link.bundleID, etag: info.etag, lastModified: info.lastModified, size: info.size, hasUpdate: hasUpdate)
        await ExternalSourceFeed.sync(viewModel: viewModel, installedApps: installedApps)
    }
}
