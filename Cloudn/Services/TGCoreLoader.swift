// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation

/// Telegram 原生核心（可选 dylib）的加载器。
///
/// 核心不随 IPA 分发：用户在设置里下载 `CloudnTGCore.dylib`，签名时在全能签
/// 「添加第三方库」里注入。注入目录有两种选法（Frameworks/ 或应用根目录），
/// 这里两个位置都认。没注入、加载失败或接口版本不匹配时一律返回不可用，
/// 调用方回退现行 WebK 路线，应用本身不受影响（IPA 零增重）。
enum TGCoreLoader {
    /// dylib 里 shim 导出的接口版本号；本体只接受这个版本。
    /// 接口不变时旧 dylib 可跨 App 版本复用，接口真变了才升这里。
    static let supportedInterfaceVersion: Int32 = 1
    static let libraryName = "CloudnTGCore.dylib"

    enum Status: Equatable {
        /// 两个候选位置都没有这个文件
        case notInstalled
        /// 已加载且接口版本兼容
        case installed(interfaceVersion: Int32)
        /// 文件在、也加载了，但接口版本对不上
        case incompatible(interfaceVersion: Int32)
        /// 文件在但 dlopen / dlsym 失败（签名、架构等原因），detail 是 dlerror 原文
        case loadFailed(detail: String)

        var isUsable: Bool {
            if case .installed = self { return true }
            return false
        }

        var title: String {
            switch self {
            case .notInstalled: return "未安装核心"
            case .installed(let v): return "已安装 · 接口 v\(v)"
            case .incompatible(let v): return "版本不匹配 · 接口 v\(v)"
            case .loadFailed: return "核心加载失败"
            }
        }
    }

    /// tdjson 四符号 + shim 版本号。函数指针的生命周期与进程相同
    /// （dlopen 后不 dlclose：TDLib 内部有自己的线程，卸载不安全）。
    struct Symbols {
        typealias CreateClientId = @convention(c) () -> Int32
        typealias Send = @convention(c) (Int32, UnsafePointer<CChar>) -> Void
        typealias Receive = @convention(c) (Double) -> UnsafePointer<CChar>?
        typealias Execute = @convention(c) (UnsafePointer<CChar>) -> UnsafePointer<CChar>?
        typealias InterfaceVersion = @convention(c) () -> Int32

        let createClientId: CreateClientId
        let send: Send
        let receive: Receive
        let execute: Execute
        let interfaceVersion: Int32
    }

    private static let lock = NSLock()
    private static var cachedStatus: Status?
    private static var cachedSymbols: Symbols?

    /// 候选位置：Frameworks/ 优先，其次应用根目录（全能签注入目录两选项）
    static var candidateURLs: [URL] {
        let executable = Bundle.main.executableURL
            ?? Bundle.main.bundleURL.appendingPathComponent(Bundle.main.infoDictionary?["CFBundleExecutable"] as? String ?? "Cloudn")
        let appDirectory = executable.deletingLastPathComponent()
        return [
            appDirectory.appendingPathComponent("Frameworks/\(libraryName)"),
            appDirectory.appendingPathComponent(libraryName),
        ]
    }

    /// 探测并（在可用时）加载核心。结果缓存，整个进程只 dlopen 一次；
    /// 设置页和下载入口共用同一份状态，不重复加载。
    @discardableResult
    static func probe() -> Status {
        lock.lock()
        defer { lock.unlock() }
        if let cachedStatus { return cachedStatus }

        let status: Status
        let fm = FileManager.default
        guard let url = candidateURLs.first(where: { fm.fileExists(atPath: $0.path) }) else {
            status = .notInstalled
            cachedStatus = status
            return status
        }

        // RTLD_NOW：符号缺失在加载时就暴露，而不是下载到一半才崩；
        // RTLD_LOCAL：核心的符号不进全局表，避免和应用其它库撞名。
        guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else {
            status = .loadFailed(detail: lastDlError())
            cachedStatus = status
            Log.error("TG 核心加载失败（\(url.lastPathComponent)）：\(lastDlError())")
            return status
        }

        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let pointer = dlsym(handle, name) else { return nil }
            return unsafeBitCast(pointer, to: T.self)
        }

        guard let createClientId = symbol("td_create_client_id", as: Symbols.CreateClientId.self),
              let send = symbol("td_send", as: Symbols.Send.self),
              let receive = symbol("td_receive", as: Symbols.Receive.self),
              let execute = symbol("td_execute", as: Symbols.Execute.self),
              let version = symbol("cloudn_tgcore_version", as: Symbols.InterfaceVersion.self) else {
            status = .loadFailed(detail: "核心缺少必需符号：\(lastDlError())")
            cachedStatus = status
            Log.error("TG 核心缺少必需符号：\(lastDlError())")
            return status
        }

        let interfaceVersion = version()
        if interfaceVersion == supportedInterfaceVersion {
            cachedSymbols = Symbols(createClientId: createClientId, send: send,
                                    receive: receive, execute: execute,
                                    interfaceVersion: interfaceVersion)
            status = .installed(interfaceVersion: interfaceVersion)
            Log.info("TG 核心已加载：\(url.path)，接口 v\(interfaceVersion)")
        } else {
            // 版本不符就不留符号，免得上层误用旧接口
            status = .incompatible(interfaceVersion: interfaceVersion)
            Log.error("TG 核心接口版本不匹配：核心 v\(interfaceVersion)，本体需要 v\(supportedInterfaceVersion)")
        }
        cachedStatus = status
        return status
    }

    /// 已加载且版本兼容时的符号表；否则 nil（调用方回退 WebK）
    static var symbols: Symbols? {
        probe()
        lock.lock()
        defer { lock.unlock() }
        return cachedSymbols
    }

    private static func lastDlError() -> String {
        guard let message = dlerror() else { return "未知错误" }
        return String(cString: message)
    }
}
