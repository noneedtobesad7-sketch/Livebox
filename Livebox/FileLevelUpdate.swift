import Foundation
import ZIPFoundation

enum FileLevelUpdateError: LocalizedError {
    case noAppInPayload
    case oldAppMissing
    case containerMissing
    case containerMigrationFailed
    case appAlreadyInstalled

    var errorDescription: String? {
        switch self {
        case .noAppInPayload:
            return L10n.t("这个 ipa 里没有找到 .app。", "No .app found inside this ipa.")
        case .oldAppMissing:
            return L10n.t("找不到已安装的 .app，可能已被删除。", "The installed .app could not be found.")
        case .containerMissing:
            return L10n.t("旧 .app 里没有 LCAppInfo.plist，无法保留数据容器。已取消，避免数据丢失。",
                          "The old .app has no LCAppInfo.plist, so its data container cannot be kept. Cancelled to avoid losing data.")
        case .containerMigrationFailed:
            return L10n.t("无法写入新 .app 的容器信息。", "Could not write the container info into the new .app.")
        case .appAlreadyInstalled:
            return L10n.t("Applications 里已经有同名 .app。", "An .app with the same name already exists in Applications.")
        }
    }
}

/// 文件级安装/更新：不经过 LiveContainer 的安装器，直接把 ipa 里的 .app 放进 Applications。
///
/// 更新时必须把旧 `.app` 的 `LCContainers` / `LCDataUUID` 写进新 `.app`，否则 LC 会当成新
/// App、建一个空容器（实测如此）。只写这两个键：`LCPatchRevision` 之类的键会让 LC 以为
/// 新二进制已经 patch 过而跳过 patch。新安装没有旧容器，直接放进去，LC 首次启动时创建。
@MainActor
final class FileLevelUpdater {
    static let shared = FileLevelUpdater()
    private let fm = FileManager.default

    /// 已安装 App 的更新：保留旧容器。
    func update(app: LocalApp, ipaURL: URL) throws {
        let work = try unzip(ipaURL: ipaURL)
        defer { try? fm.removeItem(at: work) }

        let oldApp = app.url
        guard fm.fileExists(atPath: oldApp.path) else { throw FileLevelUpdateError.oldAppMissing }
        let folderName = oldApp.lastPathComponent

        let extracted = try appBundle(in: work)
        let newApp = work.appendingPathComponent(folderName, isDirectory: true)
        try fm.moveItem(at: extracted, to: newApp)

        let oldInfo = oldApp.appendingPathComponent("LCAppInfo.plist")
        guard let data = try? Data(contentsOf: oldInfo),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let containers = plist["LCContainers"],
              let uuid = plist["LCDataUUID"] as? String else {
            throw FileLevelUpdateError.containerMissing
        }
        let minimal: [String: Any] = ["LCContainers": containers, "LCDataUUID": uuid]
        guard let out = try? PropertyListSerialization.data(fromPropertyList: minimal, format: .xml, options: 0) else {
            throw FileLevelUpdateError.containerMigrationFailed
        }
        try out.write(to: newApp.appendingPathComponent("LCAppInfo.plist"), options: .atomic)

        // Swap: keep the old bundle in the temp folder so a failed move can be undone.
        let backup = work.appendingPathComponent("old-\(folderName)", isDirectory: true)
        try fm.moveItem(at: oldApp, to: backup)
        do {
            try fm.moveItem(at: newApp, to: oldApp)
        } catch {
            try? fm.moveItem(at: backup, to: oldApp)
            throw error
        }
        Logger.shared.log("FileUpdate: \(folderName) replaced, container \(uuid)")
    }

    /// 新安装：Applications 里没有旧 .app，直接放进去；LC 首次启动时创建容器。
    func install(ipaURL: URL, bundleID: String, appsFolder: URL) throws {
        let work = try unzip(ipaURL: ipaURL)
        defer { try? fm.removeItem(at: work) }

        let extracted = try appBundle(in: work)
        try? fm.createDirectory(at: appsFolder, withIntermediateDirectories: true)
        let dest = appsFolder.appendingPathComponent("\(bundleID).app", isDirectory: true)
        guard !fm.fileExists(atPath: dest.path) else { throw FileLevelUpdateError.appAlreadyInstalled }
        try fm.moveItem(at: extracted, to: dest)
        Logger.shared.log("FileInstall: \(bundleID) placed at \(dest.lastPathComponent)")
    }

    private func unzip(ipaURL: URL) throws -> URL {
        let scoped = ipaURL.startAccessingSecurityScopedResource()
        defer { if scoped { ipaURL.stopAccessingSecurityScopedResource() } }
        let work = fm.temporaryDirectory.appendingPathComponent("FileUpdate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.unzipItem(at: ipaURL, to: work)
        return work
    }

    private func appBundle(in work: URL) throws -> URL {
        let payload = work.appendingPathComponent("Payload")
        guard let app = (try? fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil))?
            .first(where: { $0.pathExtension.lowercased() == "app" }) else {
            throw FileLevelUpdateError.noAppInPayload
        }
        return app
    }
}
