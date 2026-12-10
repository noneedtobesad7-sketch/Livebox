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
    @State private var downloadingName: String?

    init(bookmark: URLBookmark) {
        self.bookmark = bookmark
    }

    var body: some View {
        NavigationStack {
            Group {
                if let url = normalizedURL {
                    WebBrowserView(url: url,
                                   downloadsFolder: downloadManager.currentDownloadFolder,
                                   onDownloadStarted: { name in
                                       downloadingName = name
                                   }) { file in
                        downloadingName = nil
                        downloadManager.refreshFileList()
                        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
                        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                        downloadManager.recordDownload(url: file, fileName: file.lastPathComponent, state: .finished, bytes: size)
                        NotificationManager.shared.show(
                            title: L10n.t("已下载", "Downloaded"),
                            message: L10n.t("\(file.lastPathComponent) 已保存到下载目录。", "\(file.lastPathComponent) saved to the downloads folder."),
                            type: .success)
                    }
                } else {
                    Text(L10n.t("链接无效", "Invalid URL"))
                        .foregroundColor(.secondary)
                }
            }
            .overlay(alignment: .bottom) {
                if let name = downloadingName {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(L10n.t("正在下载 \(name)…", "Downloading \(name)…"))
                            .font(.footnote)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .allowsHitTesting(false)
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

    private var normalizedURL: URL? {
        let s = bookmark.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let full = s.lowercased().hasPrefix("http") ? s : "https://" + s
        return URL(string: full)
    }
}

struct WebBrowserView: UIViewRepresentable {
    let url: URL
    let downloadsFolder: URL
    let onDownloadStarted: (String) -> Void
    let onDownloadFinished: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(downloadsFolder: downloadsFolder,
                    onDownloadStarted: onDownloadStarted,
                    onDownloadFinished: onDownloadFinished)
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

    final class Coordinator: NSObject, WKNavigationDelegate, WKDownloadDelegate {
        let downloadsFolder: URL
        let onDownloadStarted: (String) -> Void
        let onDownloadFinished: (URL) -> Void
        private var destination: URL?

        init(downloadsFolder: URL,
             onDownloadStarted: @escaping (String) -> Void,
             onDownloadFinished: @escaping (URL) -> Void) {
            self.downloadsFolder = downloadsFolder
            self.onDownloadStarted = onDownloadStarted
            self.onDownloadFinished = onDownloadFinished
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
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func download(_ download: WKDownload,
                      decideDestinationUsing response: URLResponse,
                      suggestedFilename: String,
                      completionHandler: @escaping (URL?) -> Void) {
            let fm = FileManager.default
            try? fm.createDirectory(at: downloadsFolder, withIntermediateDirectories: true)
            var name = suggestedFilename.isEmpty ? "download.ipa" : suggestedFilename
            name = name.replacingOccurrences(of: "/", with: "_")
            var dest = downloadsFolder.appendingPathComponent(name)
            if fm.fileExists(atPath: dest.path) {
                let base = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension
                let suffix = ext.isEmpty ? "" : ".\(ext)"
                dest = downloadsFolder.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970))\(suffix)")
            }
            destination = dest
            onDownloadStarted(name)
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let dest = destination else { return }
            Logger.shared.log("Browser: saved \(dest.lastPathComponent)")
            onDownloadFinished(dest)
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            Logger.shared.error("Browser download failed: \(error.localizedDescription)")
        }
    }
}
