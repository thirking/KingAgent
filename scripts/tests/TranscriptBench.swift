import AppKit
import Foundation

@main
enum TranscriptBenchMain {
    static func main() async {
        // 文本视图离屏排版也要有一个 NSApplication，否则有的机器上第一次创建就会直接退出。
        await MainActor.run { _ = NSApplication.shared }
        let report = await TranscriptRenderProbe.measure(
            messageCount: 2000,
            materialized: 24,
            highlighted: 8
        )
        print(report.text)
        let speedup = report.windowedMilliseconds > 0
            ? report.eagerMilliseconds / report.windowedMilliseconds
            : 0
        precondition(report.messages == 2000)
        precondition(report.eagerCodeHighlights == 1000,
                     "eager code highlights \(report.eagerCodeHighlights)")
        precondition(report.windowedCodeHighlights == 4,
                     "windowed code highlights \(report.windowedCodeHighlights)")
        precondition(report.windowedProseViews < report.eagerProseViews)
        precondition(speedup >= 2, "windowed rendering was \(speedup)x, want at least 2x")
    }
}
