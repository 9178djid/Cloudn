// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import Observation
import UIKit

/// Telegram 消息链接后台直下：粘贴 t.me/<频道>/<消息编号> 后不打开 Telegram 页面，
/// 用隐藏的 WKWebView（复用 SnifferBrowser 的网页版会话、脚本注入与定位逻辑）
/// 在应用内自动完成「定位消息 → 点开媒体 → 触发脚本下载 → 分片回传进下载列表」。
/// 链接指向相册组时把组内全部媒体按顺序逐个下载，前一个进列表再下一个；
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

    private(set) var running = false
    private(set) var status: String?
    private(set) var failure: Failure?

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
        queue.count > 1 ? "相册第 \(index + 1)/\(queue.count) 个 · " : ""
    }

    func start(url: String, downloads: DownloadStore, show: @escaping (String, Bool) -> Void) {
        guard !running else {
            show("已有 Telegram 下载进行中，等它完成或先取消", true)
            return
        }
        failure = nil
        self.show = show
        finished = false
        running = true
        status = "正在打开 Telegram 网页版（后台）…"
        queue = []
        index = 0
        succeeded = 0
        failed = 0
        groupKnown = false
        truncated = false
        generation = 0
        awaitingFile = false
        lastName = ""
        lastFailureReason = ""
        currentURL = url
        resetItemTimers()

        let browser = SnifferBrowser(url: url)
        self.browser = browser
        originalMid = browser.telegramMessageID ?? ""
        // 隐藏挂载（同 HeadlessSession 的做法）：必须挂到窗口上 requestAnimationFrame
        // 才触发、WebK 才能正常渲染与虚拟列表定位；尺寸给真实窗口大小（0 尺寸会让
        // 布局/虚拟列表不工作），外层 1×1 裁剪 + 近乎透明，用户看不见也点不到
        if let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) {
            browser.webView.frame = window.bounds
            browser.webView.alpha = 0.01
            browser.webView.isUserInteractionEnabled = false
            let holder = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            holder.clipsToBounds = true
            holder.isUserInteractionEnabled = false
            holder.addSubview(browser.webView)
            window.addSubview(holder)
            self.holder = holder
        }

        browser.onTelegramFile = { [weak self] file, name in
            // 导入期间先摘掉 awaitingFile：迟到的错误事件不能把正在导入的
            // 这一条算失败、更不能误杀下一条；导入本身失败在这里计数
            self?.awaitingFile = false
            self?.lastActivity = Date()
            do {
                _ = try await downloads.importLocalFile(file, name: name, source: "Telegram", page: url)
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
        pollTask = Task { [weak self] in await self?.poll(url: url) }
    }

    func cancel() {
        guard running else { return }
        let remaining = queue.count > 1 && index + 1 < queue.count
        finish(success: nil)
        show?(remaining ? "已取消 Telegram 下载，剩余媒体未下载" : "已取消 Telegram 下载", false)
        show = nil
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
        // 单条保持旧行为：直接失败卡片，文案原样
        if queue.count <= 1 {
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
        let note = truncated ? "（相册超过 \(Self.maxGroupItems) 个，只下了前 \(Self.maxGroupItems) 个）" : ""
        if failed == 0 {
            let message = queue.count > 1
                ? "相册 \(succeeded) 个媒体已存到下载\(note)"
                : "\(lastName) 已存到下载"
            finish(success: message)
        } else {
            // 部分成功也给失败卡片：可打开页面手动补下没下的
            let message = "相册下载完成：成功 \(succeeded) 个，失败 \(failed) 个\(note)"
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
            // 绝对上限按条目数放宽（每条 20 分钟、最多 2 小时）：大文件/多媒体
            // 分段下载也够了，超时明确失败不无限等
            let limit = min(Double(max(queue.count, 1)) * 20 * 60, 120 * 60)
            if Date().timeIntervalSince(started) > limit {
                finishWholeFailure("下载超时（长时间未完成）")
                return
            }
            let mid = currentMid
            let raw = try? await browser.webView.evaluateJavaScript(
                Self.autoStepScript(mid: mid, generation: generation, groupKnown: groupKnown)) as? String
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
                // 页面定位到目标并回报相册组内全部条目（单条只有一个）
                guard !groupKnown else { break }
                var mids: [String] = []
                for part in detail.split(separator: ",") {
                    let value = part.trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty, value.allSatisfy(\.isNumber), !mids.contains(value) {
                        mids.append(value)
                    }
                }
                if mids.isEmpty { mids = [originalMid] }
                truncated = mids.count > Self.maxGroupItems
                queue = Array(mids.prefix(Self.maxGroupItems))
                groupKnown = true
                index = 0
                generation += 1
                resetItemTimers()
                status = queue.count > 1
                    ? "相册共 \(queue.count) 个媒体，逐个下载…\(truncated ? "（只下前 \(Self.maxGroupItems) 个）" : "")"
                    : "正在打开媒体…"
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
                if detail == "document" {
                    // 文件消息点击后应立刻触发官方下载被 bridge 接住（状态变
                    // 「正在下载」）；45 秒还没动静多半是限制保存点了没反应
                    if documentSince == nil { documentSince = Date() }
                    if let since = documentSince, Date().timeIntervalSince(since) > 45,
                       !pageStatus.contains("正在下载"), !pageStatus.contains("正在保存") {
                        itemFailed("文件未开始下载（可能限制保存，请打开页面手动试）")
                        break
                    }
                } else {
                    documentSince = nil
                }
                if Date().timeIntervalSince(lastActivity) > 180 {
                    itemFailed("下载长时间无进度，已停止")
                }
            case "error":
                itemFailed("自动下载失败（\(detail.isEmpty ? "页面无可用下载路径" : detail)）")
            default:
                break
            }
        }
    }

    private func finish(success message: String?) {
        guard !finished else { return }
        finished = true
        teardown()
        if let message { show?(message, false) }
        show = nil
    }

    private func finish(failure message: String, url: String) {
        guard !finished else { return }
        finished = true
        teardown()
        failure = Failure(message: message, url: url)
        show?(message, true)
        show = nil
    }

    private func teardown() {
        pollTask?.cancel()
        pollTask = nil
        browser?.shutdown()
        browser = nil
        holder?.removeFromSuperview()
        holder = nil
        running = false
        status = nil
    }

    /// 页面内自动流程（每秒调用一次，幂等）：定位气泡 → 回报相册组 →
    /// 逐条点开媒体 → 查看器就绪后直接调脚本的 downloadCurrentWebKMedia
    /// （不依赖下载按钮是否可见/可点，这正是 v1.4.11 顶栏按钮没出现时
    /// 手动路径走不通的原因）。文件消息不进查看器：点一次文件行触发官方
    /// 下载，由 bridge 拦截落盘，不重复点、不等查看器。
    private static func autoStepScript(mid: String, generation: Int, groupKnown: Bool) -> String {
        // mid 只来自链接路径且已校验为纯数字，仍按不可信输入只拼数字部分
        let safeMid = mid.filter(\.isNumber)
        return #"""
        (function(){
          var mid = '\#(safeMid)';
          var gen = \#(generation);
          var groupKnown = \#(groupKnown ? "true" : "false");
          var S = window.__cloudnAuto;
          if (!S || S.gen !== gen) {
            S = window.__cloudnAuto = {gen: gen, clicks: 0, lastClick: 0, triggered: false,
              viewerTriggered: false, docClicked: false, downloadState: '',
              locatingSince: 0, lastIm: 0};
          }
          function out(state, detail){ return JSON.stringify({state: state, detail: detail || ''}); }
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
            var media = viewer.querySelector('video, img.thumbnail, .MediaViewerContent img');
            var src = media && (media.currentSrc || media.src ||
              (media.querySelector && media.querySelector('source') && media.querySelector('source').src));
            if (!src) return out('opening');
            S.viewerTriggered = true;
            S.triggered = true;
            if (typeof window.__cloudnTelDownloadCurrent === 'function') {
              var promise = window.__cloudnTelDownloadCurrent();
              if (promise && typeof promise.then === 'function') {
                promise.then(function(result){
                  S.downloadState = result && result.state === 'failed' ? 'failed' : 'done';
                }, function(){ S.downloadState = 'failed'; });
              }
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
          if (S.docClicked) return out('downloading', 'document');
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
            // 相册组：一个气泡内多个 .grouped-item（A 版 .album-item），
            // 收集全部条目编号按 DOM 顺序回报，Swift 逐条驱动下载。
            // 组里不含链接指向的那条时不乱下整组，只下那一条。
            var container = el.closest ? el.closest('.bubble, .Message, .message') : null;
            var scope = container || el;
            var items = scope.querySelectorAll('.grouped-item, .album-item');
            var mids = [];
            for (var j = 0; j < items.length; j++) {
              var rawId = items[j].getAttribute('data-message-id') || items[j].getAttribute('data-mid');
              if (!rawId) continue;
              var num = Number(rawId);
              if (!isFinite(num) || num <= 0) continue;
              if (num > 4294967296) num -= 4294967296;
              var rawMid = String(num);
              if (mids.indexOf(rawMid) < 0) mids.push(rawMid);
            }
            if (mids.indexOf(mid) < 0) mids = [mid];
            return out('group', mids.join(','));
          }
          // 文件消息（IPA 等 document）：气泡里是文件行，点击触发官方下载
          // （bridge 拦截 stream 地址落盘），不进查看器。优先于缩略图，
          // 免得点到预览图只下一张图。
          var doc = null;
          if (el.matches && el.matches('.document, .media-document, .File')) doc = el;
          else doc = el.querySelector('.document, .media-document, .File');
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
          if (Date.now() - S.lastClick < 3000) return out('opening');
          S.lastClick = Date.now();
          S.clicks++;
          try { target.scrollIntoView({block: 'center'}); } catch (e) {}
          ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'].forEach(function(type){
            try {
              target.dispatchEvent(new MouseEvent(type, {bubbles: true, cancelable: true, view: window}));
            } catch (e) {}
          });
          if (doc) {
            // 只点一次：重复点会反复触发官方下载；之后等 bridge 回传文件，
            // 可预览的文件（PDF/视频文件）若打开查看器，上面查看器分支接手
            S.docClicked = true;
            return out('downloading', 'document');
          }
          return out('opening');
        })()
        """#
    }
}
