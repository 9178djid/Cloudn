# Telegram 原生核心（可选 dylib）

Telegram 下载有两条路线：

- **网页版（默认）**：隐藏 WebK 页面拉取，不需要任何额外文件，速度慢（288MB 实测约 656 KB/s）。
- **原生核心（可选）**：用户下载 `CloudnTGCore.dylib`，签名时注入，应用用 TDLib（MTProto 多连接大分片）直接下载，预期数 MB/s 量级；限制保存的频道也能下。不注入的人 IPA 零增重，自动走网页版。

## 组成

| 部分 | 位置 |
|---|---|
| 加载器（dlopen 两个候选位置、版本校验、失败回退） | `Cloudn/Services/TGCoreLoader.swift` |
| tdjson 封装 + 授权状态机 | `Cloudn/Services/TDLibClient.swift` |
| t.me 链接解析、相册、downloadFile 进度接入下载列表 | `Cloudn/Services/TelegramNativeDownloader.swift` |
| 设置页（状态 / 下载核心 / SHA-256 / 凭据 / 登录） | `Cloudn/Views/Settings/TelegramCoreSettingsView.swift` |
| dylib 构建脚本 + shim + 导出符号清单 | `Tools/TGCore/` |
| dylib 构建 CI（手动触发） | `.github/workflows/tgcore.yml` |

dylib 由 Swiftgram/TDLibFramework 的 ios-arm64 静态库重链接而成，只导出
`td_create_client_id / td_send / td_receive / td_execute /
td_set_log_message_callback / cloudn_tgcore_version`，系统依赖只有
libc++ / libz，最低 iOS 17.0，install name `@rpath/CloudnTGCore.dylib`。
接口版本号在 shim 里（当前 1），本体只接受同版本；接口不变时旧 dylib
跨 App 版本复用，不必每个版本重下。

## 凭据

api_id / api_hash 由用户自己在 my.telegram.org 申请，填进 App 设置
（api_hash 存钥匙串）。**绝不写进代码、仓库或 dylib**——公开仓库里的
api_hash 会被刷爆并连累账号。

## 构建与发布核心

1. GitHub Actions 手动运行 **TG Core** workflow（默认 TDLibFramework
   1.8.71-96f502d3，zip SHA-256 已校验）。
2. 只产 artifact 时下载检查；填 `release_tag`（已有 Release）会把
   `CloudnTGCore.dylib` + `CloudnTGCore.dylib.sha256` 附到该 Release。
3. 应用内「设置 → Telegram 原生核心 → 下载 TG 核心」从 Releases 里
   找这两个附件。文件可以走 GitHub 镜像下载，但校验值走直连
   GitHub API 返回的资产 digest 独立获取，不走镜像；不一致时应用内
   直接报错并删除文件，不给注入。拦截只能在注入前做：全能签注入时
   不校验 SHA-256，装好后重签又改变了文件字节，事后无法比对。

## 用户注入步骤

1. 应用内下载核心，分享到全能签（或在「文件」App 的 Cloudn →
   TelegramCore 里找到它）。
2. 签名时在「添加第三方库 (dylib, framework, deb)」里选该文件，
   注入目录选 **Frameworks/**（根目录本体也认，但 Frameworks/ 更规范）。
3. 装好后进「设置 → Telegram 原生核心」，状态应为「已安装 · 接口 v1」，
   填 api_id / api_hash 后登录（手机号验证码 / 两步验证 / 二维码）。
4. 粘贴 t.me 消息链接即走原生下载；相册会逐个下载全部文件。

## 真机待验证（初版）

- 全能签注入后 dylib 是否被同 Team 重签、加的是 `LC_LOAD_DYLIB` 还是
  weak（决定 dylib 损坏时是启动崩还是优雅降级回退网页版）。
- 签名配置能否记住第三方库选择（每次更新是否要重选 dylib）。
- 登录全流程（验证码、两步验证、二维码）、私密频道 / 限制保存频道、
  相册、document / video / photo 各下一次，核对进度、取消、完成落盘。
- 速度实测（同一文件与网页版对比）。

最坏情况：重签时不注入即恢复网页版，数据不受影响。

## 通行密钥登录为什么不做

TDLib 有 `getAuthenticationPasskeyParameters` / `checkAuthenticationPasskey`，
但官方通行密钥的 RP ID 是 `telegram.org`，Telegram 官方文档明确非官方
App 目前无法使用通行密钥（服务器不允许其它 RP ID，改 origin 会被
`PASSKEY_ORIGIN_MISMATCH` 拒绝）；iOS 调用还要求 Associated Domains
关联 `telegram.org`，自签应用拿不到。用户在官方 Telegram 创建的通行密钥
只能在官方 App / 网页使用。Cloudn 用二维码登录替代；Telegram 若对
第三方客户端开放通行密钥，再在设置页加按钮接入，状态机无需改动。
