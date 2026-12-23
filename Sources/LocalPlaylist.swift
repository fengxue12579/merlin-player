import Foundation
import Network
import CommonCrypto

// MARK: - 宿主本地清单端点（Stripchat/PUBJAV 高档本地解密长播）
//
// 背景：doppiocdn 高档是 Mouflon 加密寻址，模块本机解密只能下发
// 内存清单快照（约 6 秒窗口、分片约 1 分钟 404），播完即止；长播
// 以前只能靠 sc-proxy Worker 每次重拉清单解密。用户令所有走本地
// 解密，故宿主起 127.0.0.1 本地清单端点：模块照常下发 doppiocdn
// 高档原址，解码层（MemoryPlaylist.materialize）把这类 URL 改写成
// 本地端点地址；播放器每次重拉直播清单都打到本机，端点现拉上游
// 清单、本机 Mouflon 解密+整形后回普通 HLS，滑动窗口自然续上，
// 分片仍直连源站。master 清单同理：变体 URI 逐条改写成本地端点
// 并补 psch/pkey，播放器选档后仍走本机解密。
// 钥匙表：内置兜底（与模块 noworker 版同表）+ 社区表 10 分钟
// TTL 拉取合并，解密失败强刷一次。未真机，关闭 0。

enum MouflonLocal {
    static let keysURL = "https://raw.githubusercontent.com/kesamom/stripchat_mouflon/main/stripchat_mouflon_keys.json"
    static let builtinKeys: [String: String] = [
        "Zokee2OhPh9kugh4": "Quean4cai9boJa5a",
        "Zeechoej4aleeshi": "ubahjae7goPoodi6",
        "Ook7quaiNgiyuhai": "EQueeGh2kaewa3ch",
        "Fq6m2TO2ZeBkRPm9": "xb6di1NF9EFXHUwb",
        "GrRncsoByZmsiT6L": "NigHYyOD9l4rvAEb",
        "1Dzcc6OjP73LKbtI": "Y64UVwX5RrIWnOLp",
        "N2oLovTIXb0o28Uj": "ABE7Sj8jh3oPM2ae",
        "NTK9aqcLmNFMWrpQ": "tOcYOap4Ty1l9Jzb",
        "7uUnbD0jMCB9GH32": "lzCQ6QBTnLpB0zMF",
        "Ohi7eTRBpkAuML0l": "kExe29N2sLFrHGqu",
        "OLzu7QlySkG2fVRn": "CsovScFH9VirSJ4Z",
    ]

    /// doppiocdn 的 .m3u8（master/变体皆然）才走本地端点；
    /// Worker 包裹址 host 不是 doppiocdn，不劫持已填 worker 的线。
    static func isMouflonURL(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("mouflon://") { s = String(s.dropFirst(10)) }
        guard let u = URL(string: s), let host = u.host?.lowercased()
        else { return false }
        let cdn = host.hasSuffix("doppiocdn.com")
            || host.hasSuffix("doppiocdn.org")
            || host.hasSuffix("doppiocdn.net")
        return cdn && u.path.lowercased().hasSuffix(".m3u8")
    }

    static func stripScheme(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("mouflon://") {
            return String(s.dropFirst(10))
        }
        return s
    }

    /// master/清单里的全部 PSCH pkey（保序）。
    static func extractPsch(_ text: String) -> [String] {
        var out: [String] = []
        for line in text.components(separatedBy: "\n") {
            let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.hasPrefix("#EXT-X-MOUFLON:PSCH:v2:") else { continue }
            if let k = s.split(separator: ":").last.map(String.init),
               !k.isEmpty { out.append(k) }
        }
        return out
    }

    static func sha256Bytes(_ s: String) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        let bytes = Array(s.utf8)
        bytes.withUnsafeBufferPointer { buf in
            _ = CC_SHA256(buf.baseAddress, CC_LONG(bytes.count), &digest)
        }
        return digest
    }

    /// 同 Worker decryptMouflonToken：逆序 -> base64 解 ->
    /// 与 SHA256(pdkey) 循环异或，结果须可打印 ASCII。
    static func tokenDecrypt(_ enc: String, hash: [UInt8]) -> String? {
        let rev = String(enc.reversed())
        var b64 = rev.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), !data.isEmpty
        else { return nil }
        var out = ""
        for (i, b) in data.enumerated() {
            let c = b ^ hash[i % 32]
            guard c >= 0x21, c <= 0x7e else { return nil }
            out.append(Character(UnicodeScalar(c)))
        }
        return out.count >= 4 ? out : nil
    }

    static let mouflonRE = try! NSRegularExpression(
        pattern: "_(\\d+)_([^_]+)_(\\d+)")

    /// 同 Worker decodeMouflonPlaylist：全有全无，占位 media.mp4
    /// 行换解密真址，剥全部 MOUFLON 标签。任一环失败回 nil。
    static func decode(_ text: String, pdkey: String) -> String? {
        let hash = sha256Bytes(pdkey)
        var lines = text.components(separatedBy: "\n")
            .map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var jobs: [(idx: Int, uri: String, enc: String)] = []
        for (i, raw) in lines.enumerated() {
            let s = raw.trimmingCharacters(in: .whitespaces)
            guard s.uppercased().hasPrefix("#EXT-X-MOUFLON:URI:") else { continue }
            let uri = String(s.dropFirst("#EXT-X-MOUFLON:URI:".count))
                .trimmingCharacters(in: .whitespaces)
            // 形态同 JS /_(\d+)_([^_]+)_(\d+)/
            guard let m = Self.mouflonRE.firstMatch(
                      in: uri, range: NSRange(uri.startIndex..., in: uri)),
                  let r = Range(m.range(at: 2), in: uri)
            else { return nil }
            let e = String(uri[r])
            guard !e.isEmpty else { return nil }
            jobs.append((i, uri, e))
        }
        guard !jobs.isEmpty else { return nil }
        for job in jobs {
            guard let dec = tokenDecrypt(job.enc, hash: hash) else { return nil }
            let newUri = job.uri.replacingOccurrences(
                of: "_" + job.enc + "_", with: "_" + dec + "_")
            var placed = false
            let end = min(lines.count, job.idx + 7)
            if job.idx + 1 < end {
                for k in (job.idx + 1)..<end where lines[k].contains("media.mp4") {
                    lines[k] = newUri; placed = true; break
                }
            }
            guard placed else { return nil }
        }
        return lines.filter {
            !$0.trimmingCharacters(in: .whitespaces)
                .uppercased().hasPrefix("#EXT-X-MOUFLON")
        }.joined(separator: "\n")
    }

    /// 多钥匙试解（录屏片4）：master 内含一串 PSCH 轮换钥匙，
    /// 模块取首个、Worker/宿主 master 取最后一个已知，media
    /// 清单自带 PSCH 又可能与两者都不同；pkey 对不上时旧版
    /// 单钥匙解码必败回 502、高档整档死。首选钥匙先试，失败
    /// 再逐把试表内其余钥匙：tokenDecrypt 的可打印 ASCII +
    /// 全有全无占位校验足够强，错钥匙不会误解出假分片。
    static func decodeAny(_ text: String, preferredPdkey: String?,
                          keys: [String: String]) -> String? {
        var tried: [String] = []
        if let preferredPdkey, !preferredPdkey.isEmpty {
            tried.append(preferredPdkey)
        }
        for k in keys.keys.sorted() {
            if let v = keys[k], !tried.contains(v) { tried.append(v) }
        }
        guard text.utf8.count <= 2_000_000 else { return nil }
        for pdkey in tried.prefix(64) {
            if let decoded = decode(text, pdkey: pdkey) { return decoded }
        }
        return nil
    }

    static func absolutize(_ uri: String, base: URL) -> String {
        let s = uri.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return s }
        return URL(string: s, relativeTo: base)?.absoluteString ?? s
    }

    /// 整形普通直播清单：取 MSN/MAP/KEY/(EXTINF,分片)，分片与
    /// MAP/KEY 绝对化（本地端点下相对址会解析到 127.0.0.1 必死）。
    /// KEY/DISCONTINUITY/BYTERANGE 必须保留：旧版整段丢弃，
    /// AES 分片无钥匙、字节范围分片错位都直接播不了。
    static func shape(_ text: String, base: URL) -> String? {
        var msn = 0
        var mapLine: String? = nil
        var segs: [(pre: [String], inf: String, url: String)] = []
        var pendingInf: String? = nil
        var pendingPre: [String] = []
        var maxInf = 2.0
        for raw in text.components(separatedBy: "\n") {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty { continue }
            if s.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                msn = Int(s.split(separator: ":").last ?? "0") ?? 0
                continue
            }
            if s.hasPrefix("#EXT-X-MAP:") {
                mapLine = absolutizeURIAttr(s, base: base)
                continue
            }
            if s.hasPrefix("#EXT-X-KEY:")
                || (s.hasPrefix("#EXT-X-DISCONTINUITY")
                    && !s.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE")) {
                pendingPre.append(absolutizeURIAttr(s, base: base))
                continue
            }
            if s.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingPre.append(s)
                continue
            }
            if s.hasPrefix("#EXTINF:") {
                pendingInf = s
                let d = Double(s.dropFirst(8).split(separator: ",").first ?? "0") ?? 0
                if d > maxInf { maxInf = d }
                continue
            }
            if s.hasPrefix("#") { continue }
            if let inf = pendingInf {
                segs.append((pendingPre, inf, absolutize(s, base: base)))
                pendingInf = nil
                pendingPre = []
            }
        }
        guard !segs.isEmpty else { return nil }
        var out = ["#EXTM3U", "#EXT-X-VERSION:6",
                   "#EXT-X-TARGETDURATION:\(Int(ceil(maxInf)))",
                   "#EXT-X-MEDIA-SEQUENCE:\(msn)"]
        if let mapLine { out.append(mapLine) }
        for seg in segs {
            out.append(contentsOf: seg.pre)
            out.append(seg.inf); out.append(seg.url)
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// 标签内 URI="..." 绝对化（MAP/KEY/MEDIA 共用）；无 URI
    /// 属性原样返回。
    static func absolutizeURIAttr(_ line: String, base: URL) -> String {
        guard let r = line.range(of: "URI=\""),
              let end = line[r.upperBound...].firstIndex(of: "\"")
        else { return line }
        let uri = String(line[r.upperBound..<end])
        return String(line[..<r.upperBound])
            + absolutize(uri, base: base) + String(line[end...])
    }

    /// 广告/快照/VOD 整份拒绝（与模块 _isLiveMediaPlaylist 同口径）。
    static func isSnapshotOrAdvert(_ text: String) -> Bool {
        let up = text.uppercased()
        return up.contains("#EXT-X-MOUFLON-ADVERT")
            || up.contains("CPA/V2/")
            || up.contains("#EXT-X-PLAYLIST-TYPE:VOD")
            || up.contains("#EXT-X-PLAYLIST-TYPE: VOD")
            || up.contains("#EXT-X-ENDLIST")
    }

    /// 给变体址补 standard+psch/pkey（已带不重复补）。
    static func withPsch(_ url: String, pkey: String) -> String {
        var u = url
        if u.contains("playlistType=") {
            u = u.replacingOccurrences(
                of: "playlistType=lowLatency", with: "playlistType=standard")
        } else {
            u += (u.contains("?") ? "&" : "?") + "playlistType=standard"
        }
        if !u.contains("psch="), !pkey.isEmpty {
            u += "&psch=v2&pkey=" + pkey
        }
        return u
    }
}

final class LocalPlaylistServer {
    static let shared = LocalPlaylistServer()
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var registry: [String: (upstream: String, expiry: Date)] = [:]
    private var byUpstream: [String: String] = [:]
    private var keys: [String: String] = MouflonLocal.builtinKeys
    private var keysFetchedAt: Date? = nil
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        return URLSession(configuration: cfg)
    }()

    /// 解码层改写入口：doppiocdn 清单址 -> 本地端点址；
    /// 端点起不来回原址（直连档兜底还在，不编造）。
    func rewriteIfNeeded(_ raw: String) -> String {
        guard MouflonLocal.isMouflonURL(raw) else { return raw }
        let upstream = MouflonLocal.stripScheme(raw)
        return register(upstream: upstream) ?? raw
    }

    func register(upstream: String) -> String? {
        lock.lock()
        if let token = byUpstream[upstream], registry[token] != nil, port > 0 {
            if var e = registry[token] { e.expiry = Date().addingTimeInterval(2 * 3600); registry[token] = e }
            let p = port
            lock.unlock()
            return "http://127.0.0.1:\(p)/mouflon/\(token).m3u8"
        }
        lock.unlock()
        guard ensureStarted() else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let token = byUpstream[upstream], port > 0 {
            return "http://127.0.0.1:\(port)/mouflon/\(token).m3u8"
        }
        // 注册表封顶：过期与超量先清，防长播换房无限涨
        let now = Date()
        registry = registry.filter { $0.value.expiry > now }
        if registry.count >= 64 {
            for (t, _) in registry.sorted(by: { $0.value.expiry < $1.value.expiry })
                .prefix(registry.count - 63) { registry.removeValue(forKey: t) }
        }
        byUpstream = byUpstream.filter { registry[$0.value] != nil }
        let token = UUID().uuidString.lowercased()
        registry[token] = (upstream, now.addingTimeInterval(2 * 3600))
        byUpstream[upstream] = token
        guard port > 0 else { return nil }
        return "http://127.0.0.1:\(port)/mouflon/\(token).m3u8"
    }

    private func ensureStarted() -> Bool {
        lock.lock()
        if port > 0 { lock.unlock(); return true }
        if listener != nil { lock.unlock(); return waitPort() }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint =
            NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: params) else {
            lock.unlock(); return false
        }
        listener = l
        lock.unlock()
        l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                self.lock.lock()
                self.port = l.port?.rawValue ?? 0
                self.lock.unlock()
            }
        }
        l.start(queue: .global(qos: .userInitiated))
        return waitPort()
    }

    private func waitPort() -> Bool {
        // 首次注册同步等端口就绪（通常毫秒级），封顶 1.5 秒
        if Thread.isMainThread { return false }
        let cap = 150
        for _ in 0..<cap {
            lock.lock(); let p = port; lock.unlock()
            if p > 0 { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
            [weak self] data, _, _, _ in
            guard let self, let data,
                  let req = String(data: data, encoding: .utf8),
                  let first = req.components(separatedBy: "\r\n").first
            else { conn.cancel(); return }
            let parts = first.split(separator: " ")
            guard parts.count >= 2 else { conn.cancel(); return }
            let isHead = parts[0] == "HEAD"
            let path = String(parts[1])
            // 本地清单址/<token>.m3u8（播放器可能带 query 探活，
            // 旧版 token 含 ?... 注册表必 miss 回 404）
            let cleanPath = path.split(separator: "?").first
                .map(String.init) ?? path
            let token = cleanPath.split(separator: "/").last
                .map { $0.replacingOccurrences(of: ".m3u8", with: "") } ?? ""
            self.lock.lock()
            let entry = self.registry[token]
            if entry != nil {
                if var e = self.registry[token] {
                    e.expiry = Date().addingTimeInterval(2 * 3600)
                    self.registry[token] = e
                }
            }
            self.lock.unlock()
            guard let upstream = entry?.upstream,
                  let url = URL(string: upstream) else {
                self.send(conn, status: "404 Not Found", body: Data())
                return
            }
            self.serve(conn, upstream: url, isHead: isHead)
        }
    }

    private func serve(_ conn: NWConnection, upstream: URL, isHead: Bool) {
        var req = URLRequest(url: upstream)
        req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            + "AppleWebKit/537.36 (KHTML, like Gecko) "
            + "Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        req.setValue("https://stripchat.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://stripchat.com", forHTTPHeaderField: "Origin")
        session.dataTask(with: req) { [weak self] data, resp, _ in
            guard let self else { conn.cancel(); return }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let data,
                  let text = String(data: data, encoding: .utf8),
                  text.contains("#EXTM3U") else {
                NSLog("[LocalPlaylist] 上游清单失败 status=%d %@",
                      status, upstream.absoluteString)
                self.send(conn, status: "502 Bad Gateway", body: Data())
                return
            }
            self.process(conn, text: text, upstream: upstream,
                         isHead: isHead, retried: false)
        }.resume()
    }

    private func process(_ conn: NWConnection, text: String,
                         upstream: URL, isHead: Bool, retried: Bool) {
        if MouflonLocal.isSnapshotOrAdvert(text) {
            NSLog("[LocalPlaylist] 广告/快照清单拒绝 %@",
                  upstream.absoluteString)
            send(conn, status: "502 Bad Gateway", body: Data())
            return
        }
        // master：变体逐条改写本地端点并补 psch/pkey
        if text.contains("#EXT-X-STREAM-INF") {
            let pkeys = MouflonLocal.extractPsch(text)
            lock.lock(); let known = keys; lock.unlock()
            let pkey = pkeys.last(where: { known[$0] != nil }) ?? pkeys.last ?? ""
            var out: [String] = []
            for raw in text.components(separatedBy: "\n") {
                let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.hasPrefix("#EXT-X-MOUFLON") { continue }
                // 音轨/字幕/I-frame 的 URI="..." 同样改写：旧版
                // 原样透传，相对址解析到 127.0.0.1 必 404，
                // doppiocdn 址不经端点解密也播不了
                if s.hasPrefix("#EXT-X-MEDIA:")
                    || s.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                    if let r = s.range(of: "URI=\""),
                       let end = s[r.upperBound...].firstIndex(of: "\"") {
                        let abs = MouflonLocal.absolutize(
                            String(s[r.upperBound..<end]), base: upstream)
                        let rewritten = MouflonLocal.isMouflonURL(abs)
                            ? (register(upstream: MouflonLocal.withPsch(
                                abs, pkey: pkey)) ?? abs)
                            : abs
                        out.append(String(s[..<r.upperBound]) + rewritten
                            + String(s[end...]))
                    } else { out.append(raw) }
                    continue
                }
                if !s.isEmpty, !s.hasPrefix("#") {
                    let abs = MouflonLocal.absolutize(s, base: upstream)
                    if MouflonLocal.isMouflonURL(abs) {
                        let withKey = MouflonLocal.withPsch(abs, pkey: pkey)
                        out.append(register(upstream: withKey) ?? abs)
                    } else { out.append(abs) }
                } else { out.append(raw) }
            }
            send(conn, status: "200 OK",
                 body: Data(out.joined(separator: "\n").utf8),
                 isHead: isHead)
            return
        }
        // media：Mouflon 解密+整形；明文整形绝对化
        if text.uppercased().contains("#EXT-X-MOUFLON:URI:") {
            lock.lock(); let known = keys; lock.unlock()
            var pkeys = MouflonLocal.extractPsch(text)
            if pkeys.isEmpty,
               let q = URLComponents(url: upstream, resolvingAgainstBaseURL: false)?
                   .queryItems?.first(where: { $0.name == "pkey" })?.value {
                pkeys = [q]
            }
            let pkey = pkeys.last(where: { known[$0] != nil }) ?? ""
            // pkey 对不上（模块取首个 PSCH、media 自带另一把）
            // 时多钥匙试解，不单钥匙必败回 502 杀高档
            if let decoded = MouflonLocal.decodeAny(
                   text, preferredPdkey: known[pkey], keys: known),
               let shaped = MouflonLocal.shape(decoded, base: upstream) {
                send(conn, status: "200 OK", body: Data(shaped.utf8),
                     isHead: isHead)
                return
            }
            if !retried {
                refreshKeys { [weak self] in
                    self?.process(conn, text: text, upstream: upstream,
                                  isHead: isHead, retried: true)
                }
                return
            }
            NSLog("[LocalPlaylist] Mouflon 解密失败 pkey=%@ %@",
                  pkey, upstream.absoluteString)
            send(conn, status: "502 Bad Gateway", body: Data())
            return
        }
        if let shaped = MouflonLocal.shape(text, base: upstream) {
            send(conn, status: "200 OK", body: Data(shaped.utf8),
                 isHead: isHead)
        } else {
            send(conn, status: "502 Bad Gateway", body: Data())
        }
    }

    private func refreshKeys(done: @escaping () -> Void) {
        lock.lock()
        let fresh = keysFetchedAt.map { Date().timeIntervalSince($0) < 600 }
            ?? false
        lock.unlock()
        if fresh { done(); return }
        guard let url = URL(string: MouflonLocal.keysURL) else { done(); return }
        session.dataTask(with: url) { [weak self] data, _, _ in
            if let self, let data,
               let map = try? JSONDecoder().decode(
                   [String: String].self, from: data), !map.isEmpty {
                self.lock.lock()
                for (k, v) in map where self.keys.count < 64 || self.keys[k] != nil {
                    self.keys[k] = v
                }
                self.keysFetchedAt = Date()
                self.lock.unlock()
            }
            done()
        }.resume()
    }

    private func send(_ conn: NWConnection, status: String,
                      body: Data, isHead: Bool = false) {
        let head = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: application/vnd.apple.mpegurl\r\n"
            + "Cache-Control: no-store\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        if !isHead { payload.append(body) }
        conn.send(content: payload,
                  completion: .contentProcessed { _ in conn.cancel() })
    }
}
