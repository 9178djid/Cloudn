// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import Observation
import UIKit

/// Telegram 消息链接后台直下：粘贴 t.me/<频道>/<消息编号> 后不打开 Telegram 页面，
/// 用隐藏的 WKWebView（复用 SnifferBrowser 的网页版会话、脚本注入与定位逻辑）
/// 在应用内自动完成「定位消息 → 点开媒体 → 触发脚本下载 → 分片回传进下载列表」。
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

        let browser = SnifferBrowser(url: url)
        self.browser = browser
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
            _ = try await downloads.importLocalFile(file, name: name, source: "Telegram", page: url)
            self?.finish(success: "\(name) 已存到下载")
        }
        browser.onTelegramEvent = { [weak self] message, isError in
            guard let self, !self.finished else { return }
            if isError {
                self.finish(failure: message, url: url)
            } else if self.running {
                self.status = message
            }
        }
        pollTask = Task { [weak self] in await self?.poll(url: url) }
    }

    func cancel() {
        guard running else { return }
        finish(success: nil)
        show?("已取消 Telegram 下载", false)
        show = nil
    }

    func dismissFailure() { failure = nil }

    // MARK: 轮询驱动页面内自动流程

    private func poll(url: String) async {
        guard let browser, let mid = browser.telegramMessageID else {
            finish(failure: "链接里没有消息编号", url: url)
            return
        }
        let started = Date()
        var chatReadyAt: Date?
        var openingSince: Date?
        var loginSince: Date?
        var nomediaPolls = 0
        var lastActivity = Date()
        var lastProgress = ""
        while !finished, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !finished, let browser = self.browser else { return }
            // 绝对上限 20 分钟：大文件分段下载也够了，超时明确失败不无限等
            if Date().timeIntervalSince(started) > 20 * 60 {
                finish(failure: "下载超时（20 分钟未完成）", url: url)
                return
            }
            let raw = try? await browser.webView.evaluateJavaScript(Self.autoStepScript(mid: mid)) as? String
            guard let raw, let data = raw.data(using: .utf8),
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
            case "login":
                // 会话恢复前登录表单可能一闪而过：连续 15 秒仍是登录页才判定未登录
                if loginSince == nil { loginSince = Date() }
                status = "正在确认登录状态…"
                if let since = loginSince, Date().timeIntervalSince(since) > 15 {
                    finish(failure: "Telegram 网页版未登录，请先打开页面登录一次", url: url)
                    return
                }
            case "loading":
                loginSince = nil
                status = "正在打开 Telegram 网页版（后台）…"
                if Date().timeIntervalSince(started) > 90 {
                    finish(failure: "Telegram 网页版加载超时，请确认代理已开", url: url)
                    return
                }
            case "locating":
                loginSince = nil
                if chatReadyAt == nil { chatReadyAt = Date() }
                status = browser.telegramStatus ?? "正在定位消息 #\(mid)…"
                // 120 秒：bridge 定位重试到约 45 秒，之后 autoStep 还会补触发
                // 两轮内部链接导航（隐藏页虚拟列表加载慢时多给机会）。
                // 文案不武断判「已被删除」：定位不到多半是页面没加载到那条
                if let ready = chatReadyAt, Date().timeIntervalSince(ready) > 120 {
                    finish(failure: "定位超时，没找到消息 #\(mid)（页面可能没加载到这条，不一定是被删除）", url: url)
                    return
                }
            case "opening":
                loginSince = nil
                // 打开阶段单独计时：旧版从定位开始算 120 秒，定位耗时久时
                // 打开媒体只剩零头就被误杀
                if openingSince == nil { openingSince = Date() }
                status = "正在打开媒体…"
                if let since = openingSince, Date().timeIntervalSince(since) > 120 {
                    finish(failure: "媒体打开超时", url: url)
                    return
                }
            case "nomedia":
                nomediaPolls += 1
                status = "正在确认消息内容…"
                if nomediaPolls >= 10 {
                    finish(failure: "这条消息里没有可下载的图片/视频/文件", url: url)
                    return
                }
            case "downloading":
                loginSince = nil
                status = browser.telegramStatus ?? "正在下载…"
                if Date().timeIntervalSince(lastActivity) > 180 {
                    finish(failure: "下载长时间无进度，已停止", url: url)
                    return
                }
            case "error":
                finish(failure: "自动下载失败（\(detail.isEmpty ? "页面无可用下载路径" : detail)）", url: url)
                return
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

    /// 页面内自动流程（每秒调用一次，幂等）：定位气泡 → 点开媒体 → 查看器就绪后
    /// 直接调脚本的 downloadCurrentWebKMedia（不依赖下载按钮是否可见/可点，
    /// 这正是 v1.4.11 顶栏按钮没出现时手动路径走不通的原因）。
    /// 相册组只下链接指向的那条消息的媒体（组内其他条是各自的消息编号）。
    private static func autoStepScript(mid: String) -> String {
        // mid 只来自链接路径且已校验为纯数字，仍按不可信输入只拼数字部分
        let safeMid = mid.filter(\.isNumber)
        return #"""
        (function(){
          var mid = '\#(safeMid)';
          var S = window.__cloudnAuto || (window.__cloudnAuto = {clicks: 0, lastClick: 0, triggered: false, locatingSince: 0, lastIm: 0});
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
            if (S.triggered) return out('downloading', panelText);
            var media = viewer.querySelector('video, img.thumbnail, .MediaViewerContent img');
            var src = media && (media.currentSrc || media.src ||
              (media.querySelector && media.querySelector('source') && media.querySelector('source').src));
            if (!src) return out('opening');
            S.triggered = true;
            if (typeof window.__cloudnTelDownloadCurrent === 'function') {
              window.__cloudnTelDownloadCurrent();
              return out('downloading', 'script');
            }
            var btn = viewer.querySelector('button.tel-download');
            if (btn) { btn.click(); return out('downloading', 'button'); }
            if (typeof window.__cloudnSaveURL === 'function') {
              window.__cloudnSaveURL(src, '');
              return out('downloading', 'bridge');
            }
            S.triggered = false;
            return out('error', 'no-download-path');
          }
          if (S.triggered) return out('downloading', panelText);
          // WebK 频道/超级群的 data-mid 是内部编码 localMid =
          // 4294967296(0x100000000) + 原始编号，只查原始编号永远找不到
          // 频道气泡（v1.4.12 #527 定位失败根因）；相册条目
          // .grouped-item[data-mid] 同样是编码值。A 版 data-message-id 原始值。
          var localMid = String(4294967296 + Number(mid));
          var el = document.querySelector('[data-mid="' + mid + '"], [data-mid="' + localMid + '"], [data-message-id="' + mid + '"]');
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
            // 并加载周围消息（Swift 侧 120 秒总超时兜底，不无限重试）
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
          var selectors = ['.media-photo', '.media-video', '.media-document', '.document',
                           'video', 'img.thumbnail', '.MessageMedia'];
          var target = null;
          // 相册条目本身可能就是媒体容器：先看 el 自己，再看子元素
          for (var i = 0; i < selectors.length; i++) {
            if (el.matches && el.matches(selectors[i])) { target = el; break; }
            target = el.querySelector(selectors[i]);
            if (target) break;
          }
          if (!target) return out('nomedia');
          // 点了两次查看器还没开（如 GIF 内联播放）：直接把气泡里视频源交给 bridge 保存
          if (S.clicks >= 2) {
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
          return out('opening');
        })()
        """#
    }
}
