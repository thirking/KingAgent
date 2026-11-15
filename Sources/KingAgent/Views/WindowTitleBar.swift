import AppKit
import SwiftUI

/// 自定义顶栏空白区域的窗口操作；前景中的标题和按钮继续处理各自的点击。
struct WindowTitleBar: NSViewRepresentable {
    func makeNSView(context: Context) -> TitleBarView { TitleBarView() }
    func updateNSView(_ nsView: TitleBarView, context: Context) {}

    final class TitleBarView: NSView {
        private var mouseDownEvent: NSEvent?

        // 隐藏标题栏的默认背景会把普通点击也交给窗口移动，丢失双击放大。
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                mouseDownEvent = nil
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window?.performMiniaturize(nil)
                case "None": break
                default: window?.performZoom(nil)
                }
            } else {
                mouseDownEvent = event
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = mouseDownEvent else { return }
            mouseDownEvent = nil
            window?.performDrag(with: start)
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownEvent = nil
        }
    }
}
