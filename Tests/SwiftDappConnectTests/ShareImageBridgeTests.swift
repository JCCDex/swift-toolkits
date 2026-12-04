import Foundation
@testable import SwiftDappConnect
import Testing

private let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
private let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00])

@MainActor
private final class RecordingShareProvider: ShareProvider {
    var shared: [(channel: ShareChannel, image: Data, title: String?, origin: String)] = []
    var saved: [(image: Data, origin: String)] = []
    var failure: DAppConnectError?

    func shareImage(channel: ShareChannel, image: Data, title: String?, origin: String) async throws {
        if let failure { throw failure }
        shared.append((channel, image, title, origin))
    }

    func saveImage(_ image: Data, origin: String) async throws {
        if let failure { throw failure }
        saved.append((image, origin))
    }
}

@MainActor
private final class GatedShareProvider: ShareProvider {
    var started = false
    var saveCalls = 0
    private var gate: CheckedContinuation<Void, Never>?

    func shareImage(channel: ShareChannel, image: Data, title: String?, origin: String) async throws {
        started = true
        await withCheckedContinuation { gate = $0 }
    }

    func saveImage(_ image: Data, origin: String) async throws {
        saveCalls += 1
    }

    func open() {
        gate?.resume()
        gate = nil
    }
}

@MainActor
private func makeInterface(provider: (any ShareProvider)? = nil) -> WebAppInterface {
    WebAppInterface(
        ethMiddleware: FakeEthMiddleware(),
        swtcMiddleware: FakeSwtcMiddleware(),
        shareProvider: provider
    )
}

private func request(_ name: String, params: [Any]?) -> DAppRequest {
    DAppRequest(name: name, network: "eth", id: "1", nonce: "nonce-1", params: params)
}

private func errorCode(_ payload: [String: Any]) -> Int? {
    (payload["error"] as? [String: Any])?["code"] as? Int
}

struct ShareImagePayloadTests {
    @Test func `decodes raw base64 png`() throws {
        #expect(try ShareImagePayload.decode(pngBytes.base64EncodedString()) == pngBytes)
    }

    @Test func `decodes data url jpeg`() throws {
        let url = "data:image/jpeg;base64," + jpegBytes.base64EncodedString()
        #expect(try ShareImagePayload.decode(url) == jpegBytes)
    }

    @Test func `rejects blank, invalid and non image payloads`() {
        func message(_ raw: String) -> String? {
            do {
                _ = try ShareImagePayload.decode(raw)
                return nil
            } catch DAppConnectError.invalidParams(let text) {
                return text
            } catch {
                return "unexpected: \(error)"
            }
        }
        #expect(message("  ") == "Missing image")
        #expect(message("!!not base64!!") == "Image is not valid base64")
        #expect(message(Data("<svg></svg>".utf8).base64EncodedString()) == "Only PNG or JPEG images are supported")
    }

    @Test func `accepts wrapped base64 and case-insensitive data url header`() throws {
        let wrapped = pngBytes.base64EncodedString().enumerated().map { $0.offset % 4 == 3 ? "\($0.element)\r\n" : "\($0.element)" }.joined()
        #expect(try ShareImagePayload.decode(wrapped) == pngBytes)
        #expect(try ShareImagePayload.decode("DATA:IMAGE/PNG;BASE64," + pngBytes.base64EncodedString()) == pngBytes)
    }

    @Test func `accepts unpadded base64 and rejects non-ascii whitespace`() throws {
        let unpaddedBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        let b64 = unpaddedBytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
        #expect(try ShareImagePayload.decode(b64) == unpaddedBytes)
        #expect(throws: DAppConnectError.self) {
            try ShareImagePayload.decode(pngBytes.base64EncodedString() + "\u{00A0}")
        }
    }

    @Test func `rejects foreign data urls and stray characters`() {
        let b64 = pngBytes.base64EncodedString()
        for raw in [
            "data:text/html;base64," + b64,
            "data:image/svg+xml;base64," + b64,
            "data:image/png," + b64,
            "x" + b64 + ",y",
            b64 + "!!",
        ] {
            #expect(throws: DAppConnectError.self) { try ShareImagePayload.decode(raw) }
        }
    }

    @Test func `rejects huge raw string`() {
        #expect(throws: DAppConnectError.invalidParams("Image too large")) {
            try ShareImagePayload.decode(String(repeating: "A", count: ShareImagePayload.maxImageBytes * 2))
        }
    }

    @Test func `rejects oversized payload`() {
        let big = Data(count: ShareImagePayload.maxImageBytes + 1).base64EncodedString()
        #expect(throws: DAppConnectError.invalidParams("Image too large")) { try ShareImagePayload.decode(big) }
    }
}

@MainActor struct ShareImageBridgeTests {
    @Test func `method names map to share cases`() {
        #expect(DAppMethod.fromValue("ccdao_shareImage") == .ccdaoShareImage)
        #expect(DAppMethod.fromValue("ccdao_saveImage") == .ccdaoSaveImage)
    }

    @Test func `share forwards channel image title and origin`() async {
        let provider = RecordingShareProvider()
        let payload = await makeInterface(provider: provider).route(
            request("ccdao_shareImage", params: [["channel": "wechat", "image": pngBytes.base64EncodedString(), "title": "Streak"]]),
            origin: "https://dapp.com"
        )
        #expect((payload["result"] as? [String: Any])?["ok"] as? Bool == true)
        #expect(provider.shared.count == 1)
        #expect(provider.shared.first?.channel == .wechat)
        #expect(provider.shared.first?.image == pngBytes)
        #expect(provider.shared.first?.title == "Streak")
        #expect(provider.shared.first?.origin == "https://dapp.com")
    }

    @Test func `save forwards image`() async {
        let provider = RecordingShareProvider()
        let payload = await makeInterface(provider: provider).route(
            request("ccdao_saveImage", params: [["image": pngBytes.base64EncodedString()]]),
            origin: "https://dapp.com"
        )
        #expect((payload["result"] as? [String: Any])?["ok"] as? Bool == true)
        #expect(provider.saved.count == 1)
    }

    @Test func `missing provider returns not configured`() async {
        let payload = await makeInterface().route(
            request("ccdao_saveImage", params: [["image": pngBytes.base64EncodedString()]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(payload) == ShareErrorCodes.notConfigured)
    }

    @Test func `share and save run one at a time`() async {
        let provider = GatedShareProvider()
        let interface = makeInterface(provider: provider)
        let params: [Any] = [["channel": "qq", "image": pngBytes.base64EncodedString()]]
        let first = Task { @MainActor in
            let payload = await interface.route(request("ccdao_shareImage", params: params), origin: "https://dapp.com")
            return (payload["result"] as? [String: Any])?["ok"] as? Bool == true
        }
        while !provider.started { await Task.yield() }

        let second = await interface.route(
            request("ccdao_saveImage", params: [["image": pngBytes.base64EncodedString()]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(second) == ShareErrorCodes.failed)
        #expect(provider.saveCalls == 0)

        provider.open()
        #expect(await first.value)

        let third = await interface.route(
            request("ccdao_saveImage", params: [["image": pngBytes.base64EncodedString()]]),
            origin: "https://dapp.com"
        )
        #expect((third["result"] as? [String: Any])?["ok"] as? Bool == true)
        #expect(provider.saveCalls == 1)
    }

    @Test func `invalid params win over missing provider`() async {
        let interface = makeInterface()
        let badChannel = await interface.route(
            request("ccdao_shareImage", params: [["channel": "album", "image": pngBytes.base64EncodedString()]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(badChannel) == -32602)
        let nonString = await interface.route(
            request("ccdao_saveImage", params: [["image": 12345]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(nonString) == -32602)
    }

    @Test func `blank title is dropped and long title is cut`() async {
        let provider = RecordingShareProvider()
        let interface = makeInterface(provider: provider)
        for title in ["   ", String(repeating: "😀", count: 80), String(repeating: "e\u{0301}", count: 64)] {
            _ = await interface.route(
                request("ccdao_shareImage", params: [["channel": "qq", "image": pngBytes.base64EncodedString(), "title": title]]),
                origin: "https://dapp.com"
            )
        }
        #expect(provider.shared.count == 3)
        #expect(provider.shared[0].title == nil)
        #expect(provider.shared[1].title == String(repeating: "😀", count: 64))
        #expect((provider.shared[2].title?.unicodeScalars.count ?? 0) <= 64)
    }

    @Test func `invalid params return minus 32602`() async {
        let interface = makeInterface(provider: RecordingShareProvider())
        let noParams = await interface.route(request("ccdao_shareImage", params: nil), origin: "https://dapp.com")
        #expect(errorCode(noParams) == -32602)
        let badChannel = await interface.route(
            request("ccdao_shareImage", params: [["channel": "weibo", "image": pngBytes.base64EncodedString()]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(badChannel) == -32602)
        for removed in ["moments", "qzone", "album"] {
            let payload = await interface.route(
                request("ccdao_shareImage", params: [["channel": removed, "image": pngBytes.base64EncodedString()]]),
                origin: "https://dapp.com"
            )
            #expect(errorCode(payload) == -32602)
        }
        let badImage = await interface.route(
            request("ccdao_saveImage", params: [["image": "AAAA"]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(badImage) == -32602)
    }

    @Test func `provider failures keep their codes`() async {
        let provider = RecordingShareProvider()
        let interface = makeInterface(provider: provider)
        let params: [Any] = [["channel": "qq", "image": pngBytes.base64EncodedString()]]

        provider.failure = .shareAppNotInstalled("QQ is not installed")
        #expect(errorCode(await interface.route(request("ccdao_shareImage", params: params), origin: "https://dapp.com")) == 32011)
        provider.failure = .sharePermissionDenied("denied")
        #expect(errorCode(await interface.route(request("ccdao_shareImage", params: params), origin: "https://dapp.com")) == 32012)
        provider.failure = .shareFailed("boom")
        #expect(errorCode(await interface.route(request("ccdao_shareImage", params: params), origin: "https://dapp.com")) == 32013)
        provider.failure = .userRejected("cancelled")
        #expect(errorCode(await interface.route(request("ccdao_shareImage", params: params), origin: "https://dapp.com")) == 4001)
    }

    @Test func `oversized postMessage byte count is rejected`() {
        #expect(WebAppInterface.isAcceptablePostMessageByteCount(WebAppInterface.maxPostMessageBytes))
        #expect(!WebAppInterface.isAcceptablePostMessageByteCount(WebAppInterface.maxPostMessageBytes + 1))
    }
}
