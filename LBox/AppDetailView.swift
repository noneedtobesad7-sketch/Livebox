import SwiftUI

struct AppDetailView: View {
    let app: AppItem
    @ObservedObject var viewModel: AppStoreViewModel
    @EnvironmentObject var downloadManager: DownloadManager
    @State private var showSetupNeeded = false
    
    // Helper to extract versions cleanly and avoid compiler confusion in ViewBuilder
    private var versionHistory: [AppItem] {
        return viewModel.getVersions(for: app)
    }
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection
                Divider().padding(.horizontal)
                if !app.screenshotURLs.isEmpty {
                    screenshotsSection
                    Divider().padding(.horizontal)
                }
                aboutSection
                Divider().padding(.horizontal)
                versionsSection
                    .padding(.bottom, 40)
            }
            .padding(.top)
        }
        .navigationBarTitleDisplayMode(.inline)
        .alert("Setup Required", isPresented: $showSetupNeeded) {
            Button("Open LiveContainer") {
                if let url = URL(string: "livecontainer://livecontainer-launch?bundle-name=\(downloadManager.getInstalledAppName(bundleID: app.bundleIdentifier) ?? "Unknown")") { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This app has not been configured yet. Please open LiveContainer, then find and run this app once to generate the configuration.")
        }
    }
    
    var headerSection: some View {
        HStack(alignment: .top, spacing: 16) {
            AsyncImage(url: URL(string: app.iconURL ?? "")) { phase in
                if let image = phase.image {
                    image.resizable()
                } else if phase.error != nil {
                    Color.gray
                } else {
                    Color.gray.opacity(0.3)
                }
            }
            .frame(width: 100, height: 100)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(radius: 2)
            
            VStack(alignment: .leading, spacing: 6) {
                Text(app.name)
                    .font(.title2)
                    .fontWeight(.bold)
                
                Text(app.bundleIdentifier)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                
                HStack(spacing: 4) {
                    Text("v\(app.version)")
                    if let size = app.size {
                        Text("•")
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
                
                if let repo = app.sourceRepoName {
                     Text(repo)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.1))
                        .foregroundColor(.blue)
                        .cornerRadius(4)
                }
                
                HStack(spacing: 12) {
                    DownloadButton(app: app)
                    
                    if downloadManager.isAppInstalled(bundleID: app.bundleIdentifier) {
                        Button {
                            launchApp(bundleID: app.bundleIdentifier)
                        } label: {
                            Text(L10n.t("启动", "Open"))
                                .font(.headline.bold())
                                .foregroundColor(.white)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 6)
                                .background(Color.blue)
                                .clipShape(Capsule())
                        }
                    }
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .padding(.horizontal)
    }
    
    // ... [screenshotsSection, aboutSection, versionsSection unchanged] ...
    var screenshotsSection: some View {
        VStack(alignment: .leading) {
            Text("Preview")
                .font(.headline)
                .padding(.horizontal)
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(app.screenshotURLs, id: \.self) { urlString in
                        AsyncImage(url: URL(string: urlString)) { phase in
                            if let image = phase.image {
                                image.resizable()
                                    .aspectRatio(contentMode: .fit)
                            } else {
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color.gray.opacity(0.1))
                                    .frame(width: 200, height: 350)
                            }
                        }
                        .frame(height: 350)
                        .cornerRadius(12)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
    
    var aboutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("About")
                .font(.headline)
            Text(app.localizedDescription ?? "No description available.")
                .font(.body)
                .foregroundColor(.primary)
        }
        .padding(.horizontal)
    }
    
    var versionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Version History")
                .font(.headline)
                .padding(.horizontal)
            
            ForEach(versionHistory) { versionApp in
                VersionRow(app: versionApp)
            }
        }
    }
    
    // Launch Logic
    func launchApp(bundleID: String) {
        if let installedApp = downloadManager.installedApps.first(where: { $0.bundleID == bundleID }) {
            if downloadManager.hasLCAppInfo(bundleID: bundleID) {
                let folderName = installedApp.url.lastPathComponent
                let urlString = "livecontainer://livecontainer-launch?bundle-name=\(folderName)"
                if let url = URL(string: urlString) {
                    UIApplication.shared.open(url)
                }
            } else {
                showSetupNeeded = true
            }
        }
    }
}

// Separate row for versions (Unchanged)
struct VersionRow: View {
    let app: AppItem
    @EnvironmentObject var downloadManager: DownloadManager
    
    var isInstalledVersion: Bool {
        guard let current = downloadManager.getInstalledVersion(bundleID: app.bundleIdentifier) else { return false }
        return current == app.version
    }
    
    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading) {
                HStack {
                    Text("Version \(app.version)")
                        .fontWeight(.semibold)
                    
                    if let repo = app.sourceRepoName {
                        Text(repo)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 4)
                            .background(Color.gray.opacity(0.1))
                            .cornerRadius(4)
                    }
                    
                    if isInstalledVersion {
                        Text("Current")
                            .font(.caption2.bold())
                            .foregroundColor(.green)
                            .padding(.horizontal, 4)
                            .background(Color.green.opacity(0.1))
                            .cornerRadius(4)
                    }
                }
                
                HStack(spacing: 4) {
                    Text(VersionDate.display(app.versionDate))
                    
                    if let size = app.size {
                        Text("•")
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            Spacer()
            DownloadButton(app: app, compact: true)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
        .padding(.horizontal)
    }
}

// ... [FileShareSheet, DownloadButton Unchanged] ...

struct DownloadButton: View {
    let app: AppItem
    var compact: Bool = false
    @EnvironmentObject var downloadManager: DownloadManager
    @State private var showMultitaskGuide = false
    @State private var installProblem: String? = nil

    var body: some View {
        let downloadURL = URL(string: app.downloadURL)
        let installedVersion = downloadManager.getInstalledVersion(bundleID: app.bundleIdentifier)
        let localURL = downloadURL.flatMap { downloadManager.getLocalFile(for: $0) }
        let localVersion = localURL.flatMap { IPAValidation.shortVersion(in: $0) }
        let installedDate = downloadManager.installedApps
            .first { $0.bundleID == app.bundleIdentifier }
            .flatMap { downloadManager.installDate(for: $0) }
        let releaseDate = app.versionDate.flatMap { ISO8601DateFormatter().date(from: $0) }
        // Numeric versions compare by version; rolling tags ("nightly") compare by release date.
        // Body is a ViewBuilder: keep this an expression, not an if/else statement.
        let hasNewer: Bool = {
            if VersionText.isNumeric(app.version) {
                return installedVersion.map { VersionText.isNewer(app.version, than: $0) } ?? false
            }
            return releaseDate.map { $0 > (installedDate ?? .distantPast).addingTimeInterval(60) } ?? false
        }()
        // A freshly downloaded copy is installable even when the package version never changes
        // (rolling tags): compare the file date against the installed build instead.
        let localDate = localURL.flatMap {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        let localLooksNewer = localDate.map {
            $0 > (installedDate ?? .distantPast).addingTimeInterval(60)
        } ?? false
        let pendingInstall = localURL != nil
            && (installedVersion == nil || localVersion != installedVersion || hasNewer || localLooksNewer)
        let status = downloadURL.flatMap { downloadManager.getStatus(for: $0) }

        HStack(spacing: 10) {
            if let url = downloadURL, case .downloading(let progress, _, _) = status {
                Button { downloadManager.pauseDownload(url: url) } label: {
                    ZStack {
                        Circle().stroke(lineWidth: 3).opacity(0.2).foregroundColor(.blue)
                        Circle().trim(from: 0.0, to: CGFloat(max(0.01, progress)))
                            .stroke(style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                            .foregroundColor(.blue).rotationEffect(Angle(degrees: 270.0)).animation(.linear, value: progress)
                        Image(systemName: "pause.fill").font(.system(size: compact ? 10 : 14)).foregroundColor(.blue)
                    }
                    .frame(width: compact ? 28 : 32, height: compact ? 28 : 32)
                }
            } else if let url = downloadURL, case .paused = status {
                Button { downloadManager.resumeDownload(url: url) } label: {
                    ZStack {
                        Circle().stroke(lineWidth: 3).opacity(0.2).foregroundColor(.blue)
                        Image(systemName: "play.fill").font(.system(size: compact ? 10 : 14)).foregroundColor(.blue)
                    }
                    .frame(width: compact ? 28 : 32, height: compact ? 28 : 32)
                }
            } else if pendingInstall, let localURL {
                installButton(localURL)
            } else if hasNewer, let url = downloadURL {
                downloadButton(title: L10n.t("更新", "Update"), url: url)
            } else if installedVersion != nil {
                Text(L10n.t("最新", "Latest"))
                    .font(compact ? .caption.bold() : .headline.bold())
                    .foregroundColor(.secondary)
                    .padding(.horizontal, compact ? 12 : 20)
                    .padding(.vertical, 6)
                    .background(Color.gray.opacity(0.15))
                    .clipShape(Capsule())
            } else if let url = downloadURL {
                downloadButton(title: L10n.t("获取", "Get"), url: url)
            }

        }
        .alert(Text(L10n.t("需要以多任务模式启动", "Multitask required")), isPresented: $showMultitaskGuide) {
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
    }

    @ViewBuilder
    private func installButton(_ localURL: URL) -> some View {
        Button {
            guard LCEnvironment.canInstallInPlace else { showMultitaskGuide = true; return }
            if let problem = IPAValidation.problem(with: localURL) { installProblem = problem; return }
            Task {
                let before = downloadManager.installedApps
                    .first { $0.bundleID == app.bundleIdentifier }
                    .flatMap { downloadManager.installDate(for: $0) }
                let handedOff = await downloadManager.handOffToLiveContainer(localURL)
                if handedOff {
                    let publishedAt = app.versionDate.flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
                    downloadManager.watchInstalledVersion(for: app.bundleIdentifier, from: nil) {
                        downloadManager.confirmInstallIfChanged(bundleID: app.bundleIdentifier,
                                                                since: before,
                                                                publishedAt: publishedAt)
                    }
                }
            }
        } label: {
            Text(L10n.t("安装", "Install"))
                .font(compact ? .caption.bold() : .headline.bold())
                .foregroundColor(.white)
                .padding(.horizontal, compact ? 12 : 20)
                .padding(.vertical, 6)
                .background(Color.blue)
                .clipShape(Capsule())
        }
    }

    @ViewBuilder
    private func downloadButton(title: String, url: URL) -> some View {
        Button { downloadManager.startDownload(url: url) } label: {
            Text(title)
                .font(compact ? .caption.bold() : .headline.bold())
                .foregroundColor(.blue)
                .padding(.horizontal, compact ? 12 : 20)
                .padding(.vertical, 6)
                .background(Color.blue.opacity(0.15))
                .clipShape(Capsule())
        }
    }


    func prepareFileForShare(_ url: URL) -> URL {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempFile = tempDir.appendingPathComponent(url.lastPathComponent)
        try? fileManager.removeItem(at: tempFile)
        try? fileManager.copyItem(at: url, to: tempFile)
        return tempFile
    }
}



/// Turns the API's ISO timestamp into something readable ("11-28 09:41").
enum VersionDate {
    static func display(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return L10n.t("未知日期", "Unknown date") }
        let iso = ISO8601DateFormatter()
        var date = iso.date(from: raw)
        if date == nil {
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = iso.date(from: raw)
        }
        guard let date else { return raw }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
