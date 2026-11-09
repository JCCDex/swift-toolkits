import Foundation
@testable import SwiftDappConnect
import Testing

@Test func `dapp method parses known method names`() {
    #expect(DAppMethod.fromValue("swtc_requestAccounts") == .swtcRequestAccounts)
    #expect(DAppMethod.fromValue("eth_requestAccounts") == .ethRequestAccounts)
    #expect(DAppMethod.fromValue("eth_accounts") == .ethAccounts)
    #expect(DAppMethod.fromValue("personal_sign") == .ethPersonalSign)
    #expect(DAppMethod.fromValue("eth_signTypedData_v4") == .ethSignTypedDataV4)
    #expect(DAppMethod.fromValue("wallet_switchEthereumChain") == .walletSwitchEthereumChain)
    #expect(DAppMethod.fromValue("did_issueCredential") == .didIssueCredential)
    #expect(DAppMethod.fromValue("ipfs_personalSign") == .ipfsPersonalSign)
    #expect(DAppMethod.fromValue("web3_clientVersion") == .web3ClientVersion)
}

/// 6 个 DID bridge 能力(与 `did-bridge.js` 的 publishDid / didResolve / didStat /
/// generateVC / verifyCredential / generateDidDoc 一一对应)。
@Test func `dapp method parses the six did bridge names`() {
    #expect(DAppMethod.fromValue("did_publish") == .didPublish)
    #expect(DAppMethod.fromValue("did_resolve") == .didResolve)
    #expect(DAppMethod.fromValue("did_stat") == .didStat)
    #expect(DAppMethod.fromValue("did_generateVC") == .didGenerateVC)
    #expect(DAppMethod.fromValue("did_verifyCredential") == .didVerifyCredential)
    #expect(DAppMethod.fromValue("did_generateDidDoc") == .didGenerateDidDoc)
    #expect(DAppMethod.fromValue("did_publishNothing") == .unknown)
    #expect(DAppMethod.fromValue("publishDid") == .unknown)
}

@Test func `dapp method unknown falls back to unknown`() {
    #expect(DAppMethod.fromValue("no_such_method") == .unknown)
}
