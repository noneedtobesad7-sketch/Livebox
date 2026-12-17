import Combine
import Foundation
import SwiftUI
import WebKit

/// A saved URL in 下载管理 › URL收藏. Purely a bookmark list: it does not try to
/// parse the page or check for updates, it just opens the page in the in-app browser.
struct URLBookmark: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var title: String
    var urlString: String
    var date: Date = Date()
    var hidden: Bool? = nil
}

@MainActor
final class URLBookmarkStore: ObservableObject {
    static let shared = URLBookmarkStore()

    @Published private(set) var bookmarks: [URLBookmark] = []
    private let fileURL: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        fileURL = support.appendingPathComponent("url_bookmarks.json")
        load()
    }

    func add(title: String, urlString: String) {
        let clean = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        bookmarks.append(URLBookmark(title: name.isEmpty ? clean : name, urlString: clean))
        save()
    }

    func remove(_ bookmark: URLBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        save()
    }

    func isHidden(_ bookmark: URLBookmark) -> Bool {
        bookmarks.first(where: { $0.id == bookmark.id })?.hidden == true
    }

    func setHidden(_ bookmark: URLBookmark, hidden: Bool) {
        guard let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        bookmarks[index].hidden = hidden
        save()
    }

    func exportJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(bookmarks),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    /// Accepts the bookmark array format and the older "my external links" JSON
    /// (`[{ "url": ..., "appName": ... }]`). Merges by URL.
    func importJSON(_ text: String) -> RestoreSummary {
        var summary = RestoreSummary()
        let data = Data(text.utf8)
        var incoming: [URLBookmark] = []
        if let list = try? JSONDecoder().decode([URLBookmark].self, from: data) {
            incoming = list
        } else if let legacy = try? JSONDecoder().decode([LegacyExternalLink].self, from: data) {
            incoming = legacy.map {
                URLBookmark(title: ($0.appName ?? "").isEmpty ? $0.url : ($0.appName ?? $0.url),
                            urlString: $0.url)
            }
        } else {
            // Plain URL lines, one per line.
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                let fixed = line.lowercased().hasPrefix("http") ? line : "https://" + line
                if let url = URL(string: fixed), url.host != nil {
                    incoming.append(URLBookmark(title: line, urlString: url.absoluteString))
                } else {
                    summary.skipped += 1
                }
            }
            if incoming.isEmpty {
                summary.skipped = max(1, summary.skipped)
                summary.note = L10n.t("无法解析 JSON 或 URL 列表", "Could not parse JSON or URL list")
                return summary
            }
        }
        for item in incoming {
            let url = item.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { summary.skipped += 1; continue }
            let name = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = name.isEmpty ? url : name
            if let index = bookmarks.firstIndex(where: { $0.urlString == url }) {
                if bookmarks[index].title != title { bookmarks[index].title = title }
                summary.replaced += 1
            } else {
                bookmarks.append(URLBookmark(title: title, urlString: url))
                summary.added += 1
            }
        }
        save()
        return summary
    }

    private struct LegacyExternalLink: Codable {
        let url: String
        let appName: String?
    }

    func removeAll() {
        bookmarks = []
        try? FileManager.default.removeItem(at: fileURL)
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([URLBookmark].self, from: data) else { return }
        bookmarks = list
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(bookmarks) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

struct AddBookmarkSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var urlString = ""
    var onSave: (String, String) -> Void

    init(onSave: @escaping (String, String) -> Void) {
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.t("名称（可留空）", "Name (optional)"), text: $title)
                    TextField("https://example.com/app.ipa", text: $urlString)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                } footer: {
                    Text(L10n.t("打开后会显示网页；点网页里的下载链接，文件会直接存进下载目录。",
                                "The page opens inside Livebox. Tapping a download link there saves the file straight into the downloads folder."))
                }
            }
            .navigationTitle(L10n.t("添加 URL 收藏", "Add URL"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("保存", "Save")) {
                        onSave(title, urlString)
                        dismiss()
                    }
                    .disabled(urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

struct BrowserSheet: View {
    let bookmark: URLBookmark
    @EnvironmentObject var downloadManager: DownloadManager
    @Environment(\.dismiss) private var dismiss

    @State private var pendingURL: URL?
    @State private var finishedText: String?
    @State private var sawProgress = false
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Group {
                if let url = normalizedURL {
                    WebBrowserView(url: url, onDownload: startDownload)
                } else {
                    Text(L10n.t("链接无效", "Invalid URL"))
                        .foregroundColor(.secondary)
                }
            }
            .overlay(alignment: .bottom) { banner }
            .onReceive(downloadManager.$downloadStates) { states in
                guard let url = pendingURL else { return }
                if states[url] != nil {
                    sawProgress = true
                } else if sawProgress {
                    finishBanner(url)
                }
            }
            .navigationTitle(bookmark.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var banner: some View {
        if let url = pendingURL, case .downloading(let progress, _, _) = downloadManager.getStatus(for: url) {
            capsule(L10n.t("正在下载… \(Int(progress * 100))%", "Downloading… \(Int(progress * 100))%"), spinner: true)
        } else if let text = finishedText {
            capsule(text, spinner: false)
        }
    }

    private func capsule(_ text: String, spinner: Bool) -> some View {
        HStack(spacing: 10) {
            if spinner { ProgressView() } else { Image(systemName: "checkmark.circle.fill").foregroundColor(.green) }
            Text(text).font(.footnote).lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 24)
        .allowsHitTesting(false)
    }

    private var normalizedURL: URL? {
        let s = bookmark.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let full = s.lowercased().hasPrefix("http") ? s : "https://" + s
        return URL(string: full)
    }

    /// Downloads run in Livebox's own URLSession, so closing the browser does not cancel them.
    /// Cookies are copied from the web view first: many download endpoints require them.
    private func startDownload(_ url: URL) {
        pendingURL = url
        finishedText = nil
        sawProgress = false
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            let host = url.host ?? ""
            let matching = cookies.filter { cookie in
                let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
                return host == domain || host.hasSuffix("." + domain)
            }
            DispatchQueue.main.async {
                downloadManager.startDownload(url: url, cookies: matching, notify: false)
            }
        }
    }

    private func finishBanner(_ url: URL) {
        let failed = downloadManager.downloadHistory.first { $0.url == url.absoluteString }?.state == .failed
        finishedText = failed ? L10n.t("下载失败", "Download failed") : L10n.t("下载完成", "Download complete")
        pendingURL = nil
        sawProgress = false
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { finishedText = nil }
        }
    }
}

struct WebBrowserView: UIViewRepresentable {
    let url: URL
    let onDownload: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDownload: onDownload)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onDownload: (URL) -> Void

        init(onDownload: @escaping (URL) -> Void) {
            self.onDownload = onDownload
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            handOff(download, fallback: webView.url)
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            handOff(download, fallback: webView.url)
        }

        private func handOff(_ download: WKDownload, fallback: URL?) {
            let target = download.originalRequest?.url ?? fallback
            download.cancel()
            if let target { onDownload(target) }
        }
    }
}
