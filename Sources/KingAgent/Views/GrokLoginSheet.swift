import AppKit
import SwiftUI

/// grok 登录面板。设备码由远端 CLI 从 stderr 推上来，这里只负责展示与跳转。
struct GrokLoginSheet: View {
    let phase: GrokLoginPhase?
    let onClose: () -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("登录 Grok")
                .font(.title3.weight(.semibold))
            content
            HStack {
                Spacer()
                Button(closeTitle) { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var closeTitle: String {
        switch phase {
        case .signedIn: return "完成"
        case .failed: return "关闭"
        default: return "取消"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case nil, .starting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在向远端请求设备码…")
                    .foregroundStyle(.secondary)
            }

        case .awaitingAuthorization(let url, let code):
            VStack(alignment: .leading, spacing: 10) {
                Text("在浏览器里打开这个链接，并输入验证码：")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Text(url ?? "（等待远端输出链接…）")
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Spacer()
                    if let url, let link = URL(string: url) {
                        Button("打开") { openURL(link) }
                    }
                }

                if let code {
                    HStack(spacing: 8) {
                        Text("验证码")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text(code)
                            .font(.system(size: 20, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(code, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.plain)
                        .help("复制验证码")
                    }
                }

                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("等待授权…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case .signedIn(let email):
            Label(
                email.map { "已登录为 \($0)" } ?? "登录成功，凭据已写入远端",
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green)

        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label("登录未完成", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
