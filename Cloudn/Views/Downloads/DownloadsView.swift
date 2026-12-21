// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit

struct DownloadsView: View {
    @Environment(AppModel.self) private var app
    @State private var filter: Filter = .all
    @State private var previewURL: URL?
    @State private var selecting = false
    /// 要导出到「文件」App 的文件（非空时弹出系统导出界面）
    @State private var exportURLs: [URL] = []
    @State private var selection = Set<UUID>()
    @State private var deleting: DownloadItem?
    @State private var confirmClear = false
    @State private var refreshing = Set<UUID>()
    /// 速度曲线的采样单独放在一个可观察对象里：只有汇总卡片读它，每秒采样不会让整个列表重绘
    @State private var speed = SpeedSampler()
    /// 展开的分组
    @State private var expanded = Set<UUID>()
    /// 正在看调试信息的任务
    @State private var debugging: DownloadItem?
    /// 已完成任务的文件信息（长按菜单用），按任务缓存，列表刷新时不查磁盘
    @State private var fileFacts = FileFactsCache()
    /// Telegram 后台直下失败后，兜底打开页面手动下的链接
    @State private var telegramManualURL: String?
    /// 相册媒体勾选界面是否打开（关掉不取消，进度卡片可重开，5 分钟超时才取消）
    @State private var telegramPickerShown = false

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部", active = "进行中", done = "已完成", failed = "失败"
        var id: String { rawValue }
    }

    private var items: [DownloadItem] {
        let all = app.downloads.items
        switch filter {
        case .all: return all
        case .active: return all.filter { $0.status != .completed }
        case .done: return all.filter { $0.status == .completed }
        case .failed: return all.filter { $0.status == .failed }
        }
    }

    /// 同一批次的任务收成一组（按首次出现的位置排列），其余单独成行
    private var entries: [DownloadEntry] {
        var result: [DownloadEntry] = []
        var grouped: [UUID: [DownloadItem]] = [:]
        var order: [DownloadGroup] = []
        for item in items {
            if let group = item.request.group {
                if grouped[group.id] == nil {
                    order.append(group)
                    result.append(.group(group, []))
                }
                grouped[group.id, default: []].append(item)
            } else {
                result.append(.single(item))
            }
        }
        return result.map { entry in
            guard case .group(let g, _) = entry else { return entry }
            let members = grouped[g.id] ?? []
            // 只剩一个任务的批次不必折叠
            return members.count == 1 ? .single(members[0]) : .group(g, members)
        }
    }

    /// 一个任务一张卡片：点按打开文件 / 暂停 / 继续，左滑删除，右滑暂停 / 继续，长按是全部操作；多选模式下点按勾选。
    /// 卡片底色画在行内容上（不是列表的行背景），左右滑时整张卡片带着圆角一起移动
    private func row(_ item: DownloadItem, inset: CGFloat = 0) -> some View {
        let on = selection.contains(item.id)
        let save = selecting ? nil : saveAction(item)
        return HStack(spacing: 12) {
            if selecting {
                SelectMark(on: on).transition(.move(edge: .leading).combined(with: .opacity))
            }
            DownloadRow(item: item, refreshing: refreshing.contains(item.id), showsControl: !selecting, save: save,
                        onRetryExternal: { retryTelegram(item) })
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(on ? Color.claySoft.opacity(0.5) : Color.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(on ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.hairline), lineWidth: on ? 1.5 : 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture { selecting ? toggle([item.id]) : primaryAction(item) }
        // 读屏：整张卡片读成一项，多选时报「已选定」
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selecting && on ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction { selecting ? toggle([item.id]) : primaryAction(item) }
        .accessibilityActions {
            if let save { Button(save.label, action: save.action) }
        }
        .contextMenu { menu(item) }
        .rowDialog(item.displayName, isPresented: presenting($deleting) { $0.id == item.id }) {
            if item.status == .completed {
                Button("删除任务和文件", role: .destructive) { app.downloads.remove(item, deleteFile: true) }
                Button("仅删除记录") { app.downloads.remove(item, deleteFile: false) }
            } else {
                Button("删除任务", role: .destructive) { app.downloads.remove(item, deleteFile: true) }
            }
        }
        // 不用 destructive 角色：那会让列表立刻播放「删除这一行」的动画，确认框随行一起消失、行又弹回来和别的卡片重叠
        .modifier(SwipeAction(edge: .trailing, action: selecting ? nil : SwipeAction.Item(title: "删除", glyph: .trash, tint: Color.swipeDestructive) {
            deleting = item
        }))
        .modifier(SwipeAction(edge: .leading, action: selecting ? nil : leadingAction(item)))
        .listRowInsets(EdgeInsets(top: 4, leading: 16 + inset, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    /// 已完成任务行尾的「保存」：图片 / 视频保存到相册，其他文件保存到「文件」；多文件种子（目录）不给
    private func saveAction(_ item: DownloadItem) -> DownloadRow.Save? {
        guard item.status == .completed, let facts = fileFacts.facts(for: item, resolve: { app.downloads.fileURL(item) }),
              !facts.isDirectory else { return nil }
        let url = facts.url
        if facts.canSaveToPhotos {
            return DownloadRow.Save(toPhotos: true, label: facts.isLivePhoto ? "保存为实况照片" : "保存到相册") {
                Task {
                    do { app.show(try await MediaTools.saveToPhotosSmart(url)) } catch { app.show(error.localizedDescription, error: true) }
                }
            }
        }
        return DownloadRow.Save(toPhotos: false, label: "保存到「文件」") { exportURLs = [url] }
    }

    /// 右滑：下载中给「暂停」，暂停 / 失败给「继续」，已完成没有（不注册空的右滑，免得出现错位的按钮）
    private func leadingAction(_ item: DownloadItem) -> SwipeAction.Item? {
        if item.isExternal {
            // 外部任务右滑是取消（真停页面拉取），不叫暂停；
            // 失败的给重试：回来源重新触发，已下分段续传不重拉
            if item.status.isActive {
                return SwipeAction.Item(title: "取消", glyph: .close, tint: Color.swipeDestructive) { app.downloads.pause(item) }
            }
            if item.status == .failed {
                return SwipeAction.Item(title: "重试", glyph: .refresh, tint: Color.swipePositive) { retryTelegram(item) }
            }
            return nil
        }
        if item.status.isActive {
            return SwipeAction.Item(title: "暂停", glyph: .pause, tint: Color.swipeNeutral) { app.downloads.pause(item) }
        }
        if item.needsFreshLink {
            return SwipeAction.Item(title: "重试", glyph: .refresh, tint: Color.swipePositive) { refresh(item) }
        }
        if item.status == .paused || item.status == .failed {
            return SwipeAction.Item(title: "继续", glyph: .play, tint: Color.swipePositive) { app.downloads.resume(item) }
        }
        return nil
    }

    /// 一组任务的标题卡片：点按展开 / 收起，展开后成员卡片略向内缩进；多选模式下点标题勾选整组
    private func groupHeader(_ group: DownloadGroup, _ members: [DownloadItem]) -> some View {
        let open = expanded.contains(group.id)
        let ids = Set(members.map(\.id))
        let allOn = ids.isSubset(of: selection)
        return HStack(spacing: 12) {
            if selecting { SelectMark(on: allOn) }
            // 完成数、合计按整组算：筛选（如「进行中」）只决定展开后列出哪些，不该让标题变成「0/2 已完成」
            GroupHeader(title: group.title, items: app.downloads.itemsByGroup[group.id] ?? [])
            Spacer(minLength: 0)
            IconView(.chevronRight, size: 14)
                .foregroundStyle(Color.ink3)
                .rotationEffect(.degrees(open ? 90 : 0))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture { tapGroup(group.id, ids: ids, allOn: allOn, open: open) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selecting && allOn ? [.isButton, .isSelected] : [.isButton])
        .accessibilityHint(selecting ? "" : (open ? "收起" : "展开"))
        .accessibilityAction { tapGroup(group.id, ids: ids, allOn: allOn, open: open) }
        .contextMenu { groupMenu(members) }
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func tapGroup(_ id: UUID, ids: Set<UUID>, allOn: Bool, open: Bool) {
        if selecting {
            if allOn { selection.subtract(ids) } else { selection.formUnion(ids) }
        } else {
            withAnimation(.snappy(duration: 0.25)) {
                if open { expanded.remove(id) } else { expanded.insert(id) }
            }
        }
    }

    @ViewBuilder
    private func groupMenu(_ members: [DownloadItem]) -> some View {
        Button { app.downloads.resume(members.filter { $0.status == .paused || $0.status == .failed }) } label: {
            Label("全部继续", glyph: .play)
        }
        Button { app.downloads.pause(members.filter(\.status.isActive)) } label: { Label("全部暂停", glyph: .pause) }
        Menu {
            Button("删除任务和文件", role: .destructive) { app.downloads.remove(members, deleteFile: true) }
            Button("仅删除记录") { app.downloads.remove(members, deleteFile: false) }
        } label: { Label("删除这一组", glyph: .trash) }
    }

    /// Telegram 后台直下进度 / 失败卡片（不打开页面，进度只在这里看）
    private var telegramBackgroundCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if app.telegramBackground.running {
                HStack(spacing: 8) {
                    if app.telegramBackground.pendingChoices == nil { Spinner(size: 14) }
                    Text(app.telegramBackground.status ?? "正在下载 Telegram 媒体…")
                        .font(.subheadline).foregroundStyle(Color.ink).lineLimit(2)
                    Spacer(minLength: 8)
                    if app.telegramBackground.pendingChoices != nil {
                        Button("选择媒体") { telegramPickerShown = true }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(TextLinkButtonStyle())
                    }
                    Button("取消") { app.telegramBackground.cancel() }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(TextLinkButtonStyle())
                }
            } else if let failure = app.telegramBackground.failure {
                Text(failure.message).font(.subheadline).foregroundStyle(Color.ink)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    Button("打开页面手动下") {
                        telegramManualURL = failure.url
                        app.telegramBackground.dismissFailure()
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(TextLinkButtonStyle())
                    Button("关闭") { app.telegramBackground.dismissFailure() }
                        .font(.subheadline)
                        .buttonStyle(TextLinkButtonStyle())
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    var body: some View {
        NavigationStack {
            List {
                if app.telegramBackground.running || app.telegramBackground.failure != nil {
                    telegramBackgroundCard.plainListRow(top: 4, bottom: 6)
                }
                if !app.downloads.items.isEmpty {
                    SummaryCard(items: app.downloads.items, sampler: speed)
                        .plainListRow(top: 4, bottom: 6)
                    filterChips
                        .plainListRow(top: 4, bottom: 8)
                }
                if items.isEmpty { emptyState.plainListRow(top: 0, bottom: 0) }
                ForEach(entries) { entry in
                    switch entry {
                    case .single(let item):
                        row(item)
                    case .group(let group, let members):
                        groupHeader(group, members)
                        if expanded.contains(group.id) {
                            ForEach(members) { row($0, inset: 14) }
                        }
                    }
                }
                Color.clear.frame(height: selecting ? 96 : 16).plainListRow(top: 0, bottom: 0)
            }
            .listStyle(.plain)
            #if DEBUG
            // 截图模式：只看进行中、展开所有分组（看分组里的失败任务）
            .task {
                guard ScreenshotMode.screen == .downloadsGroup else { return }
                filter = .active
                for _ in 0..<50 where expanded.isEmpty {
                    expanded = Set(app.downloads.items.compactMap { $0.request.group?.id })
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            #endif
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .readableWidth()
            .background(Color.paper)
            .navigationTitle("下载")
            .fullScreenCover(item: Binding(get: { telegramManualURL.map { TelegramManualTarget(url: $0) } },
                                           set: { telegramManualURL = $0?.url })) { SnifferView(url: $0.url) }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if selecting {
                        // 按当前筛选下的任务判断（selection 里可能还留着别的筛选下选中的、或已被删掉的任务）
                        let visible = Set(items.map(\.id))
                        let allOn = !visible.isEmpty && visible.isSubset(of: selection)
                        Button(allOn ? "全不选" : "全选") {
                            if allOn { selection.subtract(visible) } else { selection.formUnion(visible) }
                        }
                        .disabled(visible.isEmpty)
                        Button("完成") { withAnimation(.snappy(duration: 0.25)) { selecting = false; selection = [] } }.fontWeight(.semibold)
                    } else {
                        Menu {
                            Button { withAnimation(.snappy(duration: 0.25)) { selecting = true } } label: { Label("选择", glyph: .checkCircle) }
                            Button { app.downloads.resumeAll() } label: { Label("全部继续", glyph: .play) }
                                .disabled(!app.downloads.items.contains { $0.status == .paused || $0.status == .failed })
                            Button { app.downloads.pauseAll() } label: { Label("全部暂停", glyph: .pause) }
                                .disabled(!app.downloads.items.contains { $0.status.isActive })
                            Button(role: .destructive) { confirmClear = true } label: {
                                Label("清除已完成记录", glyph: .trash)
                            }
                            .disabled(!app.downloads.items.contains { $0.status == .completed })
                        } label: { Image(icon: .more).foregroundStyle(Color.ink) }
                        .accessibilityLabel("更多")
                        .disabled(app.downloads.items.isEmpty)
                        .rowDialog("清除已完成的记录？", isPresented: $confirmClear, message: "只清除列表里的记录，已下载的文件保留") {
                            Button("清除记录", role: .destructive) { app.downloads.clearFinished() }
                        }
                    }
                }
            }
            .exportPicker(urls: $exportURLs) { done in
                guard done else { return }
                app.show("已保存到「文件」")
                withAnimation(.snappy(duration: 0.25)) { selecting = false; selection = [] }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    selectionBar
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .padding(.bottom, 8)
                        .bottomBarBackdrop()
                }
            }
            .sensoryFeedback(.selection, trigger: selection)
            .task { await speed.run(app.downloads) }
            .fullScreenCover(item: Binding(get: { previewURL.map(IdentifiedURL.init) }, set: { previewURL = $0?.url })) { item in
                FilePreviewView(url: item.url)
            }
            .sheet(item: $debugging) { item in
                DownloadDebugView(itemId: item.id)
            }
            .sheet(isPresented: $telegramPickerShown) {
                if let choices = app.telegramBackground.pendingChoices {
                    TelegramMediaPicker(choices: choices,
                                        truncated: app.telegramBackground.choicesTruncated) { selected in
                        telegramPickerShown = false
                        app.telegramBackground.confirmSelection(selected)
                    } onCancel: {
                        telegramPickerShown = false
                        app.telegramBackground.cancel()
                    }
                }
            }
            .onChange(of: app.telegramBackground.pendingChoices != nil) { _, pending in
                // 枚举完成自动弹出勾选；用户关掉后进度卡片上有「选择媒体」可重开
                if pending { telegramPickerShown = true }
                else { telegramPickerShown = false }
            }
        }
    }

    /// 多选时底部的浮动操作条
    private var selectionBar: some View {
        let chosen = app.downloads.items.filter { selection.contains($0.id) }
        let canPause = chosen.contains { $0.status.isActive }
        let canResume = chosen.contains { $0.status == .paused || $0.status == .failed }
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chosen.isEmpty ? "未选择" : "已选 \(chosen.count) 项").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                    .contentTransition(.numericText())
                let size = chosen.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }
                if size > 0 { Text(ByteFormat.string(size)).font(.figuresSmall).foregroundStyle(Color.ink3) }
            }
            Spacer(minLength: 0)
            let files = chosen.filter { $0.status == .completed }.compactMap { app.downloads.fileURL($0) }
            if !files.isEmpty {
                Button { exportURLs = files } label: { IconView(.folder, size: 16) }
                    .buttonStyle(CircleIconButtonStyle(size: 40))
                    .accessibilityLabel("保存到「文件」")
            }
            if canResume {
                Button { app.downloads.resume(chosen.filter { $0.status == .paused || $0.status == .failed }) } label: {
                    IconView(.play, size: 16)
                }
                .buttonStyle(CircleIconButtonStyle(size: 40))
                .accessibilityLabel("继续所选")
            }
            if canPause {
                Button { app.downloads.pause(chosen.filter(\.status.isActive)) } label: { IconView(.pause, size: 16) }
                    .buttonStyle(CircleIconButtonStyle(size: 40))
                    .accessibilityLabel("暂停所选")
            }
            Menu {
                Button("删除任务和文件", role: .destructive) { removeSelected(deleteFiles: true) }
                Button("仅删除记录") { removeSelected(deleteFiles: false) }
            } label: {
                HStack(spacing: 6) { Image(icon: .trash); Text("删除") }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.surface)
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .background(Color.clayInk, in: Capsule())
            }
            .disabled(chosen.isEmpty)
            .opacity(chosen.isEmpty ? 0.5 : 1)
        }
        .padding(.leading, 18)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(Color.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(Color.hairline, lineWidth: 1) }
        .floatingShadow()
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func toggle(_ ids: [UUID]) {
        for id in ids {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        }
    }

    private func removeSelected(deleteFiles: Bool) {
        let chosen = app.downloads.items.filter { selection.contains($0.id) }
        app.downloads.remove(chosen, deleteFile: deleteFiles)
        app.show("已删除 \(chosen.count) 个任务")
        withAnimation(.snappy(duration: 0.25)) {
            selection = []
            selecting = false
        }
    }

    private var filterChips: some View {
        let all = app.downloads.items
        var completed = 0
        var failed = 0
        for item in all {
            if item.status == .completed { completed += 1 }
            else if item.status == .failed { failed += 1 }
        }
        let active = all.count - completed
        // 大字号下三个胶囊放不下一行：可以横向滑动，文字不截断
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FilterChip(title: "全部 \(all.count)", selected: filter == .all) { filter = .all }
                FilterChip(title: "进行中 \(active)", selected: filter == .active) { filter = .active }
                FilterChip(title: "已完成 \(completed)", selected: filter == .done) { filter = .done }
                // 有失败的才出现：失败多了不用在「进行中」里翻
                if failed > 0 || filter == .failed {
                    FilterChip(title: "失败 \(failed)", selected: filter == .failed) { filter = .failed }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .sensoryFeedback(.selection, trigger: filter)
    }

    private var emptyTitle: String {
        switch filter {
        case .all: return "还没有下载"
        case .active: return "没有进行中的任务"
        case .done: return "还没有完成的任务"
        case .failed: return "没有失败的任务"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            IconView(.download, size: 28).foregroundStyle(Color.ink3)
            Text(emptyTitle)
                .font(.cardTitle)
                .foregroundStyle(Color.ink)
            if filter == .all {
                Text("在「解析」页粘贴链接即可开始").font(.footnote).foregroundStyle(Color.ink2)
                Button("去解析") { app.selectedTab = .resolve }
                    .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                    .padding(.top, 4)
            } else {
                Button("查看全部任务") { filter = .all }
                    .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func primaryAction(_ item: DownloadItem) {
        switch item.status {
        case .completed:
            // 文件被「文件」App 删掉或挪走时，给个说明而不是打开一个空预览
            guard let url = app.downloads.fileURL(item), FileManager.default.fileExists(atPath: url.path) else {
                app.show("找不到文件，可能已被移动或删除", error: true)
                return
            }
            if url.hasDirectoryPath || Self.isDirectory(url) { Self.revealInFiles(url) } else { previewURL = url }
        case .running, .queued:
            // 外部任务点整行不取消（防误触停掉大文件）：取消走行尾键/右滑/长按菜单
            if !item.isExternal { app.downloads.pause(item) }
        case .failed where item.needsFreshLink: refresh(item)
        case .paused, .failed:
            if !item.isExternal { app.downloads.resume(item) }
        case .merging: break
        }
    }

    @ViewBuilder
    private func menu(_ item: DownloadItem) -> some View {
        // 文件信息按任务缓存：菜单内容随列表一起构建，不能每次刷新都查磁盘
        if item.status == .completed, let facts = fileFacts.facts(for: item, resolve: { app.downloads.fileURL(item) }) {
            let url = facts.url
            if facts.isDirectory {
                Button { Self.revealInFiles(url) } label: { Label("在「文件」中查看", glyph: .folder) }
            } else {
                Button { previewURL = url } label: { Label("打开", glyph: .eye) }
            }
            ShareLink(item: url) { Label("分享 / 保存到「文件」", glyph: .share) }
            if facts.canSaveToPhotos {
                Button {
                    Task {
                        do { app.show(try await MediaTools.saveToPhotosSmart(url)) } catch { app.show(error.localizedDescription, error: true) }
                    }
                } label: { Label(facts.isLivePhoto ? "保存为实况照片" : "保存到相册", glyph: .image) }
            }
        } else if item.isExternal {
            if item.status.isActive {
                Button(role: .destructive) { app.downloads.pause(item) } label: { Label("取消下载", glyph: .close) }
            }
            if item.status == .failed {
                Button { retryTelegram(item) } label: { Label("重试（续传已下部分）", glyph: .refresh) }
            }
        } else {
            if item.status.isActive {
                Button { app.downloads.pause(item) } label: { Label("暂停", glyph: .pause) }
            } else {
                Button { app.downloads.resume(item) } label: { Label("继续", glyph: .play) }
            }
            if item.request.canRefresh {
                Button { refresh(item) } label: { Label("重新获取直链并继续", glyph: .refresh) }
            }
        }
        Button { Clipboard.copy(item.request.url); app.show("已复制下载地址") } label: {
            Label("复制下载地址", glyph: .link)
        }
        Button { debugging = item } label: { Label("调试信息", glyph: .doc) }
        // 删除放在二级菜单里：选中具体方式就是确认，不再额外弹确认框
        Menu {
            if item.status == .completed {
                Button("删除任务和文件", role: .destructive) { app.downloads.remove(item, deleteFile: true) }
                Button("仅删除记录") { app.downloads.remove(item, deleteFile: false) }
            } else {
                Button("删除任务", role: .destructive) { app.downloads.remove(item, deleteFile: true) }
            }
        } label: { Label("删除", glyph: .trash) }
    }

    /// 多文件种子下完是一个目录：QuickLook 打不开，交给「文件」App 打开那个位置
    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func revealInFiles(_ url: URL) {
        guard let target = URL(string: "shareddocuments://" + url.path) else { return }
        UIApplication.shared.open(target)
    }

    /// Telegram 任务重试：消息链接走后台直下重新触发，手动页来的
    /// 打开原页面再点一次；两种都靠续传 bitmap 只补没下的分段
    private func retryTelegram(_ item: DownloadItem) {
        let url = item.request.url
        if SnifferBrowser.isTelegramMessageLink(url) {
            app.telegramBackground.start(url: url, downloads: app.downloads) { message, isError in
                app.show(message, error: isError)
            }
        } else {
            telegramManualURL = url.isEmpty ? "https://web.telegram.org/k/" : url
        }
    }

    private func refresh(_ item: DownloadItem) {
        refreshing.insert(item.id)
        Task {
            defer { refreshing.remove(item.id) }
            do {
                try await app.downloads.refreshLink(item)
                app.show("已重新获取直链")
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }
}

/// 已完成任务的文件信息缓存：是否目录、能否存相册、是否实况照片。
/// 普通类、不参与界面观察，构建菜单时读写不会触发刷新；文件位置变了（移到外部文件夹）就重新查
@MainActor
final class FileFactsCache {
    struct Facts {
        let url: URL
        let isDirectory: Bool
        let canSaveToPhotos: Bool
        let isLivePhoto: Bool
    }

    private struct Entry {
        let location: String?
        let facts: Facts?
    }

    private var entries: [UUID: Entry] = [:]

    func facts(for item: DownloadItem, resolve: () -> URL?) -> Facts? {
        let location = item.outputPath ?? item.exportedTo
        if let entry = entries[item.id], entry.location == location { return entry.facts }
        let facts = resolve().map { url in
            let canSave = MediaTools.canSaveToPhotos(url)
            return Facts(url: url, isDirectory: DownloadsView.isDirectory(url), canSaveToPhotos: canSave,
                         isLivePhoto: canSave && LivePhoto.pair(for: url) != nil)
        }
        entries[item.id] = Entry(location: location, facts: facts)
        return facts
    }
}

/// 条件化的左右滑操作：没有操作时不注册该方向的滑动
private struct SwipeAction: ViewModifier {
    struct Item {
        let title: String
        let glyph: Glyph
        let tint: Color
        let run: () -> Void
    }

    let edge: HorizontalEdge
    let action: Item?

    func body(content: Content) -> some View {
        if let action {
            content.swipeActions(edge: edge, allowsFullSwipe: false) {
                Button(action: action.run) { Label(action.title, glyph: action.glyph) }
                    .tint(action.tint)
            }
        } else {
            content
        }
    }
}

private extension View {
    /// plain 列表里不带行底色、分隔线的一行，左右与卡片对齐
    func plainListRow(top: CGFloat, bottom: CGFloat) -> some View {
        self
            .listRowInsets(EdgeInsets(top: top, leading: 16, bottom: bottom, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

enum DownloadEntry: Identifiable {
    case single(DownloadItem)
    case group(DownloadGroup, [DownloadItem])

    var id: String {
        switch self {
        case .single(let item): return item.id.uuidString
        case .group(let g, _): return "g-" + g.id.uuidString
        }
    }
}

/// 每秒记一次总速度，给速度曲线用；没有任务在下时清空
@MainActor
@Observable
final class SpeedSampler {
    private(set) var samples: [Double] = []

    func run(_ store: DownloadStore) async {
        while !Task.isCancelled {
            let running = store.items.filter { $0.status == .running }
            if running.isEmpty {
                if !samples.isEmpty { samples = [] }
            } else {
                samples.append(running.reduce(0) { $0 + $1.speed })
                if samples.count > 48 { samples.removeFirst(samples.count - 48) }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// 顶部汇总：总速度、预计剩余时间、速度曲线、总进度
private struct SummaryCard: View {
    let items: [DownloadItem]
    let sampler: SpeedSampler

    var body: some View {
        let active = items.filter { $0.status.isActive }
        let speed = items.filter { $0.status == .running }.reduce(0) { $0 + $1.speed }
        let total = active.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }
        let received = active.reduce(Int64(0)) { $0 + $1.receivedBytes }
        let done = items.filter { $0.status == .completed }
        VStack(alignment: .leading, spacing: 12) {
            if active.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(items.contains { $0.status == .failed } ? "有任务未完成" : "全部完成")
                        .font(.cardTitle)
                        .foregroundStyle(Color.ink)
                    Spacer()
                    Text("\(done.count) 个 · \(ByteFormat.string(done.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }))")
                        .font(.figures)
                        .foregroundStyle(Color.ink2)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(ByteFormat.speed(speed))
                        .font(.serif(26, relativeTo: .title))
                        .foregroundStyle(Color.ink)
                        .contentTransition(.numericText())
                        .animation(.snappy, value: speed)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        let eta = speed > 0 && total > received ? Humanize.eta(Double(total - received) / speed) : ""
                        Text(eta.isEmpty ? "\(active.count) 个进行中" : eta).font(.subheadline.weight(.medium)).foregroundStyle(Color.ink)
                        if !eta.isEmpty { Text("\(active.count) 个进行中").font(.caption).foregroundStyle(Color.ink3) }
                    }
                }
                Sparkline(values: sampler.samples)
                    .frame(height: 40)
                if total > 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressLine(value: Double(received) / Double(total))
                        Text("\(ByteFormat.string(received)) / \(ByteFormat.string(total))").font(.figuresSmall).foregroundStyle(Color.ink3)
                    }
                }
            }
        }
        .padding(16)
        .card()
    }
}

/// 速度曲线：最近几十秒的总速度，填充一层淡色
private struct Sparkline: View {
    let values: [Double]

    var body: some View {
        GeometryReader { geo in
            let peak = max(values.max() ?? 0, 1)
            let points = values.enumerated().map { index, v in
                CGPoint(x: values.count > 1 ? geo.size.width * CGFloat(index) / CGFloat(values.count - 1) : geo.size.width,
                        y: geo.size.height * (1 - CGFloat(v / peak) * 0.9))
            }
            ZStack {
                if points.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: geo.size.height))
                        points.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: points[points.count - 1].x, y: geo.size.height))
                        p.closeSubpath()
                    }
                    .fill(.tint.opacity(0.10))
                    Path { p in p.addLines(points) }
                        .stroke(.tint, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                } else {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: geo.size.height - 1))
                        p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height - 1))
                    }
                    .stroke(Color.hairline, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                }
            }
            .animation(.easeOut(duration: 0.6), value: values)
        }
        .accessibilityHidden(true)
    }
}

enum Humanize {
    /// 剩余时间说成人话
    static func eta(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        if seconds < 10 { return "马上就好" }
        if seconds < 60 { return "不到 1 分钟" }
        if seconds < 3600 { return "还剩约 \(Int((seconds / 60).rounded())) 分钟" }
        if seconds > 86400 * 2 { return "还要很久" }
        let h = Int(seconds / 3600)
        let m = Int((seconds - Double(h) * 3600) / 60)
        return m > 0 ? "还剩约 \(h) 小时 \(m) 分" : "还剩约 \(h) 小时"
    }
}

/// 分组标题：名称 + 完成数 + 合计进度
private struct GroupHeader: View {
    let title: String
    let items: [DownloadItem]

    var body: some View {
        let done = items.filter { $0.status == .completed }.count
        let failed = items.filter { $0.status == .failed }.count
        let total = items.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }
        let received = items.reduce(Int64(0)) { $0 + ($1.status == .completed ? max(0, $1.totalBytes) : $1.receivedBytes) }
        HStack(spacing: 12) {
            FileIcon(name: title, isDirectory: true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Color.ink).lineLimit(1)
                if done < items.count {
                    ProgressLine(value: total > 0 ? min(1, Double(received) / Double(total)) : Double(done) / Double(max(1, items.count)))
                }
                HStack(spacing: 8) {
                    Text("\(done)/\(items.count) 已完成")
                    if failed > 0 { Text("\(failed) 个失败").foregroundStyle(Color.clayInk) }
                    if total > 0 { Text(ByteFormat.string(total)) }
                }
                .font(.figuresSmall)
                .foregroundStyle(Color.ink3)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct DownloadRow: View {
    /// 已完成任务的行尾操作：保存到相册或「文件」
    struct Save {
        let toPhotos: Bool
        /// 读屏与无障碍操作用的完整说法
        let label: String
        let action: () -> Void
    }

    let item: DownloadItem
    var refreshing = false
    var showsControl = true
    var save: Save?
    /// 失败的 Telegram 任务行尾重试（续传已下分段）
    var onRetryExternal: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 12) {
            FileIcon(name: item.displayName, isDirectory: isFolder)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.displayName)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.ink)
                if item.status != .completed {
                    if let fraction = item.fraction {
                        ProgressLine(value: fraction, tint: item.status == .paused ? Color.ink2 : (item.status == .failed ? Color.clayInk : nil))
                    } else if item.status == .running || item.status == .merging {
                        ProgressLine(value: nil)
                    }
                }
                // 辅助字号下状态、来源、大小各占一行
                AdaptiveStack(spacing: typeSize.isAccessibilitySize ? 2 : 6) {
                    Text(statusText).foregroundStyle(statusColor)
                        .fontWeight(isTransferring ? .medium : nil)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        .minimumScaleFactor(0.85)
                        .layoutPriority(1)
                    // 下载中这一行只放速度与剩余时间，来源在排队、暂停、失败、完成时再显示
                    if !item.request.source.isEmpty && !isTransferring {
                        Text(typeSize.isAccessibilitySize ? item.request.source : "· \(item.request.source)").lineLimit(1).truncationMode(.tail)
                    }
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    Text(sizeText).monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(Color.ink3)
                if item.status == .failed, let message = item.errorMessage {
                    // 直链失效的：说清点重试会自动换链（平台原文让人「重新解析」，其实不必）
                    Text(item.needsFreshLink ? "\(message.prefix(8)) · 直链已失效，点重试会重新获取" : message)
                        .font(.caption2).foregroundStyle(Color.clayInk).lineLimit(3)
                }
                if let exported = item.exportedTo {
                    Label("已移到：\(exported)", glyph: .folder).font(.caption2).foregroundStyle(Color.ink3).lineLimit(2)
                }
            }
            if showsControl {
                if let save {
                    // 下载完成后最常做的一步放在行尾，不用长按找菜单
                    Button(action: save.action) {
                        HStack(spacing: 4) {
                            IconView(save.toPhotos ? .image : .folder, size: 14)
                            Text("保存")
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 32)
                        .overlay { Capsule().strokeBorder(Color.hairline, lineWidth: 1) }
                        .expandedHitArea(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(save.label)
                } else {
                    DownloadStateControl(item: item, busy: refreshing || item.status == .merging) {
                        onRetryExternal?()
                    }
                }
            }
        }
        .padding(.vertical, 4)
        // 下载页里看着任务完成时轻轻一下（行尾换成「保存」，进度环不在了，所以放在整行上）
        .sensoryFeedback(.success, trigger: item.status) { old, new in DownloadStateControl.justCompleted(old, new) }
    }

    private var isTransferring: Bool { item.status == .running || item.status == .merging }

    /// 多文件种子：产物是目录
    private var isFolder: Bool {
        item.outputPath?.hasSuffix("/") == true
    }

    private var statusText: String {
        if case .torrent = item.request.kind, item.status == .running {
            if item.totalBytes <= 0 { return "获取种子信息 · " + (item.note ?? "已连接 \(item.peers) 个节点") }
            let eta = item.totalBytes > item.receivedBytes && item.speed > 0
                ? " · " + Humanize.eta(Double(item.totalBytes - item.receivedBytes) / item.speed) : ""
            return ByteFormat.speed(item.speed) + " · \(item.peers) 个节点" + eta
        }
        switch item.status {
        case .queued: return "排队中"
        case .running:
            let eta = item.totalBytes > item.receivedBytes && item.speed > 0
                ? " · " + Humanize.eta(Double(item.totalBytes - item.receivedBytes) / item.speed) : ""
            if item.isExternal { return "Telegram 下载中 " + ByteFormat.speed(item.speed) + eta }
            if item.backgrounded { return "后台下载中 " + ByteFormat.speed(item.speed) }
            if item.segmentsTotal > 0 { return "分片 \(item.segmentsDone)/\(item.segmentsTotal)" }
            if case .dash = item.request.kind { return (item.phase == 0 ? "视频轨 " : "音轨 ") + ByteFormat.speed(item.speed) }
            return ByteFormat.speed(item.speed) + eta
        case .paused: return item.isExternal ? "已中断" : "已暂停"
        case .merging: return item.isExternal ? "Telegram 保存中" : "合并中"
        case .failed: return "失败"
        case .completed: return item.finishedAt.map { $0.formatted(.relative(presentation: .named)) } ?? "已完成"
        }
    }

    private var statusColor: Color {
        switch item.status {
        case .failed: return Color.clayInk
        case .paused: return Color.ink2
        case .completed: return Color.ink3
        default: return Color.ink2
        }
    }

    private var sizeText: String {
        if item.status == .completed || item.totalBytes <= 0 {
            return item.receivedBytes > 0 ? ByteFormat.string(item.receivedBytes) : ""
        }
        if case .dash = item.request.kind { return ByteFormat.string(item.receivedBytes) }
        return "\(ByteFormat.string(item.receivedBytes)) / \(ByteFormat.string(item.totalBytes))"
    }
}


private struct TelegramManualTarget: Identifiable {
    let url: String
    var id: String { url }
}

/// 相册媒体勾选：共 N 个、默认全选，可全选/全不选，确认后只下载勾选的。
/// 下拉关掉不取消任务（进度卡片可重开）；点「取消」才放弃整单。
private struct TelegramMediaPicker: View {
    let choices: [TelegramBackgroundDownloader.MediaChoice]
    let truncated: Bool
    let onConfirm: (Set<String>) -> Void
    let onCancel: () -> Void
    @State private var selected: Set<String>

    init(choices: [TelegramBackgroundDownloader.MediaChoice], truncated: Bool,
         onConfirm: @escaping (Set<String>) -> Void, onCancel: @escaping () -> Void) {
        self.choices = choices
        self.truncated = truncated
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        _selected = State(initialValue: Set(choices.map(\.mid)))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(truncated
                         ? "这个链接的相册超过 20 个媒体，只列出前 20 个，勾选要下载的"
                         : "这个链接有 \(choices.count) 个媒体，勾选要下载的")
                        .font(.subheadline).foregroundStyle(Color.ink2)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                        ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                            cell(index: index, choice: choice)
                        }
                    }
                }
                .padding(16)
            }
            .background(Color.paper)
            .navigationTitle("选择媒体")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selected.count == choices.count ? "全不选" : "全选") {
                        selected = selected.count == choices.count ? [] : Set(choices.map(\.mid))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消", role: .destructive) { onCancel() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    onConfirm(selected)
                } label: {
                    Text(selected.isEmpty ? "未选择媒体" : "下载所选 \(selected.count) 个")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(PillButtonStyle(kind: .primary, height: 48))
                .disabled(selected.isEmpty)
                .opacity(selected.isEmpty ? 0.5 : 1)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .bottomBarBackdrop()
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func cell(index: Int, choice: TelegramBackgroundDownloader.MediaChoice) -> some View {
        let on = selected.contains(choice.mid)
        return Button {
            if on { selected.remove(choice.mid) } else { selected.insert(choice.mid) }
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let data = choice.thumbnail, let image = UIImage(data: data) {
                            Image(uiImage: image).resizable().scaledToFill()
                        } else {
                            ZStack {
                                Color.surface
                                IconView(choice.kind == "video" ? .video
                                         : choice.kind == "file" ? .doc
                                         : choice.kind == "audio" ? .music : .image, size: 28)
                                    .foregroundStyle(Color.ink3)
                            }
                        }
                    }
                    .frame(height: 96)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .opacity(on ? 1 : 0.45)
                    SelectMark(on: on, size: 24).padding(6)
                }
                Text(choice.name.isEmpty ? "第 \(index + 1) 个 · \(choice.kindLabel)" : choice.name)
                    .font(.caption).foregroundStyle(Color.ink2)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("第 \(index + 1) 个，\(choice.kindLabel)\(on ? "，已选" : "，未选")")
    }
}
