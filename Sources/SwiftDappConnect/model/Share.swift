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
public enum ShareImagePayload {
    /// 解码后体积上限(3x 海报 PNG 通常远小于 2 MB)。
    public static let maxImageBytes = 8 * 1024 * 1024

    private static let maxBase64Chars = maxImageBytes / 3 * 4 + 8
    private static let maxDataUrlHeaderChars = 64
    private static let dataUrlHeaders = ["data:image/png;base64,", "data:image/jpeg;base64,", "data:image/jpg;base64,"]

    /// 接受裸 base64 或 `data:image/(png|jpeg);base64,` URL;仅放行 PNG / JPEG 字节。
    /// 其他 `data:` 头、以及空白以外的非 base64 字符一律拒绝(与 Kotlin 一致)。
    /// - Throws: `DAppConnectError.invalidParams`(格式错误、超限、非图片)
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
        var compact = String(String.UnicodeScalarView(base64.unicodeScalars.filter { !asciiTrimSet($0) }))
        switch compact.count % 4 {
        case 0:
            break
        case 1:
            throw DAppConnectError.invalidParams("Image is not valid base64")
        case 2:
            compact.append("==")
        case 3:
            compact.append("=")
        default:
            break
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
        return data
    }

    private static func isPng(_ data: Data) -> Bool {
        data.count > 8 && data.starts(with: [0x89, 0x50, 0x4E, 0x47])
    }

    private static func isJpeg(_ data: Data) -> Bool {
        data.count > 3 && data.starts(with: [0xFF, 0xD8])
    }
}
