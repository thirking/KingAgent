import SwiftUI

/// 「Agent 运行中」指示器：把 thinking-robot 的线稿按原稿 240x240 坐标重绘，并驱动它原来的关键帧。
///
/// 为什么不直接吃那段 SVG：SwiftUI 读不了 SVG 里的 CSS 动画（`Image` 不认 `.svg`，`NSImage`
/// 只出静态首帧），要让它动就得挂 WebKit。这个指示器会常驻在消息流末尾，为它拉一个 WebKit
/// 内容进程不划算，所以用 SwiftUI 形状重画一遍：形状只有十来个，每帧的代价是几段路径求值。
struct ThinkingRobotView: View {
    /// 成品边长（pt）。视图已裁到笔迹包围盒，所以这个数基本就是观感尺寸。
    var size: CGFloat = 46

    /// 原稿画布边长与两条循环时长，对齐 SVG。
    private static let canvas: CGFloat = 240
    private static let cycle: Double = 3.6
    /// 浮动那条是 1.8s，正好是主循环的一半。
    private static let floatCycle: Double = 1.8

    /// 笔迹在 240 画布上的实际范围（含描边、含头部 ±3° 摆动与浮动的最外沿），由整周期扫帧量得
    /// 为 x 40.5..220.0、y 15.0..207.0。视图按这个方框裁边：不裁的话画布四周的空白会变成布局
    /// 盒子的一部分，消费方会在左边白白让出 10.5pt，笔迹与输入框左边对不齐。
    private static let artBox = CGRect(x: 32, y: 13, width: 196, height: 196)

    /// 旋转锚点是原稿 `transform-origin` 指向的包围盒底边中点：头 (120,191)，手 (115,187)。
    private static let headAnchor = UnitPoint(x: 120 / canvas, y: 191 / canvas)
    private static let handAnchor = UnitPoint(x: 115 / canvas, y: 187 / canvas)
    /// 灯泡的 `scale` 绕自身包围盒中心 (202, 61.5)。
    private static let ideaAnchor = UnitPoint(x: 202 / canvas, y: 61.5 / canvas)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
            // 相位取自绝对时间而不是出现时刻：循环动画没有起点，这样视图重建时也不会跳一帧。
            let elapsed = timeline.date.timeIntervalSinceReferenceDate
            figure(
                phase: elapsed.truncatingRemainder(dividingBy: Self.cycle) / Self.cycle,
                floatPhase: elapsed.truncatingRemainder(dividingBy: Self.floatCycle) / Self.floatCycle
            )
            .frame(width: Self.canvas, height: Self.canvas)
            // 把笔迹挪到裁切框原点，再把布局尺寸收到框大小。框外的画布空白是透明的，不用 clipped()。
            .offset(x: -Self.artBox.minX, y: -Self.artBox.minY)
            .frame(width: Self.artBox.width, height: Self.artBox.height, alignment: .topLeading)
            .scaleEffect(size / Self.artBox.width)
            .frame(width: size, height: size)
        }
        .accessibilityLabel("Agent 运行中")
    }

    private func figure(phase: Double, floatPhase: Double) -> some View {
        // 关键帧照抄原稿。原稿每段是 CSS `ease-in-out`，这里用 smoothstep 逼近：同为两端平缓的
        // S 形，在这种幅度（±3°、±7°）下肉眼看不出差别，省掉解三次贝塞尔的代码。
        let headAngle = keyframes(phase, [(0, 0), (0.18, 0), (0.30, -3), (0.43, 3), (0.56, -2), (0.70, 0), (1, 0)])
        let handAngle = keyframes(phase, [(0, 0), (0.20, 0), (0.35, -7), (0.48, 4), (0.60, 0), (1, 0)])
        // 点子是 `steps(1, end)`：42% 亮、67% 灭，中间不插值。
        let dots = stepped(phase, [(0, 0), (0.42, 1), (0.67, 0)])
        let ideaFade = keyframes(phase, [(0, 0), (0.55, 0), (0.65, 1), (0.78, 1), (0.88, 1), (1, 0)])
        let ideaScale = keyframes(phase, [(0, 0.65), (0.55, 0.65), (0.65, 1.08), (0.78, 1), (0.88, 1), (1, 0.7)])
        let ideaDrop = keyframes(phase, [(0, 8), (0.55, 8), (0.65, 0), (0.78, -2), (0.88, -2), (1, 5)])
        // 原稿给点子和灯泡都挂了 `.thought`，但它在样式表里排在 `.dots` / `.idea` 之前，被后者
        // 覆盖掉了，浮动其实从未生效。这里按原意补回来，两个元素同相，共用一个容器位移即可。
        let float = keyframes(floatPhase, [(0, 0), (0.5, -5), (1, 0)])

        return ZStack {
            // 原稿那条淡淡的地平线。
            Path { path in
                path.move(to: CGPoint(x: 55, y: 205))
                path.addLine(to: CGPoint(x: 185, y: 205))
            }
            .stroke(Ink.line, style: StrokeStyle(lineWidth: 4, lineCap: .round))
            .opacity(0.35)

            head()
                .rotationEffect(.degrees(headAngle), anchor: Self.headAnchor)
            arm()
                .rotationEffect(.degrees(handAngle), anchor: Self.handAnchor)

            ZStack {
                dotsView().opacity(dots)
                // 原稿写的是 `scale(.65) translateY(8px)`，即先平移后缩放，这里的修饰符顺序
                // 与之对应：offset 落在 scale 内层，位移同样会被缩放吃掉一份。
                ideaView()
                    .offset(y: ideaDrop)
                    .scaleEffect(ideaScale, anchor: Self.ideaAnchor)
                    .opacity(ideaFade)
            }
            .offset(y: float)
        }
        .frame(width: Self.canvas, height: Self.canvas)
    }

    /// 头部组：原稿里整组绕包围盒底边中点摆动，所以必须当成一个整体旋转。
    private func head() -> some View {
        // 顺序即原稿的绘制顺序：躯干 → 脖子 → 头 → 双耳 → 面罩 → 眼睛。
        ZStack {
            filled(Torso())
            bodyRect(111, 137, 18, 14)
            bodyRect(55, 50, 130, 92, radius: 38)
            bodyRect(48, 82, 20, 34, radius: 10)
            bodyRect(172, 82, 20, 34, radius: 10)
            RoundedRectangle(cornerRadius: 24)
                .fill(Ink.line)
                .frame(width: 96, height: 58)
                .position(x: 72 + 48, y: 67 + 29)
            eye(at: CGPoint(x: 101, y: 95))
            eye(at: CGPoint(x: 139, y: 95))
        }
        .frame(width: Self.canvas, height: Self.canvas)
    }

    /// 手臂组：原稿里绕 (115, 187) 点动。
    private func arm() -> some View {
        ZStack {
            filled(Forearm())
            filled(Palm())
        }
        .frame(width: Self.canvas, height: Self.canvas)
    }

    /// 三个由小到大的橙点。
    private func dotsView() -> some View {
        ZStack {
            dot(center: CGPoint(x: 174, y: 43), diameter: 8)
            dot(center: CGPoint(x: 187, y: 35), diameter: 12)
            dot(center: CGPoint(x: 202, y: 27), diameter: 16)
        }
        .frame(width: Self.canvas, height: Self.canvas)
    }

    /// 灯泡：橙色描边、无填充，连同灯丝与底座两道弧。
    private func ideaView() -> some View {
        ZStack {
            Bulb().stroke(Ink.accent, style: .robotStroke)
            Path { path in
                path.move(to: CGPoint(x: 202, y: 47))
                path.addLine(to: CGPoint(x: 202, y: 57))
                path.move(to: CGPoint(x: 197, y: 52))
                path.addLine(to: CGPoint(x: 207, y: 52))
            }
            .stroke(Ink.accent, style: .robotStroke)
            Path { path in
                path.move(to: CGPoint(x: 198, y: 79))
                path.addLine(to: CGPoint(x: 206, y: 79))
                path.move(to: CGPoint(x: 199, y: 85))
                path.addLine(to: CGPoint(x: 205, y: 85))
            }
            .stroke(Ink.accent, style: .robotStroke)
        }
        .frame(width: Self.canvas, height: Self.canvas)
    }

    /// 原稿的 `<rect class="body">`：机身色填充 + 描边。SVG 的描边居中压在边界上，SwiftUI 的
    /// `stroke` 同样居中，所以宽高可以直接给，不用把线宽扣掉一半。
    private func bodyRect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
                          radius: CGFloat = 0) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return shape
            .fill(Ink.body)
            .overlay(shape.stroke(Ink.line, style: .robotStroke))
            .frame(width: width, height: height)
            .position(x: x + width / 2, y: y + height / 2)
    }

    /// 原稿的 `<path class="body">`：开放路径也会被填充（fill-rule 与 SVG 一致，隐含闭合），
    /// 但描边仍只走原路径、不给隐含的那条边补线——两边行为相同。
    private func filled<S: Shape>(_ shape: S) -> some View {
        shape
            .fill(Ink.body)
            .overlay(shape.stroke(Ink.line, style: .robotStroke))
    }

    /// 面罩上的椭圆眼：用机身色，读起来才是「深色面罩上两个亮点」。
    private func eye(at center: CGPoint) -> some View {
        Ellipse()
            .fill(Ink.body)
            .frame(width: 10, height: 20)
            .position(center)
    }

    private func dot(center: CGPoint, diameter: CGFloat) -> some View {
        Circle()
            .fill(Ink.accent)
            .frame(width: diameter, height: diameter)
            .position(center)
    }

    /// 在关键帧之间求值；段内用 smoothstep 缓动。
    private func keyframes(_ phase: Double, _ stops: [(Double, Double)]) -> Double {
        guard let first = stops.first else { return 0 }
        guard phase > first.0 else { return first.1 }
        for (from, to) in zip(stops, stops.dropFirst()) where phase < to.0 {
            let span = to.0 - from.0
            guard span > 0 else { return to.1 }
            let t = (phase - from.0) / span
            return from.1 + (to.1 - from.1) * (t * t * (3 - 2 * t))
        }
        return stops[stops.count - 1].1
    }

    /// 离散跳变，对应 CSS 的 `steps(1, end)`：只在关键帧到点时翻值。
    private func stepped(_ phase: Double, _ stops: [(Double, Double)]) -> Double {
        stops.last { $0.0 <= phase }?.1 ?? 0
    }
}

/// 输入框上方的状态：跑的时候是机器人加最新一段思考，停了之后只留那段思考。
/// 这里原来是一个 `ProgressView`，和消息流末尾的机器人各自独立地说了一遍「在跑」。
struct AgentRunningView: View {
    /// 当前对话最新的一段思考。下一次发送之前都留着。
    let thinking: String
    /// 为假时不画机器人，也不标「思考中」——回合已经结束，只是把上一段留在这里。
    var isRunning: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if isRunning {
                ThinkingRobotView()
            }
            if !thinking.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if isRunning {
                        Text("思考中")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }

                    Text(preview)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        // 钉在输入框上方，截到 2 行：取这段思考的末尾，长思考才跟得上最新一句。
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// 两行预览用这段思考的最后两行。没有换行的长段则留末尾约两行的字。
    private var preview: String {
        let trimmed = thinking.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        if lines.count >= 2 {
            return lines.suffix(2).joined(separator: "\n")
        }
        guard let only = lines.first else { return "" }
        let limit = 160
        guard only.count > limit else { return only }
        return "…" + String(only.suffix(limit - 1))
    }
}

/// 原稿配色，照搬不动：`#252525` 深线 + `#fff` 白机身 + `#FA8C16` 橙色点缀。
///
/// 深色模式下**不做**明暗对调。对调会让外轮廓的深线溶进背景，所以曾经权衡过，结论是保持
/// 原样的贴纸感——深色背景上一块白机身是能接受的，别改回去当 bug 修。
private enum Ink {
    static let line = Color(white: 37.0 / 255)
    static let body = Color.white
    static let accent = Color(red: 0xFA / 255, green: 0x8C / 255, blue: 0x16 / 255)
}

private extension StrokeStyle {
    /// 原稿 `.body` / `.accent` 的线宽 5，圆头圆角。
    static let robotStroke = StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round)
}

/// `M86 139 C78 149 74 164 74 191 L166 191 C166 164 162 149 154 139 Z`
private struct Torso: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 86, y: 139))
        path.addCurve(to: CGPoint(x: 74, y: 191),
                      control1: CGPoint(x: 78, y: 149),
                      control2: CGPoint(x: 74, y: 164))
        path.addLine(to: CGPoint(x: 166, y: 191))
        path.addCurve(to: CGPoint(x: 154, y: 139),
                      control1: CGPoint(x: 166, y: 164),
                      control2: CGPoint(x: 162, y: 149))
        path.closeSubpath()
        return path
    }
}

/// `M95 187 C99 169 105 151 117 139 C122 134 129 137 130 143 C130 149 124 153 120 159 L112 177`
private struct Forearm: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 95, y: 187))
        path.addCurve(to: CGPoint(x: 117, y: 139),
                      control1: CGPoint(x: 99, y: 169),
                      control2: CGPoint(x: 105, y: 151))
        path.addCurve(to: CGPoint(x: 130, y: 143),
                      control1: CGPoint(x: 122, y: 134),
                      control2: CGPoint(x: 129, y: 137))
        path.addCurve(to: CGPoint(x: 120, y: 159),
                      control1: CGPoint(x: 130, y: 149),
                      control2: CGPoint(x: 124, y: 153))
        path.addLine(to: CGPoint(x: 112, y: 177))
        return path
    }
}

/// `M116 142 C116 135 120 130 126 130 C132 130 135 134 135 139 C135 145 130 149 125 149`
private struct Palm: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 116, y: 142))
        path.addCurve(to: CGPoint(x: 126, y: 130),
                      control1: CGPoint(x: 116, y: 135),
                      control2: CGPoint(x: 120, y: 130))
        path.addCurve(to: CGPoint(x: 135, y: 139),
                      control1: CGPoint(x: 132, y: 130),
                      control2: CGPoint(x: 135, y: 134))
        path.addCurve(to: CGPoint(x: 125, y: 149),
                      control1: CGPoint(x: 135, y: 145),
                      control2: CGPoint(x: 130, y: 149))
        return path
    }
}

/// `M188 52 C188 44 194 38 202 38 C210 38 216 44 216 52 C216 58 213 62 209 66 C207 68 206 71 206 74
///  H198 C198 71 197 68 195 66 C191 62 188 58 188 52 Z`
private struct Bulb: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 188, y: 52))
        path.addCurve(to: CGPoint(x: 202, y: 38),
                      control1: CGPoint(x: 188, y: 44),
                      control2: CGPoint(x: 194, y: 38))
        path.addCurve(to: CGPoint(x: 216, y: 52),
                      control1: CGPoint(x: 210, y: 38),
                      control2: CGPoint(x: 216, y: 44))
        path.addCurve(to: CGPoint(x: 209, y: 66),
                      control1: CGPoint(x: 216, y: 58),
                      control2: CGPoint(x: 213, y: 62))
        path.addCurve(to: CGPoint(x: 206, y: 74),
                      control1: CGPoint(x: 207, y: 68),
                      control2: CGPoint(x: 206, y: 71))
        path.addLine(to: CGPoint(x: 198, y: 74))
        path.addCurve(to: CGPoint(x: 195, y: 66),
                      control1: CGPoint(x: 198, y: 71),
                      control2: CGPoint(x: 197, y: 68))
        path.addCurve(to: CGPoint(x: 188, y: 52),
                      control1: CGPoint(x: 191, y: 62),
                      control2: CGPoint(x: 188, y: 58))
        path.closeSubpath()
        return path
    }
}
