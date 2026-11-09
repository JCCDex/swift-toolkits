import Foundation
import SwiftCore

/// 请求账户前的用户授权回调（M-06：必须设置，未设置视为用户拒绝）。
public typealias RequestAccountsCallback = @MainActor (String) async -> Bool

/// DApp `did_issueCredential` 的宿主确认回调(展示确认 UI 后返回是否放行)。
///
/// **与 Kotlin 对齐**:`DappWebViewHost.config.didCredentialConfirm` /
/// `WebAppInterface.setDidCredentialConfirm`,只收 `payload`,语义一致;未注入时**一律拒签**(fail-closed)。
public typealias DidCredentialConfirmCallback = @MainActor (String) async -> Bool

/// DID 文档变更通知（如 ipfs_personalSign 发布后）。
public typealias DidDocumentMutationListener = () -> Void

@MainActor
public protocol EthMiddlewareProtocol {
    var currentChain: ChainType { get }
    func setCurrentChain(_ chain: ChainType)
    func setOnAccountSwitched(_ callback: @escaping (String) -> Void)
    func setRequestAccountsCallback(_ callback: RequestAccountsCallback?)

    func requestAccounts(origin: String) async throws -> [String]
    /// `eth_accounts`：静默返回已授权账户（当前链、非 HD 根），**不弹授权框**——EIP-1193
    /// 规定 `eth_accounts` 只返回已授权账户，DApp 加载时探测不应打扰用户（见 review P1#2）。
    func accounts() async throws -> [String]
    func chainId() -> String
    func blockNumber() async throws -> String
    func personalSign(address: String, message: String, origin: String) async throws -> String
    func recoverPersonalSignature(message: String, signature: String) async throws -> String
    func signTypedData(address: String, typedData: String, version: String, origin: String) async throws -> String
    func encryptionPublicKey(address: String, origin: String) async throws -> String
    func decrypt(address: String, encryptedData: String, origin: String) async throws -> String
    func signTransaction(txParams: [String: Any], origin: String) async throws -> SignTransactionResult
    func sendTransaction(txParams: [String: Any], origin: String) async throws -> String
    func switchEthereumChain(chainIdHex: String, origin: String) async throws
}

@MainActor
public protocol SwtcMiddlewareProtocol {
    func setRequestAccountsCallback(_ callback: RequestAccountsCallback?)
    func requestAccounts(origin: String) async throws -> [String]
    func sendTransaction(txParams: [String: Any], origin: String) async throws -> String
    func multiSign(msParams: [String: Any], origin: String) async throws -> [String: Any]
    func signMessage(from: String, data: String, origin: String) async throws -> String
    func publicKey(address: String, origin: String) async throws -> String
}

/// 交易签名能力抽象（对应 Kotlin `WalletSdk` 的调用面），宿主接线。
@MainActor
public protocol WalletSigning {
    func personalSign(privateKey: String, message: String) async throws -> String
    func recoverPersonalSignature(message: String, signature: String) async throws -> String
    func signTypedData(privateKey: String, typedData: String, version: String) async throws -> String
    func recoverTypedSignature(data: String, signature: String, version: String) async throws -> String
    func encryptionPublicKey(privateKey: String) async throws -> String
    func decrypt(privateKey: String, encryptedData: String) async throws -> String
    func signEthTransaction(privateKey: String, txParams: [String: Any]) async throws -> String
    func signSwtcTransaction(txParams: [String: Any], secret: String) async throws -> String
    func multiSign(tx: [String: Any], secret: String) async throws -> String
    func signMessage(from: String, data: String, secret: String) async throws -> String
    func buildSwtcNftTransfer(address: String, to: String, tokenId: String, memo: String) async throws -> [String: Any]
}

/// DID 能力抽象（对应 Kotlin 注入的 `DidSdk`），宿主接线。
@MainActor
public protocol DidSDK {
    func didGenerateBase58PublicKey(privateKey: String) async throws -> (publicKeyBase58: String, type: String)
    func signCredential(privateKey: String, vcJson: String) async throws -> String
    func ipfsPersonalSign(privateKey: String, data: [Int]) async throws -> String
    func ipfsGetPublicKey(privateKey: String) async throws -> String

    // DID bridge 能力（与 did-bridge.js 对齐：publishDid / didResolve / didStat /
    // generateVC / verifyCredential / generateDidDoc）。
    //
    // 约定：私钥由宿主注入（页面只给 address），`publishDid` / `generateVC` 由宿主在调用前
    // 完成用户确认；`verifyCredentialForDApp` 与既有的 `verifyCredential`（返回结构化结果）
    // 分开命名，避免重载歧义。
    func publishDid(privateKey: String, did: String, didDocument: String) async throws -> [String: Any]
    func resolveDidDocument(_ did: String) async throws -> String?
    func didStat(_ did: String) async throws -> String
    func generateVC(privateKey: String, params: [String: Any]) async throws -> String
    func verifyCredentialForDApp(_ credentialJson: String) async throws -> [String: Any]
    func generateDidDoc(params: [String: Any]) async throws -> String
}
