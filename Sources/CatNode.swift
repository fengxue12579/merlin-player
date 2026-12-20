import Foundation
import Network
import CommonCrypto
import Security

/// 内嵌 Node 猫源：下载 index.js（MD5 校验 + SHA-256 钉扎）后在 App 内跑，
/// 壳子契约经沙箱实测：注入 catDartServerPort/catServerFactory、
/// DEV_HTTP_PORT=9988、NODE_PATH=数据目录、require 后显式 start(profile)。
/// 脚本更新/切换须重启 App（Node 一生一次）。
///
/// P0-3（9989 消息服务）：只绑 127.0.0.1 + 每进程随机 token 校验。
/// token 经 argv 传给 boot.js（不落盘），boot 在 require 猫源脚本之前
/// 给 http.request/http.get/fetch 打补丁：凡发往 127.0.0.1:9989 的请求
/// 自动带 x-cat-token 头，现有猫源脚本与配置页（走 Node 的 9988）零改动兼容；
/// 新版脚本也可显式读 globalThis.catDartServerToken 自己带。
/// profile 只按 JSON 数据传递：Swift 校验后写 profile.json，
/// boot 用 JSON.parse 读文件，禁止把 profile 字符串拼进启动源码。
///
/// P0-4（远程脚本）：无公钥签名源，不假装签名——做的是哈希钉扎
/// （首次记录 SHA-256 为基线，来源或哈希变更须用户在 10 分钟内二次点击确认）
/// + current/previous 双槽（index.js / index.prev.js，待更新 index.pending.js）：
/// 新版转正后探活成功才更新钉扎，启动超时/反复退出自动回滚旧版。
/// 下载限大小/超时/重定向（≤3 跳、只许公网 HTTPS、禁降级与私网字面地址）。
@MainActor
final class CatNode: ObservableObject {
    static let shared = CatNode()
    @Published var status = "未启动"
    @Published var running = false
    @Published var importing = false
    private var started = false
    private var nodeThreadFinished = true
    // 代次守卫：每次 startNode 递增。旧代的 pollCheck 超时/线程结束回调
    // 迟到时一律丢弃，防止把新一代 started 复位后双开 node_start。
    private var generation = 0
    private var restartAttempts = 0
    private var watchdogTask: Task<Void, Never>?
    private var listener: NWListener?
    // 来源/哈希变更的待确认项（内存态，10 分钟过期；二次点击同来源同哈希才放行）
    private var pendingConfirm: (source: String, sha256: String, at: Date)?
    // 新版转正后尚未探活成功的失败计数（线程退出计一次，满 2 次回滚；探活超时直接回滚）
    private var candidateFailures = 0

    static let md5URL = "https://raw.githubusercontent.com/fiihxrt/cat/refs/heads/main/index.js.md5"
    static let jsURL = "https://raw.githubusercontent.com/fiihxrt/cat/refs/heads/main/index.js"
    static let preferredBase = "http://127.0.0.1:9988"
    /// 实际监听基址：9988 被占时脚本会自行改听 2334（活体实测），
    /// boot 的 factory 包装还会续试 10088…并经 9989 上报实际端口。
    /// 客户端一律认这里，不再写死 9988 把已自愈的服务判成连接失败。
    nonisolated static var base: String {
        let saved = UserDefaults.standard.string(forKey: "cat.actualBase") ?? ""
        return isLoopbackBase(saved) ? saved : preferredBase
    }
    nonisolated static func isLoopbackBase(_ raw: String) -> Bool {
        guard let u = URL(string: raw), u.scheme?.lowercased() == "http",
              let host = u.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host),
              let port = u.port, (1024...65535).contains(port),
              port != 9989, port != 9999 else { return false }
        return true
    }
    nonisolated static func setActualBase(port: Int) {
        guard (1024...65535).contains(port), port != 9989, port != 9999 else { return }
        let value = "http://127.0.0.1:\(port)"
        let d = UserDefaults.standard
        d.set(value, forKey: "cat.actualBase")
        // 已有猫源入口才同步地址；用户删过入口（catBase 已清）不借自愈复活
        if let existing = d.string(forKey: "catBase"), !existing.isEmpty {
            d.set(value, forKey: "catBase")
        }
    }

    // 上限（字段/大小）：profile 归一化后 ≤256KB、深度 ≤8、总字段 ≤1024、
    // 单字典 ≤256 键、键长 ≤128、单字符串 ≤32KB；9989 单请求 ≤1MB、头 ≤16KB；
    // 脚本 ≤32MB、MD5 文件 ≤4KB。
    nonisolated static let maxProfileBytes = 262_144
    nonisolated static let maxMsgBytes = 1_048_576
    nonisolated static let maxScriptBytes = 33_554_432
    nonisolated static let maxMD5Bytes = 4_096

    private var dataDir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CatNode")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private var currentURL: URL { dataDir.appendingPathComponent("index.js") }
    private var previousURL: URL { dataDir.appendingPathComponent("index.prev.js") }
    private var pendingURL: URL { dataDir.appendingPathComponent("index.pending.js") }
    private var profileURL: URL { dataDir.appendingPathComponent("profile.json") }

    // MARK: - 导入（下载 + 校验 + 钉扎确认 + 双槽待转正）

    func importAndStart(md5Address: String) async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        let source = md5Address.isEmpty ? Self.md5URL : md5Address
        status = "下载脚本中…"
        do {
            let md5Text = try await fetchText(source, maxBytes: Self.maxMD5Bytes)
            let expected = md5Text.split(whereSeparator: { $0.isWhitespace })
                .first.map { String($0).lowercased() } ?? ""
            guard expected.count == 32, expected.allSatisfy({ $0.isHexDigit }) else {
                status = "MD5 文件格式无效，不启动"
                return
            }
            let jsAddr = source.hasSuffix(".md5") ? String(source.dropLast(4)) : Self.jsURL
            let js = try await fetchData(jsAddr, maxBytes: Self.maxScriptBytes)
            guard Self.md5(js) == expected else {
                status = "MD5 校验失败，不启动"
                return
            }
            let sha = Self.sha256(js)
            let defaults = UserDefaults.standard
            // 钉扎基线：已记录的 pin；老版本升级无 pin 时以现装脚本哈希为基线
            let pin = defaults.string(forKey: "cat.sha256.pin") ?? fileSHA256(currentURL)
            let knownSource = defaults.string(forKey: "cat.sourceURL")
                ?? (FileManager.default.fileExists(atPath: currentURL.path) ? Self.md5URL : nil)
            let sourceChanged = knownSource != nil && knownSource != source
            let hashChanged = pin != nil && pin != sha
            if sourceChanged || hashChanged {
                let confirmed = pendingConfirm.map {
                    $0.source == source && $0.sha256 == sha
                        && Date().timeIntervalSince($0.at) < 600
                } ?? false
                if !confirmed {
                    // 先落 pending 槽但标记未确认：startNode 永不转正未确认的 pending
                    try js.write(to: pendingURL, options: .atomic)
                    defaults.set(sha, forKey: "cat.pendingSHA")
                    defaults.set(source, forKey: "cat.pendingSource")
                    defaults.set(false, forKey: "cat.pendingConfirmed")
                    pendingConfirm = (source, sha, Date())
                    let host = URL(string: source)?.host ?? source
                    status = "脚本\(sourceChanged ? "来源" : "哈希")已变更（\(host)，SHA256 \(sha.prefix(12))…），确认可信后 10 分钟内再点一次「导入并启动」"
                    return
                }
                pendingConfirm = nil
            }
            // 已确认（或与钉扎一致/首次安装）：落 pending 槽，startNode 时转正
            try js.write(to: pendingURL, options: .atomic)
            defaults.set(sha, forKey: "cat.pendingSHA")
            defaults.set(source, forKey: "cat.pendingSource")
            defaults.set(true, forKey: "cat.pendingConfirmed")
            defaults.removeObject(forKey: "cat.failedSHA")
            defaults.set(expected, forKey: "cat.md5")
            UserDefaults.standard.set(Self.base, forKey: "catBase")
            if running || started {
                status = "脚本已下载校验（SHA256 \(sha.prefix(12))…），重启 App 后生效（新版启动失败将自动回滚旧版）"
                if started { ensureWatchdog() }
                return
            }
            status = "脚本已下载，启动中…（SHA256 \(sha.prefix(12))…）"
            restartAttempts = 0
            startNode()
        } catch {
            status = "下载失败：\(error.localizedDescription)"
        }
    }

    func startIfDownloaded() {
        if running { ensureWatchdog(); return }
        let hasCurrent = FileManager.default.fileExists(atPath: currentURL.path)
        let hasConfirmedPending = UserDefaults.standard.bool(forKey: "cat.pendingConfirmed")
            && FileManager.default.fileExists(atPath: pendingURL.path)
        // 已判定启动失败且无旧版可回滚的脚本不自动重试（防每次开 App 空转 60 秒），
        // 用户手动重新导入才再试
        if !hasConfirmedPending,
           let failed = UserDefaults.standard.string(forKey: "cat.failedSHA"),
           fileSHA256(currentURL) == failed {
            status = "猫源脚本上次启动失败，请重新导入"
            return
        }
        guard !started, hasCurrent || hasConfirmedPending
        else { if started { ensureWatchdog() }; return }
        status = "启动中…"
        restartAttempts = 0
        startNode()
    }

    /// 等待就绪（冷启动竞态修复）：脚本 require+start 活体约 9 秒才监听，
    /// 旧版用户立即进猫源时 CatClient 一发 /config 撞连接拒绝就报失败，
    /// 要手动试到服务起好才行。现请求层先在这里等：未启动就拉起，
    /// 已启动就轮询 /check，线程退出靠 nodeThreadDidFinish 自动重启，
    /// 直到就绪或超时。并发调用只轮询不重复拉起（startIfDownloaded 有守卫）。
    func ensureReady(timeout: TimeInterval = 35) async -> Bool {
        if await checkAlive() {
            markRunning()
            return true
        }
        // 无脚本/坏脚本已判定失败：立即返回不干等满超时，
        // 否则没装猫源时每个请求都挂 35 秒
        let hasScript = FileManager.default.fileExists(atPath: currentURL.path)
            || (UserDefaults.standard.bool(forKey: "cat.pendingConfirmed")
                && FileManager.default.fileExists(atPath: pendingURL.path))
        if !hasScript, !importing, !started, nodeThreadFinished { return false }
        if !importing,
           let failed = UserDefaults.standard.string(forKey: "cat.failedSHA"),
           fileSHA256(currentURL) == failed,
           !UserDefaults.standard.bool(forKey: "cat.pendingConfirmed") {
            return false
        }
        startIfDownloaded()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if await checkAlive() {
                markRunning()
                return true
            }
            // 线程已退出且自动重启次数耗尽：再拉一次（重置计数）自愈，
            // 不让请求层干等到超时；startIfDownloaded 内有失败脚本守卫
            if !started, nodeThreadFinished, restartAttempts >= 5 {
                startIfDownloaded()
            }
        }
        return await checkAlive()
    }

    private func markRunning() {
        running = true
        restartAttempts = 0
        confirmCandidateIfNeeded()
        let s = runningStatus()
        if status != s { status = s }
        ensureWatchdog()
    }

    // MARK: - 双槽转正 / 回滚 / 钉扎确认

    private func fileSHA256(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return Self.sha256(data)
    }

    private func clearPending() {
        let d = UserDefaults.standard
        d.removeObject(forKey: "cat.pendingSHA")
        d.removeObject(forKey: "cat.pendingSource")
        d.removeObject(forKey: "cat.pendingConfirmed")
    }

    /// pending 已确认才转正：current→previous、pending→current，并记候选标记待探活。
    /// 未确认的 pending 直接丢弃，永不转正。
    private func promotePendingIfConfirmed() {
        let d = UserDefaults.standard
        let fm = FileManager.default
        guard fm.fileExists(atPath: pendingURL.path) else { return }
        guard d.bool(forKey: "cat.pendingConfirmed"),
              let pendingSHA = d.string(forKey: "cat.pendingSHA") else {
            try? fm.removeItem(at: pendingURL)
            clearPending()
            return
        }
        guard fileSHA256(pendingURL) == pendingSHA else {
            try? fm.removeItem(at: pendingURL)
            clearPending()
            status = "待更新脚本哈希不一致，已丢弃，继续用旧版"
            return
        }
        if fileSHA256(currentURL) == pendingSHA {
            // 与现行版相同，无需轮换
            try? fm.removeItem(at: pendingURL)
            d.set(pendingSHA, forKey: "cat.sha256.current")
            clearPending()
            return
        }
        if fm.fileExists(atPath: currentURL.path) {
            let curSHA = fileSHA256(currentURL)
            try? fm.removeItem(at: previousURL)
            try? fm.moveItem(at: currentURL, to: previousURL)
            if let curSHA {
                d.set(curSHA, forKey: "cat.sha256.prev")
            } else {
                d.removeObject(forKey: "cat.sha256.prev")
            }
        }
        do {
            try fm.moveItem(at: pendingURL, to: currentURL)
        } catch {
            // 转正失败：把旧版挪回 current，不留空槽
            if !fm.fileExists(atPath: currentURL.path),
               fm.fileExists(atPath: previousURL.path) {
                try? fm.moveItem(at: previousURL, to: currentURL)
            }
            clearPending()
            status = "脚本更新落盘失败，已保留旧版"
            return
        }
        d.set(pendingSHA, forKey: "cat.sha256.current")
        d.set(pendingSHA, forKey: "cat.candidateSHA")
        if let src = d.string(forKey: "cat.pendingSource") {
            d.set(src, forKey: "cat.candidateSource")
        }
        clearPending()
        candidateFailures = 0
    }

    /// 启动前核 current 哈希：与记录不一致（损坏/被改）先试回滚旧版；
    /// 无记录的老版本脚本以现文件哈希建基线（它已是现装可信版，属 TOFU 边界）。
    private func verifyCurrentOrRollback() -> Bool {
        let d = UserDefaults.standard
        guard FileManager.default.fileExists(atPath: currentURL.path),
              let actual = fileSHA256(currentURL) else {
            status = "未下载脚本"
            return false
        }
        if let recorded = d.string(forKey: "cat.sha256.current") {
            if recorded != actual {
                if rollbackToPrevious(reason: "当前脚本哈希不一致") {
                    return FileManager.default.fileExists(atPath: currentURL.path)
                }
                status = "猫源脚本哈希不一致且无可用旧版，已拒绝启动，请重新导入"
                return false
            }
        } else {
            d.set(actual, forKey: "cat.sha256.current")
            if d.string(forKey: "cat.sha256.pin") == nil {
                d.set(actual, forKey: "cat.sha256.pin")
            }
            if d.string(forKey: "cat.sourceURL") == nil {
                d.set(Self.md5URL, forKey: "cat.sourceURL")
            }
        }
        return true
    }

    /// 回滚到 previous 槽（先验其哈希）。成功后钉扎回到旧版，候选标记清除。
    @discardableResult
    private func rollbackToPrevious(reason: String) -> Bool {
        let d = UserDefaults.standard
        let fm = FileManager.default
        guard fm.fileExists(atPath: previousURL.path),
              let prevSHA = d.string(forKey: "cat.sha256.prev"),
              fileSHA256(previousURL) == prevSHA else { return false }
        try? fm.removeItem(at: currentURL)
        do {
            try fm.moveItem(at: previousURL, to: currentURL)
        } catch {
            return false
        }
        d.set(prevSHA, forKey: "cat.sha256.current")
        d.set(prevSHA, forKey: "cat.sha256.pin")
        d.removeObject(forKey: "cat.sha256.prev")
        d.removeObject(forKey: "cat.candidateSHA")
        d.removeObject(forKey: "cat.candidateSource")
        candidateFailures = 0
        status = "\(reason)，已回滚旧版脚本（SHA256 \(prevSHA.prefix(12))…）"
        return true
    }

    /// 候选新版探活成功：更新钉扎与来源记录，清除候选标记。
    /// 磁盘 current 已不是候选（已回滚）时不钉扎正在跑的代码。
    private func confirmCandidateIfNeeded() {
        let d = UserDefaults.standard
        guard let cand = d.string(forKey: "cat.candidateSHA") else { return }
        guard fileSHA256(currentURL) == cand else { return }
        d.set(cand, forKey: "cat.sha256.pin")
        d.set(cand, forKey: "cat.sha256.current")
        if let src = d.string(forKey: "cat.candidateSource") {
            d.set(src, forKey: "cat.sourceURL")
        }
        d.removeObject(forKey: "cat.candidateSHA")
        d.removeObject(forKey: "cat.candidateSource")
        d.removeObject(forKey: "cat.failedSHA")
        candidateFailures = 0
    }

    /// 候选失败且无旧版可回滚：记失败哈希，下次开 App 不自动重试同一坏脚本。
    private func markCandidateFailed() {
        let d = UserDefaults.standard
        if let cand = d.string(forKey: "cat.candidateSHA") {
            d.set(cand, forKey: "cat.failedSHA")
        }
        d.removeObject(forKey: "cat.candidateSHA")
        d.removeObject(forKey: "cat.candidateSource")
        candidateFailures = 0
    }

    private func runningStatus() -> String {
        if let sha = UserDefaults.standard.string(forKey: "cat.sha256.current") {
            return "运行中（SHA256 \(sha.prefix(12))…）"
        }
        return "运行中"
    }

    // MARK: - 启动 Node

    /// profile 只按 JSON 数据落文件：存量字符串先解析校验，非法/超限不拼源码、
    /// 不静默丢弃——原文备份进 Keychain（凭证残留退修：旧版 UserDefaults 明文
    /// 三份 cat.profile/profile.json/invalid-backup，现 profile 走 CredentialStore
    /// 自动迁移删旧键、文件加 completeFileProtection、备份只进 Keychain）。
    private func writeProfileFile() {
        // 旧版 UD 明文 invalid-backup 无条件迁移/清除：旧写法只在
        // profile 非法分支删键，profile 合法时旧明文备份永久残留 UD
        if let legacy = UserDefaults.standard.string(forKey: "cat.profile.invalid-backup"),
           !legacy.isEmpty {
            if CredentialStore.get("cat.profile.invalid-backup") == nil {
                CredentialStore.set("cat.profile.invalid-backup", legacy)
            }
            UserDefaults.standard.removeObject(forKey: "cat.profile.invalid-backup")
        }
        if let raw = CredentialStore.get("cat.profile"),
           let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data),
           let normalized = Self.normalizedProfile(obj) {
            writeTransientProfile(normalized)
            return
        }
        if let raw = CredentialStore.get("cat.profile"), !raw.isEmpty, raw != "undefined" {
            if CredentialStore.get("cat.profile.invalid-backup") == nil {
                CredentialStore.set("cat.profile.invalid-backup", raw)
            }
            NSLog("[CatNode] stored profile is not a JSON object within limits; starting with empty profile, raw backed up")
        }
        writeTransientProfile(Data("{}".utf8))
    }

    /// profile.json 只是启动瞬时传递文件（boot 读完即删，见 boot.js）：
    /// completeFileProtection + 排除备份，瞬时窗口也不进 iCloud/iTunes 备份。
    /// 持久副本只在 Keychain（CredentialStore cat.profile）。
    private func writeTransientProfile(_ data: Data) {
        try? data.write(to: profileURL, options: [.atomic, .completeFileProtection])
        var url = profileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func startNode() {
        guard !started else { return }
        // 同进程双开 node_start 不安全：旧线程没退出前只提示、不重建；
        // 线程退出后由 nodeThreadDidFinish 接手自动重启
        guard nodeThreadFinished else {
            status = "Node 旧线程仍在运行，等待退出后自动重启"
            ensureWatchdog()
            return
        }
        promotePendingIfConfirmed()
        guard verifyCurrentOrRollback() else { return }
        started = true
        generation += 1
        let gen = generation
        startMsgServer()
        writeProfileFile()
        let dir = dataDir.path
        let boot = """
        process.env.DEV_HTTP_PORT = '9988';
        process.env.NODE_PATH = \(jsString(dir));
        try { process.chdir(\(jsString(dir))); } catch (e) {}
        globalThis.catDartServerPort = function(){ return 9989; };
        // 9989 消息服务 token：经 argv 传入（不落盘），用后即从 argv 摘掉。
        // 现有猫源脚本不知道 token，由下面的补丁对发往 9989 的请求自动带头；
        // 新版脚本也可读 globalThis.catDartServerToken 显式带。
        var __catMsgToken = process.argv[2] || '';
        process.argv = process.argv.slice(0, 2);
        globalThis.catDartServerToken = __catMsgToken;
        (function () {
          function isMsgHost(h) {
            return !h || h === '127.0.0.1' || h === 'localhost' || h === '::1' || h === '[::1]';
          }
          function targetIsMsg(urlStr, opts) {
            if (urlStr) {
              try { var u = new URL(urlStr); return u.port === '9989' && isMsgHost(u.hostname); }
              catch (e) { return false; }
            }
            if (opts && typeof opts === 'object') {
              var p = opts.port;
              var h = opts.hostname || opts.host;
              if (typeof h === 'string' && h.indexOf(':') > 0 && h.charAt(0) !== '[') {
                var parts = h.split(':'); h = parts[0]; if (!p) p = parts[1];
              }
              return String(p) === '9989' && isMsgHost(h);
            }
            return false;
          }
          function inject(opts) {
            opts = opts || {};
            if (Array.isArray(opts.headers)) opts.headers.push('x-cat-token', __catMsgToken);
            else {
              opts.headers = opts.headers || {};
              opts.headers['x-cat-token'] = __catMsgToken;
            }
            return opts;
          }
          function wrap(orig) {
            return function () {
              try {
                var args = Array.prototype.slice.call(arguments);
                var a0 = args[0], a1 = args[1];
                var urlStr = (typeof a0 === 'string') ? a0
                  : (a0 && typeof a0 === 'object' && typeof a0.href === 'string' ? a0.href : null);
                var opts = null, optsIdx = -1;
                if (urlStr) { if (a1 && typeof a1 === 'object') { opts = a1; optsIdx = 1; } }
                else if (a0 && typeof a0 === 'object') { opts = a0; optsIdx = 0; }
                if (__catMsgToken && targetIsMsg(urlStr, opts)) {
                  if (optsIdx >= 0) args[optsIdx] = inject(opts);
                  else args.splice(1, 0, inject({}));
                }
                return orig.apply(this, args);
              } catch (e) { return orig.apply(this, arguments); }
            };
          }
          try {
            var __http = require('http');
            __http.request = wrap(__http.request);
            __http.get = wrap(__http.get);
          } catch (e) {}
          try {
            if (typeof globalThis.fetch === 'function') {
              var __origFetch = globalThis.fetch;
              globalThis.fetch = function (input, init) {
                try {
                  var urlStr = (typeof input === 'string') ? input
                    : (input && input.url ? input.url
                      : (input && typeof input.href === 'string' ? input.href : null));
                  if (__catMsgToken && urlStr && targetIsMsg(urlStr, null)) {
                    if (typeof Request !== 'undefined' && input instanceof Request) {
                      var h = new Headers(input.headers);
                      if (init && init.headers) {
                        new Headers(init.headers).forEach(function (v, k) { h.set(k, v); });
                      }
                      h.set('x-cat-token', __catMsgToken);
                      var merged = {};
                      if (init) { for (var k in init) merged[k] = init[k]; }
                      merged.headers = h;
                      return __origFetch(new Request(input, merged));
                    }
                    init = init || {};
                    var headers = new Headers(init.headers || undefined);
                    headers.set('x-cat-token', __catMsgToken);
                    init.headers = headers;
                    return __origFetch(input, init);
                  }
                } catch (e) {}
                return __origFetch(input, init);
              };
            }
          } catch (e) {}
        })();
        var catTries = 0;
        var catBooting = false;
        var catBootAt = 0;
        var catRestartTimer = null;
        var catGiveUpUntil = 0;
        var catActualPort = 9988;
        function reportCatListening(port) {
          catActualPort = port;
          try {
            var data = JSON.stringify({action: 'catListening', port: port});
            var req = require('http').request(
              {hostname: '127.0.0.1', port: 9989, path: '/msg', method: 'POST',
               headers: {'Content-Type': 'application/json',
                         'Content-Length': Buffer.byteLength(data)}},
              function(res) { res.resume(); });
            req.on('error', function() {});
            req.end(data);
          } catch (e) {}
        }
        // 主服务端口自愈：脚本请求 9988，被占时它自己会改听 2334
        // （活体实测），旧客户端写死 9988 永远连不上。factory 包装
        // 统一接管 listen：只绑回环、EADDRINUSE 续试候选端口、
        // 成功后上报实际端口给 Swift，心跳/重启探活也认实际端口。
        globalThis.catServerFactory = function(handler){
          var srv = require('http').createServer(handler);
          var origListen = srv.listen.bind(srv);
          srv.listen = function() {
            var args = Array.prototype.slice.call(arguments);
            var cb = null;
            if (typeof args[args.length - 1] === 'function') cb = args.pop();
            var requested = 9988;
            if (args[0] && typeof args[0] === 'object') {
              requested = Number(args[0].port) || 9988;
            } else {
              requested = Number(args[0]) || 9988;
            }
            var candidates = [requested, 9988, 2334, 10088, 10089, 10090, 10091]
              .filter(function(v, i, a) {
                return v !== 9989 && v !== 9999 && a.indexOf(v) === i;
              });
            var idx = 0;
            function attempt() {
              var port = candidates[idx++];
              function onError(e) {
                srv.removeListener('listening', onListening);
                if (e && e.code === 'EADDRINUSE' && idx < candidates.length) {
                  console.log('cat port in use, trying next', port);
                  attempt();
                  return;
                }
                console.log('cat server error', e && e.name, e && e.code);
                if (cb) cb(e);
                scheduleCatRestart();
              }
              function onListening() {
                srv.removeListener('error', onError);
                srv.on('error', function(e) {
                  console.log('cat server error', e && e.name, e && e.code);
                  scheduleCatRestart();
                });
                var addr = srv.address();
                var actual = (addr && addr.port) ? addr.port : port;
                console.log('cat listening', actual);
                reportCatListening(actual);
                if (cb) cb(null, 'http://127.0.0.1:' + actual);
              }
              srv.once('error', onError);
              srv.once('listening', onListening);
              try { origListen(port, '127.0.0.1'); } catch (e) { onError(e); }
            }
            attempt();
            return srv;
          };
          srv.on('close', function(){ console.log('cat server close'); scheduleCatRestart(); });
          return srv;
        };
        // 日志只记错误名/码：完整 error 的 message/stack 可能带请求
        // URL/配置值（网盘 token 等），不进日志明文
        process.on('uncaughtException', function(e) { console.log('cat uncaught', e && e.name, e && e.code); scheduleCatRestart(); });
        process.on('unhandledRejection', function(e) { console.log('cat rejection', e && e.name, e && e.code); scheduleCatRestart(); });
        var m = require(\(jsString(dir + "/index.js")));
        // profile 只按 JSON 数据解析（文件 + JSON.parse），禁止拼进启动源码
        var profile;
        try {
          profile = JSON.parse(require('fs').readFileSync(\(jsString(dir + "/profile.json")), 'utf8'));
        } catch (e) { profile = undefined; }
        // profile 含网盘配置等凭证：读进内存即删瞬时明文文件，不常驻
        // Documents。进程内重启复用内存 profile，下次 App 启动 Swift
        // 从 Keychain 重新生成。旧版文件常驻明文（仅 completeFileProtection）。
        try { require('fs').unlinkSync(\(jsString(dir + "/profile.json"))); } catch (e) {}
        // 用户定版：原画代理默认开（不然播不了）。配置页已设的值不覆盖，只补缺省。
        try {
          if (!profile || typeof profile !== 'object') profile = {};
          var defs = { proxy: true, playProxy: true, originalProxy: true,
                       proxyOriginal: true, useProxy: true, isProxy: true };
          for (var k in defs) { if (profile[k] === undefined) profile[k] = defs[k]; }
          if (profile.config && typeof profile.config === 'object') {
            for (var k2 in defs) { if (profile.config[k2] === undefined) profile.config[k2] = defs[k2]; }
          }
        } catch (e) {}
        function bootCat() {
          // 去重：start 进行中不双开；超过 30 秒未 settle 视为挂死，允许重试
          if (catBooting && Date.now() - catBootAt < 30000) return;
          catBooting = true;
          catBootAt = Date.now();
          Promise.resolve().then(function(){ return m.start(profile); }).then(
            function(){ catBooting = false; catTries = 0; },
            function(e){ catBooting = false; console.log('cat start error', e && e.name, e && e.code); scheduleCatRestart(); });
        }
        function scheduleCatRestart() {
          // 去重：已有待执行的重启定时器时，异常风暴只排一次
          if (catRestartTimer !== null) return;
          if (catTries >= 10) {
            // 不永久放弃：冷却 60s 后重开计数
            if (catGiveUpUntil === 0) catGiveUpUntil = Date.now() + 60000;
            if (Date.now() < catGiveUpUntil) { console.log('cat restart cooling'); return; }
            catGiveUpUntil = 0; catTries = 0;
          }
          catTries++;
          catRestartTimer = setTimeout(function() {
            catRestartTimer = null;
            // 服务还活着就不重复 start（防 EADDRINUSE 双开），死了才自愈重启
            var probeDone = false;
            function probeResult(alive) {
              if (probeDone) return;
              probeDone = true;
              if (alive) { catTries = 0; catGiveUpUntil = 0; } else bootCat();
            }
            var req = require('http').get('http://127.0.0.1:' + catActualPort + '/check', function(res) {
              var body = '';
              res.on('data', function(c) { body += c; });
              res.on('end', function() { probeResult(body.indexOf('true') >= 0); });
            });
            req.on('error', function() { probeResult(false); });
            req.setTimeout(3000, function() { req.destroy(); probeResult(false); });
          }, 3000);
        }
        // 周期保活心跳：服务静默死掉也能发现；连续失败先进程内重启，再退出交 Swift 重建
        var catHbFails = 0;
        setInterval(function () {
          if (catBooting && Date.now() - catBootAt < 30000) return;
          if (catBooting) { catBooting = false; scheduleCatRestart(); return; }
          var done = false;
          function hb(ok) {
            if (done) return;
            done = true;
            if (ok) { catHbFails = 0; return; }
            catHbFails++;
            console.log('cat heartbeat fail', catHbFails);
            if (catHbFails >= 3) { catTries = 0; scheduleCatRestart(); }
            if (catHbFails >= 6) {
              console.log('cat heartbeat dead, exit for native restart');
              process.exit(1);
            }
          }
          var r = require('http').get('http://127.0.0.1:' + catActualPort + '/check', function (res) {
            var b = '';
            res.on('data', function (c) { b += c; });
            res.on('end', function () { hb(b.indexOf('true') >= 0); });
          });
          r.on('error', function () { hb(false); });
          r.setTimeout(4000, function () { r.destroy(); hb(false); });
        }, 10000);
        bootCat();
        """
        let bootURL = dataDir.appendingPathComponent("boot.js")
        try? boot.write(to: bootURL, atomically: true, encoding: .utf8)
        nodeThreadFinished = false
        let thread = Thread {
            var args: [UnsafeMutablePointer<CChar>?] = [
                strdup("node"), strdup(bootURL.path), strdup(catMsgToken), nil
            ]
            let rc = node_start(3, &args)
            NSLog("[CatNode] node_start returned rc=%d", rc)
            Task { @MainActor in CatNode.shared.nodeThreadDidFinish(gen: gen) }
        }
        thread.stackSize = 2 * 1024 * 1024
        thread.start()
        Task { await pollCheck(gen: gen) }
    }

    /// 探活认实际端口，并兜底扫脚本自愈端口（9988/2334/10088-10091）：
    /// 9989 上报丢失时也能找回已改听的服务并更新实际基址。
    /// 只认 HTTP 200 且回包 {"run":true}，占端口的别的服务不误认。
    private func checkAlive() async -> Bool {
        var ports: [Int] = []
        if let p = URL(string: Self.base)?.port { ports.append(p) }
        for p in [9988, 2334, 10088, 10089, 10090, 10091] where !ports.contains(p) { ports.append(p) }
        for port in ports {
            guard let url = URL(string: "http://127.0.0.1:\(port)/check") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 1.5
            req.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["run"] as? Bool) == true else { continue }
            Self.setActualBase(port: port)
            return true
        }
        return false
    }

    private func pollCheck(gen: Int) async {
        for _ in 0..<60 {
            guard gen == generation else { return }
            if await checkAlive() {
                guard gen == generation else { return }
                markRunning()
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // 旧代 poll 超时迟到：新一代已在跑，不许复位它的 started/running
        guard gen == generation else { return }
        running = false
        // 无论 Node 线程是否退出都复位 started，不锁死 UI/重试入口；
        // 线程仍活着时靠 startNode 的 nodeThreadFinished 守卫防双开
        started = false
        // 候选新版 60 秒未探活成功：回滚旧版（线程还活着时磁盘先回滚，
        // 当前进程仍是新版代码，下次启动/重启才用旧版；探活后到也不钉扎新版）
        if UserDefaults.standard.string(forKey: "cat.candidateSHA") != nil {
            if rollbackToPrevious(reason: "新版脚本启动超时") {
                if !nodeThreadFinished {
                    status += "；当前进程仍在尝试新版，重启 App 后用旧版"
                    ensureWatchdog()
                }
            } else {
                markCandidateFailed()
                status = "新版脚本启动超时且无可用旧版，请重新导入"
                if !nodeThreadFinished { ensureWatchdog() }
            }
            return
        }
        if nodeThreadFinished {
            status = "启动超时（Node 已退出），可重新导入重试"
        } else {
            status = "启动超时（Node 线程仍在但未监听），保活监测中…持久无响应请重启 App"
            ensureWatchdog()
        }
    }

    private func nodeThreadDidFinish(gen: Int) {
        // 旧代线程结束回调迟到（或与看门狗重复触发）：新一代已启动时丢弃，防双开
        guard gen == generation else { return }
        nodeThreadFinished = true
        running = false
        started = false
        // 候选新版未探活成功就退出：计一次失败，满 2 次回滚旧版再重启；
        // 只退一次先给候选一次自愈重启机会（瞬时崩溃不误杀更新）
        var rollbackNote = ""
        if UserDefaults.standard.string(forKey: "cat.candidateSHA") != nil {
            candidateFailures += 1
            if candidateFailures >= 2 {
                if rollbackToPrevious(reason: "新版脚本反复退出") {
                    rollbackNote = status + "；"
                    restartAttempts = 0
                } else {
                    markCandidateFailed()
                    rollbackNote = "新版脚本反复退出且无可用旧版；"
                }
            }
        }
        guard restartAttempts < 5 else {
            status = rollbackNote + "服务反复退出，自动重启已停止，请点「重新导入」或重启 App"
            return
        }
        restartAttempts += 1
        status = rollbackNote + "服务已退出，自动重启中（第 \(restartAttempts) 次）…"
        let delay = UInt64(restartAttempts) * 1_000_000_000
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            guard gen == self.generation, self.nodeThreadFinished, !self.started else { return }
            self.startNode()
        }
    }

    // 保活看门狗：每 15 秒探活；线程死了自动重启，线程活着但无响应靠 JS 层自愈，
    // 这里只报状态不重复拉起 Node（同进程双开 node_start 不安全）
    private func ensureWatchdog() {
        guard watchdogTask == nil else { return }
        watchdogTask = Task { @MainActor [weak self] in
            var failStreak = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.started || !self.nodeThreadFinished else { continue }
                let gen = self.generation
                let alive = await self.checkAlive()
                // 探活期间已重启换代：本轮结论作废，下一轮按新代探
                guard gen == self.generation,
                      self.started || !self.nodeThreadFinished else { continue }
                if alive {
                    failStreak = 0
                    self.markRunning()
                } else {
                    failStreak += 1
                    self.running = false
                    if self.nodeThreadFinished {
                        self.nodeThreadDidFinish(gen: gen)
                    } else {
                        // 线程还活着不能再 node_start；由 JS 心跳连续失败后
                        // process.exit(1)，线程返回后 nodeThreadDidFinish 自然重启
                        self.status = "服务无响应（连续 \(failStreak) 次探活失败），等待 Node 自愈重启…"
                    }
                }
            }
        }
    }

    // MARK: - 9989 消息服务（只绑回环 + token 校验）

    // msg 服务：收 saveProfile 持久化，其余 action 忽略。
    // 只绑 127.0.0.1（局域网连不上）；每请求须带 x-cat-token（boot 补丁自动带，
    // 见文件头）；带 Origin 的浏览器请求一律拒（Node 侧发请求不带 Origin）；
    // Host 只认回环名（防 DNS rebinding）；单请求/头大小与并发、超时都有上限。
    private func startMsgServer() {
        guard listener == nil,
              let port = NWEndpoint.Port(rawValue: 9989) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else {
            status = "本地消息服务启动失败（9989 被占用？）"
            return
        }
        listener = l
        l.newConnectionHandler = { [weak self] conn in
            // 纵深防御：绑回环之外，接受时再核对端确为回环
            if case .hostPort(let host, _) = conn.endpoint {
                let h = "\(host)"
                guard h == "127.0.0.1" || h == "::1" else { conn.cancel(); return }
            }
            guard catConnGate.acquire() else { conn.cancel(); return }
            conn.start(queue: .global())
            var done = false
            let doneLock = NSLock()
            var timeout: DispatchWorkItem?
            func finish(_ code: Int, _ body: String) {
                doneLock.lock()
                if done {
                    doneLock.unlock()
                    return
                }
                done = true
                doneLock.unlock()
                timeout?.cancel()
                catConnGate.release()
                let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden",
                              408: "Request Timeout", 411: "Length Required",
                              413: "Payload Too Large", 431: "Header Too Large"][code] ?? "Error"
                let resp = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: resp.data(using: .utf8),
                          completion: .contentProcessed { _ in conn.cancel() })
            }
            let work = DispatchWorkItem { finish(408, "{\"error\":\"timeout\"}") }
            timeout = work
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: work)
            func recv(_ acc: Data) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if done { return }
                    var buf = acc
                    if let data { buf.append(data) }
                    if buf.count > Self.maxMsgBytes + 16_384 {
                        finish(413, "{\"error\":\"too large\"}")
                        return
                    }
                    guard let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) else {
                        if buf.count > 16_384 {
                            finish(431, "{\"error\":\"header too large\"}")
                        } else if isComplete || error != nil {
                            finish(400, "{\"error\":\"bad request\"}")
                        } else {
                            recv(buf)
                        }
                        return
                    }
                    let headerData = buf[..<headerEnd.lowerBound]
                    guard headerData.count <= 16_384 else {
                        finish(431, "{\"error\":\"header too large\"}")
                        return
                    }
                    let headerText = String(data: headerData, encoding: .isoLatin1) ?? ""
                    var headers: [String: String] = [:]
                    for (i, line) in headerText.components(separatedBy: "\r\n").enumerated() {
                        if i == 0 { continue }  // 请求行：方法不作鉴权依据，只认 token
                        if let colon = line.firstIndex(of: ":") {
                            let key = line[..<colon].lowercased()
                                .trimmingCharacters(in: .whitespaces)
                            headers[key] = line[line.index(after: colon)...]
                                .trimmingCharacters(in: .whitespaces)
                        }
                    }
                    guard let tok = headers["x-cat-token"],
                          constantTimeEqual(tok, catMsgToken) else {
                        finish(403, "{\"error\":\"forbidden\"}")
                        return
                    }
                    if headers["origin"] != nil {
                        finish(403, "{\"error\":\"forbidden\"}")
                        return
                    }
                    if let host = headers["host"],
                       !["127.0.0.1:9989", "localhost:9989", "[::1]:9989",
                         "127.0.0.1", "localhost"].contains(host.lowercased()) {
                        finish(403, "{\"error\":\"forbidden\"}")
                        return
                    }
                    let bodyBytes = [UInt8](buf[headerEnd.upperBound...])
                    let isChunked = headers["transfer-encoding"]?
                        .lowercased().contains("chunked") == true
                    if isChunked {
                        // Node http.request 未设 Content-Length 时走 chunked，须兼容
                        switch decodeChunkedBody(bodyBytes, maxBytes: Self.maxMsgBytes) {
                        case .done(let body):
                            Task { @MainActor in self?.handleMsg(body) }
                            finish(200, "{}")
                        case .invalid:
                            finish(400, "{\"error\":\"bad chunked body\"}")
                        case .tooLarge:
                            finish(413, "{\"error\":\"too large\"}")
                        case .incomplete:
                            if isComplete || error != nil {
                                finish(400, "{\"error\":\"incomplete body\"}")
                            } else {
                                recv(buf)
                            }
                        }
                        return
                    }
                    if let clText = headers["content-length"] {
                        guard let cl = Int(clText), cl >= 0 else {
                            finish(400, "{\"error\":\"bad content-length\"}")
                            return
                        }
                        guard cl <= Self.maxMsgBytes else {
                            finish(413, "{\"error\":\"too large\"}")
                            return
                        }
                        if bodyBytes.count < cl {
                            if isComplete || error != nil {
                                finish(400, "{\"error\":\"incomplete body\"}")
                            } else {
                                recv(buf)
                            }
                            return
                        }
                        let body = Data(bodyBytes.prefix(cl))
                        Task { @MainActor in self?.handleMsg(body) }
                        finish(200, "{}")
                        return
                    }
                    // 无长度无 chunked：只认连接关闭时已收全的 body（HTTP/1.0 形态）
                    if isComplete {
                        guard bodyBytes.count <= Self.maxMsgBytes else {
                            finish(413, "{\"error\":\"too large\"}")
                            return
                        }
                        Task { @MainActor in self?.handleMsg(Data(bodyBytes)) }
                        finish(200, "{}")
                    } else if error != nil {
                        finish(400, "{\"error\":\"bad request\"}")
                    } else {
                        recv(buf)
                    }
                }
            }
            recv(Data())
        }
        l.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor [weak self] in
                    guard let self, self.listener != nil else { return }
                    self.listener?.cancel()
                    self.listener = nil
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self.startMsgServer()
                }
            }
        }
        l.start(queue: .global())
    }

    private func handleMsg(_ body: Data) {
        guard body.count <= Self.maxMsgBytes,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              obj.count <= 16
        else { return }
        let action = obj["action"] as? String ?? ""
        if action == "catListening" {
            // boot factory 上报实际监听端口（9988 被占改听时）：
            // 更新基址并置运行态，请求层下一次重试即打新端口
            if let port = (obj["port"] as? NSNumber)?.intValue {
                Self.setActualBase(port: port)
                Task { @MainActor in
                    if await self.checkAlive() { self.markRunning() }
                }
            }
            return
        }
        guard action == "saveProfile", let opt = obj["opt"] else { return }
        // opt 可能是对象，也可能是 JSON 字符串；两种都只按 JSON 数据校验后持久化，
        // 否则网盘（UC/夸克等）配置重启就丢、资源加载不出。
        // 非 JSON 对象/超限一律拒绝且不覆盖旧 profile（防 `};evil();//` 类注入与污染）。
        let profileObj: Any
        if let s = opt as? String {
            guard s.utf8.count <= Self.maxProfileBytes,
                  let data = s.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) else {
                NSLog("[CatNode] saveProfile rejected: opt string is not JSON within limits")
                return
            }
            profileObj = parsed
        } else {
            profileObj = opt
        }
        guard let normalized = Self.normalizedProfile(profileObj),
              let s = String(data: normalized, encoding: .utf8) else {
            NSLog("[CatNode] saveProfile rejected: profile is not a JSON object within limits")
            return
        }
        // 只存 Keychain，不再写 profile.json 明文：运行中 Node 已持有
        // 内存 profile（写文件也不会更新它），下次启动 writeProfileFile
        // 从 Keychain 重新生成瞬时文件。旧版保存后明文常驻 Documents。
        CredentialStore.set("cat.profile", s)
    }

    /// profile 字段/大小上限校验 + 归一化序列化。顶层必须是 JSON 对象；
    /// 深度 ≤8、总字段 ≤1024、单字典 ≤256 键、键长 1…128 且无控制字符、
    /// 单数组 ≤1024、单字符串 ≤32KB、归一化后 ≤256KB。
    /// 不做语义白名单：猫源 profile 字段集由脚本定义（网盘配置等），
    /// 写死白名单会误杀正常配置；此处只封结构与体积，数据永不进源码。
    nonisolated static func normalizedProfile(_ obj: Any) -> Data? {
        guard obj is [String: Any] else { return nil }
        var fields = 0
        func check(_ value: Any, _ depth: Int) -> Bool {
            if depth > 8 { return false }
            switch value {
            case let dict as [String: Any]:
                if dict.count > 256 { return false }
                for (key, val) in dict {
                    fields += 1
                    if fields > 1024 || key.isEmpty || key.count > 128
                        || key.unicodeScalars.contains(where: {
                            CharacterSet.controlCharacters.contains($0)
                        }) {
                        return false
                    }
                    if !check(val, depth + 1) { return false }
                }
                return true
            case let arr as [Any]:
                if arr.count > 1024 { return false }
                return arr.allSatisfy { check($0, depth + 1) }
            case let str as String:
                return str.utf8.count <= 32_768
            case is NSNumber, is NSNull:
                return true
            default:
                return false
            }
        }
        guard check(obj, 0), JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              data.count <= maxProfileBytes else { return nil }
        return data
    }

    // MARK: - 下载（限大小/超时/重定向）与哈希

    private func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data()
        let arr = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    private func fetchText(_ u: String, maxBytes: Int) async throws -> String {
        String(data: try await fetchData(u, maxBytes: maxBytes), encoding: .utf8) ?? ""
    }

    private func fetchData(_ u: String, maxBytes: Int) async throws -> Data {
        guard let url = URL(string: u), Self.isAllowedScriptURL(url) else {
            throw JSError.message("脚本地址必须是公网 HTTPS（不接受 http/局域网地址）")
        }
        return try await LimitedDownloader(maxBytes: maxBytes).download(url)
    }

    /// 脚本来源只许公网 HTTPS：拒 http、localhost、.local 与私网/回环/链路本地
    /// 字面 IP。域名解析到私网（DNS rebinding）不在此校验内，靠 HTTPS 证书兜底，
    /// 属已知边界（无签名源时来源可信度最终由用户二次确认把关）。
    nonisolated static func isAllowedScriptURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host == "localhost" || host.hasSuffix(".local") { return false }
        let parts = host.split(separator: ".")
        if parts.count == 4, parts.allSatisfy({ Int($0) != nil }) {
            let o = parts.compactMap { Int($0) }
            guard o.count == 4, o.allSatisfy({ (0...255).contains($0) }) else { return false }
            if o[0] == 10 || o[0] == 127 || o[0] == 0
                || (o[0] == 172 && (16...31).contains(o[1]))
                || (o[0] == 192 && o[1] == 168)
                || (o[0] == 169 && o[1] == 254)
                || o[0] >= 224 {
                return false
            }
        }
        if host.contains(":") {
            // IPv6 字面地址（URL.host 已去掉方括号）
            if host == "::1" || host.hasPrefix("fe8") || host.hasPrefix("fe9")
                || host.hasPrefix("fea") || host.hasPrefix("feb")
                || host.hasPrefix("fc") || host.hasPrefix("fd") {
                return false
            }
        }
        return true
    }

    static func md5(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 文件级辅助（非 MainActor，供 NWListener 回调使用）

/// 9989 token：每进程随机 32 字节，只经 argv 给 boot.js，不落盘、不进日志。
private let catMsgToken: String = {
    var bytes = [UInt8](repeating: 0, count: 32)
    if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
        // 系统随机源失败时退化为双 UUID（仍不可预测到可被局域网猜中）
        let fallback = UUID().uuidString + UUID().uuidString
        return fallback.replacingOccurrences(of: "-", with: "").lowercased()
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
}()

private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let ab = [UInt8](a.utf8)
    let bb = [UInt8](b.utf8)
    guard ab.count == bb.count else { return false }
    var diff: UInt8 = 0
    for i in ab.indices { diff |= ab[i] ^ bb[i] }
    return diff == 0
}

/// 9989 并发连接上限，防本地慢连接堆积。
private final class ConnGate {
    private let lock = NSLock()
    private var count = 0
    private let max: Int
    init(max: Int) { self.max = max }
    func acquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard count < max else { return false }
        count += 1
        return true
    }
    func release() {
        lock.lock()
        defer { lock.unlock() }
        count = Swift.max(0, count - 1)
    }
}

private let catConnGate = ConnGate(max: 8)

private enum ChunkedResult {
    case incomplete
    case invalid
    case tooLarge
    case done(Data)
}

/// 解 HTTP chunked body（Node 未设 Content-Length 时的形态）。
private func decodeChunkedBody(_ bytes: [UInt8], maxBytes: Int) -> ChunkedResult {
    var pos = 0
    var out = Data()
    while true {
        // 找 chunk-size 行尾 CRLF
        var lineEnd: Int?
        var i = pos
        while i + 1 < bytes.count {
            if bytes[i] == 0x0D, bytes[i + 1] == 0x0A { lineEnd = i; break }
            i += 1
        }
        guard let end = lineEnd else {
            return bytes.count - pos > 64 ? .invalid : .incomplete
        }
        let sizeText = String(bytes: bytes[pos..<end], encoding: .ascii) ?? ""
        let sizeHex = sizeText.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard let size = Int(sizeHex, radix: 16), size >= 0 else { return .invalid }
        let dataStart = end + 2
        if size == 0 {
            // 末尾须有 trailer 结束 CRLF（无 trailer 时即一个空行）
            if bytes.count >= dataStart + 2 {
                return .done(out)
            }
            return .incomplete
        }
        guard out.count + size <= maxBytes else { return .tooLarge }
        guard bytes.count >= dataStart + size + 2 else { return .incomplete }
        guard bytes[dataStart + size] == 0x0D, bytes[dataStart + size + 1] == 0x0A else {
            return .invalid
        }
        out.append(contentsOf: bytes[dataStart..<(dataStart + size)])
        pos = dataStart + size + 2
    }
}

/// 限长下载：流式累计超限即取消（不落盘）、请求超时 30s/总超时 120s、
/// 重定向 ≤3 跳且逐跳只许公网 HTTPS（禁降级到 http/私网）。
private final class LimitedDownloader: NSObject, URLSessionDataDelegate {
    private let maxBytes: Int
    private var data = Data()
    private var redirects = 0
    private var continuation: CheckedContinuation<Data, Error>?
    private var session: URLSession?
    private let lock = NSLock()
    private var finished = false

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
        super.init()
    }

    func download(_ url: URL) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 120
            cfg.waitsForConnectivity = false
            cfg.httpCookieStorage = nil
            cfg.urlCache = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            session = s
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.timeoutInterval = 30
            s.dataTask(with: req).resume()
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let s = session
        session = nil
        lock.unlock()
        s?.invalidateAndCancel()
        cont?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        redirects += 1
        guard redirects <= 3, let url = request.url,
              CatNode.isAllowedScriptURL(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            finish(.failure(JSError.message("HTTP \(http.statusCode)")))
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(maxBytes) {
            finish(.failure(JSError.message("文件超过大小上限（\(maxBytes) 字节）")))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        self.data.append(data)
        if self.data.count > maxBytes {
            finish(.failure(JSError.message("文件超过大小上限（\(maxBytes) 字节）")))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        } else {
            finish(.success(data))
        }
    }
}
