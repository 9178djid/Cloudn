// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation

/// 某个分享的下载情况
struct ShareDownloadProgress: Equatable {
    var done: Int
    var total: Int
}

/// 下载引擎的界面侧镜像。
/// 引擎每 0.5 秒推一次完整列表；只有真正需要进度的视图读 `items` / `shareFiles`，
/// 角标、解析页最近记录读的是只在数量变化时才更新的派生值，不会跟着进度一起重绘
@MainActor
@Observable
final class DownloadStore {
    private(set) var items: [DownloadItem] = []
    /// 进行中的任务数（标签角标）
    private(set) var activeCount = 0
    /// 「平台|分享 ID」→ 已完成 / 总数（解析页最近记录）
    private(set) var shareProgress: [String: ShareDownloadProgress] = [:]
    /// 分享链接 → 文件 ID → 该文件最近一次的下载任务（分享页行尾状态）
    private(set) var shareFiles: [String: [String: DownloadItem]] = [:]
    /// 按 URL 索引的任务（视频解析结果 / 网页嗅探按行 O(1) 查下载状态）
    private(set) var itemsByURL: [String: DownloadItem] = [:]
    /// 按分组 ID 索引的任务（下载页分组标题卡片 O(1) 取成员）
    private(set) var itemsByGroup: [UUID: [DownloadItem]] = [:]
    /// 分享链接 → 分享 ID 的解析缓存（链接解析是一串正则，不能每次进度刷新都跑）
    @ObservationIgnored private var shareIdCache: [String: String] = [:]
    /// 已收到过引擎的列表
    @ObservationIgnored private var received = false
    @ObservationIgnored let engine: DownloadEngine
    @ObservationIgnored private let resolvers: ShareResolvers
    @ObservationIgnored private let videoService: VideoParseService
    @ObservationIgnored private let background: BackgroundTransfers
    @ObservationIgnored private let activity = DownloadActivity()
    /// 已移到外部文件夹的文件的位置（由 AppModel 提供，依赖设置里的文件夹书签）
    @ObservationIgnored var exportedURL: ((DownloadItem) -> URL?)?
    /// 外部任务（Telegram 文件）的真取消：列表里取消/删除进行中的外部任务时
    /// 调用它停掉页面里的拉取。由持有页面的 owner（后台直下/手动页）登记，
    /// 任务结束即注销；没有登记者（进程重启后）只删记录。
    @ObservationIgnored private var externalCancellers: [UUID: () -> Void] = [:]

    init(engine: DownloadEngine, resolvers: ShareResolvers, videoService: VideoParseService, background: BackgroundTransfers) {
        self.engine = engine
        self.resolvers = resolvers
        self.videoService = videoService
        self.background = background
        Task { [weak self] in
            for await list in await engine.updates() {
                self?.apply(list)
            }
        }
    }

    /// 切到后台时更新实时活动的说明
    func enterBackground() { activity.enterBackground(items) }

    /// Telegram 后台直下进度并入同一实时活动（灵动岛/锁屏）
    func updateTelegramActivity(note: String, fraction: Double, compact: String) {
        activity.updateTelegram(note: note, fraction: fraction, compact: compact, items: items)
    }

    func endTelegramActivity(finalNote: String?, failed: Bool) {
        activity.endTelegram(finalNote: finalNote, failed: failed, items: items)
    }

    private func apply(_ list: [DownloadItem]) {
        // 引擎在排队调度、落盘时也会推送没有变化的列表：内容相同就不赋值，免得列表页白白重绘。
        // 第一次总要处理（上个进程留下的实时活动要据此结束）
        guard list != items || !received else { return }
        received = true
        items = list
        activity.update(with: list)

        let active = list.reduce(0) { $0 + ($1.status.isActive ? 1 : 0) }
        if active != activeCount { activeCount = active }

        var progress: [String: ShareDownloadProgress] = [:]
        var files: [String: [String: DownloadItem]] = [:]
        var byURL: [String: DownloadItem] = [:]
        var byGroup: [UUID: [DownloadItem]] = [:]
        byURL.reserveCapacity(list.count)
        for item in list {
            byURL[item.request.url] = item
            if let gid = item.request.group?.id { byGroup[gid, default: []].append(item) }
            guard let origin = item.request.origin else { continue }
            if let key = shareKey(platform: origin.platform, shareURL: origin.shareURL) {
                var p = progress[key] ?? ShareDownloadProgress(done: 0, total: 0)
                p.total += 1
                if item.status == .completed { p.done += 1 }
                progress[key] = p
            }
            // 同一文件下过多次时：已完成的不被之后失败的那次盖掉
            if let old = files[origin.shareURL]?[origin.fileId], old.status == .completed, item.status == .failed { continue }
            files[origin.shareURL, default: [:]][origin.fileId] = item
        }
        if byURL != itemsByURL { itemsByURL = byURL }
        if byGroup != itemsByGroup { itemsByGroup = byGroup }
        if progress != shareProgress { shareProgress = progress }
        // 每 0.5 秒刷新一次：没变化就不赋值，免得读它的分享页跟着整页重绘
        if files != shareFiles { shareFiles = files }
    }

    /// 「平台|分享 ID」：同一分享的不同写法（带不带提取码、短链参数）归到一起
    func shareKey(platform: SharePlatform, shareURL: String) -> String? {
        if let id = shareIdCache[shareURL] { return platform.rawValue + "|" + id }
        guard let id = ShareLinkParser.parse(shareURL)?.shareId else { return nil }
        shareIdCache[shareURL] = id
        return platform.rawValue + "|" + id
    }

    func enqueue(_ request: DownloadRequest) {
        // 只有打开了「下载完成通知」才申请通知权限（权限弹窗也会让应用短暂进入 inactive）
        if UserDefaults.standard.bool(forKey: "notifyOnFinish") { Notifier.requestAuthorizationIfNeeded() }
        Task { await engine.enqueue(request) }
    }

    func enqueue(link: DownloadLink, platform: SharePlatform, folder: String, origin: ShareOrigin?, group: DownloadGroup? = nil, slot: Int = 0,
                 mirrors: [DownloadLink] = [], refresh: RefreshSource? = nil) {
        let kind: DownloadKind = link.url.contains(".m3u8") ? .hls : .file
        enqueue(DownloadRequest(
            url: link.url, headers: link.headers, fileName: link.fileName, folder: folder, kind: kind,
            expectedSize: link.size, source: platform.displayName,
            cleanup: link.cleanupToken.map { CleanupToken(platform: platform.rawValue, token: $0, slot: slot == 0 ? nil : slot) },
            origin: origin, group: group,
            mirrors: mirrors.isEmpty ? nil : mirrors.map { DownloadSource(url: $0.url, headers: $0.headers) },
            refresh: refresh))
    }

    func enqueue(media: VideoMedia, result: VideoParseResult, folder: String = "", group: DownloadGroup? = nil) {
        let kind: DownloadKind = !media.audioURL.isEmpty ? .dash(audioURL: media.audioURL) : (media.isHLS ? .hls : .file)
        // 记下作品页与这是第几个媒体：直链过期后重新解析作品页换链
        let index = result.medias.firstIndex { $0.id == media.id } ?? 0
        let refresh: RefreshSource? = result.url.isEmpty ? nil : .video(pageURL: result.url, fileName: media.fileName, index: index)
        // 抖音可选按「昵称_抖音号_发布时间」命名（存进相册也带这个文件名）；换链仍按原文件名找回媒体
        let fileName = result.platform == .douyin && UserDefaults.standard.bool(forKey: AppSettings.authorStyledNamesKey) ? result.authorStyledName(media.fileName) : media.fileName
        enqueue(DownloadRequest(url: media.url, headers: media.headers, fileName: fileName, folder: folder, kind: kind,
                                expectedSize: media.size, source: result.platform.displayName, group: group, refresh: refresh))
    }

    /// 把应用里生成好的本地文件（如网页录制的视频流）作为一条已完成的下载加入列表，文件会被移入下载目录。
    /// page 记作任务的地址（列表里「复制地址」拿到的是来源网页）
    @discardableResult
    func importLocalFile(_ url: URL, name: String, source: String, page: String = "") async throws -> DownloadItem {
        let request = DownloadRequest(url: page, fileName: name, kind: .file, source: source)
        return try await engine.importFinishedFile(url, request: request)
    }

    // MARK: 外部喂入任务（Telegram 文件：页面拉取、bridge 回传）

    /// 文件下载一开始就登记进列表（进行中）：文件名/预期大小先占位，
    /// 进度随后回报，拉完合并成已完成，不另建一条
    func beginExternal(name: String, expectedSize: Int64, source: String, page: String,
                       cancel: @escaping () -> Void) async -> UUID {
        let id = await engine.beginExternal(request: DownloadRequest(
            url: page, fileName: name, kind: .external, expectedSize: expectedSize, source: source))
        externalCancellers[id] = cancel
        return id
    }

    func updateExternal(_ id: UUID, received: Int64, total: Int64) {
        Task { await engine.updateExternal(id, received: received, total: total) }
    }

    /// 保存中只由明确信号触发（气泡 downloaded / blob 回传开始），
    /// 不由进度数值推断（v1.4.23 首报满格误进保存中）
    func markExternalSaving(_ id: UUID) {
        Task { await engine.markExternalSaving(id) }
    }

    /// 拉完落盘合并进已登记的那条；成功/失败都注销取消器
    @discardableResult
    func finishExternal(_ id: UUID, file: URL, name: String) async throws -> DownloadItem {
        externalCancellers[id] = nil
        return try await engine.finishExternal(id, output: file, fileName: name)
    }

    func failExternal(_ id: UUID, message: String) {
        externalCancellers[id] = nil
        Task { await engine.failExternal(id, message: message) }
    }

    /// 只移除外部任务记录、不触发取消器（owner 自己已停页面时用，防递归）
    func removeExternalRecord(_ id: UUID) {
        externalCancellers[id] = nil
        Task { await engine.removeExternal(id) }
    }

    /// 取消外部任务：先真停页面拉取，再移除列表记录
    func cancelExternal(_ id: UUID) {
        externalCancellers.removeValue(forKey: id)?()
        Task { await engine.removeExternal(id) }
    }

    // 交给后台会话的分片要一并撤掉，否则会在任务暂停 / 删除后继续占用流量
    func pause(_ item: DownloadItem) {
        // 外部任务没有暂停（页面拉取停下就续不上）：列表里的暂停即取消，真停页面
        if item.isExternal { cancelExternal(item.id); return }
        background.cancel(itemId: item.id)
        Task { await engine.pause(item.id) }
    }
    func resume(_ item: DownloadItem) {
        // 外部任务失败/中断后引擎续不了（没有直链）：留在原地，文案已说明回页面重试
        guard !item.isExternal else { return }
        Task { await engine.resume(item.id) }
    }
    func remove(_ item: DownloadItem, deleteFile: Bool) {
        remove([item], deleteFile: deleteFile)
    }
    func pauseAll() {
        // 全部暂停不取消外部任务（那是取消不是暂停）：它继续在页面里拉，
        // 用户要停就单独取消那条
        for item in items where item.backgrounded { background.cancel(itemId: item.id) }
        Task { await engine.pauseAll() }
    }

    /// 批量操作：引擎只落盘、发布一次
    func pause(_ batch: [DownloadItem]) {
        for item in batch where item.isExternal && item.status.isActive { cancelExternal(item.id) }
        for item in batch where item.backgrounded { background.cancel(itemId: item.id) }
        let ids = batch.filter { !$0.isExternal }.map(\.id)
        Task { await engine.pause(ids) }
    }
    func resume(_ batch: [DownloadItem]) {
        let ids = batch.filter { !$0.isExternal }.map(\.id)
        Task { await engine.resume(ids) }
    }
    func remove(_ batch: [DownloadItem], deleteFile: Bool) {
        // 删除进行中的外部任务先真停页面拉取，免得删了记录还在后台拉
        for item in batch where item.isExternal && item.status.isActive {
            externalCancellers.removeValue(forKey: item.id)?()
        }
        // 用户删任务时清掉该文件的续传数据（取消不删记录、保留续传，
        // 失败保留供重试；只有明确删任务才清）
        for item in batch where item.isExternal {
            TelegramResumeStore.clear(name: item.request.fileName)
        }
        for item in batch where item.backgrounded { background.cancel(itemId: item.id) }
        // 已移到外部文件夹的文件不在下载目录里，引擎删不到，这里删
        if deleteFile {
            for item in batch where item.exportedTo != nil {
                if let url = exportedURL?(item) { try? FileManager.default.removeItem(at: url) }
            }
        }
        let ids = batch.map(\.id)
        Task { await engine.remove(ids, deleteFile: deleteFile) }
    }
    func resumeAll() { Task { await engine.resumeAll() } }
    func clearFinished() { Task { await engine.clearFinished() } }
    /// 下载完成的文件：在下载目录里，或已移到外部文件夹
    func fileURL(_ item: DownloadItem) -> URL? { engine.fileURL(for: item) ?? exportedURL?(item) }

    /// 直链过期：按来源（分享链接 / 我的网盘 / 作品页）重新取链，保留已下载部分继续
    func refreshLink(_ item: DownloadItem) async throws {
        if let origin = item.request.origin {
            guard let resolver = resolvers.resolver(for: origin.platform), let share = ShareLinkParser.parse(origin.shareURL) else {
                throw CloudnError("该任务没有可重新解析的来源，请回到解析页重新下载")
            }
            let session = try await resolver.openSession(share, pwd: origin.pwd)
            let link = try await resolver.downloadLink(session, file: origin.file)
            background.cancel(itemId: item.id)
            await engine.replaceLink(item.id, url: link.url, headers: link.headers)
            return
        }
        switch item.request.refresh {
        case .drive(let platform, let file):
            guard let manager = resolvers.manager(for: platform) else {
                throw CloudnError("\(platform.displayName)暂不支持重新取链，请到「我的网盘」重新下载")
            }
            let link = try await manager.driveDownloadLink(file.file)
            background.cancel(itemId: item.id)
            await engine.replaceLink(item.id, url: link.url, headers: link.headers)
        case .video(let pageURL, let fileName, let index):
            guard let detected = VideoLinkParser.parse(pageURL) else { throw CloudnError("作品链接无法识别，请回到解析页重新解析") }
            let result = try await videoService.parse(detected)
            // 先按文件名对上；文件名变了（标题被改）再按序号
            guard let media = result.medias.first(where: { $0.fileName == fileName })
                    ?? (index < result.medias.count ? result.medias[index] : nil) else {
                throw CloudnError("作品里已找不到这个文件，可能已被删除")
            }
            let kind: DownloadKind = !media.audioURL.isEmpty ? .dash(audioURL: media.audioURL) : (media.isHLS ? .hls : .file)
            background.cancel(itemId: item.id)
            await engine.replaceLink(item.id, url: media.url, headers: media.headers, kind: kind)
        case nil:
            throw CloudnError("该任务没有可重新解析的来源，请回到解析页重新下载")
        }
    }
}
