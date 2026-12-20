// Adapted from XIaodou0416/Beans-Music (MIT); see ThirdPartyNotices/Beans-Music.md.
import Foundation
enum ProviderRequestError: LocalizedError {
    case network
    case needLogin
    case httpStatus(Int, String)
    case decoding(String)
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .network: return String(localized: "网络连接失败，请检查网络")
        case .needLogin: return String(localized: "需要登录")
        case .httpStatus(let code, let snippet):
            return snippet.isEmpty
                ? String(localized: "服务器响应异常（\(code)）")
                : String(localized: "服务器响应异常（\(code)）\(snippet)")
        case .decoding:
            return String(localized: "音乐平台响应格式异常，请稍后重试")
        case .unknown(let message): return message
        }
    }
}
