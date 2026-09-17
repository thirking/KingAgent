import Foundation

/// grok 官方登录态。
///
/// 三态按「用户要不要动手」划分，而不是按 token 有没有过期：access token 过期但
/// `refresh_token` 还在时，CLI 下次运行会自行续期，这时候催用户去重新登录是错的。
/// 身份存在 `~/.grok/auth.json`，与渠道所在的 `~/.grok/config.toml` 是两个文件。
enum GrokAuthState: String, Sendable {
    /// 凭据未过期。
    case valid
    /// 已过期但留有 refresh_token，CLI 会静默续期——只需提示，不必登录。
    case refreshable
    /// 没有凭据，或过期且没有 refresh_token——必须 `grok login`。
    case loginRequired
}

struct GrokAuthStatus: Sendable, Equatable {
    var state: GrokAuthState
    /// 登录邮箱，仅用于展示；取的是 auth.json 里的非凭据字段。
    var email: String?
    var expiresAt: Date?
    /// 判定依据的一句话说明，界面直接展示。
    var detail: String
}
