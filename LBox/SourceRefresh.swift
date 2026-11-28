import Foundation

/// How often the store re-downloads its repository JSON (the "自动刷新频率" setting).
enum SourceRefresh {
    static let lastFetchKey = "kSourceLastFetchDate"
    static let defaultInterval: TimeInterval = 8 * 3600

    static var lastFetch: Date? {
        UserDefaults.standard.object(forKey: lastFetchKey) as? Date
    }

    static func shouldRefresh(interval: TimeInterval, now: Date = Date()) -> Bool {
        guard interval > 0 else { return false }
        guard let last = lastFetch else { return true }
        return now.timeIntervalSince(last) >= interval
    }

    static func markFetched(_ date: Date = Date()) {
        UserDefaults.standard.set(date, forKey: lastFetchKey)
    }
}
