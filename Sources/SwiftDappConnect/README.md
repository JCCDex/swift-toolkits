# SwiftDappConnect

`kotlin-toolkits` 中 `:dapp-connect` 模块的 Swift 移植：供 WKWebView 与 DApp 通过 `window.ethereum` / `window.ccdao` 进行连接、签名和交易，包括中间件层（EVM / SWTC）、账户/密钥/节点/NFT 提供者接口，以及 EIP-1193 provider JS 注入。

## 设计原则

1. **协议不变、平台适配**：DApp ↔ Native 之间的 postMessage 消息格式、nonce 请求队列、响应结构、方法名与 Kotlin 完全一致，只替换承载通道（Android `addJavascriptInterface` + `WebMessagePort` → iOS legacy `WKScriptMessageHandler` + `_ccdaoSettle(nonce, payload, token)` 回传）。
2. **行为对齐**：错误码（4001 / 4902 / -1）、强制 requestAccounts 回调（M-06）、origin 校验（M-05）、HD 根过滤、缓存窗口等行为逐一对齐 Kotlin 契约。
3. **Swift 化 API**：`suspend` → `async throws`，`Flow` → `AsyncStream`，线程约束 → `@MainActor`；签名 / DID 抽象为宿主注入的协议。

## 快速开始

```swift
import SwiftDappConnect
import WebKit

// 宿主提供 Provider 与签名能力
let eth = DAppConnectSdk.createEthMiddleware(
    accountProvider: accounts,
    secretProvider: secrets,
    nodeProvider: nodes,
    chainProvider: chainSwitcher,
    signing: walletSigning
)
let swtc = DAppConnectSdk.createSwtcMiddleware(
    accountProvider: accounts,
    secretProvider: secrets,
    nodeProvider: nodes,
    signing: walletSigning
)

let interface = DAppConnectSdk.createWebAppInterface(
    webView: webView,
    ethMiddleware: eth,
    swtcMiddleware: swtc,
    accountProvider: accounts,
    secretProvider: secrets
)

// 页面加载时：注入 provider + 初始化 JS
// （origin 无需接线：按消息从 frameInfo.securityOrigin 自动推导，见 M-05 / H1；
//   provider 必须带 interface.responseToken，native 回传才被信任，见 M1/M2）
webView.evaluateJavaScript(DAppConnectSdk.loadProviderJs(token: interface.responseToken))
webView.evaluateJavaScript(interface.loadInitJs(chainIdHex: "0x38", rpcUrl: "https://eth-rpc.example.com"))

// 账户切换后推送地址（实例方法自动带上 token）
webView.evaluateJavaScript(interface.loadAddressJs(address: newAddress, isSwtc: false))
```

> `createWebAppInterface` 会自动注册 `_tw_` 消息处理器并注入 `window._tw_` 适配脚本（对应设计稿 C-03 的 `installResponseChannel`），宿主无需额外调用。

## 模块结构

```text
Sources/SwiftDappConnect/
├── DAppConnectSdk.swift          // 统一入口：工厂 / JS 生成 / URL 安全
├── WebAppInterface.swift         // @MainActor 消息路由（legacy WKScriptMessageHandler + _ccdaoSettle 回传，token 鉴权）
├── NativeResponseChannel.swift   // {nonce, result|error} payload 构造
├── WebOrigin.swift               // origin 归一化 + WALLET_INTERNAL 哨兵
├── AsyncSequence+First.swift     // AsyncStream 取首个元素辅助
├── middleware/
│   ├── MiddlewareInterfaces.swift // Eth/Swtc 协议 + WalletSigning + DidSDK
│   ├── EthMiddleware.swift       // EVM 方法实现
│   └── SwtcMiddleware.swift      // SWTC 方法实现
├── provider/
│   ├── Interfaces.swift          // Account/Secret/Node/Chain/Nft Provider
│   └── CachingSecretProvider.swift
├── model/
│   ├── DAppMethod.swift
│   └── Models.swift              // ChainType / WalletAccount / Path / 错误 / RPC / NFT
└── Resources/
    └── ccdao-eip1193-provider-ios.js  // EIP-1193 provider（iOS 传输变体）
```

## 主要 API

| 类别 | API |
| --- | --- |
| 中间件工厂 | `createEthMiddleware(...)` / `createSwtcMiddleware(...)` |
| 桥接入口 | `createWebAppInterface(webView:...)`（自动注册 `_tw_` 与适配脚本） |
| JS 生成 | `loadProviderJs(token:)` / `loadInitJs(chainIdHex:rpcUrl:token:)` / `loadAddressJs(address:isSwtc:token:)` / `loadUpdateChainIdJs(...)` / `loadEip6963IconOverrideJs(...)`；`WebAppInterface` 提供同签名的实例方法（token 自动带上） |
| 安全 | `isSafeUrl(_:)` / `WebOrigin.normalize(_:)` / `WebOrigin.walletInternal` |
| Provider | `AccountProvider` / `SecretProvider` / `NodeProvider` / `ChainProvider` / `NftProvider` |
| 缓存 | `CachingSecretProvider`（5s 批次窗口 / 20s 上限 / clearCache） |

## 图片分享 / 保存相册（`ccdao_shareImage` / `ccdao_saveImage`）

与 Kotlin `dapp-connect` §2.6 对齐：DApp 经桥调用宿主分享与保存相册；SDK 只做协议、参数校验与错误码，平台能力由宿主实现 `ShareProvider` 并经 `DappWebViewHostConfig.shareProvider`（或构造 `WebAppInterface` 时注入）提供。

| 方法 | 参数 | 结果 |
| --- | --- | --- |
| `ccdao_shareImage` | `[{ channel: "wechat" \| "qq", image: base64 或 dataURL, title?: string }]` | `{ ok: true }` |
| `ccdao_saveImage` | `[{ image: base64 或 dataURL }]` | `{ ok: true }` |

- `image`：仅 PNG / JPEG；**标准带 padding 的 base64**（或 `data:image/(png|jpeg);base64,`）；解码后 ≤ 8 MiB；按 PNG IHDR / JPEG SOF 在完整位图解码前校验单边 ≤ 8192 px、宽×高 ≤ 32M px。
- `title` 按 Unicode scalar 截断到 64；`channel` / `image` / `title` 必须是 JSON 字符串（`title` 若出现且非字符串 → `-32602`）。
- 错误码：`-32602` 参数非法；`-32600` 整包过大；`32010` 未注入 `ShareProvider`；`32011` 目标 App 未安装；`32012` 相册权限被拒；`32013` 其他失败（含宿主分享超时）；`4001` 用户取消。
- 整包 `postMessage` 超过约 12 MiB：不做完整解析；前 4 KiB 能 peel 出 `network` + UUID `nonce`（不用 numeric `id`）时回 `-32600`。
- 宿主 `ShareProvider` 约 **125 s** 超时 → `32013`；provider JS 请求超时同为 **125 s**，对齐 DApp 分享 120 s。

## Notes

- **配置必填**：所有 Provider 与 `WalletSigning` / `DidSDK` 均由宿主注入，模块不依赖具体钱包实现（`SwiftVault` 可作 `SecretProvider` 后端）。
- **主线程约束**：`WebAppInterface` 与中间件标记 `@MainActor`；消息回传统一经 `evaluateJavaScript` 调 `window._ccdaoSettle(nonce, payload, token)`。
- **错误码**：`userRejected→4001`、`chainNotSupported→4902`、通用错误 `-1`。
- **安全**：仅接受主 frame 消息且 origin 按消息从 `frameInfo.securityOrigin` 推导（M-05 / H1）；native → JS 回传（响应与状态推送）校验 `interface.responseToken`，入口函数冻结、状态收进闭包，页面 JS 无法伪造（M1/M2）；原生内部取密钥用 `WebOrigin.walletInternal`（M-18）。
- **对 Kotlin 的显式改进**：provider JS 的 `requestQueue` 增加超时兜底（现 125 s）并防止 timer 泄漏；bridge 不可用统一回 `{code:-1,message}`。

## Design Docs

完整设计稿（Kotlin 架构解析、Swift 设计、通信协议与 JS、迁移与测试策略）：

[Docs/DappConnect-Swift/README.md](../../Docs/DappConnect-Swift/README.md)
