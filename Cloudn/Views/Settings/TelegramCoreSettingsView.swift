// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import CryptoKit
import SwiftUI

/// 设置 → Telegram 原生核心：核心状态、下载 dylib、注入说明、
/// api_id / api_hash 填写与原生登录。核心是可选的：不注入时这里只是说明，
/// Telegram 下载照常走网页版。
struct TelegramCoreSettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var coreStatus: TGCoreLoader.Status = .notInstalled
    @State private var downloadingCore = false
    @State private var downloadedCore: URL?
    @State private var downloadedSHA256: String?
    @State private var expectedSHA256: String?
    /// 校验值是否来自直连 GitHub API 的资产 digest（与镜像下载相互独立）
    @State private var verifiedIndependently = false
    @State private var coreDownloadError: String?
    @State private var phone = ""
    @State private var code = ""
    @State private var password = ""

    private var client: TDLibClient { app.telegramNative.client }

    var body: some View {
        @Bindable var settings = app.settings
        Form {
            Group {
                statusSection(settings: settings)
                downloadSection
                credentialsSection(settings: settings)
                loginSection
            }
            .listRowBackground(Color.surface)
        }
        .scrollContentBackground(.hidden)
        .readableWidth()
        .background(Color.paper)
        .navigationTitle("Telegram 原生核心")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            coreStatus = TGCoreLoader.probe()
            // 核心已注入且凭据齐备时，进页面就启动客户端看登录状态；
            // 没注入 / 没填凭据不启动，零开销
            startClientIfPossible()
        }
    }

    // MARK: 核心状态

    @ViewBuilder
    private func statusSection(settings: AppSettings) -> some View {
        Section {
            LabeledContent("核心状态", value: coreStatus.title)
            if case .loadFailed(let detail) = coreStatus {
                Text(detail).font(.footnote).foregroundStyle(Color.clayInk)
                    .textSelection(.enabled)
            }
            if let connection = client.connectionState, client.isStarted {
                LabeledContent("连接状态", value: connection)
            }
            Toggle("优先原生下载", isOn: Binding(
                get: { settings.telegramNativeEnabled },
                set: { settings.telegramNativeEnabled = $0 }
            ))
        } header: {
            Text("状态")
        } footer: {
            Text(coreStatus.isUsable
                 ? "核心已注入。登录后粘贴 t.me 消息链接会走原生下载（多连接大分片）；关闭上面的开关则始终走网页版。"
                 : "核心是可选的：不注入时 Telegram 下载走网页版，速度较慢。注入后原生下载快得多，限制保存的频道也能下。")
        }
    }

    // MARK: 下载核心

    private var downloadSection: some View {
        Section {
            Button {
                downloadCore()
            } label: {
                HStack {
                    Label(downloadedCore == nil ? "下载 TG 核心" : "重新下载 TG 核心", glyph: .download)
                    Spacer()
                    if downloadingCore { Spinner(size: 18) }
                }
            }
            .disabled(downloadingCore)

            if let downloadedCore {
                ShareLink(item: downloadedCore) {
                    Label("分享到全能签", glyph: .share)
                }
                if let downloadedSHA256 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA-256").font(.footnote).foregroundStyle(Color.ink2)
                        Text(downloadedSHA256).font(.monoSmall).foregroundStyle(Color.ink)
                            .textSelection(.enabled)
                        if expectedSHA256 != nil && verifiedIndependently {
                            Text("已与 GitHub 官方校验值比对一致（校验值直连 GitHub 获取，不走镜像），可以注入")
                                .font(.footnote).foregroundStyle(Color.success)
                        } else if expectedSHA256 != nil {
                            Text("只与同渠道下载的校验文件比对一致；镜像若同时篡改文件和校验值查不出来，注入前请到 GitHub 发布页手动核对上面的 SHA-256")
                                .font(.footnote).foregroundStyle(Color.clayInk)
                        } else {
                            Text("没有拿到校验值，注入前请到 GitHub 发布页手动核对上面的 SHA-256")
                                .font(.footnote).foregroundStyle(Color.clayInk)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            if let coreDownloadError {
                Text(coreDownloadError).font(.footnote).foregroundStyle(Color.clayInk)
            }
        } header: {
            Text("下载与注入")
        } footer: {
            Text("""
            注入步骤：1. 点上面下载核心；2. 分享到全能签（或在「文件」App 里找到它）；\
            3. 签名 Cloudn 时在「添加第三方库 (dylib, framework, deb)」里选这个文件，注入目录选 Frameworks/；\
            4. 装好后回到这里，状态应显示「已安装」。注入前请核对 SHA-256 与发布页一致。\
            以后更新 App 时核心不用重下，签名时继续选同一个文件即可；不注入就恢复网页版，数据不受影响。
            """)
        }
    }

    private func downloadCore() {
        downloadingCore = true
        coreDownloadError = nil
        Task { @MainActor in
            defer { downloadingCore = false }
            do {
                let result = try await TGCoreRelease.download(mirror: app.settings.githubMirror)
                downloadedCore = result.file
                downloadedSHA256 = result.sha256
                expectedSHA256 = result.expectedSHA256
                verifiedIndependently = result.verifiedIndependently
                app.show(result.verifiedIndependently
                         ? "TG 核心已下载并通过校验，分享到全能签注入"
                         : "TG 核心已下载，但校验值不是独立获取的，注入前请手动核对")
            } catch {
                coreDownloadError = error.localizedDescription
            }
        }
    }

    // MARK: api 凭据

    @ViewBuilder
    private func credentialsSection(settings: AppSettings) -> some View {
        Section {
            TextField("api_id（数字）", text: Binding(
                get: { settings.telegramAPIID },
                set: { settings.telegramAPIID = $0 }
            ))
            .keyboardType(.numberPad)
            .autocorrectionDisabled()
            SecureField("api_hash", text: Binding(
                get: { settings.telegramAPIHash },
                set: { settings.telegramAPIHash = $0 }
            ))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            Link(destination: URL(string: "https://my.telegram.org/apps")!) {
                HStack {
                    Text("去 my.telegram.org 申请").foregroundStyle(Color.ink)
                    Spacer()
                    IconView(.share, size: 14).foregroundStyle(Color.ink3)
                }
            }
            if client.isStarted {
                Button("改了凭据？关闭客户端后重新启动") { client.close() }
            } else if coreStatus.isUsable && settings.hasTelegramAPICredentials {
                Button("启动原生客户端") { startClientIfPossible() }
            }
        } header: {
            Text("API 凭据")
        } footer: {
            Text("api_id / api_hash 由你自己在 my.telegram.org 申请，只保存在这台设备上（api_hash 存钥匙串），不会写进应用或上传。不要把自己的 api_hash 发给别人。")
        }
    }

    private func startClientIfPossible() {
        guard coreStatus.isUsable, app.settings.hasTelegramAPICredentials,
              let apiID = Int(app.settings.telegramAPIID.trimmingCharacters(in: .whitespaces)) else { return }
        client.start(apiID: apiID, apiHash: app.settings.telegramAPIHash)
    }

    // MARK: 登录

    @ViewBuilder
    private var loginSection: some View {
        Section {
            if !coreStatus.isUsable {
                Text("注入核心后才能在这里登录。").foregroundStyle(Color.ink2)
            } else if !app.settings.hasTelegramAPICredentials {
                Text("先填上面的 api_id / api_hash，再登录。").foregroundStyle(Color.ink2)
            } else {
                loginControls
            }
            if let error = client.lastError {
                Text(error).font(.footnote).foregroundStyle(Color.clayInk)
                    .textSelection(.enabled)
            }
        } header: {
            Text("原生登录")
        } footer: {
            Text("原生登录与网页版登录互相独立。登录状态保存在本机，退出登录后原生下载自动回退网页版。")
        }
    }

    @ViewBuilder
    private var loginControls: some View {
        switch client.authState {
        case .notStarted, .closed:
            Button("启动原生客户端") { startClientIfPossible() }
        case .waitParameters:
            HStack {
                Text("正在连接 Telegram…")
                Spacer()
                Spinner(size: 18)
            }
        case .waitPhone:
            TextField("手机号（带国家码，如 +86…）", text: $phone)
                .keyboardType(.phonePad)
                .autocorrectionDisabled()
            Button("发送验证码") { client.submitPhone(phone) }
                .disabled(phone.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("改用二维码登录") { client.requestQRCode() }
        case .waitCode(let hint):
            if !hint.isEmpty {
                Text(hint).font(.footnote).foregroundStyle(Color.ink2)
            }
            TextField("验证码", text: $code)
                .keyboardType(.numberPad)
                .autocorrectionDisabled()
            Button("确认验证码") { client.submitCode(code) }
                .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
        case .waitPassword(let hint):
            if !hint.isEmpty {
                Text("密码提示：\(hint)").font(.footnote).foregroundStyle(Color.ink2)
            }
            SecureField("两步验证密码", text: $password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("确认密码") { client.submitPassword(password) }
                .disabled(password.isEmpty)
        case .waitQR(let link):
            Text("用已登录 Telegram 的设备扫码，或复制链接到那台设备打开确认。")
                .font(.footnote).foregroundStyle(Color.ink2)
            Text(link).font(.monoSmall).textSelection(.enabled)
            Button("复制登录链接") {
                Clipboard.copy(link)
                app.show("已复制登录链接")
            }
            Button("改用手机号登录") { client.close() }
        case .waitRegistration:
            Text("这个手机号还没有注册 Telegram。初版不支持注册，请换已注册的号码（关闭客户端后重新启动）。")
                .foregroundStyle(Color.ink2)
            Button("关闭客户端") { client.close() }
        case .waitEmail:
            Text("这个账号需要邮箱验证，初版暂不支持。请先在官方客户端完成邮箱绑定后再试。")
                .foregroundStyle(Color.ink2)
            Button("关闭客户端") { client.close() }
        case .ready:
            LabeledContent("已登录", value: client.meName ?? "Telegram 账号")
            Button("退出原生登录", role: .destructive) { client.logOut() }
        case .loggingOut:
            HStack {
                Text("正在退出…")
                Spacer()
                Spinner(size: 18)
            }
        case .unknown(let type):
            Text("未知的登录状态：\(type)").foregroundStyle(Color.ink2)
            Button("关闭客户端") { client.close() }
        }
    }
}

/// 从 GitHub Releases 里找 CloudnTGCore.dylib 并下载到文档目录
enum TGCoreRelease {
    struct Result {
        let file: URL
        let sha256: String
        let expectedSHA256: String?
        /// expectedSHA256 来自直连 GitHub API 的资产 digest 时为 true：
        /// 文件可以走镜像下载，校验值不走镜像，镜像篡改文件会被查出来
        let verifiedIndependently: Bool
    }

    static func download(mirror: String) async throws -> Result {
        let api = URL(string: "https://api.github.com/repos/\(UpdateChecker.repository)/releases?per_page=20")!
        var request = URLRequest(url: api)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let releases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw CloudnError("查询核心发布失败，请检查网络 / 代理后重试")
        }

        var coreURL: String?
        var checksumURL: String?
        // GitHub API 直连返回的资产 digest（sha256:…）：独立于镜像的校验值。
        // 上面的 releases 查询始终直连 api.github.com，不走镜像。
        var apiDigest: String?
        for release in releases {
            let assets = release["assets"] as? [[String: Any]] ?? []
            for asset in assets {
                guard let name = asset["name"] as? String,
                      let url = asset["browser_download_url"] as? String else { continue }
                if name == TGCoreLoader.libraryName {
                    coreURL = url
                    if let digest = asset["digest"] as? String, digest.hasPrefix("sha256:") {
                        apiDigest = String(digest.dropFirst("sha256:".count))
                    }
                }
                if name == TGCoreLoader.libraryName + ".sha256" { checksumURL = url }
            }
            if coreURL != nil { break }
        }
        guard let coreURL, let downloadURL = URL(string: GitHubMirror.apply(coreURL, prefix: mirror)) else {
            throw CloudnError("发布页还没有 TG 核心（CloudnTGCore.dylib），等核心发布后再来下载")
        }

        let (tempFile, downloadResponse) = try await URLSession.shared.download(from: downloadURL)
        guard (downloadResponse as? HTTPURLResponse)?.statusCode == 200 else {
            throw CloudnError("核心下载失败（HTTP \((downloadResponse as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        // 先在临时文件上校验，通过了才移进文档目录替换旧核心：
        // 校验失败删的是临时文件，之前下载好的核心不受影响
        let actual = try sha256(of: tempFile)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent("TelegramCore", isDirectory: true)
        let destination = directory.appendingPathComponent(TGCoreLoader.libraryName)
        func installVerified() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tempFile, to: destination)
        }
        // 优先用 API digest 校验：不一致直接报错并删掉文件，不给注入机会。
        // 全能签注入时不会校验 SHA-256，装好后重签又改变了文件字节，
        // 所以拦截只能在下载完成、注入之前做。
        if let apiDigest {
            guard apiDigest.lowercased() == actual.lowercased() else {
                try? FileManager.default.removeItem(at: tempFile)
                throw CloudnError("核心校验失败，已删除下载的文件，不要注入。期望 SHA-256 \(apiDigest)，实际 \(actual)。可能是镜像篡改或下载损坏，请换网络或关掉镜像后重新下载")
            }
            try installVerified()
            return Result(file: destination, sha256: actual,
                          expectedSHA256: apiDigest, verifiedIndependently: true)
        }
        // 没有 API digest 时退回校验文件比对（与文件同渠道，只能防下载损坏，
        // 防不了镜像同时篡改两者），界面会明确提示手动核对
        var expected: String?
        if let checksumURL, let url = URL(string: GitHubMirror.apply(checksumURL, prefix: mirror)),
           let (checksumData, _) = try? await URLSession.shared.data(from: url),
           let text = String(data: checksumData, encoding: .utf8) {
            expected = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        }
        if let expected, expected.lowercased() != actual.lowercased() {
            try? FileManager.default.removeItem(at: tempFile)
            throw CloudnError("核心校验失败，已删除下载的文件，不要注入。期望 SHA-256 \(expected)，实际 \(actual)，请重新下载")
        }
        try installVerified()
        return Result(file: destination, sha256: actual,
                      expectedSHA256: expected, verifiedIndependently: false)
    }

    /// 分块算 SHA-256，不把几十 MB 的核心整块读进内存
    private static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
