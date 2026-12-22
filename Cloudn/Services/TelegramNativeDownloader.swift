// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation

/// Telegram 原生下载：t.me 链接 → getMessageLinkInfo → downloadFile，
/// 进度经现有外部任务机制（beginExternal / updateExternal / finishExternal）
/// 进下载列表，取消、Live Activity、完成通知、存相册都复用现有路径。
///
/// 前置条件（核心已注入、填了 api_id/api_hash、已登录）任一不满足时
/// `start` 返回 false，调用方回退 WebK 后台直下；已经开始原生下载后
/// 失败则在列表里标失败，不再悄悄换路线重下。
@MainActor
@Observable
final class TelegramNativeDownloader {
    let client = TDLibClient()

    private(set) var running = false

    /// 当前文件：file_id → 列表条目，updateFile 按它对号
    @ObservationIgnored private var active: [Int: ActiveDownload] = [:]
    @ObservationIgnored private var cancelledFileIds: Set<Int> = []

    private struct ActiveDownload {
        let itemId: UUID
        let fileName: String
        var continuation: CheckedContinuation<TDFile, Error>?
        /// 见过真正在下载后又停下且没下完 = 中断（初始状态的未激活不算）
        var sawActive = false
    }

    private struct MediaItem {
        let messageId: Int64
        let file: TDFile
        let fileName: String
    }

    /// 核心与凭据是否齐备（不含登录状态；登录状态在 start 里等）
    func isConfigured(settings: AppSettings) -> Bool {
        settings.telegramNativeEnabled
            && settings.hasTelegramAPICredentials
            && TGCoreLoader.probe().isUsable
    }

    /// 尝试原生下载。返回 true 表示已接手（成功或失败都在下载列表里呈现）；
    /// false 表示前置条件不满足，调用方走 WebK。
    @discardableResult
    func start(url: String, downloads: DownloadStore, settings: AppSettings,
               show: @escaping (String, Bool) -> Void) -> Bool {
        guard isConfigured(settings: settings),
              let apiID = Int(settings.telegramAPIID.trimmingCharacters(in: .whitespaces)) else {
            return false
        }
        guard !running else {
            show("Telegram 原生下载正在进行，请等当前文件下完", true)
            return true
        }
        guard client.start(apiID: apiID, apiHash: settings.telegramAPIHash) else { return false }

        running = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.running = false }
            // 已登录的会话启动后几秒内就绪；需要登录动作就回退 WebK，
            // 并提示去设置页登录（不让用户对着列表干等）
            guard await self.client.waitUntilReady() else {
                show("TG 原生核心未登录，已回退网页版下载；可在「设置 → Telegram 原生核心」登录", false)
                // 回退由调用方在 start 返回 true 后无法再做，这里直接走 WebK
                self.fallbackToWeb(url: url, downloads: downloads, show: show)
                return
            }
            do {
                let items = try await self.resolveMedia(url: url)
                guard !items.isEmpty else {
                    throw CloudnError("这条消息里没有可下载的文件（可能是纯文字或贴纸包）")
                }
                if items.count > 1 {
                    show("相册共 \(items.count) 个文件，原生下载逐个进行", false)
                }
                var succeeded = 0
                var lastFailure: String?
                for item in items {
                    do {
                        try await self.download(item, page: url, downloads: downloads)
                        succeeded += 1
                    } catch {
                        // 用户在列表里取消：整批停下，不再继续后面的
                        if self.cancelledFileIds.contains(item.file.id) {
                            self.cancelledFileIds.remove(item.file.id)
                            return
                        }
                        lastFailure = error.localizedDescription
                    }
                }
                if succeeded == 0, let lastFailure {
                    show("Telegram 原生下载失败：\(lastFailure)", true)
                } else if let lastFailure {
                    show("已下载 \(succeeded)/\(items.count) 个，失败原因：\(lastFailure)", true)
                }
            } catch {
                show("Telegram 原生下载失败：\(error.localizedDescription)", true)
            }
        }
        return true
    }

    /// 未登录时的 WebK 回退需要后台直下器，由 AppModel 注入，避免循环持有
    @ObservationIgnored var webFallback: ((String, DownloadStore, @escaping (String, Bool) -> Void) -> Void)?

    private func fallbackToWeb(url: String, downloads: DownloadStore,
                               show: @escaping (String, Bool) -> Void) {
        webFallback?(url, downloads, show)
    }

    // MARK: 链接解析

    private func resolveMedia(url: String) async throws -> [MediaItem] {
        let info = try await client.request([
            "@type": "getMessageLinkInfo",
            "url": url,
        ])
        guard let message = info["message"] as? [String: Any] else {
            // message 为空通常是私密频道未加入 / 消息已删除 / 无权限
            throw CloudnError("无法打开这条消息（未加入该频道、消息已删除或没有权限）")
        }
        let albumId = message["media_album_id"] as? String ?? "0"
        let chatId = TDJSON.int64(info["chat_id"]) ?? TDJSON.int64(message["chat_id"]) ?? 0
        let messageId = TDJSON.int64(message["id"]) ?? 0

        if albumId != "0", chatId != 0, messageId != 0,
           let album = try? await albumMedia(chatId: chatId, messageId: messageId, albumId: albumId),
           album.count > 1 {
            return album
        }
        return Self.mediaItems(from: message)
    }

    /// 相册：取目标消息前后一段历史，按 media_album_id 过滤（相册最多 10 个，
    /// offset -10 覆盖「链接指向相册第一条」时后面的 9 条）
    private func albumMedia(chatId: Int64, messageId: Int64, albumId: String) async throws -> [MediaItem] {
        let history = try await client.request([
            "@type": "getChatHistory",
            "chat_id": chatId,
            "from_message_id": messageId,
            "offset": -10,
            "limit": 30,
            "only_local": false,
        ])
        let messages = history["messages"] as? [[String: Any]] ?? []
        return messages
            .filter { ($0["media_album_id"] as? String) == albumId }
            .sorted { (TDJSON.int64($0["id"]) ?? 0) < (TDJSON.int64($1["id"]) ?? 0) }
            .flatMap { Self.mediaItems(from: $0) }
    }

    /// 从一条消息的 content 里取可下载文件（document / video / photo 等）
    private static func mediaItems(from message: [String: Any]) -> [MediaItem] {
        let messageId = TDJSON.int64(message["id"]) ?? 0
        guard let content = message["content"] as? [String: Any],
              let type = content["@type"] as? String else { return [] }

        func item(fileJSON: [String: Any]?, name: String?, fallbackExt: String) -> MediaItem? {
            guard let fileJSON, let file = TDFile(fileJSON) else { return nil }
            let trimmed = (name ?? "").trimmingCharacters(in: .whitespaces)
            let fileName = trimmed.isEmpty ? "telegram_\(messageId).\(fallbackExt)" : trimmed
            return MediaItem(messageId: messageId, file: file, fileName: fileName)
        }

        switch type {
        case "messageDocument":
            let document = content["document"] as? [String: Any]
            return [item(fileJSON: document?["document"] as? [String: Any],
                         name: document?["file_name"] as? String, fallbackExt: "bin")].compactMap { $0 }
        case "messageVideo":
            let video = content["video"] as? [String: Any]
            return [item(fileJSON: video?["video"] as? [String: Any],
                         name: video?["file_name"] as? String, fallbackExt: "mp4")].compactMap { $0 }
        case "messageAnimation":
            let animation = content["animation"] as? [String: Any]
            return [item(fileJSON: animation?["animation"] as? [String: Any],
                         name: animation?["file_name"] as? String, fallbackExt: "mp4")].compactMap { $0 }
        case "messageAudio":
            let audio = content["audio"] as? [String: Any]
            return [item(fileJSON: audio?["audio"] as? [String: Any],
                         name: audio?["file_name"] as? String, fallbackExt: "mp3")].compactMap { $0 }
        case "messageVoiceNote":
            let voice = content["voice_note"] as? [String: Any]
            return [item(fileJSON: voice?["voice"] as? [String: Any],
                         name: nil, fallbackExt: "ogg")].compactMap { $0 }
        case "messageVideoNote":
            let note = content["video_note"] as? [String: Any]
            return [item(fileJSON: note?["video"] as? [String: Any],
                         name: nil, fallbackExt: "mp4")].compactMap { $0 }
        case "messagePhoto":
            // sizes 从小到大，取最大的一张（原图）
            let sizes = (content["photo"] as? [String: Any])?["sizes"] as? [[String: Any]] ?? []
            let largest = sizes.max {
                (TDJSON.int64(($0["photo"] as? [String: Any])?["size"]) ?? 0)
                    < (TDJSON.int64(($1["photo"] as? [String: Any])?["size"]) ?? 0)
            }
            return [item(fileJSON: largest?["photo"] as? [String: Any],
                         name: nil, fallbackExt: "jpg")].compactMap { $0 }
        case "messageSticker":
            let sticker = content["sticker"] as? [String: Any]
            return [item(fileJSON: sticker?["sticker"] as? [String: Any],
                         name: nil, fallbackExt: "webp")].compactMap { $0 }
        default:
            return []
        }
    }

    // MARK: 单文件下载

    private func download(_ item: MediaItem, page: String, downloads: DownloadStore) async throws {
        let fileId = item.file.id
        // 列表里取消 = 真停 TDLib 下载；记录的移除由 DownloadStore 负责
        let itemId = await downloads.beginExternal(
            name: item.fileName, expectedSize: item.file.totalSize,
            source: "Telegram", page: page
        ) { [weak self] in
            Task { @MainActor [weak self] in self?.cancel(fileId: fileId) }
        }
        active[fileId] = ActiveDownload(itemId: itemId, fileName: item.fileName, continuation: nil)
        client.onFileUpdate = { [weak self] file in
            self?.handleFileUpdate(file, downloads: downloads)
        }
        defer {
            active[fileId] = nil
            if active.isEmpty { client.onFileUpdate = nil }
        }

        do {
            let finished = try await withCheckedThrowingContinuation { continuation in
                active[fileId]?.continuation = continuation
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        let initial = try await self.client.request([
                            "@type": "downloadFile",
                            "file_id": fileId,
                            "priority": 32,
                            "offset": 0,
                            "limit": 0,
                            "synchronous": false,
                        ])
                        if let file = TDFile(initial) {
                            self.handleFileUpdate(file, downloads: downloads)
                        }
                    } catch {
                        self.finish(fileId: fileId, result: .failure(error))
                    }
                }
            }
            guard !finished.localPath.isEmpty else {
                throw CloudnError("下载完成但没有拿到本地文件路径")
            }
            // TDLib 的缓存文件不能直接移走（数据库还记着它），复制一份交列表落盘；
            // 同卷复制走 APFS 克隆，大文件也不占双倍空间
            downloads.markExternalSaving(itemId)
            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("cloudn-tg-\(UUID().uuidString)-\(item.fileName)")
            try FileManager.default.copyItem(atPath: finished.localPath, toPath: staging.path)
            _ = try await downloads.finishExternal(itemId, file: staging, name: item.fileName)
        } catch {
            if cancelledFileIds.contains(fileId) { throw error }
            downloads.failExternal(itemId, message: error.localizedDescription)
            throw error
        }
    }

    private func handleFileUpdate(_ file: TDFile, downloads: DownloadStore) {
        guard var activeDownload = active[file.id] else { return }
        if file.isDownloadingCompleted {
            finish(fileId: file.id, result: .success(file))
            return
        }
        if file.isDownloadingActive {
            activeDownload.sawActive = true
            active[file.id] = activeDownload
        } else if activeDownload.sawActive, !cancelledFileIds.contains(file.id) {
            finish(fileId: file.id,
                   result: .failure(CloudnError("下载中断（连接断开或被服务端暂停），请重试")))
            return
        }
        downloads.updateExternal(activeDownload.itemId,
                                 received: file.downloadedSize, total: file.totalSize)
    }

    private func finish(fileId: Int, result: Result<TDFile, Error>) {
        guard var activeDownload = active[fileId], let continuation = activeDownload.continuation else { return }
        activeDownload.continuation = nil
        active[fileId] = activeDownload
        continuation.resume(with: result)
    }

    private func cancel(fileId: Int) {
        cancelledFileIds.insert(fileId)
        client.send([
            "@type": "cancelDownloadFile",
            "file_id": fileId,
            "only_if_pending": false,
        ])
        finish(fileId: fileId, result: .failure(CloudnError("下载已取消")))
    }
}
