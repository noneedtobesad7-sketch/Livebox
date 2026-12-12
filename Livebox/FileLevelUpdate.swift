import Foundation
import ZIPFoundation

enum FileLevelUpdateError: LocalizedError {
    case noAppInPayload
    case oldAppMissing
    case containerMigrationFailed

    var errorDescription: String? {
        switch self {
        case .noAppInPayload:
            return L10n.t("这个 ipa 里没有找到 .app。", "No .app found inside this ipa.")
        case .oldAppMissing:
            return L10n.t("找不到已安装的 .app，可能已被删除。", "The installed .app could not be found.")
        case .containerMigrationFailed:
            return L10n.t("无法写入新 .app 的容器信息。", "Could not write the container info into the new .app.")
        }
    }
}

/// 实验性：不经过 LiveContainer 的安装器，直接把新 ipa 里的 .app 换进 Applications。
///
/// 关键点是 `LCAppInfo.plist`：LiveContainer 用它找到旧的数据容器。新 ipa 里没有这份
/// plist，如果直接替换，LC 会当成新 App、建一个空容器（实测就是这样）。所以替换前
/// 把旧 .app 的 `LCContainers` / `LCDataUUID` 两个键写进新 .app——只写这两个，
/// `LCPatchRevision` 之类的键必须丢掉，否则 LC 会以为新二进制已经 patch 过而跳过 patch。
@MainActor
final class FileLevelUpdater {
    static let shared = FileLevelUpdater()
    private let fm = FileManager.default

    func update(app: LocalApp, ipaURL: URL) throws {
        let scoped = ipaURL.startAccessingSecurityScopedResource()
        defer { if scoped { ipaURL.stopAccessingSecurityScopedResource() } }

        let work = fm.temporaryDirectory.appendingPathComponent("FileUpdate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        try fm.unzipItem(at: ipaURL, to: work)
        let payload = work.appendingPathComponent("Payload")
        guard let extracted = (try? fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil))?
            .first(where: { $0.pathExtension.lowercased() == "app" }) else {
            throw FileLevelUpdateError.noAppInPayload
        }

        let oldApp = app.url
        guard fm.fileExists(atPath: oldApp.path) else { throw FileLevelUpdateError.oldAppMissing }
        let folderName = oldApp.lastPathComponent

        // Keep the old folder name: LiveContainer treats a differently named folder as a new app.
        let staged = work.appendingPathComponent(folderName, isDirectory: true)
        try fm.moveItem(at: extracted, to: staged)

        let oldInfo = oldApp.appendingPathComponent("LCAppInfo.plist")
        var migratedContainer = "-"
        if let data = try? Data(contentsOf: oldInfo),
           let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
           let containers = plist["LCContainers"],
           let uuid = plist["LCDataUUID"] as? String {
            let minimal: [String: Any] = ["LCContainers": containers, "LCDataUUID": uuid]
            guard let out = try? PropertyListSerialization.data(fromPropertyList: minimal, format: .xml, options: 0) else {
                throw FileLevelUpdateError.containerMigrationFailed
            }
            try out.write(to: staged.appendingPathComponent("LCAppInfo.plist"), options: .atomic)
            migratedContainer = uuid
        } else {
            Logger.shared.warn("FileUpdate: \(folderName) has no LCAppInfo.plist; LiveContainer will create a new container")
        }

        let backup = work.appendingPathComponent("old-\(folderName)", isDirectory: true)
        try fm.moveItem(at: oldApp, to: backup)
        do {
            try fm.moveItem(at: staged, to: oldApp)
        } catch {
            try? fm.moveItem(at: backup, to: oldApp)
            throw error
        }

        Logger.shared.log("FileUpdate: \(folderName) replaced, container \(migratedContainer)")
    }
}
