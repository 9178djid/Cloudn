// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit
import WebKit

/// 网页里抓到的一条媒体地址
struct SniffedMedia: Identifiable, Equatable {
    enum Kind { case hls, video, audio }
    let id = UUID()
    let url: String
    let kind: Kind
    /// 发现它时所在的页面（下载时作 Referer）
    let page: String
    let title: String
    /// 下载前探测到的大小 / 时长 / 清晰度
    var info: MediaProbeResult?
    var probing = true

    /// 列表里显示的一行说明：清晰度 · 大小 · 时长
    var detail: String {
        guard let info else { return probing ? "正在获取大小…" : "大小未知" }
        var parts: [String] = []
        if info.height > 0 { parts.append("\(info.height)p") }
        if let size = info.size { parts.append((info.estimated ? "约 " : "") + ByteFormat.string(size)) }
        if let d = info.duration { parts.append(Self.clock(d)) }
        return parts.isEmpty ? "大小未知" : parts.joined(separator: " · ")
    }

    var isPreview: Bool { info?.looksLikePreview ?? false }

    /// 排序用：时长优先，其次大小
    var weight: Double { (info?.duration ?? 0) * 1_000_000_000 + Double(info?.size ?? 0) }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return "--:--" }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    var label: String {
        switch kind {
        case .hls: return "m3u8 视频流"
        case .video: return "视频"
        case .audio: return "音频"
        }
    }

    static func classify(_ url: String) -> Kind {
        let lower = url.lowercased()
        let path = (URL(string: url)?.path ?? lower).lowercased()
        if path.hasSuffix(".m3u8") || lower.contains(".m3u8?") || lower.contains("mime_type=application/x-mpegurl") { return .hls }
        for ext in [".mp3", ".m4a", ".aac", ".wav", ".ogg", ".flac", ".opus"] where path.hasSuffix(ext) { return .audio }
        return .video
    }
}

/// 网页嗅探：在应用内打开网页，页面播放 / 请求到的音视频地址都列出来，点一下就能下载。
/// 适合没有专门适配的网站；用 MSE 分段播放（blob: 地址）的网站抓不到完整文件，
/// 但可以「录制视频流」：边播放边把页面喂给播放器的数据存下来。
struct SnifferView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var browser: SnifferBrowser
    /// 正在准备下载的地址（取 Cookie 要等一下）：连点不重复入队
    @State private var enqueuing = Set<String>()

    init(url: String) {
        _browser = State(initialValue: SnifferBrowser(url: url))
    }

    #if DEBUG
    /// 截图模式：用预先放好演示结果的浏览器
    init(browser: SnifferBrowser) {
        _browser = State(initialValue: browser)
    }
    #endif

    var body: some View {
        NavigationStack {
            SnifferWebView(browser: browser)
                .ignoresSafeArea(edges: .bottom)
                .overlay { if let error = browser.loadError { loadErrorCard(error) } }
                .overlay { if browser.telegramMode && browser.telegramBlank && browser.loadError == nil { telegramBlankCard } }
                .overlay(alignment: .top) {
                    if browser.telegramMode && browser.loading && !browser.telegramBlank {
                        HStack(spacing: 8) {
                            Spinner(size: 14)
                            Text("正在打开 Telegram 网页版…").font(.footnote).foregroundStyle(Color.ink2)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.bar, in: Capsule())
                        .padding(.top, 10)
                        // 纯提示不挡点击：查看器右上角三点菜单在它下方区域时也能点
                        .allowsHitTesting(false)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        if browser.telegramMode { telegramBar }
                        if browser.mseDetected || browser.recording { recordBar }
                        bottomBar
                    }
                }
                .navigationTitle(browser.telegramMode ? "Telegram 下载" : (browser.title.isEmpty ? "网页嗅探" : browser.title))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button { browser.retry() } label: { Label("刷新", glyph: .refresh) }
                            if browser.telegramMode {
                                Button { browser.switchTelegramVersion() } label: {
                                    Label(browser.telegramVersionA ? "切换到 K 版" : "切换到 A 版", glyph: .refresh)
                                }
                            }
                            Button {
                                Clipboard.copy(browser.currentURL)
                                app.show("已复制网页地址")
                            } label: { Label("复制网页地址", glyph: .link) }
                            if let url = URL(string: browser.currentURL) {
                                Button { UIApplication.shared.open(url) } label: { Label("在 Safari 中打开", glyph: .share) }
                            }
                        } label: {
                            IconView(.more, size: 20).foregroundStyle(Color.ink)
                        }
                        .accessibilityLabel("更多")
                    }
                }
                .sheet(isPresented: $browser.showingList) { mediaList.presentationDetents([.medium, .large]) }
                .sheet(isPresented: $browser.showingRecorder) { recorderSheet.presentationDetents([.medium, .large]) }
        }
        // 第一次发现媒体时轻提示一下（底部按钮由灰变亮）
        .sensoryFeedback(.success, trigger: browser.medias.isEmpty) { wasEmpty, isEmpty in wasEmpty && !isEmpty }
        .onAppear {
            // Telegram 脚本下载好的文件经这里登记进下载列表（浏览器本身不持有 DownloadStore）
            browser.onTelegramFile = { url, name, externalID in
                // 文件消息已先登记进列表：拉完合并进那条，不另建一条
                if let externalID {
                    _ = try await app.downloads.finishExternal(externalID, file: url, name: name)
                } else {
                    _ = try await app.downloads.importLocalFile(url, name: name, source: "Telegram", page: browser.currentURL)
                }
            }
            browser.onTelegramDocumentBegin = { name, size in
                await app.downloads.beginExternal(name: name, expectedSize: size, source: "Telegram",
                                                  page: browser.currentURL) { [weak browser] in
                    browser?.cancelTelegramPageDownload()
                }
            }
            browser.onTelegramDocumentProgress = { id, received, total in
                app.downloads.updateExternal(id, received: received, total: total)
            }
            browser.onTelegramDocumentSaving = { id in
                app.downloads.markExternalSaving(id)
            }
            browser.onTelegramDocumentFail = { id, message in
                app.downloads.failExternal(id, message: message)
            }
            browser.onTelegramDocumentDiscard = { id in
                app.downloads.removeExternalRecord(id)
            }
            browser.onTelegramEvent = { message, isError in app.show(message, error: isError) }
        }
        // 关掉嗅探页时还在录制：丢弃（正在保存的不受影响），并彻底停掉网页与后台探测
        .onDisappear { browser.shutdown() }
    }

    /// Telegram 模式提示条：状态 / 操作提示 + A/K 版切换
    private var telegramBar: some View {
        HStack(spacing: 10) {
            Text(browser.telegramStatus ?? browser.telegramHint)
                .font(.footnote)
                .foregroundStyle(Color.ink2)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(browser.telegramVersionA ? "K 版" : "A 版") { browser.switchTelegramVersion() }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.clayInk)
                .accessibilityLabel(browser.telegramVersionA ? "切换到 Telegram K 版" : "切换到 Telegram A 版")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// Telegram 页面加载完仍是空白（代理没走通 / webk 在内嵌浏览器里起不来）：
    /// 说明可能原因，给刷新和换 A 版两个出路，不让用户对着白屏猜
    private var telegramBlankCard: some View {
        ZStack {
            Color.paper.ignoresSafeArea()
            VStack(spacing: 14) {
                EmptyStateCard(icon: .warning, title: "Telegram 页面空白",
                               detail: "多半是代理没走通（Telegram 需走代理），或这一版网页在内嵌浏览器里加载失败。确认代理开着后刷新，或换 A 版试试。")
                HStack(spacing: 12) {
                    Button("刷新") { browser.retry() }
                        .buttonStyle(PillButtonStyle(kind: .secondary, height: 42))
                    Button(browser.telegramVersionA ? "换 K 版" : "换 A 版") { browser.switchTelegramVersion() }
                        .buttonStyle(PillButtonStyle(kind: .primary, height: 42))
                }
            }
            .padding(.horizontal, 24)
        }
    }

    /// 网页没打开（断网、地址错误、证书问题）：说明原因并给重试，免得只看到一片空白
    private func loadErrorCard(_ message: String) -> some View {
        ZStack {
            Color.paper.ignoresSafeArea()
            EmptyStateCard(icon: .warning, title: "网页打开失败", detail: message, actionTitle: "重试") { browser.retry() }
                .padding(.horizontal, 24)
        }
    }

    // MARK: 录制 MSE 视频流

    private var recordBar: some View {
        Button { browser.showingRecorder = true } label: {
            HStack(spacing: 8) {
                Image(systemName: browser.recording ? "record.circle.fill" : "record.circle")
                    .foregroundStyle(browser.recording ? Color.red : Color.clayInk)
                if browser.recording {
                    Text("正在录制 · " + ByteFormat.string(browser.recordedBytes))
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(Color.ink)
                } else {
                    Text("检测到 MSE 视频流（可录制）")
                        .font(.subheadline)
                        .foregroundStyle(Color.ink)
                }
                Spacer(minLength: 8)
                Text(browser.recording ? "停止录制" : "录制视频流")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.clayInk)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.bar)
    }

    private var recorderSheet: some View {
        NavigationStack {
            List {
                Section {
                    recorderStatus
                }
                Section {
                    tip("1", "点「开始录制」后回到网页，从头播放到结尾。已播过一段的，先刷新网页，否则开头录不到。")
                    tip("2", "只录网页实际加载的内容，拖动跳过的部分录不到。")
                    tip("3", "可用播放器倍速加快录制，中途尽量别切清晰度。")
                    tip("4", "播完点「停止并保存」，视频会出现在下载列表。单次最多 2 GB。")
                } header: {
                    Text("怎么录")
                } footer: {
                    Text("该网站分段播放（MSE），没有可直接下载的地址，只能边播边录。录制时可关闭此面板。")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { recorderButtons }
            .navigationTitle("录制视频流")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var recorderStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            if browser.savingRecording {
                HStack(spacing: 8) {
                    Spinner(size: 14)
                    Text("正在保存…").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                }
            } else if browser.recording {
                HStack(spacing: 6) {
                    Image(systemName: "record.circle.fill").foregroundStyle(Color.red)
                    Text("已录制 " + ByteFormat.string(browser.recordedBytes))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.ink)
                    if browser.recordedTracks > 0 {
                        Text("· \(browser.recordedTracks) 条轨道").font(.subheadline).foregroundStyle(Color.ink2)
                    }
                }
                if browser.recordCapped {
                    Text("已达到 2 GB 上限，后面的内容不再录制，请停止并保存。")
                        .font(.footnote)
                        .foregroundStyle(Color.clayInk)
                } else if browser.recordedBytes == 0 {
                    Text("还没有数据：请在网页里播放视频。")
                        .font(.footnote)
                        .foregroundStyle(Color.ink2)
                }
            } else {
                Text("检测到 MSE 视频流").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                if !browser.mseSummary.isEmpty {
                    Text(browser.mseSummary).font(.monoSmall).foregroundStyle(Color.ink3).lineLimit(3)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func tip(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(number).font(.figuresSmall).foregroundStyle(Color.clayInk)
            Text(text).font(.subheadline).foregroundStyle(Color.ink)
        }
    }

    private var recorderButtons: some View {
        HStack(spacing: 12) {
            if browser.recording {
                Button("放弃") {
                    browser.cancelRecording()
                    app.show("已放弃录制")
                }
                .buttonStyle(PillButtonStyle(kind: .secondary, height: 44))
                // 宽度放在标签里，胶囊才会撑满（放在按钮外面撑不开）
                Button { saveRecording() } label: { Text("停止并保存").frame(maxWidth: .infinity) }
                    .buttonStyle(PillButtonStyle(kind: .primary, height: 44))
            } else {
                Button {
                    browser.startRecording()
                    browser.showingRecorder = false
                    app.show("开始录制：请在网页里播放视频")
                } label: {
                    Text("开始录制").frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .primary, height: 44))
                .disabled(browser.savingRecording)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func saveRecording() {
        Task {
            // 连点「停止并保存」：第一次已经停下了，后面的不再报「当前没有在录制」
            guard browser.recording else { return }
            do {
                let message = try await browser.stopRecording(into: app.downloads)
                browser.showingRecorder = false
                app.show(message)
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 18) {
            Button { browser.webView.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!browser.canGoBack)
                .accessibilityLabel("后退")
            Button { browser.webView.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!browser.canGoForward)
                .accessibilityLabel("前进")
            Spacer()
            Button { browser.showingList = true } label: {
                HStack(spacing: 6) {
                    if browser.loading { Spinner(size: 14) }
                    Text(browser.medias.isEmpty ? (browser.loading ? "正在查找视频…" : "播放后自动抓取") : "发现 \(browser.medias.count) 个媒体")
                }
            }
            .buttonStyle(PillButtonStyle(kind: browser.medias.isEmpty ? .secondary : .primary, height: 36))
            .disabled(browser.medias.isEmpty)
        }
        .font(.body.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var mediaList: some View {
        let sorted = browser.medias.sorted { $0.weight > $1.weight }
        let main = sorted.filter { !$0.isPreview }
        let previews = sorted.filter { $0.isPreview }
        return NavigationStack {
            List {
                Section {
                    // 最长的那条通常是正片：标「推荐」
                    ForEach(main) { mediaRow($0, recommended: sorted.count > 1 && $0.id == main.first?.id) }
                } footer: {
                    Text("按时长排序，最长的通常是正片。没找到就先在网页里点播放。")
                }
                if !previews.isEmpty {
                    Section {
                        ForEach(previews) { mediaRow($0, recommended: false) }
                    } header: {
                        Text("可能是预览片段或广告")
                    } footer: {
                        Text("不到 30 秒或很小的视频，多半是预览或广告。")
                    }
                }
            }
            .navigationTitle("发现的媒体")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// 一条媒体：点整行或行尾的下载键加入下载；加入后行尾显示进度 / 已下载，面板不收起，还能接着下别的
    private func mediaRow(_ media: SniffedMedia, recommended: Bool) -> some View {
        HStack(spacing: 10) {
            Button { download(media) } label: {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 3) {
                        // 名称和「推荐」一行，规格单独一行：各行对齐，规格不会被标签挤得折行
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(media.label).font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                            if recommended {
                                Text("推荐")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.clayInk)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.claySoft, in: Capsule())
                            }
                        }
                        Text(media.detail).font(.figuresSmall).foregroundStyle(media.isPreview ? Color.ink3 : Color.clayInk)
                        Text(media.url).font(.monoSmall).foregroundStyle(Color.ink3).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            DownloadStateControl(item: app.downloads.itemsByURL[media.url],
                                 busy: enqueuing.contains(media.url)) { download(media) }
        }
        .contextMenu {
            Button {
                Clipboard.copy(media.url)
                app.show("已复制地址")
            } label: { Label("复制地址", glyph: .link) }
        }
    }

    private func download(_ media: SniffedMedia) {
        if app.downloads.items.contains(where: { $0.request.url == media.url && $0.status != .failed }) {
            app.show("已在下载列表中")
            return
        }
        guard enqueuing.insert(media.url).inserted else { return }
        Task {
            defer { enqueuing.remove(media.url) }
            let headers = await browser.headers(for: media)
            let base = FileNames.base(media.title, fallback: URL(string: media.page)?.host ?? "video")
            let request: DownloadRequest
            switch media.kind {
            case .hls:
                request = DownloadRequest(url: media.url, headers: headers, fileName: base + ".mp4", kind: .hls, source: "网页嗅探")
            case .video, .audio:
                let ext = URL(string: media.url)?.pathExtension.lowercased() ?? ""
                let fallback = media.kind == .audio ? "m4a" : "mp4"
                let name = base + "." + (ext.isEmpty || ext.count > 5 ? fallback : ext)
                request = DownloadRequest(url: media.url, headers: headers, fileName: name, kind: .file, source: "网页嗅探")
            }
            app.downloads.enqueue(request)
            app.show("已加入下载")
        }
    }
}

/// Telegram stream 分段下载的断点续传存储（借鉴 tdl-next 的 chunk
/// bitmap 思路，只借设计）：已下分段 bitmap + .part 文件持久化在
/// Application Support，中断/失败/取消保留、重试只补缺段；完成清理，
/// 用户删任务时清（DownloadStore.remove），另有保留策略兜底：
/// 超过 7 天没更新的删，续传文件总占用超 2GB 时按最旧先删。
/// 文件标识 = 文件名 + 总大小 + 段大小（stream 地址带 fileReference
/// 会轮换，不能当标识；同名同大小的不同文件极罕见，校验三者一致
/// 才续，任一对不上当新文件从头下）。
enum TelegramResumeStore {
    struct Entry: Codable {
        var name: String
        var total: Int64
        var part: Int64
        /// 每段一位：true = 该段已完整写进 .part 文件
        var bitmap: [Bool]
        var updatedAt: Date
        var segmentCount: Int { bitmap.count }
        func segmentLength(_ index: Int) -> Int64 {
            min(part, total - Int64(index) * part)
        }
        var doneBytes: Int64 {
            bitmap.enumerated().reduce(0) { $0 + ($1.element ? segmentLength($1.offset) : 0) }
        }
        var isComplete: Bool { !bitmap.isEmpty && bitmap.allSatisfy { $0 } }
    }

    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("cloudn-telegram-resume", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 文件名不可信且可能很长：双路 FNV-1a 哈希做键（不同种子，
    /// 碰撞概率可忽略），元数据里再校验原名/总大小/段大小
    private static func key(name: String, total: Int64, part: Int64) -> String {
        var hashA: UInt64 = 0xcbf29ce484222325
        var hashB: UInt64 = 0x84222325cbf29ce4
        for byte in "\(name)|\(total)|\(part)".utf8 {
            hashA ^= UInt64(byte)
            hashA = hashA &* 0x100000001b3
            hashB = (hashB ^ UInt64(byte)) &* 0x100000001b3
            hashB ^= hashB >> 29
        }
        return String(hashA, radix: 16) + "-" + String(hashB, radix: 16)
    }

    private static func metaURL(_ key: String) -> URL {
        directory.appendingPathComponent(key + ".json")
    }

    private static func partURL(_ key: String) -> URL {
        directory.appendingPathComponent(key + ".part")
    }

    /// 查已有续传：校验文件名/总大小/段大小/段数与 .part 文件都在，
    /// 任一对不上就清掉当新文件。顺带执行保留策略清理。
    static func load(name: String, total: Int64, part: Int64) -> Entry? {
        prune(except: key(name: name, total: total, part: part))
        guard total > 0, part > 0 else { return nil }
        let k = key(name: name, total: total, part: part)
        guard let data = try? Data(contentsOf: metaURL(k)),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.name == name, entry.total == total, entry.part == part,
              entry.bitmap.count == Int((total + part - 1) / part),
              FileManager.default.fileExists(atPath: partURL(k).path)
        else {
            clear(key: k)
            return nil
        }
        return entry
    }

    /// 开一轮续传传输：有旧记录就复用 .part 文件与 bitmap，
    /// 没有就新建空 bitmap。返回条目与 .part 文件地址。
    static func begin(name: String, total: Int64, part: Int64) -> (entry: Entry, file: URL)? {
        guard total > 0, part > 0 else { return nil }
        let k = key(name: name, total: total, part: part)
        if let entry = load(name: name, total: total, part: part) {
            return (entry, partURL(k))
        }
        let count = Int((total + part - 1) / part)
        let entry = Entry(name: name, total: total, part: part,
                          bitmap: [Bool](repeating: false, count: count), updatedAt: Date())
        let file = partURL(k)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { return nil }
        save(entry)
        return (entry, file)
    }

    static func save(_ entry: Entry) {
        var entry = entry
        entry.updatedAt = Date()
        let k = key(name: entry.name, total: entry.total, part: entry.part)
        if let data = try? JSONEncoder().encode(entry) {
            try? data.write(to: metaURL(k), options: .atomic)
        }
    }

    /// 完成/删任务时清：元数据与 .part 一起删（完成时 .part 已被
    /// 移入下载目录，删不到也不报错）
    static func clear(name: String, total: Int64, part: Int64) {
        clear(key: key(name: name, total: total, part: part))
    }

    /// 只知道文件名时清（删任务：列表记录里没有段大小，总大小可能为 0）：
    /// 扫元数据按原名匹配删除
    static func clear(name: String) {
        for (k, entry) in allEntries() where entry.name == name {
            clear(key: k)
        }
    }

    private static func clear(key k: String) {
        try? FileManager.default.removeItem(at: metaURL(k))
        try? FileManager.default.removeItem(at: partURL(k))
    }

    private static func allEntries() -> [(key: String, entry: Entry)] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data)
            else { return nil }
            return (url.deletingPathExtension().lastPathComponent, entry)
        }
    }

    /// 保留策略：7 天没更新的删；.part 总占用超 2GB 按最旧先删。
    /// except 是本轮要用的那条，不参与清理。
    private static func prune(except keep: String) {
        let entries = allEntries().sorted { $0.entry.updatedAt < $1.entry.updatedAt }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        var totalBytes: Int64 = 0
        var alive: [(key: String, entry: Entry, bytes: Int64)] = []
        for (k, entry) in entries {
            let attrs = try? FileManager.default.attributesOfItem(atPath: partURL(k).path)
            let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            if k != keep, entry.updatedAt < cutoff {
                clear(key: k)
            } else {
                totalBytes += bytes
                alive.append((k, entry, bytes))
            }
        }
        for item in alive where totalBytes > 2 * 1024 * 1024 * 1024 {
            // 本轮的与近 1 小时还在写的（另一条并发下载）不删
            if item.key == keep || item.entry.updatedAt > Date().addingTimeInterval(-3600) { continue }
            clear(key: item.key)
            totalBytes -= item.bytes
        }
    }
}

/// 浏览器状态 + WKWebView（页面脚本把发现的媒体地址发回来）
@MainActor
@Observable
final class SnifferBrowser: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKDownloadDelegate {
    @ObservationIgnored let webView: WKWebView
    private(set) var medias: [SniffedMedia] = []
    private(set) var title = ""
    private(set) var currentURL: String
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var loading = false
    /// 页面没能打开时的原因（显示出错卡片）；开始新的导航时清掉
    private(set) var loadError: String?
    /// 有没有页面成功显示过：之后的导航失败（点了坏链接）不盖住已显示的页面
    @ObservationIgnored private var committed = false
    var showingList = false
    @ObservationIgnored private var seen = Set<String>()
    /// 等待探测的媒体与正在探测的数量：页面一下子请求几十个地址时，同时最多探测 maxProbes 个
    @ObservationIgnored private var probeQueue: [SniffedMedia] = []
    @ObservationIgnored private var activeProbes = 0
    @ObservationIgnored private var probeTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sourceScanTask: Task<Void, Never>?
    @ObservationIgnored private var isShutDown = false
    private static let maxProbes = 4

    // MARK: Telegram 模式
    /// 链接是 t.me / telegram.me / web.telegram.org 时进入：打开 Telegram 网页版并注入下载脚本，
    /// 而不是打开抓不到大文件的 t.me 预览页
    let telegramMode: Bool
    /// 当前用的是 A 版（/a/）还是 K 版（/k/）
    private(set) var telegramVersionA: Bool
    /// 页面加载完仍空白（白屏检测命中）
    private(set) var telegramBlank = false
    /// 底部提示条的动态状态（保存进度 / 结果），为空时显示操作提示
    private(set) var telegramStatus: String?
    /// 原链接指向的会话（公开频道名 / 私密频道数字 ID），直达网页版对应会话
    @ObservationIgnored private let telegramPeer: TelegramPeer?
    /// 原链接里的消息编号：页面登录后注入原 t.me 链接锚点触发网页版内部链接处理，定位到这条
    /// 后台直下要按编号在页面里找气泡，故不设 private
    @ObservationIgnored let telegramMessageID: String?
    /// 原 t.me 消息链接（规范形式）：注入页面点击，WebK 走 InternalLinkProcessor 的
    /// processMessageLink / PRIVATE_POST，Web A 走 deepLinkParser，都带消息编号导航
    @ObservationIgnored private let telegramMessageURL: String?
    /// 脚本下载好的临时文件交给界面登记进下载列表；抛错视为保存失败。
    /// 第三个参数非空表示文件消息已先登记为进行中任务，拉完合并进那条
    @ObservationIgnored var onTelegramFile: (@MainActor (URL, String, UUID?) async throws -> Void)?
    @ObservationIgnored var onTelegramEvent: (@MainActor (String, Bool) -> Void)?
    /// 文件消息下载开始/进度/失败：owner 据此在下载列表登记进行中任务、
    /// 回报字节进度、标失败。begin 返回任务 id（nil 表示没登记上）
    @ObservationIgnored var onTelegramDocumentBegin: (@MainActor (String, Int64) async -> UUID?)?
    @ObservationIgnored var onTelegramDocumentProgress: (@MainActor (UUID, Int64, Int64) -> Void)?
    /// 保存中明确信号（气泡 downloaded / blob 回传开始）：列表任务进保存中，
    /// 不由进度数值推断（v1.4.23 首报满格误进保存中）
    @ObservationIgnored var onTelegramDocumentSaving: (@MainActor (UUID) -> Void)?
    @ObservationIgnored var onTelegramDocumentFail: (@MainActor (UUID, String) -> Void)?
    /// 取消时登记还没回来、迟到登记的任务直接移除记录（不留进行中僵尸）
    @ObservationIgnored var onTelegramDocumentDiscard: (@MainActor (UUID) -> Void)?
    /// 会话代次：取消/失败后递增，迟到的登记结果按代次判废并清理
    @ObservationIgnored private var telegramDocumentGeneration = 0
    /// 当前文件消息已登记的列表任务（同一时间只跟一条，和页面拉取一致）
    @ObservationIgnored private(set) var telegramDocumentID: UUID?
    @ObservationIgnored private var telegramDocumentName = ""
    @ObservationIgnored private var telegramDocumentBeginTask: Task<UUID?, Never>?
    @ObservationIgnored private var telegramDocumentPendingProgress: (received: Int64, total: Int64)?
    /// 当前文件已拉到的字节（只涨不退）：拉满后气泡观察结束是保存中、
    /// 不是中断，fail 要先过这一关（v1.4.22 拉满 288MB 被误标失败）
    @ObservationIgnored private var telegramDocumentReceived: Int64 = 0
    @ObservationIgnored private var telegramDocumentTotal: Int64 = 0
    /// blob 分片回传已开始（bridge start 到达）：保存中，观察结束不判失败
    @ObservationIgnored private var telegramDocumentSaving = false
    /// blob 回传进度回报节流（分片很密，不逐片刷列表）
    @ObservationIgnored private var telegramDocumentLastBridgeReport = Date.distantPast
    /// 拉满/保存中却迟迟没落盘的宽限看门狗：超时才真标失败，不留僵尸
    @ObservationIgnored private var telegramDocumentGraceTask: Task<Void, Never>?
    @ObservationIgnored private var telegramBlankTask: Task<Void, Never>?
    /// 程序缓存自愈已尝试次数：本会话最多两次，防循环；不设跨会话冷却，
    /// 免得第一次因没开代理失败后一小时内再也不恢复
    @ObservationIgnored private var telegramCacheHealAttempts = 0
    /// 正在经 JS bridge 回传的文件：编号 → 临时文件
    @ObservationIgnored private var telegramTransfers: [String: TelegramTransfer] = [:]
    /// 原生 WKDownload 兜底接住的下载：JS bridge 没拦到的官方保存
    /// （blob+a[download] 之外的路径）走这里落盘进下载列表
    @ObservationIgnored private var nativeDownloads: [ObjectIdentifier: (url: URL, name: String)] = [:]

    var telegramHint: String {
        let message = telegramMessageID.map { "，正在定位消息 #\($0)（没定位到就在频道里找这条）" } ?? ""
        if case .username(let name) = telegramPeer {
            return "已直达频道 @\(name)\(message)，点开图片/视频，点页面里的下载按钮即可保存；未登录请先登录"
        }
        if telegramPeer != nil {
            return "已直达该频道\(message)，点开图片/视频，点页面里的下载按钮即可保存；未登录请先登录"
        }
        return "登录后进频道点开图片/视频，点页面里的下载按钮即可保存"
    }

    /// 链接指向的会话。网页版 hash 格式：公开频道 K/A 版都是 #@username；
    /// 私密频道 K 版 #-<id>（不带 100 前缀），A 版 #-100<id>
    enum TelegramPeer {
        case username(String)
        case privateID(String)

        func hash(versionA: Bool) -> String {
            switch self {
            case .username(let name): return "#@\(name)"
            case .privateID(let id): return versionA ? "#-100\(id)" : "#-\(id)"
            }
        }
    }

    /// 「我的」页 Telegram 行的登录标记：网页版页面确认已登录时写入，只存布尔、不读凭据
    static let telegramLoggedInKey = "cloudn.telegramLoggedIn"

    private struct TelegramTransfer {
        let url: URL
        let name: String
        let expectedSize: Int64
        var handle: FileHandle?
        var received: Int64 = 0
        var nextSeq = 0
        /// stream 分段续传（v1.4.26）：非空时 url 是续传 .part 文件，
        /// 已下分段 bitmap 持久化在原生侧，中断/失败/取消保留，
        /// 重试只补没下的段。resumedBytes 是开局已下量（进度含它、
        /// 不倒退）；segmentBytes 跟踪本轮每段已写字节，写满一段
        /// 才把 bitmap 那一位落盘（半段不算，下次重拉整段）
        var resume: TelegramResumeStore.Entry?
        var resumedBytes: Int64 = 0
        var segmentBytes: [Int: Int64] = [:]
    }

    /// 页面里出现过的 MSE 轨道：SourceBuffer 编号 → MIME
    private(set) var mseTracks: [String: String] = [:]
    private(set) var recording = false
    private(set) var savingRecording = false
    private(set) var recordedBytes: Int64 = 0
    private(set) var recordedTracks = 0
    private(set) var recordCapped = false
    var showingRecorder = false
    @ObservationIgnored private var recorder: MSERecorder?
    /// 每次开始录制加一；页面脚本只在编号非 0 时回传数据
    @ObservationIgnored private var recordSession = 0
    /// 每个 SourceBuffer 所在的框架（开始 / 停止录制要通知到 iframe 里）
    @ObservationIgnored private var mseFrames: [String: WKFrameInfo] = [:]
    @ObservationIgnored private var recordPage = ""

    var mseDetected: Bool { !mseTracks.isEmpty }

    /// 检测到的轨道格式（去掉 codecs 参数、去重）
    var mseSummary: String {
        var kinds: [String] = []
        for mime in mseTracks.values {
            let base = mime.split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? mime
            let name = base.isEmpty ? "未知格式" : base
            if !kinds.contains(name) { kinds.append(name) }
        }
        return kinds.sorted().joined(separator: "、")
    }

    init(url: String) {
        let telegram = Self.telegramEntry(for: url)
        telegramMode = telegram != nil
        telegramVersionA = telegram?.versionA ?? false
        telegramPeer = telegram?.peer
        telegramMessageID = telegram?.messageID
        telegramMessageURL = telegram?.messageURL
        currentURL = telegram?.entry ?? url
        let config = WKWebViewConfiguration()
        // 用默认数据存储：在这里登录过的网站下次还在，下载时也能带上它的 Cookie
        config.websiteDataStore = .default()
        config.websiteDataStore.useAppProxy()
        config.allowsInlineMediaPlayback = true
        // Telegram 网页版保持移动版 Safari UA：webk/webz 在 iPhone Safari 上本就是移动布局，
        // 换桌面 UA 只会让登录二维码页变成桌面宽版、在手机上更难用；白屏更可能出在代理或页面脚本冲突
        config.applicationNameForUserAgent = "Version/\(LoginWebView.safariVersion) Mobile/15E148 Safari/604.1"
        let controller = WKUserContentController()
        if telegramMode {
            // Telegram 模式不注入通用嗅探 / MSE 脚本：它们定时扫描整页 DOM、钩 fetch，
            // 对 webk 这种大型单页应用是负担，也可能干扰它启动；媒体下载由专用脚本负责
            if let script = Self.telegramScript(messageURL: telegramMessageURL) {
                controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
            }
        } else {
            controller.addUserScript(WKUserScript(source: Self.sniffScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            controller.addUserScript(WKUserScript(source: Self.mseScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        config.userContentController = controller
        webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        super.init()
        controller.add(WeakMessageHandler(self), name: "cloudnSniff")
        controller.add(WeakMessageHandler(self), name: "cloudnMSE")
        controller.add(WeakMessageHandler(self), name: "cloudnTGDownload")
        webView.navigationDelegate = self
        if let target = URL(string: currentURL) { webView.load(URLRequest(url: target)) }
        if !telegramMode {
            sourceScanTask = Task { [weak self] in await self?.scanSource(url) }
        }
    }

    /// Telegram 链接识别：t.me / telegram.me 的消息链接预览页对大文件只给封面，
    /// 改开网页版并直达对应会话（公开 #@username、私密 #-id / #-100id）；默认 K 版，
    /// 用户粘的已是 /a/ 就保留 A 版。邀请链接无法直达，只开网页版首页。
    /// 带消息编号时另外给出规范 t.me 消息链接：页面登录后注入锚点点击，
    /// 让网页版自己的内部链接处理导航到那条消息（不编造 hash 格式）
    private static func telegramEntry(for raw: String)
        -> (entry: String, versionA: Bool, peer: TelegramPeer?, messageID: String?, messageURL: String?)? {
        guard let url = URL(string: raw), let host = url.host?.lowercased() else { return nil }
        func entry(versionA: Bool, peer: TelegramPeer?) -> String {
            "https://web.telegram.org/\(versionA ? "a" : "k")/" + (peer?.hash(versionA: versionA) ?? "")
        }
        switch host {
        case "t.me", "telegram.me", "www.t.me":
            let parts = url.pathComponents.filter { $0 != "/" }
            guard let first = parts.first else { return (entry(versionA: false, peer: nil), false, nil, nil, nil) }
            let lower = first.lowercased()
            if lower == "c", parts.count >= 2, parts[1].allSatisfy(\.isNumber) {
                // 私密频道/群组 t.me/c/<id>[/<msgId>]
                let peer = TelegramPeer.privateID(parts[1])
                let messageID = parts.count >= 3 && parts[2].allSatisfy(\.isNumber) ? parts[2] : nil
                let messageURL = messageID.map { "https://t.me/c/\(parts[1])/\($0)" }
                return (entry(versionA: false, peer: peer), false, peer, messageID, messageURL)
            }
            if lower == "s", parts.count >= 2 {
                // 公开预览 t.me/s/<username>[/<msgId>]
                let peer = TelegramPeer.username(parts[1])
                let messageID = parts.count >= 3 && parts[2].allSatisfy(\.isNumber) ? parts[2] : nil
                let messageURL = messageID.map { "https://t.me/\(parts[1])/\($0)" }
                return (entry(versionA: false, peer: peer), false, peer, messageID, messageURL)
            }
            // joinchat / +邀请码 / 贴纸包等不是会话名，只开首页
            let reserved = ["joinchat", "addstickers", "addemoji", "addtheme", "proxy", "share", "iv", "auth"]
            if reserved.contains(lower) || first.hasPrefix("+") {
                return (entry(versionA: false, peer: nil), false, nil, nil, nil)
            }
            let peer = TelegramPeer.username(first)
            let messageID = parts.count >= 2 && parts[1].allSatisfy(\.isNumber) ? parts[1] : nil
            let messageURL = messageID.map { "https://t.me/\(first)/\($0)" }
            return (entry(versionA: false, peer: peer), false, peer, messageID, messageURL)
        case "web.telegram.org", "webk.telegram.org", "webz.telegram.org":
            let versionA = host == "webz.telegram.org" || url.path.hasPrefix("/a")
            // 已是网页版链接：保留其 hash 指向的会话（#@username / #-id），切换版本时按格式转换
            var peer: TelegramPeer?
            if let fragment = url.fragment, !fragment.isEmpty {
                if fragment.hasPrefix("@") {
                    peer = .username(String(fragment.dropFirst()))
                } else if fragment.hasPrefix("-") {
                    var id = String(fragment.dropFirst())
                    if versionA, id.hasPrefix("100") { id = String(id.dropFirst(3)) }
                    if !id.isEmpty, id.allSatisfy(\.isNumber) { peer = .privateID(id) }
                }
            }
            return (entry(versionA: versionA, peer: peer), versionA, peer, nil, nil)
        default:
            return nil
        }
    }

    /// 是否带消息编号的 Telegram 链接（后台直下入口）；纯频道/邀请链接返回 false，走打开页面浏览
    static func isTelegramMessageLink(_ raw: String) -> Bool {
        telegramEntry(for: raw)?.messageID != nil
    }

    /// 在 K / A 两版之间切换（某一版白屏或下载按钮不出现时换另一版）
    func switchTelegramVersion() {
        guard telegramMode else { return }
        // 换版本等于换页面：未回传完的文件作废，白屏检测重新计时
        telegramBlankTask?.cancel()
        for transfer in telegramTransfers.values {
            try? transfer.handle?.close()
            // 续传 .part 保留（重试补缺段），只删 blob 整包临时文件
            if transfer.resume == nil {
                try? FileManager.default.removeItem(at: transfer.url)
            }
        }
        telegramTransfers = [:]
        failTelegramDocument("下载已中断（切换了网页版版本），请重新点文件下载", force: true)
        telegramVersionA.toggle()
        telegramBlank = false
        telegramStatus = nil
        // 切换版本保留直达的会话（私密频道 hash 格式两版不同，peer.hash 已按版本生成）
        let target = "https://web.telegram.org/\(telegramVersionA ? "a" : "k")/"
            + (telegramPeer?.hash(versionA: telegramVersionA) ?? "")
        currentURL = target
        if let url = URL(string: target) { webView.load(URLRequest(url: url)) }
    }

    /// 页面源码里直接写着的音视频地址（og:video、<video> 标签、脚本里的 .m3u8 / .mp4）：和页面加载同时进行，
    /// 找到的不用等播放就先列出来；找不到、不是网页或请求失败都不影响页面里的嗅探
    private func scanSource(_ url: String) async {
        guard let r = try? await HTTPClient.fetchPrefixResponse(url, headers: [("User-Agent", VideoHTTP.uaIPhone)], limit: 1_500_000, timeout: 15),
              r.isSuccess, (r.header("Content-Type") ?? "text/html").lowercased().contains("html") else { return }
        let scan = PageMediaScanner.scan(html: String(decoding: r.data, as: UTF8.self), baseURL: url)
        guard !scan.urls.isEmpty else { return }
        Log.info("网页嗅探：页面源码里找到 \(scan.urls.count) 个媒体地址")
        for media in scan.urls { add(url: media, page: url, title: scan.title) }
    }

    /// 下载时的请求头：页面 UA、页面地址作 Referer、该站点的 Cookie
    func headers(for media: SniffedMedia) async -> [String: String] {
        var headers = ["Referer": media.page]
        if let ua = try? await webView.evaluateJavaScript("navigator.userAgent") as? String { headers["User-Agent"] = ua }
        if let host = URL(string: media.url)?.host?.lowercased() {
            let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            let matched = cookies.filter { cookie in
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host == domain || host.hasSuffix("." + domain)
            }
            if !matched.isEmpty { headers["Cookie"] = matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") }
        }
        return headers
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "cloudnTGDownload" {
            if let body = message.body as? [String: Any] {
                if body["type"] as? String == "login" {
                    UserDefaults.standard.set(true, forKey: Self.telegramLoggedInKey)
                } else if body["type"] as? String == "locate" {
                    // 消息定位结果只更新底部状态条，不弹 toast 打扰
                    telegramStatus = body["message"] as? String
                } else if body["type"] as? String == "resume-query" {
                    // stream 分段续传：JS 探到总大小后问已下分段 bitmap，
                    // 原生经 evaluateJavaScript 回调（消息通道是单向的）。
                    // 查不到/校验不过回空串，JS 当新文件从头下
                    let queryID = (body["queryId"] as? String ?? "")
                        .filter { $0.isLetter || $0.isNumber }
                    let name = Self.sanitizedFileName(body["name"] as? String ?? "")
                    let total = (body["total"] as? NSNumber)?.int64Value ?? 0
                    let part = (body["part"] as? NSNumber)?.int64Value ?? 0
                    var bits = ""
                    if let entry = TelegramResumeStore.load(name: name, total: total, part: part) {
                        bits = entry.bitmap.map { $0 ? "1" : "0" }.joined()
                    }
                    webView.evaluateJavaScript(
                        "window.__cloudnResumeReply && window.__cloudnResumeReply('\(queryID)','\(bits)')",
                        completionHandler: nil)
                } else if body["type"] as? String == "document-start" {
                    // 手动页点文件 / stream 保存开始：先在下载列表登记进行中任务
                    let name = Self.sanitizedFileName(body["name"] as? String ?? "")
                    let parsed = Self.parseByteText(body["sizeText"] as? String ?? "")
                    let size = (body["size"] as? NSNumber)?.int64Value ?? parsed.total
                    beginTelegramDocument(name: name, size: size)
                    if parsed.received > 0 { updateTelegramDocument(received: parsed.received, total: parsed.total) }
                } else if body["type"] as? String == "document-progress" {
                    let received = (body["received"] as? NSNumber)?.int64Value ?? 0
                    let total = (body["total"] as? NSNumber)?.int64Value ?? 0
                    updateTelegramDocument(received: received, total: total)
                } else if body["type"] as? String == "document-progress-text" {
                    let parsed = Self.parseByteText(body["text"] as? String ?? "")
                    if parsed.total > 0 || parsed.received > 0 {
                        updateTelegramDocument(received: parsed.received, total: parsed.total)
                    }
                } else if body["type"] as? String == "document-stopped" {
                    // 气泡停止 downloading：没拉满多半是页面里取消/中断；
                    // 已拉满（downloaded 或进度到总量）是进入保存，宽限等
                    // blob 分片回传落盘，不判中断（v1.4.22 误标失败根因：
                    // downloading 类先消失、downloaded 还没挂上就被判停）
                    if ((body["downloaded"] as? NSNumber)?.boolValue ?? false) {
                        // downloaded 是保存中明确信号，但不把已下量填满：
                        // 气泡可能带着上次下载的缓存状态，刚开始就报
                        // downloaded（v1.4.23 288/288 保存中根因之一）。
                        // 已下量保持真实进度，保存进度由 blob 回传回报；
                        // JS 侧已要求先见过 downloading 才报这一条。
                        markTelegramDocumentSaving()
                        telegramStatus = "已拉取完成，正在保存 \(telegramDocumentName)…"
                    } else {
                        failTelegramDocument("下载已中断（页面里取消或连接断开），请重新点文件下载")
                    }
                } else if body["type"] as? String == "document-cancelled" {
                    // 列表里取消已移除记录：只清会话，不再标失败
                    clearTelegramDocumentSession()
                } else if body["type"] as? String == "document-idle" {
                    // 点的是已缓存文件（气泡一开始就 downloaded、始终没
                    // 进入 downloading）：多半是打开预览、没有真下载，
                    // 登记的占位任务静默移除，不标失败、不留满格记录。
                    // 但已进保存中 / blob 正在回传的是真下载（缓存直接
                    // 保存从不进 downloading），绝不能撤登记（v1.4.24
                    // 缓存重下被判中断/撤记录的回归防线）
                    if !telegramDocumentSaving, !telegramDocumentTransferActive,
                       let id = discardTelegramDocumentID() {
                        onTelegramDocumentDiscard?(id)
                    }
                } else if body["type"] as? String == "status" {
                    // 页面侧下载进度/失败（官方下载被 bridge 接住时）：底部状态 + toast，不静默
                    telegramEvent(body["message"] as? String ?? "正在下载…",
                                  error: (body["error"] as? NSNumber)?.boolValue ?? false)
                } else {
                    handleTelegramDownload(body)
                }
            }
            return
        }
        if message.name == "cloudnMSE" {
            if let body = message.body as? [String: Any] { handleMSE(body, frame: message.frameInfo) }
            return
        }
        guard let body = message.body as? [String: Any], let url = body["url"] as? String else { return }
        add(url: url, page: body["page"] as? String ?? "", title: body["title"] as? String ?? "")
    }

    private func add(url: String, page: String, title: String) {
        guard url.hasPrefix("http"), !seen.contains(url) else { return }
        seen.insert(url)
        let media = SniffedMedia(url: url, kind: SniffedMedia.classify(url), page: page.isEmpty ? currentURL : page,
                                 title: title.isEmpty ? self.title : title)
        medias.append(media)
        probeQueue.append(media)
        pumpProbes()
    }

    /// 从队列里取出等待的媒体开始探测，保持同时进行的不超过 maxProbes 个
    private func pumpProbes() {
        while !isShutDown, activeProbes < Self.maxProbes, !probeQueue.isEmpty {
            let media = probeQueue.removeFirst()
            activeProbes += 1
            let taskID = UUID()
            probeTasks[taskID] = Task { [weak self] in
                guard let self else { return }
                await self.probe(media)
                self.probeTasks[taskID] = nil
                self.activeProbes = max(0, self.activeProbes - 1)
                self.pumpProbes()
            }
        }
    }

    /// 后台探测大小 / 时长，结果回填到列表
    private func probe(_ media: SniffedMedia) async {
        let headers = await headers(for: media)
        let info = await MediaProbe.probe(media.url, headers: headers, isHLS: media.kind == .hls)
        guard let i = medias.firstIndex(where: { $0.id == media.id }) else { return }
        medias[i].info = info
        medias[i].probing = false
    }

    // MARK: Telegram 下载落盘

    /// 文件消息下载开始：登记进行中任务（同名进行中不重复登记，防手动点击与
    /// stream 保存两条路径各登记一条）。登记是异步的，进度先暂存、登记完补报。
    func beginTelegramDocument(name: String, size: Int64) {
        guard telegramMode, !name.isEmpty else { return }
        if telegramDocumentID != nil || telegramDocumentBeginTask != nil {
            if telegramDocumentName == name { return }
            // 上一条还没结束又开始新文件：旧的按中断标失败，不留僵尸进行中
            failTelegramDocument("下载已中断（开始了新的文件下载），请重新下载", force: true)
        }
        telegramDocumentName = name
        telegramDocumentPendingProgress = nil
        telegramDocumentReceived = 0
        telegramDocumentTotal = size
        telegramDocumentSaving = false
        telegramDocumentGraceTask?.cancel()
        telegramDocumentGraceTask = nil
        guard let onTelegramDocumentBegin else { return }
        let generation = telegramDocumentGeneration
        telegramDocumentBeginTask = Task { [weak self] in
            let id = await onTelegramDocumentBegin(name, size)
            guard let self, self.telegramDocumentGeneration == generation,
                  self.telegramDocumentName == name else {
                // 登记期间已被取消/失败：迟到的记录直接移除，不留僵尸进行中
                if let id { self?.onTelegramDocumentDiscard?(id) }
                return nil
            }
            self.telegramDocumentID = id
            self.telegramDocumentBeginTask = nil
            if let id, let pending = self.telegramDocumentPendingProgress {
                self.onTelegramDocumentProgress?(id, pending.received, pending.total)
            }
            self.telegramDocumentPendingProgress = nil
            return id
        }
    }

    func updateTelegramDocument(received: Int64, total: Int64) {
        if total > 0 { telegramDocumentTotal = total }
        // 首报即满格按未知忽略（缓存气泡的旧状态，v1.4.23 实测刚开始
        // 就 288/288）：已下量为 0、还没进保存中时，满格不算进度，
        // 等真实进度或 downloaded/blob 保存信号。引擎侧有同一道闸。
        if !telegramDocumentSaving, telegramDocumentReceived == 0,
           telegramDocumentTotal > 0, received >= telegramDocumentTotal {
            return
        }
        if received > telegramDocumentReceived { telegramDocumentReceived = received }
        if let id = telegramDocumentID {
            onTelegramDocumentProgress?(id, received, total)
        } else if telegramDocumentBeginTask != nil {
            let old = telegramDocumentPendingProgress
            telegramDocumentPendingProgress = (max(old?.received ?? 0, received),
                                               total > 0 ? total : (old?.total ?? 0))
        }
    }

    private var telegramDocumentFull: Bool {
        telegramDocumentTotal > 0 && telegramDocumentReceived >= telegramDocumentTotal
    }

    /// 当前文件已有 blob 分片在回传：缓存文件直接保存时气泡从不进
    /// downloading、已下量也可能一直是 0（首报满格被闸掉），观察器
    /// 判停/判 idle 前必须先过这一关，不能把真保存误杀（v1.4.24 回归）
    private var telegramDocumentTransferActive: Bool {
        telegramTransfers.values.contains { $0.name == telegramDocumentName }
    }

    /// 后台直下确认已触发保存（菜单 Download 点完、气泡是已缓存状态）：
    /// 进保存中宽限等 blob 回传，不等 downloading 类出现
    func noteTelegramDocumentSaving() {
        guard telegramDocumentID != nil || telegramDocumentBeginTask != nil else { return }
        markTelegramDocumentSaving()
    }

    /// 进入保存中（明确信号：气泡 downloaded / blob 回传开始）：会话标记、
    /// 列表任务状态、宽限看门狗一起走。登记还没回来时等它回来补标，
    /// 不把已下量填满——保存进度由 blob 回传字节继续回报。
    private func markTelegramDocumentSaving() {
        telegramDocumentSaving = true
        scheduleTelegramDocumentGrace()
        if let id = telegramDocumentID {
            onTelegramDocumentSaving?(id)
        } else if let beginTask = telegramDocumentBeginTask {
            let generation = telegramDocumentGeneration
            Task { [weak self] in
                guard let id = await beginTask.value, let self,
                      self.telegramDocumentGeneration == generation,
                      self.telegramDocumentSaving else { return }
                self.onTelegramDocumentSaving?(id)
            }
        }
    }

    /// 清当前文件会话（不标失败）：取消/取走合并时用
    private func clearTelegramDocumentSession() {
        telegramDocumentGeneration += 1
        telegramDocumentID = nil
        telegramDocumentBeginTask = nil
        telegramDocumentPendingProgress = nil
        telegramDocumentName = ""
        telegramDocumentReceived = 0
        telegramDocumentTotal = 0
        telegramDocumentSaving = false
        telegramDocumentGraceTask?.cancel()
        telegramDocumentGraceTask = nil
    }

    /// 拉满/保存中宽限：blob 分片回传 288MB 要几十秒到几分钟，期间
    /// 观察结束不判失败；10 分钟还没落盘才真标失败（回传真死了）。
    /// 落盘取走 id 时会话已清，看门狗按代次判废自动失效。
    private func scheduleTelegramDocumentGrace() {
        guard telegramDocumentGraceTask == nil else { return }
        let generation = telegramDocumentGeneration
        telegramDocumentGraceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard let self, !Task.isCancelled,
                  self.telegramDocumentGeneration == generation,
                  self.telegramDocumentID != nil || self.telegramDocumentBeginTask != nil
            else { return }
            self.failTelegramDocument("保存超时（文件已拉完但没存进下载列表），请重新点文件下载",
                                      force: true)
        }
    }

    /// 文件消息失败/中断：列表任务标失败留记录。登记还没回来时等它回来再标，
    /// 免得任务刚登记上就成没人管的进行中僵尸。
    /// 已拉满或正在保存回传时，观察结束类失败先宽限等落盘（force 的真
    /// 失败——保存出错/页面关闭/换版本/新文件——不宽限，立即标）。
    func failTelegramDocument(_ message: String, force: Bool = false) {
        if !force, telegramDocumentID != nil || telegramDocumentBeginTask != nil,
           telegramDocumentSaving || telegramDocumentFull || telegramDocumentTransferActive {
            // 真实进度拉满后观察结束：同样进保存中宽限（列表状态同步），
            // 等 blob 回传落盘；首报满格已被闸掉，不会误入这里
            markTelegramDocumentSaving()
            telegramStatus = "已拉取完成，正在保存 \(telegramDocumentName)…"
            return
        }
        let id = telegramDocumentID
        let beginTask = telegramDocumentBeginTask
        clearTelegramDocumentSession()
        if let id {
            onTelegramDocumentFail?(id, message)
        } else if let beginTask {
            Task { [weak self] in
                if let lateID = await beginTask.value {
                    self?.onTelegramDocumentFail?(lateID, message)
                }
            }
        }
    }

    /// 取走当前文件任务 id（拉完合并用）：等登记完成再给，取走后会话清空，
    /// 同一文件不会被第二条落盘路径重复合并。
    private func takeTelegramDocumentID() async -> UUID? {
        if let beginTask = telegramDocumentBeginTask {
            telegramDocumentID = await beginTask.value
            telegramDocumentBeginTask = nil
        }
        let id = telegramDocumentID
        clearTelegramDocumentSession()
        return id
    }

    /// 取消时取走 id（owner 移除列表记录用），不等登记
    func discardTelegramDocumentID() -> UUID? {
        let id = telegramDocumentID
        clearTelegramDocumentSession()
        return id
    }

    /// 真停页面里的文件拉取：abort bridge 的 stream fetch，并点正在 downloading
    /// 的文件气泡让 WebK 取消 MTProto 拉取（WebK 点下载中的文件即取消）。
    func cancelTelegramPageDownload() {
        clearTelegramDocumentSession()
        webView.evaluateJavaScript(
            "window.__cloudnCancelTGDownload && window.__cloudnCancelTGDownload()", completionHandler: nil)
    }

    /// 解析气泡进度文本为字节数。严格分清三种格式（v1.4.22 实测
    /// 刚开始就显示已下 288MB 满格）：
    /// - "12.3 MB / 287.8 MB"、"12.3/287.8 MB"：斜杠分隔才是已下/总；
    /// - "287.8 MB"：只有总大小，已下量未知记 0，绝不填满；
    /// - "45% · 287.8 MB" / "287.8 MB · 45%"：百分比乘总大小算已下。
    /// 裸数字（日期、计数、文件名里的版本号）不算字节，一律忽略。
    /// 单位按 1024 进制（WebK formatBytes 用 1024），只作进度展示。
    static func parseByteText(_ text: String) -> (received: Int64, total: Int64) {
        func bytes(_ value: Double, _ unit: String) -> Int64 {
            let power: Double
            switch unit.uppercased() {
            case "KB": power = 1
            case "MB": power = 2
            case "GB": power = 3
            case "TB": power = 4
            default: power = 0
            }
            return Int64(value * pow(1024, power))
        }
        let ns = text as NSString
        // 已下/总：斜杠两侧都要是数值，右侧必须带单位，左侧可继承
        let pairPattern = #"([0-9]+(?:[.,][0-9]+)?)\s*(B|KB|MB|GB|TB)?\s*/\s*([0-9]+(?:[.,][0-9]+)?)\s*(B|KB|MB|GB|TB)"#
        // 两对进度粘连时取最后一对（当前值）：气泡子元素 textContent
        // 无分隔拼接会出现 287.8/287.8 MB0 B/287.8 MB（v1.4.26 实测）
        if let regex = try? NSRegularExpression(pattern: pairPattern, options: .caseInsensitive),
           let match = regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).last,
           let receivedValue = Double(ns.substring(with: match.range(at: 1)).replacingOccurrences(of: ",", with: ".")),
           let totalValue = Double(ns.substring(with: match.range(at: 3)).replacingOccurrences(of: ",", with: ".")) {
            let totalUnit = ns.substring(with: match.range(at: 4))
            let receivedUnit = match.range(at: 2).location == NSNotFound
                ? totalUnit : ns.substring(with: match.range(at: 2))
            let total = bytes(totalValue, totalUnit)
            // 已下大于总多半是文本顺序/格式变了：宁可未知也不填满误判拉满
            let received = bytes(receivedValue, receivedUnit)
            return (received <= total ? received : 0, total)
        }
        // 单个带单位数值 = 总大小；带百分比时按百分比算已下
        let singlePattern = #"([0-9]+(?:[.,][0-9]+)?)\s*(B|KB|MB|GB|TB)\b"#
        guard let regex = try? NSRegularExpression(pattern: singlePattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let totalValue = Double(ns.substring(with: match.range(at: 1)).replacingOccurrences(of: ",", with: "."))
        else { return (0, 0) }
        let total = bytes(totalValue, ns.substring(with: match.range(at: 2)))
        let percentPattern = #"([0-9]+(?:[.,][0-9]+)?)\s*%"#
        if let percentRegex = try? NSRegularExpression(pattern: percentPattern),
           let percentMatch = percentRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
           let percent = Double(ns.substring(with: percentMatch.range(at: 1)).replacingOccurrences(of: ",", with: ".")),
           percent >= 0, percent <= 100 {
            return (Int64(Double(total) * percent / 100), total)
        }
        return (0, total)
    }

    /// JS bridge 回传：start（文件名/大小）→ data（base64 分片，带序号）→ end / error。
    /// 脚本在页面里把 blob 分片发回，这里顺序写临时文件，完整后登记进下载列表
    private func handleTelegramDownload(_ body: [String: Any]) {
        guard let type = body["type"] as? String, let id = body["id"] as? String else { return }
        switch type {
        case "start":
            let name = Self.sanitizedFileName(body["name"] as? String ?? "")
            let size = (body["size"] as? NSNumber)?.int64Value ?? 0
            // stream 分段续传：JS 带 resume+part 时复用续传 .part 文件与
            // bitmap（已下段不重拉）；其余（blob 整包）照旧临时文件
            let part = (body["part"] as? NSNumber)?.int64Value ?? 0
            if (body["resume"] as? NSNumber)?.boolValue == true, size > 0, part > 0,
               let begun = TelegramResumeStore.begin(name: name, total: size, part: part),
               let handle = try? FileHandle(forWritingTo: begun.file) {
                var transfer = TelegramTransfer(url: begun.file, name: name,
                                                expectedSize: size, handle: handle)
                transfer.resume = begun.entry
                transfer.resumedBytes = begun.entry.doneBytes
                telegramTransfers[id] = transfer
            } else {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cloudn-telegram", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appendingPathComponent(UUID().uuidString + "-" + name)
                guard FileManager.default.createFile(atPath: file.path, contents: nil),
                      let handle = try? FileHandle(forWritingTo: file) else {
                    telegramEvent("保存失败：无法创建临时文件", error: true)
                    return
                }
                telegramTransfers[id] = TelegramTransfer(url: file, name: name, expectedSize: size, handle: handle)
            }
            // 文件消息的 blob 回传开始 = 保存中明确信号：列表进保存中、
            // 气泡观察结束不许再判中断。已下量不填满，保存进度由
            // data 分片字节继续回报（见下）
            if telegramDocumentID != nil || telegramDocumentBeginTask != nil,
               telegramDocumentName == name || telegramDocumentFull {
                markTelegramDocumentSaving()
            }
            telegramStatus = "正在保存 \(name)…"
        case "data":
            guard var transfer = telegramTransfers[id],
                  let seq = (body["seq"] as? NSNumber)?.intValue,
                  let encoded = body["data"] as? String,
                  let data = Data(base64Encoded: encoded) else {
                failTelegramTransfer(id, message: "保存失败：数据分片损坏，请重试")
                return
            }
            guard seq == transfer.nextSeq else {
                failTelegramTransfer(id, message: "保存失败：数据分片丢失，请重试")
                return
            }
            do {
                // 并行分段回传带 offset：按偏移写原生文件，不必整包进页面内存
                // 再顺序回传；无 offset 的旧路径（blob）顺序写
                if let offset = (body["offset"] as? NSNumber)?.int64Value, offset >= 0 {
                    try transfer.handle?.seek(toOffset: UInt64(offset))
                }
                try transfer.handle?.write(contentsOf: data)
            } catch {
                failTelegramTransfer(id, message: "保存失败：\(error.localizedDescription)")
                return
            }
            transfer.received += Int64(data.count)
            transfer.nextSeq += 1
            // 续传 bitmap：本段字节写满才把那一位落盘（半段不算，
            // 中断后整段重拉，不会把半段当完整段跳过）
            if var entry = transfer.resume,
               let offset = (body["offset"] as? NSNumber)?.int64Value, offset >= 0 {
                let index = Int(offset / entry.part)
                if entry.bitmap.indices.contains(index), !entry.bitmap[index] {
                    transfer.segmentBytes[index, default: 0] += Int64(data.count)
                    if transfer.segmentBytes[index, default: 0] >= entry.segmentLength(index) {
                        entry.bitmap[index] = true
                        transfer.resume = entry
                        TelegramResumeStore.save(entry)
                    }
                }
            }
            telegramTransfers[id] = transfer
            // 回传进度续命宽限看门狗的活动判定靠状态文案变化（后台轮询
            // 据此更新 lastActivity），大文件分片回传不被无进度误杀。
            // 续传时进度含开局已下量，不倒退
            if transfer.expectedSize > 0 {
                telegramStatus = "正在保存 \(transfer.name) · \(ByteFormat.string(transfer.resumedBytes + transfer.received)) / \(ByteFormat.string(transfer.expectedSize))"
            }
            // 保存进度同步列表任务（节流约 0.5 秒）：保存中显示真实
            // 回传字节，不再靠把已下量填满冒充拉完
            if telegramDocumentSaving, telegramDocumentName == transfer.name,
               Date().timeIntervalSince(telegramDocumentLastBridgeReport) > 0.5 {
                telegramDocumentLastBridgeReport = Date()
                updateTelegramDocument(received: transfer.resumedBytes + transfer.received,
                                       total: transfer.expectedSize)
            }
        case "end":
            guard var transfer = telegramTransfers.removeValue(forKey: id) else { return }
            try? transfer.handle?.close()
            transfer.handle = nil
            // 续传完整性看 bitmap 全满（本轮 received 只含新拉的段）；
            // 不完整保留续传数据重试补段，不删 .part
            let complete: Bool
            if let entry = transfer.resume {
                complete = entry.isComplete
            } else {
                complete = transfer.received > 0
                    && (transfer.expectedSize <= 0 || transfer.received == transfer.expectedSize)
            }
            guard complete else {
                if transfer.resume == nil {
                    try? FileManager.default.removeItem(at: transfer.url)
                }
                telegramEvent("保存失败：文件不完整，已保留进度，重新下载可续传", error: true)
                return
            }
            guard let onTelegramFile else {
                if transfer.resume == nil {
                    try? FileManager.default.removeItem(at: transfer.url)
                }
                telegramEvent("保存失败：下载列表未就绪，请重试", error: true)
                return
            }
            let file = transfer.url
            let name = transfer.name
            let resumeEntry = transfer.resume
            Task { [weak self] in
                // 文件消息已登记进行中任务时合并进那条，不另建一条；
                // 名字对不上（媒体下载）不误合并，任务留给它自己的文件
                var externalID: UUID?
                if let self, self.telegramDocumentName == name || self.telegramDocumentID != nil {
                    externalID = await self.takeTelegramDocumentID()
                }
                do {
                    try await onTelegramFile(file, name, externalID)
                    // 完成清理续传记录（.part 已移入下载目录）
                    if let resumeEntry {
                        TelegramResumeStore.clear(name: resumeEntry.name,
                                                  total: resumeEntry.total, part: resumeEntry.part)
                    }
                    self?.telegramEvent("\(name) 已存到下载", error: false)
                } catch {
                    try? FileManager.default.removeItem(at: file)
                    if let resumeEntry {
                        TelegramResumeStore.clear(name: resumeEntry.name,
                                                  total: resumeEntry.total, part: resumeEntry.part)
                    }
                    self?.telegramEvent("保存失败：\(error.localizedDescription)", error: true)
                }
            }
        case "error":
            failTelegramTransfer(id, message: "保存失败：\(body["message"] as? String ?? "页面读取文件出错")")
        default:
            break
        }
    }

    private func failTelegramTransfer(_ id: String, message: String) {
        if let transfer = telegramTransfers.removeValue(forKey: id) {
            try? transfer.handle?.close()
            // 续传传输中断/失败/取消：保留 .part 与 bitmap，重试只补
            // 缺段（完成清理、删任务清、7 天/2GB 策略兜底）；blob
            // 整包临时文件照旧删掉
            if transfer.resume == nil {
                try? FileManager.default.removeItem(at: transfer.url)
            }
        }
        failTelegramDocument(message, force: true)
        telegramEvent(message, error: true)
    }

    private func telegramEvent(_ message: String, error: Bool) {
        telegramStatus = message
        // 页面报下载/保存失败时，已登记的文件任务一并标失败，不留进行中僵尸；
        // 保存失败是真失败（回传已死），不走拉满宽限
        if error, message.contains("失败") {
            failTelegramDocument(message, force: message.contains("保存失败"))
        }
        onTelegramEvent?(message, error)
    }

    /// 脚本给的文件名不可信：去掉路径分隔与控制字符，空名给兜底
    private static func sanitizedFileName(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars
            .map { CharacterSet(charactersIn: "/\\:\u{0}").contains($0) || $0.value < 0x20 ? "_" : Character($0) }
        let name = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "." || name == ".." ? "telegram-file" : name
    }

    /// 加载完成后持续一段时间看页面状态：坏页（程序缓存损坏）可能在 chunk
    /// 加载超时后才出现，单次检查会错过（v1.4.9 实测自愈没触发）。有界轮询
    /// 约 60 秒：出现聊天列表/登录表单即健康停查；出现坏页文案就自愈恢复。
    private func scheduleTelegramBlankCheck() {
        guard telegramMode else { return }
        telegramBlankTask?.cancel()
        telegramBlankTask = Task { [weak self] in
            // 累计约 3/6/10/15/22/32/45/60 秒各查一次，页面关掉/换页即取消
            for delay in [3, 3, 4, 5, 7, 10, 13, 15] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, !self.isShutDown, !self.loading else { return }
                // -2 坏页；2 健康（聊天列表或登录表单）；1 有内容但未确认；0 空白
                // 文案先归一化弯引号再匹配，免得 didn't 的 ’ 让正则落空
                let probe = "(function(){var b=document.body;if(!b)return 0;var t=(b.innerText||'').replace(/[\\u2018\\u2019]/g,\"'\").toLowerCase();if(t.indexOf(\"telegram didn't load\")>=0&&t.indexOf('could not be downloaded')>=0)return -2;if(document.querySelector('#chatlist-container,.chatlist,#MiddleColumn,.ChatList,input[type=password]'))return 2;if(/sign in to telegram|log in by qr/.test(t))return 2;var els=b.querySelectorAll('button,input,canvas,img,a').length;return (t.trim().length+els*10)>0?1:0;})()"
                let score = (try? await self.webView.evaluateJavaScript(probe) as? NSNumber)?.intValue ?? -1
                if score == -2 {
                    await self.healTelegramCache()
                    return
                }
                if score == 2 {
                    await self.detectTelegramLogin()
                    return
                }
                if delay == 15 && score <= 0 { self.telegramBlank = true }
            }
        }
    }

    /// 坏页恢复：先在页面里注销 Service Worker 并删 Cache Storage（原生按类型
    /// 清未必清得掉当前页已接管的 SW），再原生全清程序缓存，最后绕过本地缓存
    /// 重新加载当前地址，让程序文件完整重下。登录数据（Cookie/IndexedDB）不清。
    private func healTelegramCache() async {
        guard telegramCacheHealAttempts < 2 else {
            telegramStatus = "网页版仍加载失败：请确认代理已开（程序文件需重新下载），或换 A 版"
            return
        }
        telegramCacheHealAttempts += 1
        telegramStatus = "网页版程序缓存损坏，正在清理并重新加载（需代理连通）…"
        let js = "(async function(){try{if('serviceWorker' in navigator){var rs=await navigator.serviceWorker.getRegistrations();await Promise.all(rs.map(function(r){return r.unregister();}));}}catch(e){}try{if(window.caches){var ks=await caches.keys();await Promise.all(ks.map(function(k){return caches.delete(k);}));}}catch(e){}return true;})()"
        _ = try? await webView.evaluateJavaScript(js)
        _ = await WebCache.clearAllForRecovery()
        guard !isShutDown else { return }
        if let target = URL(string: currentURL) {
            webView.load(URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60))
        } else {
            webView.reload()
        }
    }

    /// 检测网页版是否已登录，供「我的」页 Telegram 行显示状态。
    /// 只判存在性、不读取任何凭据值：K 版登录后 localStorage 有 user_auth（含 dcID/id）；
    /// A 版会话结构不同，改看页面是否已进入聊天界面（出现聊天列表且无登录表单）。
    /// 检测不到就不写标记，「我的」页只显示「点按打开 / 登录」，不假装已登录
    private func detectTelegramLogin() async {
        let js = """
        (function(){
          try {
            var raw = localStorage.getItem('user_auth');
            if (raw) { var a = JSON.parse(raw); if (a && a.dcID && a.id) return true; }
          } catch (e) {}
          var text = (document.body && document.body.innerText) || '';
          var loginForm = /Sign in to Telegram|登录 Telegram|Log in by QR|扫描二维码登录/.test(text);
          return !loginForm && !!document.querySelector('#chatlist-container, .chatlist, #MiddleColumn, .ChatList');
        })()
        """
        let loggedIn = (try? await webView.evaluateJavaScript(js) as? NSNumber)?.boolValue ?? false
        if loggedIn {
            UserDefaults.standard.set(true, forKey: Self.telegramLoggedInKey)
        }
    }

    // MARK: MSE 录制

    /// 页面脚本的消息：sb = 新的 SourceBuffer（或换了格式），data = 录制中追加的一片数据（base64）
    private func handleMSE(_ body: [String: Any], frame: WKFrameInfo) {
        guard let type = body["type"] as? String, let id = body["sb"] as? String else { return }
        let mime = body["mime"] as? String ?? ""
        switch type {
        case "sb":
            if mseTracks[id] != mime { mseTracks[id] = mime }
            mseFrames[id] = frame
            if recording {
                recorder?.setMime(mime, track: id)
                // 录制中新出现的 SourceBuffer（换了视频 / 新的 iframe）：让它也开始回传
                if !recordCapped { setRecordFlag(recordSession, frames: [frame]) }
            }
        case "data":
            guard recording, !recordCapped, let recorder, let data = body["data"] as? String else { return }
            let part = body["part"] as? Int ?? 0
            recorder.append(track: id, mime: mime, part: part, base64: data)
        default:
            break
        }
    }

    /// 通知页面（主框架 + 有 MSE 的 iframe）开始 / 停止回传数据；0 = 停止
    private func setRecordFlag(_ session: Int, frames: [WKFrameInfo]? = nil) {
        let js = "window.__cloudnSetRecord && window.__cloudnSetRecord(\(session));"
        guard let frames else {
            webView.evaluateJavaScript(js, completionHandler: nil)
            for frame in mseFrames.values where !frame.isMainFrame {
                webView.evaluateJavaScript(js, in: frame, in: .page) { _ in }
            }
            return
        }
        for frame in frames {
            webView.evaluateJavaScript(js, in: frame, in: .page) { _ in }
        }
    }

    func startRecording() {
        guard !recording, !savingRecording else { return }
        recorder?.discard()
        let recorder = MSERecorder()
        recorder.onProgress = { [weak self] progress in
            Task { @MainActor [weak self] in self?.applyRecordProgress(progress) }
        }
        self.recorder = recorder
        recordSession += 1
        recording = true
        recordedBytes = 0
        recordedTracks = 0
        recordCapped = false
        recordPage = currentURL
        setRecordFlag(recordSession)
    }

    private func applyRecordProgress(_ progress: MSERecorder.Progress) {
        guard recording else { return }
        recordedBytes = progress.bytes
        recordedTracks = progress.tracks
        if progress.capped && !recordCapped {
            recordCapped = true
            setRecordFlag(0)
        }
    }

    /// 放弃录制（没在录制时什么都不做）
    func cancelRecording() {
        guard recording else { return }
        setRecordFlag(0)
        recording = false
        recorder?.discard()
        recorder = nil
        recordedBytes = 0
        recordedTracks = 0
        recordCapped = false
    }

    /// 退出嗅探页时彻底释放 WKWebView、脚本处理器与后台探测任务
    func shutdown(failDocument: Bool = true) {
        guard !isShutDown else { return }
        isShutDown = true
        cancelRecording()
        sourceScanTask?.cancel()
        sourceScanTask = nil
        for (_, task) in probeTasks { task.cancel() }
        probeTasks.removeAll()
        probeQueue.removeAll()
        activeProbes = 0
        webView.stopLoading()
        webView.navigationDelegate = nil
        telegramBlankTask?.cancel()
        telegramBlankTask = nil
        for transfer in telegramTransfers.values {
            try? transfer.handle?.close()
            // 续传 .part 保留（重试补缺段），只删 blob 整包临时文件
            if transfer.resume == nil {
                try? FileManager.default.removeItem(at: transfer.url)
            }
        }
        telegramTransfers = [:]
        if failDocument {
            failTelegramDocument("下载已中断（页面已关闭），请重新点文件下载", force: true)
        }
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "cloudnSniff")
        ucc.removeScriptMessageHandler(forName: "cloudnMSE")
        ucc.removeScriptMessageHandler(forName: "cloudnTGDownload")
        ucc.removeAllUserScripts()
        webView.loadHTMLString("", baseURL: nil)
    }

    /// 停止录制并存入下载列表，返回给用户看的结果说明
    func stopRecording(into downloads: DownloadStore) async throws -> String {
        guard recording, let recorder else { throw CloudnError("当前没有在录制") }
        setRecordFlag(0)
        recording = false
        savingRecording = true
        defer {
            savingRecording = false
            recordedBytes = 0
            recordedTracks = 0
            recordCapped = false
            // 保存成功的文件已移入下载目录，剩下的临时文件一并删除
            recorder.discard()
            if self.recorder === recorder { self.recorder = nil }
        }
        let results = await recorder.finish()
        let page = recordPage.isEmpty ? currentURL : recordPage
        let base = FileNames.base(title, fallback: URL(string: page)?.host ?? "video")
        let outcome = try await MSERecordingSaver.save(results, base: base, page: page, workDirectory: recorder.directory, downloads: downloads)
        return outcome.message
    }

    /// 刷新；页面一次都没打开成功时 webView 没有地址，reload 什么也不做，改为重新载入原地址
    func retry() {
        loadError = nil
        telegramBlank = false
        if committed {
            webView.reload()
        } else if let target = URL(string: currentURL) {
            webView.load(URLRequest(url: target))
        }
    }

    private func refreshState() {
        title = webView.title ?? ""
        currentURL = webView.url?.absoluteString ?? currentURL
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
        loadError = nil
        telegramBlank = false
        telegramBlankTask?.cancel()
        // 换页面了：旧页面的 MSE 轨道作废（录制中保留，结束后再清）
        if !recording && !mseTracks.isEmpty {
            mseTracks = [:]
            mseFrames = [:]
        }
        refreshState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committed = true
        loadError = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        refreshState()
        scheduleTelegramBlankCheck()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
        refreshState()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
        refreshState()
        // 被新的导航顶掉（-999）、或页面交给了别的应用 / 下载（WebKit 102）不算失败；已经有页面显示着的也不盖住
        let ns = error as NSError
        let ignored = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) || (ns.domain == "WebKitErrorDomain" && ns.code == 102)
        if !ignored && !committed { loadError = ns.localizedDescription }
    }

    // MARK: 原生下载兜底（Telegram 模式）

    /// 官方保存若没被 JS bridge 拦住（blob+a[download] 之外的路径，
    /// 如 target=_blank 新窗口、Service Worker iframe 下载），WKWebView
    /// 默认静默丢弃，用户看到「在网页里下载了」却进不了下载列表。
    /// 这里把下载型导航转成 WKDownload 接住落盘。
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if telegramMode, navigationAction.shouldPerformDownload {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if telegramMode, !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let name = Self.sanitizedFileName(suggestedFilename)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cloudn-telegram", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(UUID().uuidString + "-" + name)
        nativeDownloads[ObjectIdentifier(download)] = (file, name)
        telegramStatus = "正在保存 \(name)…"
        completionHandler(file)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let entry = nativeDownloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        guard let onTelegramFile else {
            try? FileManager.default.removeItem(at: entry.url)
            telegramEvent("保存失败：下载列表未就绪，请重试", error: true)
            return
        }
        let (file, name) = entry
        Task { [weak self] in
            var externalID: UUID?
            if let self, self.telegramDocumentName == name || self.telegramDocumentID != nil {
                externalID = await self.takeTelegramDocumentID()
            }
            do {
                try await onTelegramFile(file, name, externalID)
                self?.telegramEvent("\(name) 已存到下载", error: false)
            } catch {
                try? FileManager.default.removeItem(at: file)
                self?.telegramEvent("保存失败：\(error.localizedDescription)", error: true)
            }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let entry = nativeDownloads.removeValue(forKey: ObjectIdentifier(download)) {
            try? FileManager.default.removeItem(at: entry.url)
            failTelegramDocument("保存失败：\(error.localizedDescription)", force: true)
            telegramEvent("保存失败：\(error.localizedDescription)", error: true)
        }
    }

    /// Telegram 模式注入脚本：先装落盘 bridge，再运行打包的 Telegram-Media-Downloader
    /// （Resources/tel_download.js，GPL-3.0，出处见文件头）。只在 telegram.org 域名生效。
    /// 脚本下载靠 blob 地址 + a[download] 点击，WKWebView 里不会自己存文件：
    /// bridge 钩住 createObjectURL 记住 blob，拦截下载点击后把文件分片 base64 发回应用落盘。
    /// 官方下载按钮（未限制保存的内容）同样走 blob，一并被接住。
    static func telegramScript(messageURL: String?) -> String? {
        let url = Bundle.main.url(forResource: "tel_download", withExtension: "js")
            ?? Bundle.main.url(forResource: "tel_download", withExtension: "js", subdirectory: "Resources")
        guard let url, let source = try? String(contentsOf: url, encoding: .utf8) else {
            Log.error("Telegram 下载脚本资源缺失")
            return nil
        }
        // 目标消息链接以 JSON 字符串传入 bridge（用户名只来自链接路径，仍按不可信输入转义）
        var config = ""
        if let messageURL,
           let data = try? JSONSerialization.data(withJSONObject: [messageURL]),
           let json = String(data: data, encoding: .utf8) {
            config = "window.__cloudnTGTarget = \(json)[0];\n"
        }
        // 「连接数（按平台）」里 Telegram 的设置：脚本分段下载按这个数并行
        // 拉 4MB 分段（见 tel_download.js 的 runTask）。页面打开时读一次，
        // 改设置后重新打开 Telegram 页/重新粘贴链接生效。默认同其他平台 8。
        let bySource = UserDefaults.standard.dictionary(forKey: "connectionsBySource") as? [String: Int] ?? [:]
        let connections = min(16, max(1, DownloadSettings(connectionsBySource: bySource).connections(for: "Telegram")))
        config += "window.__cloudnTGConnections = \(connections);\n"
        return config + telegramBridgeScript
            + "\nif (/(^|\\.)telegram\\.org$/.test(location.hostname)) {\n"
            + source
            + "\n}\n"
    }

    private static let telegramBridgeScript = #"""
    (function(){
      if (window.__cloudnTG) return;
      if (!/(^|\.)telegram\.org$/.test(location.hostname)) return;
      window.__cloudnTG = true;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cloudnTGDownload;
      if (!handler) return;
      // 登录状态上报（供「我的」页显示）：只判存在性、不读凭据值，确认已登录后停表。
      // 网页版是单页应用，扫码登录后不刷新页面，所以要轮询而不是只查一次
      var loginTimer = setInterval(function(){
        try {
          var raw = localStorage.getItem('user_auth');
          var ok = false;
          if (raw) { var a = JSON.parse(raw); ok = !!(a && a.dcID && a.id); }
          if (!ok) {
            var text = (document.body && document.body.innerText) || '';
            ok = !/Sign in to Telegram|登录 Telegram|Log in by QR|扫描二维码登录/.test(text)
              && !!document.querySelector('#chatlist-container, .chatlist, #MiddleColumn, .ChatList');
          }
          if (ok) { clearInterval(loginTimer); handler.postMessage({type: 'login'}); }
        } catch (e) {}
      }, 3000);
      // 关闭媒体自动下载（只 K 版）：WebK 设置不在 localStorage，而在 IndexedDB
      // tweb-common 的 session store 的 settings 键（commonStateStorage），内存里是
      // Solid store。只写 IDB 本次页面不生效，所以再按它自己的跨标签机制广播
      // settings written（频道 tweb-settings:<db名>，键用 \u0001 连接深路径），
      // appStateManager.takeSettingsWrittenElsewhere 会应用到内存。两条都尽力而为：
      // 结构对不上就跳过，不创建、不乱写。只关视频/文件，图片保留免得满屏模糊占位。
      (function(){
        if (!/^\/k(\/|$)/.test(location.pathname)) return;
        var off = {contacts: false, private: false, groups: false, channels: false};
        var written = [
          ['autoDownload\u0001video', off],
          ['autoDownload\u0001file', off],
          ['autoDownload\u0001photo', off],
          ['liteMode\u0001video', true]
        ];
        function broadcast(){
          try {
            ['tweb-settings:tweb-common', 'tweb-settings'].forEach(function(name){
              var ch = new BroadcastChannel(name);
              ch.postMessage({eventName: 'written', payload: written});
              ch.close();
            });
          } catch (e) {}
        }
        try {
          var req = indexedDB.open('tweb-common');
          req.onsuccess = function(){
            try {
              var db = req.result;
              if (!db.objectStoreNames.contains('session')) { db.close(); return; }
              var tx = db.transaction('session', 'readwrite');
              var store = tx.objectStore('session');
              var get = store.get('settings');
              get.onsuccess = function(){
                try {
                  var s = get.result;
                  if (s && typeof s === 'object' && s.autoDownload && typeof s.autoDownload === 'object') {
                    s.autoDownload.video = off;
                    s.autoDownload.file = off;
                    s.autoDownload.photo = off;
                    if (s.liteMode && typeof s.liteMode === 'object') s.liteMode.video = true;
                    store.put(s, 'settings');
                  }
                } catch (e) {}
              };
              tx.oncomplete = function(){ db.close(); };
              tx.onerror = function(){ db.close(); };
            } catch (e) {}
          };
        } catch (e) {}
        // 应用可能还没装好监听/还没读完设置：有界地补广播两次，之后停
        broadcast();
        setTimeout(broadcast, 2000);
        setTimeout(broadcast, 5000);
      })();
      // 自动播放守卫（K/A 都生效，设置层没生效时的兜底）：新增音视频先设
      // preload=none 并暂停；用户手势点过的气泡/查看器里的播放放行，
      // 不影响点开播放和下载按钮。MutationObserver 随页面关闭即停，无轮询。
      (function(){
        // 查看器顶栏（三点菜单所在）抬到媒体层之上并保证可点：竖屏大视频的
        // aspecter 层有时盖住顶栏，菜单看得见点不动。只动层级，不拦事件。
        try {
          var style = document.createElement('style');
          // 不强制 position:relative（顶栏原本 absolute，改了会错位）；
          // 菜单弹层 .btn-menu 也抬高，免得三点菜单打开在媒体层下面看不见
          style.textContent = '.media-viewer-topbar, #MediaViewer .MediaViewerHeader { z-index: 9999 !important; pointer-events: auto !important; }'
            + '.media-viewer-topbar button, .media-viewer-buttons button { pointer-events: auto !important; }'
            + '.media-viewer-whole .btn-menu, .media-viewer-topbar .btn-menu { z-index: 10000 !important; pointer-events: auto !important; }';
          (document.head || document.documentElement).appendChild(style);
        } catch (e) {}
        var allowed = new WeakSet();
        var lastGestureAt = 0;
        var lastGestureBox = null;
        // 查看器类名是 media-viewer-whole / media-viewer-movers 等（脚本里同款），
        // 只写 .media-viewer 匹配不到，v1.4.5 因此把点开的视频也暂停了
        var viewerSelector = '[class*="media-viewer"], [class*="MediaViewer"], #stories-viewer, #StoryViewer';
        document.addEventListener('pointerdown', function(e){
          lastGestureAt = Date.now();
          var t = e.target;
          lastGestureBox = (t && t.closest) ? t.closest('.bubble, .Message, [data-mid], [data-message-id], ' + viewerSelector) : null;
          var media = (t && t.closest) ? t.closest('video, audio') : null;
          if (media) allowed.add(media);
          // 在查看器里点任何地方（播放钮/控制条）都放行查看器内的媒体
          var viewer = (t && t.closest) ? t.closest(viewerSelector) : null;
          if (viewer) viewer.querySelectorAll('video, audio').forEach(function(m){ allowed.add(m); });
        }, true);
        function inViewer(el){
          return !!(document.fullscreenElement || (el.closest && el.closest(viewerSelector)));
        }
        function guard(el){
          try {
            if (inViewer(el)) return; // 查看器是用户点开的，不设 preload=none、不暂停
            if (el.preload !== 'none') el.preload = 'none';
            el.removeAttribute('autoplay');
            if (!el.paused && !allowed.has(el)) el.pause();
          } catch (e) {}
        }
        document.addEventListener('play', function(e){
          var el = e.target;
          if (!el || (el.tagName !== 'VIDEO' && el.tagName !== 'AUDIO')) return;
          if (allowed.has(el) || inViewer(el)) { allowed.add(el); return; }
          var recent = Date.now() - lastGestureAt < 4000;
          if (recent && lastGestureBox && lastGestureBox.contains(el)) {
            allowed.add(el);
            return;
          }
          try { el.pause(); } catch (err) {}
        }, true);
        function lazyImg(img){
          // 消息图片只加懒加载标记，不摘 src（摘了封面/占位全没、点开也受影响）；
          // 真正不自动拉原图靠上面的 autoDownload.photo 设置层
          try {
            if (img.closest && img.closest('.bubble, .Message') && !inViewer(img)) {
              if (!img.loading) img.loading = 'lazy';
              img.decoding = 'async';
            }
          } catch (e) {}
        }
        function scan(root){
          if (!root || root.nodeType !== 1) return;
          if (root.tagName === 'VIDEO' || root.tagName === 'AUDIO') guard(root);
          if (root.tagName === 'IMG') lazyImg(root);
          if (root.querySelectorAll) {
            root.querySelectorAll('video, audio').forEach(guard);
            root.querySelectorAll('img').forEach(lazyImg);
          }
        }
        scan(document.body);
        try {
          new MutationObserver(function(mutations){
            mutations.forEach(function(m){
              m.addedNodes.forEach(scan);
            });
          }).observe(document.documentElement, {childList: true, subtree: true});
        } catch (e) {}
      })();
      // 消息级直达：登录进入聊天界面后，点击一个指向原 t.me 消息链接的锚点，
      // 让网页版自己的内部链接处理导航（K 版 window.im → InternalLinkProcessor
      // 的 MESSAGE/PRIVATE_POST；A 版点击走 deepLinkParser）。
      // v1.4.7 加固（实测有时跳不过去、杀后台重进才行）：
      // ① ready 判定更严：聊天列表出现不等于能处理内部链接，还要消息区已渲染
      //    且 K 版的 window.im 已注册，过早点击会被应用静默忽略；
      // ② 成功判定更严：旧版「气泡在 DOM 且无高亮」就算到达——目标消息本来就在
      //    已加载范围时会被误判成功而停手，实际没滚动定位。现在要高亮，或气泡
      //    真的进入视口才算到达；
      // ③ 重试拉长到约 45 秒（弱网下消息列表加载慢），页面重新可见/回到前台
      //    再触发一轮（后台时定时器被节流、点击可能丢失）；
      // ④ 结果回报原生底部状态条：定位到/没定位到都明说，不让用户猜。
      (function(){
        var target = window.__cloudnTGTarget;
        if (!target) return;
        var mid = target.split('?')[0].split('#')[0].replace(/\/$/, '').split('/').pop();
        var done = false;
        var started = false;
        function reportLocate(ok){
          try {
            handler.postMessage({type: 'locate', message: ok
              ? '已定位到消息 #' + mid + '，点开图片/视频，点页面里的下载按钮即可保存'
              : '没定位到消息 #' + mid + '，请在频道里找这条，或点右上角刷新重试'});
          } catch (e) {}
        }
        function targetEl(){
          // WebK 频道/超级群消息的 data-mid 是内部编码 localMid =
          // MESSAGE_ID_OFFSET(0x100000000) + 链接里的原始编号（message.mid 即
          // localMid，album.ts/audio.tsx 都写 dataset.mid = message.mid），
          // 只按原始编号查永远找不到频道气泡：手动页 im 导航其实已定位，
          // arrived() 却一直判没到、反复重试最后误报没定位（#9766 实测）；
          // 后台直下同理 90 秒判死误报已被删除（#527 实测）。两个候选都查；
          // 相册组内条目是 .grouped-item[data-mid]，同样命中。A 版
          // data-message-id 是原始编号，保留。
          var local = String(4294967296 + Number(mid));
          return document.querySelector('[data-mid="' + mid + '"], [data-mid="' + local + '"], [data-message-id="' + mid + '"]');
        }
        function arrived(){
          var el = targetEl();
          if (!el) return false;
          if (el.classList && (el.classList.contains('is-highlighted') || el.classList.contains('highlighted'))) return true;
          // 无高亮标记的版本：气泡中心进入视口才算真的滚到了它
          try {
            var r = el.getBoundingClientRect();
            var cy = r.top + r.height / 2;
            return r.height > 0 && cy > 0 && cy < window.innerHeight;
          } catch (e) { return false; }
        }
        function clickTarget(){
          try {
            var a = document.createElement('a');
            a.href = target;
            a.textContent = target;
            // 不用 display:none（个别处理会跳过隐藏锚点）：移到屏外、不可点
            a.style.cssText = 'position:fixed;left:-9999px;top:0;opacity:0;pointer-events:none;';
            // 只拦默认跳转（别离开网页版），不 stopPropagation，应用自己的处理照常收到
            a.addEventListener('click', function(e){ e.preventDefault(); });
            document.body.appendChild(a);
            if (typeof window.im === 'function') window.im(a);
            else a.click();
            setTimeout(function(){ a.remove(); }, 100);
          } catch (e) {}
        }
        var delays = [0, 1500, 3500, 7000, 12000, 20000, 30000, 45000];
        function startAttempts(){
          if (started) return;
          started = true;
          delays.forEach(function(delay, i){
            setTimeout(function(){
              if (done) return;
              if (i > 0 && arrived()) { done = true; reportLocate(true); return; }
              clickTarget();
              // 最后一次点击后再给 3 秒确认，仍没到就明确报失败
              if (i === delays.length - 1) {
                setTimeout(function(){
                  if (done) return;
                  done = true;
                  reportLocate(arrived());
                }, 3000);
              }
            }, delay);
          });
        }
        function ready(){
          var text = (document.body && document.body.innerText) || '';
          if (/Sign in to Telegram|登录 Telegram|Log in by QR|扫描二维码登录/.test(text)) return false;
          var chatUI = !!document.querySelector('#chatlist-container, .chatlist, #MiddleColumn, .ChatList');
          var messages = !!document.querySelector('.bubble, .Message');
          // K 版内部链接处理没注册好时点击会被忽略：等 window.im 就绪（A 版无此函数，靠点击）
          var imReady = !/^\/k(\/|$)/.test(location.pathname) || typeof window.im === 'function';
          return chatUI && messages && imReady;
        }
        function arm(){
          if (done || started) return;
          if (ready()) { startAttempts(); return; }
          // 还没登录/没加载完：等聊天界面真正就绪（扫码登录可能要一会儿），上限 2 分钟
          var deadline = Date.now() + 120000;
          var lastCheck = 0;
          var observer = new MutationObserver(function(){
            // 全页 DOM 变动很频繁：ready 检查节流到 500ms，别给页面添负担
            var now = Date.now();
            if (now - lastCheck < 500) return;
            lastCheck = now;
            if (ready()) { observer.disconnect(); startAttempts(); }
            else if (now > deadline) observer.disconnect();
          });
          try { observer.observe(document.documentElement, {childList: true, subtree: true}); } catch (e) {}
          setTimeout(function(){ observer.disconnect(); }, 120000);
        }
        arm();
        // 回到前台/页面重新可见时再补一轮：后台期间定时器被节流、点击可能丢失，
        // 这正是「杀后台重进才行」的一种成因。已定位成功就不再触发。
        document.addEventListener('visibilitychange', function(){
          if (document.visibilityState !== 'visible' || done) return;
          if (arrived()) { done = true; reportLocate(true); return; }
          if (!started) arm();
          else if (ready()) clickTarget();
        });
        window.addEventListener('pageshow', function(){
          if (!done && ready() && !arrived()) clickTarget();
        });
      })();
      var blobs = new Map();
      var origCreate = URL.createObjectURL.bind(URL);
      var origRevoke = URL.revokeObjectURL.bind(URL);
      URL.createObjectURL = function(obj){
        var u = origCreate(obj);
        try {
          if (obj instanceof Blob) {
            blobs.set(u, obj);
            // 只留最近的：下载的 blob 是点击前刚建的，旧的预览图 blob 不必一直占内存
            while (blobs.size > 32) blobs.delete(blobs.keys().next().value);
          }
        } catch (e) {}
        return u;
      };
      URL.revokeObjectURL = function(u){
        // 下载脚本点完就 revoke：先留住 blob，等 bridge 读完再真正释放
        if (blobs.has(u)) { setTimeout(function(){ blobs.delete(u); origRevoke(u); }, 30000); return; }
        origRevoke(u);
      };
      function b64(u8){
        var s = '', step = 0x8000;
        for (var i = 0; i < u8.length; i += step) s += String.fromCharCode.apply(null, u8.subarray(i, Math.min(u8.length, i + step)));
        return btoa(s);
      }
      // 分片回传原生侧：start → data(带 offset，原生按偏移写文件) → end。
      // 并行分段拉取时各段直接增量写原生文件，不必整包进页面内存再回传。
      function bridgeStart(name, size, resumePart){
        var ctx = {id: Math.random().toString(36).slice(2) + Date.now().toString(36), seq: 0};
        handler.postMessage({type: 'start', id: ctx.id, name: name || 'telegram-file',
          size: size || 0, resume: !!resumePart, part: resumePart || 0});
        return ctx;
      }
      // 断点续传：问原生侧已下分段 bitmap（'1'/'0' 字符串，段序对应）。
      // 消息通道单向，原生经 __cloudnResumeReply 回调；3 秒没回应当
      // 没有续传记录，从头下，不卡住下载
      var resumeWaiters = new Map();
      window.__cloudnResumeReply = function(queryId, bits){
        var waiter = resumeWaiters.get(queryId);
        if (waiter) { resumeWaiters.delete(queryId); waiter(bits || ''); }
      };
      function queryResume(name, total, part){
        return new Promise(function(resolve){
          var queryId = Math.random().toString(36).slice(2) + Date.now().toString(36);
          var timer = setTimeout(function(){
            resumeWaiters.delete(queryId);
            resolve('');
          }, 3000);
          resumeWaiters.set(queryId, function(bits){
            clearTimeout(timer);
            resolve(bits);
          });
          try {
            handler.postMessage({type: 'resume-query', queryId: queryId,
              name: name || '', total: total, part: part});
          } catch (e) {
            clearTimeout(timer);
            resumeWaiters.delete(queryId);
            resolve('');
          }
        });
      }
      function bridgePiece(ctx, offset, u8){
        handler.postMessage({type: 'data', id: ctx.id, seq: ctx.seq++, offset: offset, data: b64(u8)});
      }
      function bridgeEnd(ctx){ handler.postMessage({type: 'end', id: ctx.id}); }
      function bridgeError(ctx, message){
        try { handler.postMessage({type: 'error', id: ctx.id, message: message}); } catch (e) {}
      }
      async function send(blob, name){
        var ctx = bridgeStart(name, blob.size);
        var PIECE = 512 * 1024;
        try {
          for (var off = 0; off < blob.size; off += PIECE) {
            var buf = await blob.slice(off, Math.min(blob.size, off + PIECE)).arrayBuffer();
            bridgePiece(ctx, off, new Uint8Array(buf));
            // 让出主线程，避免大文件上千分片瞬间压满 IPC 队列
            await new Promise(function(r){ setTimeout(r, 2); });
          }
          bridgeEnd(ctx);
        } catch (e) {
          bridgeError(ctx, String(e && e.message || e));
        }
      }
      function status(message, error){
        try { handler.postMessage({type: 'status', message: message, error: !!error}); } catch (e) {}
      }
      // 后台直下的兜底保存入口（查看器/脚本按钮都不可用时直接存媒体源地址）
      window.__cloudnSaveURL = saveFromURL;
      // 脚本若发现 showSaveFilePicker 会走文件句柄直写，绕过 bridge 落不了盘；
      // WKWebView 里本来就没有，仍明确摘掉，强制走 blob + a[download] 路径
      try { window.showSaveFilePicker = undefined; } catch (e) {}
      // 官方下载不一定走 blob：也可能是同源 stream 地址的 a[download]，
      // 或 window.open 打开下载地址。WKWebView 没有下载委托接这些，
      // 点了会静默无事发生（v1.4.5 实测）。统一在这里接住：
      // blob 直接回传，http(s) 地址在页面里 fetch 成 blob 再回传。
      var fetching = new Set();
      var recentSaves = new Map();
      // stream 地址最后一段是编码后的元数据 JSON（含 fileName），
      // 直接拿它当文件名会丢掉 IPA 等文件的名字和扩展名
      function streamFileName(href){
        try {
          var seg = decodeURIComponent(new URL(href).pathname.split('/').pop() || '');
          try {
            var meta = JSON.parse(seg);
            if (meta && typeof meta.fileName === 'string' && meta.fileName) return meta.fileName;
          } catch (e) {}
          if (/\.[a-z0-9]{2,5}$/i.test(seg)) return seg;
        } catch (e) {}
        return '';
      }
      var fetchControllers = new Map();
      // 列表里取消：abort 正在进行的 stream 拉取，并点正在 downloading 的
      // 文件气泡让 WebK 取消它自己的 MTProto 拉取（点下载中的文件即取消）
      window.__cloudnCancelTGDownload = function(){
        fetchControllers.forEach(function(c){ try { c.abort(); } catch (e) {} });
        fetchControllers.clear();
        fetching.clear();
        if (docWatch) { clearInterval(docWatch); docWatch = null; }
        try {
          var doc = document.querySelector('.document.downloading');
          if (doc) doc.click();
        } catch (e) {}
        try { handler.postMessage({type: 'document-cancelled'}); } catch (e) {}
      };
      function docPost(body){ try { handler.postMessage(body); } catch (e) {} }
      // stream 地址并行分段拉取：先 Range 探第一段（4MB）拿总量，支持分段
      // 就按连接数设置（默认 8）并行拉其余段、各段增量写原生文件；不支持
      // 分段（200 整包）就顺序流式读、同样增量回传，不整包进内存。
      // document 本身在 DOM 里没有 stream 地址（需要文档 id/accessHash/
      // fileReference，只在 WebK 内部状态里），拿不到时走菜单 Download
      // 整包路径，但列表任务与进度已先登记（见 document-start）。
      async function fetchStreamToBridge(href, fileName, signal){
        var PART = 4 * 1024 * 1024;
        var PIECE = 512 * 1024;
        var cap = Math.min(16, Math.max(1, Math.floor(Number(window.__cloudnTGConnections) || 8)));
        var received = 0, total = 0, lastPost = 0;
        function progress(force){
          var now = Date.now();
          if (!force && now - lastPost < 500) return;
          lastPost = now;
          docPost({type: 'document-progress', received: received, total: total});
          status('正在下载 ' + (fileName || '文件') + ' · ' +
            (received / 1048576).toFixed(1) + ' MB' +
            (total > 0 ? ' / ' + (total / 1048576).toFixed(1) + ' MB' : ''));
        }
        function postPieces(ctx, offset, u8){
          for (var o = 0; o < u8.length; o += PIECE) {
            bridgePiece(ctx, offset + o, u8.subarray(o, Math.min(u8.length, o + PIECE)));
          }
        }
        function sleepAbortable(ms){
          return new Promise(function(resolve, reject){
            if (signal && signal.aborted) { reject(new DOMException('aborted', 'AbortError')); return; }
            var timer = setTimeout(function(){ cleanup(); resolve(); }, ms);
            function onAbort(){ cleanup(); reject(new DOMException('aborted', 'AbortError')); }
            function cleanup(){
              clearTimeout(timer);
              if (signal) signal.removeEventListener('abort', onAbort);
            }
            if (signal) signal.addEventListener('abort', onAbort);
          });
        }
        // 先探 1 字节拿总量与文件名（不整段拉，续传时第一段可能已下）
        var probe = await fetch(href, {credentials: 'include', signal: signal,
          headers: {Range: 'bytes=0-0'}});
        if (!fileName) fileName = fileNameFromHeaders(probe);
        var range = probe.headers.get('content-range') || '';
        var m = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(range);
        if (probe.status === 206 && m && Number(m[1]) === 0 && Number(m[3]) > 0) {
          total = Number(m[3]);
          try { await probe.arrayBuffer(); } catch (e) {}
          // 断点续传：查已下分段 bitmap，只补没下的段；进度含已下量
          var bits = await queryResume(fileName, total, PART);
          var segmentCount = Math.ceil(total / PART);
          var done = [];
          for (var i = 0; i < segmentCount; i++) {
            var isDone = bits.charAt(i) === '1';
            done.push(isDone);
            if (isDone) received += Math.min(PART, total - i * PART);
          }
          var missing = [];
          for (var j = 0; j < segmentCount; j++) if (!done[j]) missing.push(j);
          var ctx = bridgeStart(fileName, total, PART);
          try {
            progress(true);
            if (missing.length) {
              // 自适应并发（AIMD，借鉴 tdl-next 思路）：以设置连接数
              // 为上限，从一半起步；每成功 limit 段升 1，段超时/429/
              // 5xx/网络错误或明显慢（<128KB/s 且耗时>10s）降一半，
              // 失败段退避后重试（最多 6 次）。调整只发生在段完成/
              // 失败时，不新增轮询
              var limit = Math.max(1, Math.min(cap, Math.ceil(cap / 2)));
              var active = 0, nextIndex = 0, successes = 0, failure = null;
              var waiters = [];
              function notify(){
                var pending = waiters;
                waiters = [];
                pending.forEach(function(resolve){ resolve(); });
              }
              function fetchSegment(index){
                var offset = index * PART;
                var end = Math.min(total, offset + PART) - 1;
                var attempt = 0;
                function once(){
                  var startedAt = Date.now();
                  var controller = new AbortController();
                  var onAbort = function(){ controller.abort(); };
                  if (signal) {
                    if (signal.aborted) controller.abort();
                    else signal.addEventListener('abort', onAbort);
                  }
                  var timer = setTimeout(function(){ controller.abort(); }, 120000);
                  return fetch(href, {credentials: 'include', signal: controller.signal,
                    headers: {Range: 'bytes=' + offset + '-' + end}}).then(function(res){
                    if (res.status === 429 || res.status >= 500) {
                      var retryAfter = Number(res.headers.get('retry-after')) || 0;
                      var err = new Error('HTTP ' + res.status);
                      err.retryAfterMs = Math.min(30000, retryAfter * 1000);
                      throw err;
                    }
                    if (res.status !== 206) throw new Error('服务器不再支持分段下载');
                    return res.arrayBuffer();
                  }).then(function(buf){
                    var u8 = new Uint8Array(buf);
                    if (u8.length !== end - offset + 1) throw new Error('分段数据不完整');
                    postPieces(ctx, offset, u8);
                    received += u8.length;
                    progress(false);
                    var elapsed = Date.now() - startedAt;
                    if (elapsed > 10000 && u8.length / elapsed < 128) {
                      // 明显慢：降并发，别让慢连接拖住整队
                      limit = Math.max(1, limit - 1);
                      successes = 0;
                    } else if (++successes >= limit) {
                      successes = 0;
                      if (limit < cap) limit++;
                    }
                  }).catch(function(e){
                    if (signal && signal.aborted) throw e;
                    attempt++;
                    limit = Math.max(1, Math.floor(limit / 2));
                    successes = 0;
                    if (attempt > 6) throw e;
                    var backoff = Math.max(e.retryAfterMs || 0,
                      Math.min(15000, 1000 * Math.pow(2, attempt - 1))) +
                      Math.floor(Math.random() * 500);
                    return sleepAbortable(backoff).then(once);
                  }).finally(function(){
                    clearTimeout(timer);
                    if (signal) signal.removeEventListener('abort', onAbort);
                  });
                }
                return once();
              }
              var worker = async function(){
                while (!failure) {
                  if (nextIndex >= missing.length) return;
                  if (active >= limit) {
                    await new Promise(function(resolve){ waiters.push(resolve); });
                    continue;
                  }
                  var index = missing[nextIndex++];
                  active++;
                  try {
                    await fetchSegment(index);
                  } catch (e) {
                    if (!failure) failure = e;
                  } finally {
                    active--;
                    notify();
                  }
                }
              };
              await Promise.all(Array.from({length: Math.min(cap, missing.length)}, worker));
              if (failure) throw failure;
            }
            if (received !== total) throw new Error('文件不完整');
            progress(true);
            bridgeEnd(ctx);
          } catch (e) {
            bridgeError(ctx, String(e && e.message || e));
            throw e;
          }
          return;
        }
        if (!probe.ok) throw new Error('HTTP ' + probe.status);
        if (probe.status === 206) throw new Error('服务器分段响应异常');
        // 不支持分段：顺序流式读增量回传（探针响应就是整包流，无续传）
        total = Number(probe.headers.get('content-length')) || 0;
        var ctx2 = bridgeStart(fileName, total);
        try {
          if (!probe.body || !probe.body.getReader) {
            var whole = new Uint8Array(await probe.arrayBuffer());
            postPieces(ctx2, 0, whole);
            received = whole.length;
          } else {
            var reader = probe.body.getReader();
            while (true) {
              var step = await reader.read();
              if (step.done) break;
              postPieces(ctx2, received, step.value);
              received += step.value.byteLength;
              progress(false);
            }
          }
          if (!received) throw new Error('文件为空');
          progress(true);
          bridgeEnd(ctx2);
        } catch (e) {
          bridgeError(ctx2, String(e && e.message || e));
          throw e;
        }
      }
      function fileNameFromHeaders(res){
        var fileName = '';
        var cd = res.headers.get('content-disposition') || '';
        cd.split(';').forEach(function(part){
          part = part.trim();
          if (part.indexOf('filename*=') === 0) {
            try { fileName = decodeURIComponent(part.slice(10).replace(/^UTF-8''/i, '')); } catch (e) {}
          } else if (part.indexOf('filename=') === 0 && !fileName) {
            fileName = part.slice(9).replace(/^"|"$/g, '');
          }
        });
        return fileName;
      }
      function saveFromURL(href, name){
        // 合成 click 与真人点击两条拦截可能对同一次下载都触发：3 秒内同地址只存一次
        var now = Date.now();
        if (now - (recentSaves.get(href) || 0) < 3000) return true;
        recentSaves.set(href, now);
        if (blobs.has(href)) {
          var blob = blobs.get(href);
          blobs.delete(href);
          send(blob, name || streamFileName(href));
          return true;
        }
        if (!/^https?:/i.test(href)) return false;
        if (fetching.has(href)) return true;
        fetching.add(href);
        var fileName = name || streamFileName(href);
        status('正在下载 ' + (fileName || '文件') + '…');
        // 先登记进下载列表（进行中），进度随后回报；已登记同名文件时原生去重
        if (fileName) docPost({type: 'document-start', name: fileName, size: 0});
        var controller = new AbortController();
        fetchControllers.set(href, controller);
        fetchStreamToBridge(href, fileName, controller.signal).then(function(){
          fetching.delete(href);
          fetchControllers.delete(href);
        }).catch(function(e){
          fetching.delete(href);
          fetchControllers.delete(href);
          if (e && e.name === 'AbortError') {
            status('已取消下载', false);
            return;
          }
          status('下载失败：' + String(e && e.message || e) + '，已保留进度，重新下载可续传', true);
        });
        return true;
      }
      function interceptAnchor(a){
        if (!a || !a.hasAttribute || !a.hasAttribute('download')) return false;
        var href = a.href || '';
        if (href.indexOf('blob:') === 0 && !blobs.has(href)) {
          // blob 已被回收/不是经 bridge 建的：读不回来，明确报错不静默
          status('下载失败：文件数据已失效，请重新点开再下载', true);
          return true;
        }
        return saveFromURL(href, a.getAttribute('download') || '');
      }
      var origClick = HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click = function(){
        try { if (interceptAnchor(this)) return; } catch (e) {}
        return origClick.apply(this, arguments);
      };
      // 真人点击 a[download] 不经过 prototype.click，捕获阶段一并接住
      document.addEventListener('click', function(e){
        try {
          var a = e.target && e.target.closest ? e.target.closest('a[download]') : null;
          if (a && interceptAnchor(a)) { e.preventDefault(); e.stopPropagation(); }
        } catch (err) {}
      }, true);
      var origOpen = window.open;
      window.open = function(url){
        try {
          if (typeof url === 'string' && (url.indexOf('blob:') === 0 || /\/stream\//.test(url))) {
            var abs = new URL(url, location.href);
            // 只接同源的 stream 下载地址，不误拦外站链接
            if (abs.protocol === 'blob:' || abs.hostname === location.hostname) {
              if (saveFromURL(abs.href, '')) return null;
            }
          }
        } catch (e) {}
        return origOpen.apply(this, arguments);
      };
      // 手动页点文件（IPA 等 document）：WebK 先把整包拉进页面内存，
      // 拉完才生成 blob+a[download] 被上面的拦截接住落盘。拉取期间
      // bridge 原来没有任何状态，用户以为点了没反应/在网页里下完了。
      // 这里监听文件行点击，跟着气泡的 downloading 类和字节进度文本
      // 报状态；观察有界，下载结束或 30 分钟自动停。
      var docWatch = null;
      // 气泡大小文本：innerText 带布局分隔，textContent 会把子元素
      // 两段进度粘连（287.8/287.8 MB0 B/287.8 MB）；粘连时取最后一对
      function cleanSizeText(el){
        var t = ((el && (el.innerText || el.textContent)) || '')
          .replace(/\s+/g, ' ').trim().slice(0, 80);
        var pairs = t.match(/[0-9]+(?:[.,][0-9]+)?\s*(?:B|KB|MB|GB|TB)?\s*\/\s*[0-9]+(?:[.,][0-9]+)?\s*(?:B|KB|MB|GB|TB)/gi);
        if (pairs && pairs.length > 1) return pairs[pairs.length - 1];
        return t.slice(0, 60);
      }
      document.addEventListener('click', function(e){
        try {
          // 只跟真人点击：后台直下的合成点击（长按菜单/文件行图标）也
          // 会冒泡到这里，观察器在隐藏页里跟着判停，把缓存文件直接
          // 保存（从不进 downloading）误判中断（v1.4.24 回归：失败
          // 文案只出自这里）。后台有自己的轮询判定，不需要这个观察器
          if (!e.isTrusted) return;
          var doc = e.target && e.target.closest ? e.target.closest('.document') : null;
          if (!doc || docWatch) return;
          var nameEl = doc.querySelector('.document-name');
          var fileName = ((nameEl && nameEl.textContent) || '文件').replace(/\s+/g, ' ').trim().slice(0, 60);
          status('正在下载 ' + fileName + '…');
          // 先登记进下载列表（进行中+大小），之后跟气泡进度回报字节数；
          // 拉完 blob 落盘合并进这一条，不另建一条
          var sizeEl0 = doc.querySelector('.document-size');
          docPost({type: 'document-start', name: fileName,
            sizeText: cleanSizeText(sizeEl0)});
          var started = Date.now(), lastText = '', stoppedPolls = 0, sawDownloading = false;
          docWatch = setInterval(function(){
            // 虚拟列表会重渲染气泡：旧 doc 节点可能已被替换、类名冻结，
            // 每轮按文件名重查活节点（同名多个时优先带 downloading 的）
            var live = doc;
            if (!document.contains(doc)) {
              var docs = document.querySelectorAll('.document');
              live = null;
              for (var di = 0; di < docs.length; di++) {
                var dn = docs[di].querySelector('.document-name');
                if (dn && dn.textContent.replace(/\s+/g, ' ').trim().slice(0, 60) === fileName) {
                  live = docs[di];
                  if (live.classList.contains('downloading') || live.classList.contains('downloaded')) break;
                }
              }
              if (live) doc = live;
            }
            var sizeEl = live && live.querySelector('.document-size');
            var text = cleanSizeText(sizeEl);
            var downloading = !!(live && live.classList && live.classList.contains('downloading'));
            var downloaded = !!(live && live.classList && live.classList.contains('downloaded'));
            if (downloading) { sawDownloading = true; stoppedPolls = 0; }
            if (downloading && text && text !== lastText) {
              lastText = text;
              status('正在下载 ' + fileName + ' · ' + text);
              docPost({type: 'document-progress-text', text: text});
            }
            if (downloaded && sawDownloading) {
              // 本轮真拉过又拉完进入保存：通知原生宽限等 blob 回传
              // 落盘，不判中断。没见过 downloading 的 downloaded 是
              // 已缓存文件：真人点击已触发保存（blob 回传由原生侧
              // 确认），也可能只是打开预览，下面分开判，不直接当
              // 本轮已拉完填满进度（v1.4.23 满格保存中）
              clearInterval(docWatch);
              docWatch = null;
              status(fileName + ' 已拉取完成，正在保存…');
              docPost({type: 'document-stopped', downloaded: true});
              return;
            }
            if (!sawDownloading) {
              // 从没进过 downloading：已缓存直接保存（blob 回传可能
              // 要几十秒才开始）、打开预览、或点击没触发下载，三种
              // 气泡长得一样，不能 15~20 秒就判中断/idle 撤登记
              // （v1.4.24 缓存重下误判中断）。打开了查看器的是预览，
              // 立即撤占位；其余给 90 秒宽限等 blob 回传，原生侧
              // 若已在回传/保存中会忽略这次 idle 不撤真任务
              var viewerOpen = !!document.querySelector('.media-viewer-whole, #MediaViewer');
              if ((viewerOpen && Date.now() - started > 3000) ||
                  Date.now() - started > 90000) {
                clearInterval(docWatch);
                docWatch = null;
                docPost({type: 'document-idle'});
              }
              return;
            }
            if (!downloading && Date.now() - started > 5000) {
              // 真拉过又停了：downloading 类消失可能是拉满瞬间
              // downloaded 还没挂上、或节点重渲染，连续 15 秒都没
              // 回来才判中断，期间原生侧若已拉满/保存中/回传中
              // 还会再宽限（v1.4.22 误标失败）
              stoppedPolls++;
              if (stoppedPolls >= 15 || Date.now() - started > 1800000) {
                clearInterval(docWatch);
                docWatch = null;
                docPost({type: 'document-stopped', downloaded: false});
              }
            }
          }, 1000);
        } catch (err) {}
      }, true);
    })();
    """#

    /// 在每个页面（含 iframe）里：监听资源加载、fetch / XHR 请求和 video / audio 元素，
    /// 地址像音视频（扩展名或 m3u8）就发回来；blob: / data: 地址无法下载，跳过
    static let sniffScript = """
    (function(){
      if (window.__cloudnSniff) return; window.__cloudnSniff = true;
      var seen = {};
      var rx = /\\.(m3u8|mp4|m4v|mov|webm|flv|mkv|mp3|m4a|aac|wav|ogg|flac|opus)(\\?|#|$)/i;
      function report(u, fromMedia){
        try {
          if (!u || typeof u !== 'string') return;
          if (u.indexOf('blob:') === 0 || u.indexOf('data:') === 0) return;
          u = new URL(u, location.href).href;
          if (seen[u]) return;
          if (!fromMedia && !rx.test(u) && !/mime_type=video|mime_type=application\\/x-mpegurl/i.test(u)) return;
          seen[u] = 1;
          window.webkit.messageHandlers.cloudnSniff.postMessage({url: u, page: location.href, title: document.title || ''});
        } catch (e) {}
      }
      try { new PerformanceObserver(function(list){ list.getEntries().forEach(function(e){ report(e.name, false); }); })
              .observe({entryTypes: ['resource']}); } catch (e) {}
      try { (performance.getEntriesByType('resource') || []).forEach(function(e){ report(e.name, false); }); } catch (e) {}
      var originalFetch = window.fetch;
      if (originalFetch) {
        window.fetch = function(input){
          try { report(typeof input === 'string' ? input : (input && input.url), false); } catch (e) {}
          return originalFetch.apply(this, arguments);
        };
      }
      var originalOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url){
        try { report(String(url), false); } catch (e) {}
        return originalOpen.apply(this, arguments);
      };
      setInterval(function(){
        try {
          document.querySelectorAll('video, audio, source').forEach(function(el){ report(el.currentSrc || el.src, true); });
        } catch (e) {}
      }, 1500);
      // 正片地址常写在页面源码 / 内嵌数据里（含 JSON 转义的斜杠），定时扫一遍
      var scans = 0;
      function scanPage(){
        try {
          var html = document.documentElement ? document.documentElement.outerHTML : '';
          if (html.length > 6000000) return;
          var re = /https?:(?:\\\\?\\/){2}[^"'\\s<>]+?\\.(?:m3u8|mp4|m4v)(?:\\?[^"'\\s<>]*)?/gi, m;
          while ((m = re.exec(html)) !== null) {
            report(m[0].replace(/\\\\\\//g, '/').replace(/\\\\u0026/gi, '&').replace(/&amp;/g, '&'), false);
          }
        } catch (e) {}
      }
      var scanTimer = setInterval(function(){ scanPage(); if (++scans >= 10) clearInterval(scanTimer); }, 3000);
      // 很多网站要点播放才去加载正片：页面加载完后把最大的那个视频静音播放一下
      window.addEventListener('load', function(){
        setTimeout(function(){
          try {
            if (window.top !== window) return;
            var best = null, area = 0;
            document.querySelectorAll('video').forEach(function(v){
              var r = v.getBoundingClientRect(); var a = r.width * r.height;
              if (a > area) { area = a; best = v; }
            });
            if (best && best.paused && area > 40000) {
              best.muted = true;
              var p = best.play(); if (p && p.catch) p.catch(function(){});
            }
          } catch (e) {}
          scanPage();
        }, 1500);
      });
    })();
    """

    /// 录制 MSE 视频流：钩住 MediaSource.addSourceBuffer / SourceBuffer.appendBuffer。
    /// 平时只报告出现了哪些 SourceBuffer（并记住各自最近的初始化段）；应用开始录制后，
    /// 每次追加的数据按 ≤512KB 一片转成 base64 发回（中途开始录制时先补发初始化段）。
    /// 原始字符串：脚本里的反斜杠不需要转义
    static let mseScript = #"""
    (function(){
      if (window.__cloudnMSE) return; window.__cloudnMSE = true;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cloudnMSE;
      if (!handler) return;
      var PIECE = 512 * 1024;
      var frameKey = Math.random().toString(36).slice(2, 10);
      var nextId = 1;
      var session = 0;
      function post(msg){ try { handler.postMessage(msg); } catch (e) {} }
      function owner(proto, name){
        while (proto && !Object.prototype.hasOwnProperty.call(proto, name)) proto = Object.getPrototypeOf(proto);
        return proto;
      }
      function bytesOf(data){
        try {
          if (data instanceof ArrayBuffer) return new Uint8Array(data);
          if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
        } catch (e) {}
        return null;
      }
      function isInit(u8){
        if (u8.length >= 8) {
          var t = String.fromCharCode(u8[4], u8[5], u8[6], u8[7]);
          if (t === 'ftyp' || t === 'moov') return true;
        }
        return u8.length >= 4 && u8[0] === 0x1A && u8[1] === 0x45 && u8[2] === 0xDF && u8[3] === 0xA3;
      }
      function b64(u8){
        var s = '', step = 0x8000;
        for (var i = 0; i < u8.length; i += step) s += String.fromCharCode.apply(null, u8.subarray(i, Math.min(u8.length, i + step)));
        return btoa(s);
      }
      function announce(info){
        post({type: 'sb', sb: info.id, mime: info.mime, page: location.href, title: document.title || ''});
      }
      function send(info, u8){
        var parts = Math.max(1, Math.ceil(u8.length / PIECE));
        for (var p = 0; p < parts; p++) {
          var piece = u8.subarray(p * PIECE, Math.min(u8.length, (p + 1) * PIECE));
          post({type: 'data', sb: info.id, mime: info.mime, seq: info.seq++, part: p, parts: parts, data: b64(piece)});
        }
      }
      function onAppend(sb, data){
        var info = sb.__cloudnInfo;
        if (!info) return;
        var u8 = bytesOf(data);
        if (!u8 || !u8.length) return;
        var init = isInit(u8);
        // 记住最近的初始化段：录制中途开始时先补发它，否则录到的媒体段无法播放
        if (init && u8.length <= 4 * 1024 * 1024) info.init = u8.slice();
        if (!session) return;
        if (info.session !== session) {
          info.session = session;
          if (!init && info.init) send(info, info.init);
        }
        send(info, u8);
      }
      function track(sb, mime){
        if (!sb || sb.__cloudnInfo) return;
        var info = {id: frameKey + '-' + (nextId++), mime: String(mime || ''), seq: 0, session: 0, init: null};
        try { Object.defineProperty(sb, '__cloudnInfo', {value: info, enumerable: false}); } catch (e) { sb.__cloudnInfo = info; }
        announce(info);
      }
      function patchAppend(proto){
        if (!proto || typeof proto.appendBuffer !== 'function' || proto.appendBuffer.__cloudn) return;
        var orig = proto.appendBuffer;
        var wrapped = function(data){
          // 先交给原方法：它抛错（如缓冲区满）时页面会重试，这次不能记
          var result = orig.apply(this, arguments);
          try { onAppend(this, data); } catch (e) {}
          return result;
        };
        wrapped.__cloudn = true;
        proto.appendBuffer = wrapped;
      }
      function patchChangeType(proto){
        if (!proto || typeof proto.changeType !== 'function' || proto.changeType.__cloudn) return;
        var orig = proto.changeType;
        var wrapped = function(type){
          var result = orig.apply(this, arguments);
          try {
            var info = this.__cloudnInfo;
            if (info) { info.mime = String(type || ''); info.init = null; announce(info); }
          } catch (e) {}
          return result;
        };
        wrapped.__cloudn = true;
        proto.changeType = wrapped;
      }
      function patchBuffer(proto){
        patchAppend(owner(proto, 'appendBuffer'));
        patchChangeType(owner(proto, 'changeType'));
      }
      function patchSource(proto){
        proto = owner(proto, 'addSourceBuffer');
        if (!proto || typeof proto.addSourceBuffer !== 'function' || proto.addSourceBuffer.__cloudn) return;
        var orig = proto.addSourceBuffer;
        var wrapped = function(mime){
          var sb = orig.apply(this, arguments);
          try { patchBuffer(Object.getPrototypeOf(sb)); track(sb, mime); } catch (e) {}
          return sb;
        };
        wrapped.__cloudn = true;
        proto.addSourceBuffer = wrapped;
      }
      ['MediaSource', 'ManagedMediaSource', 'WebKitMediaSource'].forEach(function(name){
        try { if (window[name] && window[name].prototype) patchSource(window[name].prototype); } catch (e) {}
      });
      ['SourceBuffer', 'ManagedSourceBuffer'].forEach(function(name){
        try { if (window[name] && window[name].prototype) patchBuffer(window[name].prototype); } catch (e) {}
      });
      // 应用通过它开始（录制编号）/ 停止（0）录制
      window.__cloudnSetRecord = function(n){ session = Number(n) || 0; };
    })();
    """#
}

#if DEBUG
extension SnifferBrowser {
    /// 截图模式：直接放进演示用的媒体与 MSE 轨道（已探测完成），不等网页真的播放
    func loadDemo(_ list: [(url: String, kind: SniffedMedia.Kind, info: MediaProbeResult)], mse: [String: String] = [:]) {
        for entry in list where !seen.contains(entry.url) {
            seen.insert(entry.url)
            var media = SniffedMedia(url: entry.url, kind: entry.kind, page: currentURL, title: title)
            media.info = entry.info
            media.probing = false
            medias.append(media)
        }
        mseTracks.merge(mse) { $1 }
    }
}
#endif

/// WKUserContentController 强引用消息处理者：中间隔一层弱引用，避免浏览器状态永远释放不掉
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

private struct SnifferWebView: UIViewRepresentable {
    let browser: SnifferBrowser

    func makeUIView(context: Context) -> WKWebView { browser.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
