import SwiftUI
import Combine

/// Two-word bilingual helper.
///
/// The app ships a single `zh-Hans` strings file whose keys are English, and it lets the user
/// force a language with `kAppLanguage`. Rather than adding a whole new localization bundle for
/// the 2.0 screen, the new strings are written as explicit zh/en pairs here.
enum L10n {
    static var prefersChinese: Bool {
        switch UserDefaults.standard.string(forKey: "kAppLanguage") ?? "system" {
        case "zh-Hans":
            return true
        case "en":
            return false
        default:
            return Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
        }
    }

    static func t(_ zh: String, _ en: String) -> String {
        prefersChinese ? zh : en
    }
}

/// Latest GitHub release date per app, used by the "release date" sort.
///
/// A release date only exists after asking GitHub, so the values are cached for six hours and
/// kept across launches. Apps without a binding (or without a usable release) have no entry and
/// sort to the end.
@MainActor
final class ReleaseDateCache: ObservableObject {
    static let shared = ReleaseDateCache()

    @Published private(set) var dates: [String: Date] = [:]

    private let storageKey = "kReleaseDatesV2"
    private let lifetime: TimeInterval = 6 * 3600
    private var lastFetch: [String: Date] = [:]
    private var inFlight = false

    private init() { load() }

    func date(for bundleID: String) -> Date? { dates[bundleID] }

    func refreshIfNeeded(_ apps: [LocalApp]) async {
        guard !inFlight else { return }
        inFlight = true
        defer { inFlight = false }

        let token = (UserDefaults.standard.string(forKey: "kGitHubToken") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = false

        for app in apps {
            guard let ref = GitHubProvenanceStore.shared.confirmedSource(for: app.bundleID) else { continue }
            if let fetched = lastFetch[app.bundleID], Date().timeIntervalSince(fetched) < lifetime { continue }
            do {
                let releases = try await GitHubAPI.fetchReleases(ref, token: token.isEmpty ? nil : token)
                let usable = releases.filter { !$0.draft && $0.ipaAsset(matching: app.name) != nil }
                if let latest = usable.max(by: { VersionText.isNewer($1.version, than: $0.version) }),
                   let raw = latest.publishedAt,
                   let date = Self.parse(raw) {
                    dates[app.bundleID] = date
                    changed = true
                }
            } catch {
                // Offline or rate limited: keep whatever we had and try again later.
            }
            lastFetch[app.bundleID] = Date()
        }

        if changed { save() }
    }

    private static func parse(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw)
    }

    private func load() {
        guard let stored = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Double] else { return }
        dates = stored.compactMapValues { Date(timeIntervalSince1970: $0) }
    }

    private func save() {
        UserDefaults.standard.set(dates.mapValues { $0.timeIntervalSince1970 }, forKey: storageKey)
    }
}

/// Which slice of the installed apps the page is showing.
/// `.all` keeps the grid; the two filtered modes use App Store style rows so the
/// download / install / bind control has room on the right.
enum AppsFilter {
    case all
    case bound
    case unbound
}

struct InstalledAppsView: View {
    @EnvironmentObject var downloadManager: DownloadManager
    @Binding var selectedTab: Int
    @ObservedObject var viewModel: AppStoreViewModel
    @ObservedObject var github = GitHubSourceCenter.shared
    @ObservedObject private var releaseDates = ReleaseDateCache.shared
    @ObservedObject private var externalLinks = ExternalLinkStore.shared

    @State private var filter: AppsFilter = .all
    @State private var searchText = ""
    @State private var showAllSources = false
    @State private var bindTarget: LocalApp? = nil
    @State private var pendingInstall: PendingInstall? = nil
    @State private var manualTarget: LocalApp? = nil
    @State private var shareURL: URL? = nil
    @State private var didCheckUpdates = false
    @State private var updateSheetItems: [AppUpdateSheetItem] = []
    @State private var showUpdatesSheet = false
    @ObservedObject private var tabReset = TabResetCenter.shared
    @ObservedObject private var provenance = GitHubProvenanceStore.shared
    @State private var didScanSources = false
    @State private var isScanning = false
    @State private var showMultitaskGuide = false
    @State private var batchQueue: [LocalApp] = []
    @State private var batchTotal = 0
    @State private var batchDone = 0
    @State private var batchStalled: LocalApp? = nil
    @State private var missingIPABackup: LocalApp? = nil
    @AppStorage("kInstalledSort") private var sortRaw: String = "name"

    private let columns = [GridItem(.adaptive(minimum: 80, maximum: 100), spacing: 20, alignment: .top)]

    // MARK: - Data

    private func isFeed(_ repo: SavedRepo) -> Bool {
        repo.url?.lastPathComponent == "bound_feed.json"
    }

    private func isExternalFeed(_ repo: SavedRepo) -> Bool {
        repo.url?.lastPathComponent == "external_feed.json"
    }

    /// Bundle IDs that exist in the user's own sources (all repos except the bound feed).
    /// An app counts as "source" whenever the store could install or update it from there.
    private var fileSourceBundleIDs: Set<String> {
        var ids = Set<String>()
        func walk(_ nodes: [SavedRepo]) {
            for node in nodes {
                if isFeed(node) || isExternalFeed(node) { continue }
                if let apps = node.cachedApps {
                    for app in apps { ids.insert(app.bundleIdentifier.lowercased()) }
                }
                if let children = node.children { walk(children) }
            }
        }
        walk(viewModel.savedRepos)
        return ids
    }

    /// A GitHub binding wins over everything else: apps with a confirmed binding are "bound",
    /// the rest are "unbound" (sources and external links no longer decide the category).
    private var boundApps: [LocalApp] {
        var list = downloadManager.installedApps.filter { github.confirmedSlug(for: $0.bundleID) != nil }
        let installedIDs = Set(downloadManager.installedApps.map { $0.bundleID })
        for (bundleID, _) in provenance.sources where provenance.confirmedSource(for: bundleID) != nil {
            guard !installedIDs.contains(bundleID) else { continue }
            list.append(missingBoundApp(bundleID: bundleID))
        }
        // Repo "bind as a new app" entries: shown immediately (before installation) with the
        // repo's name/icon; once an ipa is downloaded they turn into a normal bundle-ID binding.
        for (fullName, record) in RepoLibraryStore.shared.pendingBinds {
            let pseudoID = "pending:\(fullName)"
            guard !installedIDs.contains(pseudoID) else { continue }
            list.append(LocalApp(name: record.name,
                                 bundleID: pseudoID,
                                 version: nil,
                                 url: downloadManager.currentAppsFolder.appendingPathComponent("\(fullName).app"),
                                 iconURL: RepoIconResolver.shared.icon(for: record).flatMap { URL(string: $0) }))
        }
        return list
    }

    /// A confirmed binding whose app is not installed yet: shown greyed out with 未安装 and a
    /// Download button so it does not have to be installed before binding.
    private func missingBoundApp(bundleID: String) -> LocalApp {
        let bound = provenance.sources[bundleID]
        let storeItem = viewModel.bestStoreItem(for: bundleID)
        let name = storeItem?.name ?? bound?.appName ?? bundleID
        var iconURL = storeItem?.iconURL.flatMap { URL(string: $0) }
        if iconURL == nil, let ref = bound?.ref {
            let records = RepoLibraryStore.shared.mine + RepoLibraryStore.shared.followed
            if let record = records.first(where: { $0.ref == ref }) {
                if let icon = RepoIconResolver.shared.icon(for: record) {
                    iconURL = URL(string: icon)
                }
            }
        }
        return LocalApp(name: name,
                        bundleID: bundleID,
                        version: nil,
                        url: downloadManager.currentAppsFolder.appendingPathComponent("\(bundleID).app"),
                        iconURL: iconURL)
    }

    private var unboundApps: [LocalApp] {
        downloadManager.installedApps.filter { github.confirmedSlug(for: $0.bundleID) == nil }
    }

    private var shownApps: [LocalApp] {
        let base: [LocalApp]
        switch filter {
        case .all:
            base = downloadManager.installedApps + boundApps.filter {
                !downloadManager.isAppInstalled(bundleID: $0.bundleID)
            }
        case .bound: base = boundApps
        case .unbound: base = unboundApps
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty ? base : base.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.bundleID.localizedCaseInsensitiveContains(query)
        }
        return sorted(filtered)
    }

    private func sorted(_ apps: [LocalApp]) -> [LocalApp] {
        switch sortRaw {
        case "nameReverse":
            return apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case "version":
            return apps.sorted {
                ($0.version ?? "").compare($1.version ?? "", options: .numeric) == .orderedDescending
            }
        case "releaseDate":
            return apps.sorted { lhs, rhs in
                let left = releaseDates.date(for: lhs.bundleID)
                let right = releaseDates.date(for: rhs.bundleID)
                switch (left, right) {
                case let (x?, y?):
                    if x != y { return x > y }
                case (nil, _?):
                    return false
                case (_?, nil):
                    return true
                case (nil, nil):
                    break
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        default:
            return apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    /// Newest .ipa we can download for this app: GitHub binding first, then the store entry.
    private func offeredVersion(for app: LocalApp) -> String? {
        if let info = github.updates[app.bundleID] { return info.version }
        return viewModel.bestStoreItem(for: app.bundleID)?.version
    }

    private func updateURL(for app: LocalApp) -> URL? {
        if app.bundleID.hasPrefix("pending:"),
           let url = RepoLibraryStore.shared.pendingAssetURL(forFullName: String(app.bundleID.dropFirst(8))) {
            return URL(string: url)
        }
        if let info = github.updates[app.bundleID] {
            // Rolling-tag releases carry a date, not a version. If that release is not newer than
            // what is installed, there is nothing to do - showing "Install" next to an old local
            // file would just restart the same build.
            if !VersionText.isNumeric(info.version),
               let published = info.publishedAt,
               let installed = downloadManager.installDate(for: app),
               published <= installed.addingTimeInterval(60) {
                return nil
            }
            return URL(string: info.downloadURL)
        }
        // Store fallback: only when the store actually has something newer, otherwise the row
        // would offer "Download" forever instead of settling on "Latest".
        if let item = viewModel.bestStoreItem(for: app.bundleID),
           VersionText.isNewer(item.version, than: app.version ?? "") {
            return URL(string: item.downloadURL)
        }
        // Lowest priority: only used when neither GitHub nor a store source has an answer.
        if let link = ExternalLinkStore.shared.binding(for: app.bundleID), link.state == .active {
            if let offered = link.version, let installed = app.version,
               VersionText.isNumeric(offered), VersionText.isNumeric(installed),
               VersionText.isNewer(offered, than: installed) {
                return URL(string: link.url)
            }
            if link.hasUpdate == true { return URL(string: link.url) }
        }
        // Bound before installation: a downloaded ipa may already exist (its remote URL maps to
        // the local file), or the store has the app but no installed version to compare against.
        if let local = downloadManager.ipaInDownloads(matching: app),
           let remote = downloadManager.remoteURLString(for: local) {
            return URL(string: remote)
        }
        if app.version == nil, let item = viewModel.bestStoreItem(for: app.bundleID) {
            return URL(string: item.downloadURL)
        }
        return nil
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Text(L10n.t("我的应用", "My Apps"))
                    .font(.largeTitle.weight(.bold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 4)

                HStack {
                    countBar
                    Spacer(minLength: 0)
                }
                .padding(.horizontal)

                segmented
                searchRow
                content
            }
            .id(tabReset.inner[1] ?? 0)
            .sheet(isPresented: $showUpdatesSheet) {
                AppUpdatesSheet(items: updateSheetItems,
                                onDownload: { downloadManager.startDownload(url: $0) },
                                onInstall: { file, app in installFromUpdateSheet(file: file, app: app) },
                                onDownloadAll: {
                                    for item in updateSheetItems {
                                        if let url = item.downloadURL {
                                            downloadManager.startDownload(url: url)
                                        }
                                    }
                                })
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    headerAction
                }
            }
            .alert(Text(L10n.t("找不到当前版本的 ipa", "No .ipa for the installed version")), isPresented: Binding(
                get: { missingIPABackup != nil },
                set: { if !$0 { missingIPABackup = nil } }
            ), presenting: missingIPABackup) { app in
                Button((L10n.t("改为备份完整快照并继续", "Snapshot instead and continue"))) {
                    downloadManager.fullSnapshotBeforeUpdate = true
                    missingIPABackup = nil
                    if let url = updateURL(for: app), let file = downloadManager.getLocalFile(for: url) {
                        performInstall(file: file, app: app)
                    }
                }
                Button((L10n.t("不备份继续", "Continue without backup"))) {
                    missingIPABackup = nil
                    if let url = updateURL(for: app), let file = downloadManager.getLocalFile(for: url) {
                        performInstall(file: file, app: app)
                    }
                }
                Button((L10n.t("取消", "Cancel")), role: .cancel) { missingIPABackup = nil }
            } message: { app in
                Text(L10n.t("下载目录里没有 \(app.name) 当前版本的 ipa，无法备份当前 ipa。",
                            "There is no .ipa for the installed version of \(app.name), so it cannot be backed up."))
            }
            .alert(Text(L10n.t("需要以多任务模式启动", "Multitask required")), isPresented: $showMultitaskGuide) {
                Button((L10n.t("复制步骤", "Copy steps"))) {
                    UIPasteboard.general.string = LCEnvironment.guideText
                }
                Button((L10n.t("知道了", "OK")), role: .cancel) { }
            } message: {
                Text(LCEnvironment.guideText)
            }
            .alert(Text(L10n.t("批量更新暂停", "Batch update paused")), isPresented: Binding(
                get: { batchStalled != nil },
                set: { if !$0 { batchStalled = nil } }
            ), presenting: batchStalled) { app in
                Button((L10n.t("继续下一个", "Continue"))) {
                    batchStalled = nil
                    runNextBatchUpdate()
                }
                Button((L10n.t("停止", "Stop")), role: .cancel) {
                    batchStalled = nil
                    batchQueue = []
                }
            } message: { app in
                Text(L10n.t("这个应用看起来没有装成（可能取消了）。", "This app does not look installed (maybe cancelled)."))
            }
            .alert(Text(L10n.t("打开 LiveContainer 完成更新", "Open LiveContainer to finish updating")),
                   isPresented: installAlertBinding) {
                Button((L10n.t("继续", "Continue"))) {
                    let request = pendingInstall
                    pendingInstall = nil
                    if let request {
                        // Keep a copy for the backup folder, then hand over a throwaway file:
                        // LiveContainer deletes whatever .ipa it installs from.
                        downloadManager.archiveIPABeforeInstall(request.file, app: request.app)
                        shareURL = stageForSharing(request.file)
                    }
                }
                Button((L10n.t("取消", "Cancel")), role: .cancel) {
                    pendingInstall = nil
                }
            } message: {
                Text(L10n.t("下一步在分享面板里选择 LiveContainer，由它打补丁并完成安装；装好后切回这里可以继续下一个。",
                            "Pick LiveContainer in the share sheet so it can patch and install the app. Come back here for the next one."))
            }
            .sheet(isPresented: $showAllSources) {
                SourceConfirmationSheet(bundleIDFilter: nil,
                                        allowedBundleIDs: Set(unboundApps.map { $0.bundleID }))
            }
            .sheet(item: $bindTarget) { app in
                SourceConfirmationSheet(bundleIDFilter: app.bundleID)
            }
            .sheet(item: $manualTarget) { app in
                ManualSourceSheet(app: app, viewModel: viewModel)
            }
            .task {
                BoundSourceFeed.repair(viewModel: viewModel)
                await github.refresh(installedApps: downloadManager.installedApps,
                                     storeApps: viewModel.displayApps,
                                     excludingCandidatesFor: fileSourceBundleIDs)
                await BoundSourceFeed.sync(viewModel: viewModel, installedApps: downloadManager.installedApps, force: true)
                await ExternalSourceFeed.sync(viewModel: viewModel, installedApps: downloadManager.installedApps)
                if sortRaw == "releaseDate" {
                    await releaseDates.refreshIfNeeded(downloadManager.installedApps)
                }
            }
            .onAppear { downloadManager.refreshInstalledApps() }
            .onChange(of: filter) { _ in
                didCheckUpdates = false
                didScanSources = false
            }
            .onChange(of: sortRaw) { value in
                guard value == "releaseDate" else { return }
                Task { await releaseDates.refreshIfNeeded(downloadManager.installedApps) }
            }
        }
    }

    private var installAlertBinding: Binding<Bool> {
        Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } })
    }

    @ViewBuilder
    private var headerAction: some View {
        if filter == .all {
            Menu {
                Picker((L10n.t("排序", "Sort By")), selection: $sortRaw) {
                    Text(L10n.t("名称", "Name")).tag("name")
                    Text(L10n.t("名称（倒序）", "Name (Z-A)")).tag("nameReverse")
                    Text(L10n.t("版本", "Version")).tag("version")
                    Text(L10n.t("更新日期", "Release date")).tag("releaseDate")
                }
            } label: {
                Text(L10n.t("排序", "Sort"))
            }
        } else if filter == .unbound {
            Button(scanButtonLabel) {
                Task { await scanSources() }
            }
            .disabled(isScanning)
        } else {
            Button((L10n.t("检查更新", "Check Updates"))) {
                Task { await checkUpdates() }
            }
            .disabled(isScanning)
        }
    }

    // MARK: - Count bar

    private var segmentApps: [LocalApp] {
        switch filter {
        case .all: return downloadManager.installedApps
        case .bound: return boundApps
        case .unbound: return unboundApps
        }
    }

    /// Same rule as the row button: a local ipa that predates the offered release shows "Update".
    private func localIsStale(_ local: URL, app: LocalApp) -> Bool {
        let offered = offeredVersion(for: app)
        let offeredDate = github.updates[app.bundleID]?.publishedAt
        let localVersion = downloadManager.ipaVersion(local)
        if let offered, let localVersion, VersionText.isNumeric(offered), VersionText.isNumeric(localVersion) {
            return VersionText.isNewer(offered, than: localVersion)
        }
        guard let offeredDate else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: local.path),
              let modified = attrs[.modificationDate] as? Date else { return false }
        return modified < offeredDate.addingTimeInterval(-60)
    }

    private var pendingUpdateCount: Int {
        segmentApps.filter { app in
            guard let url = updateURL(for: app) else { return false }
            guard let local = downloadManager.getLocalFile(for: url) else { return true }
            return localIsStale(local, app: app)
        }.count
    }

    private var pendingInstallCount: Int {
        segmentApps.filter { app in
            guard let url = updateURL(for: app),
                  let local = downloadManager.getLocalFile(for: url) else { return false }
            return !localIsStale(local, app: app)
        }.count
    }

    /// Read-only summary; extra fields appear only after the matching check has run.
    private var countBar: some View {
        HStack(spacing: 10) {
            Text(L10n.t("应用数量：\(segmentApps.count)", "Apps: \(segmentApps.count)"))
                .font(.subheadline.weight(.semibold))
            if filter == .unbound {
                if didScanSources {
                    let unknown = max(0, unboundApps.count - unboundWithCandidate.count)
                    if unknown > 0 {
                        Text(L10n.t("未知：\(unknown)", "Unknown: \(unknown)"))
                            .font(.subheadline).foregroundColor(.secondary)
                    }
                    if unboundWithCandidate.count > 0 {
                        Text(L10n.t("待确认：\(unboundWithCandidate.count)", "To confirm: \(unboundWithCandidate.count)"))
                            .font(.subheadline).foregroundColor(.orange)
                    }
                }
            } else if didCheckUpdates {
                if pendingUpdateCount > 0 {
                    Text(L10n.t("待更新：\(pendingUpdateCount)", "Updates: \(pendingUpdateCount)"))
                        .font(.subheadline).foregroundColor(.blue)
                }
                if pendingInstallCount > 0 {
                    Text(L10n.t("待安装：\(pendingInstallCount)", "To install: \(pendingInstallCount)"))
                        .font(.subheadline).foregroundColor(.green)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(Color(uiColor: .secondarySystemBackground)))
        .fixedSize()
    }

    // MARK: - Top bars

    private var segmented: some View {
        HStack(spacing: 8) {
            segmentButton(.bound)
            segmentButton(.unbound)
        }
        .padding(.horizontal)
        .padding(.top, 6)
    }

    private func segmentButton(_ target: AppsFilter) -> some View {
        let active = filter == target
        let label: String
        switch target {
        case .bound: label = L10n.t("已绑定", "Bound")
        case .unbound: label = L10n.t("未绑定", "Unbound")
        case .all: label = ""
        }

        return Button {
            // Tapping the active segment again goes back to the full grid.
            filter = active ? .all : target
        } label: {
            Text(label)
                .font(.subheadline.weight(active ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(active ? Color.accentColor.opacity(0.18) : Color(uiColor: .secondarySystemBackground))
                .foregroundColor(active ? Color.accentColor : Color.primary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var searchRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField((L10n.t("搜索应用", "Search apps")), text: $searchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            if filter != .all {
                Button {
                    primaryAction()
                } label: {
                    Text(primaryActionTitle)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .background(Color.accentColor.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .disabled(isScanning || batchActionIsEmpty)
                .opacity(batchActionIsEmpty ? 0.5 : 1)
                .frame(width: 100)
            }
        }
        .padding(.horizontal)
    }

    // MARK: - Content

    @ViewBuilder private var content: some View {
        if shownApps.isEmpty {
            emptyState
            Spacer()
        } else if filter == .all {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 24) {
                    ForEach(shownApps) { app in
                        InstalledAppItem(app: app, selectedTab: $selectedTab, viewModel: viewModel)
                    }
                }
                .padding()
            }
            .refreshable { await pullRefresh() }
        } else {
            List {
                ForEach(shownApps) { app in
                    InstalledAppRow(
                        app: app,
                        filter: filter,
                        updateURL: updateURL(for: app),
                        updatePublishedAt: github.updates[app.bundleID]?.publishedAt
                            ?? viewModel.bestStoreItem(for: app.bundleID)?.versionDate
                                .flatMap { ISO8601DateFormatter().date(from: $0) },
                        updateVersion: offeredVersion(for: app),
                        candidate: github.candidate(for: app.bundleID),
                        onDownload: { downloadManager.startDownload(url: $0) },
                        onInstall: { file in
                            guard !downloadManager.isHandingOff else { return }
                            if let problem = IPAValidation.problem(with: file) {
                                NotificationManager.shared.show(
                                    title: L10n.t("这个 ipa 装不了", "This .ipa cannot be installed"),
                                    message: problem,
                                    type: .error)
                                return
                            }
                            // H.3: only nag when the ipa backup is on and the snapshot is off.
                            if downloadManager.backupIPABeforeUpdate,
                               !downloadManager.fullSnapshotBeforeUpdate,
                               downloadManager.ipaInDownloads(matching: app) == nil {
                                missingIPABackup = app
                                return
                            }
                            performInstall(file: file, app: app)
                        },
                        onBind: { bindTarget = $0 },
                        onManualBind: { manualTarget = $0 }
                    )
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        if github.confirmedSlug(for: app.bundleID) != nil {
                            Button {
                                unbind(app)
                            } label: {
                                Label(L10n.t("解绑", "Unbind"), systemImage: "link.badge.minus")
                            }
                            .tint(.red)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .refreshable { await pullRefresh() }
        }
    }

    private var emptyStateText: String {
        switch filter {
        case .unbound:
            return L10n.t("未绑定的应用还没有更新源，点「检查来源」扫描。",
                          "No update source yet. Tap Check Sources to scan.")
        default:
            return L10n.t("解压到应用目录的 App 会显示在这里。",
                          "Apps installed into the applications folder show up here.")
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Text(L10n.t("没有应用", "No Apps"))
        } description: {
            Text(emptyStateText)
        }
        .padding(.top, 40)
    }

    // MARK: - Actions

    /// Bound -> bulk download, unbound -> bind everything.
    private enum BoundAction {
        case none
        case downloadAll
        case updateAll
    }

    /// Bound apps that are actually installed (bulk actions and update checks ignore
    /// bindings whose app is not installed yet).
    private var installedBoundApps: [LocalApp] {
        boundApps.filter { downloadManager.isAppInstalled(bundleID: $0.bundleID) }
    }

    /// Apps that still have an update available.
    private var pendingUpdateApps: [LocalApp] {
        boundApps.filter {
            downloadManager.isAppInstalled(bundleID: $0.bundleID) && updateURL(for: $0) != nil
        }
    }

    /// Of those, the ones without a local .ipa yet.
    private var missingDownloadApps: [LocalApp] {
        pendingUpdateApps.filter { app in
            guard let url = updateURL(for: app) else { return false }
            return downloadManager.getLocalFile(for: url) == nil
                && downloadManager.downloadStates[url] == nil
        }
    }

    /// Unbound apps that already have a GitHub candidate, i.e. rows whose button reads "Bind".
    private var unboundWithCandidate: [LocalApp] {
        unboundApps.filter { github.candidate(for: $0.bundleID) != nil }
    }

    /// "No updates" must look inert in both tabs, not only in Bound.
    private var batchActionIsEmpty: Bool {
        switch filter {
        case .bound: return boundAction == .none
        case .unbound: return unboundWithCandidate.isEmpty
        case .all: return false
        }
    }

    private var boundAction: BoundAction {
        if pendingUpdateApps.isEmpty { return .none }
        return missingDownloadApps.isEmpty ? .updateAll : .downloadAll
    }

    private var primaryActionTitle: String {
        switch filter {
        case .unbound:
            return L10n.t("全部绑定", "Bind All")
        case .all:
            return ""
        case .bound:
            switch boundAction {
            case .none:
                return L10n.t("未发现更新", "No Updates")
            case .downloadAll:
                return L10n.t("全部更新", "Update All")
            case .updateAll:
                return L10n.t("全部安装", "Install All")
            }
        }
    }

    private func primaryAction() {
        switch filter {
        case .bound:
            switch boundAction {
            case .none: break
            case .downloadAll: downloadAll(installedBoundApps)
            case .updateAll: startBatchUpdate(installedBoundApps)
            }
        case .unbound:
            // The scan lives in the toolbar; this button only opens the confirmed-candidate list.
            if !unboundWithCandidate.isEmpty { showAllSources = true }
        case .all:
            break
        }
    }

    /// Refresh only the sources that contain the apps in this tab.
    private func checkSourceUpdates() async {
        isScanning = true
        defer { isScanning = false }
        let ids = downloadManager.installedApps.map { $0.bundleID.lowercased() }
        var repoIDs = Set<String>()
        func walk(_ nodes: [SavedRepo]) {
            for node in nodes {
                if isFeed(node) { continue }
                if let apps = node.cachedApps,
                   apps.contains(where: { ids.contains($0.bundleIdentifier.lowercased()) }) {
                    repoIDs.insert(node.id)
                }
                if let children = node.children { walk(children) }
            }
        }
        walk(viewModel.savedRepos)
        var failed = 0
        for id in repoIDs {
            await viewModel.fetchRepo(id: id)
            if case .error = (viewModel.getRepo(id)?.fetchStatus ?? .idle) { failed += 1 }
        }
        // fetchRepo only refreshes the cached list; the row buttons read the comparison result.
        viewModel.checkForUpdates(installedApps: downloadManager.installedApps)

        didCheckUpdates = true
        let withUpdates = downloadManager.installedApps.filter { updateURL(for: $0) != nil }.count
        if repoIDs.isEmpty {
            NotificationManager.shared.show(
                title: L10n.t("刷新源", "Refresh Sources"),
                message: L10n.t("当前没有需要刷新的源", "Nothing to refresh"),
                type: .info)
        } else if failed == repoIDs.count {
            NotificationManager.shared.show(
                title: L10n.t("刷新源", "Refresh Sources"),
                message: L10n.t("刷新源失败：源无法访问（网络或地址失效）",
                                "Refresh failed: the source is unreachable (network or dead URL)"),
                type: .error)
        } else if withUpdates > 0 {
            NotificationManager.shared.show(
                title: L10n.t("刷新源", "Refresh Sources"),
                message: L10n.t("已刷新 \(repoIDs.count) 个源 · \(withUpdates) 个有更新",
                                "Refreshed \(repoIDs.count) source(s) · \(withUpdates) with updates"),
                type: .success)
        } else {
            NotificationManager.shared.show(
                title: L10n.t("刷新源", "Refresh Sources"),
                message: L10n.t("已刷新 \(repoIDs.count) 个源 · 全部已是最新",
                                "Refreshed \(repoIDs.count) source(s) · everything is up to date"),
                type: .info)
        }
    }

    private func unbind(_ app: LocalApp) {
        GitHubProvenanceStore.shared.removeBinding(for: app.bundleID)
        Task {
            await BoundSourceFeed.sync(viewModel: viewModel,
                                       installedApps: downloadManager.installedApps,
                                       force: true)
        }
    }

    /// Install/update through the shared entry: LC hand-off when multitask is on, file-level
    /// replacement when it is off and the switch is enabled.
    private func performInstall(file: URL, app: LocalApp) {
        Task {
            let before = downloadManager.installDate(for: app)
            let result = await downloadManager.installIPA(file, app: app)
            switch result {
            case .handedOff:
                ExternalLinkStore.shared.clearUpdate(bundleID: app.bundleID)
                let publishedAt = github.updates[app.bundleID]?.publishedAt ?? Date()
                downloadManager.watchInstalledVersion(for: app.bundleID, from: app.version) {
                    downloadManager.confirmInstallIfChanged(bundleID: app.bundleID,
                                                            since: before,
                                                            publishedAt: publishedAt)
                }
            case .fileLevel:
                ExternalLinkStore.shared.clearUpdate(bundleID: app.bundleID)
                NotificationManager.shared.show(
                    title: L10n.t("已安装", "Installed"),
                    message: L10n.t("\(app.name) 已用文件级方式安装，数据容器保留。",
                                    "\(app.name) installed via file-level replacement; data container kept."),
                    type: .success)
            case .needsMultitask:
                showMultitaskGuide = true
            case .containerMissing:
                NotificationManager.shared.show(
                    title: L10n.t("无法保留数据容器", "Data container not found"),
                    message: L10n.t("旧 .app 里没有 LCAppInfo.plist，已取消。",
                                    "The old .app has no LCAppInfo.plist. Cancelled."),
                    type: .error)
            case .failed(let message):
                NotificationManager.shared.show(
                    title: L10n.t("安装失败", "Install failed"),
                    message: message,
                    type: .error)
            }
        }
    }

    /// Serial batch update: LiveContainer's install dialog takes over the screen, so the next app
    /// may only be handed over once the previous one really finished.
    private func startBatchUpdate(_ apps: [LocalApp]) {
        if !LCEnvironment.canInstallInPlace,
           !UserDefaults.standard.bool(forKey: "kFileLevelUpdate") {
            showMultitaskGuide = true
            return
        }
        let queue = apps.filter { app in
            guard let url = updateURL(for: app) else { return false }
            return downloadManager.getLocalFile(for: url) != nil
        }
        guard !queue.isEmpty else { return }
        batchQueue = queue.map { $0 }
        batchTotal = batchQueue.count
        batchDone = 0
        runNextBatchUpdate()
    }

    private func runNextBatchUpdate() {
        guard !batchQueue.isEmpty else { return }
        let app = batchQueue.removeFirst()
        let before = app.version
        guard let url = updateURL(for: app), let file = downloadManager.getLocalFile(for: url) else {
            runNextBatchUpdate()
            return
        }
        Task {
            let result = await downloadManager.installIPA(file, app: app)
            switch result {
            case .handedOff:
                ExternalLinkStore.shared.clearUpdate(bundleID: app.bundleID)
                batchDone += 1
                NotificationManager.shared.show(
                    title: L10n.t("全部安装", "Install All"),
                    message: L10n.t("已交给 LiveContainer：\(batchDone)/\(batchTotal)",
                                    "Handed to LiveContainer: \(batchDone)/\(batchTotal)"),
                    type: .info)
                downloadManager.watchInstalledVersion(for: app.bundleID, from: before, timeout: 120) {
                    Task { @MainActor in
                        let installed = downloadManager.installedApps
                            .first { $0.bundleID == app.bundleID }?.version
                        if installed == before {
                            // No callback from LC: ask instead of firing the next URL, which LC drops.
                            batchStalled = app
                        } else {
                            runNextBatchUpdate()
                        }
                    }
                }
            case .fileLevel:
                ExternalLinkStore.shared.clearUpdate(bundleID: app.bundleID)
                batchDone += 1
                NotificationManager.shared.show(
                    title: L10n.t("全部安装", "Install All"),
                    message: L10n.t("已完成：\(batchDone)/\(batchTotal)",
                                    "Installed: \(batchDone)/\(batchTotal)"),
                    type: .info)
                runNextBatchUpdate()
            default:
                batchQueue = []
            }
        }
    }

    private func downloadAll(_ apps: [LocalApp]) {
        var started = 0
        for app in apps {
            guard let url = updateURL(for: app) else { continue }
            if downloadManager.getLocalFile(for: url) != nil { continue }
            if downloadManager.downloadStates[url] != nil { continue }
            downloadManager.startDownload(url: url)
            started += 1
        }
        if started > 0 {
            NotificationManager.shared.show(
                title: L10n.t("全部更新", "Update All"),
                message: L10n.t("已开始下载 \(started) 个", "Started downloading \(started)"),
                type: .info)
        }
    }

    private func checkUpdates(notify: Bool = true) async {
        isScanning = true
        defer { isScanning = false }
        viewModel.checkForUpdates(installedApps: downloadManager.installedApps)
        await github.refresh(installedApps: downloadManager.installedApps,
                             storeApps: viewModel.displayApps,
                             excludingCandidatesFor: fileSourceBundleIDs)
        await BoundSourceFeed.sync(viewModel: viewModel, installedApps: downloadManager.installedApps, force: true)
        didCheckUpdates = true

        let checked = boundApps.filter { downloadManager.isAppInstalled(bundleID: $0.bundleID) }.count
        let updates = connectedUpdatesCount()
        guard notify else { return }
        if let error = github.lastError, !error.isEmpty, !isCancellation(error) {
            NotificationManager.shared.show(
                title: L10n.t("检查更新", "Check Updates"),
                message: L10n.t("检查更新失败：\(error)", "Check failed: \(error)"),
                type: .error)
        } else if updates > 0 {
            NotificationManager.shared.show(
                title: L10n.t("检查更新", "Check Updates"),
                message: L10n.t("已检查 \(checked) 个应用 · \(updates) 个有更新",
                                "Checked \(checked) app(s) · \(updates) with updates"),
                type: .success)
        } else {
            NotificationManager.shared.show(
                title: L10n.t("检查更新", "Check Updates"),
                message: L10n.t("已检查 \(checked) 个应用 · 全部已是最新",
                                "Checked \(checked) app(s) · everything is up to date"),
                type: .info)
        }
    }

    /// Pull-to-refresh: check, then show the App Store-style update sheet when something is new.
    private func pullRefresh() async {
        await checkUpdates(notify: false)
        let items = buildUpdateItems()
        if items.isEmpty {
            NotificationManager.shared.show(
                title: L10n.t("检查更新", "Check Updates"),
                message: L10n.t("全部已是最新", "Everything is up to date"),
                type: .info)
        } else {
            updateSheetItems = items
            showUpdatesSheet = true
        }
    }

    private func buildUpdateItems() -> [AppUpdateSheetItem] {
        var out: [AppUpdateSheetItem] = []
        for app in downloadManager.installedApps {
            guard let url = updateURL(for: app) else { continue }
            let info = github.updates[app.bundleID]
            let storeItem = viewModel.bestStoreItem(for: app.bundleID)
            out.append(AppUpdateSheetItem(
                app: app,
                version: offeredVersion(for: app) ?? "",
                date: info?.publishedAt ?? storeItem?.parsedVersionDate,
                notes: info?.notes,
                downloadURL: url,
                source: info != nil ? .github : .store))
        }
        return out
    }

    private func installFromUpdateSheet(file: URL, app: LocalApp) {
        guard !downloadManager.isHandingOff else { return }
        if let problem = IPAValidation.problem(with: file) {
            NotificationManager.shared.show(
                title: L10n.t("这个 ipa 装不了", "This .ipa cannot be installed"),
                message: problem,
                type: .error)
            return
        }
        if downloadManager.backupIPABeforeUpdate,
           !downloadManager.fullSnapshotBeforeUpdate,
           downloadManager.ipaInDownloads(matching: app) == nil {
            missingIPABackup = app
            return
        }
        performInstall(file: file, app: app)
    }

    private func isCancellation(_ message: String) -> Bool {
        message.contains("取消") || message.lowercased().contains("cancel")
    }

    private func connectedUpdatesCount() -> Int {
        boundApps.filter {
            downloadManager.isAppInstalled(bundleID: $0.bundleID) && github.update(for: $0.bundleID) != nil
        }.count
    }

    private func refreshExternalLinks() async {
        isScanning = true
        defer { isScanning = false }
        let summary = await ExternalLinkChecker.refreshAll(installedApps: downloadManager.installedApps)
        await ExternalSourceFeed.sync(viewModel: viewModel, installedApps: downloadManager.installedApps)
        didCheckUpdates = true

        if summary.checked == 0 {
            NotificationManager.shared.show(
                title: L10n.t("刷新外链", "Refresh links"),
                message: L10n.t("还没有外链", "No external links yet"),
                type: .info)
        } else if summary.failed == summary.checked {
            NotificationManager.shared.show(
                title: L10n.t("刷新外链", "Refresh links"),
                message: L10n.t("刷新外链失败：链接无法访问", "Refresh failed: the links are unreachable"),
                type: .error)
        } else if summary.updates > 0 {
            NotificationManager.shared.show(
                title: L10n.t("刷新外链", "Refresh links"),
                message: L10n.t("已检查 \(summary.checked) 条外链 · \(summary.updates) 个有更新",
                                "Checked \(summary.checked) link(s) · \(summary.updates) with updates"),
                type: .success)
        } else {
            NotificationManager.shared.show(
                title: L10n.t("刷新外链", "Refresh links"),
                message: L10n.t("已检查 \(summary.checked) 条外链 · 全部已是最新",
                                "Checked \(summary.checked) link(s) · everything is up to date"),
                type: .info)
        }
    }

    private var scanButtonLabel: String {
        if isScanning {
            if let progress = github.scanProgress, progress.total > 0 {
                let current = min(progress.done + 1, progress.total)
                return L10n.t("正在检查 \(current)/\(progress.total)…", "Checking \(current)/\(progress.total)…")
            }
            return L10n.t("检查中…", "Checking…")
        }
        return L10n.t("检查来源", "Check Sources")
    }

    private func scanSources() async {
        github.clearDiscoveryCooldown()
        isScanning = true
        await github.refresh(installedApps: downloadManager.installedApps,
                             storeApps: viewModel.displayApps,
                             excludingCandidatesFor: fileSourceBundleIDs,
                             discovering: true)
        await BoundSourceFeed.sync(viewModel: viewModel, installedApps: downloadManager.installedApps, force: true)
        isScanning = false
        didScanSources = true

        let found = unboundWithCandidate.count
        let reasons = github.scanFailures.values
        if found > 0 {
            NotificationManager.shared.show(
                title: L10n.t("检查来源", "Check Sources"),
                message: L10n.t("发现 \(found) 个可绑定源", "Found \(found) bindable source(s)"),
                type: .success)
        } else if reasons.contains(.rateLimited) {
            NotificationManager.shared.show(
                title: L10n.t("检查来源", "Check Sources"),
                message: L10n.t("检查失败：搜索被限流（10 次/分钟），填 Token 或稍后再试",
                                "Check failed: search is rate limited (10/min). Add a token or retry later."),
                type: .error)
        } else if reasons.contains(.network) {
            NotificationManager.shared.show(
                title: L10n.t("检查来源", "Check Sources"),
                message: L10n.t("检查失败：网络无法访问 GitHub", "Check failed: GitHub is unreachable"),
                type: .error)
        } else if reasons.contains(.noIPA) {
            NotificationManager.shared.show(
                title: L10n.t("检查来源", "Check Sources"),
                message: L10n.t("检查失败：有 Release，但里面没有 .ipa",
                                "Check failed: releases exist but none contains an .ipa"),
                type: .error)
        } else if reasons.contains(.noRelease) {
            NotificationManager.shared.show(
                title: L10n.t("检查来源", "Check Sources"),
                message: L10n.t("检查失败：找到仓库，但没有 Release",
                                "Check failed: repositories found, but they have no releases"),
                type: .error)
        } else {
            NotificationManager.shared.show(
                title: L10n.t("检查来源", "Check Sources"),
                message: L10n.t("没有找到可绑定的源", "No bindable source found"),
                type: .info)
        }
    }

    /// Guest apps run inside LiveContainer's own process, so there is no separate "home" to
    /// switch to: the launch route (same one the app icons use) is the only reliable entry.
    /// The store flow reaches LiveContainer through `livecontainer://install?url=…`, which makes
    /// LC bring its own UI up. Without a payload we use the same hosts (install / source /
    /// certificate) and only fall back to terminating the process.
    private func restartIntoLiveContainer() {
        let hosts = ["install", "source", "certificate"]
        openHost(hosts)
    }

    private func openHost(_ hosts: [String]) {
        guard let host = hosts.first, let url = URL(string: "livecontainer://\(host)") else {
            exit(0)
            return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened {
                openHost(Array(hosts.dropFirst()))
            }
        }
    }

    /// Copies the .ipa into tmp so the shared file can be consumed without losing the download.
    private func stageForSharing(_ file: URL) -> URL {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("ShareStage", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent(file.lastPathComponent)
        try? fm.removeItem(at: dest)
        do {
            try fm.copyItem(at: file, to: dest)
            return dest
        } catch {
            Logger.shared.log("ShareStage: copy failed \(error)")
            return file
        }
    }

    private func openLiveContainer() {
        let candidates = ["livecontainer://livecontainer-launch", "livecontainer://"]
        openFirst(candidates.map { URL(string: $0) }.compactMap { $0 })
    }

    private func openFirst(_ urls: [URL]) {
        guard let url = urls.first else {
            NotificationManager.shared.show(
                title: L10n.t("无法切换到 LiveContainer", "Cannot switch to LiveContainer"),
                message: L10n.t("请从后台多任务里切过去。", "Switch to it from the app switcher."),
                type: .info)
            return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened { openFirst(Array(urls.dropFirst())) }
        }
    }
}

private struct PendingInstall {
    let file: URL
    let app: LocalApp
}

// MARK: - Row

struct InstalledAppRow: View {
    let app: LocalApp
    let filter: AppsFilter
    let updateURL: URL?
    let updatePublishedAt: Date?
    let updateVersion: String?
    let candidate: SourceCandidate?
    let onDownload: (URL) -> Void
    let onInstall: (URL) -> Void
    let onBind: (LocalApp) -> Void
    let onManualBind: (LocalApp) -> Void

    @EnvironmentObject var downloadManager: DownloadManager

    private var isInstalled: Bool { downloadManager.isAppInstalled(bundleID: app.bundleID) }

    var body: some View {
        HStack(spacing: 12) {
            icon
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.body).lineLimit(1)
                Text(app.bundleID.hasPrefix("pending:") ? String(app.bundleID.dropFirst(8)) : app.bundleID)
                    .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                if !isInstalled {
                    Text(L10n.t("未安装", "Not installed"))
                        .font(.caption2)
                        .foregroundColor(.orange)
                } else if let version = app.version {
                    Text(version).font(.caption2).foregroundColor(.secondary)
                }
                if filter == .bound, updateURL == nil,
                   let diagnostic = GitHubSourceCenter.shared.debugState[app.bundleID] {
                    Text(diagnostic)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var icon: some View {
        iconImage
            .frame(width: 46, height: 46)
            .cornerRadius(10)
            .grayscale(isInstalled ? 0 : 1)
            .opacity(isInstalled ? 1 : 0.5)
    }

    @ViewBuilder private var iconImage: some View {
        if let url = app.iconURL {
            if url.isFileURL {
                if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                    Image(uiImage: image).resizable()
                } else {
                    Image(systemName: "app.fill").resizable().foregroundColor(.gray)
                }
            } else {
                CachedImage(urlString: url.absoluteString) {
                    Image(systemName: "app.fill").resizable().foregroundColor(.gray)
                }
            }
        } else {
            Image(systemName: "app.fill").resizable().foregroundColor(.gray)
        }
    }

    @ViewBuilder private var trailing: some View {
        if filter == .unbound {
            unboundTrailing
        } else {
            boundTrailing
        }
    }

    /// Unbound: one candidate -> Bind, none -> Unknown (opens the manual binding form).
    /// Version first: the local ipa is stale when the offered build is newer. Dates are only a
    /// fallback for rolling tags, where both versions are identical but the release is newer.
    private func isLocalStale(_ local: URL, offeredVersion: String?, offeredDate: Date?) -> Bool {
        let localVersion = downloadManager.ipaVersion(local)
        // Only numeric pairs can be compared as versions; "nightly" vs "0.1.0" is not a version
        // comparison, and treating it as one kept the row on "Update" after a fresh download.
        if let offered = offeredVersion, let localVersion,
           VersionText.isNumeric(offered), VersionText.isNumeric(localVersion) {
            return VersionText.isNewer(offered, than: localVersion)
        }
        guard let offeredDate else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: local.path),
              let modified = attrs[.modificationDate] as? Date else { return false }
        return modified < offeredDate.addingTimeInterval(-60)
    }

    @ViewBuilder private var unboundTrailing: some View {
        if candidate != nil {
            Button((L10n.t("绑定", "Bind"))) { onBind(app) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        } else {
            Button((L10n.t("未知", "Unknown"))) { onManualBind(app) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    /// Bound: downloading / downloaded / update available / already up to date.
    @ViewBuilder private var boundTrailing: some View {
        if !isInstalled {
            missingTrailing
        } else {
            installedTrailing
        }
    }

    /// Bound but not installed: Download, then Install once the ipa is local.
    @ViewBuilder private var missingTrailing: some View {
        if let url = updateURL {
            if let status = downloadManager.downloadStates[url] {
                switch status {
                case .downloading(let progress, _, _):
                    ProgressView(value: progress).frame(width: 56)
                case .paused, .waitingForConnection:
                    Button((L10n.t("继续", "Continue"))) { downloadManager.resumeDownload(url: url) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                case .none:
                    EmptyView()
                }
            } else if let local = downloadManager.getLocalFile(for: url) {
                Button((L10n.t("安装", "Install"))) { onInstall(local) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Button((L10n.t("下载", "Download"))) { onDownload(url) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            Button((L10n.t("下载", "Download"))) { }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(true)
        }
    }

    @ViewBuilder private var installedTrailing: some View {
        if let url = updateURL {
            if let status = downloadManager.downloadStates[url] {
                switch status {
                case .downloading(let progress, _, _):
                    ProgressView(value: progress).frame(width: 56)
                case .paused, .waitingForConnection:
                    Button((L10n.t("继续", "Continue"))) { downloadManager.resumeDownload(url: url) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                case .none:
                    EmptyView()
                }
            } else if let local = downloadManager.getLocalFile(for: url) {
                if isLocalStale(local, offeredVersion: updateVersion, offeredDate: updatePublishedAt) {
                    // The local copy predates the offered release: downloading is the useful action.
                    Button((L10n.t("更新", "Update"))) { onDownload(url) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Button((L10n.t("安装", "Install"))) { onInstall(local) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            } else {
                Button((L10n.t("更新", "Update"))) { onDownload(url) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            Button((L10n.t("最新", "Latest"))) { }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(true)
        }
    }
}

/// The little "switch to LiveContainer" pill: a plus and the gradient app tile, mirroring the
/// LiveContainer quick action.
struct LiveContainerPill: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.72, blue: 0.98),
                                              Color(red: 0.72, green: 0.24, blue: 0.95)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 24, height: 24)
                .overlay(
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                )
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.82)))
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
    }
}

// MARK: - App switcher

/// Launches another app the same way the grid icons do, without leaving My Apps first.
struct AppSwitcherSheet: View {
    let apps: [LocalApp]
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var downloadManager: DownloadManager
    @State private var query = ""

    private var shown: [LocalApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return apps }
        return apps.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed) ||
            $0.bundleID.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if shown.isEmpty {
                    ContentUnavailableView {
                        Text(L10n.t("没有应用", "No Apps"))
                    } description: {
                        Text(L10n.t("还没有已安装的应用。", "No installed apps yet."))
                    }
                }
                ForEach(shown) { app in
                    Button {
                        launch(app)
                    } label: {
                        HStack(spacing: 12) {
                            if let url = app.iconURL,
                               let data = try? Data(contentsOf: url),
                               let image = UIImage(data: data) {
                                Image(uiImage: image).resizable()
                                    .frame(width: 34, height: 34).cornerRadius(8)
                            } else {
                                Image(systemName: "app.fill").resizable()
                                    .frame(width: 34, height: 34).foregroundColor(.gray)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name).foregroundColor(.primary)
                                Text(app.version ?? app.bundleID)
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.forward.app")
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(Text(L10n.t("切换到 App", "Switch App")))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: Text(L10n.t("搜索应用", "Search apps")))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
        }
    }

    private func launch(_ app: LocalApp) {
        let name = app.url.lastPathComponent
        if let url = URL(string: "livecontainer://livecontainer-launch?bundle-name=\(name)") {
            UIApplication.shared.open(url)
        }
        dismiss()
    }
}

// MARK: - App Store-style update sheet

struct AppUpdateSheetItem: Identifiable {
    enum Source { case github, store }
    let app: LocalApp
    let version: String
    let date: Date?
    let notes: String?
    let downloadURL: URL?
    let source: Source
    var id: String { app.bundleID }
}

/// Update list shown after pulling down the app list; right-side buttons follow the same
/// Download -> Install -> Latest logic as the Bound list rows.
struct AppUpdatesSheet: View {
    let items: [AppUpdateSheetItem]
    let onDownload: (URL) -> Void
    let onInstall: (URL, LocalApp) -> Void
    let onDownloadAll: () -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var downloadManager: DownloadManager
    @State private var expanded: Set<String> = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Button { onDownloadAll() } label: {
                        HStack {
                            Text(L10n.t("全部更新", "Update All"))
                                .font(.headline)
                                .foregroundColor(.blue)
                            Spacer()
                            Text("\(items.count)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.red))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemBackground)))
                    }
                    .buttonStyle(.plain)

                    Text(L10n.t("可供下载并安装的更新", "Updates available to download and install"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)

                    ForEach(items) { item in
                        updateCard(item)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle(L10n.t("App 更新", "App Updates"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func updateCard(_ item: AppUpdateSheetItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                iconView(item.app)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.app.name).font(.headline).lineLimit(2)
                    HStack(spacing: 6) {
                        Text(dateText(item.date)).font(.caption).foregroundColor(.secondary)
                        if !item.version.isEmpty {
                            Text("→ \(item.version)").font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
                Spacer(minLength: 8)
                trailing(item)
            }
            notesView(item)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(uiColor: .secondarySystemBackground)))
    }

    @ViewBuilder
    private func iconView(_ app: LocalApp) -> some View {
        if let icon = app.iconURL, let data = try? Data(contentsOf: icon), let img = UIImage(data: data) {
            Image(uiImage: img).resizable().frame(width: 52, height: 52).cornerRadius(12)
        } else {
            Image(systemName: "app.fill").resizable().frame(width: 52, height: 52).foregroundColor(.gray).cornerRadius(12)
        }
    }

    @ViewBuilder
    private func trailing(_ item: AppUpdateSheetItem) -> some View {
        if let url = item.downloadURL {
            if let status = downloadManager.downloadStates[url] {
                switch status {
                case .downloading(let progress, _, _):
                    ProgressView(value: progress).frame(width: 56)
                case .paused, .waitingForConnection:
                    Button(L10n.t("继续", "Continue")) { downloadManager.resumeDownload(url: url) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                case .none:
                    EmptyView()
                }
            } else if let local = downloadManager.getLocalFile(for: url) {
                if isLocalStale(local, item) {
                    Button(L10n.t("更新", "Update")) { onDownload(url) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Button(L10n.t("安装", "Install")) { onInstall(local, item.app) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            } else {
                Button(L10n.t("更新", "Update")) { onDownload(url) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            Button(L10n.t("更新", "Update")) { }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(true)
        }
    }

    private func isLocalStale(_ local: URL, _ item: AppUpdateSheetItem) -> Bool {
        let localVersion = downloadManager.ipaVersion(local)
        if VersionText.isNumeric(item.version), let localVersion, VersionText.isNumeric(localVersion) {
            return VersionText.isNewer(item.version, than: localVersion)
        }
        if let date = item.date,
           let attrs = try? FileManager.default.attributesOfItem(atPath: local.path),
           let modified = attrs[.modificationDate] as? Date {
            return modified < date.addingTimeInterval(-60)
        }
        return true
    }

    @ViewBuilder
    private func notesView(_ item: AppUpdateSheetItem) -> some View {
        let notes = cleanNotes(item.notes)
        if notes.isEmpty {
            Text(item.source == .store
                 ? L10n.t("来源：商店源（未提供更新说明）", "From a store source (no release notes)")
                 : L10n.t("没有更新说明", "No release notes"))
                .font(.caption)
                .foregroundColor(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(notes)
                    .font(.subheadline)
                    .lineLimit(expanded.contains(item.id) ? nil : 3)
                Button(expanded.contains(item.id) ? L10n.t("收起", "Less") : L10n.t("更多", "More")) {
                    if expanded.contains(item.id) {
                        expanded.remove(item.id)
                    } else {
                        expanded.insert(item.id)
                    }
                }
                .font(.caption)
            }
        }
    }

    private func cleanNotes(_ raw: String?) -> String {
        guard let raw else { return "" }
        var s = raw
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "##", with: "")
            .replacingOccurrences(of: "`", with: "")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > 1600 { s = String(s.prefix(1600)) + "…" }
        return s
    }

    private func dateText(_ date: Date?) -> String {
        guard let date else { return L10n.t("未知日期", "Unknown date") }
        if Calendar.current.isDateInToday(date) { return L10n.t("今天", "Today") }
        if Calendar.current.isDateInYesterday(date) { return L10n.t("昨天", "Yesterday") }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
