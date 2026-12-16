//
//  AppData.swift
//  LBox
//
//  Created by Alexey Olendor on 12/3/25.
//

import Foundation
import Combine
import SwiftUI

// MARK: - Models

enum RepoFetchStatus: Equatable, Sendable, Hashable {
    case idle
    case waiting
    case loading
    case success
    case error(String)
}

// MARK: - Sorting Enums
enum AppSortOption: String, CaseIterable, Identifiable {
    case name = "Name"
    case nameReverse = "Name (Z-A)"
    case version = "Version"
    case date = "Release date"
    
    var id: String { rawValue }
}

enum RepoSortOption: String, CaseIterable, Identifiable {
    case standard = "Default"
    case name = "Name"
    case nameReverse = "Name (Z-A)"
    case version = "Version"
    case date = "Release date"

    var id: String { rawValue }
}

struct AppItem: Codable, Identifiable, Hashable, Sendable {
    // Modified ID to include sourceRepoName for uniqueness
    var id: String {
        if let repo = sourceRepoName {
            return "\(repo)|\(downloadURL)"
        }
        return downloadURL
    }
    let name: String
    let bundleIdentifier: String
    let version: String
    let versionDate: String?
    let size: Int64?
    let downloadURL: String
    let iconURL: String?
    let localizedDescription: String?
    let screenshotURLs: [String]
    
    var sourceRepoName: String? = nil

    /// AltStore sources write `versionDate` with wildly different precision. Parsing it keeps the
    /// "Date" sort stable even when a source is sloppy (`2024/5/1`, missing time, etc.).
    nonisolated var parsedVersionDate: Date? {
        guard let raw = versionDate?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: raw) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: raw) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd", "yyyy/MM/dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }
    
    enum CodingKeys: String, CodingKey {
        case name, bundleIdentifier, bundleID
        case version, versionDate, size, downloadURL
        case iconURL, icon
        case localizedDescription
        case screenshotURLs, screenshots
        case sourceRepoName
        case versions
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        
        if let bid = try? container.decode(String.self, forKey: .bundleIdentifier) {
            bundleIdentifier = bid
        } else if let bid = try? container.decode(String.self, forKey: .bundleID) {
            bundleIdentifier = bid
        } else {
            bundleIdentifier = "unknown.bundle.id"
        }
        
        // Some sources (StikDebug, a few community repos) only expose the build inside
        // versions[] and leave the app-level version/downloadURL out entirely.
        struct VersionEntry: Decodable {
            let version: String?
            let date: String?
            let downloadURL: String?
            let size: Int64?
        }
        let versionEntries = (try? container.decode([VersionEntry].self, forKey: .versions)) ?? []
        let newest = versionEntries.first
        
        let directVersion: String? = ((try? container.decodeIfPresent(String.self, forKey: .version)) ?? nil)
        let directDate: String? = ((try? container.decodeIfPresent(String.self, forKey: .versionDate)) ?? nil)
        let directSize: Int64? = ((try? container.decodeIfPresent(Int64.self, forKey: .size)) ?? nil)
        let directURL: String? = ((try? container.decodeIfPresent(String.self, forKey: .downloadURL)) ?? nil)
        version = directVersion ?? newest?.version ?? "0"
        versionDate = directDate ?? newest?.date
        size = directSize ?? newest?.size
        downloadURL = directURL ?? newest?.downloadURL ?? ""
        
        if let iUrl = try? container.decode(String.self, forKey: .iconURL) {
            iconURL = iUrl
        } else {
            iconURL = try container.decodeIfPresent(String.self, forKey: .icon)
        }
        
        localizedDescription = try container.decodeIfPresent(String.self, forKey: .localizedDescription)
        
        if let screens = try? container.decode([String].self, forKey: .screenshotURLs) {
            screenshotURLs = screens
        } else if let screens = try? container.decode([String].self, forKey: .screenshots) {
            screenshotURLs = screens
        } else {
            screenshotURLs = []
        }
        
        sourceRepoName = try container.decodeIfPresent(String.self, forKey: .sourceRepoName)
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(bundleIdentifier, forKey: .bundleIdentifier)
        try container.encode(version, forKey: .version)
        try container.encode(versionDate, forKey: .versionDate)
        try container.encode(size, forKey: .size)
        try container.encode(downloadURL, forKey: .downloadURL)
        try container.encode(iconURL, forKey: .iconURL)
        try container.encode(localizedDescription, forKey: .localizedDescription)
        try container.encode(screenshotURLs, forKey: .screenshotURLs)
        try container.encode(sourceRepoName, forKey: .sourceRepoName)
    }
}

// Represents an installed .app in the Applications folder
struct LocalApp: Identifiable, Hashable {
    var id: String { url.path }
    let name: String
    let bundleID: String
    let version: String?
    let url: URL
    let iconURL: URL? // Local file URL to the icon if found
}

struct MetaData: Codable, Sendable {
    let repoName: String?
    let repoIcon: String?
}

struct RepoResponse: Codable, Sendable {
    let name: String
    let identifier: String?
    let iconURL: String?
    let META: MetaData?
    let apps: [AppItem]
    
    var bestIconURL: String? {
        return iconURL ?? META?.repoIcon
    }
}

struct ExportableRepo: Codable {
    let name: String
    let url: URL?
    let isEnabled: Bool?
    let children: [ExportableRepo]?
    let repoListURL: URL?
    
    init(_ repo: SavedRepo, onlyEnabled: Bool = false) {
        self.name = repo.name
        self.url = repo.url
        if onlyEnabled { self.isEnabled = nil } else { self.isEnabled = repo.isEnabled }
        self.repoListURL = repo.repoListURL
        
        // If this is a remote folder (has repoListURL), do not include children in export
        if repo.repoListURL != nil {
            self.children = nil
        } else if let kids = repo.children {
            let filtered = onlyEnabled ? kids.filter { $0.hasEnabledContent } : kids
            self.children = filtered.map { ExportableRepo($0, onlyEnabled: onlyEnabled) }
        } else {
            self.children = nil
        }
    }
    
    enum CodingKeys: String, CodingKey {
        case name, url, isEnabled, children
        case repoListURL = "childrenUrl"
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.url = try container.decodeIfPresent(URL.self, forKey: .url)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.children = try container.decodeIfPresent([ExportableRepo].self, forKey: .children)
        self.repoListURL = try container.decodeIfPresent(URL.self, forKey: .repoListURL)
    }
    
    func toSavedRepo() -> SavedRepo {
        let enabled = isEnabled ?? true
        if repoListURL != nil || children != nil {
            // If it has children or is a remote folder
            let mappedChildren = children?.map { $0.toSavedRepo() } ?? []
            var folder = SavedRepo(folderName: name, children: mappedChildren, repoListURL: repoListURL)
            folder.isEnabled = enabled
            return folder
        } else {
            return SavedRepo(url: url ?? URL(string: "about:blank")!, name: name, isEnabled: enabled)
        }
    }
}

/// Result of one import in 设置 › 数据还原.
struct RestoreSummary {
    var added = 0
    var replaced = 0
    var skipped = 0
    var note: String? = nil
}

struct SavedRepo: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var url: URL?
    var iconURL: String?
    var isEnabled: Bool
    var children: [SavedRepo]?
    var appCount: Int = 0
    
    var repoListURL: URL? // URL for subscription folder source
    
    // Cache the apps to persist between launches
    var cachedApps: [AppItem]? = nil
    
    var fetchStatus: RepoFetchStatus = .idle
    
    var isFolder: Bool { children != nil }
    var isRemoteFolder: Bool { repoListURL != nil }
    
    var totalAppCount: Int {
        if let children = children {
            return children.reduce(0) { $0 + $1.totalAppCount }
        } else {
            return isEnabled ? appCount : 0
        }
    }
    
    // Counts the number of repos (leaves) inside recursively
    var totalRepoCount: Int {
        if let children = children {
            return children.reduce(0) { $0 + $1.totalRepoCount }
        } else {
            return 1
        }
    }
    
    var hasEnabledContent: Bool {
        if !isEnabled { return false }
        if let children = children { return children.contains { $0.hasEnabledContent } }
        return true
    }
    
    var hasDisabledContentRecursive: Bool {
        if !isEnabled { return true }
        if let children = children { return children.contains { $0.hasDisabledContentRecursive } }
        return false
    }
    
    func allURLs(onlyEnabled: Bool = false) -> String {
        if onlyEnabled && !isEnabled { return "" }
        if let children = children {
            return children.map { $0.allURLs(onlyEnabled: onlyEnabled) }.filter { !$0.isEmpty }.joined(separator: "\n")
        } else if let url = url {
            return url.absoluteString
        }
        return ""
    }

    enum CodingKeys: String, CodingKey {
        case id, name, url, iconURL, isEnabled, children, appCount, cachedApps
        case repoListURL = "childrenUrl"
    }
    
    init(url: URL, name: String? = nil, iconURL: String? = nil, isEnabled: Bool = true, appCount: Int = 0) {
        self.id = url.absoluteString; self.url = url; self.name = name ?? "Unknown"; self.iconURL = iconURL; self.isEnabled = isEnabled; self.children = nil; self.appCount = appCount
        self.repoListURL = nil
        self.cachedApps = nil
    }
    
    init(folderName: String, children: [SavedRepo] = [], repoListURL: URL? = nil, isEnabled: Bool = true) {
        self.id = UUID().uuidString; self.name = folderName; self.url = nil; self.iconURL = nil; self.isEnabled = true; self.children = children; self.appCount = 0
        self.repoListURL = repoListURL
        self.cachedApps = nil
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let idVal = try? container.decode(String.self, forKey: .id) { self.id = idVal }
        else if let urlVal = try? container.decode(URL.self, forKey: .url) { self.id = urlVal.absoluteString }
        else { self.id = UUID().uuidString }
        
        self.url = try container.decodeIfPresent(URL.self, forKey: .url)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Unknown"
        self.iconURL = try container.decodeIfPresent(String.self, forKey: .iconURL)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.children = try container.decodeIfPresent([SavedRepo].self, forKey: .children)
        self.appCount = try container.decodeIfPresent(Int.self, forKey: .appCount) ?? 0
        self.cachedApps = try container.decodeIfPresent([AppItem].self, forKey: .cachedApps)
        self.repoListURL = try container.decodeIfPresent(URL.self, forKey: .repoListURL)
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id); try container.encode(name, forKey: .name); try container.encode(url, forKey: .url)
        try container.encode(iconURL, forKey: .iconURL); try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(children, forKey: .children); try container.encode(appCount, forKey: .appCount)
        try container.encode(cachedApps, forKey: .cachedApps)
        try container.encode(repoListURL, forKey: .repoListURL)
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(id); hasher.combine(name); hasher.combine(url); hasher.combine(iconURL)
        hasher.combine(isEnabled); hasher.combine(children); hasher.combine(appCount); hasher.combine(fetchStatus)
        hasher.combine(repoListURL)
    }
    
    static func == (lhs: SavedRepo, rhs: SavedRepo) -> Bool {
        return lhs.id == rhs.id && lhs.name == rhs.name && lhs.url == rhs.url && lhs.iconURL == rhs.iconURL &&
               lhs.isEnabled == rhs.isEnabled && lhs.children == rhs.children && lhs.appCount == rhs.appCount && lhs.fetchStatus == rhs.fetchStatus &&
               lhs.repoListURL == rhs.repoListURL
    }
}

actor Semaphore {
    private var count: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(_ count: Int) { self.count = count }
    func wait() async { if count > 0 { count -= 1 } else { await withCheckedContinuation { waiters.append($0) } } }
    func signal() { if !waiters.isEmpty { waiters.removeFirst().resume() } else { count += 1 } }
}

@MainActor
class AppStoreViewModel: ObservableObject {
    @Published var savedRepos: [SavedRepo] = []
    @Published var displayApps: [AppItem] = []
    @Published var allAppsByVariant: [String: [AppItem]] = [:]
    
    @Published var searchText: String = ""
    @Published var isLoading = false
    @Published var selectedRepoID: String? = nil
    
    // Updates
    @Published var availableUpdates: [String: String] = [:] // BundleID -> Latest Version
    
    // Sort Options
    @Published var appSortOrder: AppSortOption = .name {
        didSet {
            // Trigger async refresh when sort changes
            Task { await refreshDisplayApps() }
        }
    }
    @Published var repoSortOrder: RepoSortOption = .standard {
        didSet {
            UserDefaults.standard.set(repoSortOrder.rawValue, forKey: "kRepoSortOrder")
            sortRepos()
        }
    }
    
    // NEW: Strict Grouping Setting to separate apps by source/details
    @Published var strictGrouping: Bool = true {
        didSet {
            UserDefaults.standard.set(strictGrouping, forKey: "kStrictGrouping")
            Task { await refreshDisplayApps() }
        }
    }
    
    // Track fetch progress
    @Published var fetchProgress: Int = 0
    @Published var fetchTotal: Int = 0
    
    @Published var filteredApps: [AppItem] = []
    private var cancellables = Set<AnyCancellable>()
    
    @Published var isAutoUnzipEnabled: Bool = false { didSet { UserDefaults.standard.set(isAutoUnzipEnabled, forKey: "kAutoUnzipEnabled") } }
    private let kSavedReposKey = "kSavedReposKey"
    
    // MARK: - Persistence Path
    private var reposFileURL: URL {
        // Use Application Support so it isn't visible in user's Documents/Downloads
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("repos.json")
    }
    
    init() {
        self.isAutoUnzipEnabled = UserDefaults.standard.bool(forKey: "kAutoUnzipEnabled")
        if let storedSort = UserDefaults.standard.string(forKey: "kRepoSortOrder"),
           let option = RepoSortOption(rawValue: storedSort) {
            self.repoSortOrder = option
        }
        
        // Initialize Strict Grouping (Default to true)
        if UserDefaults.standard.object(forKey: "kStrictGrouping") != nil {
            self.strictGrouping = UserDefaults.standard.bool(forKey: "kStrictGrouping")
        } else {
            self.strictGrouping = true
        }
        
        loadRepos()
        setupSearchSubscription()
    }
    
    private func setupSearchSubscription() {
        Publishers.CombineLatest3(
            $searchText.debounce(for: .milliseconds(300), scheduler: DispatchQueue.main),
            $displayApps,
            $selectedRepoID
        )
        .receive(on: DispatchQueue.global(qos: .userInitiated))
        .map { (text, apps, repoID) -> [AppItem] in
            let appsFromRepo = (repoID == nil) ? apps : apps.filter { $0.sourceRepoName == repoID }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return appsFromRepo
            } else {
                return appsFromRepo.filter {
                    $0.name.localizedCaseInsensitiveContains(text) ||
                    $0.bundleIdentifier.localizedCaseInsensitiveContains(text)
                }
            }
        }
        .receive(on: DispatchQueue.main)
        .assign(to: &$filteredApps)
    }
    
    // MARK: - Update Logic
    
    func checkForUpdates(installedApps: [LocalApp]) {
        Task {
            // Flatten all enabled apps from repos
            let allStoreApps = getEnabledLeafRepos().flatMap { $0.cachedApps ?? [] }
            
            // Group store apps by Bundle ID and find latest version
            var latestStoreVersions: [String: String] = [:] // BundleID : Version
            
            for app in allStoreApps {
                let bid = app.bundleIdentifier
                if bid.isEmpty || bid == "unknown" { continue }
                
                if let currentBest = latestStoreVersions[bid] {
                    if compareVersions(app.version, currentBest) == .orderedDescending {
                        latestStoreVersions[bid] = app.version
                    }
                } else {
                    latestStoreVersions[bid] = app.version
                }
            }
            
            // Compare with installed apps
            var newUpdates: [String: String] = [:]
            for installed in installedApps {
                guard let currentVer = installed.version else { continue }
                if let latestVer = latestStoreVersions[installed.bundleID] {
                    if compareVersions(latestVer, currentVer) == .orderedDescending {
                        newUpdates[installed.bundleID] = latestVer
                    }
                }
            }
            
            let finalUpdates = newUpdates
            await MainActor.run {
                self.availableUpdates = finalUpdates
            }
        }
    }
    
    func compareVersions(_ v1: String, _ v2: String) -> ComparisonResult {
        return v1.compare(v2, options: .numeric)
    }
    
    // MARK: - Update Source Resolution
    
    /// Finds the newest store entry (from enabled repositories) that matches a bundle ID.
    /// This is what lets LBox resolve the download URL/source for an already installed app.
    func bestStoreItem(for bundleID: String) -> AppItem? {
        guard !bundleID.isEmpty, bundleID != "unknown" else { return nil }
        let allStoreApps = getEnabledLeafRepos().flatMap { $0.cachedApps ?? [] }
        let candidates = allStoreApps.filter {
            $0.bundleIdentifier == bundleID && URL(string: $0.downloadURL) != nil
        }
        return candidates.sorted {
            $0.version.compare($1.version, options: .numeric) == .orderedDescending
        }.first
    }
    
    /// Every installed app that has a newer version available, as store items ready to download.
    func updatableItems(for installedApps: [LocalApp]) -> [AppItem] {
        var result: [AppItem] = []
        var seen = Set<String>()
        for installed in installedApps {
            guard let current = installed.version else { continue }
            guard let latest = bestStoreItem(for: installed.bundleID) else { continue }
            guard latest.version.compare(current, options: .numeric) == .orderedDescending else { continue }
            if seen.contains(installed.bundleID) { continue }
            seen.insert(installed.bundleID)
            result.append(latest)
        }
        return result
    }
    
    // MARK: - Repo Management
    
    /// Older builds shipped a different SideStore URL. Built-in defaults only apply to a fresh
    /// install, so an in-place upgrade needs the stored list rewritten once.
    private func migrateDeprecatedSources() {
        let upgrades: [String: String] = [
            "https://sidestore.io/apps.json": "https://community-apps.sidestore.io/sidecommunity.json"
        ]
        
        func rewrite(_ list: [SavedRepo]) -> ([SavedRepo], Bool) {
            var changed = false
            var out: [SavedRepo] = []
            for var repo in list {
                if let raw = repo.url?.absoluteString, let replacement = upgrades[raw],
                   let newURL = URL(string: replacement) {
                    repo = SavedRepo(url: newURL, name: repo.name, isEnabled: repo.isEnabled)
                    changed = true
                }
                if let kids = repo.children {
                    let (newKids, kidsChanged) = rewrite(kids)
                    if kidsChanged {
                        repo.children = newKids
                        changed = true
                    }
                }
                out.append(repo)
            }
            return (out, changed)
        }
        
        let (updated, changed) = rewrite(savedRepos)
        guard changed else { return }
        savedRepos = updated
        saveRepos()
        Task { await fetchAllRepos() }
    }
    
    func loadRepos() {
        let fileManager = FileManager.default
        
        // 0. Migration from Documents (Visible to User) -> Application Support (Hidden)
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("repos.json")
            
        if fileManager.fileExists(atPath: documentsURL.path) {
            do {
                print("Migrating repos.json to Application Support...")
                let destFolder = reposFileURL.deletingLastPathComponent()
                try fileManager.createDirectory(at: destFolder, withIntermediateDirectories: true)
                
                // If destination exists for some reason, remove it
                if fileManager.fileExists(atPath: reposFileURL.path) {
                    try fileManager.removeItem(at: reposFileURL)
                }
                
                try fileManager.moveItem(at: documentsURL, to: reposFileURL)
            } catch {
                print("Migration failed: \(error)")
            }
        }
        
        // 1. Try loading from File (Application Support)
        if let data = try? Data(contentsOf: reposFileURL),
           let decoded = try? JSONDecoder().decode([SavedRepo].self, from: data) {
            savedRepos = decoded
            sortRepos()
            migrateDeprecatedSources()
            promoteBundledSourceFolder()
            applyRecommendedOffOnce()
            return
        }
        
        // 2. Migration: Try loading from UserDefaults (Legacy)
        if let data = UserDefaults.standard.data(forKey: kSavedReposKey),
           let decoded = try? JSONDecoder().decode([SavedRepo].self, from: data) {
            print("Migrating repos from UserDefaults to File...")
            savedRepos = decoded
            sortRepos()
            migrateDeprecatedSources()
            promoteBundledSourceFolder()
            applyRecommendedOffOnce()
            // Save to new file location
            saveRepos()
            // Clean up old storage
            UserDefaults.standard.removeObject(forKey: kSavedReposKey)
            return
        }
        
        // 3. Fallback
        resetReposToDefault()
    }
    
    /// The bundled sources can be numerous; leave them off until the user asks for them.
    /// Runs once per install so an intentional "on" is never overridden afterwards.
    private func applyRecommendedOffOnce() {
        let key = "kBuiltinsOffAppliedV3"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let bundledNames = ["recommended", "推荐", "推荐源"]
        var changed = false
        // The bundled list can also be seeded as four top-level repos (no folder), so match the
        // URLs from default_repos.csv as well.
        var bundledURLs = Set<String>()
        if let path = Bundle.main.path(forResource: "default_repos", ofType: "csv"),
           let text = try? String(contentsOfFile: path, encoding: .utf8) {
            for line in text.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                bundledURLs.insert(trimmed)
            }
        }
        for index in savedRepos.indices where savedRepos[index].isEnabled {
            let name = savedRepos[index].name.lowercased()
            let url = savedRepos[index].url?.absoluteString ?? ""
            if bundledNames.contains(name) || bundledURLs.contains(url)
                || bundledURLs.contains(url.hasSuffix("/") ? String(url.dropLast()) : url) {
                savedRepos[index].isEnabled = false
                changed = true
            }
        }
        UserDefaults.standard.set(true, forKey: key)
        if changed {
            saveRepos()
            Logger.shared.log("Repos: bundled sources disabled on first launch")
        }
    }

    /// The built-in sources used to live inside a "Recommended" folder. Flattening it keeps the
    /// new source-manager header as the only title, and each child keeps the state it effectively
    /// had (a disabled folder means disabled children).
    private func promoteBundledSourceFolder() {
        let bundledNames: Set<String> = ["recommended", "推荐", "推荐源"]
        var promoted = 0
        var flattened: [SavedRepo] = []
        for repo in savedRepos {
            guard repo.repoListURL == nil,
                  let children = repo.children,
                  bundledNames.contains(repo.name.lowercased()) else {
                flattened.append(repo)
                continue
            }
            for child in children {
                var promotedChild = child
                promotedChild.isEnabled = repo.isEnabled && child.isEnabled
                flattened.append(promotedChild)
            }
            promoted += children.count
        }
        guard promoted > 0 else { return }
        backupReposFile()
        savedRepos = flattened
        saveRepos()
        Logger.shared.log("Repos: promoted \(promoted) built-in sources out of the folder")
    }

    private func backupReposFile() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: reposFileURL.path) else { return }
        let backup = reposFileURL.deletingPathExtension().appendingPathExtension("json.bak")
        try? fm.removeItem(at: backup)
        try? fm.copyItem(at: reposFileURL, to: backup)
    }

    func getEnabledLeafRepos() -> [SavedRepo] {
        func flatten(_ nodes: [SavedRepo]) -> [SavedRepo] {
            var result: [SavedRepo] = []
            for node in nodes {
                if !node.isEnabled { continue }
                if let children = node.children { result.append(contentsOf: flatten(children)) }
                else { result.append(node) }
            }
            return result
        }
        let leaves = flatten(savedRepos)
        if repoSortOrder == .name {
            return leaves.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return leaves
    }
    
    func repoExists(_ id: String) -> Bool {
        func check(_ nodes: [SavedRepo]) -> Bool {
            for node in nodes {
                if node.id == id { return true }
                if let children = node.children { if check(children) { return true } }
            }
            return false
        }
        return check(savedRepos)
    }
    
    func getRepo(_ id: String) -> SavedRepo? {
        func find(_ nodes: [SavedRepo]) -> SavedRepo? {
            for node in nodes {
                if node.id == id { return node }
                if let children = node.children { if let found = find(children) { return found } }
            }
            return nil
        }
        return find(savedRepos)
    }
    
    func getRepos(in parentID: String?) -> [SavedRepo] {
        if let parentID = parentID {
            let kids = getRepo(parentID)?.children ?? []
            return sortNodes(kids)
        } else {
            return sortNodes(savedRepos)
        }
    }
    
    private func sortNodes(_ nodes: [SavedRepo]) -> [SavedRepo] {
        var sorted = nodes
        if repoSortOrder == .name {
            sorted.sort { (lhs, rhs) -> Bool in
                if lhs.isFolder && !rhs.isFolder { return true }
                if !lhs.isFolder && rhs.isFolder { return false }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
        return sorted
    }
    
    func updateNode(_ node: SavedRepo) {
        func update(_ nodes: inout [SavedRepo]) {
            for i in 0..<nodes.count {
                if nodes[i].id == node.id { nodes[i] = node; return }
                if nodes[i].isFolder { update(&nodes[i].children!) }
            }
        }
        update(&savedRepos)
    }
    
    func updateRepoStatus(id: String, status: RepoFetchStatus) {
        func update(_ nodes: inout [SavedRepo]) -> Bool {
            for i in 0..<nodes.count {
                if nodes[i].id == id { nodes[i].fetchStatus = status; return true }
                if nodes[i].isFolder { if update(&nodes[i].children!) { return true } }
            }
            return false
        }
        _ = update(&savedRepos)
    }
    
    func setRepoEnabled(id: String, enabled: Bool) {
        func update(_ nodes: inout [SavedRepo]) {
            for i in 0..<nodes.count {
                if nodes[i].id == id { nodes[i].isEnabled = enabled; return }
                if nodes[i].isFolder { update(&nodes[i].children!) }
            }
        }
        update(&savedRepos); saveRepos()
        if enabled { Task { await fetchRepo(id: id); await refreshDisplayApps() } }
        else { Task { await refreshDisplayApps() } }
    }
    
    func addRepo(url: URL, parentID: String? = nil) {
        let id = url.absoluteString
        if repoExists(id) { return }
        let newRepo = SavedRepo(url: url)
        if let pid = parentID {
            func insert(_ nodes: inout [SavedRepo]) -> Bool {
                for i in 0..<nodes.count {
                    if nodes[i].id == pid {
                       if nodes[i].repoListURL != nil { return false } // Cannot add repo manually to remote folder
                       if nodes[i].children == nil { nodes[i].children = [] }
                       nodes[i].children?.append(newRepo)
                       return true
                    }
                    if nodes[i].isFolder { if insert(&nodes[i].children!) { return true } }
                }
                return false
            }
            _ = insert(&savedRepos)
        } else { savedRepos.append(newRepo) }
        saveRepos()
        Task { await fetchRepo(id: id); await refreshDisplayApps() }
    }
    
    func addFolder(name: String, parentID: String?, repoListURL: URL? = nil) {
        let folder = SavedRepo(folderName: name, repoListURL: repoListURL)
        if let pid = parentID {
            func insert(_ nodes: inout [SavedRepo]) -> Bool {
                for i in 0..<nodes.count {
                    if nodes[i].id == pid {
                        // Cannot add folder manually to a remote folder
                       if nodes[i].repoListURL != nil { return false }
                       
                       if nodes[i].children == nil { nodes[i].children = [] }
                       nodes[i].children?.append(folder)
                       return true
                    }
                    if nodes[i].isFolder { if insert(&nodes[i].children!) { return true } }
                }
                return false
            }
            _ = insert(&savedRepos)
        } else { savedRepos.append(folder) }
        saveRepos()
        
        // If it's a remote folder, fetch immediately AND fetch its apps
        if let _ = repoListURL {
            Task { await fetchRemoteFolderList(folderID: folder.id, fetchApps: true) }
        }
    }
    
    func renameRepo(id: String, newName: String) {
        func update(_ nodes: inout [SavedRepo]) {
            for i in 0..<nodes.count {
                if nodes[i].id == id { nodes[i].name = newName; return }
                if nodes[i].isFolder { update(&nodes[i].children!) }
            }
        }
        update(&savedRepos); saveRepos()
    }
    
    func deleteRepo(id: String) {
        func remove(_ nodes: inout [SavedRepo]) {
            nodes.removeAll(where: { $0.id == id })
            for i in 0..<nodes.count {
                if nodes[i].isFolder { remove(&nodes[i].children!) }
            }
        }
        remove(&savedRepos); saveRepos()
        Task { await refreshDisplayApps() }
    }
    
    func moveRepo(id: String, toParentId: String?) {
        if let target = toParentId, isDescendant(childId: target, parentId: id) { return }
        var itemToMove: SavedRepo?
        func remove(_ nodes: inout [SavedRepo]) -> Bool {
            for i in 0..<nodes.count {
                if nodes[i].id == id { itemToMove = nodes.remove(at: i); return true }
                if nodes[i].isFolder { if remove(&nodes[i].children!) { return true } }
            }
            return false
        }
        guard remove(&savedRepos), let item = itemToMove else { return }
        if let targetId = toParentId {
            func insert(_ nodes: inout [SavedRepo]) -> Bool {
                for i in 0..<nodes.count {
                    if nodes[i].id == targetId {
                        if nodes[i].repoListURL != nil { return false } // Block move to remote folder
                        if nodes[i].children == nil { nodes[i].children = [] }
                        nodes[i].children?.append(item)
                        return true
                    }
                    if nodes[i].isFolder { if insert(&nodes[i].children!) { return true } }
                }
                return false
            }
            if !insert(&savedRepos) { savedRepos.append(item) }
        } else { savedRepos.append(item) }
        saveRepos()
    }
    
    private func isDescendant(childId: String, parentId: String) -> Bool {
        if childId == parentId { return true }
        var parentNode: SavedRepo?
        func find(_ nodes: [SavedRepo]) {
            for node in nodes {
                if node.id == parentId { parentNode = node; return }
                if let children = node.children { find(children) }
            }
        }
        find(savedRepos)
        if let p = parentNode {
            func has(_ nodes: [SavedRepo]) -> Bool {
                for node in nodes {
                    if node.id == childId { return true }
                    if let children = node.children { if has(children) { return true } }
                }
                return false
            }
            return p.children?.contains(where: { has([$0]) }) ?? false
        }
        return false
    }
    
    func getFolderTargets(excludingId: String) -> [SavedRepo] {
        func collect(_ nodes: [SavedRepo]) -> [SavedRepo] {
            var res: [SavedRepo] = []
            for node in nodes {
                if node.id == excludingId { continue } // Can't move into itself
                if node.isFolder {
                    // Can't move into remote folder
                    if node.repoListURL == nil {
                        res.append(node)
                        if let children = node.children { res.append(contentsOf: collect(children)) }
                    }
                }
            }
            return res
        }
        return collect(savedRepos)
    }

    func sortRepos() {
        func newestVersion(_ repo: SavedRepo) -> String {
            repo.cachedApps?.compactMap { $0.version }.max {
                $0.compare($1, options: .numeric) == .orderedAscending
            } ?? ""
        }
        func newestDate(_ repo: SavedRepo) -> Date {
            let dates = repo.cachedApps?.compactMap { app -> Date? in
                guard let raw = app.versionDate else { return nil }
                return ISO8601DateFormatter().date(from: raw)
            } ?? []
            return dates.max() ?? .distantPast
        }
        func sort(_ nodes: inout [SavedRepo]) {
            nodes.sort { (lhs, rhs) -> Bool in
                if lhs.isFolder && !rhs.isFolder { return true }
                if !lhs.isFolder && rhs.isFolder { return false }
                switch repoSortOrder {
                case .name:
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                case .nameReverse:
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedDescending
                case .version:
                    return newestVersion(lhs).compare(newestVersion(rhs), options: .numeric) == .orderedDescending
                case .date:
                    return newestDate(lhs) > newestDate(rhs)
                case .standard:
                    return false
                }
            }
            for i in 0..<nodes.count where nodes[i].isFolder {
                if var children = nodes[i].children {
                    sort(&children)
                    nodes[i].children = children
                }
            }
        }
        sort(&savedRepos)
    }
    
    func saveRepos() {
        sortRepos()
        let snapshot = savedRepos
        
        // Use synchronous file write to ensure data persistence immediately.
        // UserDefaults had size limits and async issues causing data loss.
        do {
            let data = try JSONEncoder().encode(snapshot)
            // Ensure directory exists
            let folder = reposFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            
            try data.write(to: reposFileURL, options: .atomic)
        } catch {
            print("Failed to save repos to file: \(error)")
        }
    }
    
    func exportReposJSON(onlyEnabled: Bool = false) -> String? {
        let exportable = savedRepos.map { ExportableRepo($0, onlyEnabled: onlyEnabled) }
        guard let data = try? JSONEncoder().encode(exportable) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    
    func exportSingleRepoJSON(_ repo: SavedRepo, onlyEnabled: Bool = false) -> String? {
        let exportable = ExportableRepo(repo, onlyEnabled: onlyEnabled)
        guard let data = try? JSONEncoder().encode(exportable) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    
    func exportReposURLList(onlyEnabled: Bool = false) -> String {
        return savedRepos.map { $0.allURLs(onlyEnabled: onlyEnabled) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    
    /// Import used by 设置 › 数据还原 › 我的源文件: merge by URL, never delete existing sources,
    /// and skip the local feed files (their paths are re-created by the app itself).
    func importReposMerging(_ text: String) -> RestoreSummary {
        var summary = RestoreSummary()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            summary.skipped = 1
            return summary
        }

        var candidates: [SavedRepo] = []
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8) else {
                summary.skipped = 1
                return summary
            }
            if let exported = try? JSONDecoder().decode([ExportableRepo].self, from: data) {
                candidates = exported.map { $0.toSavedRepo() }
            } else if let single = try? JSONDecoder().decode(ExportableRepo.self, from: data) {
                candidates = [single.toSavedRepo()]
            } else if let full = try? JSONDecoder().decode([SavedRepo].self, from: data) {
                candidates = full
            } else {
                summary.skipped = 1
                return summary
            }
        } else {
            for raw in trimmed.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                let fixed = line.lowercased().hasPrefix("http") ? line : "https://" + line
                if let url = URL(string: fixed), url.host != nil {
                    candidates.append(SavedRepo(url: url))
                } else {
                    summary.skipped += 1
                }
            }
        }

        var existingURLs = Set<String>()
        func collect(_ nodes: [SavedRepo]) {
            for node in nodes {
                if let url = node.url { existingURLs.insert(url.absoluteString) }
                if let children = node.children { collect(children) }
            }
        }
        collect(savedRepos)

        func leaves(_ repo: SavedRepo) -> [SavedRepo] {
            if repo.repoListURL == nil, let children = repo.children {
                return children.flatMap { leaves($0) }
            }
            return repo.url == nil ? [] : [repo]
        }

        var added: [SavedRepo] = []
        for candidate in candidates.flatMap({ leaves($0) }) {
            guard let url = candidate.url else {
                summary.skipped += 1
                continue
            }
            if Self.isLocalFeedURL(url) || existingURLs.contains(url.absoluteString) {
                summary.skipped += 1
                continue
            }
            existingURLs.insert(url.absoluteString)
            added.append(candidate)
        }

        summary.added = added.count
        if !added.isEmpty {
            savedRepos.append(contentsOf: added)
            saveRepos()
            Task { await fetchAllRepos() }
        }
        Logger.shared.log("Restore repos: added \(summary.added), skipped \(summary.skipped)")
        return summary
    }

    /// The two feed files are owned by the app; importing them would bake in a path that changes.
    static func isLocalFeedURL(_ url: URL) -> Bool {
        if url.isFileURL { return true }
        let name = url.lastPathComponent.lowercased()
        return name == "bound_feed.json" || name == "external_feed.json"
    }

    func resetReposToDefault() {
        // Use the list that ships inside the app, so the defaults never depend on a remote
        // server that can disappear. Falls back to the upstream list only if the bundled
        // file is missing.
        var children: [SavedRepo] = []
        if let path = Bundle.main.path(forResource: "default_repos", ofType: "csv"),
           let text = try? String(contentsOfFile: path, encoding: .utf8) {
            let urls = text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            for item in urls {
                if let url = URL(string: item) {
                    children.append(SavedRepo(url: url))
                }
            }
        }
        
        if children.isEmpty,
           let url = URL(string: "https://lolendor.github.io/LBox/default_repos.csv") {
            savedRepos = [SavedRepo(folderName: "Recommended", repoListURL: url)]
            saveRepos()
            Task { await fetchAllRepos() }
            return
        }
        
        // Seed the bundled sources as top-level rows: the source manager header is the only title,
        // so there is no extra "Recommended" row to strip later. They start enabled so the first
        // fetch fills in names and app counts; the first-launch migration turns bundled defaults
        // off afterwards.
        savedRepos = children
        saveRepos()
        Task { await fetchAllRepos() }
    }
    
    func fetchRemoteFolderList(folderID: String, fetchApps: Bool = false) async {
        guard let folder = getRepo(folderID), let listURL = folder.repoListURL else { return }
        updateRepoStatus(id: folderID, status: .loading)
        
        do {
            let (data, _) = try await URLSession.shared.data(from: listURL)
            guard let string = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
            let lines = string.components(separatedBy: .newlines)
            
            var newChildren: [SavedRepo] = []
            let existingKids = folder.children ?? []
            
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                     let fixed = (!trimmed.lowercased().hasPrefix("http") ? "https://" + trimmed : trimmed)
                     if let u = URL(string: fixed) {
                        // Attempt to preserve state (cache, names, enabled) if it existed before
                        if let existing = existingKids.first(where: { $0.url?.absoluteString == u.absoluteString }) {
                             newChildren.append(existing)
                        } else {
                            newChildren.append(SavedRepo(url: u))
                        }
                     }
                }
            }
            
            // Inline update
            func updateChildren(id: String, children: [SavedRepo]) {
                func scan(_ nodes: inout [SavedRepo]) {
                    for i in 0..<nodes.count {
                        if nodes[i].id == id {
                            nodes[i].children = children
                            nodes[i].fetchStatus = .success
                            return
                        }
                        if nodes[i].isFolder { scan(&nodes[i].children!) }
                    }
                }
                scan(&savedRepos)
            }
            
            // Update the structure only
            if !newChildren.isEmpty {
                 await MainActor.run {
                     updateChildren(id: folderID, children: newChildren)
                 }
            }
            
            // If explicitly asked (e.g. addFolder), fetch the apps for these children now.
            // fetchAllRepos passes false to avoid double-fetching.
            if fetchApps {
                let childrenToFetch = newChildren.filter { $0.url != nil && $0.isEnabled }
                await withTaskGroup(of: Void.self) { group in
                    for child in childrenToFetch {
                        group.addTask {
                            await self.fetchRepo(id: child.id, saveAfter: false)
                        }
                    }
                }
                saveRepos()
                await refreshDisplayApps()
            }
            
        } catch {
            print("Remote folder fetch error: \(error)")
            await MainActor.run {
                updateRepoStatus(id: folderID, status: .error(error.localizedDescription))
            }
        }
    }
    
    func fetchRepo(id: String, saveAfter: Bool = true) async {
        guard let repo = getRepo(id), let url = repo.url else { return }
        updateRepoStatus(id: id, status: .loading)
        
        do {
            let data: Data
            if url.isFileURL {
                // `URLSession` refuses file URLs; "my bindings" is exactly that.
                data = try Data(contentsOf: url)
            } else {
                var request = URLRequest(url: url)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                (data, _) = try await URLSession.shared.data(for: request)
            }
            
            // Offload decoding to background thread
            let (decoded, apps) = try await Task.detached {
                let decoded = try JSONDecoder().decode(RepoResponse.self, from: data)
                var seen = Set<String>()
                let apps = decoded.apps
                    .filter { seen.insert("\($0.bundleIdentifier)|\($0.name)|\($0.downloadURL)").inserted }
                    .map { var app = $0; app.sourceRepoName = decoded.name; return app }
                return (decoded, apps)
            }.value
            
            var updatedRepo = repo
            updatedRepo.name = decoded.name
            if let bestIcon = decoded.bestIconURL {
                updatedRepo.iconURL = bestIcon
            } else if let appIcon = decoded.apps.first(where: { ($0.iconURL ?? "").isEmpty == false })?.iconURL {
                // Some sources (apps.altstore.io) only declare icons per app, never for the source.
                updatedRepo.iconURL = appIcon
            }
            updatedRepo.appCount = decoded.apps.count
            updatedRepo.fetchStatus = .success
            updatedRepo.cachedApps = apps
            updateNode(updatedRepo)
        } catch {
            print("Failed to fetch \(url): \(error)")
            Logger.shared.error("Repo fetch failed (\(repo.name)): \(error.localizedDescription)")
            // A failed local file read must not disable the source: it would vanish from the store
            // entirely (getEnabledLeafRepos filters disabled nodes) until the user turns it back on.
            var failed = repo
            // Keep the source enabled: disabling it made it vanish from the store (and its
            // switch turned off in Manage sources) after a single failed fetch.
            failed.fetchStatus = .error(error.localizedDescription)
            updateNode(failed)
        }
        
        // Conditionally save
        if saveAfter {
            saveRepos()
        }
    }
    
    func fetchAllRepos() async {
        isLoading = true
        
        // 1. Update Remote Folders first
        func findRemoteFolders(_ nodes: [SavedRepo]) -> [SavedRepo] {
            var res: [SavedRepo] = []
            for node in nodes {
                if node.repoListURL != nil { res.append(node) }
                if let children = node.children { res.append(contentsOf: findRemoteFolders(children)) }
            }
            return res
        }
        let remoteFolders = findRemoteFolders(savedRepos)
        if !remoteFolders.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for folder in remoteFolders {
                    group.addTask { await self.fetchRemoteFolderList(folderID: folder.id, fetchApps: false) }
                }
            }
        }
        
        // 2. Update Leaf Repos
        let leafRepos = getEnabledLeafRepos()
        
        fetchTotal = leafRepos.count
        fetchProgress = 0
        
        for repo in leafRepos { updateRepoStatus(id: repo.id, status: .waiting) }
        let semaphore = Semaphore(3)
        await withTaskGroup(of: Void.self) { group in
            for repo in leafRepos {
                group.addTask {
                    await semaphore.wait()
                    defer { Task { await semaphore.signal() } }
                    await self.fetchRepo(id: repo.id, saveAfter: false)
                    await MainActor.run { self.fetchProgress += 1 }
                }
            }
        }
        
        // Save once at the end
        saveRepos()
        
        await refreshDisplayApps()
        isLoading = false
    }
    
    // Helper for consistent key generation across processes
    nonisolated static func generateGroupingKey(for app: AppItem, strict: Bool) -> String {
        if strict {
            // Combine bundleID (or url) + name + repo + description to enforce strict separation
            let bid = (app.bundleIdentifier != "unknown" && !app.bundleIdentifier.isEmpty) ? app.bundleIdentifier : app.downloadURL
            let name = app.name
            let repo = app.sourceRepoName ?? ""
            let desc = app.localizedDescription ?? ""
            return "\(bid)|#|\(name)|#|\(repo)|#|\(desc)"
        } else {
            // Default grouping: Only Bundle Identifier matters
            if app.bundleIdentifier != "unknown" && !app.bundleIdentifier.isEmpty {
                return app.bundleIdentifier
            }
            return app.downloadURL
        }
    }
    
    func refreshDisplayApps() async {
        let enabled = getEnabledLeafRepos()
        var allApps: [AppItem] = []
        for repo in enabled { if let cache = repo.cachedApps { allApps.append(contentsOf: cache) } }
        await processApps(allApps)
    }
    
    private func processApps(_ apps: [AppItem]) async {
        let sortOrder = self.appSortOrder
        let isStrict = self.strictGrouping // Capture for detached task
        
        // Offload heavy sorting/filtering to background
        let (grouped, displayList) = await Task.detached(priority: .userInitiated) {
            // Group using the helper
            let grouped = Dictionary(grouping: apps) { app in
                AppStoreViewModel.generateGroupingKey(for: app, strict: isStrict)
            }
            
            var representatives: [AppItem] = []
            for (_, versions) in grouped {
                // Latest version based on version string comparison (or date)
                if let latest = versions.sorted(by: {
                    // Try numeric comparison first, fallback to date
                    let v1 = $0.version
                    let v2 = $1.version
                    if v1 != v2 {
                        return v1.compare(v2, options: .numeric) == .orderedDescending
                    }
                    return ($0.parsedVersionDate ?? .distantPast) > ($1.parsedVersionDate ?? .distantPast)
                }).first {
                    representatives.append(latest)
                }
            }
            
            let sorted = representatives.sorted { lhs, rhs in
                switch sortOrder {
                case .name:
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                case .nameReverse:
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedDescending
                case .version:
                    if lhs.version != rhs.version {
                        return lhs.version.compare(rhs.version, options: .numeric) == .orderedDescending
                    }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                case .date:
                    let lDate = lhs.parsedVersionDate ?? .distantPast
                    let rDate = rhs.parsedVersionDate ?? .distantPast
                    if lDate != rDate { return lDate > rDate }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
            }
            return (grouped, sorted)
        }.value
        
        self.allAppsByVariant = grouped
        self.displayApps = displayList
    }
    
    // Updated to use the correct key logic
    func getVersions(for app: AppItem) -> [AppItem] {
        let key = AppStoreViewModel.generateGroupingKey(for: app, strict: self.strictGrouping)
        guard let list = allAppsByVariant[key] else { return [] }
        
        return list.sorted {
            $0.version.compare($1.version, options: .numeric) == .orderedDescending
        }
    }
}

