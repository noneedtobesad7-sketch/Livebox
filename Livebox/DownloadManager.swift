import Foundation
import SwiftUI
import Combine
import UserNotifications
#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

// Make Equatable for UI comparisons
enum DownloadStatus: Equatable {
    case downloading(progress: Double, written: Int64, total: Int64)
    case paused
    case waitingForConnection
    case none
}

enum InstallAction {
    case installSeparate
    case updateExisting
    case cancel
}

/// One entry of the download history shown in the Downloads tab.
struct DownloadRecord: Codable, Identifiable, Sendable {
    enum State: String, Codable, Sendable {
        case finished
        case failed
        case cancelled
    }

    let id: String
    var url: String
    var fileName: String
    var state: State
    var date: Date
    var bytes: Int64
    var message: String?
}

struct PendingInstallation: Identifiable {
    let id = UUID()
    let appName: String
    let bundleID: String
    let tempPayloadURL: URL 
    let extractedAppURL: URL 
    let sourceArchiveURL: URL 
    let existingApp: LocalApp? 
}

struct AppBackup: Codable, Identifiable, Sendable {
    var id: String { bundleID }
    let bundleID: String
    let appName: String
    let version: String?
    let backupPath: String 
    let originalInstallPath: String 
    let date: Date
    let hadLCAppInfo: Bool 
}

/// One entry of a batch update run.
struct BatchUpdateTarget: Identifiable, Hashable {
    var id: String { bundleID + "|" + downloadURL }
    let name: String
    let bundleID: String
    let downloadURL: String
    let isPrerelease: Bool
}

/// Re-attaches the LiveContainer data pointer of a previous install to the freshly deployed bundle.
///
/// LiveContainer keeps an app's per-app data in `Data/Application/<folderName>` and records the
/// folder name in `LCAppInfo.plist` *inside the .app folder*. A plain bundle replacement drops
/// that plist, so the next launch makes LiveContainer believe it is a brand new app and create an
/// empty container - which is what looked like "the update wiped my data".
///
/// Only `LCContainers` / `LCDataUUID` are carried over. Every other key describes how the
/// *previous* binary was prepared (`LCPatchRevision`, `dontSign`, `is32bit` ...). Copying those
/// makes LiveContainer believe the new binary is already patched, so it skips the patch step and
/// tries to dlopen a raw MH_EXECUTE - which fails with "cannot dlopen a main executable".
/// `LCDataMigration` reconciles the data on disk if LiveContainer ignores this plist anyway.
func migrateLCAppInfo(from oldAppURL: URL, to newAppURL: URL) -> Bool {
    let fm = FileManager.default
    let oldInfoURL = oldAppURL.appendingPathComponent("LCAppInfo.plist")
    let newInfoURL = newAppURL.appendingPathComponent("LCAppInfo.plist")

    guard fm.fileExists(atPath: oldInfoURL.path),
          let oldData = try? Data(contentsOf: oldInfoURL),
          let oldPlist = try? PropertyListSerialization.propertyList(from: oldData, format: nil) as? [String: Any],
          let containers = oldPlist["LCContainers"] as? [[String: Any]],
          !containers.isEmpty else {
        return false
    }

    var payload: [String: Any] = ["LCContainers": containers]
    if let dataUUID = oldPlist["LCDataUUID"] {
        payload["LCDataUUID"] = dataUUID
    }

    guard let patched = try? PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0) else {
        return false
    }
    do {
        try patched.write(to: newInfoURL, options: .atomic)
        print("MigrateLCAppInfo: attached \(containers.count) container(s) to \(newAppURL.lastPathComponent)")
        return true
    } catch {
        print("MigrateLCAppInfo failed: \(error)")
        return false
    }
}

@MainActor
class DownloadManager: NSObject, ObservableObject {
    @Published var activeDownloads: [URL: Double] = [:]
    @Published var pausedDownloads: Set<URL> = []
    
    // Files in the Download Folder
    @Published var fileList: [URL] = []
    
    // Installed Apps in the Apps Folder
    @Published var installedApps: [LocalApp] = []
    
    // Files currently being extracted
    @Published var extractingFiles: Set<URL> = []
    
    /// Single user picked root. Downloads live in `<root>/ipa_downloads`, backups in
    /// `<root>/ipa_backups`.
    @Published var customRootFolder: URL? = nil
    @Published var customLiveContainerFolder: URL? = nil 

    var customDownloadFolder: URL? {
        customRootFolder.map { $0.appendingPathComponent("ipa_downloads", isDirectory: true) }
    }

    var customBackupFolder: URL? {
        customRootFolder.map { $0.appendingPathComponent("ipa_backups", isDirectory: true) }
    }
    // Pending Installation (Collision)
    @Published var pendingInstallation: PendingInstallation? = nil
    
    // Backups waiting for the "launch once, then verify" flow
    @Published var pendingBackups: [AppBackup] = []
    // Backups kept after a successful update (no prompting, rollback only)
    @Published var retainedBackups: [AppBackup] = []
    
    /// Kept for source compatibility with the old update flow; the 2.0 install path always keeps
    /// the snapshot produced by UpdateBackup, when that switch is on.
    @Published var keepAppBackups: Bool = true
    
    // Changed to Published for reactive UI updates
    @Published var isAutoUnzipEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutoUnzipEnabled, forKey: "kAutoUnzipEnabled")
        }
    }
    
    /// Hand downloaded .ipa files to LiveContainer's own installer instead of unzipping them
    /// into Applications/ ourselves.
    ///
    /// Only LiveContainer can patch a guest app so that dyld accepts it; a bundle that is just
    /// dropped into Applications/ is never patched and fails on launch with
    /// "cannot dlopen a main executable". LiveContainer accepts a file URL through
    /// `livecontainer://install?url=` (same thing its share extension does).
    @Published var installViaLiveContainer: Bool = true {
        didSet {
            UserDefaults.standard.set(installViaLiveContainer, forKey: "kInstallViaLiveContainer")
        }
    }
    
    /// True while LiveContainer is installing the .ipa we just handed over; the batch queue
    /// resumes when the user comes back to this app.
    @Published var isWaitingForExternalInstall: Bool = false
    
    /// Path of the .ipa currently parked in LiveContainer; removed once we are back.
    private var lastHandOffPath: String?
    
    // Keep a copy of the newest downloaded .ipa next to the downloads
    /// How many archived installers to keep per app (1-3).
    @Published var keepLatestIPACount: Int = 1 {
        didSet { UserDefaults.standard.set(keepLatestIPACount, forKey: "kKeepLatestIPACount") }
    }

    /// Copy the *currently installed* version's .ipa into the backup folder before an update.
    @Published var backupIPABeforeUpdate: Bool = false {
        didSet { UserDefaults.standard.set(backupIPABeforeUpdate, forKey: "kBackupIPABeforeUpdate") }
    }

    @Published var backupIPACount: Int = 1 {
        didSet { UserDefaults.standard.set(backupIPACount, forKey: "kBackupIPACount") }
    }

    /// Snapshot the whole build (.app + data container) before an update.
    @Published var fullSnapshotBeforeUpdate: Bool = false {
        didSet { UserDefaults.standard.set(fullSnapshotBeforeUpdate, forKey: "kBackupFullSnapshot") }
    }

    @Published var snapshotCount: Int = 1 {
        didSet { UserDefaults.standard.set(snapshotCount, forKey: "kSnapshotCount") }
    }

    @Published var isAutoArchivingIPAs: Bool = true {
        didSet {
            UserDefaults.standard.set(isAutoArchivingIPAs, forKey: "kAutoArchivingIPAs")
        }
    }
    
    // Batch update state
    @Published var isBatchUpdating: Bool = false
    @Published var batchRemainingTargets: [BatchUpdateTarget] = []
    @Published var batchTotalCount: Int = 0
    @Published var batchCurrentName: String = ""
    
    /// Download URLs that belong to a pre-release asset, so the archive can label them.
    private var prereleaseDownloadURLs: Set<String> = []
    
    /// Local .ipa path -> the remote URL it was downloaded from in this session.
    /// Needed because `extractApp` only sees a file:// URL, which carries no repository info.
    private var remoteURLsByLocalPath: [String: String] = [:]
    
    @Published var downloadStates: [URL: DownloadStatus] = [:]

    /// Finished / failed / cancelled downloads, newest first (persisted, capped at 100).
    @Published var downloadHistory: [DownloadRecord] = []

    /// Total size of the files sitting in the download folder (shown in Settings).
    @Published var downloadsSizeBytes: Int64 = 0
    /// Same for the backup folder.
    @Published var backupsSizeBytes: Int64 = 0
    @Published var snapshotsSizeBytes: Int64 = 0
    /// Files shown in the Downloads tab (split by folder so "clear" can be scoped).
    @Published var downloadFiles: [URL] = []
    @Published var backupFiles: [URL] = []
    
    private var urlSession: URLSession!
    private var tasks: [URL: URLSessionDownloadTask] = [:]
    private var resumeDataMap: [URL: Data] = [:]
    var backgroundCompletionHandler: (() -> Void)?
    
    private let kCustomDownloadFolderKey = "kCustomDownloadFolderBookmark"
    private let kCustomLiveContainerFolderKey = "kCustomLiveContainerFolderBookmark"
    private let kBackgroundSessionID = "com.lbox.downloadSession"
    private let kResumeDataMapKey = "kResumeDataMapKey"
    
    private let kPendingBackupsKey = "kPendingBackupsKey"
    private let kRetainedBackupsKey = "kRetainedBackupsKey"
    private let kCustomBackupFolderKey = "kCustomBackupFolderBookmark"
    private let kCustomRootFolderKey = "kCustomRootFolderBookmark"
    
    // URL String -> Filename in Caches
    private var diskResumeDataPaths: [String: String] = [:]
    
    override init() {
        self.isAutoUnzipEnabled = UserDefaults.standard.bool(forKey: "kAutoUnzipEnabled")
        self.installViaLiveContainer = UserDefaults.standard.object(forKey: "kInstallViaLiveContainer") as? Bool ?? true
        self.isAutoArchivingIPAs = UserDefaults.standard.object(forKey: "kAutoArchivingIPAs") as? Bool ?? true
        self.keepLatestIPACount = UserDefaults.standard.object(forKey: "kKeepLatestIPACount") as? Int ?? 1
        self.backupIPABeforeUpdate = UserDefaults.standard.object(forKey: "kBackupIPABeforeUpdate") as? Bool ?? false
        self.backupIPACount = UserDefaults.standard.object(forKey: "kBackupIPACount") as? Int ?? 1
        self.fullSnapshotBeforeUpdate = UserDefaults.standard.object(forKey: "kBackupFullSnapshot") as? Bool ?? false
        self.snapshotCount = UserDefaults.standard.object(forKey: "kSnapshotCount") as? Int ?? 1
        super.init()
        self.keepAppBackups = UserDefaults.standard.object(forKey: "kKeepAppBackups") as? Bool ?? true
        // A background session needs AppDelegate.handleEventsForBackgroundURLSession to finish;
        // without it the completion handler stays nil and the system keeps waiting. A plain
        // default session keeps downloads working while the app is foregrounded.
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 86400 
        config.timeoutIntervalForRequest = 600 
        
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        
        restoreFolders()
        restoreResumeDataMapping()
        loadPendingBackups()
        loadDownloadHistory()
        reconnectExistingTasks()
        refreshFileList()
        refreshInstalledApps()
    }
    
    func getStatus(for url: URL) -> DownloadStatus {
        return downloadStates[url] ?? .none
    }
    
    func getInstalledVersion(bundleID: String) -> String? {
        return installedApps.first(where: { $0.bundleID == bundleID })?.version
    }
    
    func getInstalledAppName(bundleID: String) -> String? {
        return installedApps.first(where: { $0.bundleID == bundleID })?.url.lastPathComponent
    }
    
    // MARK: - Notifications
    func sendNotification(title: String, body: String, type: InAppNotification.NotificationType = .success) {
        NotificationManager.shared.show(title: title, message: body, type: type)
    }
    
    // MARK: - Directories
    
    var currentDownloadFolder: URL {
        if let custom = customDownloadFolder {
            try? FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
            return custom
        }
        return DownloadManager.defaultFolder("ipa_downloads")
    }

    /// <App Documents>/Downloads/<name>, visible in the Files app and created on demand.
    /// A real "On My iPhone/Downloads" path needs the user to pick it once (security scoped).
    static func defaultFolder(_ name: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    
    var currentAppsFolder: URL {
        if let root = customLiveContainerFolder {
            let appsSub = root.appendingPathComponent("Applications")
            if FileManager.default.fileExists(atPath: appsSub.path) { return appsSub }
            return root
        }
        return currentDownloadFolder
    }
    
    var currentDataApplicationFolder: URL? {
        if let root = customLiveContainerFolder {
            return root.appendingPathComponent("Data").appendingPathComponent("Application")
        }
        return nil
    }
    
    var backupDirectory: URL {
        if let custom = customBackupFolder {
            try? FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
            return custom
        }
        return DownloadManager.defaultFolder("ipa_backups")
    }
    
    // MARK: - IPA Archive
    
    /// Full snapshots live apart from the ipa backups: they are directories, not files.
    var fullSnapshotDirectory: URL {
        let base = customRootFolder ?? DownloadManager.defaultFolder("Downloads")
        let folder = base.appendingPathComponent("ipa_fullsnapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Folder that keeps one copy of the newest .ipa per app (same place as backups now).
    /// Downloads kept by "保留最新下载 ipa".
    var ipaArchiveDirectory: URL { backupSubdirectory("latest") }

    /// Current build kept by "更新前备份当前 ipa".
    var ipaCurrentBackupDirectory: URL { backupSubdirectory("current") }

    private func backupSubdirectory(_ name: String) -> URL {
        let folder = backupDirectory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    
    func archiveIPA(at source: URL, appName: String, version: String?, isPrerelease: Bool = false) {
        guard isAutoArchivingIPAs else { return }
        copyIPA(source, into: ipaArchiveDirectory, appName: appName, version: version,
                keeping: max(1, keepLatestIPACount))
    }

    /// Copies `source` into `folder` and keeps only the newest `keeping` files of that app.
    private func copyIPA(_ source: URL, into folder: URL, appName: String, version: String?, keeping: Int) {
        guard source.pathExtension.lowercased() == "ipa" else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }

        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let safeName = appName.components(separatedBy: invalid).joined(separator: "_")
        let rawVersion = (version?.isEmpty == false) ? version! : "unknown"
        let safeVersion = rawVersion.components(separatedBy: invalid).joined(separator: "_")
        let dest = folder.appendingPathComponent("\(safeName)_\(safeVersion).ipa")

        if dest.path != source.path {
            try? fm.removeItem(at: dest)
            do {
                try fm.copyItem(at: source, to: dest)
            } catch {
                Logger.shared.error("Backup: copy failed for \(dest.lastPathComponent) - \(error.localizedDescription)")
                return
            }
        }
        Logger.shared.log("Backup: \(folder.lastPathComponent)/\(dest.lastPathComponent)")
        pruneArchive(appName: safeName, keeping: keeping, in: folder)
    }

    /// Keeps the newest `keeping` files for one app (by modification date).
    private func pruneArchive(appName: String, keeping: Int, in folder: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let mine = items.filter { item in
            let name = item.lastPathComponent
            guard name.lowercased().hasSuffix(".ipa") else { return false }
            guard let range = name.range(of: appName + "_"), range.lowerBound == name.startIndex else { return false }
            return true
        }
        let sorted = mine.sorted {
            let l = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let r = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return l > r
        }
        for old in sorted.dropFirst(keeping) {
            try? fm.removeItem(at: old)
        }
    }
    
    // MARK: - Batch Update
    
    @discardableResult
    func startBatchUpdate(targets: [BatchUpdateTarget]) -> Bool {
        let valid = targets.filter { URL(string: $0.downloadURL) != nil }
        guard !valid.isEmpty else { return false }
        batchRemainingTargets = valid
        batchTotalCount = valid.count
        isBatchUpdating = true
        downloadNextBatchItem()
        return true
    }
    
    @discardableResult
    func startBatchUpdate(apps: [AppItem]) -> Bool {
        let targets = apps.map { item in
            BatchUpdateTarget(
                name: item.name,
                bundleID: item.bundleIdentifier,
                downloadURL: item.downloadURL,
                isPrerelease: VersionText.looksPrerelease(item.version)
            )
        }
        return startBatchUpdate(targets: targets)
    }
    
    
    func downloadNextBatchItem() {
        guard isBatchUpdating else { return }
        guard !batchRemainingTargets.isEmpty else {
            isBatchUpdating = false
            batchCurrentName = ""
            batchTotalCount = 0
            sendNotification(title: L10n.t("更新完成", "Updates finished"), body: L10n.t("队列里的更新都处理完了。", "All queued updates have been processed."), type: .success)
            refreshInstalledApps()
            return
        }
        
        let target = batchRemainingTargets.removeFirst()
        batchCurrentName = target.name
        
        guard let url = URL(string: target.downloadURL) else {
            advanceBatchUpdate()
            return
        }
        
        if target.isPrerelease {
            prereleaseDownloadURLs.insert(url.absoluteString)
        }
        
        // Remove any stale local copy so the archive really holds the newest build.
        if let existing = getLocalFile(for: url) {
            try? FileManager.default.removeItem(at: existing)
            refreshFileList()
        }
        
        startDownload(url: url)
    }
    
    func advanceBatchUpdate() {
        guard isBatchUpdating else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            self.downloadNextBatchItem()
        }
    }
    
    /// Auto-resolves the "App Conflict" dialog while a batch update is running.
    @discardableResult
    func acceptPendingAutomatically() -> Bool {
        guard isBatchUpdating else { return false }
        guard let pending = pendingInstallation, pending.existingApp != nil else { return false }
        finalizeInstallation(action: .updateExisting)
        return true
    }
    
    /// Downloads and installs one specific store item (used by the Apps tab).
    func installFromStore(_ item: AppItem) {
        guard let url = URL(string: item.downloadURL) else { return }
        if let existing = getLocalFile(for: url) {
            convertToApp(file: existing)
        } else {
            startDownload(url: url)
        }
    }
    
    /// Downloads and installs an update resolved from a GitHub release.
    func installGitHubUpdate(_ info: GitHubUpdateInfo) {
        guard let url = URL(string: info.downloadURL) else { return }
        if info.kind == .prerelease {
            prereleaseDownloadURLs.insert(url.absoluteString)
        }
        if let existing = getLocalFile(for: url) {
            convertToApp(file: existing)
        } else {
            startDownload(url: url)
        }
    }
    
    /// Remote URL an .ipa came from: the recorded download URL for local files,
    /// or the URL itself when it is already remote.
    private func remoteURLString(for localURL: URL) -> String? {
        if localURL.isFileURL {
            return remoteURLsByLocalPath[localURL.path]
        }
        return localURL.absoluteString
    }
    
    /// Persisted `remote URL -> local path`. Files get normalised names (see didFinishDownloading),
    /// so the file name alone cannot be used to find them again.
    private var remoteLocalMap: [String: String] {
        get { (UserDefaults.standard.dictionary(forKey: "kRemoteLocalMap") as? [String: String]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "kRemoteLocalMap") }
    }

    /// Cached package metadata: reading an .ipa means unzipping it, which is too slow to do for
    /// every row during layout. Keyed by path + mtime + size, so a replaced file re-reads once.
    private var ipaMetaCache: [String: (mtime: Date, size: Int, bundleID: String?, version: String?)] = [:]

    func ipaMetadata(_ file: URL) -> (bundleID: String?, version: String?) {
        let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = values?.contentModificationDate ?? .distantPast
        let size = values?.fileSize ?? 0
        if let hit = ipaMetaCache[file.path], hit.mtime == mtime, hit.size == size {
            return (hit.bundleID, hit.version)
        }
        let bundleID = IPAValidation.bundleIdentifier(in: file)
        let version = IPAValidation.shortVersion(in: file)
        ipaMetaCache[file.path] = (mtime, size, bundleID, version)
        return (bundleID, version)
    }

    func ipaVersion(_ file: URL) -> String? { ipaMetadata(file).version }

    func getLocalFile(for url: URL) -> URL? {
        if let path = remoteLocalMap[url.absoluteString], FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        var name = url.lastPathComponent
        if url.pathExtension.isEmpty { name += ".ipa" }
        
        let dest = currentDownloadFolder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dest.path) { return dest }
        
        let destOriginal = currentDownloadFolder.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: destOriginal.path) { return destOriginal }
        
        return nil
    }
    
    func isAppInstalled(bundleID: String) -> Bool {
        return installedApps.contains { $0.bundleID == bundleID }
    }
    
    // MARK: - Backup Logic
    
    func loadPendingBackups() {
        if let data = UserDefaults.standard.data(forKey: kPendingBackupsKey),
           let list = try? JSONDecoder().decode([AppBackup].self, from: data) {
            self.pendingBackups = list
        }
        if let data = UserDefaults.standard.data(forKey: kRetainedBackupsKey),
           let list = try? JSONDecoder().decode([AppBackup].self, from: data) {
            self.retainedBackups = list
        }
    }
    
    func savePendingBackups() {
        if let data = try? JSONEncoder().encode(pendingBackups) {
            UserDefaults.standard.set(data, forKey: kPendingBackupsKey)
        }
        if let data = try? JSONEncoder().encode(retainedBackups) {
            UserDefaults.standard.set(data, forKey: kRetainedBackupsKey)
        }
    }
    
    // MARK: - Retained backups (no prompts, rollback only)
    
    func retainedBackup(for bundleID: String) -> AppBackup? {
        retainedBackups.first(where: { $0.bundleID == bundleID })
    }
    
    /// Turns a backup folder into a silent, retained one and prunes older copies of the same app.
    func retainBackup(bundlePath: String, appName: String, bundleID: String, version: String?, installPath: String) {
        if bundleID.isEmpty || bundleID == "unknown" { return }
        let record = AppBackup(
            bundleID: bundleID,
            appName: appName,
            version: version,
            backupPath: bundlePath,
            originalInstallPath: installPath,
            date: Date(),
            hadLCAppInfo: true
        )
        // one retained copy per app
        if let index = retainedBackups.firstIndex(where: { $0.bundleID == bundleID }) {
            let old = retainedBackups.remove(at: index)
            if old.backupPath != bundlePath {
                try? FileManager.default.removeItem(at: backupDirectory.appendingPathComponent(old.backupPath))
            }
        }
        retainedBackups.append(record)
        savePendingBackups()
    }
    
    /// Keeps a backup that was waiting for verification, without ever asking again.
    func keepPendingBackup(_ backup: AppBackup) {
        if let index = pendingBackups.firstIndex(where: { $0.id == backup.id }) {
            pendingBackups.remove(at: index)
            savePendingBackups()
        }
        retainBackup(bundlePath: backup.backupPath,
                     appName: backup.appName,
                     bundleID: backup.bundleID,
                     version: backup.version,
                     installPath: backup.originalInstallPath)
    }
    
    func discardRetained(_ backup: AppBackup) {
        try? FileManager.default.removeItem(at: backupDirectory.appendingPathComponent(backup.backupPath))
        if let index = retainedBackups.firstIndex(where: { $0.id == backup.id }) {
            retainedBackups.remove(at: index)
            savePendingBackups()
        }
    }
    
    
    
    /// Puts the retained version of an app back in place. Data containers are untouched.
    func restoreRetainedBackup(_ backup: AppBackup) {        let fm = FileManager.default
        let folder = backupDirectory.appendingPathComponent(backup.backupPath)
        guard let backedUpApp = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first(where: { $0.pathExtension == "app" }) else { return }
        let dest = currentAppsFolder.appendingPathComponent(backup.originalInstallPath)
        do {
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.moveItem(at: backedUpApp, to: dest)
            // Full snapshots also put the data container back; app-only snapshots skip this.
            if let dataRoot = currentDataApplicationFolder {
                UpdateBackup.restoreData(appURL: dest, snapshotFolder: folder, dataRoot: dataRoot)
            }
            discardRetained(backup)
            refreshInstalledApps()
            sendNotification(title: L10n.t("已回退", "Rolled back"), body: L10n.t("\(backup.appName) 已回到上一个版本。", "\(backup.appName) restored to the previous version."), type: .success)
        } catch {
            print("Restore retained backup failed: \(error)")
        }
    }
    
    func hasLCAppInfo(bundleID: String) -> Bool {
        guard let app = installedApps.first(where: { $0.bundleID == bundleID }) else { return false }
        let url = app.url.appendingPathComponent("LCAppInfo.plist")
        return FileManager.default.fileExists(atPath: url.path)
    }
    
    func checkUpdateStatus(for backup: AppBackup) -> Bool {
        refreshInstalledApps()
        
        let bundleID = backup.bundleID
        guard isAppInstalled(bundleID: bundleID) else {
            Logger.shared.log("CheckUpdate: App \(bundleID) not installed.")
            return false
        }
        
        if hasLCAppInfo(bundleID: bundleID) {
            // Verify if the plist is actually new (created after backup)
            // This prevents using a plist that might have come with the IPA or wasn't removed correctly
            if let app = installedApps.first(where: { $0.bundleID == bundleID }) {
                let plistURL = app.url.appendingPathComponent("LCAppInfo.plist")
                
                // 1. Check Creation Date
                if let attrs = try? FileManager.default.attributesOfItem(atPath: plistURL.path),
                   let date = attrs[.creationDate] as? Date {
                    // If plist is older than backup, it's not the new one generated by LiveContainer
                    // We add a small buffer (e.g. 1 second) to avoid precision issues
                    if date < backup.date.addingTimeInterval(1) {
                        Logger.shared.log("CheckUpdate: LCAppInfo.plist is older than backup. Plist: \(date), Backup: \(backup.date)")
                        return false
                    } else {
                        Logger.shared.log("CheckUpdate: New LCAppInfo found. Plist: \(date), Backup: \(backup.date)")
                    }
                } else {
                    // If we can't read attributes, assume it's invalid/old to be safe
                    Logger.shared.log("CheckUpdate: Could not read attributes of LCAppInfo.plist")
                    return false
                }
                
                // 2. Check Content (Must have at least one container)
                if let data = try? Data(contentsOf: plistURL),
                   let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                    
                    if let containers = plist["LCContainers"] as? [[String: Any]] {
                        if containers.isEmpty {
                            Logger.shared.log("CheckUpdate: LCAppInfo.plist has empty LCContainers. Waiting for LiveContainer to populate it.")
                            return false
                        }
                    } else {
                        Logger.shared.log("CheckUpdate: LCAppInfo.plist missing LCContainers key. Waiting...")
                        return false
                    }
                } else {
                    Logger.shared.log("CheckUpdate: Could not read LCAppInfo.plist content.")
                    return false
                }
            }
            
            if backup.hadLCAppInfo {
                Logger.shared.log("CheckUpdate: Finalizing update for \(backup.appName)")
                finalizeUpdate(backup)
            } else {
                Logger.shared.log("CheckUpdate: Discarding backup for \(backup.appName) (No previous LCAppInfo)")
                discardBackup(backup)
            }
            return true
        }
        Logger.shared.log("CheckUpdate: No LCAppInfo.plist found for \(bundleID)")
        return false
    }
    
    func finalizeUpdate(_ backup: AppBackup) {
        Logger.shared.log("FinalizeUpdate: Starting for \(backup.appName)")
        guard let app = installedApps.first(where: { $0.bundleID == backup.bundleID }) else {
            Logger.shared.log("FinalizeUpdate: App not found installed, discarding backup.")
            discardBackup(backup)
            return
        }
        
        let fileManager = FileManager.default
        let newInfoURL = app.url.appendingPathComponent("LCAppInfo.plist")
        let backupAppURL = backupDirectory.appendingPathComponent(backup.backupPath).appendingPathComponent(backup.originalInstallPath)
        let oldInfoURL = backupAppURL.appendingPathComponent("LCAppInfo.plist")
        
        if fileManager.fileExists(atPath: newInfoURL.path) && fileManager.fileExists(atPath: oldInfoURL.path) {
            do {
                let oldData = try Data(contentsOf: oldInfoURL)
                guard let oldPlist = try PropertyListSerialization.propertyList(from: oldData, format: nil) as? [String: Any] else {
                    Logger.shared.log("FinalizeUpdate: Failed to read old plist, discarding.")
                    discardBackup(backup)
                    return
                }
                
                let newData = try Data(contentsOf: newInfoURL)
                var newPlist = try PropertyListSerialization.propertyList(from: newData, format: nil) as? [String: Any] ?? [:]
                
                // Containers used by the previous install: they hold the real data and must never
                // be deleted by the cleanup below.
                let oldFolderNames = Set((oldPlist["LCContainers"] as? [[String: Any]] ?? [])
                    .compactMap { $0["folderName"] as? String })
                let newFolderNames = Set((newPlist["LCContainers"] as? [[String: Any]] ?? [])
                    .compactMap { $0["folderName"] as? String })
                
                // Already pointing at the old containers => migrated when the update was installed.
                // Patching again would be a no-op, and cleaning up would delete live data.
                if !oldFolderNames.isEmpty && newFolderNames == oldFolderNames {
                    Logger.shared.log("FinalizeUpdate: data was already migrated at install time, dropping backup.")
                    sendNotification(title: "Update Completed", body: "\(backup.appName) has been successfully updated.", type: .success)
                    discardBackup(backup)
                    return
                }
                
                // NEW: Clean up newly created empty containers before restoring old ones
                if let newContainers = newPlist["LCContainers"] as? [[String: Any]],
                   let dataAppFolder = currentDataApplicationFolder {
                    for container in newContainers {
                        if let folderName = container["folderName"] as? String,
                           !oldFolderNames.contains(folderName) {
                            let folderURL = dataAppFolder.appendingPathComponent(folderName)
                            if fileManager.fileExists(atPath: folderURL.path) {
                                try? fileManager.removeItem(at: folderURL)
                                Logger.shared.log("FinalizeUpdate: Deleted temporary container: \(folderName)")
                            }
                        }
                    }
                }
                
                // Only carry the data pointer. Copying every old key would also copy the patch
                // state of the previous binary and make the new one fail to load.
                if let containers = oldPlist["LCContainers"] {
                    newPlist["LCContainers"] = containers
                }
                if let dataUUID = oldPlist["LCDataUUID"] {
                    newPlist["LCDataUUID"] = dataUUID
                }
                
                let patchedData = try PropertyListSerialization.data(fromPropertyList: newPlist, format: .xml, options: 0)
                try patchedData.write(to: newInfoURL)
                Logger.shared.log("FinalizeUpdate: Patched LCAppInfo for \(backup.bundleID) with old data.")
                
                // Only send notification and discard backup if we successfully patched
                sendNotification(title: "Update Completed", body: "\(backup.appName) has been successfully updated.", type: .success)
                discardBackup(backup)
                
            } catch {
                Logger.shared.log("FinalizeUpdate: Failed to patch LCAppInfo: \(error)")
                // If patching failed, we might want to keep the backup or alert the user?
                // For now, we'll assume if it failed, we can't recover easily, so we discard to avoid loops
                discardBackup(backup)
            }
        } else {
             Logger.shared.log("FinalizeUpdate: Missing plist files (New: \(fileManager.fileExists(atPath: newInfoURL.path)), Old: \(fileManager.fileExists(atPath: oldInfoURL.path)))")
             // If files are missing, we can't proceed
             discardBackup(backup)
        }
    }
    
    // ... [Remaining Backup, Restore, Task methods unchanged]
    func restoreBackup(_ backup: AppBackup) {
        let fileManager = FileManager.default
        let backupFolder = backupDirectory.appendingPathComponent(backup.backupPath)
        
        do {
            let contents = try fileManager.contentsOfDirectory(at: backupFolder, includingPropertiesForKeys: nil)
            guard let backedUpApp = contents.first(where: { $0.pathExtension == "app" }) else { return }
            
            let dest = currentAppsFolder.appendingPathComponent(backup.originalInstallPath)
            
            if fileManager.fileExists(atPath: dest.path) {
                try fileManager.removeItem(at: dest)
            }
            
            try fileManager.moveItem(at: backedUpApp, to: dest)
            
            discardBackup(backup)
            refreshInstalledApps()
        } catch {
            print("Restore failed: \(error)")
        }
    }
    
    func discardBackup(_ backup: AppBackup, deleteContainers: Bool = false) {
        let fileManager = FileManager.default
        let backupFolder = backupDirectory.appendingPathComponent(backup.backupPath)
        
        if deleteContainers {
            let backupAppURL = backupFolder.appendingPathComponent(backup.originalInstallPath)
            let lcInfoURL = backupAppURL.appendingPathComponent("LCAppInfo.plist")
            
            if fileManager.fileExists(atPath: lcInfoURL.path),
               let data = try? Data(contentsOf: lcInfoURL),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let containers = plist["LCContainers"] as? [[String: Any]],
               let dataAppFolder = currentDataApplicationFolder {
                
                for container in containers {
                    if let folderName = container["folderName"] as? String {
                        let folderURL = dataAppFolder.appendingPathComponent(folderName)
                        try? fileManager.removeItem(at: folderURL)
                        print("Deleted backup container: \(folderName)")
                    }
                }
            }
        }
        
        try? fileManager.removeItem(at: backupFolder)
        
        if let index = pendingBackups.firstIndex(where: { $0.id == backup.id }) {
            pendingBackups.remove(at: index)
            savePendingBackups()
        }
    }
    
    private func restoreFolders() {
        restoreFolder(key: kCustomLiveContainerFolderKey) { self.customLiveContainerFolder = $0 }
        restoreFolder(key: kCustomRootFolderKey) { self.customRootFolder = $0 }
        if customRootFolder == nil {
            adoptLegacyFolderAsRoot()
        }
        ensureStorageSubfolders()
        migrateOldSnapshots()
        migrateLooseBackups()
    }

    /// 2.1.x kept archived ipas directly in `ipa_backups/`; they now live in `ipa_backups/latest/`.
    private func migrateLooseBackups() {
        let key = "kBackupsSplitApplied"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: backupDirectory,
                                                     includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var moved = 0
        for item in items where item.pathExtension.lowercased() == "ipa" {
            let destination = ipaArchiveDirectory.appendingPathComponent(item.lastPathComponent)
            if !fm.fileExists(atPath: destination.path), (try? fm.moveItem(at: item, to: destination)) != nil {
                moved += 1
            }
        }
        // Only mark the migration as done when nothing is left behind; a failed move must be
        // retried on the next launch instead of being silently forgotten.
        let leftovers = (try? fm.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension.lowercased() == "ipa" }.count ?? 0
        if leftovers == 0 {
            UserDefaults.standard.set(true, forKey: key)
        }
        if moved > 0 { Logger.shared.log("Migration: moved \(moved) archive(s) into latest/, left \(leftovers)") }
    }

    /// 2.0.x kept full snapshots as `ipa_backups/<UUID>/`; they now live in `ipa_fullsnapshots/`.
    private func migrateOldSnapshots() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: backupDirectory,
                                                      includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var moved: [String: String] = [:]
        for item in items {
            guard (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let name = item.lastPathComponent
            // latest/ and current/ are ipa backup folders, not snapshots.
            guard name != "latest", name != "current", name.count >= 30, name.contains("-") else { continue }
            let destination = fullSnapshotDirectory.appendingPathComponent(name, isDirectory: true)
            guard !fm.fileExists(atPath: destination.path) else { continue }
            if (try? fm.moveItem(at: item, to: destination)) != nil {
                moved[item.path] = destination.path
            }
        }
        guard !moved.isEmpty else { return }
        // Retained backups are `let` value types, so rewrite their JSON paths in place.
        if let data = UserDefaults.standard.data(forKey: kRetainedBackupsKey),
           var array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            for index in array.indices {
                if let path = array[index]["backupPath"] as? String, let newPath = moved[path] {
                    array[index]["backupPath"] = newPath
                }
            }
            if let updated = try? JSONSerialization.data(withJSONObject: array) {
                UserDefaults.standard.set(updated, forKey: kRetainedBackupsKey)
                loadPendingBackups()
            }
        }
        Logger.shared.log("Migration: moved \(moved.count) snapshot(s) to ipa_fullsnapshots")
    }

    /// 2.0.2 kept two separate bookmarks. Fold the old download folder (or the backup folder)
    /// into a single root so upgrades keep working without asking again.
    private func adoptLegacyFolderAsRoot() {
        var oldDownload: URL? = nil
        var oldBackup: URL? = nil
        restoreFolder(key: kCustomDownloadFolderKey) { oldDownload = $0 }
        restoreFolder(key: kCustomBackupFolderKey) { oldBackup = $0 }
        guard let candidate = oldDownload ?? oldBackup else { return }

        // `<somewhere>/ipa_downloads` -> root is its parent; otherwise use the folder itself.
        let root: URL
        if candidate.lastPathComponent == "ipa_downloads" || candidate.lastPathComponent == "ipa_backups" {
            root = candidate.deletingLastPathComponent()
        } else {
            root = candidate
        }
        setRootFolder(root)
        // Old loose .ipa files at the root should stay visible in the downloads list.
        migrateLooseIPAs(into: root.appendingPathComponent("ipa_downloads", isDirectory: true), from: [candidate, root])
        UserDefaults.standard.removeObject(forKey: kCustomDownloadFolderKey)
        UserDefaults.standard.removeObject(forKey: kCustomBackupFolderKey)
        Logger.shared.log("Storage: adopted \(root.path) as the root folder")
    }

    private func ensureStorageSubfolders() {
        for folder in [currentDownloadFolder, backupDirectory] {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    private func migrateLooseIPAs(into destination: URL, from sources: [URL]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var seen = Set<String>()
        for source in sources {
            guard seen.insert(source.path).inserted else { continue }
            guard let items = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) else { continue }
            for item in items where item.pathExtension.lowercased() == "ipa" {
                let target = destination.appendingPathComponent(item.lastPathComponent)
                guard !fm.fileExists(atPath: target.path) else { continue }
                try? fm.moveItem(at: item, to: target)
            }
        }
    }

    func setRootFolder(_ url: URL) {
        do {
            guard url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            let bookmarkData = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmarkData, forKey: kCustomRootFolderKey)
            self.customRootFolder = url
            ensureStorageSubfolders()
            refreshFileList()
        } catch {
            Logger.shared.log("Storage: failed to save root bookmark: \(error)")
        }
    }

    func clearRootFolder() {
        UserDefaults.standard.removeObject(forKey: kCustomRootFolderKey)
        self.customRootFolder = nil
        refreshFileList()
    }

    /// Human readable location shown in Settings.
    var storageRootDisplayName: String {
        if let root = customRootFolder { return root.lastPathComponent }
        return "App Documents/Downloads"
    }
    
    /// Directory used for .ipa archives, resolved to the bundled default when unset.
    
    private func restoreFolder(key: String, assign: (URL) -> Void) {
        guard let data = UserDefaults.standard.data(forKey: key) else { return }
        do {
            var isStale = false
            let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &isStale)
            if isStale {
               _ = url.startAccessingSecurityScopedResource()
               let newData = try url.bookmarkData()
               UserDefaults.standard.set(newData, forKey: key)
               url.stopAccessingSecurityScopedResource()
            }
            if url.startAccessingSecurityScopedResource() {
                assign(url)
            }
        } catch { }
    }
    
    private func reconnectExistingTasks() {
        urlSession.getAllTasks { tasks in
            Task { @MainActor in
                for task in tasks {
                    guard let downloadTask = task as? URLSessionDownloadTask,
                          let url = downloadTask.originalRequest?.url else { continue }
                    
                    self.tasks[url] = downloadTask
                    
                    if downloadTask.state == .running {
                        let written = downloadTask.countOfBytesReceived
                        let expected = downloadTask.countOfBytesExpectedToReceive
                        let p = expected > 0 ? Double(written) / Double(expected) : 0.0
                        self.downloadStates[url] = .downloading(progress: p, written: written, total: expected)
                    } else if downloadTask.state == .suspended {
                        self.downloadStates[url] = .paused
                    }
                }
                
                for (urlStr, _) in self.diskResumeDataPaths {
                    if let url = URL(string: urlStr), self.tasks[url] == nil {
                        self.downloadStates[url] = .paused
                    }
                }
            }
        }
    }
    
    private func restoreResumeDataMapping() {
        if let map = UserDefaults.standard.dictionary(forKey: kResumeDataMapKey) as? [String: String] {
            self.diskResumeDataPaths = map
        }
    }
    
    private func saveResumeDataMapping() {
        UserDefaults.standard.set(diskResumeDataPaths, forKey: kResumeDataMapKey)
    }
    
    private func storeResumeData(_ data: Data, for url: URL) {
        let filename = UUID().uuidString
        let fileURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(filename)
        do {
            try data.write(to: fileURL)
            diskResumeDataPaths[url.absoluteString] = filename
            saveResumeDataMapping()
            resumeDataMap[url] = data
        } catch {
            print("Failed to save resume data: \(error)")
        }
    }
    
    private func retrieveResumeData(for url: URL) -> Data? {
        if let data = resumeDataMap[url] { return data }
        if let filename = diskResumeDataPaths[url.absoluteString] {
            let fileURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(filename)
            if let data = try? Data(contentsOf: fileURL) { return data }
        }
        return nil
    }
    
    private func clearResumeData(for url: URL) {
        resumeDataMap[url] = nil
        if let filename = diskResumeDataPaths.removeValue(forKey: url.absoluteString) {
            let fileURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: fileURL)
            saveResumeDataMapping()
        }
    }
    
    func setCustomFolder(_ url: URL, forApps: Bool) {
        if !forApps {
            // The UI only exposes one storage root now; downloads live in <root>/ipa_downloads.
            setRootFolder(url)
            return
        }
        do {
            guard url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            let bookmarkData = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            let key = forApps ? kCustomLiveContainerFolderKey : kCustomDownloadFolderKey
            UserDefaults.standard.set(bookmarkData, forKey: key)
            
            self.customLiveContainerFolder = url
            self.isAutoUnzipEnabled = true // Auto-enable as requested
            refreshInstalledApps()
        } catch {
            print("Failed to save bookmark: \(error)")
        }
    }
    
    func clearCustomFolder(forApps: Bool) {
        if !forApps {
            clearRootFolder()
            return
        }
        UserDefaults.standard.removeObject(forKey: kCustomLiveContainerFolderKey)
        self.customLiveContainerFolder = nil
        refreshInstalledApps()
    }
    
    func startDownload(url: URL, cookies: [HTTPCookie] = []) {
        if let existing = getLocalFile(for: url) {
            // Same URL and file name does not mean "this release": rolling tags reuse both. The
            // caller only reaches this path for a release it considers downloadable, so drop the
            // old copy instead of returning without any feedback.
            try? FileManager.default.removeItem(at: existing)
            forgetHistory(forFileNamed: existing.lastPathComponent)
            var map = remoteLocalMap
            map.removeValue(forKey: url.absoluteString)
            remoteLocalMap = map
            Logger.shared.log("Download: replaced stale local copy \(existing.lastPathComponent)")
        }
        if case .paused = getStatus(for: url) {
            resumeDownload(url: url)
            return
        }
        
        if tasks[url] == nil {
            if let data = retrieveResumeData(for: url) {
                let task = urlSession.downloadTask(withResumeData: data)
                tasks[url] = task
                task.resume()
                downloadStates[url] = .downloading(progress: 0.0, written: 0, total: -1)
            } else {
                var request = URLRequest(url: url)
                for (key, value) in HTTPCookie.requestHeaderFields(with: cookies) {
                    request.setValue(value, forHTTPHeaderField: key)
                }
                let task = urlSession.downloadTask(with: request)
                tasks[url] = task
                task.resume()
                downloadStates[url] = .downloading(progress: 0.0, written: 0, total: -1)
            }
        } else {
            tasks[url]?.resume()
            downloadStates[url] = .downloading(progress: 0.0, written: 0, total: -1)
        }
    }
    
    func pauseDownload(url: URL) {
        guard let task = tasks[url] else { return }
        task.cancel { [weak self] data in
            guard let self = self else { return }
            Task { @MainActor in
                if let resumeData = data { self.storeResumeData(resumeData, for: url) }
                self.downloadStates[url] = .paused
                self.tasks[url] = nil
            }
        }
    }
    
    func resumeDownload(url: URL) {
        if let data = retrieveResumeData(for: url) {
            let task = urlSession.downloadTask(withResumeData: data)
            tasks[url] = task
            task.resume()
            downloadStates[url] = .downloading(progress: 0.0, written: 0, total: -1)
        } else {
            startDownload(url: url)
        }
    }
    
    func cancelDownload(url: URL) {
        tasks[url]?.cancel()
        tasks[url] = nil
        clearResumeData(for: url)
        downloadStates[url] = nil
        recordDownload(url: url, fileName: url.lastPathComponent, state: .cancelled, bytes: 0)
    }

    // MARK: - Download history

    private func loadDownloadHistory() {
        guard let data = UserDefaults.standard.data(forKey: "kDownloadHistory"),
              let list = try? JSONDecoder().decode([DownloadRecord].self, from: data) else { return }
        downloadHistory = list
    }

    private func saveDownloadHistory() {
        guard let data = try? JSONEncoder().encode(Array(downloadHistory.prefix(100))) else { return }
        UserDefaults.standard.set(data, forKey: "kDownloadHistory")
    }

    func recordDownload(url: URL, fileName: String, state: DownloadRecord.State, bytes: Int64, message: String? = nil) {
        let record = DownloadRecord(
            id: url.absoluteString + "#" + UUID().uuidString,
            url: url.absoluteString,
            fileName: fileName,
            state: state,
            date: Date(),
            bytes: bytes,
            message: message
        )
        downloadHistory.insert(record, at: 0)
        saveDownloadHistory()
    }

    /// Drops history rows whose file is about to be replaced by a re-download, so the list does
    /// not briefly show them as "file deleted".
    func forgetHistory(forFileNamed name: String) {
        let before = downloadHistory.count
        downloadHistory.removeAll { $0.fileName == name }
        if downloadHistory.count != before { saveDownloadHistory() }
    }

    /// LC's install dialog can be cancelled. Only record the release date when the bundle really
    /// changed after the hand-off, otherwise the app would look "already latest" forever.
    func confirmInstallIfChanged(bundleID: String, since before: Date?, publishedAt: Date) {
        guard let app = installedApps.first(where: { $0.bundleID == bundleID }) else { return }
        let now = installDate(for: app)
        if let now, before == nil || now > before!.addingTimeInterval(30) {
            InstalledReleaseStore.shared.set(bundleID, publishedAt: publishedAt)
            Logger.shared.log("Install confirmed: \(bundleID)")
        } else {
            Logger.shared.log("Install not confirmed (cancelled?): \(bundleID)")
        }
    }

    func recalcDownloadsSize() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .totalFileAllocatedSizeKey]
        var total: Int64 = 0
        if let items = try? FileManager.default.contentsOfDirectory(at: currentDownloadFolder,
                                                                   includingPropertiesForKeys: Array(keys)) {
            for item in items where item.pathExtension.lowercased() != "app" {
                if let values = try? item.resourceValues(forKeys: keys),
                   let size = values.totalFileAllocatedSize ?? values.fileSize {
                    total += Int64(size)
                }
            }
        }
        downloadsSizeBytes = total
    }

    func clearDownloadHistory() {
        downloadHistory.removeAll()
        saveDownloadHistory()
    }
    
    func isDownloading(url: URL) -> Bool {
        if case .downloading = getStatus(for: url) { return true }
        return false
    }
    
    func isPaused(url: URL) -> Bool {
        if case .paused = getStatus(for: url) { return true }
        return false
    }
    
    func refreshFileList() {
        recalcDownloadsSize()
        let downloads = listFiles(in: currentDownloadFolder)
        self.fileList = downloads
        self.downloadFiles = downloads
        self.backupFiles = listFiles(in: ipaArchiveDirectory) + listFiles(in: ipaCurrentBackupDirectory)
        self.backupsSizeBytes = folderSize(backupDirectory)
        self.snapshotsSizeBytes = folderSize(fullSnapshotDirectory)
    }

    private func listFiles(in folder: URL) -> [URL] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return []
        }
        return files.filter { !$0.lastPathComponent.hasPrefix(".") && $0.pathExtension != "app" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func folderSize(_ folder: URL) -> Int64 {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        guard let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  values.isDirectory == false else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    func clearDownloads() {
        for url in downloadFiles { try? FileManager.default.removeItem(at: url) }
        refreshFileList()
    }

    func clearBackups() {
        for url in listFiles(in: ipaArchiveDirectory) + listFiles(in: ipaCurrentBackupDirectory) {
            try? FileManager.default.removeItem(at: url)
        }
        refreshFileList()
    }
    
    func refreshInstalledApps() {
        cleanupStaleTempDirectories()
        do {
            let files = try FileManager.default.contentsOfDirectory(at: currentAppsFolder, includingPropertiesForKeys: nil)
            var newApps: [LocalApp] = []
            for file in files where file.pathExtension == "app" {
                let plistURL = file.appendingPathComponent("Info.plist")
                var name = file.deletingPathExtension().lastPathComponent
                var bundleID = "unknown"
                var version: String? = nil
                var iconURL: URL? = nil
                
                if let plistData = try? Data(contentsOf: plistURL),
                   let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] {
                    if let bid = plist["CFBundleIdentifier"] as? String {
                        bundleID = bid.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let displayName = plist["CFBundleDisplayName"] as? String {
                        name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if let bundleName = plist["CFBundleName"] as? String {
                        name = bundleName.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    
                    if let ver = plist["CFBundleShortVersionString"] as? String {
                        version = ver
                    } else if let ver = plist["CFBundleVersion"] as? String {
                        version = ver
                    }
                    
                    var iconFiles: [String] = []
                    if let iconsDict = plist["CFBundleIcons"] as? [String: Any],
                       let primaryIcon = iconsDict["CFBundlePrimaryIcon"] as? [String: Any],
                       let files = primaryIcon["CFBundleIconFiles"] as? [String] {
                        iconFiles.append(contentsOf: files)
                    }
                    if let ipadIconsDict = plist["CFBundleIcons~ipad"] as? [String: Any],
                       let primaryIcon = ipadIconsDict["CFBundlePrimaryIcon"] as? [String: Any],
                       let files = primaryIcon["CFBundleIconFiles"] as? [String] {
                        iconFiles.append(contentsOf: files)
                    }
                    if let legacyFiles = plist["CFBundleIconFiles"] as? [String] {
                        iconFiles.append(contentsOf: legacyFiles)
                    }
                    
                    for iconName in iconFiles.reversed() {
                        if let found = findIconFile(in: file, name: iconName) { iconURL = found; break }
                    }
                    
                    if iconURL == nil {
                        iconURL = findIconFile(in: file, name: "AppIcon60x60") ?? findIconFile(in: file, name: "AppIcon")
                    }
                }
                if bundleID == "unknown" || bundleID.isEmpty {
                    // LiveContainer swaps the .app folder while installing; a temporarily unreadable
                    // Info.plist is not a new app. Keep the last known values instead of a fake entry.
                    if let previous = self.installedApps.first(where: { $0.url.lastPathComponent == file.lastPathComponent }) {
                        newApps.append(previous)
                    }
                    continue
                }
                newApps.append(LocalApp(name: name, bundleID: bundleID, version: version, url: file, iconURL: iconURL))
            }
            // Livebox runs inside LiveContainer too; listing it would let it be scanned as
            // "unbound" and bound to its own repository.
            let selfBundle = Bundle.main.bundleIdentifier ?? "NNSAD.Livebox"
            newApps.removeAll { $0.bundleID == selfBundle }
            if GitHubProvenanceStore.shared.binding(for: selfBundle) != nil {
                GitHubProvenanceStore.shared.removeBinding(for: selfBundle)
            }
            if GitHubSourceCenter.shared.candidate(for: selfBundle) != nil {
                GitHubSourceCenter.shared.removeCandidate(for: selfBundle)
            }
            self.installedApps = newApps
        } catch { self.installedApps = [] }
    }
    
    private func findIconFile(in folder: URL, name: String) -> URL? {
        let extensions = ["png", "jpg"]
        let candidates = [name, "\(name)@2x", "\(name)@3x", "\(name)60x60@2x"]
        for c in candidates {
            for e in extensions {
                let f = folder.appendingPathComponent("\(c).\(e)")
                if FileManager.default.fileExists(atPath: f.path) { return f }
            }
        }
        return nil
    }
    
    func renameFile(_ fileURL: URL, newName: String) {
        let folder = fileURL.deletingLastPathComponent()
        let newURL = folder.appendingPathComponent(newName)
        let accessed = startAccessing(fileURL)
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
        do {
            if FileManager.default.fileExists(atPath: newURL.path) {
                Logger.shared.error("Rename failed: \(newName) already exists")
                return
            }
            try FileManager.default.moveItem(at: fileURL, to: newURL)
            refreshFileList()
            Logger.shared.log("Rename: \(fileURL.lastPathComponent) -> \(newName)")
        } catch {
            Logger.shared.error("Rename failed: \(error.localizedDescription)")
        }
    }
    
    func deleteFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        refreshFileList()
    }
    
    func deleteApp(_ app: LocalApp) {
        let fileManager = FileManager.default
        let lcInfoURL = app.url.appendingPathComponent("LCAppInfo.plist")
        if fileManager.fileExists(atPath: lcInfoURL.path),
           let data = try? Data(contentsOf: lcInfoURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let containers = plist["LCContainers"] as? [[String: Any]],
           let dataAppFolder = currentDataApplicationFolder {
            for container in containers {
                if let folderName = container["folderName"] as? String {
                    try? fileManager.removeItem(at: dataAppFolder.appendingPathComponent(folderName))
                }
            }
        }
        try? fileManager.removeItem(at: app.url)
        refreshInstalledApps()
    }
    
    func clearAllFiles() {
        try? FileManager.default.contentsOfDirectory(at: currentDownloadFolder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension != "app" }
            .forEach { try? FileManager.default.removeItem(at: $0) }
        refreshFileList()
    }
    
    // MARK: - Hand off to LiveContainer
    
    /// Folder inside LiveContainer where we park an .ipa before asking it to install.
    var lcHandoffDirectory: URL? {
        guard let root = customLiveContainerFolder else { return nil }
        let dir = root.appendingPathComponent("LCBoxInstall", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    
    /// Read-only location shown in Settings.
    ///
    /// The real value is a sandbox URL (`/private/var/mobile/Containers/Data/Application/<UUID>/
    /// Documents/LCBoxInstall`); the UUID is the container iOS handed to LiveContainer, so it is
    /// long and meaningless to the user. Show the path as it appears in Files instead.
    var lcHandoffPathDisplay: String {
        guard customLiveContainerFolder != nil else { return L10n.t("未设置", "Not set") }
        return "LiveContainer/LCBoxInstall"
    }

    static let downloadFinishedNotification = Notification.Name("LiveboxDownloadFinished")

    enum InstallResult {
        case handedOff
        case fileLevel
        case needsMultitask
        case containerMissing
        case failed(String)
    }

    /// 安装/更新的唯一入口：多任务启用时交给 LC；未启用且「文件级安装更新」开关打开时
    /// 直接替换/放进 Applications；否则要求多任务。
    @MainActor
    func installIPA(_ ipa: URL, app: LocalApp? = nil) async -> InstallResult {
        if let problem = IPAValidation.problem(with: ipa) {
            return .failed(problem)
        }
        let target = app ?? installedApps.first {
            $0.bundleID == (IPAValidation.bundleIdentifier(in: ipa) ?? "")
        }
        if LCEnvironment.canInstallInPlace {
            let ok = await handOffToLiveContainer(ipa, app: target)
            if ok, let bundleID = target?.bundleID ?? IPAValidation.bundleIdentifier(in: ipa) {
                applyRepoDownloadRule(bundleID: bundleID, wasInstalled: target != nil, ipa: ipa)
            }
            return ok ? .handedOff
                : .failed(L10n.t("无法把安装请求交给 LiveContainer。", "Could not hand the install to LiveContainer."))
        }
        guard UserDefaults.standard.bool(forKey: "kFileLevelUpdate") else { return .needsMultitask }
        do {
            let version = IPAValidation.shortVersion(in: ipa) ?? target?.version ?? "?"
            if let target {
                try FileLevelUpdater.shared.update(app: target, ipaURL: ipa)
                if backupIPABeforeUpdate { archiveIPABeforeInstall(ipa, app: target) }
                InstalledReleaseStore.shared.set(target.bundleID, publishedAt: Date())
                Logger.shared.log("Install (file-level): \(target.bundleID) -> \(version)")
            } else {
                guard let bundleID = IPAValidation.bundleIdentifier(in: ipa) else {
                    return .failed(L10n.t("这个 ipa 里没有 Bundle ID。", "This ipa has no bundle ID."))
                }
                try FileLevelUpdater.shared.install(ipaURL: ipa, bundleID: bundleID, appsFolder: currentAppsFolder)
                InstalledReleaseStore.shared.set(bundleID, publishedAt: Date())
                Logger.shared.log("Install (file-level, new): \(bundleID) -> \(version)")
            }
            refreshInstalledApps()
            refreshFileList()
            let bundleID = target?.bundleID ?? IPAValidation.bundleIdentifier(in: ipa)
            if let bundleID {
                applyRepoDownloadRule(bundleID: bundleID, wasInstalled: target != nil, ipa: ipa)
            }
            return .fileLevel
        } catch FileLevelUpdateError.containerMissing {
            return .containerMissing
        } catch {
            Logger.shared.error("File-level install failed: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    /// Opens LiveContainer's install flow for this .ipa.
    ///
    /// LiveContainer can read anything inside its own container, and this app is a guest inside
    /// it, so the normal download folder needs no copy at all. Only when the user pointed the
    /// download folder somewhere outside (iCloud, another app) do we park a copy it can read.
    /// 从「GitHub 仓库」下载并安装的 ipa：新安装 → 绑定到该仓库（应用页「已绑定」），
    /// 更新 → 把仓库收进「我的仓库」。
    @MainActor
    private func applyRepoDownloadRule(bundleID: String, wasInstalled: Bool, ipa: URL) {
        guard let repo = RepoDownloadTracker.shared.repo(forLocalPath: ipa.path),
              let ref = repo.ref else { return }
        if wasInstalled {
            RepoLibraryStore.shared.addMine(repo)
            Logger.shared.log("RepoLibrary: added \(repo.fullName) (update)")
        } else {
            GitHubProvenanceStore.shared.setRef(ref, state: .confirmed, confidence: .download, for: bundleID)
            GitHubProvenanceStore.shared.setAppName(repo.name, for: bundleID)
            Logger.shared.log("RepoBind: \(bundleID) -> \(repo.fullName) (new install)")
        }
    }

    @discardableResult
    func handOffToLiveContainer(_ ipa: URL, app: LocalApp? = nil) async -> Bool {
        guard ipa.pathExtension.lowercased() == "ipa" else { return false }
        // Callers such as the store detail page do not pass an app; without this lookup the whole
        // backup chain below was skipped for those entry points.
        let target = app ?? installedApps.first {
            $0.bundleID == (IPAValidation.bundleIdentifier(in: ipa) ?? "")
        }
        if let app = target {
            // 1) keep the download that is about to be installed
            let version = IPAValidation.shortVersion(in: ipa) ?? app.version ?? "unknown"
            let packageName = IPAValidation.plistValue(in: ipa, key: "CFBundleDisplayName")
                ?? IPAValidation.plistValue(in: ipa, key: "CFBundleName")
            archiveIPA(at: ipa, appName: packageName ?? app.name, version: version)

            // 2) keep the build that is about to be replaced (ipa first, then a full snapshot)
            let backedUp = backupCurrentIPABeforeUpdate(app)
            Logger.shared.log("HandOff: app=\(app.name) ipaBackup=\(backedUp ? "ok" : "skipped")")
            if let folder = await snapshotCurrentBuild(app) {
                retainBackup(bundlePath: folder.path,
                             appName: app.name,
                             bundleID: app.bundleID,
                             version: app.version,
                             installPath: app.url.lastPathComponent)
            }
        }
        guard let root = customLiveContainerFolder else {
            sendNotification(title: L10n.t("缺少 LiveContainer 目录", "LiveContainer folder missing"),
                             body: L10n.t("请先在设置里选择 LiveContainer 目录。", "Choose it in Settings so updates can be installed."),
                             type: .error)
            return false
        }

        let fm = FileManager.default
        // LiveContainer deletes the .ipa it installed from (`installIpaFile` -> removeItem), so it
        // always gets a throwaway copy; the download stays in ipa_downloads.
        let staging = lcHandoffDirectory
            ?? fm.temporaryDirectory.appendingPathComponent("ShareStage", isDirectory: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let staged = staging.appendingPathComponent(ipa.lastPathComponent)
        try? fm.removeItem(at: staged)
        guard (try? fm.copyItem(at: ipa, to: staged)) != nil else {
            Logger.shared.error("HandOff: staging copy failed for \(ipa.lastPathComponent)")
            sendNotification(title: L10n.t("安装失败", "Install failed"),
                             body: L10n.t("无法准备 \(ipa.lastPathComponent)。", "Could not prepare \(ipa.lastPathComponent)."),
                             type: .error)
            return false
        }
        let payload = staged
        lastHandOffPath = staged.path

        var components = URLComponents(string: "livecontainer://install")
        // `queryItems` would percent-encode the already encoded file URL a second time (%20 -> %2520).
        let encoded = payload.absoluteString
            .replacingOccurrences(of: "&", with: "%26")
            .replacingOccurrences(of: "#", with: "%23")
        components?.percentEncodedQuery = "url=" + encoded
        guard let url = components?.url else { return false }
        isWaitingForExternalInstall = true
        Logger.shared.log("HandOff: opening LiveContainer for \(payload.lastPathComponent)")
        UIApplication.shared.open(url, options: [:]) { ok in
            if !ok {
                Task { @MainActor in
                    self.isWaitingForExternalInstall = false
                    Logger.shared.error("HandOff: LiveContainer did not accept \(url.absoluteString)")
                }
            }
        }

        // LC gives no callback, so watch the installed build until its version changes.
        let targetBundleID = target?.bundleID ?? IPAValidation.bundleIdentifier(in: ipa)
        if let targetBundleID {
            let oldVersion = installedApps.first(where: { $0.bundleID == targetBundleID })?.version
            watchInstalledVersion(for: targetBundleID, from: oldVersion)
        }
        return true
    }

    /// Copies the .ipa into ipa_backups right before it is installed. The download stays in
    /// ipa_downloads; this only restores the "keep the installer" copy that used to happen as a
    /// side effect of auto-extracting.
    func archiveIPABeforeInstall(_ file: URL, app: LocalApp) {
        // Name the copy after the package being installed: binding A to B's source used to save
        // B's build as "A_version.ipa".
        let version = IPAValidation.shortVersion(in: file) ?? app.version ?? "unknown"
        let packageName = IPAValidation.plistValue(in: file, key: "CFBundleDisplayName")
            ?? IPAValidation.plistValue(in: file, key: "CFBundleName")
        let name = (packageName?.isEmpty == false) ? packageName! : app.name
        let remote = remoteURLString(for: file)
        let isPre = (remote.map { prereleaseDownloadURLs.contains($0) } ?? false)
            || VersionText.looksPrerelease(version)
        archiveIPA(at: file, appName: name, version: version, isPrerelease: isPre)
        Logger.shared.log("Archive: \(name) \(version) prerelease=\(isPre)")
    }

    // MARK: - Backup & rollback

    enum BackupError: LocalizedError {
        case missingSnapshot
        case missingBundle
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingSnapshot: return L10n.t("备份文件已丢失", "The backup is gone")
            case .missingBundle: return L10n.t("备份里没有 .app", "The backup has no .app inside")
            case .copyFailed(let reason): return reason
            }
        }
    }

    /// True when a downloaded .ipa is older than the release that is being offered.
    /// When the installed build was created: the recorded release date, else the bundle's mtime.
    func installDate(for app: LocalApp) -> Date? {
        var dates: [Date] = []
        if let recorded = InstalledReleaseStore.shared.date(for: app.bundleID) { dates.append(recorded) }
        let plist = app.url.appendingPathComponent("Info.plist")
        if let bundle = (try? FileManager.default.attributesOfItem(atPath: plist.path)[.modificationDate]) as? Date {
            dates.append(bundle)
        }
        // Only evidence of an *install*: a freshly downloaded .ipa must not look like an install,
        // otherwise rolling-tag releases (same version, new build) are judged "already latest".
        return dates.max()
    }

    /// The .ipa in the download folder that matches this app and its installed version.
    func ipaInDownloads(matching app: LocalApp) -> URL? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: currentDownloadFolder, includingPropertiesForKeys: nil) else { return nil }
        for file in files where file.pathExtension.lowercased() == "ipa" {
            let meta = ipaMetadata(file)
            guard let bundleID = meta.bundleID, bundleID == app.bundleID else { continue }
            if let version = meta.version, let installed = app.version, version != installed {
                continue
            }
            return file
        }
        return nil
    }

    /// Copies the installed version's .ipa into the backup folder. Returns false when it is missing.
    @discardableResult
    func backupCurrentIPABeforeUpdate(_ app: LocalApp) -> Bool {
        guard backupIPABeforeUpdate else { return true }
        guard let ipa = ipaInDownloads(matching: app) else {
            Logger.shared.log("Backup current ipa: \(app.name) skipped (no ipa in downloads)")
            return false
        }
        Logger.shared.log("Backup current ipa: \(app.name) \(app.version ?? "?")")
        copyIPA(ipa, into: ipaCurrentBackupDirectory, appName: app.name,
                version: app.version, keeping: max(1, backupIPACount))
        return true
    }

    /// Copies `.app` + data container into `ipa_fullsnapshots/<App>_<版本>_<uuid>/`.
    @discardableResult
    func snapshotCurrentBuild(_ app: LocalApp) async -> URL? {
        guard fullSnapshotBeforeUpdate else { return nil }
        let fm = FileManager.default
        let root = fullSnapshotDirectory
        let version = app.version ?? "unknown"
        let folder = root.appendingPathComponent("\(app.name)_\(version)_\(UUID().uuidString.prefix(8))", isDirectory: true)
        let appURL = app.url
        let containers = UpdateBackup.containerFolders(in: appURL)
        let dataRoot = currentDataApplicationFolder

        let copied = await Task.detached(priority: .userInitiated) { () -> Bool in
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try fm.copyItem(at: appURL, to: folder.appendingPathComponent(appURL.lastPathComponent, isDirectory: true))
                if let dataRoot {
                    let dataDir = folder.appendingPathComponent("Data", isDirectory: true)
                    for name in containers {
                        let source = dataRoot.appendingPathComponent(name, isDirectory: true)
                        guard fm.fileExists(atPath: source.path) else { continue }
                        try? fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
                        try? fm.copyItem(at: source, to: dataDir.appendingPathComponent(name, isDirectory: true))
                    }
                }
                return true
            } catch {
                try? fm.removeItem(at: folder)
                return false
            }
        }.value

        guard copied else {
            Logger.shared.error("Snapshot failed for \(app.name)")
            return nil
        }
        Logger.shared.log("Snapshot: \(folder.lastPathComponent)")
        pruneSnapshots(appName: app.name, keeping: max(1, snapshotCount))
        return folder
    }

    func snapshots(for app: LocalApp) -> [URL] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: fullSnapshotDirectory,
                                                includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey])) ?? []
        return items.filter { item in
            guard (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
            return item.lastPathComponent.hasPrefix(app.name + "_")
        }.sorted {
            let l = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let r = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return l > r
        }
    }

    func listLatestBackups() -> [URL] { listFiles(in: ipaArchiveDirectory) }
    func listCurrentBackups() -> [URL] { listFiles(in: ipaCurrentBackupDirectory) }

    func clearLatestBackups() {
        for url in listLatestBackups() { try? FileManager.default.removeItem(at: url) }
        refreshFileList()
    }

    func clearCurrentBackups() {
        for url in listCurrentBackups() { try? FileManager.default.removeItem(at: url) }
        refreshFileList()
    }

    /// Every full snapshot folder, newest first (used by the download manager tab).
    func snapshotFolders() -> [URL] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: fullSnapshotDirectory,
                                                includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey])) ?? []
        return items.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }.sorted {
            let l = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let r = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return l > r
        }
    }

    func deleteSnapshot(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
        retainedBackups.removeAll { $0.backupPath == folder.path }
        refreshFileList()
        Logger.shared.log("Snapshot deleted: \(folder.lastPathComponent)")
    }

    func clearSnapshots() {
        for folder in snapshotFolders() { try? FileManager.default.removeItem(at: folder) }
        retainedBackups.removeAll()
        refreshFileList()
    }

    func ipaBackups(for app: LocalApp) -> [URL] {
        let fm = FileManager.default
        let items = [ipaArchiveDirectory, ipaCurrentBackupDirectory].flatMap {
            (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }
        return items.filter { $0.lastPathComponent.hasPrefix(app.name + "_") && $0.pathExtension.lowercased() == "ipa" }
            .sorted {
                let l = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let r = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return l > r
            }
    }

    private func pruneSnapshots(appName: String, keeping: Int) {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: fullSnapshotDirectory,
                                                includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let mine = items.filter { $0.lastPathComponent.hasPrefix(appName + "_") }
            .sorted {
                let l = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let r = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return l > r
            }
        for old in mine.dropFirst(keeping) { try? fm.removeItem(at: old) }
    }

    /// Moves a snapshot back over the installed build, keeping a temporary copy so a failure can be undone.
    func restoreSnapshot(_ folder: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { throw BackupError.missingSnapshot }
        guard let snapshotApp = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first(where: { $0.pathExtension == "app" }) else { throw BackupError.missingBundle }

        let appsFolder = currentAppsFolder
        let target = appsFolder.appendingPathComponent(snapshotApp.lastPathComponent)
        let temp = appsFolder.appendingPathComponent("Temp_restore_\(UUID().uuidString)")
        if fm.fileExists(atPath: target.path) {
            do { try fm.moveItem(at: target, to: temp) }
            catch { throw BackupError.copyFailed(error.localizedDescription) }
        }
        do {
            try fm.copyItem(at: snapshotApp, to: target)
        } catch {
            if fm.fileExists(atPath: temp.path) { try? fm.moveItem(at: temp, to: target) }
            throw BackupError.copyFailed(error.localizedDescription)
        }

        if let dataRoot = currentDataApplicationFolder {
            let dataDir = folder.appendingPathComponent("Data", isDirectory: true)
            if fm.fileExists(atPath: dataDir.path) {
                for name in UpdateBackup.containerFolders(in: target) {
                    let source = dataDir.appendingPathComponent(name, isDirectory: true)
                    guard fm.fileExists(atPath: source.path) else { continue }
                    let destination = dataRoot.appendingPathComponent(name, isDirectory: true)
                    let safe = fm.temporaryDirectory.appendingPathComponent("rollback_\(name)")
                    try? fm.removeItem(at: safe)
                    if fm.fileExists(atPath: destination.path) { try? fm.moveItem(at: destination, to: safe) }
                    do {
                        try fm.copyItem(at: source, to: destination)
                    } catch {
                        if fm.fileExists(atPath: safe.path) { try? fm.moveItem(at: safe, to: destination) }
                        throw BackupError.copyFailed(error.localizedDescription)
                    }
                }
            }
        }
        try? fm.removeItem(at: temp)
        refreshInstalledApps()
        Logger.shared.log("Rollback: restored \(folder.lastPathComponent)")
    }

    /// Marks that the install hand-off is in flight, so coming back refreshes the app list.
    /// True while a hand-off is in flight, so the UI can refuse a second tap.
    @Published var isHandingOff = false

    private var installWatchTimer: Timer?

    /// Polls the installed apps until `bundleID` reports a new version. LiveContainer has no
    /// callback, and multi-task installs do not always change the scene phase, so polling is the
    /// only reliable signal.
    func watchInstalledVersion(for bundleID: String,
                               from oldVersion: String?,
                               timeout: TimeInterval = 120,
                               onSettled: (() -> Void)? = nil) {
        isHandingOff = true
        installWatchTimer?.invalidate()
        let deadline = Date().addingTimeInterval(timeout)
        installWatchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                self.refreshInstalledApps()
                let current = self.installedApps.first { $0.bundleID == bundleID }
                let readable = current?.version?.isEmpty == false
                let changed = readable && (oldVersion == nil || current?.version != oldVersion)
                if changed {
                    timer.invalidate()
                    self.installWatchTimer = nil
                    self.isHandingOff = false
                    Logger.shared.log("Install watch: \(bundleID) -> \(current?.version ?? "?")")
                    await GitHubSourceCenter.shared.refresh(installedApps: self.installedApps, storeApps: [])
                    onSettled?()
                } else if Date() > deadline {
                    timer.invalidate()
                    self.installWatchTimer = nil
                    self.isHandingOff = false
                    Logger.shared.warn("Install watch: timeout for \(bundleID)")
                    onSettled?()
                }
            }
        }
    }

    /// Short polling for installs triggered from the download page: refresh until the set of
    /// installed bundle IDs changes, at most 30 s.
    func watchNewInstalls(timeout: TimeInterval = 30) {
        let before = Set(installedApps.map(\.bundleID))
        let deadline = Date().addingTimeInterval(timeout)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                self.refreshInstalledApps()
                let now = Set(self.installedApps.map(\.bundleID))
                if now != before || Date() > deadline {
                    timer.invalidate()
                    await GitHubSourceCenter.shared.refresh(installedApps: self.installedApps, storeApps: [])
                }
            }
        }
    }

    /// 0-byte leftovers from an interrupted download are invisible in every list but break installs.
    func cleanupBrokenFiles() {
        let fm = FileManager.default
        // Downloads only: the backup folder legitimately contains directories (snapshots), and a
        // directory's "size" often reads as 0 - that used to delete every snapshot on page open.
        guard let items = try? fm.contentsOfDirectory(at: currentDownloadFolder,
                                                     includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else { return }
        for item in items {
            guard let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]),
                  let isDirectory = values.isDirectory else { continue }
            guard !isDirectory else { continue }
            if (values.fileSize ?? 0) == 0 {
                try? fm.removeItem(at: item)
            }
        }
    }

    /// LiveContainer consumes the staged copy; anything left over is dead weight.
    func cleanupHandOffCopies(maxAge: TimeInterval = 600) {
        guard let dir = lcHandoffDirectory else { return }
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for item in items {
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            if Date().timeIntervalSince(modified) > maxAge {
                try? fm.removeItem(at: item)
            }
        }
    }

    /// Called when the app becomes active again: LiveContainer has finished (or rejected) the
    /// install, so let a running batch continue with the next app.
    func resumeAfterExternalInstall() {
        guard isWaitingForExternalInstall else { return }
        isWaitingForExternalInstall = false
        isHandingOff = false
        cleanupHandOffCopies(maxAge: 0)
        // The .ipa is kept: if the install was cancelled the user can try again from the list.
        refreshInstalledApps()
        if isBatchUpdating { advanceBatchUpdate() }
    }
    
    func convertToApp(file: URL) {
        if installViaLiveContainer {
            Task { _ = await handOffToLiveContainer(file) }
            return
        }
        Task {
            _ = await MainActor.run { self.extractingFiles.insert(file) }
            
            do {
                var accessActive = false
                if file.startAccessingSecurityScopedResource() {
                    accessActive = true
                }
                
                try await extractApp(from: file)
                
                if accessActive {
                    file.stopAccessingSecurityScopedResource()
                    accessActive = false
                }
                
                if self.pendingInstallation == nil {
                    _ = await MainActor.run {
                        self.extractingFiles.remove(file)
                        self.refreshFileList()
                        self.refreshInstalledApps()
                    }
                } else {
                     _ = await MainActor.run { self.extractingFiles.remove(file) }
                }
            } catch {
                print("Convert error: \(error)")
                _ = await MainActor.run { self.extractingFiles.remove(file) }
            }
        }
    }
    
    func importFile(at source: URL) {
        let dest = currentDownloadFolder.appendingPathComponent(source.lastPathComponent)
        do {
            if source.startAccessingSecurityScopedResource() {
                let access = true
                
                if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
                try FileManager.default.copyItem(at: source, to: dest)
                refreshFileList()
                
                if access { source.stopAccessingSecurityScopedResource() }
            }
        } catch {
            print("Import failed: \(error)")
        }
    }
    
    private func extractApp(from sourceURL: URL) async throws {
        let fileManager = FileManager.default
        let folder = self.currentAppsFolder
        if !fileManager.fileExists(atPath: folder.path) {
            try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        
        #if canImport(ZIPFoundation)
        let tempUnzipDir = folder.appendingPathComponent("Temp_" + UUID().uuidString)
        try fileManager.createDirectory(at: tempUnzipDir, withIntermediateDirectories: true)
        try fileManager.unzipItem(at: sourceURL, to: tempUnzipDir)
        
        let payloadDir = tempUnzipDir.appendingPathComponent("Payload")
        if fileManager.fileExists(atPath: payloadDir.path) {
            let contents = try fileManager.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil)
            if let appBundle = contents.first(where: { $0.pathExtension == "app" }) {
                
                var targetName = appBundle.lastPathComponent
                var bundleID = "unknown"
                var displayName = appBundle.deletingPathExtension().lastPathComponent
                var shortVersion = ""
                
                let plistURL = appBundle.appendingPathComponent("Info.plist")
                if let plistData = try? Data(contentsOf: plistURL),
                   let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] {
                    if let bid = plist["CFBundleIdentifier"] as? String {
                        bundleID = bid.trimmingCharacters(in: .whitespacesAndNewlines)
                        targetName = bundleID + ".app"
                    }
                    if let name = plist["CFBundleDisplayName"] as? String {
                        if !name.isEmpty { displayName = name }
                    } else if let name = plist["CFBundleName"] as? String {
                        if !name.isEmpty { displayName = name }
                    }
                    if let ver = plist["CFBundleShortVersionString"] as? String {
                        shortVersion = ver
                    }
                }
                
                // Keep a copy of the newest .ipa before the original gets moved or removed,
                // and remember which GitHub repository it came from.
                // NOTE: sourceURL is a local file:// path here, so the remote URL has to be
                // looked up - a file URL never parses as a github.com release link.
                let remoteURLString = self.remoteURLString(for: sourceURL)
                let downloadedFromPrerelease = remoteURLString.map { self.prereleaseDownloadURLs.contains($0) } ?? false
                let isPrereleaseDownload = downloadedFromPrerelease || VersionText.looksPrerelease(shortVersion)
                self.archiveIPA(at: sourceURL, appName: displayName, version: shortVersion, isPrerelease: isPrereleaseDownload)
                if let remoteURLString {
                    self.prereleaseDownloadURLs.remove(remoteURLString)
                    GitHubProvenanceStore.shared.proposeFromDownloadURL(remoteURLString, bundleID: bundleID)
                }
                
                if let existingApp = self.installedApps.first(where: { $0.bundleID == bundleID && bundleID != "unknown" }) {
                    _ = await MainActor.run {
                        self.pendingInstallation = PendingInstallation(
                            appName: existingApp.name, 
                            bundleID: bundleID,
                            tempPayloadURL: payloadDir, 
                            extractedAppURL: appBundle,
                            sourceArchiveURL: sourceURL,
                            existingApp: existingApp
                        )
                    }
                    return
                }
                
                var finalURL = folder.appendingPathComponent(targetName)
                if fileManager.fileExists(atPath: finalURL.path) {
                    let nameWithoutExt = finalURL.deletingPathExtension().lastPathComponent
                    var counter = 1
                    while fileManager.fileExists(atPath: finalURL.path) {
                        finalURL = folder.appendingPathComponent("\(nameWithoutExt)_\(counter).app")
                        counter += 1
                    }
                }
                
                try fileManager.moveItem(at: appBundle, to: finalURL)
                
                // Keep the downloaded .ipa; it is the user's copy.
                try? fileManager.removeItem(at: tempUnzipDir)
                
            } else { try? fileManager.removeItem(at: tempUnzipDir) }
        } else { try? fileManager.removeItem(at: tempUnzipDir) }
        #else
        if sourceURL.pathExtension.lowercased() == "ipa" {
            let zipURL = sourceURL.deletingPathExtension().appendingPathExtension("zip")
            if fileManager.fileExists(atPath: zipURL.path) { try fileManager.removeItem(at: zipURL) }
            try fileManager.moveItem(at: sourceURL, to: zipURL)
        }
        #endif
    }
    
    func finalizeInstallation(action: InstallAction) {
        guard let pending = pendingInstallation else { return }
        
        // Park the data pointer of the previous install before its bundle moves away.
        // reconcileDataMigrations() uses it if LiveContainer rebuilds the container.
        if case .updateExisting = action, let existing = pending.existingApp {
            let oldInfo = existing.url.appendingPathComponent("LCAppInfo.plist")
            if FileManager.default.fileExists(atPath: oldInfo.path) {
                LCDataMigration.shared.remember(plistURL: oldInfo,
                                                bundleID: existing.bundleID,
                                                appName: existing.name,
                                                installPath: existing.url.lastPathComponent)
            }
        }
        
        // A backup recorded by an older build (before data was migrated at install time) still
        // holds the LCAppInfo.plist that points at the real data containers.
        let legacyBackup = pendingBackups.first(where: { $0.bundleID == pending.bundleID })
        let keepPreviousVersion = keepAppBackups
        
        let fileManager = FileManager.default
        let folder = self.currentAppsFolder
        let downloadDir = self.currentDownloadFolder
        let backupDir = self.backupDirectory
        
        Task.detached(priority: .userInitiated) {
            do {
                switch action {
                case .installSeparate:
                    var targetName = pending.extractedAppURL.lastPathComponent
                    if !pending.bundleID.isEmpty && pending.bundleID != "unknown" {
                        targetName = pending.bundleID + ".app"
                    }
                    
                    var finalURL = folder.appendingPathComponent(targetName)
                    let nameWithoutExt = finalURL.deletingPathExtension().lastPathComponent
                    var counter = 1
                    while fileManager.fileExists(atPath: finalURL.path) {
                        finalURL = folder.appendingPathComponent("\(nameWithoutExt)_\(counter).app")
                        counter += 1
                    }
                    
                    try fileManager.moveItem(at: pending.extractedAppURL, to: finalURL)
                    
                case .updateExisting:
                    guard let existing = pending.existingApp else { break }
                    
                    let existingPath = existing.url
                    let lcInfoURL = existingPath.appendingPathComponent("LCAppInfo.plist")
                    let hadInfo = fileManager.fileExists(atPath: lcInfoURL.path)
                    
                    // Somewhere we can find an LCAppInfo.plist that still points at real data.
                    let legacyAppURL = legacyBackup.map {
                        backupDir.appendingPathComponent($0.backupPath).appendingPathComponent($0.originalInstallPath)
                    }
                    let legacyHasInfo = legacyAppURL.map {
                        fileManager.fileExists(atPath: $0.appendingPathComponent("LCAppInfo.plist").path)
                    } ?? false
                    
                    let backupUUID = UUID().uuidString
                    let destFolder = backupDir.appendingPathComponent(backupUUID)
                    var oldBundleURL: URL? = nil
                    
                    if hadInfo || legacyHasInfo {
                        // Park the current bundle so its LCAppInfo.plist survives the swap.
                        try fileManager.createDirectory(at: destFolder, withIntermediateDirectories: true)
                        if fileManager.fileExists(atPath: existingPath.path) {
                            let backupDest = destFolder.appendingPathComponent(existingPath.lastPathComponent)
                            try fileManager.moveItem(at: existingPath, to: backupDest)
                            oldBundleURL = backupDest
                        }
                    } else if fileManager.fileExists(atPath: existingPath.path) {
                        try fileManager.removeItem(at: existingPath)
                    }
                    
                    try fileManager.moveItem(at: pending.extractedAppURL, to: existingPath)
                    
                    // The legacy backup wins: the bundle we just replaced may already be a fresh
                    // install pointing at an empty container.
                    let migrationSource = (legacyHasInfo ? legacyAppURL : nil) ?? oldBundleURL
                    var migrated = false
                    if let source = migrationSource {
                        migrated = migrateLCAppInfo(from: source, to: existingPath)
                    }
                    
                    if migrated {
                        // Data is re-linked, so no post-launch verification is ever needed.
                        // Keep the previous build around silently for rollback instead of
                        // asking the user to deal with a "delete backup" prompt.
                        if keepPreviousVersion {
                            await MainActor.run {
                                self.retainBackup(bundlePath: backupUUID,
                                                  appName: existing.name,
                                                  bundleID: existing.bundleID,
                                                  version: existing.version,
                                                  installPath: existingPath.lastPathComponent)
                            }
                        } else {
                            try? fileManager.removeItem(at: destFolder)
                        }
                        if let legacy = legacyBackup {
                            await MainActor.run { self.discardBackup(legacy) }
                        }
                        await MainActor.run {
                            self.sendNotification(title: L10n.t("更新完成", "Update installed"),
                                                  body: L10n.t("\(existing.name) 已更新，原有数据保留。", "\(existing.name) updated, existing data kept."),
                                                  type: .success)
                        }
                    } else if hadInfo {
                        // Fallback: keep the old behaviour (launch once, then LBox verifies).
                        let backupRecord = AppBackup(
                            bundleID: existing.bundleID,
                            appName: existing.name,
                            version: existing.version,
                            backupPath: backupUUID,
                            originalInstallPath: existingPath.lastPathComponent,
                            date: Date(),
                            hadLCAppInfo: hadInfo
                        )
                        
                        await MainActor.run {
                            self.pendingBackups.append(backupRecord)
                            self.savePendingBackups()
                        }
                    } else {
                        try? fileManager.removeItem(at: destFolder)
                        if let legacy = legacyBackup {
                            await MainActor.run { self.discardBackup(legacy) }
                        }
                    }
                    
                case .cancel:
                    break
                }
            } catch {
                print("Finalize install error: \(error)")
            }
            
            let tempRoot = pending.tempPayloadURL.deletingLastPathComponent()
            try? fileManager.removeItem(at: tempRoot)
            
            if action != .cancel, pending.sourceArchiveURL.path.contains(downloadDir.path) {
                try? fileManager.removeItem(at: pending.sourceArchiveURL)
            }
            
            try? await Task.sleep(nanoseconds: 200_000_000)

            await MainActor.run {
                self.pendingInstallation = nil
                self.refreshFileList()
                self.refreshInstalledApps()
                self.reconcileDataMigrations()
                self.advanceBatchUpdate()
            }
        }
    }
    
    /// Extracting an .ipa into the Applications folder goes through Temp_<UUID>/Payload. If the
    /// install is interrupted (app killed, conflict dialog never answered) that folder survives
    /// with a full copy of the app inside it. Drop the ones that are clearly abandoned.
    func cleanupStaleTempDirectories(maxAge: TimeInterval = 600) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: currentAppsFolder,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let now = Date()
        for item in items where item.lastPathComponent.hasPrefix("Temp_") {
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(modified) > maxAge else { continue }
            try? fm.removeItem(at: item)
            Logger.shared.log("Cleanup: removed stale temp directory \(item.lastPathComponent)")
        }
    }
    
    /// Called on foreground and right after an install: if LiveContainer has already (re)created
    /// the container of an app we updated, move the previous data into it.
    func reconcileDataMigrations() {
        guard let dataRoot = currentDataApplicationFolder else { return }
        let appsFolder = currentAppsFolder
        Task {
            let restored = await LCDataMigration.shared.reconcile(appsFolder: appsFolder, dataRoot: dataRoot)
            guard !restored.isEmpty else { return }
            for name in restored {
                sendNotification(title: L10n.t("数据已恢复", "Data restored"),
                                 body: L10n.t("\(name)：已把原有数据合并回来。", "\(name): existing data was carried over."),
                                 type: .success)
            }
            refreshInstalledApps()
        }
    }
    
    private func startAccessing(_ url: URL) -> Bool {
        return url.startAccessingSecurityScopedResource()
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let sourceURL = downloadTask.originalRequest?.url else { return }
        let fileManager = FileManager.default
        let stagingURL = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(sourceURL.pathExtension)
        
        do {
            if fileManager.fileExists(atPath: stagingURL.path) { try fileManager.removeItem(at: stagingURL) }
            try fileManager.moveItem(at: location, to: stagingURL)
        } catch {
            Task { @MainActor in self.downloadStates[sourceURL] = nil }
            return
        }
        
        Task { @MainActor in
            do {
                let manager = FileManager.default
                // A security-scoped bookmark can stop resolving after an overwrite install or in a
                // second scene; re-acquire before writing so the move does not fail with "no permission".
                if let root = self.customRootFolder {
                    _ = root.startAccessingSecurityScopedResource()
                }
                let folder = self.currentDownloadFolder
                if !manager.fileExists(atPath: folder.path) {
                    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                
                var finalName = sourceURL.lastPathComponent
                if sourceURL.pathExtension.isEmpty {
                    finalName += ".ipa"
                }
                // Prefer the app's display name from the package itself: store sources often ship
                // assets with no human name ("1_6_3.ipa"), which produced files like "1_6_3_1.6.3.ipa".
                let packageName = IPAValidation.plistValue(in: stagingURL, key: "CFBundleDisplayName")
                    ?? IPAValidation.plistValue(in: stagingURL, key: "CFBundleName")
                let packageVersion = IPAValidation.shortVersion(in: stagingURL)
                let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
                func clean(_ value: String) -> String {
                    value.components(separatedBy: invalid).joined(separator: "_")
                }
                if let packageName, !packageName.isEmpty {
                    let base = clean(packageName)
                    if let packageVersion, !packageVersion.isEmpty {
                        finalName = "\(base)_\(clean(packageVersion)).ipa"
                    } else {
                        finalName = "\(base).ipa"
                    }
                } else {
                    let nameWithoutExtension = (finalName as NSString).deletingPathExtension
                    let looksVersioned = nameWithoutExtension.range(of: "[0-9]+\\.[0-9]+", options: .regularExpression) != nil
                    if !looksVersioned, finalName.lowercased().hasSuffix(".ipa"),
                       let packageVersion, !packageVersion.isEmpty {
                        finalName = "\(nameWithoutExtension)_\(clean(packageVersion)).ipa"
                    }
                }
                let finalURL = folder.appendingPathComponent(finalName)
                if manager.fileExists(atPath: finalURL.path) { try manager.removeItem(at: finalURL) }
                try manager.moveItem(at: stagingURL, to: finalURL)
                let attributes = try? manager.attributesOfItem(atPath: finalURL.path)
                let finishedSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                self.recordDownload(url: sourceURL, fileName: finalName, state: .finished, bytes: finishedSize)
                NotificationCenter.default.post(name: DownloadManager.downloadFinishedNotification,
                                                object: finalURL,
                                                userInfo: ["remote": sourceURL.absoluteString])
                // Remember where this file really came from; provenance/GitHub binding relies on it.
                self.remoteURLsByLocalPath[finalURL.path] = sourceURL.absoluteString
                var map = self.remoteLocalMap
                map[sourceURL.absoluteString] = finalURL.path
                self.remoteLocalMap = map
                
                self.sendNotification(title: L10n.t("下载完成", "Download complete"), body: L10n.t("\(finalName) 已下载。", "\(finalName) has been downloaded."), type: .success)
                
                // Downloads stay passive: the row has to walk 下载 -> 安装 -> 最新 by itself, and
                // installing is an explicit tap. Nothing is unzipped or deleted here.
                if self.isBatchUpdating {
                    self.advanceBatchUpdate()
                }
                
                self.downloadStates[sourceURL] = nil
                self.tasks[sourceURL] = nil
                self.clearResumeData(for: sourceURL)
                self.refreshFileList()
                self.refreshInstalledApps()
            } catch {
                self.downloadStates[sourceURL] = nil
                Logger.shared.error("Download failed: \(sourceURL.absoluteString) - \(error.localizedDescription)")
                self.recordDownload(url: sourceURL,
                                    fileName: sourceURL.lastPathComponent,
                                    state: .failed,
                                    bytes: 0,
                                    message: error.localizedDescription)
                self.refreshFileList()
                if let fname = sourceURL.lastPathComponent as String?, let furl = self.currentDownloadFolder.appendingPathComponent(fname) as URL? {
                    self.extractingFiles.remove(furl)
                }
                // Never leave a batch run stuck on a single failure.
                if self.isBatchUpdating {
                    self.sendNotification(title: L10n.t("更新失败", "Update failed"), body: L10n.t("跳过 \(self.batchCurrentName)。", "Skipping \(self.batchCurrentName)."), type: .error)
                    self.advanceBatchUpdate()
                }
            }
        }
    }
    
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let sourceURL = downloadTask.originalRequest?.url else { return }
        let progress = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0.0
        Task { @MainActor in 
            self.downloadStates[sourceURL] = .downloading(progress: progress, written: totalBytesWritten, total: totalBytesExpectedToWrite)
        }
    }
    
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let sourceURL = task.originalRequest?.url else { return }
        if let error = error as NSError? {
            if error.code == NSURLErrorCancelled {
                if let resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                    Task { @MainActor in
                        self.storeResumeData(resumeData, for: sourceURL)
                        self.downloadStates[sourceURL] = .paused
                    }
                } else {
                    Task { @MainActor in self.downloadStates[sourceURL] = nil }
                }
                return
            }
            if let resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                Task { @MainActor in
                    self.storeResumeData(resumeData, for: sourceURL)
                    self.downloadStates[sourceURL] = .paused
                }
            } else {
                Task { @MainActor in
                    self.downloadStates[sourceURL] = nil
                    self.recordDownload(url: sourceURL,
                                        fileName: sourceURL.lastPathComponent,
                                        state: .failed,
                                        bytes: 0,
                                        message: error.localizedDescription)
                    if self.isBatchUpdating {
                        self.sendNotification(title: L10n.t("更新失败", "Update failed"), body: L10n.t("跳过 \(self.batchCurrentName)。", "Skipping \(self.batchCurrentName)."), type: .error)
                        self.advanceBatchUpdate()
                    }
                }
            }
        }
    }
    
    nonisolated func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        if let url = task.originalRequest?.url {
            Task { @MainActor in self.downloadStates[url] = .waitingForConnection }
        }
    }
    
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            if let handler = self.backgroundCompletionHandler {
                self.backgroundCompletionHandler = nil
                handler()
            }
        }
    }
}

