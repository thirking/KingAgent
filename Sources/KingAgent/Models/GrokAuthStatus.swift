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
    ///
    /// 取值必须显式写成下划线形式，与远端脚本输出（以及 `scripts/probe_grok_auth.py`）
    /// 一致。隐式 rawValue 会变成 `loginRequired`，与脚本输出的 `login_required` 对不上，
    /// `GrokAuthState(rawValue:)` 会静默返回 nil，界面就显示成「未检测」。
    case loginRequired = "login_required"
    /// 远端读取失败，判断不了。不能当成「未登录」——那是两回事，红色未登录会误导排查。
    case unknown = "unknown"
}

struct GrokAuthStatus: Sendable, Equatable {
    var state: GrokAuthState
    /// 登录邮箱，仅用于展示；取的是 auth.json 里的非凭据字段。
    var email: String?
    var expiresAt: Date?
    /// 判定依据的一句话说明，界面直接展示。
    var detail: String
}

/// grok 官方账号额度（TUI `/usage` 的 Usage limit 页同源）。
///
/// 来自 `cli-chat-proxy.grok.com/v1/billing?format=credits`，必须先有官方登录态
/// （auth.json 里的 session token）。这是**账号**额度，不是会话 token 用量——后者
/// 走 `grok usage <session-id>`，与登录无关。
struct GrokBillingUsage: Sendable, Equatable {
    /// 0–100，账号额度已用百分比；拿不到时 nil。
    var creditUsagePercent: Double?
    var periodStart: Date?
    var periodEnd: Date?
    /// 查询失败时的原因；成功时为空串。不要把「没登录」和「网络失败」混成同一句。
    var detail: String
}
