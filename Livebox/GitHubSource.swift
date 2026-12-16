//
//  GitHubSource.swift
//  LBox
//
//  GitHub release tracking for installed apps.
//
//  Flow:
//  1. resolver proposes a repository for an installed app
//     (exact download URL -> store download URL -> GitHub search)
//  2. the proposal stays "pending" until the user confirms it in the UI
//  3. only confirmed repositories are used to check for updates
//

import Foundation
import Combine

// MARK: - Models

struct GitHubSourceRef: Codable, Hashable, Sendable {
    let owner: String
    let repo: String

    var slug: String { "\(owner)/\(repo)" }

    var webURL: String { "https://github.com/\(owner)/\(repo)" }

    var releasesURL: URL? {
        URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=50")
    }
}

struct GitHubRelease: Codable, Sendable, Identifiable {
    struct Asset: Codable, Sendable {
        let name: String
        let browserDownloadURL: String
        let size: Int?
        let updatedAt: String?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
            case updatedAt = "updated_at"
        }

        var updatedDate: Date? { ISO8601DateFormatter().date(from: updatedAt ?? "") }
    }

    let id: Int
    let tagName: String
    let name: String?
    let prerelease: Bool
    let draft: Bool
    let publishedAt: String?
    let body: String?
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case id
        case tagName = "tag_name"
        case name
        case prerelease
        case draft
        case publishedAt = "published_at"
        case body
        case assets
    }

    var version: String { VersionText.normalize(tagName) }

    /// `published_at`, falling back to the newest asset timestamp (same release, re-uploaded asset).
    var publishedDate: Date? {
        if let raw = publishedAt, let date = ISO8601DateFormatter().date(from: raw) { return date }
        let dates = assets.compactMap { $0.updatedDate }
        return dates.max()
    }

    /// Best .ipa asset of this release, preferring one whose file name matches the app.
    func ipaAsset(matching appName: String?) -> Asset? {
        let ipaAssets = assets.filter { $0.name.lowercased().hasSuffix(".ipa") }
        guard !ipaAssets.isEmpty else { return nil }
        if let appName, !appName.isEmpty {
            let needle = appName.lowercased().replacingOccurrences(of: " ", with: "")
            if let match = ipaAssets.first(where: {
                $0.name.lowercased().replacingOccurrences(of: " ", with: "").contains(needle)
            }) {
                return match
            }
        }
        return ipaAssets.first
    }
}

struct GitHubUpdateInfo: Equatable, Sendable {
    enum Kind: String, Sendable {
        case stable
        case prerelease
    }

    let kind: Kind
    let version: String
    let downloadURL: String
    let tag: String
    /// Release date, used when the tag is not a number (nightly, build-42, ...).
    var publishedAt: Date? = nil
    /// Release body, shown in the App Store-style update sheet.
    var notes: String? = nil
}

/// How the repository was found, shown to the user before confirming.
enum SourceConfidence: String, Codable, Sendable {
    case download
    case store
    case search
    case manual

    var label: String {
        switch self {
        case .download: return "下载记录"
        case .store: return "源匹配"
        case .search: return "搜索匹配"
        case .manual: return "手动"
        }
    }

    var isExact: Bool {
        self != .search
    }
}

/// Result of looking a repository up before binding it by hand.
enum SourceLookupOutcome {
    case ok(SourcePreview)
    case noAsset
    case failed(String)
}

/// Preview of a repository before binding it by hand.
struct SourcePreview: Equatable {
    let version: String
    let isPrerelease: Bool
    let assetName: String?
    var publishedAt: Date? = nil
}

enum SourceState: String, Codable, Sendable {
    case pending
    case confirmed
    case ignored
}

struct BoundSource: Codable, Sendable {
    var ref: GitHubSourceRef
    var state: SourceState
    var confidence: SourceConfidence
    var updatedAt: Date
    /// Last known display name, so the bound feed still shows "Fushi" after the app is deleted.
    var appName: String? = nil
}

/// Transfer payload for exporting/importing bindings between installs.
struct GitHubBindingsExport: Codable {
    var version: Int
    var bindings: [String: BoundSource]
}

/// A proposal waiting for the user's confirmation.
struct SourceCandidate: Identifiable, Equatable {
    var id: String { bundleID }
    let bundleID: String
    let appName: String
    let iconURL: URL?
    let ref: GitHubSourceRef
    let confidence: SourceConfidence
    let latestVersion: String?
    let latestAssetURL: String?
    let latestAssetName: String?
    let latestIsPrerelease: Bool
}

// MARK: - Version helpers

enum VersionText {
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        // Semver build metadata (`1.3.1+0`) must not affect ordering: the package reports `1.3.1`,
        // so keeping `+0` made every check think an update was available.
        if let plus = s.firstIndex(of: "+") {
            s = String(s[..<plus])
        }
        return s
    }

    /// True when the version starts with a digit, i.e. it can be ordered against another number.
    static func isNumeric(_ raw: String) -> Bool {
        let s = normalize(raw)
        guard let first = s.first else { return false }
        return first.isNumber
    }

    /// Heuristic for store version strings like "2.0.0-beta.1", "1.4-rc2", "nightly".
    static func isPrerelease(_ raw: String) -> Bool {
        let s = normalize(raw).lowercased()
        for marker in ["alpha", "beta", "rc", "preview", "pre", "dev", "nightly", "snapshot",
                       "canary", "insider", "test"] {
            if s.contains(marker) { return true }
        }
        if let dash = s.firstIndex(of: "-") {
            let tail = s[s.index(after: dash)...]
            if !tail.isEmpty, !tail.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        }
        return false
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = normalize(candidate)
        let b = normalize(current)
        if a.isEmpty { return false }
        if b.isEmpty { return true }
        // An installed version like "nightly" or "build-42" cannot be ordered against "3.8.0":
        // comparing the strings would report "nightly" as newer and hide every real update.
        if let first = b.first, !first.isNumber { return true }
        if a == b { return false }
        return a.compare(b, options: .numeric) == .orderedDescending
    }

    /// Fallback only: used when the GitHub API flag is not available.
    static func looksPrerelease(_ raw: String) -> Bool {
        let s = raw.lowercased()
        let markers = ["alpha", "beta", "rc", "preview", "pre", "dev", "nightly", "canary"]
        for marker in markers {
            if s.contains(marker) { return true }
        }
        return false
    }
}

// MARK: - Link parsing

enum GitHubLink {
    /// Extracts owner/repo from any GitHub release, API or archive URL.
    static func sourceRef(from urlString: String) -> GitHubSourceRef? {
        guard let url = URL(string: urlString), let host = url.host?.lowercased() else { return nil }
        let parts = url.path.split(separator: "/").map { String($0) }
        guard !parts.isEmpty else { return nil }

        if host == "github.com" || host == "www.github.com" {
            guard parts.count >= 2 else { return nil }
            if parts.count == 2 {
                return makeRef(parts[0], parts[1])
            }
            let section = parts[2]
            if section == "releases" || section == "archive" || section == "raw" || section == "blob" {
                return makeRef(parts[0], parts[1])
            }
            return nil
        }

        if host == "api.github.com" {
            guard parts.count >= 3, parts[0] == "repos" else { return nil }
            return makeRef(parts[1], parts[2])
        }

        return nil
    }

    static func makeRef(_ owner: String, _ repo: String) -> GitHubSourceRef? {
        var name = repo
        if name.hasSuffix(".git") { name = String(name.dropLast(4)) }
        guard !owner.isEmpty, !name.isEmpty else { return nil }
        return GitHubSourceRef(owner: owner, repo: name)
    }

    /// Accepts a full GitHub URL, a releases URL, or a bare "owner/repo".
    static func parseLoose(_ text: String) -> GitHubSourceRef? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        if let ref = sourceRef(from: candidate) {
            return ref
        }

        let parts = trimmed.split(separator: "/")
        if parts.count == 2 {
            return makeRef(String(parts[0]), String(parts[1]))
        }
        return nil
    }
}

// MARK: - Network

enum GitHubAPIError: LocalizedError {
    case http(Int)
    case rateLimited
    case badPayload

    var errorDescription: String? {
        switch self {
        case .rateLimited:
            return "GitHub API 限额已用尽（未填 token 时每小时 60 次）"
        case .http(let code):
            return "GitHub 返回 HTTP \(code)"
        case .badPayload:
            return "无法解析 GitHub 的返回内容"
        }
    }
}

/// What `GET /rate_limit` (plus an optional `GET /user`) says about a token. The limit itself is
/// the only way to tell a real token (5000/h) from the anonymous 60/h.
struct GitHubTokenInfo {
    let login: String?
    let limit: Int?
    let used: Int?
}

/// Search failures must be distinguishable: "no results" and "rate limited" lead to very
/// different messages, and the anonymous limit is as low as 10 searches per minute.
enum GitHubSearchOutcome {
    case found([GitHubSourceRef])
    case rateLimited
    case failed(String)
}

enum GitHubAPI {
    static func fetchReleases(_ ref: GitHubSourceRef, token: String?) async throws -> [GitHubRelease] {
        guard let url = ref.releasesURL else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Livebox", forHTTPHeaderField: "User-Agent")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            if http.statusCode == 403 || http.statusCode == 429 {
                throw GitHubAPIError.rateLimited
            }
            throw GitHubAPIError.http(http.statusCode)
        }
        guard let releases = try? JSONDecoder().decode([GitHubRelease].self, from: data) else {
            throw GitHubAPIError.badPayload
        }
        return releases
    }

    static func searchRepositories(_ query: String, token: String?) async -> GitHubSearchOutcome {
        guard var comps = URLComponents(string: "https://api.github.com/search/repositories") else {
            return .failed("bad url")
        }
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "per_page", value: "8")
        ]
        guard let url = comps.url else { return .failed("bad url") }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Livebox", forHTTPHeaderField: "User-Agent")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("no response") }
            if http.statusCode == 403 || http.statusCode == 429 { return .rateLimited }
            guard http.statusCode < 400 else { return .failed("HTTP \(http.statusCode)") }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = json["items"] as? [[String: Any]] else {
                return .failed("bad payload")
            }

            var refs: [GitHubSourceRef] = []
            for item in items {
                guard let fullName = item["full_name"] as? String else { continue }
                let pieces = fullName.split(separator: "/")
                guard pieces.count == 2 else { continue }
                if let ref = GitHubLink.makeRef(String(pieces[0]), String(pieces[1])) {
                    refs.append(ref)
                }
            }
            return .found(refs)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// `GET /rate_limit` is cheap and does not count against the core limit. A 401 means the token
    /// is bad; a token that cannot read `/user` is still valid, it just has no login name to show.
    static func validateToken(_ token: String) async throws -> GitHubTokenInfo {
        func get(_ url: URL) async throws -> [String: Any] {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Livebox", forHTTPHeaderField: "User-Agent")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw GitHubAPIError.badPayload }
            if http.statusCode == 401 { throw GitHubAPIError.http(401) }
            guard http.statusCode < 400 else { throw GitHubAPIError.http(http.statusCode) }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw GitHubAPIError.badPayload
            }
            return json
        }

        let limits = try await get(URL(string: "https://api.github.com/rate_limit")!)
        let core = (limits["resources"] as? [String: Any])?["core"] as? [String: Any]
        var login: String?
        if let user = try? await get(URL(string: "https://api.github.com/user")!) {
            login = user["login"] as? String
        }
        return GitHubTokenInfo(login: login, limit: core?["limit"] as? Int, used: core?["used"] as? Int)
    }
}

// MARK: - Provenance store

@MainActor
final class GitHubProvenanceStore: ObservableObject {
    static let shared = GitHubProvenanceStore()

    @Published private(set) var sources: [String: BoundSource] = [:]

    private let storageURL: URL

    init() {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.storageURL = folder.appendingPathComponent("github_sources.json")
        load()
    }

    func binding(for bundleID: String) -> BoundSource? {
        sources[bundleID]
    }

    func confirmedSource(for bundleID: String) -> GitHubSourceRef? {
        guard let bound = sources[bundleID], bound.state == .confirmed else { return nil }
        return bound.ref
    }

    func setRef(_ ref: GitHubSourceRef, state: SourceState, confidence: SourceConfidence, for bundleID: String) {
        guard !bundleID.isEmpty, bundleID != "unknown" else { return }
        sources[bundleID] = BoundSource(ref: ref, state: state, confidence: confidence,
                                        updatedAt: Date(), appName: sources[bundleID]?.appName)
        save()
    }

    /// Written every time the app is seen installed; never cleared on uninstall.
    func setAppName(_ name: String, for bundleID: String) {
        guard !name.isEmpty, var bound = sources[bundleID], bound.appName != name else { return }
        bound.appName = name
        sources[bundleID] = bound
        save()
    }

    func setState(_ state: SourceState, for bundleID: String) {
        guard var bound = sources[bundleID] else { return }
        bound.state = state
        bound.updatedAt = Date()
        sources[bundleID] = bound
        save()
    }

    func removeBinding(for bundleID: String) {
        guard sources[bundleID] != nil else { return }
        sources.removeValue(forKey: bundleID)
        save()
    }

    /// Exact provenance: the .ipa was downloaded from this URL.
    /// A confirmed binding is permanent and is never downgraded automatically.
    func proposeFromDownloadURL(_ urlString: String, bundleID: String) {
        guard let ref = GitHubLink.sourceRef(from: urlString) else { return }
        if let existing = sources[bundleID] {
            if existing.state == .confirmed { return }
            if existing.state == .ignored, existing.ref == ref { return }
        }
        setRef(ref, state: .pending, confidence: .download, for: bundleID)
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL) else { return }
        if let decoded = try? JSONDecoder().decode([String: BoundSource].self, from: data) {
            sources = decoded
        }
    }

    /// Wipes every binding; used by 设置 › 关于 › 一键重置 Livebox.
    func removeAll() {
        sources.removeAll()
        save()
    }

    private func save() {
        let folder = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(sources) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }
}

// MARK: - Update center

/// Why a source scan could not propose anything for an app.
enum SourceScanFailure: String, Sendable {
    case rateLimited
    case noRepo
    case noRelease
    case noIPA
    case cooldown
    case network
}

struct SourceScanProgress: Equatable {
    let done: Int
    let total: Int
}

private enum DiscoveryOutcome {
    case found(GitHubSourceRef)
    case failure(SourceScanFailure)
}

private struct CachedDiscovery: Codable {
    let owner: String
    let repo: String
    let date: Date
}

@MainActor
final class GitHubSourceCenter: ObservableObject {
    static let shared = GitHubSourceCenter()

    /// Bundle ID -> update that comes from the app's confirmed GitHub repository.
    @Published private(set) var updates: [String: GitHubUpdateInfo] = [:]
    /// Bundle ID -> newest release of its bound repository, newer or not. Lets the app list offer
    /// a download even when the installed build is already the latest one.
    @Published private(set) var latest: [String: GitHubUpdateInfo] = [:]
    /// Last request failure, so the UI can tell "rate limited" apart from "no .ipa in the repo".
    @Published private(set) var lastError: String? = nil
    /// Per-app explanation shown under a bound app: what was compared and what came back.
    @Published private(set) var debugState: [String: String] = [:]
    /// Proposals waiting for confirmation.
    @Published private(set) var candidates: [SourceCandidate] = []
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var statusText: String = ""

    /// Progress of a 检查来源 scan: done / total apps that need a search.
    @Published private(set) var scanProgress: SourceScanProgress? = nil
    /// Per-app reason when the scan could not propose a source.
    @Published private(set) var scanFailures: [String: SourceScanFailure] = [:]

    private var releaseCache: [String: (date: Date, releases: [GitHubRelease])] = [:]
    private var discoveryDates: [String: Date] = [:]
    private var discoveryCache: [String: CachedDiscovery] = [:]
    private var searchTimestamps: [Date] = []
    private var lastInstalledApps: [LocalApp] = []
    private var lastStoreApps: [AppItem] = []

    private let discoveryCacheKey = "kSourceDiscoveryCacheV1"
    private let discoveryCacheLifetime: TimeInterval = 7 * 24 * 3600

    /// Set when GitHub answers 403/rate-limited; checks pause until it expires.
    private var rateLimitedUntil: Date?

    private let cacheLifetime: TimeInterval = 600
    private let discoveryCooldown: TimeInterval = 600

    private var token: String {
        (UserDefaults.standard.string(forKey: "kGitHubToken") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var includePrereleases: Bool {
        UserDefaults.standard.object(forKey: "kIncludePrereleaseUpdates") as? Bool ?? true
    }

    private init() {
        loadDiscoveryCache()
    }

    /// A manual 检查来源 ignores the per-name cooldown.
    func clearDiscoveryCooldown() {
        discoveryDates.removeAll()
        scanFailures = [:]
    }

    private func loadDiscoveryCache() {
        guard let data = UserDefaults.standard.data(forKey: discoveryCacheKey),
              let decoded = try? JSONDecoder().decode([String: CachedDiscovery].self, from: data) else { return }
        discoveryCache = decoded
    }

    private func saveDiscoveryCache() {
        if let data = try? JSONEncoder().encode(discoveryCache) {
            UserDefaults.standard.set(data, forKey: discoveryCacheKey)
        }
    }

    private func cachedRef(for name: String) -> GitHubSourceRef? {
        guard let entry = discoveryCache[name],
              Date().timeIntervalSince(entry.date) < discoveryCacheLifetime else { return nil }
        return GitHubSourceRef(owner: entry.owner, repo: entry.repo)
    }

    private func rememberDiscovery(_ name: String, ref: GitHubSourceRef) {
        discoveryCache[name] = CachedDiscovery(owner: ref.owner, repo: ref.repo, date: Date())
        saveDiscoveryCache()
    }

    /// At most 8 searches per minute without a token, 30 with one; callers wait instead of failing.
    private func waitForSearchSlot() async {
        let perMinute = token.isEmpty ? 8 : 30
        let gap = 60.0 / Double(perMinute)
        while true {
            let now = Date()
            searchTimestamps.removeAll { now.timeIntervalSince($0) > 60 }
            if searchTimestamps.count >= perMinute {
                let wait = 60 - now.timeIntervalSince(searchTimestamps[0]) + 0.1
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                continue
            }
            if let last = searchTimestamps.last {
                let delta = now.timeIntervalSince(last)
                if delta < gap {
                    try? await Task.sleep(nanoseconds: UInt64((gap - delta) * 1_000_000_000))
                    continue
                }
            }
            searchTimestamps.append(Date())
            return
        }
    }

    func update(for bundleID: String) -> GitHubUpdateInfo? {
        updates[bundleID]
    }

    func candidate(for bundleID: String) -> SourceCandidate? {
        candidates.first(where: { $0.bundleID == bundleID })
    }

    func removeCandidate(for bundleID: String) {
        candidates.removeAll { $0.bundleID == bundleID }
    }

    func confirmedSlug(for bundleID: String) -> String? {
        GitHubProvenanceStore.shared.confirmedSource(for: bundleID)?.slug
    }

    func clearCache() {
        releaseCache.removeAll()
        discoveryDates.removeAll()
    }

    /// Drops rebuildable caches (release lists, discovery results) for Settings › Cache.
    func clearDiskCaches() {
        releaseCache.removeAll()
        discoveryCache.removeAll()
        discoveryDates.removeAll()
        UserDefaults.standard.removeObject(forKey: discoveryCacheKey)
    }

    /// Drops every cached result; used by a full reset.
    func resetAll() {
        updates = [:]
        latest = [:]
        candidates = []
        debugState = [:]
        statusText = ""
        lastError = nil
        rateLimitedUntil = nil
        clearCache()
    }

    // MARK: Refresh

    func refresh(installedApps: [LocalApp], storeApps: [AppItem],
                 excludingCandidatesFor excluded: Set<String> = [],
                 discovering: Bool = false) async {
        guard !isRefreshing, !installedApps.isEmpty else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        lastInstalledApps = installedApps
        lastStoreApps = storeApps

        if discovering {
            let pendingCount = installedApps.filter { app in
                GitHubProvenanceStore.shared.binding(for: app.bundleID) == nil
            }.count
            scanFailures = [:]
            scanProgress = SourceScanProgress(done: 0, total: pendingCount)
        }
        defer { if discovering { scanProgress = nil } }

        // Fallback provenance: the store entry LBox already matched by bundle ID.
        var hintURLs: [String: String] = [:]
        for item in storeApps {
            if hintURLs[item.bundleIdentifier] == nil {
                hintURLs[item.bundleIdentifier] = item.downloadURL
            }
        }

        // Resolve GitHub-store hint URLs first (no network), then discover the remaining apps in
        // parallel chunks. Discovery stays rate-limited by waitForSearchSlot, but overlapping the
        // release lookups cuts the scan time noticeably.
        for (bundleID, hint) in hintURLs {
            if GitHubProvenanceStore.shared.binding(for: bundleID) == nil,
               let parsed = GitHubLink.sourceRef(from: hint) {
                GitHubProvenanceStore.shared.setRef(parsed, state: .pending, confidence: .store, for: bundleID)
            }
        }
        if discovering {
            let unboundApps = installedApps.filter { app in
                guard !app.bundleID.isEmpty, app.bundleID != "unknown" else { return false }
                return GitHubProvenanceStore.shared.binding(for: app.bundleID) == nil
            }
            scanProgress = SourceScanProgress(done: 0, total: unboundApps.count)
            var discovered = 0
            var cursor = 0
            while cursor < unboundApps.count {
                let chunk = Array(unboundApps[cursor..<min(cursor + 4, unboundApps.count)])
                let outcomes: [(LocalApp, DiscoveryOutcome)] = await withTaskGroup(of: (LocalApp, DiscoveryOutcome).self) { group in
                    for app in chunk {
                        group.addTask {
                            let outcome = await self.discoverSource(for: app, ignoringCooldown: true)
                            return (app, outcome)
                        }
                    }
                    var results: [(LocalApp, DiscoveryOutcome)] = []
                    for await result in group { results.append(result) }
                    return results
                }
                for (app, outcome) in outcomes {
                    discovered += 1
                    scanProgress = SourceScanProgress(done: discovered, total: unboundApps.count)
                    switch outcome {
                    case .found(let ref):
                        GitHubProvenanceStore.shared.setRef(ref, state: .pending, confidence: .search, for: app.bundleID)
                    case .failure(let reason):
                        scanFailures[app.bundleID] = reason
                    }
                }
                cursor += chunk.count
            }
        }

        var newUpdates: [String: GitHubUpdateInfo] = [:]
        var failedBundles = Set<String>()
        var pending: [SourceCandidate] = []
        var debug: [String: String] = [:]
        var linked = 0

        // Unauthenticated GitHub allows 60 requests/hour and one refresh costs one request per
        // bound app. While rate limited, keep the previous state instead of declaring everything
        // up to date.
        if let until = rateLimitedUntil, until > Date() {
            Logger.shared.log("GitHub refresh skipped: rate limited until \(until)")
            isRefreshing = false
            return
        }

        for app in installedApps {
            let bundleID = app.bundleID
            guard !bundleID.isEmpty, bundleID != "unknown" else { continue }

            // 1. Resolve a repository if we do not have one yet.
            var binding = GitHubProvenanceStore.shared.binding(for: bundleID)
            if binding == nil, let hint = hintURLs[bundleID], let parsed = GitHubLink.sourceRef(from: hint) {
                GitHubProvenanceStore.shared.setRef(parsed, state: .pending, confidence: .store, for: bundleID)
                binding = GitHubProvenanceStore.shared.binding(for: bundleID)
            }
            if binding == nil, discovering, scanFailures[bundleID] == nil {
                let outcome = await discoverSource(for: app, ignoringCooldown: true)
                if let progress = scanProgress {
                    scanProgress = SourceScanProgress(done: progress.done + 1, total: progress.total)
                }
                switch outcome {
                case .found(let ref):
                    GitHubProvenanceStore.shared.setRef(ref, state: .pending, confidence: .search, for: bundleID)
                    binding = GitHubProvenanceStore.shared.binding(for: bundleID)
                case .failure(let reason):
                    scanFailures[bundleID] = reason
                }
            }

            guard let bound = binding, bound.state != .ignored else { continue }

            // 2. Pending: describe the proposal so the user can confirm it.
            if bound.state == .pending {
                let list = await releases(for: bound.ref)
                let usable = list.filter { !$0.draft && $0.ipaAsset(matching: app.name) != nil }
                let latest = usable.max(by: { VersionText.isNewer($1.version, than: $0.version) })
                let asset = latest?.ipaAsset(matching: app.name)
                pending.append(SourceCandidate(
                    bundleID: bundleID,
                    appName: app.name,
                    iconURL: app.iconURL,
                    ref: bound.ref,
                    confidence: bound.confidence,
                    latestVersion: latest?.version,
                    latestAssetURL: asset?.browserDownloadURL,
                    latestAssetName: asset?.name,
                    latestIsPrerelease: latest?.prerelease ?? false
                ))
                continue
            }

            // 3. Confirmed: check updates.
            linked += 1
            let list = await releases(for: bound.ref)
            if list.isEmpty, lastError != nil { failedBundles.insert(bundleID) }
            let usable = list.filter { !$0.draft && $0.ipaAsset(matching: app.name) != nil }

            if let newest = usable.max(by: { VersionText.isNewer($1.version, than: $0.version) }),
               let newestAsset = newest.ipaAsset(matching: app.name) {
                latest[bundleID] = GitHubUpdateInfo(
                    kind: newest.prerelease ? .prerelease : .stable,
                    version: newest.version,
                    downloadURL: newestAsset.browserDownloadURL,
                    tag: newest.tagName,
                    publishedAt: newest.publishedDate,
                    notes: newest.body
                )
            } else {
                latest.removeValue(forKey: bundleID)
            }

            let stable = usable.filter { !$0.prerelease }
                .max(by: { VersionText.isNewer($1.version, than: $0.version) })
            let pre = usable.filter { $0.prerelease }
                .max(by: { VersionText.isNewer($1.version, than: $0.version) })

            // Unknown version (plist unreadable mid-install) must never produce an "update".
            guard let installedVersion = app.version, !installedVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                debug[bundleID] = "installed unknown -> skipped"
                continue
            }
            let current = installedVersion
            let numericCurrent = VersionText.isNumeric(current)
            let installedDate = InstalledReleaseStore.shared.date(for: bundleID) ?? Self.bundleInstallDate(app.url)

            // Numbers are comparable; a tag like `nightly` or `build-42` is not, and comparing the
            // strings would always report it as newer. For those the release date is the only signal.
            func shouldTake(_ release: GitHubRelease) -> Bool {
                if numericCurrent && VersionText.isNumeric(release.version) {
                    return VersionText.isNewer(release.version, than: current)
                }
                // A non-numeric tag on a repo that also publishes real versions (e.g. HGhubX's
                // "test-pre" pointing at an older ipa) must not win over a newer numeric release.
                if numericCurrent && usable.contains(where: { VersionText.isNumeric($0.version) }) {
                    return false
                }
                if let releaseDate = release.publishedDate {
                    guard let installedDate else { return true }
                    return releaseDate > installedDate.addingTimeInterval(60)
                }
                return true
            }

            var chosen: GitHubRelease? = nil
            var chosenKind: GitHubUpdateInfo.Kind = .stable

            if includePrereleases, let preRelease = pre, shouldTake(preRelease) {
                chosen = preRelease
                chosenKind = .prerelease
            }
            if chosen == nil, let stableRelease = stable, shouldTake(stableRelease) {
                chosen = stableRelease
                chosenKind = .stable
            }

            let installed = app.version ?? ""
            let stableText = stable.map { VersionText.normalize($0.version) } ?? "-"
            let preText = pre.map { VersionText.normalize($0.version) } ?? "-"
            if let release = chosen {
                debug[bundleID] = "installed \(installed.isEmpty ? "?" : installed) · stable \(stableText) · pre \(preText) · newer: \(release.version)"
            } else if let error = lastError {
                debug[bundleID] = "installed \(installed.isEmpty ? "?" : installed) · request failed: \(error)"
            } else {
                debug[bundleID] = "installed \(installed.isEmpty ? "?" : installed) · stable \(stableText) · pre \(preText) · up to date"
            }

            if let release = chosen, let asset = release.ipaAsset(matching: app.name) {
                newUpdates[bundleID] = GitHubUpdateInfo(
                    kind: chosenKind,
                    version: release.version,
                    downloadURL: asset.browserDownloadURL,
                    tag: release.tagName,
                    publishedAt: release.publishedDate,
                    notes: release.body
                )
            }
        }

        if let error = lastError, !Self.isCancellationMessage(error) {
            Logger.shared.error("GitHub refresh failed: \(error)")
        }
        Logger.shared.log("GitHub refresh: \(linked) bound, \(newUpdates.count) with updates, \(pending.count) candidates")
        // A failed request must not read as "no update": keep what we knew before.
        for bundleID in failedBundles {
            if let previous = updates[bundleID] { newUpdates[bundleID] = previous }
        }
        if !failedBundles.isEmpty {
            Logger.shared.warn("GitHub refresh: \(failedBundles.count) app(s) kept their previous state after an error")
        }
        // Apps that already come from a store source are not "pending": they are never part of
        // the binding flow, so they must not inflate this counter or the confirmation list.
        pending = pending.filter { !excluded.contains($0.bundleID) }
        pending.sort { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
        updates = newUpdates
        candidates = pending
        debugState = debug
        let confirmedText = L10n.t("已绑定 \(linked) 个", "\(linked) bound")
        let pendingText = L10n.t("待确认 \(pending.count) 个", "\(pending.count) pending")
        let interrupted = (lastError?.contains("取消") ?? false)
            || (lastError?.lowercased().contains("cancel") ?? false)
        if let error = lastError, !interrupted {
            statusText = "\(confirmedText) · \(pendingText) · \(error)"
        } else {
            statusText = "\(confirmedText) · \(pendingText)"
        }
    }

    // MARK: Confirmation

    func confirm(_ bundleID: String) async {
        GitHubProvenanceStore.shared.setState(.confirmed, for: bundleID)
        if let index = candidates.firstIndex(where: { $0.bundleID == bundleID }) {
            candidates.remove(at: index)
        }
        await refresh(installedApps: lastInstalledApps, storeApps: lastStoreApps)
    }

    func ignore(_ bundleID: String) {
        GitHubProvenanceStore.shared.setState(.ignored, for: bundleID)
        if let index = candidates.firstIndex(where: { $0.bundleID == bundleID }) {
            candidates.remove(at: index)
        }
    }

    /// Puts the app back into the "needs confirmation" state.
    func recheckSource(for bundleID: String) async {
        guard let bound = GitHubProvenanceStore.shared.binding(for: bundleID) else { return }
        GitHubProvenanceStore.shared.setRef(bound.ref, state: .pending, confidence: bound.confidence, for: bundleID)
        await refresh(installedApps: lastInstalledApps, storeApps: lastStoreApps)
    }

    /// Used by the manual binding screen to show what a link actually points at.
    func previewSource(_ ref: GitHubSourceRef, appName: String) async -> SourceLookupOutcome {
        let list = await releases(for: ref)
        if list.isEmpty, let error = lastError {
            return .failed(error)
        }
        let usable = list.filter {
            !$0.draft && (includePrereleases || !$0.prerelease) && $0.ipaAsset(matching: appName) != nil
        }
        guard let latest = usable.max(by: { VersionText.isNewer($1.version, than: $0.version) }) else {
            return .noAsset
        }
        let asset = latest.ipaAsset(matching: appName)
        return .ok(SourcePreview(
            version: latest.version,
            isPrerelease: latest.prerelease,
            assetName: asset?.name,
            publishedAt: latest.publishedDate
        ))
    }

    static func isCancellationMessage(_ message: String) -> Bool {
        message.contains("取消") || message.lowercased().contains("cancel")
    }

    /// Fallback "when was this build installed": the bundle's Info.plist modification date.
    private static func bundleInstallDate(_ appURL: URL) -> Date? {
        let plist = appURL.appendingPathComponent("Info.plist")
        return (try? FileManager.default.attributesOfItem(atPath: plist.path)[.modificationDate]) as? Date
    }

    /// Binds a repository typed in by the user. Confirmed immediately.
    func bindManually(bundleID: String, ref: GitHubSourceRef) async {
        releaseCache.removeValue(forKey: ref.slug)
        GitHubProvenanceStore.shared.setRef(ref, state: .confirmed, confidence: .manual, for: bundleID)
        candidates.removeAll { $0.bundleID == bundleID }
        await refresh(installedApps: lastInstalledApps, storeApps: lastStoreApps)
    }

    // MARK: Transfer

    /// Serialises every binding so it can be carried over to a new install or a new bundle ID.
    func exportBindingsJSON() -> String {
        let payload = GitHubBindingsExport(version: 1, bindings: GitHubProvenanceStore.shared.sources)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    /// Merges bindings from a previously exported payload. Entries are replaced by bundle ID and
    /// keep their state / confidence / timestamp.
    @discardableResult
    func importBindingsJSON(_ text: String) -> RestoreSummary {
        var summary = RestoreSummary()
        guard let data = text.data(using: .utf8) else {
            summary.skipped = 1
            return summary
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(GitHubBindingsExport.self, from: data) else {
            summary.skipped = 1
            return summary
        }
        let existing = GitHubProvenanceStore.shared.sources
        for (bundleID, bound) in payload.bindings where !bundleID.isEmpty && bundleID != "unknown" {
            if existing[bundleID] != nil { summary.replaced += 1 } else { summary.added += 1 }
            GitHubProvenanceStore.shared.setRef(bound.ref,
                                                state: bound.state,
                                                confidence: bound.confidence,
                                                for: bundleID)
        }
        if summary.added + summary.replaced > 0 {
            Logger.shared.log("Restore bindings: added \(summary.added), replaced \(summary.replaced), skipped \(summary.skipped)")
            Task { await refresh(installedApps: lastInstalledApps, storeApps: lastStoreApps) }
        }
        return summary
    }

    // MARK: Helpers

    private func releases(for ref: GitHubSourceRef) async -> [GitHubRelease] {
        let key = ref.slug
        if let cached = releaseCache[key], Date().timeIntervalSince(cached.date) < cacheLifetime {
            return cached.releases
        }
        do {
            let list = try await GitHubAPI.fetchReleases(ref, token: token)
            releaseCache[key] = (Date(), list)
            if lastError != nil { lastError = nil }
            return list
        } catch {
            if case GitHubAPIError.rateLimited = error {
                rateLimitedUntil = Date().addingTimeInterval(900)
                Logger.shared.error("GitHub API rate limited, pausing checks for 15 minutes")
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if lastError != message { lastError = message }
            return releaseCache[key]?.releases ?? []
        }
    }

    /// Best-effort reverse lookup for apps whose source is unknown. Queries are tried one at a
    /// time ("in:name" first), throttled, and a success is cached for a week. Failures carry a
    /// reason so the scan banner can explain what happened instead of a generic "not found".
    private func discoverSource(for app: LocalApp, ignoringCooldown: Bool) async -> DiscoveryOutcome {
        let name = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= 2 else { return .failure(.noRepo) }
        let key = name.lowercased()

        if let cached = cachedRef(for: key) { return .found(cached) }
        if !ignoringCooldown, let last = discoveryDates[key],
           Date().timeIntervalSince(last) < discoveryCooldown {
            return .failure(.cooldown)
        }
        discoveryDates[key] = Date()

        let needle = name.lowercased().replacingOccurrences(of: " ", with: "")
        // Fewer queries per app (each search costs one rate-limited call): the bundle ID first
        // (most precise, often found in the README), then the name (GitHub's default search
        // covers name/description/readme), then a space-free variant (repo "WQFiles" vs app
        // "WQ Files"). A bad query no longer aborts the whole scan.
        var queries: [String] = []
        let bundleID = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if bundleID.count >= 4, bundleID.contains(".") {
            let cleanBundle = bundleID.replacingOccurrences(of: "\"", with: "")
            queries.append("\"\(cleanBundle)\"")
        }
        queries.append(name)
        let compact = name.replacingOccurrences(of: " ", with: "")
        if compact != name { queries.append(compact) }
        // Last resort: the author-ish segment of a reverse-DNS bundle ID (com.foo.bar -> "foo").
        let segments = bundleID.split(separator: ".").map(String.init)
        if segments.count >= 3, segments[1].count >= 2 {
            queries.append("user:\(segments[1]) \(name)")
        }
        var sawRepo = false
        var sawRelease = false
        var fallback: GitHubSourceRef?

        for query in queries {
            await waitForSearchSlot()
            switch await GitHubAPI.searchRepositories(query, token: token) {
            case .found(let refs):
                if refs.isEmpty { continue }
                sawRepo = true
                for ref in refs.prefix(3) {
                    let list = await releases(for: ref)
                    if list.isEmpty { continue }
                    sawRelease = true
                    for release in list where !release.draft {
                        let ipas = release.assets.filter { $0.name.lowercased().hasSuffix(".ipa") }
                        if ipas.isEmpty { continue }
                        if let asset = ipas.first(where: {
                            $0.name.lowercased().replacingOccurrences(of: " ", with: "").contains(needle)
                        }) {
                            Logger.shared.log("Source: \(name) matched \(ref.slug) by asset \(asset.name)")
                            rememberDiscovery(key, ref: ref)
                            return .found(ref)
                        }
                        // Level 2/3: the release has ipa(s) but none named after the app.
                        if fallback == nil { fallback = ref }
                    }
                }
                if fallback != nil { break }
            case .rateLimited:
                Logger.shared.error("Source scan: search rate limited for \(name)")
                return .failure(.rateLimited)
            case .failed(let message):
                Logger.shared.error("Source scan: search failed for \(name) [\(query)]: \(message)")
                // A malformed query (HTTP 422) should not abort the scan; try the next query.
                if message.contains("422") { continue }
                return .failure(.network)
            }
        }

        if let ref = fallback {
            Logger.shared.log("Source: \(name) matched by fallback (\(ref.slug))")
            rememberDiscovery(key, ref: ref)
            return .found(ref)
        }
        if sawRelease { return .failure(.noIPA) }
        if sawRepo { return .failure(.noRelease) }
        return .failure(.noRepo)
    }
}
