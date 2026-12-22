// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import AVFoundation
import Foundation
import Observation
import UIKit

/// Telegram 消息链接后台直下：粘贴 t.me/<频道>/<消息编号> 后不打开 Telegram 页面，
/// 用隐藏的 WKWebView（复用 SnifferBrowser 的网页版会话、脚本注入与定位逻辑）
/// 在应用内自动完成「定位消息 → 点开媒体 → 触发脚本下载 → 分片回传进下载列表」。
/// 链接指向相册组时先枚举组内全部媒体让用户勾选（默认全选），确认后只把
/// 勾选的按顺序逐个下载，前一个进列表再下一个；单个媒体不弹选择、直接下载；
/// 文件消息（IPA 等 document）点击后不进查看器，走官方下载拦截进列表。
/// 用户只在下载列表看到进度卡片，可取消；失败给出「打开页面手动下」兜底。
/// 同一时间只跑一个，重复粘贴直接提示拒绝，不排队、不留后台常驻，结束即销毁。
@MainActor
@Observable
final class TelegramBackgroundDownloader {
    struct Failure: Equatable {
        let message: String
        /// 原 t.me 链接：兜底打开页面手动下时用
        let url: String
    }

    /// 枚举到的一个媒体，供选择界面勾选
    struct MediaChoice: Identifiable, Equatable {
        let mid: String
        /// image / video / file / audio
        let kind: String
        /// 气泡缩略图（页面内转的小尺寸 JPEG）；拿不到时为 nil，界面用类型占位
        var thumbnail: Data?
        var thumbnailSharp = false
        /// 缩略图是否清晰版（真封面）；false 表示只是 canvas 模糊占位，
        /// 等待勾选期间继续补抓真图替换（v1.4.17 实测模糊图认不出视频）
        /// 文件消息的文件名（有则显示）
        let name: String
        var id: String { mid }
        var kindLabel: String {
            switch kind {
            case "video": return "视频"
            case "file": return "文件"
            case "audio": return "音频"
            default: return "图片"
            }
        }
    }

    private(set) var running = false
    private(set) var status: String? {
        didSet { syncActivity() }
    }
    private(set) var failure: Failure?
    /// 非空表示已枚举到多个媒体、正等用户勾选（下载列表据此弹选择界面）
    private(set) var pendingChoices: [MediaChoice]?
    /// 相册超过上限被截断时选择界面要说明
    private(set) var choicesTruncated = false

    @ObservationIgnored private var browser: SnifferBrowser?
    @ObservationIgnored private var holder: UIView?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var finished = true
    @ObservationIgnored private var show: ((String, Bool) -> Void)?

    // 相册队列：定位到目标后由页面回报组内全部条目编号（单条时只有一个）
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var index = 0
    @ObservationIgnored private var succeeded = 0
    @ObservationIgnored private var failed = 0
    @ObservationIgnored private var groupKnown = false
    @ObservationIgnored private var truncated = false
    /// 换条目时递增，页面内自动流程按它重置点击/触发状态
    @ObservationIgnored private var generation = 0
    /// 当前条目已触发下载、正等文件回传：错误事件只在这时算当前条目失败，
    /// 防上一条的迟到事件误杀下一条
    @ObservationIgnored private var awaitingFile = false
    @ObservationIgnored private var lastName = ""
    @ObservationIgnored private var lastFailureReason = ""
    @ObservationIgnored private var originalMid = ""
    @ObservationIgnored private var currentURL = ""
    /// 等待勾选期间后台 webview 保持存活的截止时间，超时自动取消清理
    @ObservationIgnored private var selectionDeadline: Date?
    @ObservationIgnored private var fromGroup = false
    /// 枚举时每条的预期类型（mid → image/video/file/audio）：驱动查看器
    /// 就绪判定（视频等视频源、别拿封面图触发）和落盘前校验
    @ObservationIgnored private var kindByMid: [String: String] = [:]
    /// 枚举时每条的文件名（文件消息登记进下载列表时用）
    @ObservationIgnored private var nameByMid: [String: String] = [:]
    /// 已登记进列表的文件条目（每条只登记一次，防落盘合并后轮询又登记一条僵尸）
    @ObservationIgnored private var docBegunMids: Set<String> = []
    /// 本轮见过真实进度（0<已下<总量）：首报满格是缓存旧状态，
    /// 没见过真实进度前不许说「已拉取完成，正在保存」
    @ObservationIgnored private var docSawRealProgress = false
    /// 页面回报的最后诊断（阶段/气泡类名/菜单项）：失败文案带上，
    /// 真机一次说清卡在哪，不再只有「没有开始」猜（v1.4.26 实测）
    @ObservationIgnored private var lastDocDiag = ""
    /// 文件失败回调处理中（防 itemFailed→failTelegramDocument→回调递归）
    @ObservationIgnored private var docFailureHandling = false
    /// 下到封面图已重试过的条目：只重试一次，第二次仍错就明确失败
    @ObservationIgnored private var coverRetried: Set<String> = []
    /// 等待勾选期间补抓缩略图的轮次（有界，抓满或超轮次即停）
    @ObservationIgnored private var thumbPolls = 0
    /// 灵动岛同步用（DownloadStore 持有实时活动）；结束即清
    @ObservationIgnored private weak var downloads: DownloadStore?
    /// 后台保活：无声音频循环 + 后台任务（只在直下进行期间，结束即释放）。
    /// App 切后台后进程会被系统挂起，隐藏 webview 的定位/下载全停、
    /// 灵动岛停在「定位中」（v1.4.17 实测）。beginBackgroundTask 只给
    /// 几十秒到几分钟，不够定位+逐条下载；无声音频（Info.plist 已声明
    /// audio 后台模式）是侧载应用保活的常见做法。mixWithOthers 不抢
    /// 用户正在听的音频，文件本身是静音采样听不到声音。
    @ObservationIgnored private var keepAlivePlayer: AVAudioPlayer?
    @ObservationIgnored private var keepAliveTask: UIBackgroundTaskIdentifier = .invalid

    // 每条媒体单独计的阶段计时，换条目时重置
    @ObservationIgnored private var chatReadyAt: Date?
    @ObservationIgnored private var openingSince: Date?
    @ObservationIgnored private var loginSince: Date?
    @ObservationIgnored private var documentSince: Date?
    @ObservationIgnored private var nomediaPolls = 0
    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var lastProgress = ""

    /// 相册正常最多 10 个；异常多时只下前 20 个并在汇总里说明
    private static let maxGroupItems = 20

    private var currentMid: String {
        queue.indices.contains(index) ? queue[index] : originalMid
    }

    private var prefix: String {
        if fromGroup, !queue.isEmpty {
            return "已选 \(queue.count) 个 · 第 \(index + 1)/\(queue.count) 个 · "
        }
        return queue.count > 1 ? "相册第 \(index + 1)/\(queue.count) 个 · " : ""
    }

    private var docDiagSuffix: String {
        lastDocDiag.isEmpty ? "" : "（诊断：\(lastDocDiag.prefix(220))）"
    }

    func start(url: String, downloads: DownloadStore, show: @escaping (String, Bool) -> Void) {
        guard !running else {
            show("已有 Telegram 下载进行中，等它完成或先取消", true)
            return
        }
        self.downloads = downloads
        failure = nil
        pendingChoices = nil
        choicesTruncated = false
        selectionDeadline = nil
        fromGroup = false
        self.show = show
        finished = false
        running = true
        startKeepAlive()
        status = "正在打开 Telegram 网页版（后台）…"
        queue = []
        index = 0
        succeeded = 0
        failed = 0
        groupKnown = false
        truncated = false
        generation = 0
        awaitingFile = false
        kindByMid = [:]
        nameByMid = [:]
        docBegunMids = []
        docSawRealProgress = false
        lastDocDiag = ""
        coverRetried = []
        thumbPolls = 0
        lastName = ""
        lastFailureReason = ""
        currentURL = url
        resetItemTimers()

        let browser = SnifferBrowser(url: url)
        self.browser = browser
        originalMid = browser.telegramMessageID ?? ""
        // 隐藏挂载（同 HeadlessSession 的做法）：必须挂到窗口上 requestAnimationFrame
        // 才触发、WebK 才能正常渲染与虚拟列表定位；尺寸给真实窗口大小（0 尺寸会让
        // 布局/虚拟列表不工作），近乎透明 + 禁交互，用户看不见也点不到。
        // 外层不能再 1×1 裁剪：IntersectionObserver 会把裁剪外的相册条目
        // 判为不可见，封面懒加载永远不挂真 img，只剩 canvas 模糊图
        // （v1.4.17 实测封面糊得认不出）。全屏挂载后滚到气泡处，
        // 条目进入视口，WebK 才会把清晰封面加载出来。
        if let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) {
            browser.webView.frame = window.bounds
            browser.webView.alpha = 0.01
            browser.webView.isUserInteractionEnabled = false
            let holder = UIView(frame: window.bounds)
            holder.isUserInteractionEnabled = false
            holder.addSubview(browser.webView)
            window.addSubview(holder)
            self.holder = holder
        }

        browser.onTelegramFile = { [weak self] file, name, externalID in
            // 导入期间先摘掉 awaitingFile：迟到的错误事件不能把正在导入的
            // 这一条算失败、更不能误杀下一条；导入本身失败在这里计数
            self?.awaitingFile = false
            self?.lastActivity = Date()
            // 落盘前校验：预期是视频却收到图片文件（扩展名是图片），说明
            // 抓到的是封面图不是视频本体（v1.4.14 实测下到 13.8 KB 的
            // jpg）。不登记进列表、不算成功：删掉临时文件，整条重试一次
            // （generation 递增会先关查看器再重新点开）；第二次仍错就
            // 明确失败，不静默存错文件。这里不 throw：throw 会经 bridge
            // 变成错误事件，单条时会被误判整单失败。
            if let self, self.kindByMid[self.currentMid] == "video",
               ["jpg", "jpeg", "png", "webp", "avif", "heic", "bmp"]
                   .contains((name as NSString).pathExtension.lowercased()) {
                try? FileManager.default.removeItem(at: file)
                if !self.coverRetried.contains(self.currentMid) {
                    self.coverRetried.insert(self.currentMid)
                    self.generation += 1
                    self.resetItemTimers()
                    self.status = self.prefix + "下到的是封面图，正在重试下载视频…"
                } else {
                    self.itemFailed("下载到的是封面图片，不是视频本体（请打开页面手动试）")
                }
                return
            }
            do {
                // 文件消息已先登记进行中任务：合并进那条；媒体照旧落盘登记
                if let externalID {
                    _ = try await downloads.finishExternal(externalID, file: file, name: name)
                } else {
                    _ = try await downloads.importLocalFile(file, name: name, source: "Telegram", page: url)
                }
            } catch {
                self?.itemFailed("保存失败：\(error.localizedDescription)")
                throw error
            }
            self?.itemSucceeded(name: name)
        }
        browser.onTelegramEvent = { [weak self] message, isError in
            guard let self, !self.finished else { return }
            if isError {
                if self.queue.count > 1 {
                    // 只认当前条目下载期间的错误；其余（迟到事件）不误杀下一条
                    if self.awaitingFile { self.itemFailed(message) }
                } else {
                    self.finish(failure: message, url: url)
                }
            } else if self.running, !message.hasSuffix("已存到下载") {
                self.status = self.prefix + message
            }
        }
        // 文件消息登记/进度/失败进下载列表；列表里取消那条 = 取消整单直下
        browser.onTelegramDocumentBegin = { [weak self] name, size in
            guard let self, !self.finished else { return nil }
            return await downloads.beginExternal(name: name, expectedSize: size, source: "Telegram", page: url) { [weak self] in
                self?.cancel()
            }
        }
        browser.onTelegramDocumentProgress = { id, received, total in
            downloads.updateExternal(id, received: received, total: total)
        }
        browser.onTelegramDocumentSaving = { id in
            downloads.markExternalSaving(id)
        }
        browser.onTelegramDocumentFail = { [weak self] id, message in
            downloads.failExternal(id, message: message)
            // 列表已标失败，顶部卡片/灵动岛同步收尾，不再假装还在下载
            // （v1.4.22 列表失败、卡片仍显示正在下载）。itemFailed 会
            // 回头调 failTelegramDocument，用标记防递归。
            guard let self, !self.finished, self.awaitingFile, !self.docFailureHandling
            else { return }
            self.docFailureHandling = true
            self.awaitingFile = false
            self.itemFailed(message)
            self.docFailureHandling = false
        }
        browser.onTelegramDocumentDiscard = { id in
            downloads.removeExternalRecord(id)
        }
        pollTask = Task { [weak self] in await self?.poll(url: url) }
    }

    /// 状态文案同步灵动岛/锁屏（尊重设置「锁屏与灵动岛显示进度」开关，
    /// 关了 DownloadActivity 内部直接不显示）。相册按已完成条数算进度，
    /// 单条未知大小用不确定进度；等待选择时提示回应用勾选。
    private func syncActivity() {
        guard running, let status, let downloads else { return }
        var note = status
        if pendingChoices != nil { note += "，回应用勾选要下载的" }
        let fraction: Double = queue.count > 1
            ? Double(succeeded + failed) / Double(queue.count) : -1
        downloads.updateTelegramActivity(note: note, fraction: fraction, compact: compactStatus)
    }

    /// 灵动岛紧凑态短文案：岛上宽度只够几个字，显示当前阶段而不是任务数
    /// （v1.4.16 实测只显示「1 个」，看不出在定位还是下载）。相册下载中
    /// 优先显示第 X/N 个；完整文案在展开态/锁屏的 note 里。
    private var compactStatus: String {
        if pendingChoices != nil { return "待勾选" }
        let text = status ?? ""
        if queue.count > 1, text.contains("下载") || text.contains("打开媒体") || text.contains("保存") {
            return "\(index + 1)/\(queue.count)"
        }
        if text.contains("定位") { return "定位中" }
        if text.contains("确认登录") { return "登录中" }
        if text.contains("打开 Telegram") { return "打开中" }
        if text.contains("打开媒体") { return "打开中" }
        if text.contains("重试") { return "重试中" }
        if text.contains("保存") { return "保存中" }
        if text.contains("下载") { return "下载中" }
        if text.contains("确认消息") { return "确认中" }
        return "TG 下载"
    }

    // MARK: 后台保活

    private func startKeepAlive() {
        beginKeepAliveTask()
        guard keepAlivePlayer == nil else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            // mixWithOthers：不打断用户正在听的音乐/播客；静音文件本身无声
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.silentWAV)
            player.numberOfLoops = -1
            player.prepareToPlay()
            player.play()
            keepAlivePlayer = player
        } catch {
            // 音频保活起不来时退回只有 beginBackgroundTask 的有限后台时间，
            // 不因此让整个下载失败；切后台可能中途停住，切回来会继续
        }
    }

    private func beginKeepAliveTask() {
        guard keepAliveTask == .invalid else { return }
        keepAliveTask = UIApplication.shared.beginBackgroundTask(withName: "telegram-download") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.keepAliveTask != .invalid else { return }
                UIApplication.shared.endBackgroundTask(self.keepAliveTask)
                self.keepAliveTask = .invalid
            }
        }
    }

    private func stopKeepAlive() {
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
        if keepAliveTask != .invalid {
            UIApplication.shared.endBackgroundTask(keepAliveTask)
            keepAliveTask = .invalid
        }
        // 不 setActive(false)：用户可能正在应用内预览视频/音频，
        // 停掉无声循环后进程已可被挂起，不必再动共享音频会话
    }

    /// 1 秒近静音 WAV（8kHz 单声道 16bit），代码生成不带资源文件
    private static let silentWAV: Data = {
        let sampleRate = 8000
        let samples = sampleRate
        var data = Data()
        func append(_ string: String) { data.append(Data(string.utf8)) }
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append("RIFF"); append32(UInt32(36 + samples * 2)); append("WAVE")
        append("fmt "); append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2)); append16(2); append16(16)
        append("data"); append32(UInt32(samples * 2))
        // 极低幅值 20Hz 正弦（约 -80dB，人耳听不到）：纯零采样可能被
        // 系统判为无实际音频输出而收回后台音频权限，留一点真实信号
        for i in 0..<samples {
            let value = Int16(3.0 * sin(2.0 * Double.pi * 20.0 * Double(i) / Double(sampleRate)))
            append16(UInt16(bitPattern: value))
        }
        return data
    }()

    func cancel() {
        guard running else { return }
        // 文件任务已登记进列表：移除记录并真停页面拉取（先 discard 免得
        // store 取消器回调 cancel() 递归；列表里取消走的也是这里）
        if let browser {
            if let id = browser.discardTelegramDocumentID() {
                downloads?.removeExternalRecord(id)
            }
            browser.cancelTelegramPageDownload()
        }
        let selecting = pendingChoices != nil
        let remaining = queue.count > 1 && index + 1 < queue.count
        finish(success: nil)
        show?(selecting ? "已取消，未下载任何媒体"
              : remaining ? "已取消 Telegram 下载，剩余媒体未下载" : "已取消 Telegram 下载", false)
        show = nil
    }

    /// 用户勾选确认：只下载选中的（保持相册顺序），其余不下
    func confirmSelection(_ mids: Set<String>) {
        guard running, let choices = pendingChoices else { return }
        let selected = choices.map(\.mid).filter { mids.contains($0) }
        guard !selected.isEmpty else { return }
        pendingChoices = nil
        selectionDeadline = nil
        queue = selected
        index = 0
        generation += 1
        resetItemTimers()
        lastActivity = Date()
        status = prefix + "正在打开媒体…"
    }

    func dismissFailure() { failure = nil }

    // MARK: 条目推进

    private func resetItemTimers() {
        chatReadyAt = nil
        openingSince = nil
        loginSince = nil
        documentSince = nil
        nomediaPolls = 0
        lastActivity = Date()
        lastProgress = ""
        awaitingFile = false
    }

    private func itemSucceeded(name: String) {
        guard !finished else { return }
        succeeded += 1
        lastName = name
        advance()
    }

    private func itemFailed(_ reason: String) {
        guard !finished else { return }
        // 文件任务已登记进列表：标失败留记录，不静默消失（媒体无登记、空操作）
        browser?.failTelegramDocument(reason)
        // 单条（非相册勾选）保持旧行为：直接失败卡片，文案原样
        if queue.count <= 1, !fromGroup {
            finish(failure: reason, url: currentURL)
            return
        }
        failed += 1
        lastFailureReason = reason
        advance()
    }

    private func advance() {
        awaitingFile = false
        if index + 1 < queue.count {
            index += 1
            generation += 1
            resetItemTimers()
            status = prefix + "正在打开媒体…"
        } else {
            finishSummary()
        }
    }

    private func finishSummary() {
        let note = truncated ? "（相册超过 \(Self.maxGroupItems) 个，只列出前 \(Self.maxGroupItems) 个）" : ""
        if failed == 0 {
            let message = fromGroup
                ? "已选 \(succeeded) 个媒体已存到下载\(note)"
                : "\(lastName) 已存到下载"
            finish(success: message)
        } else {
            // 部分成功也给失败卡片：可打开页面手动补下没下的
            let message = "下载完成：成功 \(succeeded) 个，失败 \(failed) 个\(note)"
            finish(failure: message, url: currentURL)
        }
    }

    /// 登录失效/加载超时这类整组都下不了的情况：已成功的如实汇总
    private func finishWholeFailure(_ reason: String) {
        guard !finished else { return }
        if succeeded > 0 || failed > 0 {
            failed += max(0, queue.count - succeeded - failed)
            lastFailureReason = reason
            finishSummary()
        } else {
            finish(failure: reason, url: currentURL)
        }
    }

    // MARK: 轮询驱动页面内自动流程

    private func poll(url: String) async {
        guard browser != nil, !originalMid.isEmpty else {
            finish(failure: "链接里没有消息编号", url: url)
            return
        }
        let started = Date()
        while !finished, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !finished, let browser = self.browser else { return }
            // 保活看门狗：音频被来电/其他应用打断后恢复播放，后台任务
            // 过期被系统收回后重新申请。等待勾选期间也保活（到 5 分钟
            // 超时取消为止），免得用户切出去灵动岛停在「待勾选」、
            // 超时清理也跑不了
            if let player = keepAlivePlayer, !player.isPlaying { player.play() }
            beginKeepAliveTask()
            // 绝对上限按条目数放宽（每条 20 分钟、最多 2 小时）：大文件/多媒体
            // 分段下载也够了，超时明确失败不无限等
            let limit = min(Double(max(queue.count, 1)) * 20 * 60, 120 * 60)
            if Date().timeIntervalSince(started) > limit {
                finishWholeFailure("下载超时（长时间未完成）")
                return
            }
            if pendingChoices != nil {
                // 勾选 sheet 弹出后把 holder 压到 sheet 下面，确保全屏
                // webview 不盖住封面和勾选标记；定位/下载阶段照旧挂在
                // 窗口上层（挂根视图下可能被 WebKit 判不可见停渲染）
                if let holder, let window = holder.superview as? UIWindow,
                   let presented = window.rootViewController?.presentedViewController?.view,
                   presented.superview === window {
                    window.insertSubview(holder, belowSubview: presented)
                }
                // 等用户勾选：不驱动页面自动流程（免得点开媒体），webview
                // 保持挂载存活；5 分钟无操作自动取消清理，不常驻耗电
                if let deadline = selectionDeadline, Date() > deadline {
                    finish(success: nil)
                    show?("长时间未选择，已取消 Telegram 下载", false)
                    show = nil
                    return
                }
                // 缩略图后补：枚举那一刻气泡封面多半还没加载完（图片自动
                // 下载又被我们关着，封面靠懒加载慢慢挂），一次性提取全空
                // 就是 v1.4.15 勾选界面只有占位图标的原因。界面先弹，
                // 这里每秒补抓缺图的条目、抓到就刷新 pendingChoices，
                // 最多补 90 轮，抓满即停，不阻塞勾选。
                if var choices = pendingChoices,
                   choices.contains(where: { !$0.thumbnailSharp }), thumbPolls < 90 {
                    thumbPolls += 1
                    let missing = choices.filter { !$0.thumbnailSharp }
                        .map { (mid: $0.mid, kind: $0.kind) }
                    if let raw = try? await browser.webView.evaluateJavaScript(
                        Self.thumbScript(mids: missing)) as? String,
                       let data = raw.data(using: .utf8),
                       let found = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
                        var changed = false
                        for i in choices.indices where !choices[i].thumbnailSharp {
                            guard let entry = found[choices[i].mid],
                                  let encoded = entry["d"] as? String,
                                  encoded.hasPrefix("data:image/"),
                                  let comma = encoded.firstIndex(of: ",") else { continue }
                            let sharp = (entry["s"] as? NSNumber)?.boolValue ?? false
                            // 模糊占位已有时只接受清晰版替换，不反复刷同一张糊图
                            guard sharp || choices[i].thumbnail == nil else { continue }
                            let base64 = String(encoded[encoded.index(after: comma)...])
                            // 黑图绝不进界面、也不标清晰：标了清晰补抓就停，
                            // 黑封面永远换不掉（v1.4.18 实测全黑）
                            if base64.count <= 90_000, let thumb = Data(base64Encoded: base64),
                               !Self.isNearBlackThumbnail(thumb) {
                                choices[i].thumbnail = thumb
                                choices[i].thumbnailSharp = sharp
                                changed = true
                            }
                        }
                        if changed, pendingChoices != nil { pendingChoices = choices }
                    }
                }
                continue
            }
            let mid = currentMid
            let raw = try? await browser.webView.evaluateJavaScript(
                Self.autoStepScript(mid: mid, generation: generation, groupKnown: groupKnown,
                                    kind: kindByMid[mid] ?? "")) as? String
            guard !finished,
                  let raw, let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let state = obj["state"] as? String else { continue }
            let detail = obj["detail"] as? String ?? ""
            // 保存分片进度在 browser.telegramStatus，脚本下载面板进度在 detail：
            // 任一变化都算有活动，下载阶段只按无活动超时，不按总时长误杀大文件
            let progress = (browser.telegramStatus ?? "") + "|" + detail
            if progress != lastProgress {
                lastProgress = progress
                lastActivity = Date()
            }
            if state != "nomedia" { nomediaPolls = 0 }
            switch state {
            case "group":
                // 页面定位到目标并回报媒体清单（单条只有一个）：多个先让用户
                // 勾选再下，单个不打扰、直接下载
                guard !groupKnown else { break }
                var choices: [MediaChoice] = []
                if let list = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [[String: Any]] {
                    for entry in list {
                        guard let midValue = entry["mid"] as? String,
                              !midValue.isEmpty, midValue.allSatisfy(\.isNumber),
                              !choices.contains(where: { $0.mid == midValue }) else { continue }
                        var thumb: Data?
                        if let encoded = entry["thumb"] as? String, encoded.hasPrefix("data:image/"),
                           let comma = encoded.firstIndex(of: ",") {
                            // 页面内已限尺寸；这里再卡一道，异常大的一律丢弃用占位
                            let base64 = String(encoded[encoded.index(after: comma)...])
                            if base64.count <= 90_000, let decoded = Data(base64Encoded: base64),
                               !Self.isNearBlackThumbnail(decoded) { thumb = decoded }
                        }
                        choices.append(MediaChoice(
                            mid: midValue,
                            kind: entry["kind"] as? String ?? "image",
                            thumbnail: thumb,
                            thumbnailSharp: thumb != nil && ((entry["thumbSharp"] as? NSNumber)?.boolValue ?? false),
                            name: String((entry["name"] as? String ?? "").prefix(80))))
                    }
                }
                if choices.isEmpty {
                    choices = [MediaChoice(mid: originalMid, kind: "image", thumbnail: nil, name: "")]
                }
                truncated = choices.count > Self.maxGroupItems
                choices = Array(choices.prefix(Self.maxGroupItems))
                kindByMid = Dictionary(uniqueKeysWithValues: choices.map { ($0.mid, $0.kind) })
                nameByMid = Dictionary(uniqueKeysWithValues: choices.map { ($0.mid, $0.name) })
                groupKnown = true
                if choices.count > 1 {
                    fromGroup = true
                    choicesTruncated = truncated
                    pendingChoices = choices
                    selectionDeadline = Date().addingTimeInterval(5 * 60)
                    status = "这个链接有 \(choices.count) 个媒体，等待选择要下载的…"
                } else {
                    queue = choices.map(\.mid)
                    index = 0
                    generation += 1
                    resetItemTimers()
                    status = "正在打开媒体…"
                }
            case "login":
                // 会话恢复前登录表单可能一闪而过：连续 15 秒仍是登录页才判定未登录
                if loginSince == nil { loginSince = Date() }
                status = prefix + "正在确认登录状态…"
                if let since = loginSince, Date().timeIntervalSince(since) > 15 {
                    finishWholeFailure("Telegram 网页版未登录，请先打开页面登录一次")
                    return
                }
            case "loading":
                loginSince = nil
                status = prefix + "正在打开 Telegram 网页版（后台）…"
                if Date().timeIntervalSince(started) > 90, succeeded == 0, failed == 0 {
                    finishWholeFailure("Telegram 网页版加载超时，请确认代理已开")
                    return
                }
            case "locating":
                loginSince = nil
                if chatReadyAt == nil { chatReadyAt = Date() }
                status = prefix + "正在定位消息 #\(mid)…"
                // 首条 120 秒：bridge 定位重试到约 45 秒，之后 autoStep 还会补触发
                // 两轮内部链接导航。组内后续条目气泡已加载，60 秒够了。
                // 文案不武断判「已被删除」：定位不到多半是页面没加载到那条
                let limit: TimeInterval = groupKnown ? 60 : 120
                if let ready = chatReadyAt, Date().timeIntervalSince(ready) > limit {
                    let reason = "定位超时，没找到消息 #\(mid)（页面可能没加载到这条，不一定是被删除）"
                    if groupKnown { itemFailed(reason) } else { finish(failure: reason, url: url) }
                }
            case "opening":
                loginSince = nil
                // 打开阶段单独计时：旧版从定位开始算 120 秒，定位耗时久时
                // 打开媒体只剩零头就被误杀
                if openingSince == nil { openingSince = Date() }
                status = prefix + "正在打开媒体…"
                if let since = openingSince, Date().timeIntervalSince(since) > 120 {
                    itemFailed("媒体打开超时")
                }
            case "nomedia":
                nomediaPolls += 1
                status = prefix + "正在确认消息内容…"
                if nomediaPolls >= 10 {
                    itemFailed("这条消息里没有可下载的图片/视频/文件")
                }
            case "downloading":
                loginSince = nil
                awaitingFile = true
                let pageStatus = browser.telegramStatus ?? ""
                status = prefix + (pageStatus.hasPrefix("正在") ? pageStatus : "正在下载…")
                if detail.hasPrefix("document") {
                    // detail 尾部 | 后是页面诊断（阶段/类名/菜单项），
                    // 存下来给失败文案；进度文本只取 | 前部分
                    if let bar = detail.firstIndex(of: "|") {
                        let diag = String(detail[detail.index(after: bar)...])
                        if !diag.isEmpty { lastDocDiag = diag }
                    }
                    let detail = String(detail.split(separator: "|", maxSplits: 1).first ?? "")
                    // 文件下载一开始就登记进下载列表（进行中），进度跟气泡
                    // 字节文本回报；拉完合并进这一条。名字来自枚举，大小
                    // 从进度文本解析（"12.3 MB / 287.8 MB"）。
                    let docName = nameByMid[mid] ?? ""
                    let sizeText = detail.hasPrefix("document-progress:")
                        ? String(detail.dropFirst("document-progress:".count))
                        : detail.hasPrefix("document-cached:")
                            ? String(detail.dropFirst("document-cached:".count)) : ""
                    if !docName.isEmpty, !docBegunMids.contains(mid) {
                        docBegunMids.insert(mid)
                        browser.beginTelegramDocument(
                            name: docName, size: SnifferBrowser.parseByteText(sizeText).total)
                    }
                    if !docName.isEmpty {
                        let parsed = SnifferBrowser.parseByteText(sizeText)
                        if parsed.received > 0 || parsed.total > 0 {
                            browser.updateTelegramDocument(received: parsed.received, total: parsed.total)
                        }
                    }
                    // 文件下载先在页面内整包拉取（大 IPA 要拉几分钟），拉完
                    // 才生成 blob 被 bridge 接住，期间 bridge 无状态。旧版
                    // 45 秒没等到「正在下载」就误判未开始（无限制频道
                    // 287MB 文件实测被误杀）。现在 autoStep 回报气泡字节
                    // 进度（document-progress:<进度文本>），有进度就显示并
                    // 续命（进度文本变化已更新 lastActivity）；只有一直
                    // document-waiting 且页面也无下载状态满 90 秒，才判
                    // 没触发——文案分清没触发与限制保存，不再误报。
                    if documentSince == nil { documentSince = Date() }
                    if detail.hasPrefix("document-cached:") {
                        // 已缓存文件菜单保存已触发：气泡从不进 downloading、
                        // 进度文本恒为总大小。进保存中宽限等 blob 回传
                        // （回传字节会更新状态续命），不判没触发/中断
                        browser.noteTelegramDocumentSaving()
                        status = prefix + (pageStatus.contains("正在保存")
                            ? pageStatus : "文件已缓存，正在保存…")
                        documentSince = Date()
                        lastActivity = Date()
                    } else if detail.hasPrefix("document-progress:") {
                        let progress = String(detail.dropFirst("document-progress:".count))
                        let parsed = SnifferBrowser.parseByteText(progress)
                        if parsed.received > 0, parsed.total > 0,
                           parsed.received < parsed.total {
                            docSawRealProgress = true
                        }
                        // 首报满格是缓存旧状态（v1.4.23 刚开始就保存中）：
                        // 见过真实进度后拉满、或页面已报正在保存，才说保存中
                        if docSawRealProgress, parsed.total > 0,
                           parsed.received >= parsed.total {
                            status = prefix + "已拉取完成，正在保存文件…"
                        } else if pageStatus.contains("正在保存") {
                            status = prefix + pageStatus
                        } else {
                            status = prefix + "正在下载文件" + (progress.isEmpty ? "…" : " · \(progress)")
                        }
                        documentSince = Date()
                    } else if detail.hasPrefix("document-trying") {
                        // 页面内换触发路径（内部管理器/子元素点击，有界）：
                        // 不按没开始误杀
                        status = prefix + "正在触发文件下载…"
                        documentSince = Date()
                    } else if detail.hasPrefix("document-menu-retry")
                                || detail.hasPrefix("document-menu-nosave") {
                        // 菜单没开/无保存项、页面内正在换路径重试（有界）：
                        // 不按没开始误杀，状态说清在打开菜单
                        status = prefix + "正在打开文件菜单…"
                        documentSince = Date()
                    } else if detail.hasPrefix("document-save-waiting") {
                        // 已触发保存但 blob 回传一直没来：与菜单没触发分清
                        if let since = documentSince, Date().timeIntervalSince(since) > 90,
                           !pageStatus.contains("正在保存") {
                            itemFailed("文件已触发保存但没有回传到下载列表，请打开页面手动点文件" + docDiagSuffix)
                            break
                        }
                        status = prefix + "文件已缓存，正在保存…"
                    } else if let since = documentSince, Date().timeIntervalSince(since) > 90,
                              !pageStatus.contains("正在下载"), !pageStatus.contains("正在保存") {
                        itemFailed("文件下载没有开始（页面里没触发到下载，请打开页面手动点文件）" + docDiagSuffix)
                        break
                    }
                } else {
                    documentSince = nil
                }
                if Date().timeIntervalSince(lastActivity) > 180 {
                    itemFailed("下载长时间无进度，已停止" + docDiagSuffix)
                }
            case "error":
                if let bar = detail.firstIndex(of: "|") {
                    let diag = String(detail[detail.index(after: bar)...])
                    if !diag.isEmpty { lastDocDiag = diag }
                }
                let detail = String(detail.split(separator: "|", maxSplits: 1).first ?? "")
                if detail.hasPrefix("document-stuck") {
                    itemFailed("文件下载没有开始（页面里没触发到下载，请打开页面手动点文件）" + docDiagSuffix)
                } else if detail.hasPrefix("document-menu-missing") {
                    let labels = String(detail.dropFirst("document-menu-missing:".count))
                    itemFailed(labels.isEmpty
                        ? "文件菜单里没有下载/保存项，请打开页面手动点文件"
                        : "文件菜单里没有下载/保存项（菜单：\(labels)），请打开页面手动点文件" + docDiagSuffix)
                } else {
                    itemFailed("自动下载失败（\(detail.isEmpty ? "页面无可用下载路径" : detail)）")
                }
            default:
                break
            }
        }
    }

    private func finish(success message: String?) {
        guard !finished else { return }
        finished = true
        // 取消/超时选择等无成功文案的结束：文件任务记录一并移除，不留进行中
        if message == nil, let browser, let id = browser.discardTelegramDocumentID() {
            downloads?.removeExternalRecord(id)
            browser.cancelTelegramPageDownload()
        }
        downloads?.endTelegramActivity(finalNote: message, failed: false)
        downloads = nil
        teardown()
        if let message { show?(message, false) }
        show = nil
    }

    private func finish(failure message: String, url: String) {
        guard !finished else { return }
        finished = true
        browser?.failTelegramDocument(message)
        downloads?.endTelegramActivity(finalNote: message, failed: true)
        downloads = nil
        teardown()
        failure = Failure(message: message, url: url)
        show?(message, true)
        show = nil
    }

    private func teardown() {
        stopKeepAlive()
        pollTask?.cancel()
        pollTask = nil
        // 后台任务收尾时文件会话已由 finish/itemFailed 处理，shutdown
        // 再 force 标「页面已关闭」会覆盖真实失败原因（v1.4.25 截图）
        browser?.shutdown(failDocument: false)
        browser = nil
        holder?.removeFromSuperview()
        holder = nil
        running = false
        status = nil
        pendingChoices = nil
        selectionDeadline = nil
    }

    /// 缩略图是否近乎纯黑（未解码 img / 未播放 video 黑帧画出的图）。
    /// JS 侧已有像素采样，这里再兜一道：黑图不进勾选界面、更不能标
    /// 清晰版，否则补抓停止、黑封面永远换不掉。阈值留足余量：黑底
    /// 红心这类真封面近黑像素约八成，不会被误杀；纯黑矩形是 100%。
    private static func isNearBlackThumbnail(_ data: Data) -> Bool {
        guard let image = UIImage(data: data), let cg = image.cgImage else { return true }
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &pixels, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        var nearBlack = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if pixels[i] < 24, pixels[i + 1] < 24, pixels[i + 2] < 24 { nearBlack += 1 }
        }
        return nearBlack * 100 >= side * side * 92
    }

    /// 补抓缩略图（等待勾选期间每秒调用，幂等）。v1.4.16 实测 8 个视频
    /// 只抓到第 1 个封面：WebK 相册气泡里未加载的条目封面是
    /// canvas.canvas-thumbnail（stripped thumbnail 画在画布上、没有 img），
    /// 真 img 要懒加载队列轮到才挂——隐藏 webview 被 1×1 外层裁剪，
    /// IntersectionObserver 多半只认左上角第一个条目可见，其余永远不挂
    /// img，旧补抓只查 img/video 就全空。所以抓取顺序改为：
    /// canvas 封面 → 已加载 img → video 帧 → 背景图/img 地址 fetch；
    /// 还抓不到的图片/视频条目，逐个短暂点开查看器取封面再关
    /// （不点下载、暂停视频防流媒体），每条只试一次、整体有界。
    /// 结果缓存在页面里以 {mid: dataURL} 回报，抓不到留占位不阻塞勾选。
    private static func thumbScript(mids: [(mid: String, kind: String)]) -> String {
        let list = mids.compactMap { entry -> String? in
            let mid = entry.mid.filter(\.isNumber)
            guard !mid.isEmpty else { return nil }
            let kind = ["image", "video", "file", "audio"].contains(entry.kind) ? entry.kind : "image"
            return "['\(mid)','\(kind)']"
        }.joined(separator: ",")
        return #"""
        (function(){
          var entries = [\#(list)];
          var C = window.__cloudnThumbs || (window.__cloudnThumbs = {done: {}, busy: {}, scrolled: {}, rounds: 0, viewerTried: {}, viewer: null});
          C.rounds++;
          function draw(drawable, w, h) {
            try {
              if (!w || !h) return '';
              var sizes = [240, 192, 160, 120];
              for (var s = 0; s < sizes.length; s++) {
                var scale = Math.min(1, sizes[s] / Math.max(w, h));
                var canvas = document.createElement('canvas');
                canvas.width = Math.max(1, Math.round(w * scale));
                canvas.height = Math.max(1, Math.round(h * scale));
                var ctx = canvas.getContext('2d');
                ctx.drawImage(drawable, 0, 0, canvas.width, canvas.height);
                // 空白/纯色画布（占位或进度环）不是封面：采样像素，
                // 全透明或全同一颜色就放弃，交给 fetch/查看器兜底
                var px = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
                var seen = {}, distinct = 0, opaque = 0, nearBlack = 0;
                for (var pi = 0; pi < px.length; pi += 64) {
                  if (px[pi + 3] < 10) continue;
                  opaque++;
                  if (px[pi] < 24 && px[pi + 1] < 24 && px[pi + 2] < 24) nearBlack++;
                  var key = (px[pi] >> 4) + ',' + (px[pi + 1] >> 4) + ',' + (px[pi + 2] >> 4);
                  if (!seen[key]) { seen[key] = true; distinct++; }
                }
                // 未解码 img / 未播放 video 黑帧画出来是纯黑（带压缩噪声
                // 时 distinct 也能过关）：近黑占比过高一律放弃，保留模糊
                // 占位等下一轮/查看器兜底，绝不拿黑图顶替（v1.4.18 全黑）
                if (!opaque || distinct < 2 || nearBlack * 100 >= opaque * 92) return '';
                var data = canvas.toDataURL('image/jpeg', 0.75);
                if (data.length <= 60000) return data;
              }
              return '';
            } catch (e) { return ''; }
          }
          function itemOf(mid) {
            var localMid = String(4294967296 + Number(mid));
            return document.querySelector(
              '.grouped-item[data-mid="' + localMid + '"], .album-item[data-mid="' + localMid + '"], ' +
              '.grouped-item[data-message-id="' + mid + '"], .album-item[data-message-id="' + mid + '"], ' +
              '[data-mid="' + mid + '"], [data-mid="' + localMid + '"], [data-message-id="' + mid + '"]');
          }
          function fetchThumb(mid, src) {
            if (!src || src.indexOf('data:') === 0 || C.busy[mid]) return;
            var busyCount = 0;
            for (var bk in C.busy) if (C.busy[bk]) busyCount++;
            if (busyCount >= 2) return;
            C.busy[mid] = true;
            fetch(src).then(function(r){ return r.blob(); }).then(function(blob){
              if (!blob || blob.size > 4000000 || (blob.type && blob.type.indexOf('image') !== 0)) return null;
              if (typeof createImageBitmap === 'function') return createImageBitmap(blob);
              return new Promise(function(resolve){
                var url = URL.createObjectURL(blob);
                var im = new Image();
                im.onload = function(){ resolve(im); setTimeout(function(){ URL.revokeObjectURL(url); }, 0); };
                im.onerror = function(){ URL.revokeObjectURL(url); resolve(null); };
                im.src = url;
              });
            }).then(function(bmp){
              if (!bmp) return;
              var bw = bmp.width || bmp.naturalWidth || 0;
              var data = draw(bmp, bw, bmp.height || bmp.naturalHeight);
              if (data) C.done[mid] = {d: data, s: bw >= 120};
              if (bmp.close) bmp.close();
            }).catch(function(){}).then(function(){ C.busy[mid] = false; });
          }
          // 从一个容器里取封面，返回 {d, s}：s=true 是清晰真封面
          // （已加载 img / video 帧 / 大 canvas），s=false 只是 canvas
          // stripped 模糊占位。v1.4.17 先抓 canvas 糊图就收工，勾选时
          // 认不出哪个视频；现在清晰源优先，糊图只作临时占位，
          // Swift 侧会继续补抓直到清晰版替换。都没有时把 img/背景图
          // 地址交给 fetch 异步补（fetch 回来按源宽判清晰）。
          function capture(mid, root) {
            if (!root) return null;
            var img = null;
            var imgs = root.querySelectorAll('img');
            for (var i = 0; i < imgs.length; i++) {
              try { imgs[i].loading = 'eager'; } catch (e) {}
              var lazy = imgs[i].getAttribute && imgs[i].getAttribute('data-src');
              if (lazy && !imgs[i].src) imgs[i].src = lazy;
              if (!img || (imgs[i].naturalWidth || 0) > (img.naturalWidth || 0)) img = imgs[i];
            }
            if (img && img.complete && img.naturalWidth >= 80) {
              var idata = draw(img, img.naturalWidth, img.naturalHeight);
              if (idata) return {d: idata, s: img.naturalWidth >= 120};
            }
            var vid = root.querySelector('video');
            if (vid && vid.videoWidth > 0 && vid.readyState >= 2) {
              var vdata = draw(vid, vid.videoWidth, vid.videoHeight);
              if (vdata) return {d: vdata, s: vid.videoWidth >= 120};
            }
            var src = (img && (img.currentSrc || img.src)) || (vid && vid.poster) || '';
            if (!src && root.querySelectorAll) {
              var styled = root.querySelectorAll('[style*="background"]');
              for (var si = 0; si < styled.length && !src; si++) {
                var bg = '';
                try { bg = getComputedStyle(styled[si]).backgroundImage || ''; } catch (e) {}
                var m = /url\(["']?([^"')]+)["']?\)/.exec(bg);
                if (m && m[1].indexOf('data:') !== 0) src = m[1];
              }
            }
            if (src) fetchThumb(mid, src);
            // 清晰源还没挂上：canvas 糊图先占位（不标记完成，继续补抓）
            var canvases = root.querySelectorAll('canvas.canvas-thumbnail, canvas');
            var bestCanvas = null;
            for (var ci = 0; ci < canvases.length; ci++) {
              var c = canvases[ci];
              if (c.width < 10 || c.height < 10) continue;
              if (!bestCanvas || c.width * c.height > bestCanvas.width * bestCanvas.height) bestCanvas = c;
            }
            if (bestCanvas) {
              var cdata = draw(bestCanvas, bestCanvas.width, bestCanvas.height);
              if (cdata) return {d: cdata, s: bestCanvas.width >= 120};
            }
            if (img && img.complete && img.naturalWidth > 0) {
              var sdata = draw(img, img.naturalWidth, img.naturalHeight);
              if (sdata) return {d: sdata, s: false};
            }
            return null;
          }
          function closeViewer(viewer) {
            var btn = viewer.querySelector('.media-viewer-close, .btn-icon-close, [class*="media-viewer-close"]');
            if (btn) btn.click();
            else {
              try {
                document.dispatchEvent(new KeyboardEvent('keydown',
                  {key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true}));
              } catch (e) {}
            }
          }
          var out = {};
          var stillMissing = [];
          entries.forEach(function(entry){
            var mid = entry[0];
            if (C.done[mid] && C.done[mid].s) { out[mid] = C.done[mid]; return; }
            var item = itemOf(mid);
            if (item) {
              // 每轮都滚到条目处：全屏挂载后条目进视口，IntersectionObserver
              // 才会触发 WebK 把清晰封面 img 懒加载挂上（1x1 裁剪时永远不挂）
              try { item.scrollIntoView({block: 'center'}); } catch (e) {}
              var got = capture(mid, item);
              if (got) {
                if (got.s || !C.done[mid]) C.done[mid] = got;
                out[mid] = C.done[mid];
                if (got.s) return;
              } else if (C.done[mid]) {
                out[mid] = C.done[mid];
              }
            }
            stillMissing.push(entry);
          });
          // 查看器兜底：气泡里实在没有封面（canvas 也没有、fetch 也失败）
          // 的图片/视频，逐个点开查看器取当前封面再关。等几轮让 canvas/
          // fetch 先试，免得无谓点开；每条只试一次、单条最多等约 6 秒，
          // 一次只开一个。只取封面不点下载，视频立刻暂停防流媒体拉流。
          // 用户确认勾选后 Swift 不再调用本脚本，查看器由下载流程关掉。
          var viewer = document.querySelector('.media-viewer-whole, #MediaViewer');
          if (C.viewer) {
            var vmid = C.viewer.mid;
            if (viewer) {
              var vids = viewer.querySelectorAll('video');
              for (var vi = 0; vi < vids.length; vi++) { try { vids[vi].pause(); } catch (e) {} }
              if (!C.done[vmid] || !C.done[vmid].s) {
                var aspecters = viewer.querySelectorAll('.media-viewer-movers .media-viewer-aspecter');
                var scope = viewer;
                if (aspecters.length === 1) scope = aspecters[0];
                else if (aspecters.length > 1) {
                  var vr = viewer.getBoundingClientRect();
                  var bestDist = Infinity;
                  for (var ai = 0; ai < aspecters.length; ai++) {
                    var ar = aspecters[ai].getBoundingClientRect();
                    if (!ar.width || !ar.height) continue;
                    var dx = ar.left + ar.width / 2 - (vr.left + vr.width / 2);
                    var dy = ar.top + ar.height / 2 - (vr.top + vr.height / 2);
                    var dist = dx * dx + dy * dy;
                    if (dist < bestDist) { bestDist = dist; scope = aspecters[ai]; }
                  }
                }
                var vdata2 = capture(vmid, scope);
                if (vdata2 && (vdata2.s || !C.done[vmid])) { C.done[vmid] = vdata2; out[vmid] = vdata2; }
              }
              if ((C.done[vmid] && C.done[vmid].s) || Date.now() - C.viewer.since > 6000) {
                closeViewer(viewer);
                C.viewer = null;
              }
            } else if (Date.now() - C.viewer.since > 6000) {
              C.viewer = null;
            }
          } else if (!viewer && C.rounds >= 2) {
            for (var mi = 0; mi < stillMissing.length; mi++) {
              var ment = stillMissing[mi];
              if (ment[1] !== 'image' && ment[1] !== 'video') continue;
              if (C.viewerTried[ment[0]] || C.busy[ment[0]]) continue;
              var mitem = itemOf(ment[0]);
              if (!mitem) continue;
              var target = null;
              var selectors = ['.media-photo', '.media-video', 'video', 'img.thumbnail', 'canvas.canvas-thumbnail', '.MessageMedia'];
              for (var ti = 0; ti < selectors.length; ti++) {
                if (mitem.matches && mitem.matches(selectors[ti])) { target = mitem; break; }
                target = mitem.querySelector(selectors[ti]);
                if (target) break;
              }
              if (!target) target = mitem;
              C.viewerTried[ment[0]] = true;
              C.viewer = {mid: ment[0], since: Date.now()};
              try { target.scrollIntoView({block: 'center'}); } catch (e) {}
              ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'].forEach(function(type){
                try {
                  target.dispatchEvent(new MouseEvent(type, {bubbles: true, cancelable: true, view: window}));
                } catch (e) {}
              });
              break;
            }
          }
          return JSON.stringify(out);
        })()
        """#
    }

    /// 页面内自动流程（每秒调用一次，幂等）：定位气泡 → 回报相册组 →
    /// 逐条点开媒体 → 查看器就绪后直接调脚本的 downloadCurrentWebKMedia
    /// （不依赖下载按钮是否可见/可点，这正是 v1.4.11 顶栏按钮没出现时
    /// 手动路径走不通的原因）。文件消息不进查看器：点一次文件行触发官方
    /// 下载，由 bridge 拦截落盘，不重复点、不等查看器。
    private static func autoStepScript(mid: String, generation: Int, groupKnown: Bool, kind: String) -> String {
        // mid 只来自链接路径且已校验为纯数字，仍按不可信输入只拼数字部分
        let safeMid = mid.filter(\.isNumber)
        // kind 只取枚举白名单，不把任意字符串拼进脚本
        let safeKind = ["image", "video", "file", "audio"].contains(kind) ? kind : ""
        return #"""
        (function(){
          var mid = '\#(safeMid)';
          var gen = \#(generation);
          var groupKnown = \#(groupKnown ? "true" : "false");
          var expectedKind = '\#(safeKind)';
          var S = window.__cloudnAuto;
          if (!S || S.gen !== gen) {
            S = window.__cloudnAuto = {gen: gen, clicks: 0, lastClick: 0, triggered: false,
              viewerTriggered: false, docClicked: false, downloadState: '',
              locatingSince: 0, lastIm: 0, docStage: 0, docPolls: 0,
              docMenuTries: 0, docIconTried: false, docStage2Polls: 0,
              docTrail: [], docInternal: '', docClickIdx: 0, docClickPolls: 0, docClicksDone: false};
          }
          function out(state, detail){ return JSON.stringify({state: state, detail: detail || ''}); }
          // iPhone 上消息菜单靠长按打开（touchstart 后保持约 400ms），
          // 合成 contextmenu 事件在 Apple 触摸设备上被忽略。模拟长按：
          // 只发 touchstart 不发 touchend（提前 touchend 会取消计时），
          // 菜单打开后再补 touchend。
          function longPress(el){
            try {
              var r = el.getBoundingClientRect();
              var x = r.left + r.width / 2, y = r.top + r.height / 2;
              var touch = {identifier: 1, target: el, clientX: x, clientY: y, pageX: x, pageY: y};
              var ev;
              try {
                ev = new TouchEvent('touchstart', {bubbles: true, cancelable: true,
                  touches: [new Touch(touch)], targetTouches: [new Touch(touch)], changedTouches: [new Touch(touch)]});
              } catch (e) {
                ev = new Event('touchstart', {bubbles: true, cancelable: true});
                ev.touches = [touch];
              }
              try {
                el.dispatchEvent(new PointerEvent('pointerdown',
                  {bubbles: true, cancelable: true, pointerType: 'touch', clientX: x, clientY: y}));
              } catch (e) {}
              el.dispatchEvent(ev);
              // touchend 不能太早补：菜单约长按 400ms 打开，900ms 就
              // touchend 会被当成松手点在菜单外关掉它，1 秒一轮的轮询
              // 永远看不到菜单（v1.4.27 诊断菜单[未开]）。按住 6 秒，
              // 菜单项点中或阶段推进后松手也不影响已触发的保存
              setTimeout(function(){
                try {
                  var end;
                  try {
                    end = new TouchEvent('touchend', {bubbles: true, cancelable: true,
                      touches: [], targetTouches: [], changedTouches: [new Touch(touch)]});
                  } catch (e) {
                    end = new Event('touchend', {bubbles: true, cancelable: true});
                    end.touches = [];
                  }
                  el.dispatchEvent(end);
                } catch (e) {}
              }, 6000);
            } catch (e) {}
          }
          var text = (document.body && document.body.innerText) || '';
          var chatUI = !!document.querySelector('#chatlist-container, .chatlist, #MiddleColumn, .ChatList');
          var loginForm = /Sign in to Telegram|登录 Telegram|Log in by QR|扫描二维码登录/.test(text);
          if (loginForm && !chatUI) return out('login');
          if (!chatUI) return out('loading');
          var panel = document.getElementById('tel-downloader-progress-bar-container');
          var panelText = panel && !panel.hidden ? (panel.innerText || '').slice(0, 200) : '';
          var viewer = document.querySelector('.media-viewer-whole, #MediaViewer');
          if (viewer) {
            if (S.viewerTriggered) {
              if (S.downloadState === 'failed') return out('error', 'script-download-failed');
              return out('downloading', panelText);
            }
            if (S.clicks === 0 && !S.docClicked) {
              // 上一条媒体的查看器还开着（或页面初始残留）：先关掉，
              // 下一轮再点当前条目，避免把上一条重复下载
              var closeBtn = viewer.querySelector('.media-viewer-close, .btn-icon-close, [class*="media-viewer-close"]');
              if (closeBtn) closeBtn.click();
              else {
                try {
                  document.dispatchEvent(new KeyboardEvent('keydown',
                    {key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true}));
                } catch (e) {}
              }
              return out('opening', 'closing-viewer');
            }
            // 当前媒体容器：相册查看器的 movers 里可能同时有多个 aspecter，
            // 第一个不一定是正在看的那个，取中心离查看器中心最近的
            var aspecters = viewer.querySelectorAll('.media-viewer-movers .media-viewer-aspecter');
            var scope = viewer;
            if (aspecters.length === 1) scope = aspecters[0];
            else if (aspecters.length > 1) {
              var vr = viewer.getBoundingClientRect();
              var bestDist = Infinity;
              for (var ai = 0; ai < aspecters.length; ai++) {
                var ar = aspecters[ai].getBoundingClientRect();
                if (!ar.width || !ar.height) continue;
                var dx = ar.left + ar.width / 2 - (vr.left + vr.width / 2);
                var dy = ar.top + ar.height / 2 - (vr.top + vr.height / 2);
                var dist = dx * dx + dy * dy;
                if (dist < bestDist) { bestDist = dist; scope = aspecters[ai]; }
              }
            }
            var videoEl = scope.querySelector('video');
            var videoSrc = videoEl && (videoEl.currentSrc || videoEl.src ||
              (videoEl.querySelector('source') && videoEl.querySelector('source').src));
            var playerChrome = scope.querySelector('.ckin__player, .default__controls, .VideoPlayer, .video-play');
            var imgEl = scope.querySelector('img.thumbnail, .MediaViewerContent img');
            var imgSrc = imgEl && (imgEl.currentSrc || imgEl.src);
            // 视频条目在视频源挂上之前查看器里只有封面图（img.thumbnail）：
            // 这时触发下载，脚本会退化成下封面 jpg（v1.4.14 实测 13.8 KB）。
            // 预期是视频、或查看器里已有 video 元素/播放器控件，就等视频源
            // 真正出现再触发（打开阶段 120 秒超时兜底），绝不拿封面图顶替。
            var looksVideo = expectedKind === 'video' || !!videoEl || !!playerChrome;
            // 误判兜底：预期视频但查看器里长时间只有图片、始终没有 video
            // 元素/播放器控件，多半是枚举把图片误标成视频（时长标记撞车），
            // 等满 20 秒就按图片下，别等到打开超时整条失败。真视频只是
            // 加载慢时若因此下到封面，落盘校验还会重试一次。
            if (!S.viewerSince) S.viewerSince = Date.now();
            if (looksVideo && !videoEl && !playerChrome && imgSrc &&
                Date.now() - S.viewerSince > 20000) looksVideo = false;
            var src = looksVideo ? videoSrc : imgSrc;
            if (!src) return out('opening');
            S.viewerTriggered = true;
            S.triggered = true;
            // K 版走脚本（优先官方按钮、受限分段下载）；A 版查看器脚本的
            // downloadCurrentWebKMedia 找不到 .media-viewer-whole 会直接
            // 返回，旧流程却当已触发干等——A 版改走 bridge 直接存媒体源
            if (viewer.classList && viewer.classList.contains('media-viewer-whole') &&
                typeof window.__cloudnTelDownloadCurrent === 'function') {
              var promise = window.__cloudnTelDownloadCurrent();
              if (!promise || typeof promise.then !== 'function') {
                // 脚本判定媒体还没就绪（如视频源未挂上）：不算已触发，
                // 下一轮轮询再试，别干等无进度超时
                S.viewerTriggered = false;
                S.triggered = false;
                return out('opening');
              }
              promise.then(function(result){
                S.downloadState = result && result.state === 'failed' ? 'failed' : 'done';
              }, function(){ S.downloadState = 'failed'; });
              return out('downloading', 'script');
            }
            var btn = viewer.querySelector('button.tel-download');
            if (btn) { btn.click(); return out('downloading', 'button'); }
            if (typeof window.__cloudnSaveURL === 'function') {
              window.__cloudnSaveURL(src, '');
              return out('downloading', 'bridge');
            }
            S.viewerTriggered = false;
            S.triggered = false;
            return out('error', 'no-download-path');
          }
          if (S.docClicked) {
            // 文件下载进行中：WebK 移动 Safari 路径是先把整包拉进页面内存
            // （287MB 的 IPA 要拉很久），拉完才生成 blob 保存，期间 bridge
            // 没有任何状态。旧版 45 秒没等到「正在下载」就误判未开始并
            // 拆掉 webview（无限制频道实测）。改为读气泡自己的进度：
            // .document.downloading 类 + .document-size 的字节进度文本，
            // 有进度就回报给 Swift 续命，没进度才走超时判定。
            S.docPolls++;
            var localMid2 = String(4294967296 + Number(mid));
            var bubble = document.querySelector(
              '[data-mid="' + mid + '"], [data-mid="' + localMid2 + '"], [data-message-id="' + mid + '"]');
            // 气泡类名本身也带 document（channel-post ... document），
            // 先取内层文件行，取不到才用气泡本身（v1.4.27 诊断气泡/
            // 文件行类名对上了，但 docEl 实际选的是气泡）
            var docEl = bubble && (bubble.querySelector('.document, .media-document, .File') ||
              (bubble.matches && bubble.matches('.document') ? bubble : null));
            if (!docEl && bubble && bubble.closest) {
              // 虚拟列表重渲染后 data-mid 节点可能是占位/相册条目，
              // 文件行在外层气泡里：向上找气泡再查，别拿 null 干等
              var outer = bubble.closest('.bubble, .Message, .message');
              if (outer) docEl = outer.querySelector('.document, .media-document, .File');
            }
            var sizeText = '';
            if (docEl) {
              var sizeEl = docEl.querySelector('.document-size, .file-size');
              // innerText 带布局分隔；textContent 会把子元素两段进度
              // 无分隔粘连（287.8/287.8 MB0 B/287.8 MB，v1.4.26 实测）
              sizeText = (((sizeEl && (sizeEl.innerText || sizeEl.textContent)) || '')
                .replace(/\s+/g, ' ').trim().slice(0, 60));
              // 粘连兜底：两对已下/总粘在一起时取最后一对（当前值）
              var pairs = sizeText.match(/[0-9]+(?:[.,][0-9]+)?\s*(?:B|KB|MB|GB|TB)?\s*\/\s*[0-9]+(?:[.,][0-9]+)?\s*(?:B|KB|MB|GB|TB)/gi);
              if (pairs && pairs.length > 1) sizeText = pairs[pairs.length - 1];
            }
            function docDiag(menuLabels){
              // 诊断缩短：阶段/轮次 + 尝试轨迹 + 大小 + 菜单，不再刷类名满屏
              var dc = docEl ? String(docEl.className || '') : '';
              var ext = (dc.match(/ext-[a-z0-9]+/) || [''])[0];
              return '|s' + S.docStage + ' r' + S.docPolls +
                (ext ? ' ' + ext : '') + (dc.indexOf('with-thumb') >= 0 ? '+thumb' : '') +
                ' 试[' + S.docTrail.join('>') + ']' +
                ' 大小[' + sizeText + ']' +
                (menuLabels ? ' 菜单[' + String(menuLabels).slice(0, 40) + ']' : '');
            }
            function trail(code){
              if (S.docTrail[S.docTrail.length - 1] !== code) S.docTrail.push(code);
              if (S.docTrail.length > 10) S.docTrail.shift();
            }
            function fullClick(el){
              if (!el) return;
              try { el.scrollIntoView({block: 'center'}); } catch (e) {}
              var r = el.getBoundingClientRect ? el.getBoundingClientRect() : {left: 0, top: 0, width: 0, height: 0};
              var x = r.left + r.width / 2, y = r.top + r.height / 2;
              ['pointerdown', 'touchstart', 'mousedown', 'pointerup', 'touchend', 'mouseup', 'click']
              .forEach(function(type){
                try {
                  var ev;
                  if (type.indexOf('touch') === 0) {
                    var touch = {identifier: 2, target: el, clientX: x, clientY: y, pageX: x, pageY: y};
                    try {
                      ev = new TouchEvent(type, {bubbles: true, cancelable: true,
                        touches: type === 'touchend' ? [] : [new Touch(touch)],
                        targetTouches: type === 'touchend' ? [] : [new Touch(touch)],
                        changedTouches: [new Touch(touch)]});
                    } catch (e) { ev = new Event(type, {bubbles: true, cancelable: true}); ev.touches = []; }
                  } else if (type.indexOf('pointer') === 0) {
                    ev = new PointerEvent(type, {bubbles: true, cancelable: true,
                      pointerType: 'touch', clientX: x, clientY: y});
                  } else {
                    ev = new MouseEvent(type, {bubbles: true, cancelable: true, view: window,
                      clientX: x, clientY: y});
                  }
                  el.dispatchEvent(ev);
                } catch (e) {}
              });
              try { el.click(); } catch (e) {}
            }
            var isDownloading = !!(docEl && docEl.classList && docEl.classList.contains('downloading'));
            var isDownloaded = !!(docEl && docEl.classList && docEl.classList.contains('downloaded'));

            if (S.docStage === 5) {
              // 先绕开气泡点击：试 WebK 内部管理器直达下载。tweb 把
              // rootScope 等类绑在全局（README 调试说明），管理器在
              // rootScope.managers；脚本（tel_download.js）只处理查看器
              // 图片/视频，document 没有入口、DOM 里也没有 stream 地址
              // （要 doc id/accessHash/fileReference，只在内部状态里）。
              // 拿到消息的 media.document 后调 appDownloadManager 的
              // 保存入口，生成 blob/stream 被 bridge 接住进列表。
              // 每步结果记轨迹，真机一次说清内部路径通不通。
              if (!S.docInternal) {
                S.docInternal = 'probing';
                (async function(){
                  try {
                    var managers = (window.rootScope && window.rootScope.managers) ||
                      window.managers || null;
                    // tweb 源码核实：appDownloadManager 不是 worker manager
                    // （createManagers 里没有），是标签页单例、经
                    // MOUNT_CLASS_TO 挂 window。managers 是 worker 代理，
                    // 任意属性都返回函数，managers.appDownloadManager 是
                    // 假的——v1.4.28 优先取它，调用发去 worker 报
                    // undefined is not an object。真单例有自有属性
                    // （downloads/progress），代理对象没有，据此校验。
                    function realDl(cand){
                      return !!(cand && typeof cand.downloadToDisc === 'function' &&
                        Object.prototype.hasOwnProperty.call(cand, 'downloads'));
                    }
                    var dl = realDl(window.appDownloadManager) ?
                      window.appDownloadManager :
                      (realDl(managers && managers.appDownloadManager) ?
                        managers.appDownloadManager : null);
                    var mm = (managers && managers.appMessagesManager) ||
                      window.appMessagesManager || null;
                    trail('int:' + (window.rootScope ? 'root' : '-') +
                      (managers ? '+mgr' : '') +
                      (dl ? '+dl:' + (dl === window.appDownloadManager ? 'win' : 'mgr') : '') +
                      (mm ? '+mm' : ''));
                    if (!dl || !mm) { S.docInternal = 'nomgr'; return; }
                    var peerEl = bubble && bubble.closest ?
                      bubble.closest('[data-peer-id]') : null;
                    var peerId = peerEl && peerEl.getAttribute('data-peer-id');
                    if (!peerId) {
                      var hm = /#(-?\d+)/.exec(location.hash || '');
                      if (hm) peerId = hm[1];
                    }
                    trail('peer:' + (peerId || '无'));
                    if (!peerId) { S.docInternal = 'nopeer'; return; }
                    var peerNum = Number(peerId);
                    var message = null;
                    var peerTries = [peerNum, -peerNum];
                    var midTries = [Number(localMid2), Number(mid)];
                    for (var pi = 0; pi < peerTries.length && !message; pi++) {
                      for (var mi2 = 0; mi2 < midTries.length && !message; mi2++) {
                        try {
                          var got = mm.getMessageByPeer(peerTries[pi], midTries[mi2]);
                          if (got && typeof got.then === 'function') got = await got;
                          if (got && got.media) message = got;
                        } catch (e) {}
                      }
                    }
                    if (!message) { trail('msg:无'); S.docInternal = 'nomsg'; return; }
                    var media = message.media;
                    var doc = media.document || media;
                    // 轨迹记键名：message/media/doc 结构一次说清
                    function keysOf(o){
                      try { return Object.keys(o || {}).slice(0, 14).join(','); }
                      catch (e) { return '?'; }
                    }
                    trail('msg:[' + keysOf(message) + ']');
                    trail('media:' + String(media._ || media.type || '?').slice(0, 20) +
                      ' doc:[' + keysOf(doc) + ']');
                    if (!doc || !(doc.id || doc.file_name || doc.mime_type)) {
                      S.docInternal = 'nomedia'; return;
                    }
                    // tweb 签名：downloadToDisc({media: document})，且
                    // media._ 必须 === 'document'，否则按 photo 走
                    // media.sizes.slice() 抛 undefined。worker 代理回传
                    // 的 doc 可能丢 _/派生字段，浅拷贝后补齐再调，
                    // 不污染原对象、冻结对象也不抛。
                    doc = Object.assign({}, doc);
                    if (doc._ !== 'document') doc._ = 'document';
                    if (!doc.attributes) doc.attributes = [];
                    if (!doc.pFlags) doc.pFlags = {};
                    if (!doc.mime_type) doc.mime_type = 'application/octet-stream';
                    if (!doc.file_name) {
                      for (var ai = 0; ai < doc.attributes.length; ai++) {
                        var at = doc.attributes[ai];
                        if (at && at._ === 'documentAttributeFilename' && at.file_name) {
                          doc.file_name = at.file_name; break;
                        }
                      }
                    }
                    var calls = [
                      ['downloadToDisc', {media: doc}],
                      ['downloadMedia', {media: doc}]
                    ];
                    for (var ci = 0; ci < calls.length; ci++) {
                      var fn = dl[calls[ci][0]];
                      if (typeof fn !== 'function') continue;
                      try {
                        trail('call:' + calls[ci][0] + '({media:[' +
                          keysOf(calls[ci][1].media) + ']})');
                        var res = fn.call(dl, calls[ci][1]);
                        if (res && typeof res.catch === 'function') {
                          res.catch(function(e){
                            trail('call-err:' + String(e && e.message || e).slice(0, 32));
                            if (S.docInternal === 'called') S.docInternal = 'callerr';
                          });
                        }
                        S.docInternal = 'called';
                        return;
                      } catch (e) {
                        trail('call-err:' + calls[ci][0] + ':' +
                          String(e && e.message || e).slice(0, 24));
                      }
                    }
                    S.docInternal = 'nocall';
                  } catch (e) {
                    trail('int-err:' + String(e && e.message || e).slice(0, 24));
                    S.docInternal = 'error';
                  }
                })();
              }
              if (isDownloading) { S.docStage = 2; S.docStage2Polls = 0; return out('downloading', 'document-progress:' + sizeText + docDiag('')); }
              if (isDownloaded && S.docInternal === 'called') {
                S.docStage = 2; S.docStage2Polls = 0;
                return out('downloading', 'document-cached:' + sizeText + docDiag(''));
              }
              // 内部调用已发出就多等几轮看气泡/回传；探不到就立刻换菜单路径
              var waitLimit = S.docInternal === 'called' ? 12 : 4;
              // 探测本身挂住（getMessageByPeer 永不返回）也不能无限等：
              // 15 轮强制换菜单路径，迟到回调只改 docInternal 不再推进
              if ((S.docInternal !== 'probing' && S.docPolls > waitLimit) ||
                  S.docPolls > 15) {
                S.docStage = 1;
                S.docPolls = 0;
                S.docMenuTries = 0;
                if (bubble) {
                  longPress(bubble);
                  try {
                    bubble.dispatchEvent(new MouseEvent('contextmenu',
                      {bubbles: true, cancelable: true, view: window}));
                  } catch (e) {}
                }
                trail('menu');
                return out('downloading', 'document-menu-retry' + docDiag('未开'));
              }
              return out('downloading', 'document-trying' + docDiag(''));
            }
            if (S.docStage === 6) {
              if (S.docClicksDone) return out('error', 'document-stuck' + docDiag(S.docMenuLabels || '未开'));
              // 菜单也开不了：逐个子元素完整指针+触摸序列点击
              // （document-with-thumb 点图标可能只是预览，文件名/大小/
              // 整行/beside 按钮逐个试），每个等 6 轮看气泡状态变化，
              // 尝试轨迹进诊断。beside 按钮多半是评论，只在像下载时点。
              if (isDownloading) { S.docStage = 2; S.docStage2Polls = 0; return out('downloading', 'document-progress:' + sizeText + docDiag('')); }
              if (isDownloaded) {
                S.docStage = 2; S.docStage2Polls = 0;
                return out('downloading', 'document-cached:' + sizeText + docDiag(''));
              }
              var beside = null;
              var besideScope = bubble && bubble.parentElement ? bubble.parentElement : bubble;
              if (besideScope) {
                beside = besideScope.querySelector(
                  '.bubble-beside-button, .beside-button, [class*="beside-button"]');
              }
              var besideLabel = beside ? String(
                (beside.getAttribute && (beside.getAttribute('aria-label') || beside.getAttribute('title'))) ||
                beside.className || '').slice(0, 24) : '';
              var targets = [
                ['dl', docEl && docEl.querySelector('.document-download')],
                ['ico', docEl && docEl.querySelector('.document-ico')],
                ['name', docEl && docEl.querySelector('.document-name')],
                ['size', docEl && docEl.querySelector('.document-size')],
                ['doc', docEl],
                ['beside', beside && /download|下载|save|保存/i.test(besideLabel) ? beside : null]
              ];
              if (beside && S.docClickIdx === 0 && S.docClickPolls === 0) {
                trail('beside:' + (besideLabel || '?'));
              }
              S.docClickPolls++;
              if (S.docClickPolls === 1 || S.docClickPolls > 6) {
                if (S.docClickPolls > 6) { S.docClickIdx++; S.docClickPolls = 1; }
                while (S.docClickIdx < targets.length && !targets[S.docClickIdx][1]) S.docClickIdx++;
                if (S.docClickIdx >= targets.length) {
                  S.docClicksDone = true;
                  return out('error', 'document-stuck' + docDiag(S.docMenuLabels || '未开'));
                }
                trail('click:' + targets[S.docClickIdx][0]);
                fullClick(targets[S.docClickIdx][1]);
              }
              return out('downloading', 'document-trying' + docDiag(S.docMenuLabels || '未开'));
            }
            if (S.docStage === 1) {
              // 等右键菜单出现并点 Download：菜单项直达 downloadToDisc
              // 保存路径。直接合成点击文件行会被 WebK 判 isTrusted=false，
              // 只下载到缓存不保存（tweb document.ts 的 save 判定），
              // 这是文件下不进列表的根因，菜单路径没有这个检查。
              // 只认可见菜单项：WebK DOM 里常驻隐藏菜单模板，旧版把隐藏
              // 项也算「菜单已开」，缓存气泡菜单没有 Download 时在
              // stage1/stage3 之间打转到 90 秒误报没开始（v1.4.25 实测）。
              // 保存项文案按变体匹配（Download/Save As/保存/另存为），
              // 排除 Save to Saved Messages 这类转发项。
              var allItems = document.querySelectorAll('.btn-menu-item, .menu-item, [class*="btn-menu-item"]');
              var items = [];
              for (var vi = 0; vi < allItems.length; vi++) {
                var r = allItems[vi].getBoundingClientRect && allItems[vi].getBoundingClientRect();
                // 可见项优先；菜单容器已打开（rect>0）但项本身动画中
                // rect 为 0 的也算（v1.4.26 可见过滤可能把真菜单滤掉）
                var menuEl = allItems[vi].closest && allItems[vi].closest('.btn-menu, .menu');
                var mr = menuEl && menuEl.getBoundingClientRect && menuEl.getBoundingClientRect();
                if ((r && r.width > 0 && r.height > 0) ||
                    (mr && mr.width > 0 && mr.height > 0 &&
                     /active|open|shown|visible/.test(String(menuEl.className || '')))) {
                  items.push(allItems[vi]);
                }
              }
              for (var mi = 0; mi < items.length; mi++) {
                var label = ((items[mi].getAttribute && (items[mi].getAttribute('aria-label') || items[mi].getAttribute('title'))) ||
                  items[mi].textContent || '').replace(/\s+/g, ' ').trim();
                if (/(Download|Save As|Save file|下载文件|保存文件|另存为|下载|保存)/.test(label) &&
                    !/Saved Messages|收藏|保存到|Downloading|下载中|Settings|Manager|设置/.test(label) &&
                    !(items[mi].classList && items[mi].classList.contains('disabled'))) {
                  items[mi].click();
                  S.docStage = 2;
                  S.docStage2Polls = 0;
                  return out('downloading', 'document-progress:' + (sizeText || '已触发'));
                }
              }
              if (isDownloading) { S.docStage = 2; S.docStage2Polls = 0; return out('downloading', 'document-progress:' + sizeText); }
              if (items.length > 0 && S.docPolls > 3) {
                // 可见菜单开了但没有保存项：关菜单。已缓存还走 stage3
                // 拉缓存再开菜单只会打转——改点文件行图标兜底触发保存
                // （stage4），图标也试过就明确回报菜单缺项，不等 90 秒。
                var labels = items.map(function(it){
                  return (it.textContent || '').replace(/\s+/g, ' ').trim();
                }).filter(Boolean).slice(0, 8).join('/');
                try {
                  document.dispatchEvent(new KeyboardEvent('keydown',
                    {key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true}));
                } catch (e) {}
                S.docPolls = 0;
                S.docMenuLabels = labels;
                trail('menu-nosave');
                if (!S.docClicksDone) {
                  S.docStage = 6; S.docClickIdx = 0; S.docClickPolls = 0;
                  return out('downloading', 'document-menu-nosave:' + labels.slice(0, 60) + docDiag(labels));
                }
                if (isDownloaded) return out('error', 'document-menu-missing:' + labels.slice(0, 60) + docDiag(labels));
                S.docStage = 3;
                return out('downloading', 'document-waiting');
              }
              if (S.docPolls > 6) {
                // 菜单一直没开（长按没生效）：换目标重试长按+contextmenu，
                // 最多 3 次；已缓存重试完走图标兜底，未缓存走拉缓存
                S.docPolls = 0;
                S.docMenuTries++;
                if (S.docMenuTries > 3) {
                  trail('menu-never');
                  S.docStage = S.docClicksDone ? 3 : 6;
                  S.docClickIdx = 0; S.docClickPolls = 0;
                  S.docPolls = 0;
                  return out('downloading', 'document-menu-retry' + docDiag(S.docMenuLabels || '未开'));
                }
                // 换长按目标重试：气泡/文件行/文件名图标轮着试，
                // 虚拟列表重渲染后旧节点长按可能打在占位节点上
                var pressTargets = [bubble, docEl,
                  docEl && docEl.querySelector('.document-name, .document-ico, .document-download')];
                var pressTarget = pressTargets[S.docMenuTries % pressTargets.length] || docEl || bubble;
                if (pressTarget) {
                  longPress(pressTarget);
                  try {
                    pressTarget.dispatchEvent(new MouseEvent('contextmenu',
                      {bubbles: true, cancelable: true, view: window}));
                  } catch (e) {}
                }
                return out('downloading', 'document-menu-retry' + docDiag(S.docMenuLabels || '未开'));
              }
              return out('downloading', 'document-waiting' + docDiag(S.docMenuLabels || ''));
            }
            if (S.docStage === 4) {
              // 菜单无保存项的兜底：点文件行下载图标/整行（完整指针序列），
              // 部分 WebK 版本已缓存时点图标直接走保存生成 blob；随后按
              // 缓存保存等回传，回传没来由 Swift 分清文案判失败
              S.docIconTried = true;
              S.docStage = 2;
              S.docStage2Polls = 0;
              if (docEl) {
                var iconEl = docEl.querySelector('.document-download, .document-ico, .preloader') || docEl;
                ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'].forEach(function(type){
                  try { iconEl.dispatchEvent(new MouseEvent(type, {bubbles: true, cancelable: true, view: window})); } catch (e) {}
                });
              }
              return out('downloading', 'document-cached:' + sizeText + docDiag(S.docMenuLabels || ''));
            }
            if (S.docStage === 3) {
              // 退回路径：点文件行下载图标把文件拉进缓存。只点一次
              // 打在重渲染前的旧节点上就永远没反应（v1.4.26 干等到
              // 90 秒报没开始）：第 1/10/20/30 轮重查活节点再点
              if (docEl && !isDownloading &&
                  (S.docPolls === 1 || S.docPolls === 10 || S.docPolls === 20 || S.docPolls === 30)) {
                var icon = docEl.querySelector('.document-download, .document-ico, .preloader') || docEl;
                ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'].forEach(function(type){
                  try { icon.dispatchEvent(new MouseEvent(type, {bubbles: true, cancelable: true, view: window})); } catch (e) {}
                });
              }
              if (isDownloading) return out('downloading', 'document-progress:' + sizeText);
              if (isDownloaded && S.docPolls > 2) {
                // 已拉到缓存：再开右键菜单点保存项（走缓存秒存）。
                // 图标兜底已试过还回这里说明菜单/图标都没触发保存，
                // 不再打转，直接回报菜单缺项
                if (S.docIconTried) return out('error', 'document-menu-missing:' + docDiag(S.docMenuLabels || ''));
                S.docStage = 1;
                S.docPolls = 0;
                S.docMenuTries = 0;
                if (bubble) longPress(bubble);
                return out('downloading', 'document-progress:' + (sizeText || '已缓存') + docDiag(S.docMenuLabels || ''));
              }
              // 图标点了三轮气泡仍没进 downloading/downloaded：
              // 明确报卡住带诊断，不干等 Swift 90 秒泛化文案
              if (S.docPolls > 40) {
                if (!S.docClicksDone) {
                  S.docStage = 6; S.docClickIdx = 0; S.docClickPolls = 0; S.docPolls = 0;
                  return out('downloading', 'document-trying' + docDiag(S.docMenuLabels || '未开'));
                }
                return out('error', 'document-stuck' + docDiag(S.docMenuLabels || '未开'));
              }
              return out('downloading', 'document-waiting' + docDiag(S.docMenuLabels || ''));
            }
            // 菜单 Download 已点（stage 2）后气泡是 downloaded 且没在
            // downloading：文件已在缓存里，WebK 直接走保存生成 blob
            // 回传，从不进 downloading 类。明确回报缓存保存，Swift
            // 进保存中宽限等回传，不等进度文本变化（恒为总大小）续命
            if (isDownloaded && !isDownloading) {
              // 缓存保存回报只续命约 45 秒：blob 回传真开始后页面状态
              // 会变；一直没回传就换 detail 让 Swift 按「回传没开始」
              // 判失败，不靠恒定 detail 把宽限无限续下去
              S.docStage2Polls++;
              if (S.docStage2Polls > 45) return out('downloading', 'document-save-waiting' + docDiag(S.docMenuLabels || ''));
              return out('downloading', 'document-cached:' + sizeText + docDiag(S.docMenuLabels || ''));
            }
            if (isDownloading || sizeText) return out('downloading', 'document-progress:' + sizeText + docDiag(S.docMenuLabels || ''));
            return out('downloading', 'document-waiting' + docDiag(S.docMenuLabels || ''));
          }
          if (S.triggered) return out('downloading', panelText);
          // WebK 频道/超级群的 data-mid 是内部编码 localMid =
          // 4294967296(0x100000000) + 原始编号，只查原始编号永远找不到
          // 频道气泡（v1.4.12 #527 定位失败根因）；相册条目
          // .grouped-item[data-mid] 同样是编码值。A 版 data-message-id 原始值。
          var localMid = String(4294967296 + Number(mid));
          // 相册气泡本身的 data-mid 可能与组内某条相同：优先精确条目，
          // 否则选中气泡后点到的永远是组内第一个媒体，逐条下载会重复
          var el = document.querySelector(
            '.grouped-item[data-mid="' + localMid + '"], .album-item[data-mid="' + localMid + '"], ' +
            '.grouped-item[data-message-id="' + mid + '"], .album-item[data-message-id="' + mid + '"]');
          if (!el) {
            el = document.querySelector('[data-mid="' + mid + '"], [data-mid="' + localMid + '"], [data-message-id="' + mid + '"]');
          }
          if (!el) {
            // 高亮兜底：内部链接导航定位成功时目标气泡/相册条目带
            // is-highlighted；精确编号没查到（如编码方式再变）时用它，
            // 高亮只由这次导航产生，不会指到别的消息
            el = document.querySelector('.bubble.is-highlighted, .grouped-item.is-highlighted, .album-item.is-highlighted');
          }
          if (!el) {
            if (!S.locatingSince) S.locatingSince = Date.now();
            // bridge 的定位重试约 45 秒结束；隐藏页虚拟列表没加载到目标时
            // 之后每 25 秒补触发一轮内部链接导航，让 WebK 重新跳到那条
            // 并加载周围消息（Swift 侧定位超时兜底，不无限重试）
            var targetURL = window.__cloudnTGTarget;
            if (targetURL && Date.now() - S.locatingSince > 50000 && Date.now() - S.lastIm > 25000 &&
                document.querySelector('.bubble, .Message')) {
              S.lastIm = Date.now();
              try {
                var a = document.createElement('a');
                a.href = targetURL;
                a.textContent = targetURL;
                a.style.cssText = 'position:fixed;left:-9999px;top:0;opacity:0;pointer-events:none;';
                a.addEventListener('click', function(e){ e.preventDefault(); });
                document.body.appendChild(a);
                if (typeof window.im === 'function') window.im(a);
                else a.click();
                setTimeout(function(){ a.remove(); }, 100);
              } catch (e) {}
            }
            return out('locating');
          }
          S.locatingSince = 0;
          if (!groupKnown) {
            // 枚举媒体清单回报 Swift：相册组一个气泡内多个 .grouped-item
            // （A 版 .album-item），单条就是目标本身。每条带类型、文件名
            // （文件消息）和缩略图——缩略图在页面内画到 canvas 转小尺寸
            // JPEG data URL 回传（blob/stream 地址离开隐藏 webview 就失效，
            // 不能直接传地址）；单张限约 60KB、总预算约 400KB，超了或
            // 画不了（跨源污染等）就留空，Swift 侧用类型占位图标。
            // 组里不含链接指向的那条时不乱列整组，只列那一条。
            var container = el.closest ? el.closest('.bubble, .Message, .message') : null;
            var scope = container || el;
            var itemEls = scope.querySelectorAll('.grouped-item, .album-item');
            var entries = [];
            var thumbBudget = 400000;
            function thumbOf(item) {
              if (thumbBudget <= 0) return {d: '', s: false};
              var img = null;
              var imgs = item.querySelectorAll('img');
              for (var ii = 0; ii < imgs.length; ii++) {
                if (!img || (imgs[ii].naturalWidth || 0) > (img.naturalWidth || 0)) img = imgs[ii];
              }
              var vid = item.querySelector('video');
              var src = (img && (img.currentSrc || img.src)) || (vid && vid.poster) || '';
              if (src.indexOf('data:') === 0) {
                if (src.length > 60000 || src.length > thumbBudget) return {d: '', s: false};
                thumbBudget -= src.length;
                // data: 多半是 stripped 模糊图，只作占位，补抓真图替换
                return {d: src, s: false};
              }
              try {
                // 候选按清晰优先逐个试：已加载 img → video 帧 → canvas
                // 糊图。每个候选画完都采样像素，纯黑/空白（未解码 img、
                // 未播放 video 黑帧）直接弃用试下一个——v1.4.18 全屏挂载
                // 后 img 优先于 canvas，枚举又没有采样，10 个黑图还被
                // 标成清晰版，补抓不再替换，勾选界面全黑。
                function drawChecked(drawable, w, h) {
                 try {
                  var sizes = [240, 192, 160, 120];
                  for (var sz = 0; sz < sizes.length; sz++) {
                    var scale = Math.min(1, sizes[sz] / Math.max(w, h));
                    var canvas = document.createElement('canvas');
                    canvas.width = Math.max(1, Math.round(w * scale));
                    canvas.height = Math.max(1, Math.round(h * scale));
                    var ctx = canvas.getContext('2d');
                    ctx.drawImage(drawable, 0, 0, canvas.width, canvas.height);
                    var px = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
                    var seen = {}, distinct = 0, opaque = 0, nearBlack = 0;
                    for (var pi = 0; pi < px.length; pi += 64) {
                      if (px[pi + 3] < 10) continue;
                      opaque++;
                      if (px[pi] < 24 && px[pi + 1] < 24 && px[pi + 2] < 24) nearBlack++;
                      var key = (px[pi] >> 4) + ',' + (px[pi + 1] >> 4) + ',' + (px[pi + 2] >> 4);
                      if (!seen[key]) { seen[key] = true; distinct++; }
                    }
                    if (!opaque || distinct < 2 || nearBlack * 100 >= opaque * 92) return '';
                    var attempt = canvas.toDataURL('image/jpeg', 0.75);
                    if (attempt.length <= 60000) return attempt;
                  }
                  return '';
                 } catch (e) { return ''; }
                }
                var candidates = [];
                if (img && img.complete && img.naturalWidth > 0)
                  candidates.push([img, img.naturalWidth, img.naturalHeight]);
                if (vid && vid.videoWidth > 0 && vid.readyState >= 2)
                  candidates.push([vid, vid.videoWidth, vid.videoHeight]);
                // 未懒加载的条目封面在 canvas.canvas-thumbnail 上（没有 img）：
                // 糊图作最后候选，勾选界面一弹至少有色块占位
                var canvases = item.querySelectorAll('canvas.canvas-thumbnail, canvas');
                var bestCanvas = null;
                for (var ci2 = 0; ci2 < canvases.length; ci2++) {
                  var cc = canvases[ci2];
                  if (cc.width >= 10 && cc.height >= 10 &&
                      (!bestCanvas || cc.width * cc.height > bestCanvas.width * bestCanvas.height))
                    bestCanvas = cc;
                }
                if (bestCanvas) candidates.push([bestCanvas, bestCanvas.width, bestCanvas.height]);
                for (var cdi = 0; cdi < candidates.length; cdi++) {
                  var cand = candidates[cdi];
                  var data = drawChecked(cand[0], cand[1], cand[2]);
                  if (!data || data.length > thumbBudget) continue;
                  thumbBudget -= data.length;
                  // 源宽 >=120 且通过黑图采样才算清晰真封面；canvas
                  // stripped 图只有几十像素，只作占位等补抓替换
                  return {d: data, s: cand[1] >= 120};
                }
                return {d: '', s: false};
              } catch (e) { return {d: '', s: false}; }
            }
            function entryOf(item, rawMid) {
              var kind = 'image';
              // 相册里的视频条目在气泡里往往只有封面 img + 时长/播放标记，
              // 没有 video 元素（自动下载关着、liteMode 时更不会预加载），
              // 只查 video/.media-video 会把视频误标成图片，勾选界面显示
              // 图片、后续也按图片触发下载（v1.4.14 实测）。时长标记
              // .video-time、播放标记和纯时长文本（如 0:12）都算视频信号；
              // 音频先判，免得语音消息的时长被误认成视频。
              var durationBadge = false;
              var badgeEls = item.querySelectorAll('.video-time, .video-play, .duration, [class*="video-time"], [class*="duration"]');
              for (var bi = 0; bi < badgeEls.length; bi++) {
                if (/^\d{1,2}:\d{2}(:\d{2})?$/.test((badgeEls[bi].textContent || '').trim())) durationBadge = true;
              }
              if (item.querySelector('.document, .media-document, .File') ||
                  (item.matches && item.matches('.document, .media-document, .File'))) kind = 'file';
              else if (item.querySelector('audio, .media-audio, audio-element')) kind = 'audio';
              else if (item.querySelector('video, .media-video, .video-time, .video-play, [class*="video-time"], [class*="video-play"]') ||
                       (item.matches && item.matches('.media-video, .is-video, [class*="is-video"]')) ||
                       durationBadge) kind = 'video';
              var name = '';
              if (kind === 'file') {
                var nameEl = item.querySelector('.document-name, .file-name, .FileName, .title');
                name = ((nameEl && nameEl.textContent) || '').trim().slice(0, 80);
              }
              var th = thumbOf(item);
              return {mid: rawMid, kind: kind, name: name, thumb: th.d, thumbSharp: th.s};
            }
            for (var j = 0; j < itemEls.length; j++) {
              var rawId = itemEls[j].getAttribute('data-message-id') || itemEls[j].getAttribute('data-mid');
              if (!rawId) continue;
              var num = Number(rawId);
              if (!isFinite(num) || num <= 0) continue;
              if (num > 4294967296) num -= 4294967296;
              var rawMid = String(num);
              var seen = false;
              for (var k = 0; k < entries.length; k++) if (entries[k].mid === rawMid) seen = true;
              if (!seen) entries.push(entryOf(itemEls[j], rawMid));
            }
            var containsTarget = false;
            for (var m = 0; m < entries.length; m++) if (entries[m].mid === mid) containsTarget = true;
            if (!containsTarget) entries = [entryOf(el, mid)];
            return out('group', JSON.stringify(entries));
          }
          // 文件消息（IPA 等 document）：气泡里是文件行，点击触发官方下载
          // （bridge 拦截 stream 地址落盘），不进查看器。优先于缩略图，
          // 免得点到预览图只下一张图。
          var doc = el.querySelector('.document, .media-document, .File');
          if (!doc && el.matches && el.matches('.document, .media-document, .File')) doc = el;
          var selectors = ['.media-photo', '.media-video', '.media-document', '.document',
                           'video', 'img.thumbnail', '.MessageMedia'];
          var target = doc;
          if (!target) {
            // 相册条目本身可能就是媒体容器：先看 el 自己，再看子元素
            for (var i = 0; i < selectors.length; i++) {
              if (el.matches && el.matches(selectors[i])) { target = el; break; }
              target = el.querySelector(selectors[i]);
              if (target) break;
            }
          }
          if (!target) return out('nomedia');
          // 点了两次查看器还没开（如 GIF 内联播放）：直接把气泡里视频源交给 bridge 保存
          if (!doc && S.clicks >= 2) {
            var inline = el.querySelector('video');
            var inlineSrc = inline && (inline.currentSrc || inline.src);
            if (inlineSrc && typeof window.__cloudnSaveURL === 'function') {
              S.triggered = true;
              window.__cloudnSaveURL(inlineSrc, '');
              return out('downloading', 'inline');
            }
          }
          if (doc) {
            // 文件消息不能直接合成点击文件行：WebK 用 e.isTrusted 区分
            // 真人点击，合成点击只把文件下载到页面缓存、不保存落盘
            // （tweb document.ts：save = !e || e.isTrusted）。改走消息
            // 右键菜单的 Download 项，它直达 downloadToDisc 保存路径，
            // 没有 isTrusted 检查；拉完生成 blob+a[download] 被 bridge
            // 接住进下载列表。菜单没 Download 项时退回点文件行拉缓存。
            S.docClicked = true;
            // 先试内部管理器直达（stage5），探不到再长按开菜单（stage1），
            // 菜单开不了逐个子元素点击（stage6）；轨迹全程进诊断
            S.docStage = 5;
            S.docPolls = 0;
            try { el.scrollIntoView({block: 'center'}); } catch (e) {}
            return out('downloading', 'document-trying');
          }
          if (Date.now() - S.lastClick < 3000) return out('opening');
          S.lastClick = Date.now();
          S.clicks++;
          try { target.scrollIntoView({block: 'center'}); } catch (e) {}
          ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'].forEach(function(type){
            try {
              target.dispatchEvent(new MouseEvent(type, {bubbles: true, cancelable: true, view: window}));
            } catch (e) {}
          });
          return out('opening');
        })()
        """#
    }
}
