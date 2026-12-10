import Foundation
import Combine

/// What the releases page says about Livebox itself.
struct SelfUpdateInfo {
    let version: String
    let publishedAt: Date?
    let pageURL: URL
    let assetName: String?
}

/// Checks the app's own GitHub releases. Livebox lives inside LiveContainer, so the only sensible
/// action is to point the user at the release page: replacing the running bundle from inside the
/// process cannot be finished.
enum SelfUpdateChecker {
    static let ref = GitHubSourceRef(owner: "noneedtobesad7-sketch", repo: "Livebox")

    static var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
    }

    /// nil == already on the newest release; throws when GitHub cannot be reached.
    static func latest() async throws -> SelfUpdateInfo? {
        let rawToken = (UserDefaults.standard.string(forKey: "kGitHubToken") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let list = try await GitHubAPI.fetchReleases(ref, token: rawToken.isEmpty ? nil : rawToken)
        let usable = list.filter { !$0.draft && $0.ipaAsset(matching: "Livebox") != nil }
        guard let newest = usable.max(by: { VersionText.isNewer($1.version, than: $0.version) }),
              let asset = newest.ipaAsset(matching: "Livebox") else { return nil }
        guard VersionText.isNewer(newest.version, than: currentVersion) else { return nil }
        guard let page = URL(string: "https://github.com/\(ref.owner)/\(ref.repo)/releases/tag/\(newest.tagName)") else {
            return nil
        }
        return SelfUpdateInfo(version: newest.version,
                              publishedAt: newest.publishedDate,
                              pageURL: page,
                              assetName: asset.name)
    }
}

enum SelfUpdateResult {
    case update(SelfUpdateInfo)
    case latest(String)
    case failed(String)
}

/// One automatic check per launch at most; the 6-hour throttle is stored only after a successful
/// check, so a failed request is retried on the next cold start.
@MainActor
final class SelfUpdateCenter: ObservableObject {
    static let shared = SelfUpdateCenter()

    @Published private(set) var result: SelfUpdateResult? = nil
    @Published private(set) var isChecking = false

    private var didAutoCheck = false
    private let lastCheckKey = "kLastSelfUpdateCheck"

    private init() {}

    func dismiss() {
        result = nil
    }

    func check(manual: Bool) async {
        guard !isChecking else { return }
        if !manual {
            guard !didAutoCheck else { return }
            didAutoCheck = true
            if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date,
               Date().timeIntervalSince(last) < 6 * 3600 {
                Logger.shared.log("SelfUpdate: skipped (checked within 6h)")
                return
            }
        }
        isChecking = true
        defer { isChecking = false }

        do {
            if let info = try await SelfUpdateChecker.latest() {
                Logger.shared.log("SelfUpdate: current \(SelfUpdateChecker.currentVersion), latest \(info.version) -> update available")
                result = .update(info)
            } else {
                Logger.shared.log("SelfUpdate: current \(SelfUpdateChecker.currentVersion) -> up to date")
                UserDefaults.standard.set(Date(), forKey: lastCheckKey)
                if manual { result = .latest(SelfUpdateChecker.currentVersion) }
            }
        } catch {
            Logger.shared.warn("SelfUpdate: check failed: \(error.localizedDescription)")
            if manual { result = .failed(error.localizedDescription) }
        }
    }
}
