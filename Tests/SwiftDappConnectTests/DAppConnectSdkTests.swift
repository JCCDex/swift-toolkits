import Foundation
@testable import SwiftDappConnect
import Testing

@Test func `is safe url accepts valid urls`() {
    #expect(DAppConnectSdk.isSafeUrl("https://dapp.example.com"))
    #expect(DAppConnectSdk.isSafeUrl("http://dapp.example.com"))
    #expect(DAppConnectSdk.isSafeUrl("https://dapp.example.com:8443"))
    #expect(DAppConnectSdk.isSafeUrl("https://dapp.example.com/path?q=1"))
    #expect(DAppConnectSdk.isSafeUrl("https://dapp.jccdex.cn"))
}

@Test func `is safe url rejects unsafe urls`() {
    #expect(!DAppConnectSdk.isSafeUrl("file:///etc/passwd"))
    #expect(!DAppConnectSdk.isSafeUrl("javascript:alert(1)"))
    #expect(!DAppConnectSdk.isSafeUrl(""))
    #expect(!DAppConnectSdk.isSafeUrl("rtsp://example.com/stream")) // Swift 比 Kotlin WEB_URL 更严
}

@Test func `is safe url structured validation`() {
    // review P1#12：URLComponents 结构化校验——IPv6、端口边界、单标签、非法 scheme
    #expect(DAppConnectSdk.isSafeUrl("https://[::1]:8443/path"), "IPv6 host 放行")
    #expect(DAppConnectSdk.isSafeUrl("https://localhost:8443"), "单标签 + 合法端口放行（原正则拒绝单标签）")
    #expect(DAppConnectSdk.isSafeUrl("https://dapp.example.com:65535"), "端口上界放行")
    #expect(!DAppConnectSdk.isSafeUrl("https://dapp.example.com:0"), "端口 0 拒绝")
    #expect(!DAppConnectSdk.isSafeUrl("https://dapp.example.com:70000"), "端口越界拒绝")
    #expect(!DAppConnectSdk.isSafeUrl("https://dapp.example.com:abc"), "非数字端口拒绝")
    #expect(!DAppConnectSdk.isSafeUrl("ftp://dapp.example.com"), "非 http/https scheme 拒绝")
}

@Test func `load address js uses gated native dispatcher`() {
    let token = "tok-123"
    let evm = DAppConnectSdk.setAddress(address: "0xabc", isSwtc: false, token: token)
    #expect(evm.contains("_ccdaoNative"))
    #expect(evm.contains("'setAddress'"))
    #expect(evm.contains("\"0xabc\""))
    #expect(evm.contains("isSwtc: false"))
    #expect(evm.contains("\"tok-123\""))

    let swtc = DAppConnectSdk.setAddress(address: "abc", isSwtc: true, token: token)
    #expect(swtc.contains("isSwtc: true"))
}

@Test func `load init js embeds chain id and rpc url`() {
    let js = DAppConnectSdk.dappInit(chainIdHex: "0x38", rpcUrl: "https://rpc.example.com", token: "tok-1")
    #expect(js.contains("_ccdaoNative"))
    #expect(js.contains("'init'"))
    #expect(js.contains("0x38"))
    #expect(js.contains("https://rpc.example.com"))
    #expect(js.contains("\"tok-1\""))
    #expect(!js.contains("_ccdaoProviderState"))
}

@Test func `load update chain id js uses gated native dispatcher`() {
    let js = DAppConnectSdk.setChainId(chainIdHex: "0x1", rpcUrl: "https://rpc.example.com", token: "tok-1")
    #expect(js.contains("_ccdaoNative"))
    #expect(js.contains("'setChainId'"))
    #expect(js.contains("\"tok-1\""))
}

@Test func `load eip6963 icon override embeds data uri`() {
    let js = DAppConnectSdk.overrideEip6963IconJavaScript(iconDataUri: "data:image/png;base64,AAAA")
    #expect(js.contains("data:image/png;base64,AAAA"))
    #expect(js.contains("eip6963:announceProvider"))
}

@Test func `provider js resource is bundled and embeds token`() {
    let token = "deadbeefcafe0123456789abcdef0123"
    let js = DAppConnectSdk.loadProvider(token: token)
    #expect(!js.isEmpty)
    #expect(js.contains("window.ethereum"))
    // token 注入闭包（替换占位符），且原始占位符不再残留
    #expect(js.contains("\"deadbeefcafe0123456789abcdef0123\""))
    #expect(!js.contains("/*__CCDAO_BRIDGE_TOKEN__*/ null"))
    // M1/M2：状态收进闭包，回传入口带 token 校验并冻结
    #expect(js.contains("_ccdaoSettle"))
    #expect(js.contains("_ccdaoNative"))
    #expect(js.contains("writable: false"))
    // 不再有可写的全局状态对象（注释里提到名字不算）
    #expect(!js.contains("_ccdaoProviderState ="))
    // 分享 / 保存 / 签名等交互式桥请求前端超时 120s，iOS 兜底超时不能低于 120s
    #expect(!js.contains("REQUEST_TIMEOUT_MS = 60000"))
}

@Test func `adapter script wires _tw_ to message handlers`() {
    #expect(DAppConnectSdk.adapterScript.contains("messageHandlers._tw_"))
}
