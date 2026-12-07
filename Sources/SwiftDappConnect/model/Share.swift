import Foundation

/// `ccdao_shareImage` 支持的社交渠道(与 Kotlin `ShareChannel` 的 wire 值一致)。保存相册走 `ccdao_saveImage`。
public enum ShareChannel: String, Sendable, CaseIterable {
    case wechat
    case qq
}

/// 图片分享/保存桥的自定义 RPC 错误码(与 Kotlin `ShareErrorCodes` 一致,位于 32000 钱包错误段)。
public enum ShareErrorCodes {
    /// 宿主未配置图片分享能力(未注入 `ShareProvider`)。
    public static let notConfigured = 32010
    /// 目标 App(微信 / QQ)未安装。
    public static let appNotInstalled = 32011
    /// 用户拒绝了相册权限。
    public static let permissionDenied = 32012
    /// 其他分享 / 保存失败。
    public static let failed = 32013
}

/// 图片分享/保存失败的 `DAppConnectError` 工厂:携带稳定错误码,经 `failure()` 原样回传页面。
public extension DAppConnectError {
    static func shareNotConfigured(_ message: String) -> DAppConnectError {
        .transaction(message: message, code: ShareErrorCodes.notConfigured)
    }

    static func shareAppNotInstalled(_ message: String) -> DAppConnectError {
        .transaction(message: message, code: ShareErrorCodes.appNotInstalled)
    }

    static func sharePermissionDenied(_ message: String) -> DAppConnectError {
        .transaction(message: message, code: ShareErrorCodes.permissionDenied)
    }

    static func shareFailed(_ message: String) -> DAppConnectError {
        .transaction(message: message, code: ShareErrorCodes.failed)
    }
}

/// 解码并校验 `ccdao_shareImage` / `ccdao_saveImage` 携带的 base64 图片(规则与 Kotlin `ShareImagePayload` 一致)。
///
/// 契约:
/// - **标准带 padding** 的 base64(拒绝未补齐 `=` 的输入,与 Kotlin `Base64.getDecoder()` 对齐)。
/// - PNG / JPEG 魔数;解码后 ≤ ``maxImageBytes``。
/// - 尺寸来自 PNG IHDR / JPEG SOF(**不做完整位图解码**):单边 ≤ ``maxImageSidePx``,宽×高 ≤ ``maxImagePixels``。
public enum ShareImagePayload {
    /// 解码后体积上限(3x 海报 PNG 通常远小于 2 MB)。
    public static let maxImageBytes = 8 * 1024 * 1024
    /// 单边像素上限。
    public static let maxImageSidePx = 8192
    /// 总像素上限(宽 × 高)。
    public static let maxImagePixels = 32 * 1024 * 1024

    private static let maxBase64Chars = maxImageBytes / 3 * 4 + 8
    private static let maxDataUrlHeaderChars = 64
    private static let dataUrlHeaders = ["data:image/png;base64,", "data:image/jpeg;base64,", "data:image/jpg;base64,"]

    /// 接受裸 base64 或 `data:image/(png|jpeg);base64,` URL;仅放行 PNG / JPEG 字节。
    /// 其他 `data:` 头、以及空白以外的非 base64 字符一律拒绝;base64 必须带标准 padding。
    /// - Throws: `DAppConnectError.invalidParams`(格式错误、超限、非图片、尺寸超限)
    public static func decode(_ raw: String) throws -> Data {
        guard raw.utf8.count <= maxBase64Chars + maxDataUrlHeaderChars else {
            throw DAppConnectError.invalidParams("Image too large")
        }
        let asciiTrimSet: (UnicodeScalar) -> Bool = {
            $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r"
        }
        var scalars = Substring.UnicodeScalarView(raw.unicodeScalars)
        while let first = scalars.first, asciiTrimSet(first) {
            scalars.removeFirst()
        }
        while let last = scalars.last, asciiTrimSet(last) {
            scalars.removeLast()
        }
        let trimmed = String(scalars)
        let headerPrefix = trimmed.prefix(maxDataUrlHeaderChars).lowercased()
        let base64: Substring
        if headerPrefix.hasPrefix("data:") {
            guard let header = dataUrlHeaders.first(where: { headerPrefix.hasPrefix($0) }) else {
                throw DAppConnectError.invalidParams("Unsupported data URL")
            }
            base64 = trimmed.dropFirst(header.count)
        } else {
            base64 = Substring(trimmed)
        }
        guard !base64.isEmpty else {
            throw DAppConnectError.invalidParams("Missing image")
        }
        guard base64.utf8.count <= maxBase64Chars else {
            throw DAppConnectError.invalidParams("Image too large")
        }
        let compact = String(String.UnicodeScalarView(base64.unicodeScalars.filter { !asciiTrimSet($0) }))
        guard !compact.isEmpty else {
            throw DAppConnectError.invalidParams("Missing image")
        }
        // Strict padding (Kotlin parity): length % 4 == 0; do not auto-pad unpadded input.
        guard compact.count % 4 == 0,
              compact.range(of: "^[A-Za-z0-9+/]*={0,2}$", options: .regularExpression) != nil
        else {
            throw DAppConnectError.invalidParams("Image is not valid base64")
        }
        guard let data = Data(base64Encoded: compact) else {
            throw DAppConnectError.invalidParams("Image is not valid base64")
        }
        guard data.count <= maxImageBytes else {
            throw DAppConnectError.invalidParams("Image too large")
        }
        guard isPng(data) || isJpeg(data) else {
            throw DAppConnectError.invalidParams("Only PNG or JPEG images are supported")
        }
        guard let dims = readDimensions(data), dims.width > 0, dims.height > 0 else {
            throw DAppConnectError.invalidParams("Image dimensions could not be read")
        }
        let width = dims.width
        let height = dims.height
        if width > maxImageSidePx || height > maxImageSidePx {
            throw DAppConnectError.invalidParams("Image side exceeds \(maxImageSidePx) px")
        }
        let pixels = Int64(width) * Int64(height)
        if pixels > Int64(maxImagePixels) {
            throw DAppConnectError.invalidParams("Image exceeds \(maxImagePixels) pixels")
        }
        return data
    }

    /// PNG IHDR or JPEG SOF size without allocating a full bitmap.
    public static func readDimensions(_ data: Data) -> (width: Int, height: Int)? {
        if isPng(data) { return readPngSize(data) }
        if isJpeg(data) { return readJpegSize(data) }
        return nil
    }

    private static func isPng(_ data: Data) -> Bool {
        data.count > 8 && data.starts(with: [0x89, 0x50, 0x4E, 0x47])
    }

    private static func isJpeg(_ data: Data) -> Bool {
        data.count > 3 && data.starts(with: [0xFF, 0xD8])
    }

    private static func readPngSize(_ data: Data) -> (Int, Int)? {
        guard data.count >= 24 else { return nil }
        let ihdr = [UInt8](data[12 ..< 16])
        guard ihdr == [0x49, 0x48, 0x44, 0x52] else { return nil }
        let width = u32be(data, 16)
        let height = u32be(data, 20)
        let maxIntAsU32 = UInt32(clamping: Int.max)
        guard width <= maxIntAsU32, height <= maxIntAsU32 else { return nil }
        return (Int(width), Int(height))
    }

    /// Scan SOF markers via `Data` indices (no full `[UInt8]` copy of up to 8 MiB).
    private static func readJpegSize(_ data: Data) -> (Int, Int)? {
        let count = data.count
        var i = 2
        while i + 1 < count {
            if data[i] != 0xFF {
                i += 1
                continue
            }
            var marker = Int(data[i + 1])
            i += 2
            while marker == 0xFF, i < count {
                marker = Int(data[i])
                i += 1
            }
            if marker == 0xD8 || marker == 0xD9 || marker == 0x01 { continue }
            if (0xD0 ... 0xD7).contains(marker) { continue }
            guard i + 1 < count else { return nil }
            let segLen = (Int(data[i]) << 8) | Int(data[i + 1])
            guard segLen >= 2 else { return nil }
            let isSof =
                (0xC0 ... 0xCF).contains(marker) && marker != 0xC4 && marker != 0xC8 && marker != 0xCC
            if isSof {
                // Length(2) + precision(1) + height(2) + width(2) ⇒ segLen >= 8, bytes through i+6.
                guard segLen >= 8, i + 7 <= count else { return nil }
                let height = (Int(data[i + 3]) << 8) | Int(data[i + 4])
                let width = (Int(data[i + 5]) << 8) | Int(data[i + 6])
                return (width, height)
            }
            guard i + segLen <= count else { return nil }
            i += segLen
        }
        return nil
    }

    private static func u32be(_ data: Data, _ off: Int) -> UInt32 {
        let b0 = UInt32(data[off])
        let b1 = UInt32(data[off + 1])
        let b2 = UInt32(data[off + 2])
        let b3 = UInt32(data[off + 3])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }
}

/// Best-effort `network` + `nonce` peel from a (possibly oversized) postMessage JSON
/// without a full parse of a multi-megabyte body (Kotlin `PostMessagePeek` parity).
///
/// Requires the provider UUID ``nonce`` (not numeric `id`): injected provider `requestQueue`
/// is keyed on `nonce`, so settling with `id` would not clear the pending callback.
public enum PostMessagePeek {
    private static let peekChars = 4096

    public struct Ids: Sendable, Equatable {
        public let network: String
        public let nonce: String
    }

    public static func peekIds(_ json: String) -> Ids? {
        let peek =
            json.count <= peekChars
                ? json
                : String(json.prefix(peekChars))
        guard let network = firstCapture(#""network"\s*:\s*"([^"]+)""#, in: peek), !network.isEmpty
        else { return nil }
        guard let nonce = firstCapture(#""nonce"\s*:\s*"([^"]+)""#, in: peek), !nonce.isEmpty
        else { return nil }
        return Ids(network: network, nonce: nonce)
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        guard let match = re.firstMatch(in: text, range: range), match.numberOfRanges >= 2,
              let r = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[r])
    }
}
