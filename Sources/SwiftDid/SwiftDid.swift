import Foundation
import OSLog
import SwiftCore
import SwiftDappConnect
import SwiftNft
import SwiftWebviewBridge

// MARK: - 阶段二 DTO 归属（见 Nft-Swift 02 §2）

//
// `Nft` / `NftMetadataFields` / `CredentialImageRequest` / `ResolvedCredentialImage` / `DidAvatarAsset` /
// `IEthTokenUriResolver` / `NftMeta` / `DidNftResolution` 已迁入 SwiftNft，本模块经 `import SwiftNft`
// 使用非限定名（门面类已更名 `NftClient`，不再遮蔽模块名，`SwiftNft.Nft` 限定拼写亦可用）。

// MARK: - 宿主注入点（对齐 Kotlin port 层 IDidAvatarResolver / IDidAvatarCredentialSource）

/// 宿主头像解析（回退链第 1 级，优先于 SwiftNft）。
public protocol DidAvatarResolver: AnyObject, Sendable {
    func resolveSwtcAvatar(vc: String) async -> Nft?
    func resolveEthrAvatar(vc: String) async -> Nft?
}

/// 宿主头像候选源（`getAvatarNftCredentials` 优先走它，避免耦合 App DB schema）。
public protocol DidAvatarCredentialSource: AnyObject, Sendable {
    func getAvatarCandidates(account: WalletAccount) async -> [DidAvatarAsset]
}

// MARK: - SwiftDid 门面

/// 门面（对齐 Kotlin `DidSdk`）：生命周期 + 全部类型化 API。
///
/// 线程模型（见 Did-Swift 02 §7）：门面与 `DidCoreService` 编排层保持 **@MainActor**（桥调用免 hop、
/// pending 对账互斥简单）；`DidStore` / `DidResolver` / `DidNftResolution` 等 I/O 协议自由线程。
@MainActor
public final class SwiftDid: DidSDK {
    private static let logger = Logger(subsystem: "com.jccdex.toolkits.swiftdid", category: "SwiftDid")

    /// 写操作失败日志：含操作名 + 安全错误摘要 + did（`.public`，Release 也可见）。
    /// 刻意不直接打 `String(describing: error)`：① Logger 默认 `.private`，Release 会被打码成
    /// `<private>`；② NSError 的 description 含 userInfo，可能泄漏 payload（对齐 SwiftNft
    /// `logFailure` 的隐私纪律——NSError 只打 domain#code，纯枚举打 case 名）。
    private static func logWriteError(_ operation: String, error: Error, did: String?) {
        let summary = if let nsError = error as NSError? {
            "\(nsError.domain)#\(nsError.code)"
        } else {
            String(describing: error)
        }
        let didSuffix = did.map { " did=\($0)" } ?? ""
        self.logger.error("\(operation, privacy: .public) failed: \(summary, privacy: .public)\(didSuffix, privacy: .public)")
    }

    private let bridge: any EngineBridge
    private let store: any DidStore
    private let core: DidCoreService
    private let resolver: any DidResolver
    private let nft: (any DidNftResolution)? // 预留：SwiftNft 模块接入点（阶段二，见 Nft-Swift 02 §2）
    private let avatarResolver: (any DidAvatarResolver)?
    private let avatarCredentialSource: (any DidAvatarCredentialSource)?
    private var started = false
    /// 启动时的 pending TTL 清理任务：随 `destroy()` 取消，避免频繁 start/destroy
    /// 且 store 挂起时任务滞留到完成（见内存泄露审查 #2）。
    private var startupTask: Task<Void, Never>?

    public init(
        store: any DidStore,
        bridge: any EngineBridge = WebViewBridgeEngine(bridgeFileName: "did-bridge.html"),
        nft: (any DidNftResolution)? = nil,
        avatarResolver: (any DidAvatarResolver)? = nil,
        avatarCredentialSource: (any DidAvatarCredentialSource)? = nil
    ) {
        self.store = store
        self.bridge = bridge
        self.nft = nft
        self.avatarResolver = avatarResolver
        self.avatarCredentialSource = avatarCredentialSource
        let resolver = BridgeDidResolver(bridge: bridge)
        self.resolver = resolver
        self.core = DidCoreService(store: store, resolver: resolver)
    }

    // MARK: - 生命周期

    public func start() throws {
        guard !self.started else { return }
        // 协议统一启动（与 SwiftWallet.start 一致）：宿主注入的自定义 EngineBridge 同样
        // 必须被 start——旧实现对具体类型 WebViewBridgeEngine 特判，自定义桥会被静默跳过
        // （见 review 四、架构层观察 #3）。默认桥网关保持 did-bridge.js 硬编码（见 Did-Swift 03 §3）。
        try self.bridge.start()
        // 启动时做一次 did_pending 全表 TTL 清理（不启动定时器，见 Did-Swift 01 §6）；
        // 失败记日志不阻塞启动（清理失败会泄漏 pending 状态，须可观测，见 review 六 V-4）。
        // 任务引用存入 `startupTask`：`destroy()` 时取消（见内存泄露审查 #2）。
        self.startupTask = Task {
            defer { self.startupTask = nil }
            do {
                try await self.core.deleteExpiredPending(now: Date.nowMillis(), ttlMillis: DidCoreService.pendingTTLMillis)
            } catch {
                Self.logWriteError("deleteExpiredPending", error: error, did: nil)
            }
        }
        self.started = true
    }

    public func destroy() {
        self.startupTask?.cancel()
        self.startupTask = nil
        self.bridge.destroy()
        self.started = false
    }

    // MARK: - DID / Profile（同步面）

    public func toDid(_ wallet: WalletAccount?) -> String {
        guard let wallet else { return "" }
        switch wallet.chain {
        case .swtc:
            return "did:swtc:\(wallet.address)"
        default:
            let checksum = ChecksumUtils.toChecksumAddress(wallet.address, or: wallet.address)
            return "did:ethr:\(checksum)"
        }
    }

    public func formatAddress(_ address: String) -> String {
        if address.count <= 8 {
            return address
        }
        return String(address.prefix(4)) + "***" + String(address.suffix(4))
    }

    public func nickname(_ doc: String) -> String {
        self.getProfile(doc)?.nickname ?? ""
    }

    public func getProfile(_ doc: String) -> Profile? {
        guard let root = Json.parseObject(doc) else { return nil }
        return self.getProfile(root)
    }

    private func getProfile(_ root: [String: Any]) -> Profile? {
        let nickname = DidJson.readProfileField(root, "nickname")
        let preferredAvatar = DidJson.readProfileField(root, "preferredAvatar")
        if nickname != nil || preferredAvatar != nil {
            return Profile(nickname: nickname ?? "", preferredAvatar: preferredAvatar ?? "")
        }
        return nil
    }

    public func readCredentials(_ doc: String) -> [String] {
        DidCredentialHelper.readCredentials(doc).compactMap { credential -> String? in
            guard let object = credential as? [String: Any] else { return nil }
            return Json.stringify(object)
        }
    }

    // MARK: - 观察 / 取档

    public func observeDidDocument(_ did: String) -> AsyncStream<DidEntity?> {
        self.core.observe(did)
    }

    public func observeAllDidDocuments() -> AsyncStream<[DidEntity]> {
        self.core.observeAll()
    }

    public func getDidDocument(_ did: String) async throws -> DidEntity? {
        try await self.core.getDidDocument(did)
    }

    public func resolveDid(_ did: String) async -> DidResolveOutcome {
        await self.core.resolveAndSaveDid(did)
    }

    // MARK: - 展示模型

    public func generateDid(_ did: String) async -> Did? {
        guard let entity = try? await core.getDidDocument(did),
              let root = Json.parseObject(entity.doc) else { return nil }
        let created = Json.readString(root, "created", default: "")
        let updated = Json.readString(root, "updated", default: "")
        let verificationMethods = self.readJsonArray(root, "verificationMethod").compactMap { element -> VerificationMethod? in
            guard let item = element as? [String: Any] else { return nil }
            return VerificationMethod(
                id: Json.readString(item, "id", default: ""),
                controller: Json.readString(item, "controller", default: ""),
                type: Json.readString(item, "type", default: ""),
                publicKeyBase58: Json.readString(item, "publicKeyBase58", default: ""),
                // DID 规范允许空格分隔的多 controller；逐一比较（review SwiftDid 补充细节）
                isSelf: Json.readString(item, "controller", default: "")
                    .split(separator: " ")
                    .contains { $0.caseInsensitiveCompare(did) == .orderedSame }
            )
        }
        return Did(id: did, created: Date.formatUtc(created), updated: Date.formatUtc(updated), verificationMethods: verificationMethods)
    }

    public func generateProfileVC(_ did: String) async -> ProfileVC? {
        guard let entity = try? await core.getDidDocument(did),
              let root = Json.parseObject(entity.doc) else { return nil }
        let profile = self.getProfile(root)
        // 与 DidCredentialHelper.readCredentials 同款双键别名（`credential` / `credentials`，review SwiftDid 补充细节）
        let credentials = DidCredentialHelper.credentials(in: root)
        var nft: Nft?
        if let profile {
            if let vc = self.findCredentialById(credentials, profile.preferredAvatar) {
                nft = await self.generateAvatarNft(vc)
            }
        }
        if let nft, !nft.hasLocal, !nft.uri.isEmpty {
            _ = await self.nft?.fetchAndCacheNftMeta(contract: nft.contract, tokenId: nft.tokenId, tokenUri: nft.uri)
        }
        return ProfileVC(
            nickname: profile?.nickname ?? "",
            bio: "",
            createdTime: nft?.issuanceDate ?? "",
            nft: nft
        )
    }

    public func generateSwtcNft(_ vc: String) async -> Nft? {
        await self.generateSwtcNft(Json.parseObject(vc) ?? [:], vc: vc)
    }

    private func generateSwtcNft(_ root: [String: Any], vc: String) async -> Nft? {
        if let nft = await self.avatarResolver?.resolveSwtcAvatar(vc: vc) {
            return nft
        }
        if let nft = await self.nft?.resolveSwtcAvatar(vc: vc) {
            return nft
        }
        return self.buildSwtcNft(root)
    }

    public func generateEthrNft(_ vc: String) async -> Nft? {
        await self.generateEthrNft(Json.parseObject(vc) ?? [:], vc: vc)
    }

    private func generateEthrNft(_ root: [String: Any], vc: String) async -> Nft? {
        if let nft = await self.avatarResolver?.resolveEthrAvatar(vc: vc) {
            return nft
        }
        if let nft = await self.nft?.resolveEthrAvatar(vc: vc) {
            return nft
        }
        return self.buildEthrNft(root)
    }

    public func getAvatarNftCredentials(account: WalletAccount) async -> [DidAvatarCredential] {
        let ownerDid = self.toDid(account)
        guard !ownerDid.isEmpty else { return [] }
        let candidates: [DidAvatarAsset] = if let source = self.avatarCredentialSource {
            await source.getAvatarCandidates(account: account)
        } else if let nft = self.nft {
            await nft.getAvatarCandidates(account: account)
        } else {
            []
        }
        return candidates.map { self.buildAvatarCredential(ownerDid: ownerDid, asset: $0) }
    }

    // MARK: - DApp 签名面（SwiftDappConnect.DidSDK）

    public func didGenerateBase58PublicKey(privateKey: String) async throws -> (publicKeyBase58: String, type: String) {
        let result: GenerateBase58PKResult = try await bridge.callTyped(method: "generatePublicKeyBase58", params: ["privateKey": privateKey], asType: GenerateBase58PKResult.self)
        return (result.publicKeyBase58, result.type)
    }

    /// 只校验 VC 结构（M-15 三条 + keyDoc 两条，见 Did-Swift 04 坑 #19）；用户确认由宿主 UI 完成。
    public func signCredential(privateKey: String, vcJson: String) async throws -> String {
        guard let object = Json.parseObject(vcJson) else { throw SwiftDidError.invalidPayload }
        guard let credential = Json.readDict(object, "credential"),
              credential["@context"] != nil || credential["type"] != nil,
              credential["credentialSubject"] != nil,
              credential["issuer"] != nil || object["issuerObject"] != nil
        else { throw SwiftDidError.invalidCredential }
        // JS signCredential 强依赖 keyDoc.did / keyDoc.id（见 Did-Swift 03 §2）
        guard let keyDoc = Json.readDict(object, "keyDoc"),
              !(Json.readString(keyDoc, "did", default: "").isEmpty),
              !(Json.readString(keyDoc, "id", default: "").isEmpty)
        else { throw SwiftDidError.invalidCredential }
        var params = object
        params["privateKey"] = privateKey
        return try await self.bridge.call(method: "signCredential", params: params)
    }

    public func ipfsGetPublicKey(privateKey: String) async throws -> String {
        try await self.bridge.call(method: "ipfsGetPublicKey", params: ["privateKey": privateKey])
    }

    public func ipfsPersonalSign(privateKey: String, data: [Int]) async throws -> String {
        try await self.bridge.call(method: "ipfsPersonalSign", params: ["privateKey": privateKey, "data": data])
    }

    // MARK: - DID bridge 能力（did_publish / did_resolve / did_stat / did_generateVC /

    //         did_verifyCredential / did_generateDidDoc）

    /// 发布 DID 文档。私钥由宿主注入；用户确认由 `WebAppInterface` 在调用前完成。
    public func publishDid(privateKey: String, did: String, didDocument: String) async throws -> [String: Any] {
        let raw = try await bridge.call(
            method: "publishDid",
            params: ["did": did, "privateKey": privateKey, "didDocument": didDocument]
        )
        return Json.parseObject(Data(raw.utf8)) ?? ["code": "0", "message": "success"]
    }

    /// 解析 DID 文档：不落库；文档不存在（bridge 的 noLink）返回 nil。
    public func resolveDidDocument(_ did: String) async throws -> String? {
        let raw = try await bridge.call(method: "didResolve", params: ["did": did])
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "null" ? nil : trimmed
    }

    /// 读 DID 统计。
    public func didStat(_ did: String) async throws -> String {
        try await self.bridge.call(method: "didStat", params: ["did": did])
    }

    /// 生成 VC。私钥由宿主注入；用户确认由 `WebAppInterface` 在调用前完成。
    public func generateVC(privateKey: String, params: [String: Any]) async throws -> String {
        var merged = params
        merged["privateKey"] = privateKey
        return try await self.bridge.call(method: "generateVC", params: merged)
    }

    /// 验证凭证（只读）。与既有 `verifyCredential`（返回 CredentialVerificationResult）区分命名。
    public func verifyCredentialForDApp(_ credentialJson: String) async throws -> [String: Any] {
        let raw = try await bridge.call(method: "verifyCredential", params: ["credential": credentialJson])
        return Json.parseObject(Data(raw.utf8)) ?? ["verified": false]
    }

    /// 生成 DID 文档（纯拼装，不需要私钥）。
    public func generateDidDoc(params: [String: Any]) async throws -> String {
        try await self.bridge.call(method: "generateDidDoc", params: params)
    }

    // MARK: - 写操作（发布链，见 Did-Swift 01 §3.4）

    public func uploadInitialDidDoc(privateKey: String, did: String, nickname: String = "") async -> Bool {
        do {
            let keyResult: GenerateBase58PKResult = try await bridge.callTyped(method: "generatePublicKeyBase58", params: ["privateKey": privateKey], asType: GenerateBase58PKResult.self)
            // previousCid:与 Kotlin 实现对齐(容错)。
            //
            // 原实现(「Swift 修正 #2」)`guard let previousCid = ... else { return false }` 对**首次发布**是错的:
            // 此时 DID 尚未上链,`didStat` 取不到任何记录 → 直接 return false,连 publishDid 都不会发出,
            // 表现为「新建身份在 iOS 上必然失败,而 Android 正常」(kotlin 侧为 `catch { "" }` 容错)。
            // 与 Kotlin 完全对齐:**不重试**,didStat 无记录(错误为空)即按「无 previousCid」继续发布。
            let previousCid = await (self.readDidStatCid(did)) ?? ""

            let didDoc: [String: Any] = [
                "version": "1.0.0",
                "verificationMethods": [
                    [
                        "id": "\(did)#key-1",
                        "type": keyResult.type,
                        "controller": did,
                        "publicKeyBase58": keyResult.publicKeyBase58
                    ]
                ],
                "assertionMethods": ["\(did)#key-1"],
                "authentications": ["\(did)#key-1"],
                "services": [
                    [
                        "id": "\(did)#profile",
                        "type": "Profile",
                        "serviceEndpoint": ["nickname": nickname, "preferredAvatar": ""]
                    ],
                    [
                        "id": "\(did)#ipfs-storage",
                        "type": "IpfsStorage",
                        "serviceEndpoint": [
                            "ipns": "ipns://k2k4r8ntjlp1cmgped39eq1fi4yze6fsr8og1kcmjhamgs3ubwkfldei"
                        ].merging(previousCid.isEmpty ? [:] : ["previousCid": previousCid]) { _, new in new }
                    ]
                ],
                "credentials": [Any](),
                "did": did
            ]

            let generated = try await bridge.call(method: "generateDidDoc", params: didDoc)
            let didDocJson = self.ensureCredentialsArrayInDidDocument(generated)
            let res: PublishDidResult = try await bridge.callTyped(method: "publishDid", params: ["did": did, "privateKey": privateKey, "didDocument": didDocJson], asType: PublishDidResult.self)
            if res.code == "0" {
                try await self.core.saveNewCreatedDid(did, doc: didDocJson)
                return true
            }
            return false
        } catch {
            Self.logWriteError("uploadInitialDidDoc", error: error, did: did)
            return false
        }
    }

    public func updateDidNickname(privateKey: String, did: String, nickname: String, currentDoc: String) async -> Bool {
        do {
            guard let doc = try await self.resolveBaseDoc(did, currentDoc) else { return false }
            var json = doc
            let services = DidDocumentEditor.services(from: json)
            // stat 取不到 → previousCid 为空（`serviceWithPreviousCid` 会省略该字段），**照常发布**；
            // 与 Kotlin `updateDidNickname` 对齐（其 readDidStatCid 失败返回空串、不中止）。
            let previousCid = await self.readDidStatCid(did)
            let updatedServices = services.map { element -> Any in
                guard let service = element as? [String: Any] else { return element }
                switch Json.readString(service, "type", default: "") {
                case "Profile":
                    return DidDocumentEditor.profileService(
                        did: did,
                        nickname: nickname,
                        preferredAvatar: DidJson.readProfileField(json, "preferredAvatar") ?? ""
                    )
                case "IpfsStorage":
                    return DidDocumentEditor.serviceWithPreviousCid(did: did, service: service, previousCid: previousCid)
                default:
                    return service
                }
            }
            DidDocumentEditor.setServices(updatedServices, on: &json)
            let (ok, _) = await self.publishEditedDocument(did: did, privateKey: privateKey, json: &json) { d, doc in
                try await self.core.saveNewNicknameDid(d, doc: doc)
            }
            return ok
        } catch {
            Self.logWriteError("updateDidNickname", error: error, did: did)
            return false
        }
    }

    public func updateDidAvatar(privateKey: String, did: String, currentDoc: String, selectedAvatar: DidAvatarCredential) async -> Bool {
        do {
            guard let doc = try await self.resolveBaseDoc(did, currentDoc) else { return false }
            var json = doc
            let services = DidDocumentEditor.services(from: json)
            // 同 `updateDidNickname`：stat 取不到不再中止发布（与 Kotlin 对齐）。
            let previousCid = await self.readDidStatCid(did)
            let vcJson = try await self.generateAvatarVc(privateKey: privateKey, did: did, selectedAvatar: selectedAvatar)
            let updatedServices = services.map { element -> Any in
                guard let service = element as? [String: Any] else { return element }
                switch Json.readString(service, "type", default: "") {
                case "Profile":
                    return DidDocumentEditor.profileService(
                        did: did,
                        nickname: DidJson.readProfileField(json, "nickname") ?? "",
                        preferredAvatar: selectedAvatar.credentialId
                    )
                case "IpfsStorage":
                    return DidDocumentEditor.serviceWithPreviousCid(did: did, service: service, previousCid: previousCid)
                default:
                    return service
                }
            }
            // upsert 原位替换（旧实现 filter+append 会把匹配项挪到数组末尾，破坏顺序；见 review SwiftDid 补充细节）
            let credentials = DidCredentialHelper.credentials(in: json)
            json["credentials"] = DidDocumentEditor.upsertCredential(
                credentials, incoming: Json.parseObject(vcJson) ?? [:], byId: selectedAvatar.credentialId
            )
            DidDocumentEditor.setServices(updatedServices, on: &json)
            let (ok, _) = await self.publishEditedDocument(did: did, privateKey: privateKey, json: &json) { d, doc in
                try await self.core.saveNewAvatarDid(d, doc: doc)
            }
            return ok
        } catch {
            Self.logWriteError("updateDidAvatar", error: error, did: did)
            return false
        }
    }

    public func publishDidDelete(privateKey: String, did: String) async -> Bool {
        do {
            let res = try await self.publishDid(did: did, privateKey: privateKey, didDocument: "{}")
            if res.code == "0" {
                // 读本地旧文档用于 deletedDoc 时间戳（删除防复活用）；失败降级 nil（不写 pending）
                // 但记日志——读失败会让后续删除无 deletedDoc 校验（见 review 六 V-4）。
                let doc: String?
                do {
                    doc = try await self.core.getDidDocument(did)?.doc
                } catch {
                    Self.logWriteError("publishDidDelete.readLocalDoc", error: error, did: did)
                    doc = nil
                }
                try await self.core.deleteDidDocument(did, deletedDoc: doc)
                return true
            }
            return false
        } catch {
            Self.logWriteError("publishDidDelete", error: error, did: did)
            return false
        }
    }

    public func addCredentialToDid(privateKey: String, did: String, currentDoc: String, credentialData: UnifiedNftCredentialData) async -> DidWriteResult {
        do {
            guard credentialData.ownerDid == did else { throw SwiftDidError.invalidPayload }
            try DidCredentialHelper.validateCredentialData(credentialData)
            guard let doc = try await self.resolveBaseDoc(did, currentDoc) else { return DidWriteResult(success: false) }
            let vcId = DidCredentialHelper.generateVcId(credentialData)
            let vcJson = try await self.generateNftVc(privateKey: privateKey, ownerDid: did, credentialData: credentialData)
            var json = doc
            let credentials = DidDocumentEditor.credentials(from: json)
            json["credentials"] = DidDocumentEditor.upsertCredential(
                credentials, incoming: Json.parseObject(vcJson) ?? [:], byId: vcId
            )
            await self.applyPreviousCid(&json, did: did)
            let (ok, finalDoc) = await self.publishEditedDocument(did: did, privateKey: privateKey, json: &json) { d, doc in
                try await self.core.saveDidDocument(d, doc: doc)
            }
            return DidWriteResult(success: ok, didDocument: finalDoc)
        } catch {
            Self.logWriteError("addCredentialToDid", error: error, did: did)
            return DidWriteResult(success: false)
        }
    }

    public func deleteCredentialFromDid(privateKey: String, did: String, currentDoc: String, credentialId: String) async -> DidWriteResult {
        do {
            guard !credentialId.isEmpty else { throw SwiftDidError.invalidPayload }
            guard let doc = try await self.resolveBaseDoc(did, currentDoc) else { return DidWriteResult(success: false) }
            var json = doc
            let credentials = DidDocumentEditor.credentials(from: json)
            guard let updatedCredentials = DidDocumentEditor.removingCredential(credentials, byId: credentialId) else {
                return DidWriteResult(success: false)
            }
            json["credentials"] = updatedCredentials
            DidDocumentEditor.setServices(
                DidCredentialHelper.clearPreferredAvatarIfMatches(DidDocumentEditor.services(from: json), credentialId),
                on: &json
            )
            await self.applyPreviousCid(&json, did: did)
            let (ok, finalDoc) = await self.publishEditedDocument(did: did, privateKey: privateKey, json: &json) { d, doc in
                try await self.core.saveDidDocument(d, doc: doc)
            }
            return DidWriteResult(success: ok, didDocument: finalDoc)
        } catch {
            Self.logWriteError("deleteCredentialFromDid", error: error, did: did)
            return DidWriteResult(success: false)
        }
    }

    public func queryAndValidateVcid(_ vcid: String) async -> QueryVcidResult {
        guard !vcid.isEmpty else { return QueryVcidResult(isValid: false) }
        let ownerDid = DidCredentialHelper.ownerDidFromCredentialId(vcid)
        guard !ownerDid.isEmpty else { return QueryVcidResult(isValid: false) }
        guard let ownerDoc = await self.resolveOwnerDidDocument(ownerDid) else { return QueryVcidResult(isValid: false) }
        let credentials = DidCredentialHelper.readCredentials(ownerDoc)
        let matchedIndex = DidCredentialHelper.findCredentialIndex(credentials, vcid)
        guard matchedIndex >= 0, let matched = credentials[matchedIndex] as? [String: Any] else { return QueryVcidResult(isValid: false) }
        let credentialJson = Json.stringify(matched)
        do {
            let verifyResult = try await self.verifyCredential(credentialJson)
            return QueryVcidResult(isValid: verifyResult.verified, credential: credentialJson)
        } catch {
            // 桥接/校验错误不得与「无效 VC」混淆（review SwiftDid 补充细节）：记日志后按无效处理
            Self.logger.error("queryAndValidateVcid verify failed: \(error)")
            return QueryVcidResult(isValid: false)
        }
    }

    public func bindVcidToDid(privateKey: String, did: String, currentDoc: String, credentialJson: String) async -> DidWriteResult {
        do {
            guard !credentialJson.isEmpty else { throw SwiftDidError.invalidPayload }
            guard let incoming = Json.parseObject(credentialJson) else { throw SwiftDidError.invalidPayload }
            let credentialId = Json.readString(incoming, "id", default: "")
            guard !credentialId.isEmpty else { throw SwiftDidError.invalidPayload }
            let vcResult = try await self.verifyCredential(credentialJson)
            guard vcResult.verified else { throw SwiftDidError.invalidCredential }
            guard let doc = try await self.resolveBaseDoc(did, currentDoc) else { return DidWriteResult(success: false) }
            var json = doc
            let credentials = DidDocumentEditor.credentials(from: json)
            json["credentials"] = DidDocumentEditor.upsertCredential(credentials, incoming: incoming, byId: credentialId)
            await self.applyPreviousCid(&json, did: did)
            let (ok, finalDoc) = await self.publishEditedDocument(did: did, privateKey: privateKey, json: &json) { d, doc in
                try await self.core.saveDidDocument(d, doc: doc)
            }
            return DidWriteResult(success: ok, didDocument: finalDoc)
        } catch {
            Self.logWriteError("bindVcidToDid", error: error, did: did)
            return DidWriteResult(success: false)
        }
    }

    public func updatePreferredAvatar(privateKey: String, did: String, currentDoc: String, credentialId: String) async -> DidWriteResult {
        do {
            guard !credentialId.isEmpty else { throw SwiftDidError.invalidPayload }
            guard let doc = try await self.resolveBaseDoc(did, currentDoc) else { return DidWriteResult(success: false) }
            let credentials = DidDocumentEditor.credentials(from: doc)
            let found = credentials.contains { element in
                (element as? [String: Any]).map { Json.readString($0, "id", default: "") == credentialId } ?? false
            }
            guard found else { throw SwiftDidError.invalidPayload }
            var json = doc
            let services = DidDocumentEditor.services(from: json)
            let updatedServices = services.map { element -> Any in
                guard let service = element as? [String: Any] else { return element }
                if Json.readString(service, "type", default: "") == "Profile" {
                    return DidDocumentEditor.profileService(
                        did: did,
                        nickname: DidJson.readProfileField(json, "nickname") ?? "",
                        preferredAvatar: credentialId
                    )
                }
                return service
            }
            DidDocumentEditor.setServices(updatedServices, on: &json)
            await self.applyPreviousCid(&json, did: did)
            let (ok, finalDoc) = await self.publishEditedDocument(did: did, privateKey: privateKey, json: &json) { d, doc in
                try await self.core.saveNewAvatarDid(d, doc: doc)
            }
            return DidWriteResult(success: ok, didDocument: finalDoc)
        } catch {
            Self.logWriteError("updatePreferredAvatar", error: error, did: did)
            return DidWriteResult(success: false)
        }
    }

    // MARK: - VC 校验

    public func verifyCredential(_ credentialJson: String) async throws -> CredentialVerificationResult {
        guard !credentialJson.isEmpty, let credential = Json.parseObject(credentialJson) else {
            throw SwiftDidError.invalidPayload
        }
        let expirationDate = Json.readString(credential, "expirationDate", default: "")
        if !expirationDate.isEmpty {
            // P0-6：非空但无法解析的 expirationDate（攻击者可控字段）不得跳过过期检查——fail-closed。
            // 与 Date.parseISO8601 的「解析失败 = 无法比较」契约一致：present-but-malformed 视为校验失败。
            guard let date = Date.parseISO8601(expirationDate) else {
                return CredentialVerificationResult(verified: false, errorKind: "invalidExpirationDate")
            }
            if date < Date() {
                return CredentialVerificationResult(verified: false)
            }
        }
        if DidCredentialHelper.credentialIncludesType(credentialJson, DidCredentialHelper.vcTypeUsageAuthorization) {
            if await (self.checkGranteeCredentialUpdate(credentialJson)).isUpdate {
                return CredentialVerificationResult(verified: false)
            }
        }
        let raw = try await bridge.call(method: "verifyCredential", params: ["credential": credentialJson])
        guard let result = Json.parseObject(raw) else { return CredentialVerificationResult(verified: false) }
        // Swift 增强：保留 errorKind / error（Kotlin 丢弃，见 Did-Swift 04 坑 #21）
        return CredentialVerificationResult(
            verified: Json.readString(result, "verified", default: "") == "true",
            results: Json.readArray(result, "results").map { Json.stringify($0) },
            errorKind: Json.readString(result, "errorKind", default: "").nilIfBlank,
            error: Json.readString(result, "error", default: "").nilIfBlank
        )
    }

    public func checkGranteeCredentialUpdate(_ credentialJson: String) async -> GranteeCredentialUpdateResult {
        guard let credential = Json.parseObject(credentialJson) else {
            return GranteeCredentialUpdateResult(isUpdate: true, credential: nil, fetchFailed: true)
        }
        let credentialId = Json.readString(credential, "id", default: "")
        let ownerDid = DidCredentialHelper.ownerDidFromCredentialId(credentialId)
        guard !ownerDid.isEmpty else { return GranteeCredentialUpdateResult(isUpdate: true) }
        guard let ownerDoc = await self.resolveOwnerDidDocument(ownerDid) else {
            return GranteeCredentialUpdateResult(isUpdate: true, credential: nil, fetchFailed: true)
        }
        let credentials = DidCredentialHelper.readCredentials(ownerDoc)
        let matchedIndex = DidCredentialHelper.findCredentialIndex(credentials, credentialId)
        guard matchedIndex >= 0, let matched = credentials[matchedIndex] as? [String: Any] else {
            return GranteeCredentialUpdateResult(isUpdate: true)
        }
        let matchedJson = Json.stringify(matched)
        let originalSubjectId = Json.readDict(credential, "credentialSubject").map { Json.readString($0, "id", default: "") }
        let matchedSubjectId = Json.readDict(matched, "credentialSubject").map { Json.readString($0, "id", default: "") }
        if originalSubjectId != matchedSubjectId {
            return GranteeCredentialUpdateResult(isUpdate: true, credential: matchedJson)
        }
        if Json.readString(matched, "expirationDate", default: "") != Json.readString(credential, "expirationDate", default: "") {
            return GranteeCredentialUpdateResult(isUpdate: true, credential: matchedJson)
        }
        return GranteeCredentialUpdateResult(isUpdate: false, credential: matchedJson)
    }

    // MARK: - NFT 元数据透传（对齐 Kotlin DidSdk 10 签名 = 9 方法名 + resolveCredentialImage 重载）

    public func resolveCredentialImage(_ imageUrl: String?, metadataUri: String?) async -> String? {
        await self.nft?.resolveCredentialImage(imageUrl, metadataUri: metadataUri)
    }

    public func resolveCredentialImage(_ request: CredentialImageRequest) async -> ResolvedCredentialImage? {
        await self.nft?.resolveCredentialImage(request)
    }

    public func resolveCredentialImages(_ requests: [CredentialImageRequest]) async -> [ResolvedCredentialImage?] {
        await self.nft?.resolveCredentialImages(requests) ?? []
    }

    public func fetchResolvedMetadataImage(_ metadataUrl: String) async -> String? {
        await self.nft?.fetchResolvedMetadataImage(metadataUrl)
    }

    public func normalizeAssetURL(_ rawUrl: String?, baseUrl: String?) -> String? {
        self.nft?.normalizeAssetURL(rawUrl, baseUrl: baseUrl)
    }

    public func extractResolvedMetadataImageURL(_ metadataBody: String, metadataUri: String) -> String? {
        self.nft?.extractResolvedMetadataImageURL(metadataBody, metadataUri: metadataUri)
    }

    public func isSupportedRemoteAssetURL(_ url: String?) -> Bool {
        self.nft?.isSupportedRemoteAssetURL(url) ?? false
    }

    public func extractSwtcMetadataUri(_ tokenInfosPayload: String?) -> String? {
        self.nft?.extractSwtcMetadataUri(tokenInfosPayload)
    }

    /// 门面层返回 Optional（镜像 Kotlin `DidSdk` 包装方法）；协议缝 `DidNftResolution` 为非 Optional（对齐 NftSdk），
    /// 属对 DidSdk 包装层的显式偏离（见 Nft-Swift 04 坑 #5）。
    public func fetchMetadataFields(_ metadataUri: String) async -> NftMetadataFields? {
        await self.nft?.fetchMetadataFields(metadataUri)
    }

    public func ensureSwtcCredentialMetadata(_ vc: String) async {
        await self.nft?.ensureSwtcCredentialMetadata(vc)
    }

    private func readJsonArray(_ root: [String: Any], _ key: String) -> [Any] {
        if let array = Json.readArray(root, key) {
            return array
        }
        let alias: String
        switch key {
        case "service": alias = "services"
        case "verificationMethod": alias = "verificationMethods"
        default: return []
        }
        return Json.readArray(root, alias) ?? []
    }

    private func findCredentialById(_ credentials: [Any], _ id: String) -> String? {
        let index = DidCredentialHelper.findCredentialIndex(credentials, id)
        guard index >= 0, let object = credentials[index] as? [String: Any] else { return nil }
        return Json.stringify(object)
    }

    private func isSwtcAvatarVc(_ root: [String: Any]) -> Bool {
        switch Json.readString(root, "credentialSubject.standard")?.lowercased() {
        case "jingtumnft": return true
        case "erc-721": return false
        default: break
        }
        let nftIssuer = Json.readString(root, "credentialSubject.nftIssuer", default: "")
        let contractAddress = Json.readString(root, "credentialSubject.contractAddress", default: "")
        return !nftIssuer.isEmpty && contractAddress.isEmpty
    }

    private func generateAvatarNft(_ vc: String) async -> Nft? {
        let root = Json.parseObject(vc) ?? [:]
        if self.isSwtcAvatarVc(root) {
            return await self.generateSwtcNft(root, vc: vc)
        }
        return await self.generateEthrNft(root, vc: vc)
    }

    private func buildSwtcNft(_ root: [String: Any]) -> Nft? {
        let tokenId = Json.readString(root, "credentialSubject.tokenId", default: "")
        let nftIssuer = Json.readString(root, "credentialSubject.nftIssuer", default: "")
        let tokenName = Json.readString(root, "credentialSubject.tokenName", default: "")
        let issuance = Json.readString(root, "issuanceDate", default: "")
        return Nft(contract: nftIssuer, tokenId: tokenId, name: tokenName, uri: "",
                   issuanceDate: issuance, image: nil, hasLocal: false, chainId: nil)
    }

    private func buildEthrNft(_ root: [String: Any]) -> Nft? {
        let tokenId = Json.readString(root, "credentialSubject.tokenId", default: "")
        let contract = Json.readString(root, "credentialSubject.contractAddress", default: "")
        let chainId = Json.readLong(root, "credentialSubject.chainId", default: 0)
        let issuance = Json.readString(root, "issuanceDate", default: "")
        return Nft(contract: contract, tokenId: tokenId, name: "", uri: "",
                   issuanceDate: issuance, image: nil, hasLocal: false, chainId: chainId)
    }

    private func buildAvatarCredential(ownerDid: String, asset: DidAvatarAsset) -> DidAvatarCredential {
        let credentialId = DidCredentialHelper.buildAvatarCredentialId(ownerDid: ownerDid, asset: asset)
        if asset.isSwtc {
            return DidAvatarCredential(
                credentialId: credentialId, image: asset.image, name: asset.name,
                contract: asset.issuer, tokenId: asset.tokenId, issuer: asset.issuer,
                tokenName: asset.tokenName, chainId: nil, isSwtc: true, ownerDid: ownerDid
            )
        }
        let checksumContract = ChecksumUtils.toChecksumAddress(asset.contract, or: "")
        return DidAvatarCredential(
            credentialId: credentialId, image: asset.image, name: asset.name,
            contract: checksumContract, tokenId: asset.tokenId, issuer: checksumContract,
            tokenName: asset.tokenName, chainId: asset.chainId, isSwtc: false, ownerDid: ownerDid
        )
    }

    // MARK: - 内部：发布链

    private func resolveBaseDoc(_ did: String, _ currentDoc: String) async throws -> [String: Any]? {
        if !currentDoc.isEmpty {
            return Json.parseObject(currentDoc)
        }
        let chainDoc = await (try? self.resolver.resolve(did)) ?? ""
        if !chainDoc.isEmpty, !Json.isEmpty(chainDoc), let parsed = Json.parseObject(chainDoc) {
            return parsed
        }
        guard let local = try? await core.getDidDocument(did), !Json.isEmpty(local.doc) else { return nil }
        return Json.parseObject(local.doc)
    }

    private func resolveOwnerDidDocument(_ ownerDid: String) async -> String? {
        switch await self.resolveDid(ownerDid) {
        case let .document(doc) where !Json.isEmpty(doc):
            return doc
        case .missing, .error, .document:
            break
        }
        guard let local = try? await core.getDidDocument(ownerDid), !Json.isEmpty(local.doc) else { return nil }
        return local.doc
    }

    private func publishDid(did: String, privateKey: String, didDocument: String) async throws -> PublishDidResult {
        try await self.bridge.callTyped(
            method: "publishDid",
            params: ["did": did, "privateKey": privateKey, "didDocument": didDocument],
            asType: PublishDidResult.self
        )
    }

    /// 返回 nil = didStat 调用失败；"" = 成功但无 previousCid。
    /// 调用方（`applyPreviousCid`）对两者一视同仁：按「无 previousCid」继续发布（与 Kotlin 对齐）。
    private func readDidStatCid(_ did: String) async -> String? {
        guard let result: DidStatResult = try? await bridge.callTyped(
            method: "didStat", params: ["did": did], asType: DidStatResult.self
        ) else {
            return nil
        }
        return result.cid ?? ""
    }

    /// 把 `previousCid`（读 `didStat`）写进文档的 IpfsStorage service。
    ///
    /// **不再因 stat 取不到而中止发布**——与 Kotlin `DidSdk.applyPreviousCid` 对齐（Kotlin 的 `readDidStatCid`
    /// 失败返回空串 → `isBlank()` 直接返回、照常发布）。刚创建的 DID 其 stat 往往还没就绪，fail-closed 会让
    /// 「创建身份 → 立即绑定手机 VC / 改昵称 / 改头像」必然失败（Android 正常、iOS 失败）。
    /// 代价：该次发布不带 `previousCid`（IPFS 版本链少一环），与 Kotlin 行为一致。
    private func applyPreviousCid(_ json: inout [String: Any], did: String) async {
        let previousCid = await self.readDidStatCid(did) ?? ""
        guard !previousCid.isEmpty else { return }
        let services = DidDocumentEditor.services(from: json)
        let updatedServices: [Any] = services.map { element -> Any in
            guard let service = element as? [String: Any] else { return element }
            return DidDocumentEditor.serviceWithPreviousCid(did: did, service: service, previousCid: previousCid)
        }
        DidDocumentEditor.setServices(updatedServices, on: &json)
    }

    /// 发布已编辑 DID 文档的收尾：set `updated` → 删 `did` 键 → publish → 成功后落库。
    /// `save` 仅在 publish 成功（code == "0"）时调用；返回 (成功, 最终文档)。
    /// 闭包不标 @MainActor：调用点（门面 @MainActor 上下文）创建的闭包自然继承 MainActor 隔离，
    /// 落库调用（core 亦 @MainActor）无需额外标注（见 review 优化 #3）。
    private func publishEditedDocument(
        did: String,
        privateKey: String,
        json: inout [String: Any],
        save: @escaping (String, String) async throws -> Void
    ) async -> (success: Bool, didDocument: String?) {
        json["updated"] = Date.nowISO()
        json.removeValue(forKey: "did")
        do {
            let res = try await self.publishDid(did: did, privateKey: privateKey, didDocument: Json.stringify(json))
            guard res.code == "0" else { return (false, nil) }
            let finalDoc = Json.stringify(json)
            try await save(did, finalDoc)
            return (true, finalDoc)
        } catch {
            return (false, nil)
        }
    }

    private func generateAvatarVc(privateKey: String, did: String, selectedAvatar: DidAvatarCredential) async throws -> String {
        try await self.generateNftVc(
            privateKey: privateKey,
            ownerDid: did,
            credentialData: DidCredentialHelper.fromAvatarCredential(ownerDid: did, avatar: selectedAvatar)
        )
    }

    private func generateNftVc(privateKey: String, ownerDid: String, credentialData: UnifiedNftCredentialData) async throws -> String {
        try await self.bridge.call(method: "generateVC", params: self.buildGenerateVcParams(privateKey: privateKey, ownerDid: ownerDid, credentialData: credentialData))
    }

    /// 校验失败必须向上抛（P1：#3 旧实现返回 `[:]` 空参继续调桥，错误信息全丢、
    /// 下游报错无法定位；调用方（写操作）catch 后会记日志并返回失败）。
    private func buildGenerateVcParams(privateKey: String, ownerDid: String, credentialData: UnifiedNftCredentialData) throws -> [String: Any] {
        try DidCredentialHelper.validateCredentialData(credentialData)
        return [
            "id": DidCredentialHelper.generateVcId(credentialData),
            "types": DidCredentialHelper.vcTypesFor(credentialData),
            "subject": DidCredentialHelper.buildNftSubject(credentialData),
            "privateKey": privateKey,
            "address": String(ownerDid.split(separator: ":").last ?? ""),
            "did": ownerDid,
            "expirationDate": Date.nowISO(offsetMillis: credentialData.expirationDurationMs),
            "contextType": DidCredentialHelper.contextTypeFor(credentialData)
        ]
    }

    func ensureCredentialsArrayInDidDocument(_ didDocJson: String) -> String {
        guard var json = Json.parseObject(didDocJson) else { return didDocJson }
        if json["credentials"] == nil {
            json["credentials"] = [Any]()
        }
        return Json.stringify(json)
    }
}
