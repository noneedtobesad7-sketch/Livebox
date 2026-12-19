import Combine
import Foundation
import SwiftUI

// MARK: - Models

struct GitHubRepoSummary: Codable, Identifiable, Hashable {
    struct Owner: Codable, Hashable {
        let login: String
        let avatarURL: String?

        enum CodingKeys: String, CodingKey {
            case login
            case avatarURL = "avatar_url"
        }
    }

    let id: Int
    let name: String
    let fullName: String
    let owner: Owner
    let description: String?
    let stars: Int
    let updatedAt: String?
    let topics: [String]?
    var forks: Int? = nil
    var openIssues: Int? = nil
    var language: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, owner, description, topics, language
        case fullName = "full_name"
        case stars = "stargazers_count"
        case forks = "forks_count"
        case openIssues = "open_issues_count"
        case updatedAt = "updated_at"
    }

    var ref: GitHubSourceRef? { GitHubSourceRef(owner: owner.login, repo: name) }
    var record: RepoRecord {
        RepoRecord(fullName: fullName, name: name, owner: owner.login,
                   avatarURL: owner.avatarURL, description: description,
                   stars: stars, topics: topics, language: language)
    }
}

struct RepoRecord: Codable, Identifiable, Hashable {
    let fullName: String
    let name: String
    let owner: String
    let avatarURL: String?
    let description: String?
    let stars: Int
    let topics: [String]?
    var language: String? = nil

    var id: String { fullName }
    var ref: GitHubSourceRef? { GitHubSourceRef(owner: owner, repo: name) }
}

enum RepoSort: String, CaseIterable, Identifiable {
    case best, stars, updated
    var id: String { rawValue }

    var title: String {
        switch self {
        case .best: return L10n.t("最佳匹配", "Best match")
        case .stars: return "Star"
        case .updated: return L10n.t("最近更新", "Recently updated")
        }
    }

    var icon: String {
        switch self {
        case .best: return "sparkles"
        case .stars: return "star"
        case .updated: return "clock"
        }
    }

    var queryValue: String? {
        switch self {
        case .best: return nil
        case .stars: return "stars"
        case .updated: return "updated"
        }
    }
}

enum RepoTag: String, CaseIterable, Identifiable {
    case emulator, music, video, tools, game, sideload
    var id: String { rawValue }

    var title: String {
        switch self {
        case .emulator: return L10n.t("模拟器", "Emulator")
        case .music: return L10n.t("音乐", "Music")
        case .video: return L10n.t("视频", "Video")
        case .tools: return L10n.t("工具", "Tools")
        case .game: return L10n.t("游戏", "Games")
        case .sideload: return L10n.t("侧载", "Sideload")
        }
    }

    var topic: String {
        switch self {
        case .emulator: return "emulator"
        case .music: return "music"
        case .video: return "video"
        case .tools: return "tools"
        case .game: return "game"
        case .sideload: return "ipa"
        }
    }
}

// MARK: - API

enum RepoSearchError: LocalizedError {
    case rateLimited
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .rateLimited:
            return L10n.t("GitHub 搜索接口受限（无 token 约 10 次/分钟），请稍后再试或在设置里填 token。",
                          "GitHub search is rate limited (about 10/minute without a token). Try later or add a token in Settings.")
        case .http(let code):
            return L10n.t("GitHub 返回错误 \(code)。", "GitHub returned error \(code).")
        }
    }
}

enum GitHubRepoSearchClient {
    static func search(appName: String, repoName: String, author: String,
                       tag: RepoTag?, sort: RepoSort, page: Int) async throws -> [GitHubRepoSummary] {
        let appTerm = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let repoTerm = repoName.trimmingCharacters(in: .whitespacesAndNewlines)
        let authorTerm = author.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !appTerm.isEmpty { parts.append("\(appTerm) in:name,description,readme") }
        if !repoTerm.isEmpty { parts.append("\(repoTerm) in:name") }
        if !authorTerm.isEmpty { parts.append("user:\(authorTerm)") }
        if let tag { parts.append("topic:\(tag.topic)") }
        let query = parts.joined(separator: " ")
        guard !query.isEmpty else { return [] }

        var comps = URLComponents(string: "https://api.github.com/search/repositories")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "per_page", value: "10"),
            URLQueryItem(name: "page", value: "\(page)")
        ]
        if let sortValue = sort.queryValue {
            items.append(URLQueryItem(name: "sort", value: sortValue))
            items.append(URLQueryItem(name: "order", value: "desc"))
        }
        comps.queryItems = items

        var request = URLRequest(url: comps.url!)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Livebox", forHTTPHeaderField: "User-Agent")
        if let token = UserDefaults.standard.string(forKey: "kGitHubToken"), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RepoSearchError.http(-1) }
        if http.statusCode == 403 || http.statusCode == 429 { throw RepoSearchError.rateLimited }
        guard http.statusCode == 200 else { throw RepoSearchError.http(http.statusCode) }
        struct Payload: Decodable { let items: [GitHubRepoSummary] }
        return try JSONDecoder().decode(Payload.self, from: data).items
    }

    /// GitHub has no official trending API; approximate GitHub app's Today / This week / This
    /// month trending with repositories created in that window, sorted by stars.
    static func trending(period: TrendingPeriod, language: String?) async throws -> [GitHubRepoSummary] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let since = Calendar(identifier: .gregorian).date(byAdding: .day, value: -period.days, to: Date()) else {
            return []
        }
        var parts = ["created:>=\(formatter.string(from: since))"]
        if let language, !language.isEmpty { parts.append("language:\(language)") }
        let query = parts.joined(separator: " ")

        var comps = URLComponents(string: "https://api.github.com/search/repositories")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "sort", value: "stars"),
            URLQueryItem(name: "order", value: "desc"),
            URLQueryItem(name: "per_page", value: "10")
        ]
        var request = URLRequest(url: comps.url!)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Livebox", forHTTPHeaderField: "User-Agent")
        if let token = UserDefaults.standard.string(forKey: "kGitHubToken"), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RepoSearchError.http(-1) }
        if http.statusCode == 403 || http.statusCode == 429 { throw RepoSearchError.rateLimited }
        guard http.statusCode == 200 else { throw RepoSearchError.http(http.statusCode) }
        struct Payload: Decodable { let items: [GitHubRepoSummary] }
        return try JSONDecoder().decode(Payload.self, from: data).items
    }

    /// Later pages for trending (GitHub's Trending page has no pagination).
    static func trendingPage(period: TrendingPeriod, language: String?, page: Int) async throws -> [GitHubRepoSummary] {
        var parts = ["created:>=\(trendingSince(period))"]
        if let language, !language.isEmpty { parts.append("language:\(language)") }
        return try await trendingSearch(query: parts.joined(separator: " "), perPage: 10, page: page)
    }

    /// "Only ipa": GitHub's general Trending page rarely contains ipa repos, so search ipa-related
    /// repos created in the period and keep only those whose release contains an .ipa asset.
    static func ipaTrending(period: TrendingPeriod, language: String?, page: Int) async throws -> [GitHubRepoSummary] {
        var parts = ["ipa in:name,description,readme", "created:>=\(trendingSince(period))"]
        if let language, !language.isEmpty { parts.append("language:\(language)") }
        let raw = try await trendingSearch(query: parts.joined(separator: " "), perPage: 20, page: page)
        return await withIPAOnly(raw)
    }

    static func byTopic(topic: String, language: String?, period: TrendingPeriod, page: Int) async throws -> [GitHubRepoSummary] {
        var parts = ["topic:\(topic)", "created:>=\(trendingSince(period))"]
        if let language, !language.isEmpty { parts.append("language:\(language)") }
        return try await trendingSearch(query: parts.joined(separator: " "), perPage: 10, page: page)
    }

    static func byLanguage(_ language: String, period: TrendingPeriod, page: Int) async throws -> [GitHubRepoSummary] {
        let parts = ["language:\(language)", "created:>=\(trendingSince(period))"]
        return try await trendingSearch(query: parts.joined(separator: " "), perPage: 10, page: page)
    }

    static func trendingSince(_ period: TrendingPeriod) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        let since = Calendar(identifier: .gregorian).date(byAdding: .day, value: -period.days, to: Date()) ?? Date()
        return formatter.string(from: since)
    }

    private static func trendingSearch(query: String, perPage: Int, page: Int) async throws -> [GitHubRepoSummary] {
        var comps = URLComponents(string: "https://api.github.com/search/repositories")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "sort", value: "stars"),
            URLQueryItem(name: "order", value: "desc"),
            URLQueryItem(name: "per_page", value: "\(perPage)"),
            URLQueryItem(name: "page", value: "\(page)")
        ]
        var request = URLRequest(url: comps.url!)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Livebox", forHTTPHeaderField: "User-Agent")
        if let token = UserDefaults.standard.string(forKey: "kGitHubToken"), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RepoSearchError.http(-1) }
        if http.statusCode == 403 || http.statusCode == 429 { throw RepoSearchError.rateLimited }
        guard http.statusCode == 200 else { throw RepoSearchError.http(http.statusCode) }
        struct Payload: Decodable { let items: [GitHubRepoSummary] }
        return try JSONDecoder().decode(Payload.self, from: data).items
    }

    static func withIPAOnly(_ repos: [GitHubRepoSummary]) async -> [GitHubRepoSummary] {
        let token = UserDefaults.standard.string(forKey: "kGitHubToken")
        return await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, repo) in repos.enumerated() {
                group.addTask {
                    guard let ref = repo.ref,
                          let releases = try? await GitHubAPI.fetchReleases(ref, token: token) else {
                        return (index, false)
                    }
                    let hasIPA = releases.contains { release in
                        release.assets.contains { $0.name.lowercased().hasSuffix(".ipa") }
                    }
                    return (index, hasIPA)
                }
            }
            var keep = Set<Int>()
            for await (index, ok) in group where ok { keep.insert(index) }
            return repos.enumerated().filter { keep.contains($0.offset) }.map(\.element)
        }
    }
}

// MARK: - Local lists

@MainActor
final class RepoLibraryStore: ObservableObject {
    static let shared = RepoLibraryStore()

    @Published private(set) var followed: [RepoRecord] = []
    @Published private(set) var mine: [RepoRecord] = []
    @Published private(set) var userTags: [String: [String]] = [:]
    @Published private(set) var pendingBinds: [String: RepoRecord] = [:]
    @Published private(set) var pendingAssets: [String: String] = [:]
    @Published private(set) var hiddenRepos: Set<String> = []
    @Published private(set) var hiddenPendingBinds: Set<String> = []
    @Published private(set) var ignoredTrendingRepos: [String: RepoRecord] = [:]
    @Published private(set) var trendingViewedRepos: Set<String> = []
    @Published private(set) var trendingAddedRepos: Set<String> = []

    private let fileURL: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        fileURL = support.appendingPathComponent("repo_library.json")
        load()
    }

    func isFollowed(_ record: RepoRecord) -> Bool { followed.contains { $0.fullName == record.fullName } }
    func isMine(_ record: RepoRecord) -> Bool { mine.contains { $0.fullName == record.fullName } }
    func isInLibrary(_ record: RepoRecord) -> Bool {
        followed.contains { $0.fullName == record.fullName } || mine.contains { $0.fullName == record.fullName }
    }

    func isRepoHidden(_ record: RepoRecord) -> Bool {
        hiddenRepos.contains(record.fullName)
    }

    func setRepoHidden(_ record: RepoRecord, hidden: Bool) {
        if hidden {
            hiddenRepos.insert(record.fullName)
        } else {
            hiddenRepos.remove(record.fullName)
        }
        save()
    }

    func containsRepo(fullName: String) -> Bool {
        mine.contains { $0.fullName == fullName } || followed.contains { $0.fullName == fullName }
    }

    func isTrendingIgnored(_ fullName: String) -> Bool {
        ignoredTrendingRepos[fullName] != nil
    }

    func ignoreTrending(_ record: RepoRecord) {
        ignoredTrendingRepos[record.fullName] = record
        save()
    }

    func clearIgnoredTrending() {
        ignoredTrendingRepos = [:]
        save()
    }

    func unignoreTrending(_ record: RepoRecord) {
        ignoredTrendingRepos.removeValue(forKey: record.fullName)
        save()
    }

    func markTrendingViewed(_ fullName: String) {
        if trendingViewedRepos.insert(fullName).inserted { save() }
    }

    func markTrendingAdded(_ fullName: String) {
        if trendingAddedRepos.insert(fullName).inserted { save() }
    }

    func isPendingBindHidden(_ record: RepoRecord) -> Bool {
        hiddenPendingBinds.contains(record.fullName)
    }

    func setPendingBindHidden(_ record: RepoRecord, hidden: Bool) {
        if hidden {
            hiddenPendingBinds.insert(record.fullName)
        } else {
            hiddenPendingBinds.remove(record.fullName)
        }
        save()
    }

    func toggleFollow(_ record: RepoRecord) {
        if let index = followed.firstIndex(where: { $0.fullName == record.fullName }) {
            followed.remove(at: index)
        } else {
            followed.append(record)
        }
        save()
    }

    func addMine(_ record: RepoRecord) {
        guard !isMine(record) else { return }
        mine.append(record)
        save()
    }

    func removeMine(_ record: RepoRecord) {
        mine.removeAll { $0.fullName == record.fullName }
        save()
    }

    func remove(_ record: RepoRecord) {
        followed.removeAll { $0.fullName == record.fullName }
        mine.removeAll { $0.fullName == record.fullName }
        save()
    }

    func userTags(for record: RepoRecord) -> [String] {
        userTags[record.fullName] ?? []
    }

    func setUserTags(_ tags: [String], for record: RepoRecord) {
        if tags.isEmpty {
            userTags.removeValue(forKey: record.fullName)
        } else {
            userTags[record.fullName] = tags
        }
        save()
    }

    func addPendingBind(_ record: RepoRecord) {
        pendingBinds[record.fullName] = record
        hiddenPendingBinds.remove(record.fullName)
        save()
    }

    /// Latest .ipa asset of a pending repo binding, so the app list can offer Download before the
    /// app is installed.
    func pendingAssetURL(forFullName fullName: String) -> String? {
        pendingAssets[fullName]
    }

    func resolvePendingAsset(_ record: RepoRecord) async {
        guard let ref = record.ref else { return }
        let token = UserDefaults.standard.string(forKey: "kGitHubToken")
        guard let releases = try? await GitHubAPI.fetchReleases(ref, token: token) else { return }
        let usable = releases.filter { !$0.draft }
        var best: (GitHubRelease, GitHubRelease.Asset)?
        for release in usable {
            guard let asset = release.assets.first(where: { $0.name.lowercased().hasSuffix(".ipa") }) else { continue }
            if best == nil || VersionText.isNewer(release.version, than: best!.0.version) {
                best = (release, asset)
            }
        }
        guard let picked = best else { return }
        if pendingBinds[record.fullName] != nil {
            pendingAssets[record.fullName] = picked.1.browserDownloadURL
            save()
        }
    }

    func removePendingBind(_ record: RepoRecord) {
        pendingBinds.removeValue(forKey: record.fullName)
        pendingAssets.removeValue(forKey: record.fullName)
        hiddenPendingBinds.remove(record.fullName)
        save()
    }

    /// After a download finishes: if the ipa comes from a repo with a pending "bind as a new
    /// app" entry, bind it to the ipa's bundle ID and drop the pending entry.
    func resolvePendingBind(localURL: URL, remoteURL: String) {
        guard let match = pendingBinds.first(where: { _, repo in
            guard let ref = repo.ref else { return false }
            return remoteURL.contains("/\(ref.owner)/\(ref.repo)/")
                || remoteURL.contains("\(ref.owner)/\(ref.repo)")
        }) else { return }
        guard let bundleID = IPAValidation.bundleIdentifier(in: localURL), !bundleID.isEmpty,
              let ref = match.value.ref else { return }
        GitHubProvenanceStore.shared.setRef(ref, state: .confirmed, confidence: .download, for: bundleID)
        GitHubProvenanceStore.shared.setAppName(match.value.name, for: bundleID)
        pendingBinds.removeValue(forKey: match.key)
        pendingAssets.removeValue(forKey: match.key)
        hiddenPendingBinds.remove(match.key)
        save()
        Logger.shared.log("RepoBind(pending): \(bundleID) -> \(match.value.fullName)")
    }

    func exportJSON() -> String {
        let payload = Payload(followed: followed, mine: mine, userTags: userTags,
                              pendingBinds: pendingBinds, pendingAssets: pendingAssets,
                              hiddenRepos: Array(hiddenRepos),
                              hiddenPendingBinds: Array(hiddenPendingBinds),
                              ignoredTrendingRepos: ignoredTrendingRepos,
                              trendingViewedRepos: Array(trendingViewedRepos),
                              trendingAddedRepos: Array(trendingAddedRepos))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// Merge by fullName: existing repos are overwritten, new ones added, nothing deleted.
    func importJSON(_ text: String) -> RestoreSummary {
        var summary = RestoreSummary()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            summary.skipped = 1
            return summary
        }
        guard let data = text.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            // Plain repo links / owner/repo lines (same format the Add sheet accepts).
            for raw in trimmed.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                guard let ref = GitHubLink.parseLoose(line) else {
                    summary.skipped += 1
                    continue
                }
                let record = RepoRecord(fullName: "\(ref.owner)/\(ref.repo)", name: ref.repo,
                                        owner: ref.owner, avatarURL: nil, description: nil,
                                        stars: 0, topics: nil)
                if mine.contains(where: { $0.fullName == record.fullName })
                    || followed.contains(where: { $0.fullName == record.fullName }) {
                    summary.replaced += 1
                } else {
                    mine.append(record)
                    summary.added += 1
                }
            }
            if summary.added == 0, summary.replaced == 0, summary.skipped == 0 {
                summary.skipped = 1
                summary.note = L10n.t("无法解析 JSON 或仓库链接", "Could not parse JSON or repo links")
            }
            save()
            return summary
        }
        func merge(_ incoming: [RepoRecord], into list: inout [RepoRecord]) {
            for record in incoming {
                if let index = list.firstIndex(where: { $0.fullName == record.fullName }) {
                    list[index] = record
                    summary.replaced += 1
                } else {
                    list.append(record)
                    summary.added += 1
                }
            }
        }
        merge(payload.followed, into: &followed)
        merge(payload.mine, into: &mine)
        for (key, tags) in payload.userTags ?? [:] { userTags[key] = tags }
        for (key, record) in payload.pendingBinds ?? [:] { pendingBinds[key] = record }
        for (key, url) in payload.pendingAssets ?? [:] { pendingAssets[key] = url }
        for name in payload.hiddenRepos ?? [] { hiddenRepos.insert(name) }
        for name in payload.hiddenPendingBinds ?? [] { hiddenPendingBinds.insert(name) }
        for (key, record) in payload.ignoredTrendingRepos ?? [:] { ignoredTrendingRepos[key] = record }
        for name in payload.trendingViewedRepos ?? [] { trendingViewedRepos.insert(name) }
        for name in payload.trendingAddedRepos ?? [] { trendingAddedRepos.insert(name) }
        save()
        return summary
    }

    /// One-tap reset: drop everything, including the stored file.
    func removeAll() {
        followed = []
        mine = []
        userTags = [:]
        pendingBinds = [:]
        pendingAssets = [:]
        hiddenRepos = []
        hiddenPendingBinds = []
        ignoredTrendingRepos = [:]
        trendingViewedRepos = []
        trendingAddedRepos = []
        try? FileManager.default.removeItem(at: fileURL)
        save()
    }

    private struct Payload: Codable {
        var followed: [RepoRecord]
        var mine: [RepoRecord]
        var userTags: [String: [String]]?
        var pendingBinds: [String: RepoRecord]?
        var pendingAssets: [String: String]?
        var hiddenRepos: [String]?
        var hiddenPendingBinds: [String]?
        var ignoredTrendingRepos: [String: RepoRecord]?
        var trendingViewedRepos: [String]?
        var trendingAddedRepos: [String]?
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        followed = payload.followed
        mine = payload.mine
        userTags = payload.userTags ?? [:]
        pendingBinds = payload.pendingBinds ?? [:]
        pendingAssets = payload.pendingAssets ?? [:]
        hiddenRepos = Set(payload.hiddenRepos ?? [])
        hiddenPendingBinds = Set(payload.hiddenPendingBinds ?? [])
        ignoredTrendingRepos = payload.ignoredTrendingRepos ?? [:]
        trendingViewedRepos = Set(payload.trendingViewedRepos ?? [])
        trendingAddedRepos = Set(payload.trendingAddedRepos ?? [])
    }

    private func save() {
        let payload = Payload(followed: followed, mine: mine, userTags: userTags,
                              pendingBinds: pendingBinds, pendingAssets: pendingAssets,
                              hiddenRepos: Array(hiddenRepos),
                              hiddenPendingBinds: Array(hiddenPendingBinds),
                              ignoredTrendingRepos: ignoredTrendingRepos,
                              trendingViewedRepos: Array(trendingViewedRepos),
                              trendingAddedRepos: Array(trendingAddedRepos))
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

// MARK: - Repo icons

/// GitHub does not expose an app icon; the only image in the API is the owner avatar.
/// Most app repos put their logo in the README, so use the first README image when there is
/// a token (one request per repo), and fall back to the owner avatar otherwise.
@MainActor
final class RepoIconResolver: ObservableObject {
    static let shared = RepoIconResolver()

    @Published private(set) var icons: [String: String] = [:]
    private var inFlight: Set<String> = []
    private let defaultsKey = "kRepoIconURLs"

    private init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            icons = map.filter { !Self.isBadImage($0.value) }
        }
    }

    /// Never nil: fall back to the owner avatar (GitHub serves it at /<owner>.png) so a repo
    /// without a usable README image still gets an icon instead of the placeholder.
    func icon(for record: RepoRecord) -> String? {
        if let icon = icons[record.fullName], !Self.isBadImage(icon) { return icon }
        if let avatar = record.avatarURL, !avatar.isEmpty { return avatar }
        return "https://github.com/\(record.owner).png?size=200"
    }

    /// README badges (SVG / shields.io / badgen) cannot be decoded by UIImage and must never be
    /// remembered as the repo's icon.
    static func isBadImage(_ url: String) -> Bool {
        let lower = url.lowercased()
        if lower.hasSuffix(".svg") || lower.contains(".svg?") { return true }
        for marker in ["shields.io", "badgen", "badge", "visitor-badge", "coveralls", "codecov",
                       "travis-ci", "circleci", "github/workflows", "workflow_status"] {
            if lower.contains(marker) { return true }
        }
        return false
    }

    func clear() {
        icons = [:]
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    func prefetch(_ repos: [GitHubRepoSummary]) {
        guard let token = UserDefaults.standard.string(forKey: "kGitHubToken"), !token.isEmpty else { return }
        for repo in repos where icons[repo.fullName] == nil && !inFlight.contains(repo.fullName) {
            inFlight.insert(repo.fullName)
            Task { await fetchIcon(repo) }
        }
    }

    private func fetchIcon(_ repo: GitHubRepoSummary) async {
        defer { inFlight.remove(repo.fullName) }
        guard let ref = repo.ref,
              let url = URL(string: "https://api.github.com/repos/\(ref.slug)/readme") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        if let token = UserDefaults.standard.string(forKey: "kGitHubToken"), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let text = String(data: data, encoding: .utf8),
              let raw = Self.firstImage(in: text) else { return }
        let resolved = Self.resolve(raw, ref: ref)
        guard !Self.isBadImage(resolved), let imageURL = URL(string: resolved) else { return }
        // Only remember an image that actually decodes; otherwise keep the avatar fallback.
        guard let (imageData, _) = try? await URLSession.shared.data(from: imageURL),
              let image = UIImage(data: imageData) else { return }
        RemoteImageCache.shared.store(image, for: imageURL)
        icons[repo.fullName] = resolved
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(icons) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    static func firstImage(in text: String) -> String? {
        let patterns = ["!\\[[^\\]]*\\]\\(([^)\\s]+)", "<img[^>]+src=\"([^\"]+)\""]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            if let match = regex.firstMatch(in: text, options: [], range: range),
               match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) {
                return String(text[r])
            }
        }
        return nil
    }

    static func resolve(_ raw: String, ref: GitHubSourceRef) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("http") { return s }
        if s.hasPrefix("//") { return "https:" + s }
        if s.hasPrefix("/") { return "https://github.com" + s }
        return "https://raw.githubusercontent.com/\(ref.slug)/HEAD/\(s)"
    }
}

// MARK: - Browser model

@MainActor
final class GitHubRepoBrowserModel: ObservableObject {
    enum ListMode { case search, library }

    @Published var appName = ""
    @Published var repoName = ""
    @Published var author = ""
    @Published var tag: RepoTag? = nil
    @Published var onlyIPA = false
    @Published var sort: RepoSort = .best
    @Published var results: [GitHubRepoSummary] = []
    @Published var loading = false
    @Published var errorText: String? = nil
    @Published var listMode: ListMode = .search
    @Published var page = 1
    @Published var hasMore = false

    var showsEmptyHint: Bool {
        listMode == .search && results.isEmpty && !loading && errorText == nil
    }

    func search(reset: Bool) async {
        guard listMode == .search else { return }
        let hasText = !(appName + repoName + author)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasText || tag != nil else {
            results = []
            hasMore = false
            return
        }
        if reset { page = 1 }
        loading = true
        errorText = nil
        defer { loading = false }
        do {
            var list = try await GitHubRepoSearchClient.search(appName: appName, repoName: repoName,
                                                              author: author, tag: tag, sort: sort, page: page)
            if onlyIPA {
                list = await GitHubRepoSearchClient.withIPAOnly(list)
            }
            if page == 1 {
                results = list
            } else {
                results.append(contentsOf: list.filter { repo in !results.contains { $0.id == repo.id } })
            }
            hasMore = !list.isEmpty
        } catch {
            errorText = error.localizedDescription
            if page == 1 { results = [] }
            hasMore = false
        }
    }

    func loadMore() async {
        guard hasMore, !loading else { return }
        page += 1
        await search(reset: false)
    }

    func startSearch() async {
        listMode = .search
        await search(reset: true)
    }
}

// MARK: - Browser view

struct GitHubRepoView: View {
    @EnvironmentObject var downloadManager: DownloadManager
    @ObservedObject var viewModel: AppStoreViewModel
    @StateObject private var model = GitHubRepoBrowserModel()
    @ObservedObject private var library = RepoLibraryStore.shared
    @ObservedObject private var repoIcons = RepoIconResolver.shared
    @ObservedObject private var provenance = GitHubProvenanceStore.shared
    @ObservedObject private var tabReset = TabResetCenter.shared
    @StateObject private var scrollHandle = ListScrollHandle()
    @StateObject private var trendingModel = TrendingViewModel()
    @State private var detail: GitHubRepoSummary? = nil
    @State private var bindTarget: RepoRecord? = nil
    @State private var tagEditTarget: RepoRecord? = nil
    @State private var selectedTag: String? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Text(L10n.t("GitHub 仓库", "GitHub Repos"))
                    .font(.largeTitle.weight(.bold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture { hideKeyboard() }

                searchCard
                listButtons

                Group {
                    switch model.listMode {
                    case .search:
                        searchResults
                    case .library:
                        savedList
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: tabReset.tick[4]) { _ in handleRepoReset() }
            }
            .onChange(of: tabReset.repoSearchRequest) { request in handleRepoSearchRequest(request) }
            .onAppear { handleRepoSearchRequest(tabReset.repoSearchRequest) }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        ForEach(RepoSort.allCases) { sort in
                            Button {
                                model.sort = sort
                                if model.listMode == .search {
                                    Task { await model.search(reset: true) }
                                }
                            } label: {
                                Text((model.sort == sort ? "✓  " : "    ") + sort.title)
                            }
                        }
                    } label: {
                        Text(L10n.t("排序", "Sort"))
                    }
                }
            }
            .onChange(of: model.results) { results in
                RepoIconResolver.shared.prefetch(results)
            }
            .sheet(item: $detail) { repo in
                RepoDetailView(repo: repo, onlyIPA: model.onlyIPA)
                    .environmentObject(downloadManager)
            }
            .sheet(item: $tagEditTarget) { record in
                RepoTagSheet(record: record)
            }
            .sheet(item: $bindTarget) { record in
                BindRepoSheet(record: record,
                              apps: downloadManager.installedApps.filter {
                                  GitHubProvenanceStore.shared.confirmedSource(for: $0.bundleID) == nil
                              }) { app in
                    if let app {
                        if let ref = record.ref {
                            confirmBinding(ref: ref, record: record, bundleID: app.bundleID)
                        }
                    } else {
                        library.addPendingBind(record)
                        Task { await library.resolvePendingAsset(record) }
                        NotificationManager.shared.show(
                            title: L10n.t("已绑定", "Bound"),
                            message: L10n.t("已显示在应用界面 › 已绑定；下载或安装这个仓库的 ipa 后会关联真实 bundle ID。",
                                            "Shown under My Apps › Bound; the real bundle ID is attached once this repo's ipa is downloaded or installed."),
                            type: .success)
                    }
                    bindTarget = nil
                }
            }
        }
    }

    private var searchCard: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 8) {
                TextField(L10n.t("应用名", "App name"), text: $model.appName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .padding(.vertical, 3)
                    .onSubmit { hideKeyboard(); Task { await model.startSearch() } }
                TextField(L10n.t("仓库名", "Repo name"), text: $model.repoName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .padding(.vertical, 3)
                    .onSubmit { hideKeyboard(); Task { await model.startSearch() } }
                TextField(L10n.t("作者", "Author"), text: $model.author)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .padding(.vertical, 3)
                    .onSubmit { hideKeyboard(); Task { await model.startSearch() } }
            }

            VStack(spacing: 8) {
                Menu {
                    Button {
                        model.tag = nil
                        if model.listMode == .search, !(model.appName + model.repoName + model.author).isEmpty {
                            Task { await model.search(reset: true) }
                        }
                    } label: {
                        Text(L10n.t("全部标签", "All tags"))
                    }
                    ForEach(RepoTag.allCases) { tag in
                        Button {
                            model.tag = tag
                            Task { await model.startSearch() }
                        } label: {
                            Text(tag.title)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(model.tag?.title ?? L10n.t("全部标签", "All tags"))
                            .font(.subheadline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Image(systemName: "chevron.down")
                            .font(.caption2)
                    }
                    .frame(width: 128, height: 34)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemBackground)))
                }

                HStack(spacing: 4) {
                    Text(L10n.t("仅 ipa", "Only .ipa"))
                        .font(.subheadline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Toggle("", isOn: $model.onlyIPA)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .scaleEffect(0.72)
                        .frame(width: 38)
                }
                .frame(width: 128, height: 34)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemBackground)))
                .onChange(of: model.onlyIPA) { _ in
                    if model.listMode == .search {
                        Task { await model.search(reset: true) }
                    }
                }
                HStack(spacing: 6) {
                    Button {
                        model.appName = ""
                        model.repoName = ""
                        model.author = ""
                        model.results = []
                        model.hasMore = false
                        hideKeyboard()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundColor(.red)
                    }
                    .accessibilityLabel(L10n.t("清空", "Clear"))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    Button {
                        hideKeyboard()
                        Task { await model.startSearch() }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel(L10n.t("搜索", "Search"))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                }
                .frame(width: 128)
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
        )
        .padding(.horizontal)
    }

    private var allLibraryRecords: [RepoRecord] {
        var seen = Set<String>()
        var out: [RepoRecord] = []
        for record in library.mine + library.followed
            where !library.isRepoHidden(record) && !seen.contains(record.fullName) {
            seen.insert(record.fullName)
            out.append(record)
        }
        return out
    }

    private struct TagOption: Identifiable {
        let label: String
        let value: String
        var id: String { value }
    }

    /// The six fixed tags (localized) plus every tag the user added to a repo.
    private var allLibraryTags: [TagOption] {
        var out = RepoTag.allCases.map { TagOption(label: $0.title, value: $0.topic) }
        var seen = Set(out.map { $0.value })
        for record in allLibraryRecords {
            for tag in library.userTags(for: record) where !seen.contains(tag) {
                seen.insert(tag)
                out.append(TagOption(label: tag, value: tag))
            }
        }
        return out
    }

    private var filteredLibrary: [RepoRecord] {
        guard let selectedTag else { return allLibraryRecords }
        if RepoTag.allCases.contains(where: { $0.topic == selectedTag }) {
            return allLibraryRecords.filter { (($0.topics ?? []).contains(selectedTag)) }
        }
        return allLibraryRecords.filter { library.userTags(for: $0).contains(selectedTag) }
    }

    private var listButtons: some View {
        HStack(spacing: 8) {
            Button {
                selectedTag = nil
                if model.listMode == .library {
                    model.listMode = .search
                    model.results = []
                } else {
                    model.listMode = .library
                    model.results = []
                }
            } label: {
                Label(L10n.t("我的仓库", "My repos"), systemImage: "tray.full")
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(model.listMode == .library
                                               ? Color.accentColor.opacity(0.22)
                                               : Color(uiColor: .tertiarySystemBackground)))
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(allLibraryTags) { tag in
                        Button {
                            model.listMode = .library
                            selectedTag = (selectedTag == tag.value) ? nil : tag.value
                        } label: {
                            Text(tag.label)
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(selectedTag == tag.value
                                                           ? Color.accentColor.opacity(0.22)
                                                           : Color(uiColor: .tertiarySystemBackground)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(Color.primary.opacity(0.10), lineWidth: 1))
        .padding(.horizontal)
    }

    private var searchResults: some View {
        Group {
            if model.showsEmptyHint {
                VStack(spacing: 0) {
                    TrendingView(model: trendingModel, onlyIPA: model.onlyIPA) { repo in detail = repo }
                    Spacer(minLength: 0)
                        .contentShape(Rectangle())
                        .onTapGesture { hideKeyboard() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorText = model.errorText {
                VStack(spacing: 12) {
                    Spacer()
                    Text(errorText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Button(L10n.t("重试", "Retry")) {
                        Task { await model.search(reset: true) }
                    }
                    Spacer()
                }
            } else {
                List {
                    ForEach(model.results) { repo in
                        Button {
                            detail = repo
                        } label: {
                            repoRow(repo.record)
                                .background(ListScrollProbe(handle: scrollHandle))
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemBackground)))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .id(repo.id)
                    }
                    if model.hasMore {
                        Button {
                            Task { await model.loadMore() }
                        } label: {
                            HStack {
                                Spacer()
                                if model.loading {
                                    ProgressView()
                                } else {
                                    Text(L10n.t("加载更多", "Load more")).font(.footnote)
                                }
                                Spacer()
                            }
                        }
                        .disabled(model.loading)
                        .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
                .refreshable { await model.search(reset: true) }
            }
        }
    }

    private var savedList: some View {
        let records = filteredLibrary
        return Group {
            if records.isEmpty {
                VStack(spacing: 10) {
                    TrendingView(model: trendingModel, onlyIPA: model.onlyIPA) { repo in detail = repo }
                    Spacer()
                    Text(allLibraryRecords.isEmpty
                         ? L10n.t("我的仓库还是空的", "Your repo list is empty")
                         : L10n.t("没有符合标签的仓库", "No repos match this tag"))
                        .font(.footnote).foregroundColor(.secondary)
                        .contentShape(Rectangle())
                        .onTapGesture { hideKeyboard() }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(records) { record in
                        Button {
                            if let repo = makeSummary(from: record) {
                                detail = repo
                            }
                        } label: {
                            repoRow(record)
                                .background(ListScrollProbe(handle: scrollHandle))
                        }
                        .buttonStyle(.plain)
                        .id(record.fullName)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemBackground)))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            if isBound(record) {
                                Button(role: .destructive) {
                                    unbindRepo(record)
                                } label: {
                                    Label(L10n.t("解绑", "Unbind"), systemImage: "link.badge.minus")
                                }
                                .tint(.red)
                            } else {
                                Button {
                                    bind(record)
                                } label: {
                                    Label(L10n.t("绑定", "Bind"), systemImage: "link")
                                }
                                .tint(.accentColor)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if library.userTags(for: record).isEmpty {
                                Button {
                                    tagEditTarget = record
                                } label: {
                                    Label(L10n.t("添加标签", "Add tag"), systemImage: "tag")
                                }
                                .tint(.blue)
                            } else {
                                Button {
                                    library.setUserTags([], for: record)
                                } label: {
                                    Label(L10n.t("移除标签", "Remove tags"), systemImage: "tag.slash")
                                }
                                .tint(.orange)
                            }
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                library.remove(record)
                            } label: {
                                Label(L10n.t("移除仓库", "Remove repo"), systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
            }
        }
    }

    private func handleRepoSearchRequest(_ request: RepoSearchRequest?) {
        guard let request, !request.appName.isEmpty else { return }
        TabResetCenter.shared.repoSearchRequest = nil
        selectedTag = nil
        model.appName = request.appName
        model.repoName = ""
        model.author = ""
        model.tag = nil
        model.listMode = .search
        hideKeyboard()
        Task { await model.search(reset: true) }
    }

    private func handleRepoReset() {
        if scrollHandle.isScrolled() {
            scrollHandle.scrollToTop()
            return
        }
        if selectedTag != nil {
            withAnimation { selectedTag = nil }
            model.listMode = .library
            model.results = []
            return
        }
        // Back to the main repo page: neither "My repos" nor any tag selected.
        if model.listMode == .library {
            withAnimation { model.listMode = .search }
            model.results = []
            return
        }
        guard !model.appName.isEmpty || !model.repoName.isEmpty || !model.author.isEmpty
            || model.tag != nil || model.onlyIPA || model.sort != .best else { return }
        model.appName = ""
        model.repoName = ""
        model.author = ""
        model.tag = nil
        model.onlyIPA = false
        model.sort = .best
        model.results = []
    }

    private func isBound(_ record: RepoRecord) -> Bool {
        if library.pendingBinds[record.fullName] != nil { return true }
        guard let ref = record.ref else { return false }
        return provenance.sources.values.contains { $0.ref == ref }
    }

    private func unbindRepo(_ record: RepoRecord) {
        if library.pendingBinds[record.fullName] != nil {
            library.removePendingBind(record)
        }
        guard let ref = record.ref else { return }
        for (bundleID, bound) in provenance.sources where bound.ref == ref {
            GitHubProvenanceStore.shared.removeBinding(for: bundleID)
        }
        Logger.shared.log("RepoUnbind: \(record.fullName)")
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }

    private func bind(_ record: RepoRecord) {
        guard record.ref != nil else { return }
        bindTarget = record
    }

    private func confirmBinding(ref: GitHubSourceRef, record: RepoRecord, bundleID: String) {
        GitHubProvenanceStore.shared.setRef(ref, state: .confirmed, confidence: .manual, for: bundleID)
        GitHubProvenanceStore.shared.setAppName(record.name, for: bundleID)
        Logger.shared.log("RepoBind(manual): \(bundleID) -> \(record.fullName)")
        NotificationManager.shared.show(
            title: L10n.t("已绑定", "Bound"),
            message: "\(record.name) → \(bundleID)",
            type: .success)
    }

    private func repoRow(_ record: RepoRecord) -> some View {
        HStack(spacing: 12) {
            CachedImage(urlString: repoIcons.icon(for: record)) {
                Image(systemName: "shippingbox").foregroundColor(.secondary)
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.name).font(.headline).lineLimit(1)
                    if isBound(record) {
                        Text(L10n.t("已绑定", "Bound"))
                            .font(.system(size: 9, weight: .bold))
                            .padding(4)
                            .background(Color.gray.opacity(0.2))
                            .clipShape(Capsule())
                    }
                }
                if let description = record.description, !description.isEmpty {
                    Text(description).font(.caption).foregroundColor(.secondary).lineLimit(2)
                }
                if let topics = record.topics, !topics.isEmpty {
                    Text(topics.prefix(2).map { "#" + $0 }.joined(separator: "  "))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Label("\(record.stars)", systemImage: "star")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func makeSummary(from record: RepoRecord) -> GitHubRepoSummary? {
        var stable = 5381
        for byte in record.fullName.utf8 { stable = (stable &* 33) &+ Int(byte) }
        return GitHubRepoSummary(id: abs(stable & 0x7fffffff),
                                 name: record.name,
                                 fullName: record.fullName,
                                 owner: .init(login: record.owner, avatarURL: record.avatarURL),
                                 description: record.description,
                                 stars: record.stars,
                                 updatedAt: nil,
                                 topics: record.topics)
    }
}

// MARK: - Repo detail

struct RepoDetailView: View {
    let repo: GitHubRepoSummary
    let onlyIPA: Bool
    @EnvironmentObject var downloadManager: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = RepoLibraryStore.shared

    @State private var releases: [GitHubRelease] = []
    @State private var loading = true
    @State private var errorText: String? = nil
    @State private var showAllReleases = false
    @State private var previewImages: [String] = []
    @State private var readmeText: String = ""

    private var record: RepoRecord { repo.record }
    private var shownReleases: [GitHubRelease] {
        showAllReleases ? releases : Array(releases.prefix(2))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    introCard
                    if !previewImages.isEmpty {
                        previewRow
                    }
                    if !readmeText.isEmpty {
                        readmeCard
                    }
                    if loading {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 20)
                    } else if let errorText {
                        Text(errorText).font(.footnote).foregroundColor(.secondary).padding(.horizontal)
                    } else if releases.isEmpty {
                        Text(L10n.t("这个仓库没有 Release", "This repository has no releases"))
                            .font(.footnote).foregroundColor(.secondary).padding(.horizontal)
                    } else {
                        Text(L10n.t("版本历史", "Releases"))
                            .font(.headline)
                            .padding(.horizontal)
                        ForEach(shownReleases) { release in
                            releaseCard(release)
                        }
                        if releases.count > 2 {
                            Button(showAllReleases
                                   ? L10n.t("收起", "Show less")
                                   : L10n.t("查看全部 \(releases.count) 个版本", "Show all \(releases.count) releases")) {
                                withAnimation { showAllReleases.toggle() }
                            }
                            .font(.footnote)
                            .padding(.horizontal)
                        }
                    }
                }
                .padding(.vertical, 12)
            }
            .navigationTitle(repo.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(library.isInLibrary(record) ? L10n.t("移除", "Remove") : L10n.t("添加", "Add")) {
                        if library.isInLibrary(record) {
                            library.remove(record)
                        } else {
                            library.addMine(record)
                            library.markTrendingAdded(record.fullName)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if library.isTrendingIgnored(record.fullName) {
                        Button(L10n.t("已忽略", "Ignored")) { }
                            .disabled(true)
                    } else {
                        Button(L10n.t("忽略仓库", "Ignore")) {
                            library.ignoreTrending(record)
                        }
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
        }
        .task {
            await loadReleases()
            await loadReadmeImages()
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            CachedImage(urlString: RepoIconResolver.shared.icon(for: record)) {
                Image(systemName: "shippingbox").foregroundColor(.secondary)
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(repo.name).font(.title3.bold())
                Text(repo.fullName).font(.caption).foregroundColor(.secondary)
                HStack(spacing: 10) {
                    Label("\(repo.stars)", systemImage: "star").font(.caption)
                    Text(L10n.t("仓库作者", "Owner") + ": " + repo.owner.login)
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal)
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("介绍", "About")).font(.headline)
            TranslatableText(original: repo.description?.isEmpty == false ? repo.description! : L10n.t("这个仓库没有填写介绍，可以打开 GitHub 页面查看。",
                                                                                                        "This repository has no description. Open GitHub to read more."),
                             textFont: .footnote)
            if let topics = repo.topics, !topics.isEmpty {
                Text(topics.prefix(6).map { "#" + $0 }.joined(separator: "  "))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            if let url = URL(string: "https://github.com/\(repo.fullName)") {
                Link(destination: url) {
                    Label(L10n.t("在 GitHub 打开", "Open on GitHub"), systemImage: "arrow.up.right.square")
                        .font(.footnote)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .tertiarySystemBackground)))
        .padding(.horizontal)
    }

    private func releaseCard(_ release: GitHubRelease) -> some View {
        let assets = release.assets.filter { !onlyIPA || $0.name.lowercased().hasSuffix(".ipa") }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(release.name?.isEmpty == false ? release.name! : release.tagName)
                    .font(.subheadline.bold())
                if release.prerelease {
                    Text("pre").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.orange.opacity(0.2)).clipShape(Capsule())
                }
                Spacer()
                if let date = release.publishedAt.flatMap({ ISO8601DateFormatter().date(from: $0) }) {
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            if assets.isEmpty {
                Text(L10n.t("这个 Release 没有 ipa 资产", "No .ipa asset in this release"))
                    .font(.caption).foregroundColor(.secondary)
            }
            ScrollView(.vertical, showsIndicators: assets.count > 3) {
                VStack(spacing: 0) {
                    ForEach(assets, id: \.browserDownloadURL) { asset in
                        assetRow(asset, release: release)
                    }
                }
            }
            .frame(height: min(CGFloat(assets.count), 3) * 48)
            .scrollDisabled(assets.count <= 3)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .tertiarySystemBackground)))
        .padding(.horizontal)
    }

    private var readmeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("说明", "Description")).font(.headline)
            ScrollView {
                TranslatableText(original: readmeText, textFont: .footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .tertiarySystemBackground)))
        .padding(.horizontal)
    }

    private var previewRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(previewImages, id: \.self) { url in
                    CachedImage(urlString: url) {
                        Color.gray.opacity(0.15)
                    }
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 200, height: 300)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(.horizontal)
        }
    }

    /// README is the only place a GitHub repo carries screenshots; pull up to three images.
    private func loadReadmeImages() async {
        guard let ref = repo.ref,
              let url = URL(string: "https://api.github.com/repos/\(ref.slug)/readme") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        if let token = UserDefaults.standard.string(forKey: "kGitHubToken"), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { return }

        var found: [String] = []
        let patterns = ["!\\[[^\\]]*\\]\\(([^)\\s]+)", "<img[^>]+src=\"([^\"]+)\""]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, options: [], range: range) {
                if match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) {
                    found.append(String(text[r]))
                }
            }
        }
        var unique: [String] = []
        for raw in found {
            guard let resolved = resolveImage(raw, ref: ref) else { continue }
            if !unique.contains(resolved) { unique.append(resolved) }
            if unique.count >= 3 { break }
        }
        previewImages = unique
        readmeText = Self.cleanMarkdown(text)
    }

    /// Turn raw README markdown into readable plain text for the in-app description box.
    static func cleanMarkdown(_ text: String) -> String {
        var s = text
        // script/style/comments out
        s = s.replacingOccurrences(of: #"(?is)<(script|style)[^>]*>.*?</\1>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?s)<!--.*?-->"#, with: "", options: .regularExpression)
        // block-level HTML becomes line breaks
        s = s.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</(p|div|h[1-6]|li|tr|ul|ol|table)>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<(p|div|h[1-6]|li|tr|ul|ol|table)[^>]*>"#, with: "", options: .regularExpression)
        // images: markdown and HTML
        s = s.replacingOccurrences(of: #"!\[[^\]]*\]\([^)]+\)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<img[^>]*>"#, with: "", options: .regularExpression)
        // markdown links keep their text
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        // HTML links: keep inner text, drop the tag
        s = s.replacingOccurrences(of: #"(?i)</?a[^>]*>"#, with: "", options: .regularExpression)
        // any remaining tag
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        // HTML entities
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&#39;", "'"), ("&apos;", "'"), ("&mdash;", "—"), ("&ndash;", "–"),
            ("&hellip;", "…"), ("&middot;", "·"), ("&copy;", "©"), ("&trade;", "™"),
            ("&times;", "×"), ("&bull;", "•")
        ]
        for (from, to) in entities { s = s.replacingOccurrences(of: from, with: to) }
        // markdown decorations
        s = s.replacingOccurrences(of: #"(?m)^\s{0,3}#{1,6}\s*"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"`{1,3}"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: #"(?m)^\s*>\s?"#, with: "", options: .regularExpression)
        // tidy whitespace
        s = s.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\n\s*\n\s*\n+"#, with: "\n\n", options: .regularExpression)
        if s.count > 6000 { s = String(s.prefix(6000)) + "…" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func resolveImage(_ raw: String, ref: GitHubSourceRef) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("http") { return s }
        if s.hasPrefix("//") { return "https:" + s }
        if s.hasPrefix("/") { return "https://github.com" + s }
        return "https://raw.githubusercontent.com/\(ref.slug)/HEAD/\(s)"
    }

    private var boundBundleID: String? {
        GitHubProvenanceStore.shared.sources.first { $0.value.ref == repo.ref }?.key
    }

    /// Works even when the repo is not bound yet: fall back to an installed app with the
    /// same (or a containing) name, so the button state does not depend on binding.
    private var installedVersionForRepo: String? {
        if let bundleID = boundBundleID {
            return downloadManager.getInstalledVersion(bundleID: bundleID)
        }
        let name = repo.name.lowercased()
        if let app = downloadManager.installedApps.first(where: { $0.name.lowercased() == name })
            ?? downloadManager.installedApps.first(where: {
                let n = $0.name.lowercased()
                return n.contains(name) || name.contains(n)
            }) {
            return app.version
        }
        return nil
    }

    private func assetVersion(_ asset: GitHubRelease.Asset, release: GitHubRelease) -> String? {
        if let range = asset.name.range(of: #"(\d+(?:\.\d+)+)"#, options: .regularExpression) {
            return String(asset.name[range])
        }
        let tag = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        return tag.isEmpty ? nil : tag
    }

    private func assetRow(_ asset: GitHubRelease.Asset, release: GitHubRelease) -> some View {
        HStack {
            Image(systemName: asset.name.lowercased().hasSuffix(".ipa") ? "archivebox.fill" : "doc")
                .foregroundColor(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text(asset.name).font(.caption).lineLimit(1)
                if let size = asset.size {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            Spacer()
            assetControl(asset, release: release)
        }
        .frame(height: 48)
    }

    @ViewBuilder
    private func assetControl(_ asset: GitHubRelease.Asset, release: GitHubRelease) -> some View {
        let assetURL = URL(string: asset.browserDownloadURL)
        let local = assetURL.flatMap { downloadManager.getLocalFile(for: $0) }
        let version = assetVersion(asset, release: release)
        let installed = installedVersionForRepo
        let isIPA = asset.name.lowercased().hasSuffix(".ipa")

        if let url = assetURL, case .downloading(let progress, _, _) = downloadManager.getStatus(for: url) {
            ZStack {
                Circle().stroke(lineWidth: 3).opacity(0.2).foregroundColor(.blue)
                Circle().trim(from: 0, to: CGFloat(max(0.01, progress)))
                    .stroke(style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .foregroundColor(.blue)
                    .rotationEffect(Angle(degrees: -90))
                Text("\(Int(progress * 100))%").font(.system(size: 8)).foregroundColor(.blue)
            }
            .frame(width: 30, height: 30)
        } else if let local, isIPA {
            if let installed, let version, installed == version {
                Text(L10n.t("已安装", "Installed")).font(.caption.bold()).foregroundColor(.secondary)
            } else {
                Button(L10n.t("安装", "Install")) { install(local) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else if isIPA, let installed, let version, installed == version {
            Text(L10n.t("已安装", "Installed")).font(.caption.bold()).foregroundColor(.secondary)
        } else if isIPA, let installed, let version, VersionText.isNewer(version, than: installed) {
            Button(L10n.t("更新", "Update")) { download(asset) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        } else {
            Button(L10n.t("下载", "Download")) { download(asset) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    private func download(_ asset: GitHubRelease.Asset) {
        guard let url = URL(string: asset.browserDownloadURL) else { return }
        downloadManager.startDownload(url: url, notify: false)
    }

    private func install(_ file: URL) {
        Task {
            let result = await downloadManager.installIPA(file)
            if case .failed(let message) = result {
                NotificationManager.shared.show(
                    title: L10n.t("安装失败", "Install failed"),
                    message: message,
                    type: .error)
            }
        }
    }

    private func loadReleases() async {
        loading = true
        defer { loading = false }
        guard let ref = repo.ref else { errorText = L10n.t("仓库地址无效", "Invalid repository"); return }
        do {
            releases = try await GitHubAPI.fetchReleases(ref, token: UserDefaults.standard.string(forKey: "kGitHubToken"))
        } catch {
            errorText = error.localizedDescription
        }
    }
}


struct BindRepoSheet: View {
    let record: RepoRecord
    let apps: [LocalApp]
    var onPick: (LocalApp?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        onPick(nil)
                        dismiss()
                    } label: {
                        Label(L10n.t("绑定为新 App", "Bind as a new app"), systemImage: "plus.circle")
                    }
                } footer: {
                    Text(L10n.t("新 App 会在下载/安装这个仓库的 ipa 后自动绑定。",
                                "The new binding is created once this repo's ipa is downloaded or installed."))
                }
                Section(L10n.t("未绑定的已安装 App", "Installed apps without a binding")) {
                    if apps.isEmpty {
                        Text(L10n.t("没有未绑定的已安装 App", "No unbound installed apps"))
                            .foregroundColor(.secondary)
                    }
                    ForEach(apps) { app in
                        Button {
                            onPick(app)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name)
                                Text(app.bundleID).font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle(L10n.t("绑定到 App", "Bind to app"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("取消", "Cancel")) { dismiss() }
                }
            }
        }
    }
}

struct RepoTagSheet: View {
    let record: RepoRecord
    @ObservedObject private var library = RepoLibraryStore.shared
    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(record: RepoRecord) {
        self.record = record
        _text = State(initialValue: RepoLibraryStore.shared.userTags(for: record).joined(separator: ", "))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.t("标签（逗号分隔）", "Tags (comma separated)"), text: $text)
                } footer: {
                    Text(L10n.t("标签只用于「我的仓库」的筛选，不影响搜索结果。",
                                "Tags only filter My repos; search is unaffected."))
                }
            }
            .navigationTitle(record.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("保存", "Save")) {
                        let tags = text.split(whereSeparator: { $0 == "," || $0 == "，" })
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        library.setUserTags(tags, for: record)
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Trending recommendations

enum TrendingPeriod: String, CaseIterable, Identifiable {
    case today, week, month
    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return L10n.t("今天", "Today")
        case .week: return L10n.t("本周", "This week")
        case .month: return L10n.t("本月", "This month")
        }
    }

    var days: Int {
        switch self {
        case .today: return 1
        case .week: return 7
        case .month: return 30
        }
    }

    var sinceParam: String {
        switch self {
        case .today: return "daily"
        case .week: return "weekly"
        case .month: return "monthly"
        }
    }
}

/// Spoken-language filter, matching GitHub's own Trending page ("Chinese", "English", ...).
struct TrendingSpokenLanguage: Identifiable, Hashable {
    let code: String
    let name: String
    var id: String { code }

    static var all: [TrendingSpokenLanguage] {
        [
            .init(code: "zh", name: L10n.t("中文", "Chinese")),
            .init(code: "en", name: L10n.t("英语", "English")),
            .init(code: "ja", name: L10n.t("日语", "Japanese")),
            .init(code: "ko", name: L10n.t("韩语", "Korean")),
            .init(code: "es", name: L10n.t("西班牙语", "Spanish")),
            .init(code: "fr", name: L10n.t("法语", "French")),
            .init(code: "de", name: L10n.t("德语", "German")),
            .init(code: "ru", name: L10n.t("俄语", "Russian")),
            .init(code: "pt", name: L10n.t("葡萄牙语", "Portuguese")),
            .init(code: "it", name: L10n.t("意大利语", "Italian"))
        ]
    }
}

/// Fetches GitHub's own Trending page (HTML) so today/week/month, programming language and
/// spoken language match what the GitHub app/website shows. Falls back to the search API if the
/// page layout cannot be parsed.
enum GitHubTrendingClient {
    static func fetch(period: TrendingPeriod, language: String?,
                      spokenLanguage: TrendingSpokenLanguage?) async throws -> [GitHubRepoSummary] {
        do {
            var comps = URLComponents(string: "https://github.com/trending")!
            var items = [URLQueryItem(name: "since", value: period.sinceParam)]
            if let language, !language.isEmpty {
                items.append(URLQueryItem(name: "language", value: language.lowercased()))
            }
            if let spokenLanguage {
                items.append(URLQueryItem(name: "spoken_language_code", value: spokenLanguage.code))
            }
            comps.queryItems = items
            var request = URLRequest(url: comps.url!)
            request.timeoutInterval = 25
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                             forHTTPHeaderField: "User-Agent")
            request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw RepoSearchError.http(-1) }
            guard http.statusCode == 200 else { throw RepoSearchError.http(http.statusCode) }
            let html = String(data: data, encoding: .utf8) ?? ""
            let repos = parse(html)
            Logger.shared.log("Trending: \(period.rawValue) \(language ?? "all") \(spokenLanguage?.code ?? "any") -> \(repos.count)")
            if !repos.isEmpty { return repos }
        } catch {
            Logger.shared.warn("Trending page failed: \(error.localizedDescription)")
        }
        return try await GitHubRepoSearchClient.trending(period: period, language: language)
    }

    private static func parse(_ html: String) -> [GitHubRepoSummary] {
        guard let regex = try? NSRegularExpression(pattern: "<article class=\"Box-row\">([\\s\\S]*?)</article>") else { return [] }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var out: [GitHubRepoSummary] = []
        for match in matches where match.numberOfRanges > 1 {
            let article = ns.substring(with: match.range(at: 1))
            guard let fullName = firstGroup("<h2[^>]*>[\\s\\S]*?<a[^>]*href=\"/([^\"/]+/[^\"/]+)\"", in: article) else { continue }
            let parts = fullName.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let owner = parts[0]
            let name = parts[1]
            let description = firstGroup("<p[^>]*class=\"col-9[^\"]*\"[^>]*>([\\s\\S]*?)</p>", in: article).map(cleanText)
            var stars = 0
            if let starText = firstGroup("stargazers\"[\\s\\S]*?</svg>\\s*([0-9,]+)</a>", in: article) {
                stars = Int(starText.replacingOccurrences(of: ",", with: "")) ?? 0
            }
            var forks: Int? = nil
            if let forkText = firstGroup("forks\"[\\s\\S]*?</svg>\\s*([0-9,]+)</a>", in: article) {
                forks = Int(forkText.replacingOccurrences(of: ",", with: ""))
            }
            let language = firstGroup("itemprop=\"programmingLanguage\">([^<]+)<", in: article)
            out.append(GitHubRepoSummary(
                id: abs(fullName.hashValue),
                name: name,
                fullName: fullName,
                owner: .init(login: owner, avatarURL: "https://github.com/\(owner).png?size=200"),
                description: description,
                stars: stars,
                updatedAt: nil,
                topics: nil,
                forks: forks,
                openIssues: nil,
                language: language))
        }
        return out
    }

    private static func firstGroup(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private static func cleanText(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (from, to) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"),
                           ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " ")] {
            s = s.replacingOccurrences(of: from, with: to)
        }
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Same-day cache for trending results, so switching tabs or reopening the page does not spend
/// GitHub search calls.
enum TrendingAlgorithm: String, CaseIterable, Identifiable {
    case githubTrending = "github"
    case personalized = "personal"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .githubTrending: return L10n.t("GitHub 热门", "Trending")
        case .personalized: return L10n.t("个性推荐", "For You")
        }
    }
}

struct TrendingContext: Equatable {
    var period: TrendingPeriod
    var language: String?
    var spokenLanguage: TrendingSpokenLanguage?
    var onlyIPA: Bool
}

/// One recommendation source. To add another algorithm later: add a case to TrendingAlgorithm and
/// a conforming provider here; the store and carousel UI stay unchanged.
@MainActor
protocol TrendingFeedProvider {
    func fetchBatch(context: TrendingContext, page: Int, excluding: Set<String>) async throws -> [GitHubRepoSummary]
}

/// Current behaviour: GitHub's Trending page (or ipa-search when "Only ipa" is on), with later
/// pages coming from GitHub search because the Trending page has no pagination.
@MainActor
struct GitHubTrendingFeedProvider: TrendingFeedProvider {
    func fetchBatch(context: TrendingContext, page: Int, excluding: Set<String>) async throws -> [GitHubRepoSummary] {
        let raw: [GitHubRepoSummary]
        if context.onlyIPA {
            raw = try await GitHubRepoSearchClient.ipaTrending(period: context.period, language: context.language, page: page)
        } else if page <= 1 {
            raw = try await GitHubTrendingClient.fetch(period: context.period, language: context.language,
                                                       spokenLanguage: context.spokenLanguage)
        } else {
            raw = try await GitHubRepoSearchClient.trendingPage(period: context.period, language: context.language, page: page)
        }
        let library = RepoLibraryStore.shared
        return raw.filter { repo in
            !excluding.contains(repo.fullName)
                && !library.isTrendingIgnored(repo.fullName)
                && !library.trendingAddedRepos.contains(repo.fullName)
                && !library.containsRepo(fullName: repo.fullName)
        }
    }
}

/// Personalised feed: topics/languages of repos the user added are positive signals; topics and
/// languages of repos explicitly ignored are negative signals. The scoring is intentionally simple
/// so it can be replaced without touching the UI.
@MainActor
struct PersonalizedTrendingFeedProvider: TrendingFeedProvider {
    struct Interests {
        var topics: [String] = []
        var languages: [String] = []
        var blockedTopics: Set<String> = []
        var blockedLanguages: Set<String> = []
    }

    static func currentInterests() -> Interests {
        let library = RepoLibraryStore.shared
        var topicScore: [String: Int] = [:]
        var languageScore: [String: Int] = [:]
        func add(_ record: RepoRecord, weight: Int) {
            for topic in record.topics ?? [] {
                topicScore[topic.lowercased(), default: 0] += weight
            }
            if let lang = record.language?.lowercased(), !lang.isEmpty {
                languageScore[lang, default: 0] += weight
            }
        }
        for record in library.mine { add(record, weight: 2) }
        for record in library.followed { add(record, weight: 2) }
        for record in library.ignoredTrendingRepos.values { add(record, weight: -2) }

        var result = Interests()
        result.topics = topicScore.filter { $0.value > 0 }.sorted { $0.value > $1.value }.map(\.key)
        result.languages = languageScore.filter { $0.value > 0 }.sorted { $0.value > $1.value }.map(\.key)
        result.blockedTopics = Set(topicScore.filter { $0.value <= 0 }.keys)
        result.blockedLanguages = Set(languageScore.filter { $0.value <= 0 }.keys)
        return result
    }

    func fetchBatch(context: TrendingContext, page: Int, excluding: Set<String>) async throws -> [GitHubRepoSummary] {
        let interests = Self.currentInterests()
        let topics = Array(interests.topics.prefix(3))
        let languages = Array(interests.languages.prefix(2))
        if topics.isEmpty && languages.isEmpty {
            return try await GitHubTrendingFeedProvider().fetchBatch(context: context, page: page, excluding: excluding)
        }
        var merged: [String: GitHubRepoSummary] = [:]
        let cat = context
        await withTaskGroup(of: [GitHubRepoSummary].self) { group in
            for topic in topics {
                group.addTask {
                    (try? await GitHubRepoSearchClient.byTopic(topic: topic, language: cat.language,
                                                                period: cat.period, page: page)) ?? []
                }
            }
            for language in languages {
                group.addTask {
                    (try? await GitHubRepoSearchClient.byLanguage(language, period: cat.period, page: page)) ?? []
                }
            }
            for await batch in group {
                for repo in batch { merged[repo.fullName] = repo }
            }
        }
        let library = RepoLibraryStore.shared
        var list = merged.values.filter { repo in
            !excluding.contains(repo.fullName)
                && !library.isTrendingIgnored(repo.fullName)
                && !library.trendingAddedRepos.contains(repo.fullName)
                && !library.containsRepo(fullName: repo.fullName)
        }
        list = list.filter { repo in
            let topics = Set((repo.topics ?? []).map { $0.lowercased() })
            if !topics.isDisjoint(with: interests.blockedTopics) { return false }
            if let lang = repo.language?.lowercased(), interests.blockedLanguages.contains(lang) { return false }
            return true
        }
        if context.onlyIPA {
            list = await GitHubRepoSearchClient.withIPAOnly(list)
        }
        list.sort { $0.stars > $1.stars }
        if list.isEmpty {
            return try await GitHubTrendingFeedProvider().fetchBatch(context: context, page: page, excluding: excluding)
        }
        return list
    }
}

@MainActor
final class TrendingStore {
    static let shared = TrendingStore()
    private struct Entry: Codable {
        let repos: [GitHubRepoSummary]
        let fetchedAt: Date
    }
    private let key = "kTrendingCacheV1"
    private var cache: [String: Entry] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let map = try? JSONDecoder().decode([String: Entry].self, from: data) {
            cache = map
        }
    }

    var cacheSizeBytes: Int {
        UserDefaults.standard.data(forKey: key)?.count ?? 0
    }

    func cached(context: TrendingContext) -> [GitHubRepoSummary]? {
        guard let entry = cache[cacheKey(context)],
              Calendar.current.isDate(entry.fetchedAt, inSameDayAs: Date()) else { return nil }
        return entry.repos
    }

    func fetch(context: TrendingContext, algorithm: TrendingAlgorithm) async throws -> [GitHubRepoSummary] {
        if algorithm == .githubTrending {
            if let cached = cached(context: context) { return cached }
            let repos = try await GitHubTrendingFeedProvider().fetchBatch(context: context, page: 1, excluding: [])
            cache[cacheKey(context)] = Entry(repos: repos, fetchedAt: Date())
            if let data = try? JSONEncoder().encode(cache) {
                UserDefaults.standard.set(data, forKey: key)
            }
            Logger.shared.log("Trending: \(context.period.rawValue) \(context.language ?? "all") \(context.spokenLanguage?.code ?? "any") ipa=\(context.onlyIPA) -> \(repos.count)")
            return repos
        }
        let repos = try await PersonalizedTrendingFeedProvider().fetchBatch(context: context, page: 1, excluding: [])
        Logger.shared.log("Trending personal: \(context.period.rawValue) -> \(repos.count)")
        return repos
    }

    func fetchMore(context: TrendingContext, algorithm: TrendingAlgorithm,
                   page: Int, excluding: Set<String>) async throws -> [GitHubRepoSummary] {
        let provider: TrendingFeedProvider = algorithm == .githubTrending
            ? GitHubTrendingFeedProvider() : PersonalizedTrendingFeedProvider()
        let repos = try await provider.fetchBatch(context: context, page: page, excluding: excluding)
        Logger.shared.log("Trending more(\(algorithm.rawValue)): page \(page) -> \(repos.count)")
        return repos
    }

    func clear() {
        cache = [:]
        UserDefaults.standard.removeObject(forKey: key)
    }

    private func cacheKey(_ context: TrendingContext) -> String {
        "\(context.period.rawValue)|\(context.language ?? "all")|\(context.spokenLanguage?.code ?? "any")|\(context.onlyIPA ? "ipa" : "all")"
    }
}

@MainActor
final class TrendingViewModel: ObservableObject {
    @Published var period: TrendingPeriod = .today
    @Published var language: String? = nil
    @Published var spokenLanguage: TrendingSpokenLanguage? = nil
    @Published var repos: [GitHubRepoSummary] = []
    @Published var page = 0
    @Published var loading = false
    @Published var loadingMore = false
    @Published var errorText: String? = nil
    @Published var nextProviderPage = 1
    @Published var buffer: [GitHubRepoSummary] = []
    @Published var seenThisSession: Set<String> = []
    @Published var noMore = false

    private let pageSize = 10
    private let library = RepoLibraryStore.shared
    private var algorithm: TrendingAlgorithm = .githubTrending
    private var onlyIPA = false
    private var didLoad = false
    private var loadTask: Task<Void, Never>? = nil

    var context: TrendingContext {
        TrendingContext(period: period, language: language, spokenLanguage: spokenLanguage, onlyIPA: onlyIPA)
    }

    func loadIfNeeded(algorithm: TrendingAlgorithm, onlyIPA: Bool) {
        guard !didLoad else { return }
        didLoad = true
        reload(algorithm: algorithm, onlyIPA: onlyIPA)
    }

    /// Start a new feed. The state lives here (owned by the Repos tab) so switching tabs does not
    /// throw away the round; only an explicit filter/algorithm change or Continue refreshes it.
    func reload(algorithm: TrendingAlgorithm, onlyIPA: Bool) {
        self.algorithm = algorithm
        self.onlyIPA = onlyIPA
        loadTask?.cancel()
        loadTask = Task {
            loading = true
            loadingMore = false
            errorText = nil
            repos = []
            buffer = []
            page = 0
            nextProviderPage = 1
            seenThisSession = []
            noMore = false
            let ctx = context
            do {
                let initial = try await TrendingStore.shared.fetch(context: ctx, algorithm: algorithm)
                guard !Task.isCancelled else { loading = false; return }
                buffer = initial
                await fillRound(target: pageSize)
                markViewed(0)
            } catch {
                guard !Task.isCancelled else { loading = false; return }
                errorText = error.localizedDescription
            }
            loading = false
        }
    }

    func finishRound() {
        // Added/ignored repos were removed as soon as those buttons were tapped, so what remains
        // are the repos the user did not act on; top up the round to 10 with fresh recommendations.
        page = 0
        loadTask?.cancel()
        loadTask = Task {
            loadingMore = true
            await fillRound(target: pageSize)
            markViewed(0)
            loadingMore = false
        }
    }

    func continueRound() {
        repos = []
        page = 0
        loadTask?.cancel()
        loadTask = Task {
            loadingMore = true
            await fillRound(target: pageSize)
            markViewed(0)
            loadingMore = false
        }
    }

    func markViewed(_ newPage: Int) {
        guard repos.indices.contains(newPage) else { return }
        library.markTrendingViewed(repos[newPage].fullName)
    }

    func add(_ repo: GitHubRepoSummary) {
        if !library.containsRepo(fullName: repo.fullName) {
            library.addMine(repo.record)
        }
        library.markTrendingAdded(repo.fullName)
        removeFromRound(repo)
    }

    func ignore(_ repo: GitHubRepoSummary) {
        library.ignoreTrending(repo.record)
        removeFromRound(repo)
    }

    private func removeFromRound(_ repo: GitHubRepoSummary) {
        guard let index = repos.firstIndex(where: { $0.fullName == repo.fullName }) else { return }
        repos.remove(at: index)
        if page >= repos.count {
            page = max(0, repos.count - 1)
        }
    }

    private func popNextFromBuffer() -> GitHubRepoSummary? {
        while !buffer.isEmpty {
            let repo = buffer.removeFirst()
            if seenThisSession.contains(repo.fullName) { continue }
            if library.isTrendingIgnored(repo.fullName) { continue }
            if library.trendingAddedRepos.contains(repo.fullName) { continue }
            if library.containsRepo(fullName: repo.fullName) { continue }
            seenThisSession.insert(repo.fullName)
            return repo
        }
        return nil
    }

    private func fillRound(target: Int) async {
        while repos.count < target, let next = popNextFromBuffer() {
            repos.append(next)
        }
        var emptyStreak = 0
        while repos.count < target, nextProviderPage <= 24 {
            loadingMore = true
            let ctx = context
            let algo = algorithm
            let excluded = seenThisSession
            let pageToFetch = nextProviderPage
            nextProviderPage += 1
            do {
                let batch = try await TrendingStore.shared.fetchMore(context: ctx, algorithm: algo,
                                                                     page: pageToFetch, excluding: excluded)
                emptyStreak = batch.isEmpty ? emptyStreak + 1 : 0
                buffer.append(contentsOf: batch)
            } catch {
                emptyStreak += 1
            }
            while repos.count < target, let next = popNextFromBuffer() {
                repos.append(next)
            }
            loadingMore = false
            if emptyStreak >= 3 { break }
        }
        if nextProviderPage > 24 { noMore = true }
    }
}

struct TrendingView: View {
    @ObservedObject var model: TrendingViewModel
    var onlyIPA: Bool = false
    let onOpen: (GitHubRepoSummary) -> Void
    @AppStorage("kTrendingAlgorithm") private var algorithmRaw = TrendingAlgorithm.githubTrending.rawValue
    @ObservedObject private var library = RepoLibraryStore.shared
    @ObservedObject private var icons = RepoIconResolver.shared

    private static let languages = ["Swift", "Objective-C", "Kotlin", "Java", "JavaScript",
                                    "TypeScript", "Python", "Go", "Rust", "C", "C++", "C#"]

    private var algorithm: TrendingAlgorithm {
        TrendingAlgorithm(rawValue: algorithmRaw) ?? .githubTrending
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            periodPicker
            content
        }
        .padding(.top, 2)
        .onAppear { model.loadIfNeeded(algorithm: algorithm, onlyIPA: onlyIPA) }
        .onChange(of: onlyIPA) { _ in model.reload(algorithm: algorithm, onlyIPA: onlyIPA) }
        .onChange(of: algorithmRaw) { _ in model.reload(algorithm: algorithm, onlyIPA: onlyIPA) }
        .onChange(of: model.page) { newPage in model.markViewed(newPage) }
    }

    private var header: some View {
        HStack(spacing: 6) {
            algorithmButton(.githubTrending)
            algorithmButton(.personalized)
            Spacer(minLength: 2)
            programmingLanguageMenu
            spokenLanguageMenu
        }
        .padding(.horizontal)
    }

    private func algorithmButton(_ option: TrendingAlgorithm) -> some View {
        let selected = algorithm == option
        return Button {
            if algorithmRaw != option.rawValue {
                algorithmRaw = option.rawValue
            }
        } label: {
            Text(option.title)
                .font(.footnote.weight(selected ? .semibold : .regular))
                .foregroundColor(selected ? .primary : .secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(selected
                                   ? Color.accentColor.opacity(0.18)
                                   : Color(uiColor: .tertiarySystemFill))
                )
        }
        .buttonStyle(.plain)
    }

    private var programmingLanguageMenu: some View {
        Menu {
            Button {
                model.language = nil
                model.reload(algorithm: algorithm, onlyIPA: onlyIPA)
            } label: {
                Text(L10n.t("全部", "Any"))
            }
            ForEach(Self.languages, id: \.self) { lang in
                Button {
                    model.language = lang
                    model.reload(algorithm: algorithm, onlyIPA: onlyIPA)
                } label: {
                    Text(lang)
                }
            }
        } label: {
            menuLabel(model.language ?? L10n.t("编程语言", "Language"))
        }
    }

    private var spokenLanguageMenu: some View {
        Menu {
            Button {
                model.spokenLanguage = nil
                model.reload(algorithm: algorithm, onlyIPA: onlyIPA)
            } label: {
                Text(L10n.t("不限", "Any"))
            }
            ForEach(TrendingSpokenLanguage.all) { lang in
                Button(lang.name) {
                    model.spokenLanguage = lang
                    model.reload(algorithm: algorithm, onlyIPA: onlyIPA)
                }
            }
        } label: {
            menuLabel(model.spokenLanguage?.name ?? L10n.t("交流语言", "Spoken"))
        }
    }

    private func menuLabel(_ title: String) -> some View {
        HStack(spacing: 3) {
            Text(title)
                .font(.footnote)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.caption2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
    }

    private var periodPicker: some View {
        Picker("", selection: Binding(
            get: { model.period },
            set: { newValue in
                model.period = newValue
                model.reload(algorithm: algorithm, onlyIPA: onlyIPA)
            }
        )) {
            ForEach(TrendingPeriod.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal)
    }

    @ViewBuilder
    private var content: some View {
        if model.loading && model.repos.isEmpty {
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
            .padding(.vertical, 30)
        } else if let errorText = model.errorText {
            VStack(spacing: 8) {
                Text(errorText)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                Button(L10n.t("重试", "Retry")) {
                    model.reload(algorithm: algorithm, onlyIPA: onlyIPA)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        } else if model.repos.isEmpty {
            Text(L10n.t("没有找到热门仓库", "No trending repos found"))
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
        } else {
            carousel
        }
    }

    private var carousel: some View {
        VStack(spacing: 6) {
            TabView(selection: $model.page) {
                ForEach(Array(model.repos.enumerated()), id: \.element.id) { index, repo in
                    TrendingCard(repo: repo,
                                 iconURL: iconURL(for: repo),
                                 onOpen: { onOpen(repo) },
                                 onAdd: { model.add(repo) },
                                 onIgnore: { model.ignore(repo) })
                        .padding(.horizontal, 14)
                        .tag(index)
                }
                TrendingRoundSummaryCard(viewed: library.trendingViewedRepos.count,
                                         added: library.trendingAddedRepos.count,
                                         ignored: library.ignoredTrendingRepos.count,
                                         onDone: { model.finishRound() },
                                         onContinue: { model.continueRound() })
                    .padding(.horizontal, 14)
                    .tag(model.repos.count)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: 300)
            HStack(spacing: 6) {
                ForEach(0..<model.repos.count, id: \.self) { index in
                    Circle()
                        .fill(index == model.page ? Color.primary : Color.primary.opacity(0.22))
                        .frame(width: 6, height: 6)
                }
            }
            .frame(maxWidth: .infinity)
            if model.loadingMore {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    private func iconURL(for repo: GitHubRepoSummary) -> String? {
        RepoIconResolver.shared.icon(for: repo.record)
            ?? repo.owner.avatarURL
            ?? "https://github.com/\(repo.owner.login).png?size=200"
    }
}

struct TrendingCard: View {
    let repo: GitHubRepoSummary
    let iconURL: String?
    let onOpen: () -> Void
    let onAdd: () -> Void
    let onIgnore: () -> Void

    @State private var translatedDescription: String? = nil
    @State private var showingTranslation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 10) {
                        CachedImage(urlString: iconURL) {
                            Image(systemName: "shippingbox").foregroundColor(.secondary)
                        }
                        .frame(width: 46, height: 46)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(repo.name)
                                .font(.headline)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(L10n.t("作者：", "Author: ") + repo.owner.login)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Text(L10n.t("仓库：", "Repo: ") + repo.fullName)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        if let description = repo.description, !description.isEmpty {
                            TranslateToggleButton(original: description,
                                                  translatedText: $translatedDescription,
                                                  showingTranslation: $showingTranslation)
                        }
                    }
                    if let description = repo.description, !description.isEmpty {
                        Text(showingTranslation ? (translatedDescription ?? description) : description)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button(action: onOpen) {
                HStack(spacing: 12) {
                    stat(icon: "star.fill", value: "\(repo.stars)")
                    stat(icon: "tuningfork", value: repo.forks.map { "\($0)" } ?? "-")
                    stat(icon: "exclamationmark.bubble", value: repo.openIssues.map { "\($0)" } ?? "-")
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 4) {
                    if let topics = repo.topics, !topics.isEmpty {
                        Text(topics.prefix(4).map { "#\($0)" }.joined(separator: " "))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    HStack(spacing: 8) {
                        if let language = repo.language, !language.isEmpty {
                            Text(language)
                                .font(.caption2.weight(.medium))
                                .foregroundColor(.secondary)
                        }
                        if let updatedAt = repo.updatedAt, updatedAt.count >= 10 {
                            Text(L10n.t("更新于 \(String(updatedAt.prefix(10)))", "Updated \(String(updatedAt.prefix(10)))"))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                Button(action: onAdd) {
                    Text(L10n.t("添加仓库", "Add repo"))
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.bordered)
                Button(action: onIgnore) {
                    Text(L10n.t("忽略仓库", "Ignore"))
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: 300, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
        )
    }

    private func stat(icon: String, value: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(value)
                .font(.caption2)
                .foregroundColor(.primary)
        }
    }
}

struct TrendingRoundSummaryCard: View {
    let viewed: Int
    let added: Int
    let ignored: Int
    let onDone: () -> Void
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 4)
            Text(L10n.t("本轮推荐到此结束", "That's the end of this round"))
                .font(.title3.weight(.bold))
            Text(L10n.t("推荐数据总览（所有算法累计）", "Recommendation stats (all algorithms)"))
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(spacing: 0) {
                stat(L10n.t("已查看仓库", "Repos viewed"), viewed)
                Divider().frame(height: 40)
                stat(L10n.t("已加入仓库", "Repos added"), added)
                Divider().frame(height: 40)
                stat(L10n.t("已忽略仓库", "Repos ignored"), ignored)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemBackground))
            )
            Text(L10n.t("完成：保留本轮未加入的仓库，并补上新推荐；继续：直接刷新一批新的推荐。",
                        "Done: keep repos you did not add and top up with new ones; Continue: load a fresh batch."))
                .font(.caption2)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Spacer(minLength: 4)
            HStack(spacing: 10) {
                Button(L10n.t("完成", "Done"), action: onDone)
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                Button(L10n.t("继续", "Continue"), action: onContinue)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
        )
    }

    private func stat(_ title: String, _ value: Int) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text("\(value)")
                .font(.title2.weight(.bold))
        }
        .frame(maxWidth: .infinity)
    }
}

struct IgnoredReposView: View {
    @ObservedObject private var library = RepoLibraryStore.shared

    private var records: [RepoRecord] {
        library.ignoredTrendingRepos.values.sorted {
            $0.fullName.localizedCaseInsensitiveCompare($1.fullName) == .orderedAscending
        }
    }

    var body: some View {
        List {
            Section {
                if records.isEmpty {
                    Text(L10n.t("还没有忽略的仓库", "No ignored repositories yet"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(records) { record in
                        HStack(spacing: 10) {
                            CachedImage(urlString: RepoIconResolver.shared.icon(for: record)) {
                                Image(systemName: "shippingbox").foregroundColor(.secondary)
                            }
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.name).lineLimit(1)
                                Text(record.fullName).font(.caption).foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button(L10n.t("移出忽略", "Unignore")) {
                                library.unignoreTrending(record)
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets { library.unignoreTrending(records[index]) }
                    }
                }
            }
        }
        .navigationTitle(L10n.t("已忽略仓库", "Ignored repositories"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }
}
