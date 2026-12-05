import Foundation

/// 版本号的唯一来源：直接解析 app 包里的 Info.plist，不走 Bundle.main。
///
/// 为什么要这么绕：macOS 26 上 `Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")`
/// 会命中系统按「bundle 路径」维护的缓存。覆盖安装到 `/Applications/AlienMAC.app` 这种老路径后，
/// 盘上的 Info.plist 明明是 2.23.6，运行时读回来的却是上一版（实测先后读到 2.23.5、2.22.5），
/// 界面右下角胶囊和自更新判版就都拿错了值。改按可执行文件路径反推 .app 再自己解析 plist，
/// 完全绕开这层缓存。
enum AppVersion {
    /// 短版本号，如 2.23.6
    static var short: String { read("CFBundleShortVersionString") ?? "1.1.0" }
    /// 构建号
    static var build: String { read("CFBundleVersion") ?? "1" }
    /// 带构建号的完整版本，如 2.23.6 (2.23.6)
    static var full: String { "\(short) (\(build))" }

    private static func read(_ key: String) -> String? {
        if let url = bundledInfoPlistURL(),
           let data = try? Data(contentsOf: url),
           let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
           let value = dict[key] as? String,
           !value.isEmpty {
            return value
        }
        // 不在 .app 里跑（比如单元测试、swift run）时退回系统接口
        return Bundle.main.object(forInfoDictionaryKey: key) as? String
    }

    /// 可执行文件位于 xxx.app/Contents/MacOS/xxx，往上三级即 .app 根目录
    private static func bundledInfoPlistURL() -> URL? {
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let macOSDir = exe.deletingLastPathComponent()
        guard macOSDir.lastPathComponent == "MacOS" else { return nil }
        let appRoot = macOSDir.deletingLastPathComponent().deletingLastPathComponent()
        guard appRoot.pathExtension == "app" else { return nil }
        let plist = appRoot.appendingPathComponent("Contents/Info.plist")
        return FileManager.default.fileExists(atPath: plist.path) ? plist : nil
    }
}
