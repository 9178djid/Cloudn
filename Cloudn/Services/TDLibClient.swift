// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation
import UIKit

/// TDLib `file` 对象里下载用到的字段
struct TDFile: Equatable {
    let id: Int
    /// 已知确切大小（字节），未知为 0
    let size: Int64
    /// 预期大小（字节），未知为 0
    let expectedSize: Int64
    let localPath: String
    let isDownloadingActive: Bool
    let isDownloadingCompleted: Bool
    /// 已下载字节数（local.downloaded_size）
    let downloadedSize: Int64

    var totalSize: Int64 { size > 0 ? size : expectedSize }

    init?(_ json: [String: Any]) {
        guard let id = TDJSON.int(json["id"]) else { return nil }
        self.id = id
        size = TDJSON.int64(json["size"]) ?? 0
        expectedSize = TDJSON.int64(json["expected_size"]) ?? 0
        let local = json["local"] as? [String: Any] ?? [:]
        localPath = local["path"] as? String ?? ""
        isDownloadingActive = local["is_downloading_active"] as? Bool ?? false
        isDownloadingCompleted = local["is_downloading_completed"] as? Bool ?? false
        downloadedSize = TDJSON.int64(local["downloaded_size"]) ?? 0
    }
}

/// tdjson 的 JSON 数值读取：TDLib 的 int64 在 JSON 里有时是数字、有时是字符串
enum TDJSON {
    static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber: return number.int64Value
        case let string as String: return Int64(string)
        default: return nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        int64(value).flatMap { Int(exactly: $0) }
    }
}

/// tdjson 的 Swift 封装 + 授权状态机。只处理用到的类型，不引入 TDLibKit 全集。
///
/// 生命周期：核心可用且填了 api_id/api_hash 后由设置页 / 原生下载入口显式
/// `start`，不在应用启动时常驻。接收循环是一条阻塞在 `td_receive` 的专用
/// 线程（TDLib 的标准用法），没有轮询计时器；客户端关闭后线程退出。
@MainActor
@Observable
final class TDLibClient {
    enum AuthState: Equatable {
        case notStarted
        /// 等本体送 setTdlibParameters（内部状态，界面显示「正在连接」）
        case waitParameters
        case waitPhone
        /// hint 是 TDLib 给的验证码投递说明（如已发送到其它设备）
        case waitCode(hint: String)
        /// hint 是两步验证密码提示（可能为空）
        case waitPassword(hint: String)
        /// 手机号未注册：初版不做注册，提示换已注册号码
        case waitRegistration
        case waitEmail
        /// 二维码登录链接（tg://login?token=…），用其它已登录设备扫码确认
        case waitQR(link: String)
        case ready
        case loggingOut
        case closed
        case unknown(String)

        var isReady: Bool { self == .ready }
        /// 需要用户在设置页完成登录动作
        var needsUserAction: Bool {
            switch self {
            case .waitPhone, .waitCode, .waitPassword, .waitRegistration, .waitEmail, .waitQR:
                return true
            default:
                return false
            }
        }
    }

    private(set) var authState: AuthState = .notStarted
    /// 最近一次请求错误（验证码错误、密码错误等），界面直接显示
    private(set) var lastError: String?
    /// 登录成功后的账号显示名（getMe），拿不到为 nil
    private(set) var meName: String?
    /// connectionState 的 @type 后缀，如 Ready / Connecting
    private(set) var connectionState: String?

    /// updateFile 回调（原生下载进度），在主线程调用
    @ObservationIgnored var onFileUpdate: ((TDFile) -> Void)?

    @ObservationIgnored private var symbols: TGCoreLoader.Symbols?
    @ObservationIgnored private var clientId: Int32 = 0
    @ObservationIgnored private var pendingParameters: [String: Any]?
    @ObservationIgnored private var continuations: [String: CheckedContinuation<[String: Any], Error>] = [:]
    /// 接收线程的停止开关（按代次隔离，关闭后重启不误停新线程）
    @ObservationIgnored private var receiveGeneration = 0
    @ObservationIgnored private var receiveStop: StopFlag?

    /// 接收线程读、主线程写的停止标记
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        func stop() { lock.lock(); stopped = true; lock.unlock() }
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    var isStarted: Bool { clientId != 0 && authState != .closed && authState != .notStarted }

    // MARK: 启动

    /// 启动客户端。核心不可用返回 false（调用方回退 WebK）；
    /// 已启动时重复调用无副作用（api 凭据变更需先关闭再启动，见设置页）。
    @discardableResult
    func start(apiID: Int, apiHash: String) -> Bool {
        if isStarted { return true }
        guard let symbols = TGCoreLoader.symbols else { return false }
        self.symbols = symbols

        // 只记错误级日志到 stderr，不落文件（TDLib 日志可能带账号信息）
        execute(["@type": "setLogVerbosityLevel", "new_verbosity_level": 1])

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cloudn/TDLib", isDirectory: true)
        let files = support.appendingPathComponent("files", isDirectory: true)
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)

        pendingParameters = [
            "@type": "setTdlibParameters",
            "use_test_dc": false,
            "database_directory": support.appendingPathComponent("database", isDirectory: true).path,
            "files_directory": files.path,
            "database_encryption_key": "",
            "use_file_database": true,
            "use_chat_info_database": true,
            "use_message_database": true,
            "use_secret_chats": false,
            "api_id": apiID,
            "api_hash": apiHash,
            "system_language_code": Locale.preferredLanguages.first ?? "zh-Hans",
            "device_model": UIDevice.current.model,
            "system_version": UIDevice.current.systemVersion,
            "application_version": AppModel.currentVersion,
        ]
        lastError = nil
        meName = nil
        authState = .waitParameters
        clientId = symbols.createClientId()
        receiveGeneration += 1
        receiveStop?.stop()
        let stop = StopFlag()
        receiveStop = stop
        startReceiveLoop(generation: receiveGeneration, symbols: symbols, stop: stop)
        Log.info("TG 原生客户端已启动（client \(clientId)）")
        return true
    }

    /// 关闭客户端（退出登录走 logOut；这里是停掉整个客户端，如改 api 凭据前）
    func close() {
        guard isStarted else { return }
        send(["@type": "close"])
    }

    private func startReceiveLoop(generation: Int, symbols: TGCoreLoader.Symbols, stop: StopFlag) {
        let thread = Thread { [weak self] in
            while !stop.isStopped {
                // td_receive 的返回指针只在下一次调用前有效，先拷成 String
                guard let pointer = symbols.receive(1.0) else { continue }
                let text = String(cString: pointer)
                Task { @MainActor [weak self] in
                    guard let self, self.receiveGeneration == generation else { return }
                    self.handle(text)
                }
            }
        }
        thread.name = "cloudn.tdlib.receive"
        thread.qualityOfService = .utility
        thread.start()
    }

    // MARK: 收发

    /// 发一个请求并等它的响应（用 @extra 对号）；error 响应转成 CloudnError
    func request(_ object: [String: Any], timeout: TimeInterval = 60) async throws -> [String: Any] {
        guard isStarted else { throw CloudnError("TG 原生核心未启动") }
        let extra = UUID().uuidString
        var payload = object
        payload["@extra"] = extra
        return try await withCheckedThrowingContinuation { continuation in
            continuations[extra] = continuation
            send(payload)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                guard let self, let pending = self.continuations.removeValue(forKey: extra) else { return }
                pending.resume(throwing: CloudnError("TG 请求超时，请检查代理后重试"))
            }
        }
    }

    /// 只发不等响应（授权动作的成败看状态机推进 + lastError）
    func send(_ object: [String: Any]) {
        guard let symbols, clientId != 0,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        text.withCString { symbols.send(clientId, $0) }
    }

    private func execute(_ object: [String: Any]) {
        guard let symbols,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        _ = text.withCString { symbols.execute($0) }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = json["@type"] as? String else { return }

        if let extra = json["@extra"] as? String, let continuation = continuations.removeValue(forKey: extra) {
            if type == "error" {
                continuation.resume(throwing: CloudnError(Self.errorMessage(json)))
            } else {
                continuation.resume(returning: json)
            }
            return
        }

        switch type {
        case "updateAuthorizationState":
            if let state = json["authorization_state"] as? [String: Any] { applyAuthState(state) }
        case "updateFile":
            if let fileJSON = json["file"] as? [String: Any], let file = TDFile(fileJSON) {
                onFileUpdate?(file)
            }
        case "updateConnectionState":
            if let state = json["state"] as? [String: Any], let name = state["@type"] as? String {
                connectionState = name.replacingOccurrences(of: "connectionState", with: "")
            }
        case "error":
            // 没有 @extra 的错误（如授权动作失败）：记下来给界面显示
            lastError = Self.errorMessage(json)
            Log.error("TG 原生错误：\(lastError ?? "")")
        default:
            break
        }
    }

    static func errorMessage(_ json: [String: Any]) -> String {
        let message = json["message"] as? String ?? "未知错误"
        let code = TDJSON.int(json["code"]) ?? 0
        return code == 0 ? message : "\(message)（\(code)）"
    }

    // MARK: 授权状态机

    private func applyAuthState(_ state: [String: Any]) {
        let type = state["@type"] as? String ?? ""
        switch type {
        case "authorizationStateWaitTdlibParameters":
            authState = .waitParameters
            if let parameters = pendingParameters {
                pendingParameters = nil
                // setTdlibParameters 的响应是 ok / error；error 多半是 api_id/api_hash 不对
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do { _ = try await self.request(parameters) }
                    catch { self.lastError = "启动失败：\(error.localizedDescription)，请核对 api_id / api_hash" }
                }
            }
        case "authorizationStateWaitPhoneNumber":
            authState = .waitPhone
        case "authorizationStateWaitCode":
            let info = state["code_info"] as? [String: Any]
            authState = .waitCode(hint: Self.codeHint(info))
        case "authorizationStateWaitPassword":
            authState = .waitPassword(hint: state["password_hint"] as? String ?? "")
        case "authorizationStateWaitRegistration":
            authState = .waitRegistration
        case "authorizationStateWaitEmailAddress", "authorizationStateWaitEmailCode":
            authState = .waitEmail
        case "authorizationStateWaitOtherDeviceConfirmation":
            authState = .waitQR(link: state["link"] as? String ?? "")
        case "authorizationStateReady":
            authState = .ready
            lastError = nil
            Log.info("TG 原生登录就绪")
            Task { @MainActor [weak self] in await self?.loadMe() }
        case "authorizationStateLoggingOut":
            authState = .loggingOut
        case "authorizationStateClosing":
            authState = .loggingOut
        case "authorizationStateClosed":
            authState = .closed
            meName = nil
            clientId = 0
            receiveGeneration += 1
            receiveStop?.stop()
            receiveStop = nil
            // 挂着的请求一并失败，不让调用方等到超时
            let pending = continuations
            continuations = [:]
            for continuation in pending.values {
                continuation.resume(throwing: CloudnError("TG 原生客户端已关闭"))
            }
            Log.info("TG 原生客户端已关闭")
        default:
            authState = .unknown(type)
        }
    }

    private static func codeHint(_ info: [String: Any]?) -> String {
        guard let type = (info?["type"] as? [String: Any])?["@type"] as? String else { return "" }
        switch type {
        case "authenticationCodeTypeTelegramMessage": return "验证码已发送到你其它已登录的 Telegram 设备"
        case "authenticationCodeTypeSms": return "验证码已通过短信发送"
        case "authenticationCodeTypeCall": return "验证码将通过电话告知"
        case "authenticationCodeTypeFlashCall": return "请留意来电号码"
        case "authenticationCodeTypeMissedCall": return "请留意未接来电号码"
        case "authenticationCodeTypeFragment": return "验证码已发送到 Fragment"
        default: return ""
        }
    }

    private func loadMe() async {
        guard let me = try? await request(["@type": "getMe"]) else { return }
        let first = me["first_name"] as? String ?? ""
        let last = me["last_name"] as? String ?? ""
        let username = (me["usernames"] as? [String: Any])?["editable_username"] as? String ?? ""
        let name = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
        meName = username.isEmpty ? (name.isEmpty ? nil : name) : "\(name) @\(username)"
    }

    // MARK: 登录动作（设置页调用）

    func submitPhone(_ phone: String) {
        lastError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.request([
                    "@type": "setAuthenticationPhoneNumber",
                    "phone_number": phone.trimmingCharacters(in: .whitespaces),
                ])
            } catch { self.lastError = error.localizedDescription }
        }
    }

    func submitCode(_ code: String) {
        lastError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.request([
                    "@type": "checkAuthenticationCode",
                    "code": code.trimmingCharacters(in: .whitespaces),
                ])
            } catch { self.lastError = error.localizedDescription }
        }
    }

    func submitPassword(_ password: String) {
        lastError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.request([
                    "@type": "checkAuthenticationPassword",
                    "password": password,
                ])
            } catch { self.lastError = error.localizedDescription }
        }
    }

    /// 改用二维码登录：链接在 waitQR 状态里给出
    func requestQRCode() {
        lastError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.request([
                    "@type": "requestQrCodeAuthentication",
                    "other_user_ids": [Int](),
                ])
            } catch { self.lastError = error.localizedDescription }
        }
    }

    func logOut() {
        lastError = nil
        send(["@type": "logOut"])
    }

    /// 等授权就绪（原生下载入口用）：已就绪立即返回 true；
    /// 需要用户登录动作或超时返回 false，调用方回退 WebK。
    /// 等待靠状态变化唤醒的短轮询只在这一小段时间存在，不常驻。
    func waitUntilReady(timeout: TimeInterval = 10) async -> Bool {
        if authState.isReady { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if authState.isReady { return true }
            if authState.needsUserAction || authState == .closed || authState == .notStarted { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return authState.isReady
    }
}
