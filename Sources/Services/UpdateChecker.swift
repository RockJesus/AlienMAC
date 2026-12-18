//
//  UpdateChecker.swift
//  AlienMAC
//
//  检查 GitHub Releases 上的新版本，支持启动自动检查与手动检查
//

import Foundation
import AppKit
import CryptoKit

final class UpdateChecker: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(String)
        case available(version: String, notes: String, pageURL: URL, downloadURL: URL?)
        case failed(String)
    }

    /// 发布包里能装的两种形态：CI 出 zip，历史上出过 dmg
    enum ArtifactKind: String {
        case dmg
        case zip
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
        var digest: String?
        var kind: ArtifactKind = .dmg
        if let assets = json["assets"] as? [[String: Any]] {
            // 统一小写匹配：GitHub 资产名大小写不固定
            let named: [(String, URL, String?)] = assets.compactMap { item in
                guard let name = item["name"] as? String,
                      let raw = item["browser_download_url"] as? String,
                      let url = URL(string: raw) else { return nil }
                // GitHub 会给资产一个 digest（"sha256:..."）：有就下完对摘要，
                // 没有就只比字节数（下载器已经校验过大小）
                let digest = (item["digest"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return (name.lowercased(), url, digest)
            }
            if let dmg = named.first(where: { $0.0.hasSuffix(".dmg") }) {
                download = dmg.1
                digest = dmg.2
                kind = .dmg
            } else if let zip = named.first(where: { $0.0.hasSuffix(".zip") }) {
                // CI 只出 AlienMAC.app.zip，以前这里只认 dmg，于是「立即更新」永远拿不到地址、
                // 点下去只弹一句没有 dmg，等于自动更新不动。zip 同样能装，走 ditto 解压分支。
                download = zip.1
                digest = zip.2
                kind = .zip
            }
        }
        availableKind = kind
        availableDigest = digest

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
        // 统一打开仓库主页
        NSWorkspace.shared.open(URL(string: "https://github.com/\(repo)/")!)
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
    /// 每次换线路都换一个新 token，旧线路的迟到回调据此丢弃
    private var downloadToken = UUID()
    private var segmentDownloader: SegmentedDownloader?
    /// 小于这个体积没必要分段（握手开销反而更贵）
    static let segmentThreshold: Int64 = 8 * 1024 * 1024
    /// 当前可选更新提供的资产形态；installUpdate 时固化到 pendingKind
    private(set) var availableKind: ArtifactKind = .dmg
    /// 当前可选更新的资产摘要（GitHub 的 "sha256:..."）；老版本发布没有这项时为空
    private(set) var availableDigest: String?
    private var pendingKind: ArtifactKind = .dmg
    private var pendingDigest: String?
    private var candidates: [URL] = []
    /// 测速得到的各线路速度（MB/s），用来决定这条线开几段
    private var candidateSpeeds: [URL: Double] = [:]
    private var candidateIndex = 0
    private var lastProgressAt = Date()
    private var lastProgressBytes: Int64 = 0
    /// 最近一次测得的下载速度（字节/秒），用于在进度行里显示速度和剩余时间
    private var transferSpeed: Double = 0
    private var stallTimer: Timer?
    private var currentHost = ""

    /// 国内常见的 GitHub 加速前缀；直连也参与测速，谁实测快用谁。
    /// 这里只留实测还能通的：ghfast.top、github.moeyy.xyz、gh.llkk.cc、ghproxy.cc、
    /// hub.gitmirror.com 等在 2026-12 的实测里全是 000/403/404，留着只会白等一次探测。
    static let mirrorPrefixes = [
        "https://gh-proxy.com/",
        "https://ghproxy.net/"
    ]

    /// 仓库里的镜像清单：拉到就用它（缓存 24 小时），拉不到一律退回上面的内置列表。
    /// 清单本身也走加速站取，避免 raw.githubusercontent 被卡住时永远读不到配置。
    struct MirrorConfig: Codable {
        var schema: String?
        var prefixes: [String]
    }

    static let mirrorConfigURL = "https://raw.githubusercontent.com/RockJesus/AlienMAC/main/Resources/mirrors.json"
    private static let mirrorCacheKey = "AlienMAC.mirrorConfig"
    private static let mirrorCacheAtKey = "AlienMAC.mirrorConfigAt"

    static func resolveMirrorPrefixes() async -> [String] {
        let defaults = UserDefaults.standard
        let cachedAt = defaults.double(forKey: mirrorCacheAtKey)
        if cachedAt > 0, Date().timeIntervalSince1970 - cachedAt < 86_400,
           let cached = defaults.stringArray(forKey: mirrorCacheKey), !cached.isEmpty {
            return cached
        }

        var candidates: [URL] = []
        if let direct = URL(string: mirrorConfigURL) { candidates.append(direct) }
        for prefix in mirrorPrefixes {
            if let u = URL(string: prefix + mirrorConfigURL), !candidates.contains(u) {
                candidates.append(u)
            }
        }

        for url in candidates {
            var request = URLRequest(url: url)
            request.timeoutInterval = 4
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("AlienMAC/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let config = try? JSONDecoder().decode(MirrorConfig.self, from: data) else { continue }
            // 只认 https + 以 / 结尾的完整前缀，配置写坏了不至于污染候选地址
            let clean = config.prefixes.filter { $0.hasPrefix("https://") && $0.hasSuffix("/") }
            guard !clean.isEmpty else { continue }
            defaults.set(clean, forKey: mirrorCacheKey)
            defaults.set(Date().timeIntervalSince1970, forKey: mirrorCacheAtKey)
            return clean
        }
        return mirrorPrefixes
    }

    /// 点一下就把新版装上：多线路测速 → 下 dmg → 校验 → 解出 app → 校验签名/版本 → 替换正在运行的 bundle → 重启
    func installUpdate() {
        guard !isInstalling else { return }
        guard case .available(let version, _, _, let downloadURL?) = state else {
            installError = "这个版本没有可下载的安装包，请到发布页手动下载"
            return
        }
        isInstalling = true
        installError = nil
        installStage = "正在测速选择下载线路"
        installProgress = 0
        pendingVersion = version
        pendingKind = availableKind
        pendingDigest = availableDigest

        Task { [weak self] in
            // 镜像清单优先用远端配置（仓库里的 mirrors.json），取不到就用内置列表
            let mirrors = await Self.resolveMirrorPrefixes()
            let urls = Self.candidateURLs(for: downloadURL, mirrors: mirrors)
            let ranked = await Self.rankBySpeed(urls)
            await MainActor.run {
                guard let self, self.isInstalling else { return }
                self.candidateSpeeds = Dictionary(ranked.map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
                let ordered = ranked.map { $0.0 }
                self.candidates = ordered.isEmpty ? urls : ordered
                self.candidateIndex = 0
                // 上一轮留下的半截包先清掉，别和新下载混在一个临时目录里
                Self.cleanStaleArtifacts()
                self.startNextCandidate()
            }
        }
    }

    /// 候选下载地址：用户自定义镜像 > 直连 > 各加速站
    static func candidateURLs(for url: URL, mirrors: [String] = mirrorPrefixes) -> [URL] {
        var list: [URL] = []
        if let custom = UserDefaults.standard.string(forKey: "AlienMAC.updateMirror"),
           !custom.isEmpty,
           let customURL = URL(string: custom + url.absoluteString) {
            list.append(customURL)
        }
        list.append(url)
        for prefix in mirrors {
            if let u = URL(string: prefix + url.absoluteString), !list.contains(u) { list.append(u) }
        }
        return list
    }

    /// 并发测速：每个线路抓 ~1MB 看速度，按速度排序；全失败就保持原顺序
    static func rankBySpeed(_ urls: [URL]) async -> [(URL, Double)] {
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
        // 谁实测快就先用谁，不再给直连加偏置：
        // 直连的 1MB 探测经常很快，真正下整包时被压到 50KB/s，偏置会让它顶掉更快的加速站。
        return alive.sorted { $0.1 > $1.1 }
    }

    /// 分段数按这条线路的实测速度自适应：
    /// 线路本身就快（≥0.2 MB/s）开 8 段能再压一截；中速保持实测过的 6 段；
    /// 很慢的线多开段收益不大，4 段就够。另外每段至少留 2 MB，小包别切太碎。
    static func adaptiveParts(speedMBps: Double, size: Int64) -> Int {
        var parts = 6
        if speedMBps >= 0.2 { parts = 8 }
        else if speedMBps > 0, speedMBps < 0.08 { parts = 4 }
        let perPartCap = max(2, Int(size / (2 * 1024 * 1024)))
        return max(1, min(parts, perPartCap, 8))
    }

    /// 清掉临时目录里以前更新留下的半截包
    static func cleanStaleArtifacts() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]) else { return }
        for item in items where item.lastPathComponent.hasPrefix("AlienMAC-") {
            try? fm.removeItem(at: item)
        }
    }

    /// 抓 256KB 测速度（MB/s），失败返回 nil。
    /// 探测体积从 1MB 降到 256KB：测速只为排序与定段数，多抓的 768KB 纯属浪费带宽。
    static func probeSpeed(_ url: URL) async -> Double? {
        let probeBytes = 256 * 1024
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue("bytes=0-\(probeBytes - 1)", forHTTPHeaderField: "Range")
        request.setValue("AlienMAC/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let started = Date()
        do {
            let (stream, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 206 || http.statusCode == 200 else { return nil }
            var received = 0
            for try await _ in stream {
                received += 1
                if received >= probeBytes { break }
            }
            let dt = max(Date().timeIntervalSince(started), 0.05)
            guard received > 32_768 else { return nil }    // 只回了错误页/极少数据，算不可用
            return Double(received) / 1_000_000 / dt
        } catch {
            return nil
        }
    }

    // MARK: - 摘要校验

    /// 与 Release 声明的 sha256 比对。返回 nil 表示通过（或发布方没给摘要，只能认字节数）；
    /// 返回字符串表示这条线路给的文件不能用。
    static func verifyDigest(file: URL, digest: String?) -> String? {
        guard let digest, digest.lowercased().hasPrefix("sha256:") else { return nil }
        let expected = String(digest.dropFirst("sha256:".count)).lowercased()
        guard let actual = sha256Hex(file: file) else { return "读不到下载文件，无法校验摘要" }
        guard actual == expected else {
            return "安装包摘要不符（期望 \(expected.prefix(12))… / 实际 \(actual.prefix(12))…），已丢弃这条线路"
        }
        return nil
    }

    /// 流式算 sha256，避免把几十兆整包读进内存
    static func sha256Hex(file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 1 << 20)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func startNextCandidate() {
        guard candidateIndex < candidates.count else {
            fail("所有下载线路都不可用，请点「下载安装包到浏览器」手动下载")
            return
        }
        let url = candidates[candidateIndex]
        candidateIndex += 1
        let host = url.host ?? "线路"
        currentHost = host
        installStage = "正在从 \(host) 准备下载 v\(pendingVersion)"
        lastProgressAt = Date()
        lastProgressBytes = 0
        transferSpeed = 0
        downloadToken = UUID()
        let token = downloadToken
        startStallWatch()

        // 先探一次远端长度：拿到大小就走分段并发（单连接常被压到几十 KB/s），
        // 拿不到或者包太小就退回原来的单连接下载。
        Task { [weak self] in
            guard let self else { return }
            let size = await Self.remoteSize(url)
            await MainActor.run {
                guard self.isInstalling, self.downloadToken == token else { return }
                if let size, size > Self.segmentThreshold {
                    self.startSegmentedDownload(url: url, size: size, token: token)
                } else {
                    self.startSingleStream(url: url)
                }
            }
        }
    }

    /// 单连接下载（原来的路径，也是分段失败时的退路）
    private func startSingleStream(url: URL) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("AlienMAC/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        installSession?.invalidateAndCancel()
        installSession = session
        session.downloadTask(with: request).resume()
    }

    /// 分段并发下载；任何一段失败就自动退回单连接重下这条线路
    private func startSegmentedDownload(url: URL, size: Int64, token: UUID) {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("AlienMAC-\(pendingVersion).\(pendingKind.rawValue)")
        installStage = "正在从 \(currentHost) 分段下载 v\(pendingVersion)"
        let downloader = SegmentedDownloader(
            url: url,
            dest: dest,
            total: size,
            parts: Self.adaptiveParts(speedMBps: candidateSpeeds[url] ?? 0, size: size),
            onProgress: { [weak self] got in
                DispatchQueue.main.async {
                    guard let self, self.downloadToken == token else { return }
                    self.applySegmentProgress(got, total: size)
                }
            },
            onFinish: { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.downloadToken == token else { return }
                    self.segmentDownloader = nil
                    switch result {
                    case .success(let file):
                        self.stopWatching()
                        self.stageAndInstall(file: file, version: self.pendingVersion, kind: self.pendingKind)
                    case .failure(let error):
                        // 线路不支持 Range / 返回了截断段：退回单连接，别把整次更新搞死
                        self.installStage = "分段下载不可用（\(error.localizedDescription)），改单连接重试"
                        self.startSingleStream(url: url)
                    }
                }
            })
        segmentDownloader?.cancel()
        segmentDownloader = downloader
        downloader.start()
    }

    /// 分段下载的进度折算：下载阶段整体占进度条的 0~40%
    private func applySegmentProgress(_ got: Int64, total: Int64) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastProgressAt)
        if elapsed > 0.8 {
            transferSpeed = Double(got - lastProgressBytes) / elapsed
            lastProgressAt = now
            lastProgressBytes = got
        }
        guard total > 0 else { return }
        let fmt = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        var stage = "正在从 \(currentHost) 分段下载 \(fmt(got)) / \(fmt(total))"
        if transferSpeed > 1024 {
            stage += " · \(fmt(Int64(transferSpeed)))/s"
            let left = Double(total - got) / transferSpeed
            if left.isFinite, left > 0, left < 3600 { stage += " · 约剩 \(Self.etaText(left))" }
        }
        installStage = stage
        installProgress = min(Double(got) / Double(total) * 0.4, 0.4)
    }

    /// 30 秒没进度就换下一条线路
    private func startStallWatch() {
        stallTimer?.invalidate()
        stallTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.isInstalling else { return }
            if Date().timeIntervalSince(self.lastProgressAt) > 30 {
                self.stopAllTransfers()
                self.startNextCandidate()
            }
        }
    }

    private func stopWatching() {
        stallTimer?.invalidate()
        stallTimer = nil
    }

    private func stopAllTransfers() {
        segmentDownloader?.cancel()
        segmentDownloader = nil
        installSession?.invalidateAndCancel()
        installSession = nil
    }

    private func fail(_ message: String) {
        DispatchQueue.main.async {
            self.stopWatching()
            self.installError = message
            self.installStage = "更新失败"
            self.isInstalling = false
            self.stopAllTransfers()
        }
    }

    /// 下载完成后在后台做校验/替换
    private func stageAndInstall(file: URL, version: String, kind: ArtifactKind) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            func report(_ text: String, _ progress: Double) {
                DispatchQueue.main.async {
                    self.installStage = text
                    self.installProgress = progress
                }
            }
            /// 这条线路给的东西不能用：还有候选就换线路，没有就报错
            func retryOrFail(_ message: String) {
                try? FileManager.default.removeItem(at: file)
                DispatchQueue.main.async {
                    if self.candidateIndex < self.candidates.count {
                        self.startNextCandidate()
                    } else {
                        self.fail(message)
                    }
                }
            }

            // 0. 摘要校验：Release 声明了 sha256 就必须对上，大小校验下载器里已经做过
            report("正在校验安装包摘要", 0.42)
            if let problem = Self.verifyDigest(file: file, digest: self.pendingDigest) {
                return retryOrFail(problem)
            }

            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("AlienMACUpdate", isDirectory: true)
            try? fm.createDirectory(at: work, withIntermediateDirectories: true)

            let stage = work.appendingPathComponent("AlienMAC.app")
            try? fm.removeItem(at: stage)

            switch kind {
            case .dmg:
                // 1. 整包校验
                report("正在校验安装包", 0.45)
                guard Self.run(["/usr/bin/hdiutil", "verify", file.path]) == 0 else {
                    return retryOrFail("安装包校验失败（所有线路都试过了）")
                }
                // 2. 挂载
                report("正在挂载安装包", 0.55)
                let mount = work.appendingPathComponent("mnt")
                try? fm.removeItem(at: mount)
                guard Self.run(["/usr/bin/hdiutil", "attach", file.path, "-nobrowse", "-readonly", "-quiet", "-mountpoint", mount.path]) == 0 else {
                    return self.fail("挂载安装包失败")
                }
                let inner = mount.appendingPathComponent("AlienMAC.app")
                guard fm.fileExists(atPath: inner.path) else {
                    _ = Self.run(["/usr/bin/hdiutil", "detach", mount.path, "-quiet"])
                    return self.fail("安装包里没找到 AlienMAC.app")
                }
                // 3. 解到暂存目录，随后卸载镜像
                report("正在准备新版本", 0.65)
                let ok = Self.run(["/usr/bin/ditto", inner.path, stage.path]) == 0
                _ = Self.run(["/usr/bin/hdiutil", "detach", mount.path, "-quiet"])
                guard ok else { return self.fail("解压新版本失败") }

            case .zip:
                // 1. 解压（ditto 保留签名与扩展属性，zip 里的 .app 解出来仍可 codesign 校验）
                report("正在解压安装包", 0.55)
                let unzipped = work.appendingPathComponent("unzip", isDirectory: true)
                try? fm.removeItem(at: unzipped)
                try? fm.createDirectory(at: unzipped, withIntermediateDirectories: true)
                guard Self.run(["/usr/bin/ditto", "-x", "-k", file.path, unzipped.path]) == 0 else {
                    return retryOrFail("安装包解压失败（所有线路都试过了）")
                }
                guard let found = Self.findAppBundle(in: unzipped) else {
                    return self.fail("安装包里没找到 AlienMAC.app")
                }
                report("正在准备新版本", 0.65)
                guard Self.run(["/usr/bin/ditto", found.path, stage.path]) == 0 else {
                    return self.fail("解压新版本失败")
                }
                try? fm.removeItem(at: unzipped)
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
            // 提前把「根本没权限写目标目录」挑出来，别等脚本换包失败再回滚，那样用户只看到一句失败
            let targetParent = target.deletingLastPathComponent()
            guard fm.isWritableFile(atPath: targetParent.path) else {
                return self.fail("没有写入 \(targetParent.path) 的权限，请手动下载安装包覆盖")
            }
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

    /// 探远端文件大小：发 Range: 0-0，从 Content-Range 里读总长。
    /// 拿不到（服务端不支持 Range、或只给了 200 全量）就返回 nil，调用方退回单连接。
    static func remoteSize(_ url: URL) async -> Int64? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("AlienMAC/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  let range = http.value(forHTTPHeaderField: "Content-Range"),
                  let total = range.split(separator: "/").last?.trimmingCharacters(in: .whitespaces),
                  let size = Int64(total), size > 0 else { return nil }
            return size
        } catch {
            return nil
        }
    }

    /// 在解压目录里找 AlienMAC.app：CI 的 zip 把 .app 打在根层，兜底再递归找一层
    static func findAppBundle(in dir: URL) -> URL? {
        let fm = FileManager.default
        let direct = dir.appendingPathComponent("AlienMAC.app")
        if fm.fileExists(atPath: direct.path) { return direct }
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }
        for case let url as URL in enumerator where url.pathExtension == "app" { return url }
        return nil
    }

    /// 把秒数写成「1 分 20 秒」这种人读形式
    static func etaText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) 秒" }
        let minutes = total / 60
        let rest = total % 60
        if minutes < 60 { return rest == 0 ? "\(minutes) 分" : "\(minutes) 分 \(rest) 秒" }
        return "\(minutes / 60) 小时 \(minutes % 60) 分"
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
            // 这一行要让人看得出“确实在动”：带速度、带剩余时间，而不是只有两个数字慢慢变大
            let elapsed = now.timeIntervalSince(self.lastProgressAt)
            let delta = totalBytesWritten - self.lastProgressBytes
            if elapsed > 0.8 {
                self.transferSpeed = Double(delta) / elapsed
                self.lastProgressAt = now
                self.lastProgressBytes = totalBytesWritten
            }
            let fmt = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            var stage = "正在从 \(self.currentHost) 下载 \(fmt(totalBytesWritten)) / \(fmt(totalBytesExpectedToWrite))"
            if self.transferSpeed > 1024 {
                stage += " · \(fmt(Int64(self.transferSpeed)))/s"
                let left = Double(totalBytesExpectedToWrite - totalBytesWritten) / self.transferSpeed
                if left.isFinite, left > 0, left < 3600 { stage += " · 约剩 \(Self.etaText(left))" }
            }
            self.installStage = stage
            self.installProgress = min(ratio * 0.4, 0.4)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let suffix = pendingKind.rawValue
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("AlienMAC-\(pendingVersion).\(suffix)")
        try? FileManager.default.removeItem(at: keep)
        do { try FileManager.default.moveItem(at: location, to: keep) } catch {
            return fail("下载文件保存失败：\(error.localizedDescription)")
        }
        session.invalidateAndCancel()
        DispatchQueue.main.async { self.stopWatching() }
        installSession = nil
        stageAndInstall(file: keep, version: pendingVersion, kind: pendingKind)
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


// MARK: - 分段并发下载

/// 把整包切成若干段并发抓取，再按偏移拼回一个文件。
///
/// 为什么值得这么做：GitHub 与几个加速站在国内单连接常被压在 30~60 KB/s，
/// 实测同一时刻开 6 条 Range 请求合计能到 3~4 倍，39 MB 的包从十几分钟压到几分钟。
///
/// 约定：只接受 206 分段响应；任何一段失败都不拼文件，直接把错误交回调用方，
/// 由上层退回单连接路径重下——宁可慢一点，也不能拼出一个坏包。
final class SegmentedDownloader: NSObject, URLSessionDataDelegate {
    /// 单段失败后最多再续传几次；超过就整体放弃，交给上层退回单连接
    private static let maxRetries = 3
    /// 段内空闲多久算卡死（这条线经常一抖就是几十秒，太短会误伤）
    private static let idleTimeout: TimeInterval = 60

    private struct Piece {
        let origin: Int64     // 这一段在整包里的起点，拼文件时按它落偏移
        var start: Int64      // 下一次要请求的起点（续传会往后挪）
        let end: Int64        // 这一段的终点（含）
        var data = Data()
        var attempts = 0
        var finished = false
    }

    private let url: URL
    private let dest: URL
    private let total: Int64
    private let parts: Int
    private let onProgress: (Int64) -> Void
    private let onFinish: (Result<URL, Error>) -> Void

    private var session: URLSession?
    private var pieces: [Piece] = []
    private var taskToPiece: [Int: Int] = [:]   // taskIdentifier → 段下标
    private var received: Int64 = 0
    private var lastReport = Date.distantPast
    private var settled = false

    init(url: URL,
         dest: URL,
         total: Int64,
         parts: Int = 6,
         onProgress: @escaping (Int64) -> Void,
         onFinish: @escaping (Result<URL, Error>) -> Void) {
        self.url = url
        self.dest = dest
        self.total = total
        self.parts = max(1, min(parts, 8))
        self.onProgress = onProgress
        self.onFinish = onFinish
        super.init()
    }

    func start() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = Self.idleTimeout
        config.timeoutIntervalForResource = 1800
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1      // 串行回调，省掉一轮加锁
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        self.session = session

        let chunk = total / Int64(parts)
        for index in 0..<parts {
            let begin = Int64(index) * chunk
            let finish = index == parts - 1 ? total - 1 : begin + chunk - 1
            pieces.append(Piece(origin: begin, start: begin, end: finish))
        }
        for index in pieces.indices { launch(index) }
    }

    func cancel() {
        guard !settled else { return }
        settled = true
        session?.invalidateAndCancel()
        session = nil
    }

    private func launch(_ index: Int) {
        guard let session, pieces.indices.contains(index) else { return }
        let piece = pieces[index]
        guard !piece.finished, piece.start <= piece.end else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.idleTimeout
        request.setValue("bytes=\(piece.start)-\(piece.end)", forHTTPHeaderField: "Range")
        request.setValue("AlienMAC/\(AppVersion.short)", forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: request)
        taskToPiece[task.taskIdentifier] = index
        task.resume()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.allow)
            return
        }
        // 必须是真的分段响应；200 说明服务端把整包塞回来了，那样拼出来一定是坏包
        if http.statusCode != 206 {
            completionHandler(.cancel)
            settle(.failure(SegmentError.badStatus(http.statusCode)))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !settled, let index = taskToPiece[dataTask.taskIdentifier] else { return }
        pieces[index].data.append(data)
        received += Int64(data.count)
        let now = Date()
        if now.timeIntervalSince(lastReport) > 0.25 {
            lastReport = now
            onProgress(received)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !settled, let index = taskToPiece[task.taskIdentifier] else { return }
        taskToPiece[task.taskIdentifier] = nil

        if let error {
            var piece = pieces[index]
            piece.attempts += 1
            if piece.attempts > Self.maxRetries {
                settle(.failure(error))
                return
            }
            // 已经收到的字节留着，从断点继续要，不用从头再拉这一整段
            piece.start = piece.origin + Int64(piece.data.count)
            pieces[index] = piece
            if piece.start > piece.end {
                // 断点已经贴到段尾（错误发生在收完最后一块之后），直接算这段完成
                pieces[index].finished = true
                if pieces.allSatisfy({ $0.finished }) { assemble() }
                return
            }
            launch(index)
            return
        }

        pieces[index].finished = true
        onProgress(received)
        if pieces.allSatisfy({ $0.finished }) { assemble() }
    }

    // MARK: 拼接落盘

    private func assemble() {
        guard !settled else { return }
        guard received == total else {
            settle(.failure(SegmentError.truncated(got: received, expected: total)))
            return
        }
        let fm = FileManager.default
        try? fm.removeItem(at: dest)
        guard fm.createFile(atPath: dest.path, contents: nil),
              let handle = FileHandle(forWritingAtPath: dest.path) else {
            settle(.failure(SegmentError.writeFailed))
            return
        }
        do {
            for piece in pieces.sorted(by: { $0.origin < $1.origin }) {
                try handle.seek(toOffset: UInt64(piece.origin))
                try handle.write(contentsOf: piece.data)
            }
            try handle.close()
        } catch {
            try? fm.removeItem(at: dest)
            settle(.failure(error))
            return
        }
        let written = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? nil
        guard written == total else {
            try? fm.removeItem(at: dest)
            settle(.failure(SegmentError.truncated(got: written ?? 0, expected: total)))
            return
        }
        settle(.success(dest))
    }

    private func settle(_ result: Result<URL, Error>) {
        guard !settled else { return }
        settled = true
        session?.finishTasksAndInvalidate()
        session = nil
        onFinish(result)
    }
}

enum SegmentError: LocalizedError {
    case badStatus(Int)
    case truncated(got: Int64, expected: Int64)
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .badStatus(let code):
            return "线路不支持分段（HTTP \(code)）"
        case .truncated(let got, let expected):
            return "分段数据不完整（\(got)/\(expected) 字节）"
        case .writeFailed:
            return "分段文件写入失败"
        }
    }
}
