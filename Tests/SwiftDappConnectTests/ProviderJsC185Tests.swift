import SwiftDappConnect
import Testing

/// C185 回归守卫：provider 必须把 SWTC 与 EVM 账户分开存。
///
/// 背景：`eth_accounts` 直接返回 `state.accounts`，而 `setAddress(isSwtc: true)` 曾写同一份状态，
/// 于是 SWTC 身份下 dApp 拿到 `j…` 地址，随后 `personalSign` 又拒绝该地址（Address is not an EVM address）。
/// Android 端同一处已修，这里钉住 iOS 侧的等价约束。
@Suite("C185 provider account separation")
struct ProviderJsC185Tests {
    private func providerScript() -> String {
        DAppConnectSdk.loadProvider(token: "test-token")
    }

    @Test func `provider keeps a separate swtc account slot`() {
        #expect(self.providerScript().contains("swtcAccounts: []"), "provider 必须为 SWTC 账户保留独立槽位")
    }

    @Test func `setAddress writes swtc accounts to the swtc slot`() {
        let js = self.providerScript()
        #expect(js.contains("state.swtcAccounts = [payload.address]"), "SWTC 推送必须写 swtcAccounts")
        #expect(js.contains("/^0x[0-9a-fA-F]{40}$/"), "EVM 推送必须拒绝非 0x 地址")
    }

    @Test func `provider script is non-empty`() {
        #expect(!self.providerScript().isEmpty, "provider 资源必须能加载")
    }
}
