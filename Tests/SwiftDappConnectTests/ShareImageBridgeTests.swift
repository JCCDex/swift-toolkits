import Foundation
@testable import SwiftDappConnect
import Testing

/// Minimal PNG whose IHDR reports `width`×`height` (no full IDAT needed for ShareImagePayload).
private func pngWithSize(width: Int, height: Int) -> Data {
    var b = [UInt8](repeating: 0, count: 24)
    b[0] = 0x89; b[1] = 0x50; b[2] = 0x4E; b[3] = 0x47
    b[4] = 0x0D; b[5] = 0x0A; b[6] = 0x1A; b[7] = 0x0A
    b[11] = 13
    b[12] = 0x49; b[13] = 0x48; b[14] = 0x44; b[15] = 0x52 // IHDR
    func putBe(_ off: Int, _ v: Int) {
        b[off] = UInt8((v >> 24) & 0xFF)
        b[off + 1] = UInt8((v >> 16) & 0xFF)
        b[off + 2] = UInt8((v >> 8) & 0xFF)
        b[off + 3] = UInt8(v & 0xFF)
    }
    putBe(16, width)
    putBe(20, height)
    return Data(b)
}

/// Minimal JPEG SOF0 whose frame size is `width`×`height` (`segLen` ≥ 8).
private func jpegWithSize(width: Int, height: Int) -> Data {
    Data([
        0xFF, 0xD8,
        0xFF, 0xC0,
        0x00, 0x08,
        0x08,
        UInt8((height >> 8) & 0xFF), UInt8(height & 0xFF),
        UInt8((width >> 8) & 0xFF), UInt8(width & 0xFF),
    ])
}

private let pngBytes = pngWithSize(width: 1, height: 1)
private let jpegBytes = jpegWithSize(width: 1, height: 1)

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

    @Test func `rejects unpadded base64 and non-ascii whitespace`() {
        // Same vector as Kotlin: 10 decoded bytes → base64 that needs `=` padding.
        let ten = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        let padded = ten.base64EncodedString()
        let unpadded = padded.replacingOccurrences(of: "=", with: "")
        #expect(unpadded.count % 4 != 0)
        do {
            _ = try ShareImagePayload.decode(unpadded)
            #expect(Bool(false), "expected unpadded base64 to fail")
        } catch DAppConnectError.invalidParams(let text) {
            #expect(text == "Image is not valid base64")
        } catch {
            #expect(Bool(false), "unexpected: \(error)")
        }
        do {
            _ = try ShareImagePayload.decode(pngBytes.base64EncodedString() + "\u{00A0}")
            #expect(Bool(false), "expected non-ascii whitespace to fail")
        } catch is DAppConnectError {
            // ok
        } catch {
            #expect(Bool(false), "unexpected: \(error)")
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
        do {
            _ = try ShareImagePayload.decode(String(repeating: "A", count: ShareImagePayload.maxImageBytes * 2))
            #expect(Bool(false), "expected huge raw string to fail")
        } catch DAppConnectError.invalidParams(let text) {
            #expect(text == "Image too large")
        } catch {
            #expect(Bool(false), "unexpected: \(error)")
        }
    }

    @Test func `rejects oversized payload`() {
        var big = Data(count: ShareImagePayload.maxImageBytes + 1)
        big.replaceSubrange(0 ..< pngBytes.count, with: pngBytes)
        do {
            _ = try ShareImagePayload.decode(big.base64EncodedString())
            #expect(Bool(false), "expected oversized payload to fail")
        } catch DAppConnectError.invalidParams(let text) {
            #expect(text == "Image too large")
        } catch {
            #expect(Bool(false), "unexpected: \(error)")
        }
    }

    @Test func `rejects oversized png side from header`() {
        let side = pngWithSize(width: ShareImagePayload.maxImageSidePx + 1, height: 1)
        do {
            _ = try ShareImagePayload.decode(side.base64EncodedString())
            #expect(Bool(false), "expected oversized png side to fail")
        } catch DAppConnectError.invalidParams(let text) {
            #expect(text == "Image side exceeds \(ShareImagePayload.maxImageSidePx) px")
        } catch {
            #expect(Bool(false), "unexpected: \(error)")
        }
    }

    @Test func `rejects oversized jpeg side from header`() {
        let jpegSide = jpegWithSize(width: 1, height: ShareImagePayload.maxImageSidePx + 1)
        do {
            _ = try ShareImagePayload.decode(jpegSide.base64EncodedString())
            #expect(Bool(false), "expected oversized jpeg side to fail")
        } catch DAppConnectError.invalidParams(let text) {
            #expect(text == "Image side exceeds \(ShareImagePayload.maxImageSidePx) px")
        } catch {
            #expect(Bool(false), "unexpected: \(error)")
        }
    }

    @Test func `rejects oversized pixel count from header`() {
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
        let huge = pngWithSize(width: 8192, height: 8192)
        #expect(message(huge.base64EncodedString()) == "Image exceeds \(ShareImagePayload.maxImagePixels) pixels")
    }

    @Test func `accepts exact side and pixel budget boundaries`() throws {
        // 8192×4096 == maxImagePixels; side exact 8192; one pixel over rejects.
        let exactPixels = pngWithSize(width: 8192, height: 4096)
        #expect(try ShareImagePayload.decode(exactPixels.base64EncodedString()) == exactPixels)
        let exactSide = pngWithSize(width: 8192, height: 1)
        #expect(try ShareImagePayload.decode(exactSide.base64EncodedString()) == exactSide)
        let over = pngWithSize(width: 8192, height: 4097)
        do {
            _ = try ShareImagePayload.decode(over.base64EncodedString())
            #expect(Bool(false), "expected over-budget pixels to fail")
        } catch DAppConnectError.invalidParams(let text) {
            #expect(text == "Image exceeds \(ShareImagePayload.maxImagePixels) pixels")
        } catch {
            #expect(Bool(false), "unexpected: \(error)")
        }
    }

    @Test func `reads minimal jpeg sof and rejects short segLen`() throws {
        let ok = jpegWithSize(width: 2, height: 3)
        #expect(ShareImagePayload.readDimensions(ok)?.width == 2)
        #expect(ShareImagePayload.readDimensions(ok)?.height == 3)
        #expect(try ShareImagePayload.decode(ok.base64EncodedString()) == ok)
        let shortSof = Data([0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x02, 0x08, 0x00, 0x01, 0x00, 0x01])
        #expect(ShareImagePayload.readDimensions(shortSof) == nil)
    }

    @Test func `rejects unicode whitespace edges`() {
        do {
            _ = try ShareImagePayload.decode("\u{2003}" + pngBytes.base64EncodedString())
            #expect(Bool(false), "expected EM SPACE edge to fail")
        } catch is DAppConnectError {
            // ok
        } catch {
            #expect(Bool(false), "unexpected: \(error)")
        }
    }

    @Test func `postMessagePeek requires network and nonce not id`() {
        let withNonce = #"{"name":"x","network":"swtc","nonce":"n-1","pad":"\#(String(repeating: "a", count: 5000))"}"#
        let a = PostMessagePeek.peekIds(withNonce)
        #expect(a?.network == "swtc")
        #expect(a?.nonce == "n-1")
        #expect(PostMessagePeek.peekIds(#"{"network":"eth","id":"7","pad":"\#(String(repeating: "b", count: 5000))"}"#) == nil)
        #expect(PostMessagePeek.peekIds(#"{"name":"x","pad":"y"}"#) == nil)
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

    @Test func `non string title is rejected`() async {
        let provider = RecordingShareProvider()
        let payload = await makeInterface(provider: provider).route(
            request("ccdao_shareImage", params: [["channel": "wechat", "image": pngBytes.base64EncodedString(), "title": 42]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(payload) == -32602)
        #expect(provider.shared.isEmpty)
    }

    @Test func `provider timeout maps to failed`() async {
        let previous = WebAppInterface.shareProviderTimeoutNs
        WebAppInterface.shareProviderTimeoutNs = 50_000_000 // 50ms
        defer { WebAppInterface.shareProviderTimeoutNs = previous }
        let provider = GatedShareProvider()
        let interface = makeInterface(provider: provider)
        let payload = await interface.route(
            request("ccdao_shareImage", params: [["channel": "qq", "image": pngBytes.base64EncodedString()]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(payload) == ShareErrorCodes.failed)
        #expect((payload["error"] as? [String: Any])?["message"] as? String == "Share or save timed out")
        provider.open()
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

    @Test func `rejects oversized dimensions before provider`() async {
        let provider = RecordingShareProvider()
        let huge = pngWithSize(width: 8193, height: 1).base64EncodedString()
        let payload = await makeInterface(provider: provider).route(
            request("ccdao_shareImage", params: [["channel": "wechat", "image": huge]]),
            origin: "https://dapp.com"
        )
        #expect(errorCode(payload) == -32602)
        #expect(provider.shared.isEmpty)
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

    @Test func `oversized postMessage best effort reject with nonce`() {
        #expect(WebAppInterface.isAcceptablePostMessageByteCount(WebAppInterface.maxPostMessageBytes))
        #expect(!WebAppInterface.isAcceptablePostMessageByteCount(WebAppInterface.maxPostMessageBytes + 1))
        let body = #"{"name":"ccdao_saveImage","network":"swtc","id":"big-1","nonce":"n-big","pad":"x"}"#
        let payload = WebAppInterface.rejectOversizedPostMessage(body)
        #expect(payload?["nonce"] as? String == "n-big")
        #expect(errorCode(payload ?? [:]) == -32600)
        #expect((payload?["error"] as? [String: Any])?["message"] as? String == "Request payload too large")
        #expect(WebAppInterface.rejectOversizedPostMessage(#"{"network":"swtc","id":"7","pad":"x"}"#) == nil)
        #expect(WebAppInterface.rejectOversizedPostMessage(#"{"name":"x","pad":"x"}"#) == nil)
    }
}
