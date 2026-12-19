import Combine
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var viewModel = AppStoreViewModel()
    @StateObject private var downloadManager = DownloadManager()
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: Int = 4
    /// Re-tapping the current tab sends one tick; each tab decides its own next
    /// "back to normal" step (scroll top -> clear filter -> reset state).
    private var tabSelection: Binding<Int> {
        Binding(
            get: { selectedTab },
            set: { newValue in
                if newValue == selectedTab {
                    TabResetCenter.shared.requestReset(tab: newValue)
                } else {
                    selectedTab = newValue
                }
            }
        )
    }
    @State private var showSetupAlert = false
    @State private var showSetupPicker = false
    @State private var showFilePickerHelp = false
    @AppStorage("kHasAskedForLiveContainerSetup") private var hasAskedForSetup = false
    @State private var pickingRootFolder = false
    
    // Alert States
    @State private var verificationBackup: AppBackup? = nil
    @State private var showConflictAlert = false 
    
    // Automatic update checking
    @AppStorage("kAutoCheckUpdates") private var autoCheckUpdates = false
    /// Seconds between automatic update checks; 0 = manual only.
    @AppStorage("kUpdateCheckSeconds") private var updateCheckSeconds = 28800
    @AppStorage("kUpdateCheckSeconds2") private var updateCheckSeconds2 = 28800
    @AppStorage("kSkipRefreshWithoutToken") private var skipRefreshWithoutToken = true
    @AppStorage("kStoreAutoRefresh") private var storeAutoRefresh = false
    @AppStorage("kStoreRefreshSeconds") private var storeRefreshSeconds = 28800
    // Language: "system" | "zh-Hans" | "en"
    @AppStorage("kAppLanguage") private var appLanguage = "system"
    // Theme: "system" | "light" | "dark"
    @AppStorage("kAppTheme") private var appTheme = "system"
    @State private var lastAutoUpdateCheck: Date = .distantPast
    @ObservedObject private var selfUpdate = SelfUpdateCenter.shared
    
    var body: some View {
        let content = ZStack {
            mainTabView
                .environmentObject(downloadManager)
                .alert(selfUpdateAlertTitle, isPresented: Binding(
                    get: { SelfUpdateCenter.shared.result != nil },
                    set: { if !$0 { SelfUpdateCenter.shared.dismiss() } }
                )) {
                    if case .update(let info)? = SelfUpdateCenter.shared.result {
                        Button(L10n.t("创建下载任务", "Create download task")) {
                            if let raw = info.downloadURL, let url = URL(string: raw) {
                                downloadManager.startDownload(url: url)
                                Logger.shared.log("SelfUpdate: download task created for \(info.version)")
                                NotificationManager.shared.show(
                                    title: L10n.t("已创建下载任务", "Download task created"),
                                    message: L10n.t("Livebox \(info.version) 正在下载管理里下载。",
                                                    "Livebox \(info.version) is downloading under Downloads."),
                                    type: .success)
                            } else {
                                UIApplication.shared.open(info.pageURL)
                            }
                            SelfUpdateCenter.shared.dismiss()
                        }
                        Button(L10n.t("稍后", "Later"), role: .cancel) { SelfUpdateCenter.shared.dismiss() }
                    } else {
                        Button(L10n.t("知道了", "OK"), role: .cancel) { SelfUpdateCenter.shared.dismiss() }
                    }
                } message: {
                    Text(selfUpdateAlertMessage)
                }

            InAppNotificationView()
        }
        .environment(\.locale, effectiveLocale)
        .preferredColorScheme(preferredScheme)
        // L10n reads kAppLanguage directly, so rebuild the tree when it changes.
        .id(appLanguage)
        .task { await performInitialSetup() }
        .task { await SelfUpdateCenter.shared.check(manual: false) }
        .onChange(of: viewModel.displayApps.count) { _ in viewModel.checkForUpdates(installedApps: downloadManager.installedApps) }
        .onChange(of: downloadManager.installedApps) { newApps in viewModel.checkForUpdates(installedApps: newApps) }
        .onChange(of: showSetupPicker) { isPresented in checkForPickerFailure(isPresented: isPresented) }
        .onChange(of: scenePhase) { phase in handleScenePhase(phase) }
        // Multi-task installs do not always change the scene phase: LC's dialog sits on top while
        // Livebox stays active, so didBecomeActive is the second trigger.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if downloadManager.isWaitingForExternalInstall { downloadManager.resumeAfterExternalInstall() }
            // Multi-task installs do not always change scenePhase, so the hand-off leftovers are
            // cleaned here as well instead of only on resume.
            downloadManager.cleanupHandOffCopies(maxAge: 0)
        }
            
            // Watch pendingInstallation to trigger local alert state
            .onChange(of: downloadManager.pendingInstallation?.id) { newID in
                handlePendingInstallation(newID)
            }
        
        return content
            // MARK: - Alerts
            .alert("Complete Update", isPresented: updateAlertBinding, presenting: verificationBackup) { backup in
                Button("Open LiveContainer") {
                    let folderName = backup.originalInstallPath
                    if let url = URL(string: "livecontainer://livecontainer-launch?bundle-name=\(folderName)") { 
                        UIApplication.shared.open(url) 
                    }
                }
                Button("Cancel Update (Restore)") { downloadManager.restoreBackup(backup) }
                Button("Keep Backup") { downloadManager.keepPendingBackup(backup) }
                // Modified to separate delete logic to optionally delete containers
                Button("Delete Backup", role: .destructive) { downloadManager.discardBackup(backup, deleteContainers: true) }
            } message: { backup in
                Text("Please run '\(backup.appName)' in LiveContainer to finalize the update, and then return to Livebox.\n\nIf you have already run it and the update is not detected, you can try again or restore the previous version.")
            }
            .alert(Text(L10n.t("先完成初始设置", "Finish setup")), isPresented: $showSetupAlert) {
                Button((L10n.t("去设置", "Open Settings"))) {
                    hasAskedForSetup = true
                    selectedTab = 3
                }
                Button((L10n.t("稍后", "Later")), role: .cancel) {
                    hasAskedForSetup = true
                }
            } message: {
                Text(L10n.t("请在「设置 → 存储与目录」里选择 LiveContainer 目录和存储根目录。下载的 ipa 会放在 <根目录>/ipa_downloads，备份会放在 <根目录>/ipa_backups，两者互不干扰。",
                            "In Settings → Storage, pick the LiveContainer folder and a storage root. Downloads go to <root>/ipa_downloads and backups to <root>/ipa_backups, kept separate."))
            }

            .fileImporter(isPresented: $showSetupPicker, allowedContentTypes: [.folder]) { res in
                if case .success(let url) = res {
                    downloadManager.setCustomFolder(url, forApps: true)
                }
            }
            .alert("Have trouble selecting?", isPresented: $showFilePickerHelp) {
                Button("Open LiveContainer") {
                    if let url = URL(string: "livecontainer://install") { UIApplication.shared.open(url) }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Solution: Open LiveContainer, find Livebox in the \"My Apps\" list, press and hold the icon, tap Settings, and enable Fix File Picker. Then try selecting the directory again.")
            }
            // Use local state binding for Conflict Alert to prevent flickering
            .alert("App Conflict", isPresented: $showConflictAlert, presenting: downloadManager.pendingInstallation) { pending in
                Button("Update Existing") { 
                    downloadManager.finalizeInstallation(action: .updateExisting)
                    // We intentionally do NOT clear pendingInstallation here manually to allow background task to finish
                    // showConflictAlert becomes false automatically by SwiftUI on button press
                }
                Button("Install as Separate App") { 
                    downloadManager.finalizeInstallation(action: .installSeparate) 
                }
                Button("Cancel", role: .cancel) { 
                    downloadManager.finalizeInstallation(action: .cancel) 
                }
            } message: { pending in
                Text("An app with the Bundle ID '\(pending.bundleID)' is already installed (\(pending.appName)). Would you like to update it (preserving data) or install it separately?")
            }
    }
    
    /// nil keeps the system appearance.
    var preferredScheme: ColorScheme? {
        switch appTheme {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
    
    /// Used by Text/Button lookups; "system" keeps the device language.
    var effectiveLocale: Locale {
        switch appLanguage {
        case "zh-Hans": return Locale(identifier: "zh-Hans")
        case "en": return Locale(identifier: "en")
        default: return Locale.current
        }
    }
    
    var mainTabView: some View {
        TabView(selection: tabSelection) {
            GitHubRepoView(viewModel: viewModel)
                .tabItem { Label(L10n.t("仓库", "Repos"), systemImage: "tray.full") }
                .tag(4)
            StoreView(viewModel: viewModel)
                .tabItem { Label("Store", systemImage: "bag") }
                .tag(0)
            InstalledAppsView(selectedTab: $selectedTab, viewModel: viewModel)
                .tabItem { Label("Apps", systemImage: "square.grid.2x2") }
                .tag(1)
            DirectDownloadView(viewModel: viewModel)
                .tabItem { Label("Download", systemImage: "arrow.down.circle") }
                .tag(2)
            SettingsView(viewModel: viewModel)
                .tabItem { Label("Settings", systemImage: "gear") }
                .tag(3)
        }
    }
    
    var updateAlertBinding: Binding<Bool> {
        Binding(get: { verificationBackup != nil }, set: { if !$0 { verificationBackup = nil } })
    }
    // Removed conflictAlertBinding computed property in favor of local @State
    
    /// Reacts to a new/cleared pending installation instead of doing it inline in `body`,
    /// which made the whole modifier chain too expensive to type-check.
    func handlePendingInstallation(_ newID: UUID?) {
        guard newID != nil else {
            showConflictAlert = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if downloadManager.isBatchUpdating { return }
                if let backup = downloadManager.pendingBackups.last,
                   !downloadManager.checkUpdateStatus(for: backup) {
                    verificationBackup = backup
                }
            }
            return
        }
        if downloadManager.acceptPendingAutomatically() { return }
        showConflictAlert = true
    }
    
    private var selfUpdateAlertTitle: String {
        switch SelfUpdateCenter.shared.result {
        case .update(let info)?:
            return L10n.t("发现新版本 \(info.version)", "Livebox \(info.version) is available")
        case .latest(let current)?:
            return L10n.t("已是最新版本（\(current)）", "Up to date (\(current))")
        case .failed(_)?:
            return L10n.t("检查更新失败", "Update check failed")
        case nil:
            return ""
        }
    }

    private var selfUpdateAlertMessage: String {
        switch SelfUpdateCenter.shared.result {
        case .update(let info)?:
            let current = SelfUpdateChecker.currentVersion
            let date: String
            if let published = info.publishedAt {
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd"
                formatter.timeZone = TimeZone(identifier: "UTC")
                date = formatter.string(from: published)
            } else {
                date = "-"
            }
            var message = L10n.t("当前 \(current) → \(info.version)（发布于 \(date)）。点击「创建下载任务」把新版本 ipa 加入下载管理，下载完成后再到 LiveContainer 里安装。",
                                 "Livebox \(info.version) is available (\(current) → \(info.version), released \(date)). Tap “Create download task” to queue the new ipa under Downloads, then install it in LiveContainer.")
            if let notes = info.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                let cleaned = notes
                    .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "**", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let clipped = cleaned.count > 1200 ? String(cleaned.prefix(1200)) + "…" : cleaned
                message += L10n.t("\n\n本次更新：\n", "\n\nWhat's new:\n") + clipped
            }
            return message
        case .latest(let current)?:
            return L10n.t("当前 \(current)，没有发现新版本。", "You are on \(current); no newer release was found.")
        case .failed(let reason)?:
            return L10n.t("检查失败：\(reason)", "Check failed: \(reason)")
        case nil:
            return ""
        }
    }

    func performInitialSetup() async {
        if viewModel.displayApps.isEmpty && storeAutoRefresh && SourceRefresh.shouldRefresh(interval: TimeInterval(storeRefreshSeconds)) {
            SourceRefresh.markFetched()
            await viewModel.fetchAllRepos()
        }
        downloadManager.refreshFileList()
        downloadManager.refreshInstalledApps()
        try? await Task.sleep(nanoseconds: 500_000_000)
        viewModel.checkForUpdates(installedApps: downloadManager.installedApps)
        await autoCheckForUpdatesIfNeeded()
        try? await Task.sleep(nanoseconds: 500_000_000)
        if !hasAskedForSetup && (downloadManager.customLiveContainerFolder == nil
                                 || downloadManager.customRootFolder == nil) {
            showSetupAlert = true
        }
    }
    
    /// Refreshes the repositories and re-runs update detection, at most every 15 minutes.
    func autoCheckForUpdatesIfNeeded() async {
        guard !viewModel.isLoading else { return }

        let token = (UserDefaults.standard.string(forKey: "kGitHubToken") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let noToken = token.isEmpty

        // Store JSON refresh: its own switch and interval (商店 › 自动刷新).
        if storeAutoRefresh, !(noToken && skipRefreshWithoutToken),
           SourceRefresh.shouldRefresh(interval: TimeInterval(storeRefreshSeconds)) {
            SourceRefresh.markFetched()
            await viewModel.fetchAllRepos()
        }

        // GitHub release checks: their own switch and interval (应用更新 › 自动检查更新).
        guard autoCheckUpdates else { return }
        if noToken && skipRefreshWithoutToken {
            Logger.shared.log("AutoCheck: skipped, no GitHub token")
            return
        }
        guard updateCheckSeconds2 > 0 else { return }
        guard Date().timeIntervalSince(lastAutoUpdateCheck) > TimeInterval(updateCheckSeconds2) else { return }
        lastAutoUpdateCheck = Date()
        viewModel.checkForUpdates(installedApps: downloadManager.installedApps)
        await GitHubSourceCenter.shared.refresh(installedApps: downloadManager.installedApps,
                                                storeApps: viewModel.displayApps)
    }
    func checkForPickerFailure(isPresented: Bool) {
        if !isPresented {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if downloadManager.customLiveContainerFolder == nil && hasAskedForSetup {
                    showFilePickerHelp = true
                }
            }
        }
    }
    func handleScenePhase(_ phase: ScenePhase) {
        NotificationManager.shared.isAppInForeground = (phase == .active)
        
        if phase == .active {
            Task { await autoCheckForUpdatesIfNeeded() }
            downloadManager.reconcileDataMigrations()
            // The conflict dialog is attached to an in-memory pending installation; if the
            // download finishes while the app is suspended the alert can be dropped, leaving
            // the extracted copy (and its Temp_ folder) behind. Re-present it on foreground.
            if downloadManager.pendingInstallation != nil { showConflictAlert = true }
            // A batch update pauses while LiveContainer installs; continue once we are back.
            if downloadManager.isWaitingForExternalInstall {
                downloadManager.resumeAfterExternalInstall()
                // The installed build just changed: re-run detection so the row settles on
                // "Latest" instead of keeping a stale download button.
                lastAutoUpdateCheck = .distantPast
                Task { await autoCheckForUpdatesIfNeeded() }
            }
            
            // Check the backup currently being verified, or fall back to the latest one
            let backupToCheck = verificationBackup ?? downloadManager.pendingBackups.last
            
            if let backup = backupToCheck {
                if downloadManager.checkUpdateStatus(for: backup) {
                    verificationBackup = nil
                } else {
                    verificationBackup = backup
                }
            }
        }
    }
}

// MARK: - Store View
struct StoreView: View {
    /// The built-in folder is stored as "Recommended"; show it localized.
    static func repoName(_ name: String) -> String {
        name == "Recommended" ? L10n.t("推荐", "Recommended") : name
    }

    private var selectedSourceName: String {
        guard let id = viewModel.selectedRepoID else { return L10n.t("我的源文件", "My sources") }
        if let repo = viewModel.savedRepos.first(where: { $0.name == id }) {
            return StoreView.repoName(repo.name)
        }
        return id
    }

    /// Store sort menu labels (the enum raw values are English UI text).
    static func sortLabel(_ option: AppSortOption) -> String {
        switch option {
        case .name: return L10n.t("名称", "Name")
        case .nameReverse: return L10n.t("名称（倒序）", "Name (Z-A)")
        case .version: return L10n.t("版本", "Version")
        case .date: return L10n.t("更新日期", "Release date")
        }
    }

    @ObservedObject var viewModel: AppStoreViewModel
    @EnvironmentObject var downloadManager: DownloadManager
    @State private var storeDetailTarget: AppItem?
    @StateObject private var scrollHandle = ListScrollHandle()
    @ObservedObject private var tabReset = TabResetCenter.shared

    private func isFeed(_ repo: SavedRepo) -> Bool {
        repo.url?.lastPathComponent == "bound_feed.json"
            || repo.url?.lastPathComponent == "external_feed.json"
    }

    private var fileSourceRepos: [SavedRepo] {
        viewModel.getEnabledLeafRepos().filter { !isFeed($0) }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField(L10n.t("搜索应用、bundle...", "Search apps, bundles..."), text: $viewModel.searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !viewModel.searchText.isEmpty {
                Button {
                    viewModel.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(uiColor: .secondarySystemBackground)))
        .padding(.horizontal)
    }

    /// Source picker shows the user's own sources; the two local feeds are their own buttons.
    private var shownApps: [AppItem] {
        // Only apps that come from one of the user's enabled source files; legacy local feeds
        // (bound/external feeds) are never shown, and bindings have nothing to do with the Store.
        let sourceNames = Set(viewModel.getEnabledLeafRepos()
            .filter { repo in
                guard let url = repo.url else { return true }
                let last = url.lastPathComponent
                return last != "bound_feed.json" && last != "external_feed.json"
            }
            .map { $0.name })
        return viewModel.filteredApps.filter { app in
            guard let source = app.sourceRepoName else { return false }
            return sourceNames.contains(source)
        }
    }

    private func sourceChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(selected ? Color.accentColor.opacity(0.18)
                                     : Color(uiColor: .secondarySystemBackground))
                .foregroundColor(selected ? Color.accentColor : Color.primary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Text(L10n.t("IPA商店", "IPA Store"))
                    .font(.largeTitle.weight(.bold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 4)

                searchField

                if !viewModel.savedRepos.isEmpty {
                    HStack(spacing: 8) {
                        sourceChip(L10n.t("我的源文件", "My sources"), selected: viewModel.selectedRepoID == nil) {
                            viewModel.selectedRepoID = nil
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(fileSourceRepos) { repo in
                                    sourceChip(StoreView.repoName(repo.name),
                                               selected: viewModel.selectedRepoID == repo.name) {
                                        viewModel.selectedRepoID = (viewModel.selectedRepoID == repo.name)
                                            ? nil : repo.name
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                    )
                    .padding(.horizontal)
                }
                listBody
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Picker("Sort By", selection: $viewModel.appSortOrder) {
                            ForEach(AppSortOption.allCases) { option in
                                Text(StoreView.sortLabel(option)).tag(option)
                            }
                        }
                    } label: {
                        Text(L10n.t("排序", "Sort"))
                    }
                }
            }

            .navigationDestination(item: $storeDetailTarget) { app in
                AppDetailView(app: app, viewModel: viewModel)
            }
        }
    }

    /// One rounded card per row, no system grouped background: that removes the double
    /// block that used to overlap at the top of the list.
    private var listBody: some View {
        List {
                if viewModel.isLoading && viewModel.fetchTotal > 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Updating Repositories...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        ProgressView(value: Double(viewModel.fetchProgress), total: Double(viewModel.fetchTotal))
                            .progressViewStyle(.linear)
                        HStack {
                            Spacer()
                            Text("\(viewModel.fetchProgress)/\(viewModel.fetchTotal)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                
                ForEach(shownApps) { app in
                    Button {
                        storeDetailTarget = app
                    } label: {
                        AppListRow(app: app)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color(uiColor: .secondarySystemBackground))
                            )
                            .background(ListScrollProbe(handle: scrollHandle))
                            // Real gaps: the card is drawn on the row content. With listRowBackground
                            // the fill always covers the whole row, so insets never showed.
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .id(app.id)
                }
            }
            .listStyle(.plain)
            .contentMargins(.bottom, 96, for: .scrollContent)
            .refreshable {
                await viewModel.fetchAllRepos()
                SourceRefresh.markFetched()
            }
            .onChange(of: tabReset.tick[0]) { _ in handleStoreTabReset() }
    }

    private func handleStoreTabReset() {
        if scrollHandle.isScrolled() {
            scrollHandle.scrollToTop()
            return
        }
        if viewModel.selectedRepoID != nil {
            viewModel.selectedRepoID = nil
            return
        }
        if !viewModel.searchText.isEmpty {
            viewModel.searchText = ""
        }
    }
}

struct AppListRow: View {
    let app: AppItem
    @EnvironmentObject var downloadManager: DownloadManager
    @EnvironmentObject var viewModel: AppStoreViewModel
    @ObservedObject var provenance = GitHubProvenanceStore.shared
    var updateAvailable: Bool {
        guard let installedVer = downloadManager.getInstalledVersion(bundleID: app.bundleIdentifier) else { return false }
        return app.version.compare(installedVer, options: .numeric) == .orderedDescending
    }
    var body: some View {
        HStack(spacing: 16) {
            StoreAppIcon(urlString: app.iconURL, size: 60)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(app.name).font(.headline).lineLimit(1)
                    if provenance.confirmedSource(for: app.bundleIdentifier) != nil {
                        Text(L10n.t("已绑定", "Bound")).font(.system(size: 9, weight: .bold))
                            .padding(4)
                            .background(Color.green.opacity(0.2))
                            .foregroundColor(.green)
                            .clipShape(Capsule())
                    }
                    if updateAvailable {
                        Text("UPDATE").font(.system(size: 9, weight: .bold))
                            .padding(4)
                            .background(Color.blue.opacity(0.2))
                            .foregroundColor(.blue)
                            .clipShape(Capsule())
                    } else if downloadManager.isAppInstalled(bundleID: app.bundleIdentifier) {
                        Text("INSTALLED").font(.system(size: 9, weight: .bold))
                            .padding(4)
                            .background(Color.gray.opacity(0.2))
                            .clipShape(Capsule())
                    }
                }
                HStack(spacing: 6) {
                    if let r = app.sourceRepoName {
                        Text("via " + r).font(.caption2).foregroundColor(.blue)
                    }
                    Text("v" + app.version)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                if let d = app.localizedDescription { Text(d).font(.caption).foregroundColor(.secondary).lineLimit(2) }
            }
            Spacer()
        }.padding(.vertical, 4)
    }
}

struct InstalledAppItem: View {
    let app: LocalApp
    @Binding var selectedTab: Int
    @ObservedObject var viewModel: AppStoreViewModel
    @ObservedObject var github = GitHubSourceCenter.shared
    @EnvironmentObject var downloadManager: DownloadManager
    @State private var showSetupNeeded = false
    @State private var showManualSheet = false
    @State private var showFileUpdateImporter = false
    @State private var showActions = false
    @AppStorage("kFileLevelUpdate") private var fileLevelUpdateEnabled = false
    
    private var isInstalled: Bool { downloadManager.isAppInstalled(bundleID: app.bundleID) }

    var githubUpdate: GitHubUpdateInfo? {
        github.updates[app.bundleID]
    }
    
    var isPrereleaseUpdate: Bool {
        githubUpdate?.kind == .prerelease
    }
    
    var newVersion: String? {
        githubUpdate?.version ?? viewModel.availableUpdates[app.bundleID]
    }
    
    var sourcePending: Bool {
        github.candidate(for: app.bundleID) != nil
    }
    
    var confirmedSlug: String? {
        github.confirmedSlug(for: app.bundleID)
    }
    private var actionsSheet: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text(L10n.t("版本", "Version")).foregroundColor(.secondary)
                        Spacer()
                        Text(app.version ?? "-")
                    }
                    HStack {
                        Text("Bundle ID").foregroundColor(.secondary)
                        Spacer()
                        Text(app.bundleID).font(.footnote)
                    }
                    if let slug = confirmedSlug {
                        HStack {
                            Text(L10n.t("更新源", "Update source")).foregroundColor(.secondary)
                            Spacer()
                            Text(slug).font(.footnote)
                        }
                    }
                }
                Section(L10n.t("搜索", "Search")) {
                    Button {
                        closeActions {
                            TabResetCenter.shared.requestRepoSearch(appName: app.name)
                            selectedTab = 4
                        }
                    } label: {
                        Label(L10n.t("在仓库中按名称搜索", "Search Repos by name"), systemImage: "magnifyingglass")
                    }
                    Button {
                        closeActions {
                            TabResetCenter.shared.requestRepoSearch(appName: app.bundleID)
                            selectedTab = 4
                        }
                    } label: {
                        Label(L10n.t("在仓库中按 Bundle ID 搜索", "Search Repos by Bundle ID"), systemImage: "barcode.viewfinder")
                    }
                }
                Section(L10n.t("更新源", "Update source")) {
                    Button {
                        closeActions { showManualSheet = true }
                    } label: {
                        Label(confirmedSlug == nil ? L10n.t("手动绑定更新源", "Bind update source")
                                                   : L10n.t("更改更新源", "Change update source"),
                              systemImage: "link")
                    }
                    Button {
                        closeActions { Task { await github.recheckSource(for: app.bundleID) } }
                    } label: {
                        Label(L10n.t("重新确认更新源", "Re-confirm update source"),
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    if fileLevelUpdateEnabled, !LCEnvironment.canInstallInPlace {
                        Button {
                            closeActions { showFileUpdateImporter = true }
                        } label: {
                            Label(L10n.t("文件级安装/更新（选 ipa）", "File-level install/update (pick ipa)"),
                                  systemImage: "arrow.triangle.2.circlepath.circle")
                        }
                    }
                }
                Section(L10n.t("回退", "Rollback")) {
                    if let retained = downloadManager.retainedBackup(for: app.bundleID) {
                        Button {
                            closeActions { downloadManager.restoreRetainedBackup(retained) }
                        } label: {
                            Label(L10n.t("回退到 \(retained.version ?? "上一版")", "Rollback to \(retained.version ?? "previous")"),
                                  systemImage: "arrow.uturn.backward")
                        }
                    } else {
                        Text(L10n.t("无可回退的 ipa", "No .ipa backup")).foregroundColor(.secondary)
                    }
                    if let snapshot = downloadManager.snapshots(for: app).first {
                        Button {
                            closeActions {
                                do { try downloadManager.restoreSnapshot(snapshot) }
                                catch {
                                    NotificationManager.shared.show(
                                        title: L10n.t("回退失败", "Rollback failed"),
                                        message: error.localizedDescription,
                                        type: .error)
                                }
                            }
                        } label: {
                            Label(L10n.t("回退到完整快照", "Rollback to full snapshot"), systemImage: "clock.arrow.circlepath")
                        }
                    } else {
                        Text(L10n.t("无可回退的完整快照", "No full snapshot")).foregroundColor(.secondary)
                    }
                }
                Section {
                    Button {
                        closeActions { shareLCAppInfo() }
                    } label: {
                        Label(L10n.t("分享 LCAppInfo.plist", "Share LCAppInfo.plist"), systemImage: "square.and.arrow.up")
                    }
                }
                Section {
                    Button(role: .destructive) {
                        closeActions { downloadManager.deleteApp(app) }
                    } label: {
                        Label(L10n.t("删除应用", "Delete app"), systemImage: "trash")
                    }
                }
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("完成", "Done")) { showActions = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func openApp() {
        if downloadManager.hasLCAppInfo(bundleID: app.bundleID) {
            let urlString = "livecontainer://livecontainer-launch?bundle-name=\(app.url.lastPathComponent)"
            if let url = URL(string: urlString) { UIApplication.shared.open(url) }
        } else {
            showSetupNeeded = true
        }
    }

    private func closeActions(_ action: @escaping () -> Void) {
        showActions = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { action() }
    }

    private func shareLCAppInfo() {
        let plistURL = app.url.appendingPathComponent("LCAppInfo.plist")
        guard FileManager.default.fileExists(atPath: plistURL.path) else {
            NotificationManager.shared.show(
                title: L10n.t("没有 LCAppInfo.plist", "No LCAppInfo.plist"),
                message: L10n.t("这个 .app 里没有 LCAppInfo.plist。", "This .app has no LCAppInfo.plist."),
                type: .error)
            return
        }
        let activityVC = UIActivityViewController(activityItems: [plistURL], applicationActivities: nil)
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
            var presenter = root
            while let presented = presenter.presentedViewController { presenter = presented }
            presenter.present(activityVC, animated: true)
        }
    }

    @ViewBuilder private var gridIcon: some View {
        if let icon = app.iconURL {
            if icon.isFileURL {
                if let data = try? Data(contentsOf: icon), let img = UIImage(data: data) {
                    Image(uiImage: img).resizable().frame(width: 70, height: 70).cornerRadius(14)
                } else {
                    Image(systemName: "app.fill").resizable().frame(width: 70, height: 70).foregroundColor(.gray).cornerRadius(14)
                }
            } else {
                CachedImage(urlString: icon.absoluteString) {
                    Image(systemName: "app.fill").resizable().frame(width: 70, height: 70).foregroundColor(.gray)
                }
                .frame(width: 70, height: 70).cornerRadius(14)
            }
        } else {
            Image(systemName: "app.fill").resizable().frame(width: 70, height: 70).foregroundColor(.gray).cornerRadius(14)
        }
    }

    var body: some View {
        VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    gridIcon
                        .grayscale(isInstalled ? 0 : 1)
                        .opacity(isInstalled ? 1 : 0.5)
                }
                Text(app.name).font(.caption).lineLimit(2).frame(height: 35, alignment: .top)

                // No buttons in the grid: updates are downloaded / installed from the Bound list.
                if !isInstalled {
                    Text(L10n.t("未安装", "Not installed"))
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                        .lineLimit(1)
                        .frame(height: 14)
                } else if let version = app.version {
                    Text(version)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .frame(height: 14)
                } else {
                    Color.clear.frame(height: 14)
                }
            }
        .contentShape(Rectangle())
        .onTapGesture { if isInstalled { openApp() } }
        .onLongPressGesture(minimumDuration: 0.45) { if isInstalled { showActions = true } }
        .sheet(isPresented: $showActions) { actionsSheet }
        .alert("Setup Required", isPresented: $showSetupNeeded) {
            Button("Open LiveContainer") {
                let urlString = "livecontainer://livecontainer-launch?bundle-name=\(app.url.lastPathComponent)"
                if let url = URL(string: urlString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This app has not been configured yet. Please open LiveContainer, then find and run this app once to generate the configuration.")
        }
        .sheet(isPresented: $showManualSheet) {
            ManualSourceSheet(app: app, viewModel: viewModel)
        }
        .fileImporter(isPresented: $showFileUpdateImporter, allowedContentTypes: [.data, .archive]) { result in
            guard case .success(let url) = result else { return }
            Task {
                do {
                    try FileLevelUpdater.shared.update(app: app, ipaURL: url)
                    downloadManager.refreshInstalledApps()
                    NotificationManager.shared.show(
                        title: L10n.t("已替换", "Replaced"),
                        message: L10n.t("\(app.name) 已替换为新 ipa 的 .app，数据容器保持不变。",
                                        "\(app.name) was replaced with the new .app; the data container was kept."),
                        type: .success)
                } catch {
                    NotificationManager.shared.show(
                        title: L10n.t("文件级更新失败", "File-level update failed"),
                        message: error.localizedDescription,
                        type: .error)
                }
            }
        }
    }
}

struct DirectDownloadView: View {
    @ObservedObject var viewModel: AppStoreViewModel
    @EnvironmentObject var downloadManager: DownloadManager
    @State private var urlString = ""
    @State private var renamingFile: URL?
    @State private var newFileName = ""
    @State private var showFileImporter = false
    @State private var pendingImport: PendingImport? = nil
    @State private var importNotice: String? = nil
    @State private var installURL: URL?
    @State private var installBlocked = false
    @State private var installProblem: String? = nil
    @State private var fileScope: FileScope = .downloads
    @ObservedObject private var bookmarkStore = URLBookmarkStore.shared
    @State private var showAddBookmark = false
    @State private var browsingBookmark: URLBookmark?
    @State private var pendingBookmark: URLBookmark?
    @StateObject private var scrollHandle = ListScrollHandle()
    @ObservedObject private var tabReset = TabResetCenter.shared

    private func stagedShareCopy(_ file: URL) -> URL {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("ShareStage", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent(file.lastPathComponent)
        try? fm.removeItem(at: dest)
        do {
            try fm.copyItem(at: file, to: dest)
            return dest
        } catch {
            return file
        }
    }

    private struct PendingImport: Identifiable {
        let id = UUID()
        let source: URL
        let name: String
    }

    private enum ImportMode { case keepBoth, replace }

    private func performImport(from source: URL, name: String, mode: ImportMode) {
        let folder = downloadManager.currentDownloadFolder
        let fm = FileManager.default
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }

        do {
            let dest: URL
            switch mode {
            case .replace:
                dest = folder.appendingPathComponent(name)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            case .keepBoth:
                dest = uniqueName(in: folder, name: name)
            }
            try fm.copyItem(at: source, to: dest)
            downloadManager.refreshFileList()
            importNotice = L10n.t("已导入，长按可安装", "Imported - long-press to install")
        } catch {
            Logger.shared.error("Import failed for \(name): \(error.localizedDescription)")
            importNotice = L10n.t("导入失败：\(error.localizedDescription)",
                                  "Import failed: \(error.localizedDescription)")
        }
    }

    /// `App.ipa` -> `App (1).ipa` -> `App (2).ipa` ...
    private func uniqueName(in folder: URL, name: String) -> URL {
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        var candidate = folder.appendingPathComponent(name)
        var index = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            candidate = folder.appendingPathComponent(next)
            index += 1
        }
        return candidate
    }

    /// "Loc: ipa_downloads · 12 files · 1.2 GB" for the active tab.
    private var footerSummary: String {
        let folder: String
        let bytes: Int64
        switch fileScope {
        case .downloads:
            folder = "ipa_downloads"
            bytes = downloadManager.downloadsSizeBytes
        case .latest:
            folder = "ipa_backups/latest"
            bytes = downloadManager.backupsSizeBytes
        case .current:
            folder = "ipa_backups/current"
            bytes = downloadManager.backupsSizeBytes
        case .snapshots:
            folder = "ipa_fullsnapshots"
            bytes = downloadManager.snapshotsSizeBytes
        }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let label = fileScope == .snapshots
            ? L10n.t("\(activeFiles.count) 个快照", "\(activeFiles.count) snapshots")
            : L10n.t("\(activeFiles.count) 项", "\(activeFiles.count) items")
        return L10n.t("位置：\(folder) · \(label) · \(size)",
                      "Loc: \(folder) · \(label) · \(size)")
    }

    /// One labelled group of ipa backups (latest/ or current/).
    @ViewBuilder
    private func backupGroup(title: String, files: [URL]) -> some View {
        Text(title)
            .font(.caption)
            .foregroundColor(.secondary)
        if files.isEmpty {
            Text(L10n.t("暂无文件", "No files"))
                .font(.caption2)
                .foregroundColor(.secondary)
        } else {
            ForEach(files, id: \.self) { file in
                FileRow(localURL: file, onInstall: { url in
                    Task {
                        let result = await downloadManager.installIPA(url)
                        switch result {
                        case .handedOff, .fileLevel:
                            break
                        case .needsMultitask:
                            installBlocked = true
                        case .containerMissing:
                            installProblem = L10n.t("旧 .app 里没有 LCAppInfo.plist，已取消。",
                                                    "The old .app has no LCAppInfo.plist. Cancelled.")
                        case .failed(let message):
                            installProblem = message
                        }
                    }
                })
            }
        }
    }

    private func bookmarkRow(_ bookmark: URLBookmark) -> some View {
        HStack(spacing: 12) {
            FaviconView(urlString: bookmark.urlString)
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(bookmark.title)
                    .lineLimit(1)
                Text(bookmark.urlString)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 52)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func handleDownloadTabReset() {
        if scrollHandle.isScrolled() {
            scrollHandle.scrollToTop()
            return
        }
        if fileScope != .downloads {
            fileScope = .downloads
            return
        }
        if !urlString.isEmpty {
            urlString = ""
        }
    }

    private var visibleBookmarks: [URLBookmark] {
        bookmarkStore.bookmarks.filter { $0.hidden != true }
    }

    private var activeFiles: [URL] {
        switch fileScope {
        case .downloads: return downloadManager.downloadFiles
        case .latest: return downloadManager.listLatestBackups()
        case .current: return downloadManager.listCurrentBackups()
        case .snapshots: return downloadManager.snapshotFolders()
        }
    }

    @ViewBuilder
    private var downloadHistorySection: some View {
        Section {
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(downloadManager.downloadHistory) { record in
                        DownloadHistoryRow(record: record)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 186)
        } header: {
            HStack {
                Text(L10n.t("下载记录", "Recent downloads"))
                Spacer()
                Button(L10n.t("清空", "Clear")) {
                    downloadManager.clearDownloadHistory()
                }
                .font(.caption)
                .foregroundColor(.red)
            }
        }
        .listRowBackground(Color(uiColor: .secondarySystemBackground))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(L10n.t("下载管理", "Download Manager"))
                    .font(.largeTitle.weight(.bold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
            List {
                Section {
                    TextField("https://example.com/app.ipa", text: $urlString)
                        .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                        .background(ListScrollProbe(handle: scrollHandle))
                        .id("downloadTop")
                    Button("Download") {
                        let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
                        let final = (!s.lowercased().hasPrefix("http") ? "https://" + s : s)
                        if let url = URL(string: final) { downloadManager.startDownload(url: url); urlString = "" }
                    }.disabled(urlString.isEmpty)
                } header: { Text("Download from URL") }
                .listRowBackground(Color(uiColor: .secondarySystemBackground))
                if !downloadManager.downloadStates.isEmpty {
                    Section {
                        ForEach(downloadManager.downloadStates.keys.sorted(by: { $0.absoluteString < $1.absoluteString }), id: \.self) { url in
                            DownloadRow(url: url, status: downloadManager.getStatus(for: url), viewModel: viewModel)
                        }
                    } header: { Text("Active Downloads") }
                .listRowBackground(Color(uiColor: .secondarySystemBackground))
                }
                Section {
                    if visibleBookmarks.isEmpty {
                        Text(L10n.t("还没有外链收藏，点右上角 + 添加。", "No saved links yet. Tap + to add one."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ScrollView {
                            VStack(spacing: 0) {
                                ForEach(visibleBookmarks) { bookmark in
                                    bookmarkRow(bookmark)
                                        .onTapGesture {
                                            browsingBookmark = bookmark
                                        }
                                        .onLongPressGesture(minimumDuration: 0.45) {
                                            pendingBookmark = bookmark
                                        }
                                }
                            }
                        }
                        .confirmationDialog(pendingBookmark?.title ?? L10n.t("外链收藏", "Saved link"),
                                            isPresented: Binding(
                                                get: { pendingBookmark != nil },
                                                set: { if !$0 { pendingBookmark = nil } }),
                                            titleVisibility: .visible) {
                            Button(L10n.t("删除", "Delete"), role: .destructive) {
                                if let bookmark = pendingBookmark {
                                    bookmarkStore.remove(bookmark)
                                }
                                pendingBookmark = nil
                            }
                            Button(L10n.t("取消", "Cancel"), role: .cancel) {
                                pendingBookmark = nil
                            }
                        }
                        .frame(height: 180)
                        .scrollDisabled(visibleBookmarks.count <= 3)
                        .listRowSeparator(.hidden)
                    }
                } header: {
                    HStack {
                        Label(L10n.t("外链收藏", "Saved links"), systemImage: "bookmark")
                        Spacer()
                        Button {
                            showAddBookmark = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listRowBackground(Color(uiColor: .secondarySystemBackground))

                if !downloadManager.downloadHistory.isEmpty {
                    downloadHistorySection
                }

                Section {
                    Picker("", selection: $fileScope) {
                        Text(L10n.t("下载", "Downloads")).tag(FileScope.downloads)
                        Text(L10n.t("保留", "Latest")).tag(FileScope.latest)
                        Text(L10n.t("备份", "Backups")).tag(FileScope.current)
                        Text(L10n.t("快照", "Snapshots")).tag(FileScope.snapshots)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .listRowSeparator(.hidden)

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 0) {
                            ForEach(activeFiles, id: \.self) { file in
                        FileRow(localURL: file, onRename: {
                            renamingFile = file
                            newFileName = file.lastPathComponent
                        }, onInstall: { url in
                            Task {
                                let result = await downloadManager.installIPA(url)
                                switch result {
                                case .handedOff:
                                    downloadManager.watchNewInstalls()
                                case .fileLevel:
                                    break
                                case .needsMultitask:
                                    installBlocked = true
                                case .containerMissing:
                                    installProblem = L10n.t("旧 .app 里没有 LCAppInfo.plist，已取消。",
                                                            "The old .app has no LCAppInfo.plist. Cancelled.")
                                case .failed(let message):
                                    installProblem = message
                                }
                            }
                        })
                        .padding(.horizontal, 10)
                        .frame(height: 48)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(uiColor: .tertiarySystemBackground))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                        .padding(.vertical, 4)
                    }
                            .onDelete { idx in idx.forEach { downloadManager.deleteFile(activeFiles[$0]) } }
                        }
                    }
                    .id(fileScope)
                    .frame(height: 168)
                    .scrollDisabled(activeFiles.count <= 3)
                    .listRowSeparator(.hidden)

                    if !activeFiles.isEmpty {
                        Button(role: .destructive) {
                            switch fileScope {
                            case .downloads: downloadManager.clearDownloads()
                            case .latest: downloadManager.clearLatestBackups()
                            case .current: downloadManager.clearCurrentBackups()
                            case .snapshots: downloadManager.clearSnapshots()
                            }
                        } label: {
                            Text(L10n.t("清空当前目录", "Clear this folder"))
                        }
                    }
                } footer: {
                    Text(footerSummary)
                }
                .listRowBackground(Color(uiColor: .secondarySystemBackground))
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemBackground))
            .onChange(of: tabReset.tick[2]) { _ in handleDownloadTabReset() }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button((L10n.t("导入本地ipa", "Import local IPA"))) {
                        showFileImporter = true
                    }
                }
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.data, .archive]) { result in
                guard case .success(let url) = result else { return }
                let name = url.lastPathComponent
                let dest = downloadManager.currentDownloadFolder.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: dest.path) {
                    pendingImport = PendingImport(source: url, name: name)
                } else {
                    performImport(from: url, name: name, mode: .keepBoth)
                }
            }
            .alert(L10n.t("文件已存在", "File already exists"), isPresented: Binding(
                get: { pendingImport != nil },
                set: { if !$0 { pendingImport = nil } }
            ), presenting: pendingImport) { item in
                Button((L10n.t("保留两个", "Keep both"))) {
                    performImport(from: item.source, name: item.name, mode: .keepBoth)
                    pendingImport = nil
                }
                Button((L10n.t("替换", "Replace")), role: .destructive) {
                    performImport(from: item.source, name: item.name, mode: .replace)
                    pendingImport = nil
                }
                Button((L10n.t("取消", "Cancel")), role: .cancel) { pendingImport = nil }
            } message: { item in
                Text(L10n.t("「\(item.name)」已经存在，保留两个会另存一份。",
                            "\(item.name) already exists. Keeping both saves a copy under a new name."))
            }
            .alert(importNotice ?? "", isPresented: Binding(
                get: { importNotice != nil },
                set: { if !$0 { importNotice = nil } }
            )) {
                Button((L10n.t("知道了", "OK")), role: .cancel) { importNotice = nil }
            }
            .refreshable {
                downloadManager.cleanupBrokenFiles()
                downloadManager.refreshFileList()
            }
            .onAppear {
                downloadManager.cleanupBrokenFiles()
                downloadManager.refreshFileList()
            }
            .alert(Text(L10n.t("需要以多任务模式启动", "Multitask required")), isPresented: $installBlocked) {
                Button((L10n.t("复制步骤", "Copy steps"))) {
                    UIPasteboard.general.string = LCEnvironment.guideText
                }
                Button((L10n.t("知道了", "OK")), role: .cancel) { }
            } message: {
                Text(LCEnvironment.guideText)
            }
            .alert(Text(L10n.t("这个 ipa 装不了", "Cannot install this .ipa")), isPresented: Binding(
                get: { installProblem != nil },
                set: { if !$0 { installProblem = nil } }
            )) {
                Button((L10n.t("知道了", "OK")), role: .cancel) { installProblem = nil }
            } message: {
                Text(installProblem ?? "")
            }
            .alert("Rename File", isPresented: Binding(get: { renamingFile != nil }, set: { if !$0 { renamingFile = nil } })) {
                TextField("Filename.ipa", text: $newFileName)
                Button("Cancel", role: .cancel) { renamingFile = nil }
                Button("Save") {
                    if let file = renamingFile {
                        downloadManager.renameFile(file, newName: newFileName)
                    }
                    renamingFile = nil
                }
            }
            .sheet(isPresented: $showAddBookmark) {
                AddBookmarkSheet { title, url in
                    bookmarkStore.add(title: title, urlString: url)
                }
            }
            .sheet(item: $browsingBookmark) { bookmark in
                BrowserSheet(bookmark: bookmark)
            }
        }
    }
}

struct DownloadRow: View {
    let url: URL
    let status: DownloadStatus
    var viewModel: AppStoreViewModel? = nil
    @EnvironmentObject var downloadManager: DownloadManager
    func getFallbackTotalSize() -> Int64? {
        guard let vm = viewModel else { return nil }
        for (_, apps) in vm.allAppsByVariant {
            if let match = apps.first(where: { $0.downloadURL == url.absoluteString }) {
                return match.size
            }
        }
        return nil
    }
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.doc.fill").font(.title2).foregroundColor(.blue)
            VStack(alignment: .leading, spacing: 4) {
                Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                switch status {
                case .downloading(let p, let written, let total):
                    HStack(spacing: 4) {
                        Text("\(Int(p * 100))%")
                        Text("•")
                        if total > 0 {
                            Text("\(format(written)) / \(format(total))")
                        } else {
                            if let fallback = getFallbackTotalSize() {
                                Text("\(format(written)) / \(format(fallback))")
                            } else {
                                Text(format(written))
                            }
                        }
                    }
                    .font(.caption).foregroundColor(.secondary)
                case .paused:
                    Text("Paused").font(.caption).foregroundColor(.orange)
                case .waitingForConnection:
                    Text("Waiting...").font(.caption).foregroundColor(.red)
                case .none:
                    EmptyView()
                }
            }
            Spacer()
            Button {
                if case .paused = status { downloadManager.resumeDownload(url: url) }
                else if case .waitingForConnection = status { downloadManager.pauseDownload(url: url) }
                else { downloadManager.pauseDownload(url: url) }
            } label: {
                ZStack {
                    Circle().stroke(lineWidth: 3).opacity(0.3).foregroundColor(.blue)
                    if case .downloading(let p, _, _) = status {
                        Circle().trim(from: 0.0, to: CGFloat(max(0.01, p))).stroke(style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(270)).foregroundColor(.blue)
                    }
                    Image(systemName: (status == .paused || status == .waitingForConnection) ? "play.fill" : "pause.fill").font(.system(size: 10))
                }.frame(width: 28, height: 28)
            }.buttonStyle(.plain)
            Button { downloadManager.cancelDownload(url: url) } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.gray).font(.title3) }.buttonStyle(.plain)
        }.padding(.vertical, 4)
    }
    func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

struct DownloadHistoryRow: View {
    let record: DownloadRecord
    @EnvironmentObject var downloadManager: DownloadManager

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundColor(iconColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.fileName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    Text(DownloadHistoryRow.stamp.string(from: record.date))
                    if fileWasDeleted {
                        Text(L10n.t("文件已删除", "File deleted"))
                            .foregroundColor(.orange)
                    }
                    if record.bytes > 0 {
                        Text("•")
                        Text(ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file))
                    }
                    if record.state == .failed, let message = record.message {
                        Text("•")
                        Text(message).lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundColor(record.state == .failed ? .red : .secondary)
            }
            Spacer()
            if record.state == .failed, let url = URL(string: record.url) {
                Button(L10n.t("重试", "Retry")) {
                    downloadManager.startDownload(url: url)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    /// The record survives the file; showing "downloaded" for something that is gone is misleading.
    private var fileWasDeleted: Bool {
        guard record.state == .finished else { return false }
        let path = downloadManager.currentDownloadFolder.appendingPathComponent(record.fileName).path
        return !FileManager.default.fileExists(atPath: path)
    }

    static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private var iconName: String {
        switch record.state {
        case .finished: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        }
    }

    private var iconColor: Color {
        switch record.state {
        case .finished: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }
}

struct FileRow: View {
    let localURL: URL
    @EnvironmentObject var manager: DownloadManager
    @State private var showShare = false
    @State private var showActions = false
    @State private var tempURL: URL?
    var onRename: (() -> Void)? = nil
    var onInstall: ((URL) -> Void)? = nil
    var isExtracting: Bool { manager.extractingFiles.contains(localURL) }
    var body: some View {
        HStack {
            Image(systemName: isArchive ? "archivebox.fill" : "doc.fill").foregroundStyle(.blue)
            VStack(alignment: .leading) {
                Text(localURL.lastPathComponent).lineLimit(1)
                if isExtracting {
                    Text("Extracting...").font(.caption2).foregroundColor(.secondary)
                }
            }
            Spacer()
            if isExtracting {
                ProgressView().scaleEffect(0.8).padding(.trailing, 8)
            } else if !isDirectory {
                Button {
                    shareFile()
                } label: { Image(systemName: "square.and.arrow.up").foregroundStyle(.blue) }.buttonStyle(.plain)
            }
        }
        .onLongPressGesture(minimumDuration: 0.45) { showActions = true }
        .confirmationDialog(localURL.lastPathComponent, isPresented: $showActions, titleVisibility: .visible) {
            if let onRename = onRename {
                Button(L10n.t("重命名", "Rename")) { onRename() }
            }
            Button(L10n.t("删除", "Delete"), role: .destructive) { manager.deleteFile(localURL) }
            if isArchive, let onInstall {
                Button(L10n.t("安装", "Install")) { onInstall(localURL) }
            }
            if !isDirectory {
                Button(L10n.t("分享", "Share")) { shareFile() }
            }
            Button(L10n.t("取消", "Cancel"), role: .cancel) { }
        }
        .disabled(isExtracting)
        .sheet(isPresented: $showShare) { if let u = tempURL { ShareSheet(activityItems: [u]) } }
    }
    var isArchive: Bool {
        let ext = localURL.pathExtension.lowercased()
        return ext == "ipa" || ext == "zip"
    }
    var isDirectory: Bool {
        (try? localURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
    }

    private func shareFile() {
        guard let staged = prepareShare(localURL) else {
            NotificationManager.shared.show(
                title: L10n.t("无法分享", "Cannot share"),
                message: L10n.t("这个文件没能复制到临时目录，可能是文件已被删除或没有访问权限。",
                                "The file could not be copied to a temporary folder. It may be deleted or unreadable."),
                type: .error)
            return
        }
        tempURL = staged
        showShare = true
    }

    func prepareShare(_ url: URL) -> URL? {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("ShareStage", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let tmp = folder.appendingPathComponent(url.lastPathComponent)
        try? fm.removeItem(at: tmp)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try fm.copyItem(at: url, to: tmp)
        } catch {
            Logger.shared.error("Share copy failed: \(error.localizedDescription)")
            return nil
        }
        return fm.fileExists(atPath: tmp.path) ? tmp : nil
    }
}

struct SettingsView: View {
    @AppStorage("kFileLevelUpdate") private var fileLevelUpdateEnabled = false
    @ObservedObject private var cacheManager = CacheManager.shared
    @ObservedObject private var tabReset = TabResetCenter.shared
    @StateObject private var scrollHandle = ListScrollHandle()
    @AppStorage("kUpdateCheckSeconds") private var updateCheckSeconds = 28800
    @AppStorage("kUpdateCheckSeconds2") private var updateCheckSeconds2 = 28800
    @AppStorage("kSkipRefreshWithoutToken") private var skipRefreshWithoutToken = true
    @AppStorage("kStoreAutoRefresh") private var storeAutoRefresh = false
    @AppStorage("kStoreRefreshSeconds") private var storeRefreshSeconds = 28800
    @AppStorage("kLoggingEnabled") private var loggingEnabled = true
    @AppStorage("kBackupAppBeforeUpdate") private var backupAppBeforeUpdate = false
    @AppStorage("kBackupFullSnapshot") private var backupFullSnapshot = false
    @ObservedObject var viewModel: AppStoreViewModel
    @EnvironmentObject var dm: DownloadManager
    @AppStorage("kAutoCheckUpdates") private var autoCheckUpdates = false
    @AppStorage("kIncludePrereleaseUpdates") private var includePrereleases = true
    @AppStorage("kGitHubToken") private var gitHubToken = ""
    @AppStorage("kAppLanguage") private var appLanguage = "system"
    @AppStorage("kAppTheme") private var appTheme = "system"
    @AppStorage("kTrendingAlgorithm") private var trendingAlgorithmRaw = TrendingAlgorithm.githubTrending.rawValue
    @ObservedObject private var repoLibrary = RepoLibraryStore.shared
    @ObservedObject var github = GitHubSourceCenter.shared
    @ObservedObject var provenance = GitHubProvenanceStore.shared
    @ObservedObject private var selfUpdate = SelfUpdateCenter.shared
    @State private var showFolderImporter = false
    @State private var folderPickError: String? = nil
    @State private var isPickingLiveContainer = false
    
    @State private var confirmReset = false
    @State private var showCopyAlert = false
    @State private var didSelectLiveContainer = false
    @State private var showSettingsHelp = false
    @State private var pickingRootFolder = false
    @State private var restoreImportKind: RestoreKind? = nil
    @State private var shareFileURL: URL? = nil
    @State private var showShareFile = false
    @State private var showBindingsExported = false
    @State private var tokenStatus: TokenStatus = .unset
    @State private var tokenValidation: Task<Void, Never>? = nil
    @State private var confirmFullReset = false

    enum TokenStatus: Equatable {
        case unset
        case checking
        case valid(login: String?, limit: Int?)
        case invalid
    }
    /// Kept out of the view body: an inline ternary there pushes the type-checker over its limit.
    /// One line summary for the backup section (interpolating a formatter call inside a
    /// LocalizedStringKey is what made the type-checker give up here).
    static func keptSummary(_ count: Int, _ bytes: Int64) -> String {
        "\(count) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
    }

    static func repoSortLabel(_ option: RepoSortOption) -> String {
        switch option {
        case .standard: return L10n.t("默认", "Default")
        case .name: return L10n.t("名称", "Name")
        case .nameReverse: return L10n.t("名称（倒序）", "Name (Z-A)")
        case .version: return L10n.t("版本", "Version")
        case .date: return L10n.t("更新日期", "Release date")
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(L10n.t("设置", "Settings"))
                    .font(.largeTitle.weight(.bold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
            ScrollViewReader { proxy in
            List {
                appearanceSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                directoriesSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                runtimeSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                repoSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                interestProfileSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                storeSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                updatesSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                githubSourcesSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                repositoriesSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                dataRestoreSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                logsSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                cacheSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
                aboutSection
                    .listRowBackground(Color(uiColor: .secondarySystemBackground))
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemBackground))
            .onChange(of: tabReset.tick[3]) { _ in handleSettingsTabReset() }
            .onChange(of: tabReset.settingsSubpageDepth) { oldDepth, newDepth in
                if oldDepth > 0, newDepth == 0, let section = tabReset.settingsReturnSection {
                    withAnimation { proxy.scrollTo(section, anchor: .top) }
                }
            }
            }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .onAppear {
                restoreTokenStatus()
                cacheManager.refresh()
            }
            .onChange(of: gitHubToken) { _ in scheduleTokenValidation() }
            .onDisappear { tokenValidation?.cancel() }
            .fileImporter(isPresented: $showFolderImporter, allowedContentTypes: [.folder]) { res in 
                if case .success(let url) = res { 
                    if pickingRootFolder {
                        dm.setRootFolder(url)
                        if dm.customRootFolder == nil {
                            folderPickError = L10n.t("无法访问该目录，请重新选择。", "Cannot access that folder, please pick another one.")
                        }
                        pickingRootFolder = false
                    } else if isPickingLiveContainer {
                        dm.setCustomFolder(url, forApps: true)
                        if dm.customLiveContainerFolder == nil {
                            folderPickError = L10n.t("无法访问该目录，请重新选择。", "Cannot access that folder, please pick another one.")
                        }
                        didSelectLiveContainer = true
                    } else {
                        dm.setCustomFolder(url, forApps: false)
                    }
                } else {
                    // Cancelled: clear every picking flag so the picker can be opened again.
                    pickingRootFolder = false
                    isPickingLiveContainer = false
                }
            }
            .alert(folderPickError ?? "", isPresented: Binding(
                get: { folderPickError != nil },
                set: { if !$0 { folderPickError = nil } }
            )) {
                Button((L10n.t("知道了", "OK")), role: .cancel) { folderPickError = nil }
            }
            .onChange(of: showFolderImporter) { isPresented in
                if !isPresented {
                    pickingRootFolder = false
                    isPickingLiveContainer = false
                }

                // Only run Help logic if we were picking for LiveContainer
                if isPickingLiveContainer {
                    if !isPresented { 
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { 
                            if !didSelectLiveContainer { showSettingsHelp = true } 
                        } 
                    } else { 
                        didSelectLiveContainer = false 
                    } 
                }
            }
            .alert("Reset?", isPresented: $confirmReset) { Button("Cancel", role: .cancel) {}; Button("Reset", role: .destructive) { viewModel.resetReposToDefault() } }
            
            // Corrected Confirmation Dialog for SettingsView
            .confirmationDialog("Copy Options", isPresented: $showCopyAlert) { 
                Button("Copy All") { 
                    if let s = viewModel.exportReposJSON(onlyEnabled: false) { UIPasteboard.general.string = s } 
                }
                Button("Only Enabled") { 
                    if let s = viewModel.exportReposJSON(onlyEnabled: true) { UIPasteboard.general.string = s } 
                }
                Button("Cancel", role: .cancel) { } 
            } message: { Text("Some repositories are disabled. Which would you like to copy?") }
            
            .sheet(item: $restoreImportKind) { kind in
                RestoreImportSheet(kind: kind, viewModel: viewModel, center: github, bookmarkStore: URLBookmarkStore.shared)
            }
            .sheet(isPresented: $showShareFile) {
                if let url = shareFileURL { ShareSheet(activityItems: [url]) }
            }
            .alert(L10n.t("重置 Livebox？", "Reset Livebox?"), isPresented: $confirmFullReset) {
                Button(L10n.t("重置", "Reset"), role: .destructive) { performFullReset() }
                Button(L10n.t("取消", "Cancel"), role: .cancel) { }
            } message: {
                Text(L10n.t("会清空源、绑定、外链、token、目录选择与所有设置，恢复到首次打开的状态（需要重新选择目录）；不会删除已下载的 ipa、备份和快照。",
                            "Clears sources, bindings, external links, token, folder picks and every setting back to the first-launch state (folders must be picked again). Downloaded ipas, backups and snapshots are kept."))
            }
            .alert("Bindings copied", isPresented: $showBindingsExported) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("The bindings JSON is on the clipboard. Keep it somewhere safe, then paste it into Import Bindings after installing the new build.")
            }
            .alert("Have trouble selecting?", isPresented: $showSettingsHelp) { Button("Open LiveContainer") { if let url = URL(string: "livecontainer://install") { UIApplication.shared.open(url) } }; Button("Cancel", role: .cancel) { } } message: { Text("Solution: Open LiveContainer, find Livebox in the \"My Apps\" list, press and hold the icon, tap Settings, and enable Fix File Picker. Then try selecting the directory again.") }
        }
    }

    @ViewBuilder private var appearanceSection: some View {
                Section(L10n.t("外观与语言", "Appearance & Language")) {
                    Picker("Language", selection: $appLanguage) {
                        Text("Follow System").tag("system")
                        Text("简体中文").tag("zh-Hans")
                        Text("English").tag("en")
                    }
                    .background(ListScrollProbe(handle: scrollHandle))
                    Picker("Theme", selection: $appTheme) {
                        Text("Follow System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                }
    }

    @ViewBuilder private var directoriesSection: some View {
        Section(L10n.t("选择目录", "Folders")) {
            HStack {
                Text("LiveContainer")
                Spacer()
                if dm.customLiveContainerFolder != nil {
                    Button("Default") { dm.clearCustomFolder(forApps: true) }.buttonStyle(.bordered)
                }
                Button("Select") {
                    isPickingLiveContainer = true
                    pickingRootFolder = false
                    showFolderImporter = true
                }
            }
            HStack {
                Text(L10n.t("存储根目录", "Storage root"))
                Spacer()
                if dm.customRootFolder != nil {
                    Button("Default") { dm.clearRootFolder() }.buttonStyle(.bordered)
                }
                Button("Select") {
                    isPickingLiveContainer = false
                    pickingRootFolder = true
                    showFolderImporter = true
                }
            }
            Text(L10n.t("下载目录：\(dm.storageRootDisplayName)/ipa_downloads", "Downloads: \(dm.storageRootDisplayName)/ipa_downloads"))
                .font(.caption).foregroundColor(.secondary)
            Text(L10n.t("保留目录：\(dm.storageRootDisplayName)/ipa_backups/latest", "Latest: \(dm.storageRootDisplayName)/ipa_backups/latest"))
                .font(.caption).foregroundColor(.secondary)
            Text(L10n.t("备份目录：\(dm.storageRootDisplayName)/ipa_backups/current", "Backups: \(dm.storageRootDisplayName)/ipa_backups/current"))
                .font(.caption).foregroundColor(.secondary)
            Text(L10n.t("快照目录：\(dm.storageRootDisplayName)/ipa_fullsnapshots", "Snapshots: \(dm.storageRootDisplayName)/ipa_fullsnapshots"))
                .font(.caption).foregroundColor(.secondary)
            Text(L10n.t("临时副本目录：\(dm.lcHandoffPathDisplay)",
                        "Hand-off copies: \(dm.lcHandoffPathDisplay)"))
                .font(.caption).foregroundColor(.secondary)
                .font(.caption).foregroundColor(.secondary)
        }
    }

    @ViewBuilder private var runtimeSection: some View {
        Section(L10n.t("Livebox 运行状态", "Livebox status")) {
            HStack {
                Text(L10n.t("多任务启动状态", "Multitask status"))
                Spacer()
                Text(LCEnvironment.canInstallInPlace
                     ? L10n.t("已启用", "Enabled")
                     : L10n.t("未启用", "Disabled"))
                    .foregroundColor(LCEnvironment.canInstallInPlace ? .green : .secondary)
            }
            Toggle(L10n.t("实验性文件级安装更新", "Experimental file-level install & update"), isOn: $fileLevelUpdateEnabled)
                .disabled(LCEnvironment.canInstallInPlace)
            Text(L10n.t("多任务未启用时，安装与更新都直接用新 ipa 的 .app 替换（更新时保留原数据容器），不走 LiveContainer；多任务启用时此开关不可用。安装前请退出被更新的 App，并建议先做一次完整快照。",
                        "When multitask is off, replace the .app directly from a new ipa (keeping the data container) instead of using LiveContainer's installer. Unavailable while multitask is on. Take a full snapshot first."))
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private func handleSettingsTabReset() {
        // A pushed subpage (manage sources / recent log / licenses) handles its own tick.
        guard tabReset.settingsSubpageDepth == 0 else { return }
        if scrollHandle.isScrolled() {
            scrollHandle.scrollToTop()
        }
    }

    private var translationEnabled: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    private var translationLanguageLabel: String {
        switch TranslationTarget.identifier {
        case "zh-Hans": return L10n.t("简体中文", "Simplified Chinese")
        case "en": return "English"
        default: return TranslationTarget.identifier
        }
    }

    @ViewBuilder private var interestProfileSection: some View {
        Section(L10n.t("兴趣画像", "Interest profile")) {
            HStack(spacing: 10) {
                Button(L10n.t("查看画像", "View profile")) { }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                Button(L10n.t("重置画像", "Reset profile")) { }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private var repoSection: some View {
        Section(L10n.t("仓库", "Repos")) {
            Picker(L10n.t("推荐算法", "Recommendation algorithm"), selection: $trendingAlgorithmRaw) {
                ForEach(TrendingAlgorithm.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            }
            HStack {
                Text(L10n.t("翻译启动状态", "Translation status"))
                Spacer()
                Text(translationEnabled ? L10n.t("已启用", "Enabled") : L10n.t("未启用", "Disabled"))
                    .foregroundColor(translationEnabled ? .green : .secondary)
            }
            if !translationEnabled {
                Text(L10n.t("原因：需要 iOS 18 或更高版本。", "Reason: requires iOS 18 or newer."))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Text(L10n.t("使用系统离线翻译，目标语言跟随应用语言（当前：\(translationLanguageLabel)）；首次翻译时系统会提示下载语言包。",
                        "On-device translation follows the app language (now: \(translationLanguageLabel)); the first translation prompts to download the language pack."))
                .font(.caption)
                .foregroundColor(.secondary)
            NavigationLink {
                IgnoredReposView()
            } label: {
                HStack {
                    Text(L10n.t("已忽略仓库", "Ignored repositories"))
                    Spacer()
                    Text("\(repoLibrary.ignoredTrendingRepos.count)")
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var storeSection: some View {
        Section(L10n.t("商店", "Store")) {
            Toggle(L10n.t("自动刷新", "Refresh automatically"), isOn: $storeAutoRefresh)
            Picker(L10n.t("自动刷新频率", "Refresh frequency"), selection: $storeRefreshSeconds) {
                Text(L10n.t("每 8 小时", "Every 8 hours")).tag(28800)
                Text(L10n.t("每 16 小时", "Every 16 hours")).tag(57600)
                Text(L10n.t("每 24 小时", "Every 24 hours")).tag(86400)
            }
            .disabled(!storeAutoRefresh)
            .onAppear {
                if ![28800, 57600, 86400].contains(storeRefreshSeconds) { storeRefreshSeconds = 28800 }
            }
            Toggle(L10n.t("无 token 关闭自动刷新", "Skip automatic refresh without a token"),
                   isOn: $skipRefreshWithoutToken)
            Text(L10n.t("没有 GitHub Token 时，自动刷新容易触发限流（每小时 60 次）。",
                        "Without a GitHub token, automatic refresh hits the 60 requests/hour limit."))
                .font(.caption).foregroundColor(.secondary)
            Toggle(L10n.t("同一 App 多来源时分开显示", "List the same app from different sources separately"),
                   isOn: $viewModel.strictGrouping)
            if viewModel.strictGrouping {
                Text(L10n.t("Bundle ID、名称、来源或描述任一不同，就单独列一条。",
                            "Entries with a different Bundle ID, name, source or description are listed separately."))
                    .font(.caption).foregroundColor(.secondary)
            } else {
                Text(L10n.t("只看 Bundle ID：同一个 App 只显示一条，其余来源合并。",
                            "Bundle ID only: one entry per app, other sources are merged."))
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder private var updatesSection: some View {
        Section(L10n.t("应用", "App")) {
            Toggle(L10n.t("自动检查更新", "Check for updates automatically"), isOn: $autoCheckUpdates)
            Picker(L10n.t("自动检查频率", "Check frequency"), selection: $updateCheckSeconds2) {
                Text(L10n.t("每 8 小时", "Every 8 hours")).tag(28800)
                Text(L10n.t("每 16 小时", "Every 16 hours")).tag(57600)
                Text(L10n.t("每 24 小时", "Every 24 hours")).tag(86400)
            }
            .disabled(!autoCheckUpdates)
            Toggle(L10n.t("检查更新包含预发行版", "Include pre-releases in update checks"),
                   isOn: $includePrereleases)
            Text(L10n.t("关闭后，只有预发行版的 App 不会出现在商店「我的绑定」里，也不会提示更新。",
                        "When off, apps that only have pre-releases disappear from the bound source and get no updates."))
                .font(.caption).foregroundColor(.secondary)

            Toggle(L10n.t("保留最新下载 ipa", "Keep the newest downloaded .ipa"),
                   isOn: $dm.isAutoArchivingIPAs)
            Picker(L10n.t("保留份数（每个 app 的份数，超出先删旧）", "Copies per app, oldest removed first"), selection: $dm.keepLatestIPACount) {
                Text(L10n.t("1 份", "1 copy")).tag(1)
                Text(L10n.t("2 份", "2 copies")).tag(2)
                Text(L10n.t("3 份", "3 copies")).tag(3)
            }
            .disabled(!dm.isAutoArchivingIPAs)


            Toggle(L10n.t("更新前备份当前 ipa", "Back up the current .ipa before updating"),
                   isOn: $dm.backupIPABeforeUpdate)
            Picker(L10n.t("备份份数（当前 app 的份数，超出先删旧）", "Copies per app, oldest removed first"), selection: $dm.backupIPACount) {
                Text(L10n.t("1 份", "1 copy")).tag(1)
                Text(L10n.t("2 份", "2 copies")).tag(2)
                Text(L10n.t("3 份", "3 copies")).tag(3)
            }
            .disabled(!dm.backupIPABeforeUpdate)


            Toggle(L10n.t("更新前备份当前完整快照", "Back up a full snapshot before updating"),
                   isOn: $dm.fullSnapshotBeforeUpdate)
            Picker(L10n.t("备份份数（当前 app 的份数，超出先删旧）", "Copies per app, oldest removed first"), selection: $dm.snapshotCount) {
                Text(L10n.t("1 份", "1 copy")).tag(1)
                Text(L10n.t("2 份", "2 copies")).tag(2)
                Text(L10n.t("3 份", "3 copies")).tag(3)
            }
            .disabled(!dm.fullSnapshotBeforeUpdate)

            Text(L10n.t("完整快照同时复制 .app 和数据容器；数据只对在 LiveContainer 里运行过、有数据容器的 App 生效。",
                        "A full snapshot copies the .app and its data container; data exists only for apps that have run inside LiveContainer."))
                .font(.caption).foregroundColor(.secondary)
        }
    }

    @ViewBuilder private var githubSourcesSection: some View {
        Section("github token") {
            HStack(alignment: .firstTextBaseline) {
                Text(gitHubToken.isEmpty ? L10n.t("未设置", "Not set") : L10n.t("已保存", "Saved"))
                    .font(.headline)
                Spacer(minLength: 8)
                Text(tokenDetailText)
                    .font(.footnote)
                    .foregroundColor(tokenDetailColor)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
            }
            if !gitHubToken.isEmpty {
                HStack(spacing: 12) {
                    Button(L10n.t("校验", "Verify")) {
                        tokenValidation?.cancel()
                        Task { await validateTokenNow() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .font(.body)
                    Spacer()
                    Button(L10n.t("删除", "Delete"), role: .destructive) {
                        clearToken()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .font(.body)
                }
                .padding(.vertical, 2)
            }
            TextField("github_pat_…", text: $gitHubToken)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.system(.footnote, design: .monospaced))
                .onSubmit { Task { await validateTokenNow() } }
            Text(L10n.t("填 token 可以把 GitHub API 限额从 60 次/小时提到 5000 次/小时。",
                        "A token raises the GitHub API limit from 60 to 5000 requests per hour."))
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var tokenDetailText: String {
        switch tokenStatus {
        case .unset:
            return gitHubToken.isEmpty
                ? L10n.t("限额 60 次/小时", "60 requests/hour")
                : L10n.t("未校验", "Not verified")
        case .checking:
            return L10n.t("校验中…", "Checking…")
        case .valid(let login, let limit):
            var parts: [String] = []
            if let login { parts.append("\(L10n.t("用户名", "user")) \(login)") }
            if let limit { parts.append("\(L10n.t("限额", "limit")) \(limit)/\(L10n.t("小时", "hour"))") }
            return parts.isEmpty ? L10n.t("已校验", "Verified") : parts.joined(separator: " · ")
        case .invalid:
            return L10n.t("Token 无效或已过期", "Invalid or expired token")
        }
    }

    private var tokenDetailColor: Color {
        switch tokenStatus {
        case .valid(_, _): return .green
        case .invalid: return .red
        default: return .secondary
        }
    }

    private func clearToken() {
        tokenValidation?.cancel()
        gitHubToken = ""
        tokenStatus = .unset
        UserDefaults.standard.removeObject(forKey: "kGitHubTokenStatusFor")
        UserDefaults.standard.removeObject(forKey: "kGitHubTokenStatusLogin")
        UserDefaults.standard.removeObject(forKey: "kGitHubTokenStatusLimit")
        Logger.shared.log("GitHub token: cleared")
    }

    /// 设置 › 关于 › 一键重置：wipes Livebox's own state and rebuilds the default sources.
    /// Downloaded ipas, backups and snapshots are intentionally left alone.
    private func performFullReset() {
        GitHubProvenanceStore.shared.removeAll()
        GitHubSourceCenter.shared.resetAll()
        RemoteImageCache.shared.removeAll()
        RepoLibraryStore.shared.removeAll()
        URLBookmarkStore.shared.removeAll()
        TranslationCache.shared.removeAll()
        TrendingStore.shared.clear()

        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for name in ["repos.json", "github_sources.json", "external_links.json",
                     "bound_feed.json", "external_feed.json",
                     "repo_library.json", "url_bookmarks.json", "translation_cache.json"] {
            try? fm.removeItem(at: support.appendingPathComponent(name))
        }
        try? fm.removeItem(at: support.appendingPathComponent("bound_icons", isDirectory: true))
        try? fm.removeItem(at: support.appendingPathComponent("image_cache", isDirectory: true))

        if let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }

        viewModel.savedRepos = []
        viewModel.resetReposToDefault()
        Logger.shared.log("Reset: sources, repos, bindings, saved links, caches and settings cleared")
        Task {
            await viewModel.fetchAllRepos()
        }
        NotificationManager.shared.show(
            title: L10n.t("已重置", "Reset"),
            message: L10n.t("Livebox 已恢复到首次打开时的状态。", "Livebox has been reset to its first-launch state."),
            type: .success)
    }

    /// Only the user can trigger a check: editing the field (debounced) or the Verify button.
    /// Returning to this page just restores the last result from UserDefaults, no request.
    private func restoreTokenStatus() {
        let token = gitHubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { tokenStatus = .unset; return }
        if UserDefaults.standard.string(forKey: "kGitHubTokenStatusFor") == token {
            let login = UserDefaults.standard.string(forKey: "kGitHubTokenStatusLogin") ?? ""
            let limit = UserDefaults.standard.integer(forKey: "kGitHubTokenStatusLimit")
            tokenStatus = .valid(login: login.isEmpty ? nil : login, limit: limit > 0 ? limit : nil)
        } else {
            tokenStatus = .unset
        }
    }

    private func scheduleTokenValidation() {
        tokenValidation?.cancel()
        let token = gitHubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.removeObject(forKey: "kGitHubTokenStatusFor")
        guard !token.isEmpty else { tokenStatus = .unset; return }
        tokenStatus = .unset
        tokenValidation = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            if Task.isCancelled { return }
            await validateTokenNow()
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let text = error.localizedDescription
        return text.contains("取消") || text.lowercased().contains("cancel")
    }

    @MainActor
    private func validateTokenNow() async {
        let token = gitHubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { tokenStatus = .unset; return }
        tokenStatus = .checking
        do {
            let info = try await GitHubAPI.validateToken(token)
            guard gitHubToken.trimmingCharacters(in: .whitespacesAndNewlines) == token else { return }
            tokenStatus = .valid(login: info.login, limit: info.limit)
            UserDefaults.standard.set(token, forKey: "kGitHubTokenStatusFor")
            UserDefaults.standard.set(info.login ?? "", forKey: "kGitHubTokenStatusLogin")
            UserDefaults.standard.set(info.limit ?? 0, forKey: "kGitHubTokenStatusLimit")
            let masked = info.login.map { String($0.prefix(1)) + "***" } ?? "-"
            Logger.shared.log("GitHub token: valid, user \(masked), limit \(info.limit ?? 0)/h")
        } catch {
            guard gitHubToken.trimmingCharacters(in: .whitespacesAndNewlines) == token else { return }
            if Task.isCancelled || Self.isCancellation(error) {
                tokenStatus = .unset
                return
            }
            tokenStatus = .invalid
            UserDefaults.standard.removeObject(forKey: "kGitHubTokenStatusFor")
            Logger.shared.error("GitHub token: invalid (\(error.localizedDescription))")
        }
    }

    @ViewBuilder private var repositoriesSection: some View {
                Section {
                    NavigationLink(L10n.t("管理来源", "Manage sources")) { RepoManagementView(viewModel: viewModel, parentID: nil) }
                    Picker(L10n.t("来源排序", "Sort sources"), selection: $viewModel.repoSortOrder) {
                        ForEach(RepoSortOption.allCases) { option in
                            Text(SettingsView.repoSortLabel(option)).tag(option)
                        }
                    }
                } header: {
                    Text(L10n.t("IPA来源", "IPA Sources"))
                        .id("secSources")
                }
    }

    @ViewBuilder private var dataRestoreSection: some View {
        Section(L10n.t("数据还原", "Data restore")) {
            restoreRow(L10n.t("我的仓库", "My repos"), kind: .repos)
            restoreRow(L10n.t("我的源文件", "My sources"), kind: .sources)
            restoreRow(L10n.t("我的绑定", "My bindings"), kind: .bindings)
            restoreRow(L10n.t("我的外链", "My external links"), kind: .links)
        }
    }

    @ViewBuilder
    private func restoreRow(_ title: String, kind: RestoreKind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            HStack(spacing: 10) {
                Menu {
                    Button(L10n.t("复制为 JSON", "Copy as JSON")) {
                        switch kind {
                        case .repos:
                            UIPasteboard.general.string = RepoLibraryStore.shared.exportJSON()
                            NotificationManager.shared.show(
                                title: L10n.t("已复制", "Copied"),
                                message: L10n.t("我的仓库已复制为 JSON", "My repos copied as JSON"),
                                type: .success
                            )
                        case .sources:
                            if viewModel.savedRepos.contains(where: { $0.hasDisabledContentRecursive }) {
                                showCopyAlert = true
                            } else if let text = viewModel.exportReposJSON() {
                                UIPasteboard.general.string = text
                                NotificationManager.shared.show(
                                    title: L10n.t("已复制", "Copied"),
                                    message: L10n.t("源内容已复制为 JSON", "Sources copied as JSON"),
                                    type: .success
                                )
                            }
                        case .bindings:
                            let payload = github.exportBindingsJSON()
                            if !payload.isEmpty {
                                UIPasteboard.general.string = payload
                                showBindingsExported = true
                            }
                        case .links:
                            UIPasteboard.general.string = URLBookmarkStore.shared.exportJSON()
                            NotificationManager.shared.show(
                                title: L10n.t("已复制", "Copied"),
                                message: L10n.t("外链已复制为 JSON", "External links copied as JSON"),
                                type: .success
                            )
                        }
                    }
                    if kind == .sources {
                        Button(L10n.t("复制为 URL 列表", "Copy as URL list")) {
                            UIPasteboard.general.string = viewModel.exportReposURLList()
                            NotificationManager.shared.show(
                                title: L10n.t("已复制", "Copied"),
                                message: L10n.t("源已复制为 URL 列表", "Sources copied as a URL list"),
                                type: .success
                            )
                        }
                    }
                    Button(L10n.t("分享 JSON 文件", "Share JSON file")) {
                        if let text = exportText(for: kind) {
                            shareJSONFile(text, name: kind.fileName)
                        }
                    }
                } label: {
                    Label(L10n.t("导出", "Export"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)

                Button {
                    restoreImportKind = kind
                } label: {
                    Label(L10n.t("导入", "Import"), systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 2)
    }

    private func exportText(for kind: RestoreKind) -> String? {
        switch kind {
        case .repos: return RepoLibraryStore.shared.exportJSON()
        case .sources: return viewModel.exportReposJSON()
        case .bindings: return github.exportBindingsJSON()
        case .links: return URLBookmarkStore.shared.exportJSON()
        }
    }

    private func shareJSONFile(_ text: String, name: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        shareFileURL = url
        showShareFile = true
    }

    @ViewBuilder private var cacheSection: some View {
        Section(L10n.t("缓存", "Cache")) {
            HStack {
                Text(L10n.t("当前缓存", "Current cache"))
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: cacheManager.totalBytes, countStyle: .file))
                    .foregroundColor(.secondary)
                Button(L10n.t("清理", "Clear")) {
                    cacheManager.clear()
                }
                .buttonStyle(.borderless)
            }
            Text(L10n.t("清理图标/站点图标、翻译、网页请求、来源扫描与 Release 缓存、WebView 缓存（保留 Cookie/登录）、Library/Caches 与临时目录，并清掉刷新时间戳（下次启动会重新检查）。不会删除源、仓库、绑定、外链收藏、下载、备份或日志。",
                        "Clears icons/favicons, translations, web requests, source-scan and release caches, WebView cache (keeps cookies), Library/Caches and temp folders, and resets refresh timestamps so the next launch checks again. Sources, repos, bindings, saved links, downloads, backups and logs are kept."))
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder private var logsSection: some View {
        Section {
            Toggle(L10n.t("记录日志", "Enable logging"), isOn: $loggingEnabled)
            HStack {
                Text(L10n.t("当前占用", "Size"))
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: Int64(Logger.shared.currentSize), countStyle: .file))
                    .foregroundColor(.secondary)
            }
            NavigationLink(L10n.t("查看最近日志", "Recent log")) {
                DebugLogView()
            }
            ShareLink(item: Logger.shared.exportURL()) {
                Text(L10n.t("导出日志", "Export log"))
            }
            Button(role: .destructive) {
                Logger.shared.clear()
            } label: {
                Text(L10n.t("清空日志", "Clear log"))
            }
        } header: {
            Text(L10n.t("日志", "Logs"))
                .id("secLogs")
        }
    }

    @ViewBuilder private var aboutSection: some View {
                Section {
                    
                    HStack {
                        Link(destination: URL(string: "https://github.com/noneedtobesad7-sketch/Livebox")!) {
                            Text("Livebox \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                        }
                        Spacer()
                        Button(L10n.t("检查更新", "Check for Updates")) {
                            Task { await SelfUpdateCenter.shared.check(manual: true) }
                        }
                        .buttonStyle(.borderless)
                        .disabled(selfUpdate.isChecking)
                    }
                    Link(destination: URL(string: "https://github.com/Lolendor/LBox")!) {
                        Text("Based on the LBox project by Lolendor (MIT)")
                            .font(.caption)
                    }
                    NavigationLink(L10n.t("开源许可", "Open Source Licenses")) {
                        LicensesView()
                    }
                    #if DEBUG
                    NavigationLink("Debug Logs") { DebugLogView() }
                    #endif
                    Button(L10n.t("恢复默认源文件", "Reset default sources")) { confirmReset = true }.foregroundColor(.red)
                    Button(role: .destructive) {
                        confirmFullReset = true
                    } label: {
                        Text(L10n.t("一键重置 Livebox", "Reset Livebox"))
                    }
                } header: {
                    Text("About")
                        .id("secAbout")
                }
    }

}

struct LicensesView: View {
    private static let mitText = """
    MIT License

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
    """

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tabReset = TabResetCenter.shared
    @StateObject private var scrollHandle = ListScrollHandle()
    @State private var subpageToken = UUID()

    var body: some View {
        List {
            Section("Livebox") {
                Text("MIT License · Copyright (c) 2025 Alexey Olendor")
                    .font(.footnote)
                    .background(ListScrollProbe(handle: scrollHandle))
                    .id("licensesTop")
                Text(L10n.t("Livebox 基于 LBox（MIT）继续开发。", "Livebox is a continuation of LBox (MIT)."))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(Self.mitText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            Section("ZIPFoundation") {
                Text("MIT License · Copyright (c) 2017-2026 Thomas Zoechling")
                    .font(.footnote)
                Text(Self.mitText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            Section("LiveContainer") {
                Text(L10n.t("Livebox 作为 guest 运行在 LiveContainer 中；LiveContainer 是独立项目，不随本 App 分发。",
                            "Livebox runs as a guest inside LiveContainer; LiveContainer is a separate project and is not bundled with this app."))
                    .font(.footnote)
                Link("LiveContainer", destination: URL(string: "https://github.com/LiveContainer/LiveContainer")!)
            }
        }
        .onChange(of: tabReset.tick[3]) { _ in
            guard TabResetCenter.shared.isSettingsSubpageTop(subpageToken) else { return }
            if scrollHandle.isScrolled() {
                scrollHandle.scrollToTop()
            } else {
                dismiss()
            }
        }
        .onAppear { TabResetCenter.shared.activateSettingsSubpage(token: subpageToken, section: "secAbout") }
        .onDisappear { TabResetCenter.shared.deactivateSettingsSubpage(token: subpageToken) }
        .navigationTitle(L10n.t("开源许可", "Open Source Licenses"))
    }
}

// [RepoManagementView and helpers preserved]
/// Group header used by the source manager: one compass badge, the group name, a right-aligned
/// summary and - for the two local feeds - the file that gets rewritten.
private struct SourceGroupHeader: View {
    let title: String
    let summary: String
    var path: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemFill))
                        .frame(width: 30, height: 30)
                    Image(systemName: "safari.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.secondary)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                Spacer(minLength: 8)
                Text(summary)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            if let path {
                Text(path)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 40)
            }
        }
        .textCase(nil)
        .padding(.vertical, 6)
    }
}

struct RepoManagementView: View {
    @ObservedObject var viewModel: AppStoreViewModel; let parentID: String?
    @ObservedObject private var bookmarkStore = URLBookmarkStore.shared
    @ObservedObject private var provenance = GitHubProvenanceStore.shared
    @ObservedObject private var library = RepoLibraryStore.shared
    @EnvironmentObject private var dm: DownloadManager
    @State private var showAdd = false; @State private var showCopyAlert = false; @State private var pendingCopyRepo: SavedRepo? = nil; @State private var copyMode: CopyMode = .json
    @State private var showRenameAlert = false; @State private var renameText = ""; @State private var pendingRenameRepo: SavedRepo? = nil; @State private var showMoveSheet = false; @State private var pendingMoveRepo: SavedRepo? = nil
    @State private var isEditing = false
    @StateObject private var scrollHandle = ListScrollHandle()
    @State private var subpageToken = UUID()
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tabReset = TabResetCenter.shared
    enum CopyMode { case json, url }
    var displayedRepos: [SavedRepo] { viewModel.getRepos(in: parentID) }
    var isReadOnly: Bool { guard let pid = parentID, let parent = viewModel.getRepo(pid) else { return false }; return parent.isRemoteFolder }

    /// Four visible rows per group; more scrolls inside the group.
    private let rowHeight: CGFloat = 58
    private func listHeight(_ count: Int) -> CGFloat { CGFloat(max(1, min(count, 4))) * rowHeight }

    private func isBoundFeed(_ repo: SavedRepo) -> Bool {
        repo.url?.lastPathComponent == "bound_feed.json"
    }
    private func isExternalFeed(_ repo: SavedRepo) -> Bool {
        repo.url?.lastPathComponent == "external_feed.json"
    }
    private var fileSourceRepos: [SavedRepo] {
        displayedRepos.filter { !isBoundFeed($0) && !isExternalFeed($0) }
    }
    private struct BoundItem: Identifiable {
        let id: String
        let bound: BoundSource
    }

    private var boundSources: [BoundItem] {
        provenance.sources
            .filter { $0.value.state == .confirmed || $0.value.state == .ignored }
            .sorted { lhs, rhs in
                (lhs.value.appName ?? lhs.key)
                    .localizedCaseInsensitiveCompare(rhs.value.appName ?? rhs.key) == .orderedAscending
            }
            .map { BoundItem(id: $0.key, bound: $0.value) }
    }

    private var libraryRecords: [RepoRecord] {
        var seen = Set<String>()
        var out: [RepoRecord] = []
        for record in library.mine + library.followed where !seen.contains(record.fullName) {
            seen.insert(record.fullName)
            out.append(record)
        }
        return out
    }

    @ViewBuilder
    private func libraryRow(_ record: RepoRecord) -> some View {
        HStack(spacing: 10) {
            CachedImage(urlString: RepoIconResolver.shared.icon(for: record)) {
                Image(systemName: "shippingbox").foregroundColor(.secondary)
            }
            .frame(width: 30, height: 30)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name)
                    .foregroundColor(library.isRepoHidden(record) ? .secondary : .primary)
                    .lineLimit(1)
                Text(record.fullName).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { !library.isRepoHidden(record) },
                set: { on in library.setRepoHidden(record, hidden: !on) }
            )).labelsHidden().fixedSize()
        }
        .frame(height: rowHeight)
        .padding(.trailing, 6)
    }

    private var pendingBoundSources: [RepoRecord] {
        library.pendingBinds.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    @ViewBuilder
    private func pendingBindingRow(_ record: RepoRecord) -> some View {
        HStack(spacing: 10) {
            CachedImage(urlString: RepoIconResolver.shared.icon(for: record)) {
                Image(systemName: "shippingbox").foregroundColor(.secondary)
            }
            .frame(width: 30, height: 30)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name)
                    .foregroundColor(library.isPendingBindHidden(record) ? .secondary : .primary)
                    .lineLimit(1)
                Text(record.fullName).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(L10n.t("未安装", "Not installed"))
                .font(.caption2)
                .foregroundColor(.orange)
            Toggle("", isOn: Binding(
                get: { !library.isPendingBindHidden(record) },
                set: { on in library.setPendingBindHidden(record, hidden: !on) }
            ))
            .labelsHidden()
            .fixedSize()
        }
        .frame(height: rowHeight)
        .padding(.trailing, 6)
    }

    private var allBookmarks: [URLBookmark] {
        bookmarkStore.bookmarks.sorted { $0.date > $1.date }
    }

    /// Sources without a repository-level icon (apps.altstore.io) still have app icons; use the
    /// first one so the row is not a blank placeholder.
    private func repoIconString(_ repo: SavedRepo) -> String? {
        if let icon = repo.iconURL, !icon.isEmpty { return icon }
        return repo.cachedApps?.first(where: { ($0.iconURL ?? "").isEmpty == false })?.iconURL
    }

    private func installedName(_ bundleID: String) -> String? {
        dm.installedApps.first(where: { $0.bundleID == bundleID })?.name
    }

    private func uninstalledIconString(_ bundleID: String) -> String? {
        if let store = viewModel.bestStoreItem(for: bundleID), let icon = store.iconURL, !icon.isEmpty {
            return icon
        }
        if let bound = provenance.sources[bundleID],
           let record = (RepoLibraryStore.shared.mine + RepoLibraryStore.shared.followed)
            .first(where: { $0.ref == bound.ref }) {
            return RepoIconResolver.shared.icon(for: record)
        }
        return nil
    }

    @ViewBuilder
    private func appIcon(_ bundleID: String) -> some View {
        if let app = dm.installedApps.first(where: { $0.bundleID == bundleID }),
           let url = app.iconURL,
           let data = try? Data(contentsOf: url),
           let image = UIImage(data: data) {
            Image(uiImage: image).resizable().frame(width: 32, height: 32).cornerRadius(7)
        } else if let icon = uninstalledIconString(bundleID) {
            CachedImage(urlString: icon) {
                Image(systemName: "app.fill").resizable().foregroundColor(.gray)
            }
            .frame(width: 32, height: 32).cornerRadius(7)
        } else {
            Image(systemName: "app.fill").resizable().frame(width: 30, height: 30)
                .foregroundColor(.gray).cornerRadius(6)
        }
    }

    @ViewBuilder
    private func repoRow(_ repo: SavedRepo) -> some View {
                HStack {
                if repo.isFolder {
                    NavigationLink(destination: RepoManagementView(viewModel: viewModel, parentID: repo.id)) {
                        HStack {
                            if repo.isRemoteFolder { Image(systemName: "folder.badge.gear").foregroundColor(.purple) } else { Image(systemName: "folder.fill").foregroundColor(.blue) }
                            VStack(alignment: .leading) { Text(repo.name == "Recommended" ? L10n.t("推荐", "Recommended") : repo.name).foregroundColor(repo.isEnabled ? .primary : .secondary); Text(L10n.t("\(repo.totalRepoCount) 个源 • \(repo.totalAppCount) 个应用", "\(repo.totalRepoCount) repos • \(repo.totalAppCount) apps")).font(.caption).foregroundColor(.secondary) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Spacer(); Toggle("", isOn: Binding(get: { repo.isEnabled }, set: { val in viewModel.setRepoEnabled(id: repo.id, enabled: val) })).labelsHidden().fixedSize()
                } else {
                    if case .loading = repo.fetchStatus { ProgressView().scaleEffect(0.5).frame(width: 30, height: 30) } else if case .error = repo.fetchStatus { Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red).frame(width: 30, height: 30) } else if case .waiting = repo.fetchStatus { Image(systemName: "clock.fill").foregroundColor(.gray).frame(width: 30, height: 30) } else { CachedImage(urlString: repoIconString(repo)) { Image(systemName: "server.rack") }.frame(width: 30, height: 30).cornerRadius(6) }
                    VStack(alignment: .leading) { Text(repo.name).foregroundColor(repo.isEnabled ? .primary : .secondary); Text(repo.url?.absoluteString ?? "").font(.caption).foregroundColor(.secondary).lineLimit(1) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(repo.appCount)").font(.caption).foregroundColor(.secondary).fixedSize()
                    Toggle("", isOn: Binding(get: { repo.isEnabled }, set: { val in viewModel.setRepoEnabled(id: repo.id, enabled: val) })).labelsHidden().fixedSize()
                }
            }.contextMenu {
                if repo.isFolder {
                    if repo.isRemoteFolder { Button { Task { await viewModel.fetchRemoteFolderList(folderID: repo.id) } } label: { Label("Update List", systemImage: "arrow.triangle.2.circlepath") }; if let listURL = repo.repoListURL { Button { UIPasteboard.general.string = listURL.absoluteString } label: { Label("Copy Folder URL", systemImage: "link") } } }
                    Button { pendingRenameRepo = repo; renameText = repo.name; showRenameAlert = true } label: { Label("Rename", systemImage: "pencil") }
                }
                Button { pendingMoveRepo = repo; showMoveSheet = true } label: { Label("Move...", systemImage: "folder.badge.gear") }
                Button("Copy URLs") { if repo.hasDisabledContentRecursive { pendingCopyRepo = repo; copyMode = .url; showCopyAlert = true } else { UIPasteboard.general.string = repo.allURLs(onlyEnabled: false) } }
                Button("Copy JSON") { if repo.hasDisabledContentRecursive { pendingCopyRepo = repo; copyMode = .json; showCopyAlert = true } else { if let s = viewModel.exportSingleRepoJSON(repo, onlyEnabled: false) { UIPasteboard.general.string = s } } }
                if !isReadOnly { Button(role: .destructive) { viewModel.deleteRepo(id: repo.id) } label: { Label(repo.isFolder ? "Delete Folder" : "Delete", systemImage: "trash") } }
            }
    }

    @ViewBuilder
    private func bindingRow(_ bundleID: String, _ bound: BoundSource) -> some View {
        HStack(spacing: 10) {
            appIcon(bundleID)
            VStack(alignment: .leading, spacing: 2) {
                Text(installedName(bundleID) ?? bound.appName ?? bundleID)
                    .foregroundColor(provenance.sources[bundleID]?.state == .ignored ? .secondary : .primary)
                    .lineLimit(1)
                Text("https://github.com/\(bound.ref.slug)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { provenance.sources[bundleID]?.state == .confirmed },
                set: { on in
                    provenance.setState(on ? .confirmed : .ignored, for: bundleID)
                }
            )).labelsHidden().fixedSize()
        }
        .frame(height: rowHeight)
        .padding(.trailing, 6)
    }

    @ViewBuilder
    private func bookmarkRow(_ bookmark: URLBookmark) -> some View {
        HStack(spacing: 10) {
            FaviconView(urlString: bookmark.urlString)
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(bookmark.title)
                    .foregroundColor(bookmarkStore.isHidden(bookmark) ? .secondary : .primary)
                    .lineLimit(1)
                Text(bookmark.urlString)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { !bookmarkStore.isHidden(bookmark) },
                set: { on in bookmarkStore.setHidden(bookmark, hidden: !on) }
            )).labelsHidden().fixedSize()
        }
        .frame(height: rowHeight)
        .padding(.trailing, 6)
    }

    @ViewBuilder
    private func editable<Content: View>(onDelete: @escaping () -> Void,
                                         @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            if isEditing {
                Button(role: .destructive) {
                    withAnimation { onDelete() }
                } label: {
                    Image(systemName: "minus.circle.fill").foregroundColor(.red)
                }
                .buttonStyle(.plain)
            }
            content()
        }
    }

    private func unbind(_ bundleID: String) {
        provenance.removeBinding(for: bundleID)
    }

    private var fileSourceSummary: String {
        let sources = fileSourceRepos.reduce(0) { $0 + $1.totalRepoCount }
        let apps = fileSourceRepos.reduce(0) { $0 + appCount(of: $1) }
        return L10n.t("\(sources) 个源 · \(apps) 个应用", "\(sources) sources · \(apps) apps")
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: rowHeight)
    }

    private func appCount(of repo: SavedRepo) -> Int {
        if let kids = repo.children { return kids.reduce(0) { $0 + appCount(of: $1) } }
        return repo.appCount
    }

    var body: some View {
        List {
            if parentID == nil {
                Section {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            if libraryRecords.isEmpty {
                                emptyRow(L10n.t("我的仓库还是空的", "No repos yet"))
                            } else {
                                ForEach(libraryRecords) { record in
                                    editable(onDelete: { library.remove(record) }) {
                                        libraryRow(record)
                                    }
                                }
                            }
                        }
                        .padding(.trailing, 8)
                    }
                    .frame(height: listHeight(libraryRecords.count))
                    .background(ListScrollProbe(handle: scrollHandle))
                } header: {
                    SourceGroupHeader(
                        title: L10n.t("我的仓库", "My repos"),
                        summary: L10n.t("\(libraryRecords.count) 个仓库", "\(libraryRecords.count) repos")
                    )
                }
                Section {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            if fileSourceRepos.isEmpty {
                                emptyRow(L10n.t("还没有源", "No sources yet"))
                            } else {
                                ForEach(fileSourceRepos) { repo in
                                    editable(onDelete: { viewModel.deleteRepo(id: repo.id) }) {
                                        repoRow(repo).frame(height: rowHeight)
                                    }
                                }
                            }
                        }
                        .padding(.trailing, 8)
                    }
                    .frame(height: listHeight(fileSourceRepos.count))
                    .background(ListScrollProbe(handle: scrollHandle))
                } header: {
                    SourceGroupHeader(
                        title: L10n.t("我的源文件", "My sources"),
                        summary: fileSourceSummary
                    )
                }
                Section {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            if boundSources.isEmpty && pendingBoundSources.isEmpty {
                                emptyRow(L10n.t("还没有绑定", "No bindings yet"))
                            } else {
                                ForEach(boundSources, id: \.id) { item in
                                    editable(onDelete: { unbind(item.id) }) {
                                        bindingRow(item.id, item.bound)
                                    }
                                }
                                ForEach(pendingBoundSources) { record in
                                    editable(onDelete: { library.removePendingBind(record) }) {
                                        pendingBindingRow(record)
                                    }
                                }
                            }
                        }
                        .padding(.trailing, 8)
                    }
                    .frame(height: listHeight(boundSources.count + pendingBoundSources.count))
                    .background(ListScrollProbe(handle: scrollHandle))
                } header: {
                    SourceGroupHeader(
                        title: L10n.t("我的绑定", "My bindings"),
                        summary: L10n.t("\(boundSources.count + pendingBoundSources.count) 个应用",
                                        "\(boundSources.count + pendingBoundSources.count) apps")
                    )
                }
                Section {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            if allBookmarks.isEmpty {
                                emptyRow(L10n.t("还没有外链", "No saved links yet"))
                            } else {
                                ForEach(allBookmarks) { bookmark in
                                    editable(onDelete: { bookmarkStore.remove(bookmark) }) {
                                        bookmarkRow(bookmark)
                                    }
                                }
                            }
                        }
                        .padding(.trailing, 8)
                    }
                    .frame(height: listHeight(allBookmarks.count))
                    .background(ListScrollProbe(handle: scrollHandle))
                } header: {
                    SourceGroupHeader(
                        title: L10n.t("我的外链", "My external links"),
                        summary: L10n.t("\(allBookmarks.count) 条", "\(allBookmarks.count) links")
                    )
                }
            } else {
                ForEach(displayedRepos) { repo in
                    repoRow(repo)
                        .background(ListScrollProbe(handle: scrollHandle))
                }
                .onDelete { offsets in
                    if isReadOnly { return }
                    offsets.forEach { index in
                        if index < displayedRepos.count { viewModel.deleteRepo(id: displayedRepos[index].id) }
                    }
                }
            }
        }
        .onChange(of: tabReset.tick[3]) { _ in handleManageTabReset() }
        .navigationTitle(L10n.t("管理来源", "Manage sources"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { HStack {
                    if !isReadOnly {
                        Button(isEditing ? "✓" : "−") {
                            withAnimation { isEditing.toggle() }
                        }
                        .font(.title3.weight(.semibold))
                        Button(action: { showAdd = true }) { Image(systemName: "plus") }
                    }
                } } }
        .sheet(isPresented: $showAdd) { AddRepoSheet(viewModel: viewModel, parentID: parentID) }
        .sheet(isPresented: $showMoveSheet) { if let m = pendingMoveRepo { MoveRepoSheet(itemToMove: m, viewModel: viewModel) } }
        .alert("Rename Folder", isPresented: $showRenameAlert) { TextField("New Name", text: $renameText); Button("Cancel", role: .cancel) { pendingRenameRepo = nil }; Button("Save") { if let r = pendingRenameRepo { viewModel.renameRepo(id: r.id, newName: renameText) }; pendingRenameRepo = nil } }
        .confirmationDialog("Copy Options", isPresented: $showCopyAlert, titleVisibility: .visible) { Button("Copy All") { performCopy(all: true) }; Button("Only Enabled") { performCopy(all: false) }; Button("Cancel", role: .cancel) { pendingCopyRepo = nil } } message: { Text("This item contains disabled content.") }
        .onAppear { TabResetCenter.shared.activateSettingsSubpage(token: subpageToken, section: "secSources") }
        .onDisappear { TabResetCenter.shared.deactivateSettingsSubpage(token: subpageToken) }
    }

    private func handleManageTabReset() {
        guard TabResetCenter.shared.isSettingsSubpageTop(subpageToken) else { return }
        if scrollHandle.isScrolled() {
            scrollHandle.scrollToTop()
        } else {
            dismiss()
        }
    }
    func performCopy(all: Bool) {
        guard let repo = pendingCopyRepo else { return }; if copyMode == .json { if let s = viewModel.exportSingleRepoJSON(repo, onlyEnabled: !all) { UIPasteboard.general.string = s } } else { UIPasteboard.general.string = repo.allURLs(onlyEnabled: !all) }; pendingCopyRepo = nil
    }
}

struct MoveRepoSheet: View { let itemToMove: SavedRepo; @ObservedObject var viewModel: AppStoreViewModel; @Environment(\.dismiss) var dismiss; var body: some View { NavigationStack { List { Button { viewModel.moveRepo(id: itemToMove.id, toParentId: nil); dismiss() } label: { HStack { Image(systemName: "house.fill"); Text("Root") } }; Section("Folders") { ForEach(viewModel.getFolderTargets(excludingId: itemToMove.id)) { folder in Button { viewModel.moveRepo(id: itemToMove.id, toParentId: folder.id); dismiss() } label: { HStack { Image(systemName: "folder"); Text(folder.name) } } } } }.navigationTitle("Move to...").toolbar { Button("Cancel") { dismiss() } } } } }
struct AddRepoSheet: View {
    @ObservedObject var viewModel: AppStoreViewModel
    @EnvironmentObject private var dm: DownloadManager
    let parentID: String?
    @Environment(\.dismiss) var dismiss

    enum Target: String, CaseIterable, Identifiable {
        case library
        case sources
        case bindings
        case links
        var id: String { rawValue }

        var title: String {
            switch self {
            case .library: return L10n.t("我的仓库", "My repos")
            case .sources: return L10n.t("我的源文件", "My sources")
            case .bindings: return L10n.t("我的绑定", "My bindings")
            case .links: return L10n.t("我的外链", "My external links")
            }
        }
    }

    @State private var target: Target = .library
    @State private var textInput = ""
    @State private var linkTitle = ""
    @State private var linkURL = ""

    private var trimmedInput: String {
        textInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var saveDisabled: Bool {
        switch target {
        case .library:
            return trimmedInput.isEmpty
        case .sources:
            return trimmedInput.isEmpty
        case .bindings:
            return trimmedInput.isEmpty
        case .links:
            return linkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    GeometryReader { geo in
                        let widths = tabWidths(total: geo.size.width)
                        HStack(spacing: 2) {
                            ForEach(Target.allCases) { option in
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) { target = option }
                                } label: {
                                    Text(option.title)
                                        .font(.subheadline.weight(target == option ? .semibold : .regular))
                                        .foregroundColor(target == option ? .primary : .secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(width: widths[option] ?? 0, height: 32)
                                        .background(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .fill(target == option
                                                      ? Color(uiColor: .secondarySystemBackground)
                                                      : Color.clear)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(2)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color(uiColor: .tertiarySystemFill))
                        )
                    }
                    .frame(height: 36)
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                }

                switch target {
                case .library:
                    Section(header: Text(L10n.t("GitHub 仓库", "GitHub repos"))) {
                        TextEditor(text: $textInput).frame(height: 150).autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("Paste from Clipboard") {
                            if let s = UIPasteboard.general.string { textInput = s }
                        }
                    }
                    Section {
                        Text(L10n.t("每行一个仓库链接或 owner/repo，添加到「我的仓库」。",
                                    "One repo link or owner/repo per line; adds to My repos."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                case .sources:
                    Section(header: Text(L10n.t("源文件 URL（每行一个）", "Source URLs (one per line)"))) {
                        TextEditor(text: $textInput).frame(height: 150).autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button(L10n.t("从剪贴板粘贴", "Paste from Clipboard")) {
                            if let s = UIPasteboard.general.string { textInput = s }
                        }
                    }
                    Section {
                        Text(L10n.t("每行一个 AltStore 兼容源 JSON 的网址，添加到「我的源文件」。",
                                    "One AltStore-compatible source URL per line; adds to My sources."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                case .bindings:
                    Section(header: Text(L10n.t("绑定 JSON", "Bindings JSON"))) {
                        TextEditor(text: $textInput).frame(height: 180).autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("Paste from Clipboard") {
                            if let s = UIPasteboard.general.string { textInput = s }
                        }
                    }
                    Section {
                        Text(L10n.t("按 bundle ID 覆盖现有绑定，保留状态与置信度。",
                                    "Overwrites existing bindings by bundle ID, keeping state and confidence."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                case .links:
                    Section(header: Text(L10n.t("添加外链", "Add link"))) {
                        TextField(L10n.t("名称（可留空）", "Name (optional)"), text: $linkTitle)
                        TextField("https://example.com/app.ipa", text: $linkURL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                    }
                    Section {
                        Text(L10n.t("输入外链即可添加，不需要 bundle ID；会出现在下载管理 › 外链收藏，以及设置 › 管理来源 › 我的外链。",
                                    "Enter any link to add it (no bundle ID needed); it shows up under Downloads › Saved links and Settings › Manage sources › My external links."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("Add")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save()
                        dismiss()
                    }
                    .disabled(saveDisabled)
                }
            }
        }
    }

    private func tabWidths(total: CGFloat) -> [Target: CGFloat] {
        let count = CGFloat(Target.allCases.count)
        let spacing: CGFloat = 2
        let available = max(0, total - spacing * (count - 1))
        let font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        var natural: [Target: CGFloat] = [:]
        for option in Target.allCases {
            let measured = (option.title as NSString).size(withAttributes: [.font: font]).width
            natural[option] = measured + 20
        }
        let selectedNatural = min(natural[target] ?? 60, available * 0.58)
        let remaining = max(0, available - selectedNatural)
        let each = remaining / max(1, count - 1)
        var widths: [Target: CGFloat] = [target: selectedNatural]
        for option in Target.allCases where option != target {
            widths[option] = each
        }
        return widths
    }

    private func save() {
        switch target {
        case .library:
            for line in textInput.components(separatedBy: .newlines) {
                let item = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !item.isEmpty, let ref = GitHubLink.parseLoose(item) else { continue }
                RepoLibraryStore.shared.addMine(RepoRecord(fullName: "\(ref.owner)/\(ref.repo)",
                                                            name: ref.repo,
                                                            owner: ref.owner,
                                                            avatarURL: nil,
                                                            description: nil,
                                                            stars: 0,
                                                            topics: nil))
            }
        case .sources:
            let lines = textInput.components(separatedBy: .newlines)
            for line in lines {
                let item = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !item.isEmpty {
                    let fixed = (!item.lowercased().hasPrefix("http") ? "https://" + item : item)
                    if let u = URL(string: fixed) { viewModel.addRepo(url: u, parentID: parentID) }
                }
            }
        case .bindings:
            GitHubSourceCenter.shared.importBindingsJSON(textInput)
        case .links:
            var url = linkURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !url.isEmpty, !url.lowercased().hasPrefix("http") { url = "https://" + url }
            URLBookmarkStore.shared.add(title: linkTitle, urlString: url)
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable { let activityItems: [Any]; func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: activityItems, applicationActivities: nil) }; func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {} }


// MARK: - Data restore

enum RestoreKind: String, Identifiable {
    case repos
    case sources
    case bindings
    case links

    var id: String { rawValue }

    var fileName: String {
        switch self {
        case .repos: return "livebox-repos.json"
        case .sources: return "livebox-sources.json"
        case .bindings: return "livebox-bindings.json"
        case .links: return "livebox-external-links.json"
        }
    }

    var placeholder: String {
        switch self {
        case .repos: return L10n.t("粘贴我的仓库 JSON，或每行一个仓库链接 / owner/repo",
                                   "Paste My Repos JSON, or one repo link / owner/repo per line")
        case .sources: return L10n.t("粘贴源 JSON，或一行一个 URL", "Paste source JSON, or one URL per line")
        case .bindings: return L10n.t("粘贴绑定的 JSON", "Paste the bindings JSON")
        case .links: return L10n.t("粘贴外链收藏 JSON（兼容旧的「我的外链」JSON），或每行一个 URL",
                                   "Paste saved-links JSON (legacy external-link JSON is accepted), or one URL per line")
        }
    }

    var footnote: String {
        switch self {
        case .repos:
            return L10n.t("支持 JSON 与逐行仓库链接；按仓库全名合并，不删除现有仓库与标签。",
                          "Accepts JSON or one repo link per line; merged by full name, existing repos and tags are kept.")
        case .sources:
            return L10n.t("按 URL 去重合并，不删除现有源；本地 feed 源与无效条目会被跳过。",
                          "Merge by URL, never delete existing sources; local feed files and invalid entries are skipped.")
        case .bindings:
            return L10n.t("按 bundle ID 覆盖，保留状态与置信度。",
                          "Overwrite by bundle ID, keeping state and confidence.")
        case .links:
            return L10n.t("支持 JSON 与逐行 URL；按 URL 合并收藏，兼容旧的「我的外链」JSON。",
                          "Accepts JSON or one URL per line; merged into saved links by URL, legacy external-link JSON is accepted.")
        }
    }
}

struct RestoreImportSheet: View {
    let kind: RestoreKind
    @ObservedObject var viewModel: AppStoreViewModel
    @ObservedObject var center: GitHubSourceCenter
    @ObservedObject var bookmarkStore: URLBookmarkStore

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var showFileImporter = false
    @State private var resultText = ""
    @State private var showResult = false
    @State private var succeeded = false

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text(kind.placeholder)) {
                    TextEditor(text: $text)
                        .frame(minHeight: 180)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    HStack {
                        Button(L10n.t("从剪贴板粘贴", "Paste from clipboard")) {
                            if let value = UIPasteboard.general.string { text = value }
                        }
                        Spacer()
                        Button(L10n.t("从文件导入", "Import from file")) { showFileImporter = true }
                    }
                }
                Section {
                    Text(kind.footnote)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle(L10n.t("导入 · 数据还原", "Import · Data restore"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("导入", "Import")) { performImport() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.json, .plainText]) { result in
                guard case .success(let url) = result else { return }
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), let value = String(data: data, encoding: .utf8) {
                    text = value
                }
            }
            .alert(L10n.t("导入结果", "Import result"), isPresented: $showResult) {
                Button(L10n.t("知道了", "OK"), role: .cancel) {
                    if succeeded { dismiss() }
                }
            } message: {
                Text(resultText)
            }
        }
    }

    private func performImport() {
        let summary: RestoreSummary
        switch kind {
        case .repos: summary = RepoLibraryStore.shared.importJSON(text)
        case .sources: summary = viewModel.importReposMerging(text)
        case .bindings: summary = center.importBindingsJSON(text)
        case .links: summary = URLBookmarkStore.shared.importJSON(text)
        }
        succeeded = summary.added > 0 || summary.replaced > 0
        var parts = [
            "\(L10n.t("新增", "Added")) \(summary.added)",
            "\(L10n.t("覆盖", "Replaced")) \(summary.replaced)",
            "\(L10n.t("跳过", "Skipped")) \(summary.skipped)"
        ]
        if let note = summary.note { parts.append(note) }
        resultText = parts.joined(separator: " · ")
        showResult = true
    }
}

// MARK: - GitHub Source Confirmation

struct SourceConfirmationSheet: View {
    /// nil = every candidate ("Bind All"); otherwise only the tapped app's candidate.
    let bundleIDFilter: String?
    /// Candidates for apps that already belong to a store source must never appear here.
    let allowedBundleIDs: Set<String>?
    @ObservedObject var center = GitHubSourceCenter.shared
    @Environment(\.dismiss) private var dismiss

    init(bundleIDFilter: String? = nil, allowedBundleIDs: Set<String>? = nil) {
        self.bundleIDFilter = bundleIDFilter
        self.allowedBundleIDs = allowedBundleIDs
    }

    private var items: [SourceCandidate] {
        var list = center.candidates
        if let filter = bundleIDFilter {
            list = list.filter { $0.bundleID == filter }
        }
        if let allowed = allowedBundleIDs {
            list = list.filter { allowed.contains($0.bundleID) }
        }
        return list
    }
    
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(L10n.t("确认后会把这个仓库与 App 永久绑定，之后只按它检查更新。来源：下载记录 › 我的源文件 › GitHub 搜索。",
                                "Confirming binds this repository to the app permanently; updates are then checked against it only. Found via download history > your sources > GitHub search."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                ForEach(items) { candidate in
                    SourceCandidateRow(candidate: candidate)
                }
            }
            .navigationTitle(L10n.t("确认是否绑定", "Confirm Binding"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay {
                if items.isEmpty {
                    ContentUnavailableView("No pending sources", systemImage: "checkmark.seal", description: Text("Go back to the Apps tab and tap Check Updates to scan again."))
                }
            }
        }
    }
}

struct SourceCandidateRow: View {
    let candidate: SourceCandidate
    @ObservedObject var center = GitHubSourceCenter.shared
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if let iconURL = candidate.iconURL,
                   let data = try? Data(contentsOf: iconURL),
                   let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .frame(width: 44, height: 44)
                        .cornerRadius(10)
                } else {
                    Image(systemName: "app.fill")
                        .resizable()
                        .frame(width: 44, height: 44)
                        .foregroundColor(.gray)
                        .cornerRadius(10)
                }
                
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.appName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(candidate.bundleID)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                
                Spacer()
                
                Text(candidate.confidence.label)
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(candidate.confidence.isExact ? Color.blue.opacity(0.15) : Color.orange.opacity(0.15))
                    .foregroundColor(candidate.confidence.isExact ? Color.blue : Color.orange)
                    .clipShape(Capsule())
            }
            
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.ref.webURL)
                    .font(.caption)
                    .foregroundColor(.blue)
                    .lineLimit(1)
                if let version = candidate.latestVersion {
                    Text(candidate.latestIsPrerelease
                         ? L10n.t("最新 v\(version) · 预发行版", "Latest v\(version) · pre-release")
                         : L10n.t("最新 v\(version)", "Latest v\(version)"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    Text("No .ipa asset found")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                if let assetName = candidate.latestAssetName {
                    Text(assetName)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            
            HStack(spacing: 10) {
                Button {
                    Task { await center.confirm(candidate.bundleID) }
                } label: {
                    Text("Confirm").font(.caption.bold())
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                
                Button {
                    center.ignore(candidate.bundleID)
                } label: {
                    Text("Ignore").font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                
                Button {
                    if let url = URL(string: candidate.ref.webURL) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Text("Open").font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Manual Source Binding

struct ManualSourceSheet: View {
    let app: LocalApp
    @ObservedObject var viewModel: AppStoreViewModel
    @EnvironmentObject private var downloadManager: DownloadManager

    /// Release date shown next to the preview (local time).
    static let previewDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
    @ObservedObject var center = GitHubSourceCenter.shared
    @Environment(\.dismiss) private var dismiss
    @State private var link: String = ""
    @State private var preview: SourcePreview? = nil
    @State private var isPreviewing = false
    @State private var previewError: String = ""
    @State private var lastSlug: String = ""
    private var parsedRef: GitHubSourceRef? {
        GitHubLink.parseLoose(link)
    }
    
    var body: some View {
        NavigationStack {
            Form {
                    Section {
                        TextField("https://github.com/owner/repo", text: $link)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)

                        if let ref = parsedRef {
                            Text(L10n.t("已识别 \(ref.slug)", "Detected \(ref.slug)"))
                                .font(.caption)
                                .foregroundColor(.green)
                        } else if !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Unrecognised repository. Paste a github.com/owner/repo link, a release link, or owner/repo.")
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                    }

                    Section(header: Text("Preview")) {
                        if isPreviewing {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Checking…")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        } else if !previewError.isEmpty {
                            Text(previewError)
                                .font(.caption)
                                .foregroundColor(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if let preview {
                            Text(preview.isPrerelease
                                 ? L10n.t("最新 v\(preview.version) · 预发行版", "Latest v\(preview.version) · pre-release")
                                 : L10n.t("最新 v\(preview.version)", "Latest v\(preview.version)"))
                                .font(.subheadline)
                            if let assetName = preview.assetName {
                                Text(assetName)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            if let published = preview.publishedAt {
                                Text(Self.previewDate.string(from: published))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        } else {
                            Text("Paste a link to preview")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Section {
                        Text(L10n.t("\(app.name) 的更新将只检查这个 GitHub 仓库，之后不会再询问。",
                                    "Updates for \(app.name) will only be checked against this GitHub repository, and you won't be asked again."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
            }
            .navigationTitle(L10n.t("手动绑定", "Manual binding"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Bind") {
                        guard let ref = parsedRef else { return }
                        Task {
                            await center.bindManually(bundleID: app.bundleID, ref: ref)
                            dismiss()
                        }
                    }
                    .disabled(parsedRef == nil)
                }
            }
            .onChange(of: link) { _ in
                let slug = parsedRef?.slug ?? ""
                if slug != lastSlug {
                    lastSlug = slug
                    Task { await refreshPreview() }
                }
            }
        }
    }

    func refreshPreview() async {
        guard let ref = parsedRef else {
            preview = nil
            previewError = ""
            return
        }
        isPreviewing = true
        switch await center.previewSource(ref, appName: app.name) {
        case .ok(let value):
            preview = value
            previewError = ""
        case .noAsset:
            preview = nil
            previewError = L10n.t("这个仓库的 Release 里没有 .ipa 资产（可能只有 zip / apk）",
                                  "This repository has no .ipa asset in its releases")
        case .failed(let message):
            preview = nil
            previewError = L10n.t("请求 GitHub 失败：\(message)。可以在设置里填只读 token，或稍后重试。",
                                  "GitHub request failed: \(message). Add a read-only token in Settings, or retry later.")
        }
        isPreviewing = false
    }
}

// MARK: - Data restore

/// Which folder the Downloads tab is listing.
enum FileScope: Hashable {
    case downloads
    case latest
    case current
    case snapshots
}

@MainActor
final class TabResetCenter: ObservableObject {
    static let shared = TabResetCenter()
    /// Incremented once per re-tap of the currently selected tab. Debounced because TabView can
    /// invoke the selection binding more than once for a single tap.
    @Published private(set) var tick: [Int: Int] = [:]
    /// Number of pushed Settings subpages (Manage sources / Recent log / Licenses).
    @Published private(set) var settingsSubpageDepth: Int = 0
    /// Section row the Settings list should scroll back to after the last subpage is popped.
    @Published var settingsReturnSection: String? = nil
    /// Token of the topmost pushed Settings subpage; only that view handles the tab tick.
    private(set) var settingsTopToken: UUID? = nil
    /// Filled by My Apps long-press "search" actions; consumed by the Repos tab.
    @Published var repoSearchRequest: RepoSearchRequest? = nil
    private var lastRequest: [Int: Date] = [:]

    private init() {}

    func requestReset(tab: Int) {
        let now = Date()
        if let last = lastRequest[tab], now.timeIntervalSince(last) < 0.35 { return }
        lastRequest[tab] = now
        tick[tab, default: 0] += 1
    }

    func activateSettingsSubpage(token: UUID, section: String) {
        if settingsSubpageDepth == 0 { settingsReturnSection = section }
        settingsSubpageDepth += 1
        settingsTopToken = token
    }

    func deactivateSettingsSubpage(token: UUID) {
        settingsSubpageDepth = max(0, settingsSubpageDepth - 1)
        if settingsTopToken == token { settingsTopToken = nil }
    }

    func isSettingsSubpageTop(_ token: UUID) -> Bool { settingsTopToken == token }

    func requestRepoSearch(appName: String) {
        repoSearchRequest = RepoSearchRequest(appName: appName)
    }
}

struct RepoSearchRequest: Equatable {
    let id = UUID()
    let appName: String
}

/// Marks a list as scrolled when its content is actually away from the top, so a tab re-tap only
/// spends a step on scroll-to-top when there is something to scroll back.
struct VerticalScrollTracker: ViewModifier {
    @Binding var scrolled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top > 4
                } action: { _, isScrolled in
                    scrolled = isScrolled
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 15)
                        .onEnded { value in
                            if abs(value.translation.height) > 20,
                               abs(value.translation.height) > abs(value.translation.width) {
                                scrolled = true
                            }
                        }
                )
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 15)
                    .onEnded { value in
                        if abs(value.translation.height) > 20,
                           abs(value.translation.height) > abs(value.translation.width) {
                            scrolled = true
                        }
                    }
            )
        }
    }
}

extension View {
    func trackVerticalScroll(_ scrolled: Binding<Bool>) -> some View {
        modifier(VerticalScrollTracker(scrolled: scrolled))
    }
}

// MARK: - List scroll handle

/// Reads/writes the underlying UIScrollView of a SwiftUI List/ScrollView so tab-reset can
/// accurately tell whether the list is scrolled and scroll it to the real top (including section
/// headers), without adding placeholder rows that shift the content down.
@MainActor
final class ListScrollHandle: ObservableObject {
    weak var scrollView: UIScrollView?

    func isScrolled() -> Bool {
        guard let sv = scrollView else { return false }
        return sv.contentOffset.y + sv.adjustedContentInset.top > 4
    }

    func scrollToTop() {
        guard let sv = scrollView else { return }
        let top = CGPoint(x: -sv.adjustedContentInset.left, y: -sv.adjustedContentInset.top)
        sv.setContentOffset(top, animated: true)
    }
}

struct ListScrollProbe: UIViewRepresentable {
    let handle: ListScrollHandle

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.handle = handle
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.handle = handle
        uiView.resolveScrollView()
    }

    final class ProbeView: UIView {
        weak var handle: ListScrollHandle?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            resolveScrollView()
            // The hosting scroll view may be attached a moment after the probe gets a window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.resolveScrollView()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            resolveScrollView()
        }

        func resolveScrollView() {
            // The probe lives inside a row / scroll content, so its nearest UIScrollView ancestor
            // is exactly the list it belongs to - no guessing across the window.
            var ancestor: UIView? = superview
            while let current = ancestor {
                if let sv = current as? UIScrollView {
                    handle?.scrollView = sv
                    return
                }
                ancestor = current.superview
            }
        }
    }
}
