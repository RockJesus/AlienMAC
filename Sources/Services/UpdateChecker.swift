//
//  UpdateChecker.swift
//  AlienMAC
//
//  检查 GitHub Releases 上的新版本，支持启动自动检查与手动检查
//

import Foundation
import AppKit

final class UpdateChecker: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(String)
        case available(version: String, notes: String, pageURL: URL, downloadURL: URL?)
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    /// 自动检查（默认开），间隔 12 小时
    @Published var autoCheckEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCheckEnabled, forKey: Keys.autoCheck) }
    }

    private let repo = "RockJesus/AlienMAC"
    private let checkInterval: TimeInterval = 3600
    private var autoTimer: Timer?

    private enum Keys {
        static let autoCheck = "AlienMAC.autoCheckUpdate"
        static let lastCheck = "AlienMAC.lastUpdateCheck"
    }

    static var currentVersion: String {
        AppVersion.short
    }

    override init() {
        if UserDefaults.standard.object(forKey: Keys.autoCheck) == nil {
            autoCheckEnabled = true
        } else {
            autoCheckEnabled = UserDefaults.standard.bool(forKey: Keys.autoCheck)
        }
        super.init()
    }

    /// 应用支持目录（与设置文件同处一处）
    static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AlienMAC", isDirectory: true)
    }

    /// 自更新脚本失败回滚后会留下标记文件，启动时提示一次，避免“静默回到旧版”
    func reportRollbackIfNeeded() {
        let flag = Self.supportDirectory.appendingPathComponent("update-failed.txt")
        guard let text = try? String(contentsOf: flag, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: flag)

        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "自动更新没有完成，已回滚到 v\(Self.currentVersion)"
            alert.informativeText = "安装包已下载并校验通过，但新版没能启动，为防止打不开界面已自动恢复旧版本。\n\n\(text)\n点「下载安装包」可以手动安装。"
            alert.addButton(withTitle: "下载安装包")
            alert.addButton(withTitle: "稍后")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "https://github.com/\(self.repo)/releases/latest")!)
            }
        }
    }

    /// 启动时调用：自动检查开启且距上次检查超过 1 小时就发请求，
    /// 之后在运行期间每 6 小时再查一次（原来只在 12 小时外的启动时查，等于基本不查）
    func checkOnLaunchIfNeeded() {
        reportRollbackIfNeeded()
        guard autoCheckEnabled else { return }
        let last = UserDefaults.standard.double(forKey: Keys.lastCheck)
        if Date().timeIntervalSince1970 - last > 3600 { check() }
        autoTimer?.invalidate()
        autoTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            guard let self, self.autoCheckEnabled else { return }
            self.check()
        }
    }

    func check() {
        guard state != .checking else { return }
        state = .checking
        // 先走直连会话（绕过系统代理）；直连失败再回退默认会话（走系统代理），
        // 避免代理共享出口被 GitHub API 限流时整次检查失败。
        fetchLatest(session: directSession) { [weak self] json, message in
            DispatchQueue.main.async { self?.handleFirstFetch(json, message: message) }
        }
    }

    /// 拉取 latest release JSON；成功回调 json 非空，失败回调 message 非空
    private func fetchLatest(session: URLSession, completion: @escaping ([String: Any]?, String?) -> Void) {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AlienMAC/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")

        session.dataTask(with: request) { data, response, error in
            if let error {
                completion(nil, error.localizedDescription)
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if http.statusCode == 403 || http.statusCode == 429 {
                    completion(nil, "GitHub 接口访问受限（限流），请稍后再试")
                } else {
                    completion(nil, "更新接口返回异常（HTTP \(http.statusCode)）")
                }
                return
            }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["tag_name"] as? String) != nil else {
                completion(nil, "返回内容无法解析")
                return
            }
            completion(json, nil)
        }.resume()
    }

    private func handleFirstFetch(_ json: [String: Any]?, message: String?) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Keys.lastCheck)
        if let json {
            applyLatest(json)
            return
        }
        // 直连没成，回退系统代理会话再试一次
        fetchLatest(session: .shared) { [weak self] secondJSON, secondMessage in
            DispatchQueue.main.async { self?.handleSecondFetch(secondJSON, firstMessage: message ?? secondMessage) }
        }
    }

    private func handleSecondFetch(_ json: [String: Any]?, firstMessage: String?) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Keys.lastCheck)
        if let json {
            applyLatest(json)
        } else {
            state = .failed(firstMessage ?? "检查更新失败")
        }
    }

    private func applyLatest(_ json: [String: Any]) {
        let tag = json["tag_name"] as? String ?? ""
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let notes = (json["body"] as? String) ?? ""
        let page = (json["html_url"] as? String).flatMap(URL.init(string:))
            ?? URL(string: "https://github.com/\(repo)/releases")!

        var download: URL?
        if let assets = json["assets"] as? [[String: Any]] {
            let dmg = assets.first { ($0["name"] as? String)?.hasSuffix(".dmg") == true }
            download = (dmg?["browser_download_url"] as? String).flatMap(URL.init(string:))
        }

        if Self.isNewer(latest, than: Self.currentVersion) {
            state = .available(version: latest, notes: notes, pageURL: page, downloadURL: download)
        } else {
            state = .upToDate(latest)
        }
    }

    /// 语义化版本比较：1.2.3 > 1.2.2，1.3.0 > 1.2.9
    static func isNewer(_ remote: String, than local: String) -> Bool {
        let a = remote.split(separator: ".").map { Int($0) ?? 0 }
        let b = local.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    func openDownloadPage() {
        let fallback = URL(string: "https://github.com/\(repo)/releases")!
        guard case .available(_, _, let page, let download) = state else {
            NSWorkspace.shared.open(fallback)
            return
        }
        NSWorkspace.shared.open(download ?? page)
    }

    func openReleasePage() {
        // 只有检测到新版本时 state 才是 .available；其余状态（已是最新 / 检查失败 / 未检查）
        // 兜底打开 Releases 列表页，避免按钮点了没反应。
        let fallback = URL(string: "https://github.com/\(repo)/releases")!
        guard case .available(_, _, let page, _) = state else {
            NSWorkspace.shared.open(fallback)
            return
        }
        NSWorkspace.shared.open(page)
    }

    // MARK: - 一键自更新：下载 → 校验 → 替换 → 重启

    @Published private(set) var isInstalling = false
    @Published private(set) var installStage = ""
    @Published private(set) var installProgress: Double = 0
    @Published private(set) var installError: String?

    private var installSession: URLSession?

    /// 直连会话：禁用系统代理，用于更新检查优先直连，绕开被限流的代理出口
    private lazy var directSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg)
    }()
    private var pendingVersion = ""
    private var candidates: [URL] = []
    private var candidateIndex = 0
    private var lastProgressAt = Date()
    private var lastProgressBytes: Int64 = 0
    private var stallTimer: Timer?
    private var currentHost = ""

    /// 国内常见的 GitHub 加速前缀；直连优先参与测速，谁快用谁
    static let mirrorPrefixes = [
        "https://ghfast.top/",
        "https://gh-proxy.com/",
        "https://ghproxy.net/"
    ]

    /// 点一下就把新版装上：多线路测速 → 下 dmg → 校验 → 解出 app → 校验签名/版本 → 替换正在运行的 bundle → 重启
    func installUpdate() {
        guard !isInstalling else { return }
        guard case .available(let version, _, _, let downloadURL?) = state else {
            installError = "这个版本没有可下载的 dmg，请到发布页手动下载"
            return
        }
        isInstalling = true
        installError = nil
        installStage = "正在测速选择下载线路"
        installProgress = 0
        pendingVersion = version

        let urls = Self.candidateURLs(for: downloadURL)
        Task { [weak self] in
            let ranked = await Self.rankBySpeed(urls)
            await MainActor.run {
                guard let self, self.isInstalling else { return }
                self.candidates = ranked.isEmpty ? urls : ranked
                self.candidateIndex = 0
                self.startNextCandidate()
            }
        }
    }

    /// 候选下载地址：用户自定义镜像 > 直连 > 各加速站
    static func candidateURLs(for url: URL) -> [URL] {
        var list: [URL] = []
        if let custom = UserDefaults.standard.string(forKey: "AlienMAC.updateMirror"),
           !custom.isEmpty,
           let customURL = URL(string: custom + url.absoluteString) {
            list.append(customURL)
        }
        list.append(url)
        for prefix in mirrorPrefixes {
            if let u = URL(string: prefix + url.absoluteString), !list.contains(u) { list.append(u) }
        }
        return list
    }

    /// 并发测速：每个线路抓 ~1MB 看速度，按速度排序；全失败就保持原顺序
    static func rankBySpeed(_ urls: [URL]) async -> [URL] {
        let speeds: [(URL, Double)] = await withTaskGroup(of: (URL, Double).self) { group in
            for url in urls {
                group.addTask { (url, await probeSpeed(url) ?? 0) }
            }
            var out: [(URL, Double)] = []
            for await item in group { out.append(item) }
            return out
        }
        let alive = speeds.filter { $0.1 > 0 }
        guard !alive.isEmpty else { return [] }
        let direct = alive.filter { $0.0.host == "github.com" }
        let mirrors = alive.filter { $0.0.host != "github.com" }.sorted { $0.1 > $1.1 }
        // 加速站通常比直连快很多；直连只有快到 1.5 倍以上才压过镜像
        if let d = direct.first, d.1 > (mirrors.first?.1 ?? 0) * 1.5 {
            return [d.0] + mirrors.map { $0.0 }
        }
        return mirrors.map { $0.0 } + direct.map { $0.0 }
    }

    /// 抓 1MB 测速度（MB/s），失败返回 nil
    static func probeSpeed(_ url: URL) async -> Double? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue("bytes=0-786431", forHTTPHeaderField: "Range")
        request.setValue("AlienMAC/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let started = Date()
        do {
            let (stream, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 206 || http.statusCode == 200 else { return nil }
            var received = 0
            for try await _ in stream {
                received += 1
                if received >= 786_432 { break }
            }
            let dt = max(Date().timeIntervalSince(started), 0.05)
            guard received > 32_768 else { return nil }    // 只回了错误页/极少数据，算不可用
            return Double(received) / 1_000_000 / dt
        } catch {
            return nil
        }
    }

    private func startNextCandidate() {
        guard candidateIndex < candidates.count else {
            fail("所有下载线路都不可用，请点「下载 dmg 到浏览器」手动下载")
            return
        }
        let url = candidates[candidateIndex]
        candidateIndex += 1
        let host = url.host ?? "线路"
        currentHost = host
        installStage = "正在从 \(host) 下载 v\(pendingVersion)"
        lastProgressAt = Date()
        lastProgressBytes = 0

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("AlienMAC/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        installSession = session
        session.downloadTask(with: request).resume()
        startStallWatch()
    }

    /// 30 秒没进度就换下一条线路
    private func startStallWatch() {
        stallTimer?.invalidate()
        stallTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.isInstalling else { return }
            if Date().timeIntervalSince(self.lastProgressAt) > 30 {
                self.installSession?.invalidateAndCancel()
                self.installSession = nil
                self.startNextCandidate()
            }
        }
    }

    private func stopWatching() {
        stallTimer?.invalidate()
        stallTimer = nil
    }

    private func fail(_ message: String) {
        DispatchQueue.main.async {
            self.stopWatching()
            self.installError = message
            self.installStage = "更新失败"
            self.isInstalling = false
            self.installSession?.invalidateAndCancel()
            self.installSession = nil
        }
    }

    /// 下载完成后在后台做校验/替换
    private func stageAndInstall(dmg: URL, version: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            func report(_ text: String, _ progress: Double) {
                DispatchQueue.main.async {
                    self.installStage = text
                    self.installProgress = progress
                }
            }

            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("AlienMACUpdate", isDirectory: true)
            try? fm.createDirectory(at: work, withIntermediateDirectories: true)

            // 1. 整包校验
            report("正在校验安装包", 0.45)
            let verify = Self.run(["/usr/bin/hdiutil", "verify", dmg.path])
            guard verify == 0 else {
                // 这条线路给的不是完整 dmg（镜像返回了错误页之类），换下一条重下
                try? fm.removeItem(at: dmg)
                DispatchQueue.main.async {
                    if self.candidateIndex < self.candidates.count {
                        self.startNextCandidate()
                    } else {
                        self.fail("安装包校验失败（所有线路都试过了）")
                    }
                }
                return
            }

            // 2. 挂载
            report("正在挂载安装包", 0.55)
            let mount = work.appendingPathComponent("mnt")
            try? fm.removeItem(at: mount)
            guard Self.run(["/usr/bin/hdiutil", "attach", dmg.path, "-nobrowse", "-readonly", "-quiet", "-mountpoint", mount.path]) == 0 else {
                return self.fail("挂载安装包失败")
            }
            defer { _ = Self.run(["/usr/bin/hdiutil", "detach", mount.path, "-quiet"]) }

            let srcApp = mount.appendingPathComponent("AlienMAC.app")
            guard fm.fileExists(atPath: srcApp.path) else { return self.fail("安装包里没找到 AlienMAC.app") }

            // 3. 解到暂存目录
            report("正在准备新版本", 0.65)
            let stage = work.appendingPathComponent("AlienMAC.app")
            try? fm.removeItem(at: stage)
            guard Self.run(["/usr/bin/ditto", srcApp.path, stage.path]) == 0 else {
                return self.fail("解压新版本失败")
            }

            // 4. 版本 + 签名双校验，防止半截包
            report("正在校验新版本签名", 0.75)
            let plist = stage.appendingPathComponent("Contents/Info.plist")
            let stagedVersion = Self.runOutput(["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleShortVersionString", plist.path])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard stagedVersion == version else {
                return self.fail("版本不符：包内 \(stagedVersion)，期望 \(version)")
            }
            guard Self.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", stage.path]) == 0 else {
                return self.fail("新版本签名无效，已中止（旧版本未动）")
            }

            // 5. 写替换脚本，脚本等本进程退出后换 bundle 再拉起
            report("正在替换并重启", 0.9)
            let target = Self.installTarget()
            let script = work.appendingPathComponent("selfupdate.sh")
            let scriptBody = """
            #!/bin/bash
            exec >>"\(work.path)/selfupdate.log" 2>&1
            TARGET="$1"
            STAGE="$2"
            EXPECT="$3"
            FLAG="$HOME/Library/Application Support/AlienMAC/update-failed.txt"
            echo "[$(date)] target=$TARGET expect=$EXPECT"

            # 1. 等旧进程自己退出，最多 15 秒；之后强杀，并反复确认它真的死透
            for i in $(seq 1 60); do pgrep -x AlienMAC >/dev/null || break; sleep 0.25; done
            for i in $(seq 1 6); do
              pgrep -x AlienMAC >/dev/null || break
              echo "kill old pid $(pgrep -x AlienMAC)"
              pkill -9 -x AlienMAC
              sleep 0.4
            done
            if pgrep -x AlienMAC >/dev/null; then
              echo "old app still alive, abort"
              /usr/bin/open -n -a "$TARGET"
              exit 1
            fi
            # LaunchServices 要把刚退出的实例标记为“不再运行”需要一点时间，
            # 换包前多等 2 秒，否则随后的 open 只会去“激活”那个刚死的实例，新版起不来
            sleep 2

            # 2. 换包（任何一步失败都立刻回滚，保证 App 打得开）
            rm -rf "$TARGET.old"
            if [ -d "$TARGET" ]; then
              mv "$TARGET" "$TARGET.old" || { echo "move fail"; /usr/bin/open -n -a "$TARGET"; exit 1; }
            fi
            if ! ditto "$STAGE" "$TARGET"; then
              echo "ditto fail"
              rm -rf "$TARGET"; [ -d "$TARGET.old" ] && mv "$TARGET.old" "$TARGET"
              /usr/bin/open -n -a "$TARGET"; exit 1
            fi
            if ! codesign --verify --deep --strict "$TARGET" >/dev/null 2>&1; then
              echo "codesign fail"
              rm -rf "$TARGET"; [ -d "$TARGET.old" ] && mv "$TARGET.old" "$TARGET"
              /usr/bin/open -n -a "$TARGET"; exit 1
            fi
            xattr -cr "$TARGET"

            # 3. 拉起新版：open -n 强制新实例，最多试 3 次
            OK=0
            for a in 1 2 3; do
              pgrep -x AlienMAC >/dev/null && { OK=1; break; }
              echo "[$(date)] launch attempt $a"
              /usr/bin/open -n -a "$TARGET"
              echo "open rc=$?"
              for i in $(seq 1 24); do
                sleep 0.5
                pgrep -x AlienMAC >/dev/null && { OK=1; break; }
              done
              [ "$OK" = "1" ] && break
              sleep 1
            done

            GOT=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$TARGET/Contents/Info.plist" 2>/dev/null)
            if [ "$OK" = "1" ] && [ "$GOT" = "$EXPECT" ]; then
              rm -rf "$TARGET.old" "$STAGE"
              echo "installed ok → $GOT"
              exit 0
            fi

            # 4. 失败：先记现场，再回滚，并留标记让旧版启动时提示用户
            echo "launch failed ok=$OK got=$GOT"
            echo "pgrep: $(pgrep -fl AlienMAC)"
            /usr/bin/lsappinfo info -only bundleID -only pid com.alienmac.AlienMAC 2>&1 | head -3
            rm -rf "$TARGET"
            [ -d "$TARGET.old" ] && mv "$TARGET.old" "$TARGET"
            mkdir -p "$(dirname "$FLAG")"
            {
              echo "期望版本 $EXPECT，新版未能启动（open -n 重试 3 次仍无进程）"
              echo "时间 $(date '+%Y-%m-%d %H:%M:%S')"
            } > "$FLAG"
            echo "rollback"
            /usr/bin/open -n -a "$TARGET"
            """
            do {
                try scriptBody.write(to: script, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            } catch {
                return self.fail("写入替换脚本失败：\(error.localizedDescription)")
            }

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/bash")
            task.arguments = [script.path, target.path, stage.path, version]
            do { try task.run() } catch {
                return self.fail("启动替换脚本失败：\(error.localizedDescription)")
            }

            DispatchQueue.main.async {
                self.installStage = "正在重启到 v\(version)"
                self.installProgress = 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    NSApp.terminate(nil)
                    // 万一 terminate 被别的窗口/面板挡住，3 秒后强退，保证替换脚本能干活
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
                }
            }
        }
    }

    /// 要替换的 bundle：正常在 /Applications 就地换；从 DMG / 只读位置跑就换 /Applications
    static func installTarget() -> URL {
        let current = Bundle.main.bundleURL
        if current.path.hasPrefix("/Applications/"), FileManager.default.isWritableFile(atPath: "/Applications") {
            return current
        }
        let fm = FileManager.default
        if fm.isWritableFile(atPath: "/Applications") {
            return URL(fileURLWithPath: "/Applications/AlienMAC.app")
        }
        return current
    }

    static func run(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    static func runOutput(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - 下载进度

extension UpdateChecker: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let ratio = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let now = Date()
        DispatchQueue.main.async {
            self.lastProgressAt = now
            self.lastProgressBytes = totalBytesWritten
            self.installStage = "正在从 \(self.currentHost) 下载 \(ByteCountFormatter.string(fromByteCount: totalBytesWritten, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytesExpectedToWrite, countStyle: .file))"
            self.installProgress = min(ratio * 0.4, 0.4)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("AlienMAC-\(pendingVersion).dmg")
        try? FileManager.default.removeItem(at: keep)
        do { try FileManager.default.moveItem(at: location, to: keep) } catch {
            return fail("下载文件保存失败：\(error.localizedDescription)")
        }
        session.invalidateAndCancel()
        DispatchQueue.main.async { self.stopWatching() }
        installSession = nil
        stageAndInstall(dmg: keep, version: pendingVersion)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        // 已经换线路时，旧任务的取消回调直接忽略
        if let taskURL = task.originalRequest?.url,
           self.candidateIndex > 0,
           taskURL != self.candidates[self.candidateIndex - 1] { return }
        DispatchQueue.main.async {
            guard self.isInstalling else { return }
            self.installSession = nil
            // 这条线路挂了，还有候选就换下一条
            if self.candidateIndex < self.candidates.count {
                self.startNextCandidate()
            } else {
                self.fail("下载失败：\(error.localizedDescription)")
            }
        }
    }
}
