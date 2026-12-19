import Combine
import CryptoKit
import Foundation
import SwiftUI
import Translation

/// Cached machine translations, keyed by (target language, SHA-256 of the source text).
@MainActor
final class TranslationCache: ObservableObject {
    static let shared = TranslationCache()

    private var store: [String: String] = [:]
    private let fileURL: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        fileURL = support.appendingPathComponent("translation_cache.json")
        if let data = try? Data(contentsOf: fileURL),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            store = map
        }
    }

    func cached(for text: String, target: String) -> String? {
        store[Self.key(text, target)]
    }

    func set(_ translated: String, for text: String, target: String) {
        store[Self.key(text, target)] = translated
        save()
    }

    func removeAll() {
        store = [:]
        try? FileManager.default.removeItem(at: fileURL)
    }

    var cacheFileURL: URL { fileURL }

    private func save() {
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private static func key(_ text: String, _ target: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return target + "|" + hex
    }
}

enum TranslationTarget {
    /// Target language follows the app's language setting (or the device language on "system").
    static var identifier: String {
        switch UserDefaults.standard.string(forKey: "kAppLanguage") ?? "system" {
        case "en": return "en"
        case "zh-Hans": return "zh-Hans"
        default:
            let code = Locale.preferredLanguages.first ?? "en"
            return code.lowercased().hasPrefix("zh") ? "zh-Hans" : "en"
        }
    }

    static var language: Locale.Language { Locale.Language(identifier: identifier) }
}

/// Drop-in for a `Text` body with a 翻译 button. Apple's Translation framework needs iOS 18;
/// on older systems this falls back to the plain text.
struct TranslatableText: View {
    let original: String
    var textFont: Font = .body

    var body: some View {
        if #available(iOS 18.0, *) {
            TranslatableTextBody(original: original, textFont: textFont)
        } else {
            Text(original)
                .font(textFont)
                .foregroundColor(.primary)
        }
    }
}

@available(iOS 18.0, *)
private struct TranslatableTextBody: View {
    let original: String
    let textFont: Font

    @State private var configuration: TranslationSession.Configuration?
    @State private var translated: String?
    @State private var showOriginal = false
    @State private var errorText: String?
    @State private var isTranslating = false

    private var displayText: String {
        if let translated, !showOriginal { return translated }
        return original
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(displayText)
                .font(textFont)
                .foregroundColor(.primary)

            HStack(spacing: 8) {
                if translated != nil {
                    Button(showOriginal
                           ? L10n.t("显示译文", "Show translation")
                           : L10n.t("显示原文", "Show original")) {
                        showOriginal.toggle()
                    }
                    .font(.caption)
                } else {
                    Button(isTranslating ? L10n.t("翻译中…", "Translating…") : L10n.t("翻译", "Translate")) {
                        start()
                    }
                    .font(.caption)
                    .disabled(isTranslating)
                }
                if let errorText {
                    Text(errorText)
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }
            }
        }
        .translationTask(configuration) { session in
            let text = original
            let target = TranslationTarget.identifier
            if let cached = await MainActor.run(body: { TranslationCache.shared.cached(for: text, target: target) }) {
                await MainActor.run {
                    translated = cached
                    showOriginal = false
                    isTranslating = false
                }
                return
            }
            do {
                let response = try await session.translate(text)
                let result = response.targetText
                await MainActor.run {
                    TranslationCache.shared.set(result, for: text, target: target)
                    translated = result
                    showOriginal = false
                    isTranslating = false
                }
            } catch {
                await MainActor.run {
                    errorText = error.localizedDescription
                    isTranslating = false
                    Logger.shared.error("Translation failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func start() {
        errorText = nil
        let target = TranslationTarget.identifier
        if let cached = TranslationCache.shared.cached(for: original, target: target) {
            translated = cached
            showOriginal = false
            return
        }
        isTranslating = true
        configuration = nil
        let source: Locale.Language? = nil
        configuration = TranslationSession.Configuration(source: source, target: TranslationTarget.language)
    }
}

/// Compact 翻译/原文 toggle used by the trend card (translates only the description).
struct TranslateToggleButton: View {
    let original: String
    @Binding var translatedText: String?
    @Binding var showingTranslation: Bool

    var body: some View {
        if #available(iOS 18.0, *) {
            TranslateToggleButton18(original: original,
                                    translatedText: $translatedText,
                                    showingTranslation: $showingTranslation)
        } else {
            EmptyView()
        }
    }
}

@available(iOS 18.0, *)
private struct TranslateToggleButton18: View {
    let original: String
    @Binding var translatedText: String?
    @Binding var showingTranslation: Bool
    @State private var configuration: TranslationSession.Configuration?
    @State private var isTranslating = false

    var body: some View {
        Button {
            start()
        } label: {
            if isTranslating {
                ProgressView().controlSize(.mini)
            } else {
                Text(showingTranslation ? L10n.t("原文", "Original") : L10n.t("翻译", "Translate"))
                    .font(.caption2)
            }
        }
        .buttonStyle(.plain)
        .foregroundColor(.blue)
        .disabled(isTranslating)
        .translationTask(configuration) { session in
            let text = original
            let target = TranslationTarget.identifier
            if let cached = await MainActor.run(body: { TranslationCache.shared.cached(for: text, target: target) }) {
                await MainActor.run {
                    translatedText = cached
                    showingTranslation = true
                    isTranslating = false
                }
                return
            }
            do {
                let response = try await session.translate(text)
                let result = response.targetText
                await MainActor.run {
                    TranslationCache.shared.set(result, for: text, target: target)
                    translatedText = result
                    showingTranslation = true
                    isTranslating = false
                }
            } catch {
                await MainActor.run {
                    isTranslating = false
                    Logger.shared.error("Translation failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func start() {
        if translatedText != nil {
            showingTranslation.toggle()
            return
        }
        let target = TranslationTarget.identifier
        if let cached = TranslationCache.shared.cached(for: original, target: target) {
            translatedText = cached
            showingTranslation = true
            return
        }
        isTranslating = true
        configuration = nil
        let source: Locale.Language? = nil
        configuration = TranslationSession.Configuration(source: source, target: TranslationTarget.language)
    }
}
