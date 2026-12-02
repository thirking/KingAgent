import Darwin
import Foundation

/// 可执行目标的 `Bundle.module` 不能用。
///
/// `swift build` 生成的访问器只查两处，找不到就 `fatalError`：
/// `Bundle.main.bundleURL`（打成 .app 之后是包根目录，不是 `Contents/Resources`）
/// 和编译机上的绝对 `.build/.../<name>.bundle`。
/// 把 bundle 放进 .app 根目录会让 `codesign --verify --strict` 报
/// “unsealed contents present in the bundle root”。
/// 这里改查 `Contents/Resources`（安装包）以及可执行文件旁边（`swift run`）。
enum AppResources {
    /// 安装包里的图片。找不到时退回主 bundle，调用方本来就把图标当成可选。
    static let bundle: Bundle = bundle(named: "KingAgent_KingAgent") ?? Bundle.main

    /// `scripts/verify_packaged_app.sh` 用这个环境变量启动已签名的 .app。
    /// 在接触任何界面之前确认 KingAgent 和 SwiftTerm 的资源都能按安装包路径加载，然后退出。
    static func exitIfVerifyingPackagedResources() {
        guard ProcessInfo.processInfo.environment["KA_VERIFY_RESOURCES"] == "1" else { return }

        var problems: [String] = []
        let king = bundle(named: "KingAgent_KingAgent")
        if king == nil {
            problems.append("missing KingAgent_KingAgent.bundle (looked in \(candidateURLs(named: "KingAgent_KingAgent").map(\.path).joined(separator: ", ")))")
        }
        let required = [
            ("AppIcon", "png"),
            ("mascot", "png"),
            ("Claude", "pdf"),
            ("Grok", "pdf"),
            ("Codex", "pdf"),
            ("MacOS", "pdf"),
            ("Windows", "pdf"),
        ]
        if let king {
            for (name, ext) in required where king.url(forResource: name, withExtension: ext) == nil {
                problems.append("missing \(name).\(ext) in \(king.bundleURL.path)")
            }
        }

        let term = bundle(named: "SwiftTerm_SwiftTerm")
        if let term {
            if !swiftTermShadersAvailable(in: term) {
                problems.append("SwiftTerm bundle has no Shaders.metal or metallib that its loader can see at \(term.bundleURL.path)")
            }
        } else {
            problems.append("missing SwiftTerm_SwiftTerm.bundle (looked in \(candidateURLs(named: "SwiftTerm_SwiftTerm").map(\.path).joined(separator: ", ")))")
        }

        if problems.isEmpty, let king, let term {
            write(FileHandle.standardOutput, "resource verification ok\nkingagent=\(king.bundleURL.path)\nswifterm=\(term.bundleURL.path)\n")
            exit(0)
        }

        var message = "resource verification failed\n"
        message += problems.joined(separator: "\n")
        message += "\nmain.bundleURL=\(Bundle.main.bundleURL.path)\n"
        message += "main.resourceURL=\(Bundle.main.resourceURL?.path ?? "nil")\n"
        message += "main.executableURL=\(Bundle.main.executableURL?.path ?? "nil")\n"
        if let king {
            message += "kingagent listing:\n\(listing(of: king))\n"
        }
        if let term {
            message += "swifterm listing:\n\(listing(of: term))\n"
        }
        write(FileHandle.standardError, message)
        exit(1)
    }

    /// 与 SwiftTerm 1.20 `loadShaderSource` / `findMetallibURL` 相同的查找，不调用 `Bundle.module`。
    static func swiftTermShadersAvailable(in bundle: Bundle) -> Bool {
        if bundle.url(forResource: "Shaders", withExtension: "metal") != nil {
            return true
        }
        if bundle.url(forResource: "default", withExtension: "metallib") != nil {
            return true
        }
        guard let resourceURL = bundle.resourceURL,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: resourceURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else {
            return false
        }
        return urls.contains { $0.pathExtension == "metallib" }
    }

    static func bundle(named name: String) -> Bundle? {
        for url in candidateURLs(named: name) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  let found = Bundle(url: url) else {
                continue
            }
            return found
        }
        return nil
    }

    static func candidateURLs(named name: String) -> [URL] {
        let file = name.hasSuffix(".bundle") ? name : "\(name).bundle"
        var urls: [URL] = []
        #if DEBUG
        // 与 Xcode 生成的访问器一致：目录本身，不是 .bundle 的完整路径。
        // Release 不读这个变量，避免 CI 上的 .build 路径把安装包里缺失的 bundle 掩盖掉。
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["PACKAGE_RESOURCE_BUNDLE_PATH"] ?? environment["PACKAGE_RESOURCE_BUNDLE_URL"],
           !override.isEmpty {
            urls.append(URL(fileURLWithPath: override).appendingPathComponent(file))
        }
        #endif
        if let resourceURL = Bundle.main.resourceURL {
            urls.append(resourceURL.appendingPathComponent(file))
        }
        urls.append(Bundle.main.bundleURL.appendingPathComponent(file))
        if let executableURL = Bundle.main.executableURL {
            urls.append(executableURL.deletingLastPathComponent().appendingPathComponent(file))
        }
        return urls
    }

    private static func listing(of bundle: Bundle) -> String {
        guard let enumerator = FileManager.default.enumerator(
            at: bundle.bundleURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return bundle.bundleURL.path
        }
        var lines: [String] = []
        while let url = enumerator.nextObject() as? URL {
            lines.append(url.path)
            if lines.count == 40 {
                lines.append("...")
                break
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func write(_ handle: FileHandle, _ text: String) {
        try? handle.write(contentsOf: Data(text.utf8))
        try? handle.synchronize()
    }
}
