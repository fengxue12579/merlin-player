import Foundation

struct EmbyServer: Codable, Identifiable, Hashable {
    var id: String          // baseURL + userId
    var name: String
    var baseURL: String
    var userId: String
    var token: String
    var username: String
}

struct EmbyItem: Codable, Identifiable, Hashable {
    var Id: String
    var Name: String
    var type: String?
    enum CodingKeys: String, CodingKey { case Id, Name, type = "Type", ProductionYear, Overview, ImageTags, BackdropImageTags, SeriesName, IndexNumber, ParentIndexNumber, SeriesId, CommunityRating, UserData, RunTimeTicks }
    var ProductionYear: Int?
    var Overview: String?
    var ImageTags: [String: String]?
    var BackdropImageTags: [String]?
    var SeriesName: String?
    var IndexNumber: Int?
    var ParentIndexNumber: Int?
    var SeriesId: String?
    // Emby 社区评分（TMDB/IMDb 刮削分）；UserData 带服务端收藏态
    var CommunityRating: Double?
    var UserData: EmbyUserData?
    var RunTimeTicks: Int64?
    var id: String { Id }
    /// 服务端续播位置（秒）；已播完不续播
    var serverResumeSeconds: Double {
        guard UserData?.Played != true,
              let ticks = UserData?.PlaybackPositionTicks, ticks > 0 else { return 0 }
        return Double(ticks) / 10_000_000
    }
    var runtimeSeconds: Double {
        guard let ticks = RunTimeTicks, ticks > 0 else { return 0 }
        return Double(ticks) / 10_000_000
    }
}

struct EmbyUserData: Codable, Hashable {
    var IsFavorite: Bool?
    // 服务端续播（旧版只解收藏，位置解码即丢，换设备/清本机后从头播）
    var PlaybackPositionTicks: Int64?
    var PlayedPercentage: Double?
    var Played: Bool?
    var LastPlayedDate: String?
}

struct EmbyItemsResponse: Codable {
    var Items: [EmbyItem]
    var TotalRecordCount: Int?
}

/// Emby 多版本（MediaSources 一项）：同集多清晰度版本全列择优用
struct EmbyMediaSource: Identifiable {
    var id: String
    var name: String
    var container: String
    var width: Int?
    var height: Int?
    var bitrate: Int?
    var size: Int64?
    // 服务端流内 HDR 标记（MediaStreams.VideoRange/ColorTransfer）：
    // 旧版不解码，HDR 只靠文件名猜，Emby 文件名无 HDR 字样即漏判
    // （真机多片特别亮）。VideoRange 常见 HDR10/HDR10Plus/HLG/
    // DolbyVision/SDR；ColorTransfer 常见 smpte2084/arib-std-b67/bt709。
    var videoRange: String = ""
    var colorTransfer: String = ""
    var isDolbyVision: Bool {
        // 自审P0：只看VideoRange单字段漏判——老服务端VideoRange由
        // ColorTransfer派生只回HDR/SDR，杜比在ExtendedVideoType/
        // SubType(DoviProfile81)里。videoRange字段现合并三者+DisplayTitle。
        let vr = videoRange.lowercased()
        return vr.contains("dolby") || vr.contains("dovi")
    }
    var isHDR10: Bool {
        if isDolbyVision { return false }
        let vr = videoRange.lowercased(), ct = colorTransfer.lowercased()
        return vr.contains("hdr") || vr.contains("hlg")
            || ct.contains("smpte2084") || ct.contains("2084")
            || ct.contains("arib") || ct.contains("hlg")
    }
    var formatTag: String {
        if isDolbyVision { return "杜比视界" }
        if isHDR10 { return "HDR" }
        return ""
    }
    // 画质标文本：文件名优先，无名用分辨率+容器；带高度数字供分桶
    var label: String {
        if !name.isEmpty { return name }
        var parts: [String] = []
        if let height { parts.append("\(height)p") }
        if !container.isEmpty { parts.append(container.uppercased()) }
        return parts.isEmpty ? "默认版本" : parts.joined(separator: " · ")
    }
    var bucketText: String {
        label + " " + (width.map(String.init) ?? "") + "x"
            + (height.map(String.init) ?? "") + " " + container
            + (formatTag.isEmpty ? "" : " " + formatTag)
    }
    /// 选档单一真源：有真实宽高按宽高判档（3840×1608 是 4K、文件名写
    /// 4K 实 1920×1080 是 1080P），无宽高才回退标签。排序/Tab/筛选/
    /// 卡面/切集同档策略共用此 rank，不再各认一套。
    var qualityRank: Int {
        let w = width ?? 0, h = height ?? 0
        if w > 0 || h > 0 {
            if w >= 3840 || h >= 2160 { return 0 }
            if w >= 1920 || h >= 1080 { return 1 }
            if w >= 1280 || h >= 720 { return 2 }
            return 3
        }
        return QualityBucket.rank(QualityBucket.bucket(bucketText))
    }
    var qualityBucket: String {
        QualityBucket.order[min(max(qualityRank, 0), QualityBucket.order.count - 1)]
    }
    /// 卡面真实规格：宽×高 · 码率 · 大小 · 容器，无字段不编造
    var detailText: String {
        var parts: [String] = [qualityBucket]
        if let width, let height, width > 0, height > 0 {
            parts.append("\(width)×\(height)")
        }
        if let bitrate, bitrate > 0 {
            parts.append(String(format: "%.1f Mbps", Double(bitrate) / 1_000_000))
        }
        if let size, size > 0 {
            parts.append(String(format: "%.2f GB", Double(size) / 1_000_000_000))
        }
        if !container.isEmpty { parts.append(container.uppercased()) }
        if !formatTag.isEmpty { parts.append(formatTag) }
        return parts.joined(separator: " · ")
    }
}

/// 取流结果：URL 之外带回会话/版本/选中候选，宿主回写对账与诊断用
struct EmbyPlayback {
    var url: String
    var playSessionId: String
    var mediaSourceId: String
    var candidateLabel: String
    var probeStatus: Int
    // 选中版本流内 HDR 标记（MediaStreams.VideoRange/ColorTransfer）：
    // 随取流透传宿主路由——杜比回 Aether、HDR10 进 FS 转 SDR。
    // 旧版只解码进资源卡徽标、未接播放路由，Emby 杜比源仍进 FS
    // （免费版杜比 P5 不支持，监工 FAIL）。
    var isDolbyVision = false
    var isHDR10 = false
    // PlayMethod 真值（R5）：转码候选=Transcode、static 直链=DirectPlay、
    // DirectStreamUrl=DirectStream；旧版回写恒报 DirectStream 与实际不符
    var playMethod: String {
        if candidateLabel.contains("Transcoding") { return "Transcode" }
        if candidateLabel.hasPrefix("stream") { return "DirectPlay" }
        return "DirectStream"
    }
}

final class EmbyClient {
    let server: EmbyServer
    init(server: EmbyServer) { self.server = server }

    /// DeviceId 首生成持久化（P1-4）：旧版写死 merlin-player，所有设备在
    /// Emby 后台是同一台，Sessions 上报互相覆盖。
    static let deviceId: String = {
        let key = "emby.deviceId"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let fresh = "merlin-" + UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }()

    enum PlaybackEvent { case started, progress, stopped }
    /// 播放进度回写（P1-4）：Sessions/Playing[/Progress|/Stopped]，
    /// PositionTicks=秒×10^7。失败静默（回写不许打断播放），本机进度照常存。
    func reportPlayback(itemId: String, positionSeconds: Double,
                        isPaused: Bool, event: PlaybackEvent,
                        playSessionId: String? = nil, mediaSourceId: String? = nil,
                        playMethod: String = "DirectStream") {
        guard !itemId.isEmpty, !server.token.isEmpty else { return }
        let path: String
        switch event {
        case .started: path = "/Sessions/Playing"
        case .progress: path = "/Sessions/Playing/Progress"
        case .stopped: path = "/Sessions/Playing/Stopped"
        }
        // 位置非有限/异常大时 Int64 转换直接 trap 崩溃（直播 inf 时长形态）：
        // NaN 归 0，上限钳到 ticks 不溢出 Int64
        let safeSeconds = positionSeconds.isFinite
            ? min(max(0, positionSeconds), 900_000_000_000) : 0
        var body: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": Int64(safeSeconds * 10_000_000),
            "IsPaused": isPaused,
            "PlayMethod": playMethod,
            "CanSeek": true,
        ]
        // 与取流会话对账：旧版不带，服务端可能忽略回写（未证实，带上无害）
        if let playSessionId, !playSessionId.isEmpty { body["PlaySessionId"] = playSessionId }
        if let mediaSourceId, !mediaSourceId.isEmpty { body["MediaSourceId"] = mediaSourceId }
        Task { _ = try? await request(path, method: "POST", body: body) }
    }

    /// 存量服务器 baseURL 可能带尾斜杠，拼路径会出双斜杠（部分反代直接 404），统一剥掉
    var normalizedBase: String {
        var b = server.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        guard let url = URL(string: normalizedBase + path) else { throw JSError.message("地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        req.setValue("MediaBrowser Client=\"MerlinPlayer\", Device=\"iPhone\", DeviceId=\"\(Self.deviceId)\", Version=\"\(appVersion)\"", forHTTPHeaderField: "X-Emby-Authorization")
        if !server.token.isEmpty {
            req.setValue(server.token, forHTTPHeaderField: "X-Emby-Token")
        }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("Emby 请求失败 HTTP \(http.statusCode)")
        }
        return data
    }

    static func login(baseURL: String, username: String, password: String) async throws -> EmbyServer {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        // scheme 判据须完整且不分大小写：旧 hasPrefix("http") 让
        // "httpxyz" 主机误判已带 scheme、"HTTP://host" 反被再拼一层
        let lowerBase = base.lowercased()
        if !lowerBase.hasPrefix("http://") && !lowerBase.hasPrefix("https://") {
            base = "http://" + base
        }
        guard let host = URL(string: base)?.host, !host.isEmpty else {
            throw JSError.message("地址无效")
        }
        let probe = EmbyServer(id: "", name: "", baseURL: base, userId: "", token: "", username: username)
        let client = EmbyClient(server: probe)
        let data = try await client.request("/Users/AuthenticateByName", method: "POST",
                                            body: ["Username": username, "Pw": password])
        struct Auth: Codable {
            var AccessToken: String
            var User: U
            var ServerId: String?
            struct U: Codable { var Id: String; var Name: String }
        }
        let auth = try JSONDecoder().decode(Auth.self, from: data)
        var name = URL(string: base)?.host ?? "Emby"
        if let infoData = try? await EmbyClient(server: EmbyServer(
            id: "", name: "", baseURL: base, userId: auth.User.Id,
            token: auth.AccessToken, username: username)).request("/System/Info"),
           let obj = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
           let serverName = obj["ServerName"] as? String, !serverName.isEmpty {
            name = serverName
        }
        return EmbyServer(id: base + "|" + auth.User.Id, name: name, baseURL: base,
                          userId: auth.User.Id, token: auth.AccessToken, username: username)
    }

    func views() async throws -> [EmbyItem] {
        let data = try await request("/Users/\(enc(server.userId))/Views")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func items(parentId: String, startIndex: Int = 0, limit: Int = 60) async throws -> [EmbyItem] {
        let path = "/Users/\(enc(server.userId))/Items?ParentId=\(enc(parentId))&StartIndex=\(startIndex)&Limit=\(limit)"
            + "&Recursive=true&IncludeItemTypes=Movie,Series,Video&Fields=Overview,ProductionYear,CommunityRating"
            + "&SortBy=DateCreated&SortOrder=Descending"
        let data = try await request(path)
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func seasons(seriesId: String) async throws -> [EmbyItem] {
        let data = try await request("/Shows/\(enc(seriesId))/Seasons?userId=\(enc(server.userId))")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func episodes(seriesId: String, seasonId: String) async throws -> [EmbyItem] {
        let data = try await request("/Shows/\(enc(seriesId))/Episodes?userId=\(enc(server.userId))&seasonId=\(enc(seasonId))&Fields=Overview,UserData,SeriesId,ParentIndexNumber,IndexNumber,RunTimeTicks")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func imageURL(item: EmbyItem, type: String = "Primary", maxWidth: Int = 400) -> String? {
        if type == "Backdrop" {
            guard let tag = item.BackdropImageTags?.first else { return nil }
            return "\(normalizedBase)/Items/\(enc(item.Id))/Images/Backdrop/0?maxWidth=\(max(900, maxWidth))&tag=\(enc(tag))"
        }
        guard let tag = item.ImageTags?["Primary"] else { return nil }
        return "\(normalizedBase)/Items/\(enc(item.Id))/Images/Primary?maxWidth=\(maxWidth)&tag=\(enc(tag))"
    }

    func resume(startIndex: Int = 0, limit: Int = 20) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(enc(server.userId))/Items/Resume?StartIndex=\(startIndex)&Limit=\(limit)&Fields=Overview,ProductionYear,CommunityRating,UserData,SeriesId,ParentIndexNumber,IndexNumber,RunTimeTicks")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    func latest(limit: Int = 20) async throws -> [EmbyItem] {
        // Latest 接口无 StartIndex，续拉靠加大 Limit 取全量前缀再去重
        let data = try await request("/Users/\(enc(server.userId))/Items/Latest?Limit=\(limit)&Fields=Overview,ProductionYear,CommunityRating")
        return try JSONDecoder().decode([EmbyItem].self, from: data)
    }
    func byTmdbId(_ tmdbId: Int) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(enc(server.userId))/Items?AnyProviderIdEquals=tmdb.\(tmdbId)&Recursive=true&IncludeItemTypes=Movie,Series&Limit=20&Fields=Overview,ProductionYear,CommunityRating,ProviderIds")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    func search(_ keyword: String) async throws -> [EmbyItem] {
        // urlQueryAllowed 不编码 & = +，关键词带 & 会把 SearchTerm 截断拆参
        let q = enc(keyword)
        let data = try await request("/Users/\(enc(server.userId))/Items?SearchTerm=\(q)&Recursive=true&IncludeItemTypes=Movie,Series&Limit=60&Fields=Overview,ProductionYear,CommunityRating")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    /// 服务端收藏开关：POST 加入 / DELETE 移除（Emby FavoriteItems 接口），
    /// 与本地待看同步，Emby 首页「收藏」分区才认
    func setFavorite(itemId: String, favorite: Bool) async throws {
        _ = try await request("/Users/\(enc(server.userId))/FavoriteItems/\(enc(itemId))",
                              method: favorite ? "POST" : "DELETE")
    }
    func favorites(startIndex: Int = 0, limit: Int = 60) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(enc(server.userId))/Items?Filters=IsFavorite&Recursive=true&IncludeItemTypes=Movie,Series&StartIndex=\(startIndex)&Limit=\(limit)&Fields=Overview,ProductionYear,CommunityRating")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    /// 播放请求头：api_key 已在 URL，头再带 X-Emby-Token 双保险（重定向/反代丢 query 时仍鉴权）
    var playbackHeaders: [String: String] {
        ["X-Emby-Token": server.token,
         "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"]
    }
    /// 路径段/查询值编码：Id、token 含特殊字符时不编码会拼出坏 URL（源站 404）
    private func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// 诊断形态：只留路径 + 查询参数名，不带 token/参数值，可安全上屏截图
    static func diagnosticForm(_ urlString: String) -> String {
        guard let c = URLComponents(string: urlString) else { return "无法解析的URL" }
        let keys = (c.queryItems ?? []).map { $0.name }.joined(separator: "&")
        return keys.isEmpty ? c.path : c.path + "?" + keys
    }

    /// 相对地址绝对化。真机 404 嫌疑形态逐个堵：
    /// ① base 带路径前缀（如 https://host/emby）且 DirectStreamUrl 已带 /emby 前缀，
    ///    旧版直拼成 /emby/emby/Videos/... 必 404——已带前缀只补 origin；
    /// ② DirectStreamUrl/TranscodingUrl 未带 api_key 时补上，已带不重复拼；
    /// ③ 协议相对 //host、相对无前导斜杠、空格未编码。
    private func absolutize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "%20")
        let base = normalizedBase
        if s.hasPrefix("//") {
            let scheme = URLComponents(string: base)?.scheme ?? "http"
            s = scheme + ":" + s
        } else if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            let rel = s.hasPrefix("/") ? s : "/" + s
            if let c = URLComponents(string: base), let host = c.host {
                var origin = (c.scheme ?? "http") + "://" + host
                if let port = c.port { origin += ":\(port)" }
                let basePath = c.path.hasSuffix("/") ? String(c.path.dropLast()) : c.path
                let relPath = rel.split(separator: "?").first.map(String.init) ?? rel
                if !basePath.isEmpty && (relPath == basePath || relPath.hasPrefix(basePath + "/")) {
                    s = origin + rel
                } else {
                    s = base + rel
                }
            } else {
                s = base + rel
            }
        }
        // api_key 只给同 origin 追加：DirectStreamUrl 若是第三方签名 URL，
        // 无条件追加参数可能破签（未证实嫌疑，堵法无害）
        let sameOrigin: Bool = {
            guard let a = URLComponents(string: s), let b = URLComponents(string: base),
                  let ah = a.host?.lowercased(), let bh = b.host?.lowercased() else { return false }
            func port(_ c: URLComponents) -> Int {
                c.port ?? ((c.scheme?.lowercased() == "https") ? 443 : 80)
            }
            // scheme 也须一致：https 基址的 token 不许降级拼到同 host 的 http 链
            return ah == bh && port(a) == port(b)
                && a.scheme?.lowercased() == b.scheme?.lowercased()
        }()
        // api_key 须拼在 #fragment 之前（拼到 fragment 里不随请求发出，
        // 鉴权形同没带）；是否已带也只看 fragment 之前的部分
        let head = s.split(separator: "#", maxSplits: 1).first.map(String.init) ?? s
        if sameOrigin, !server.token.isEmpty, !head.lowercased().contains("api_key=") {
            let pair = "api_key=" + enc(server.token)
            if let hash = s.firstIndex(of: "#") {
                s = String(s[..<hash]) + (head.contains("?") ? "&" : "?") + pair + String(s[hash...])
            } else {
                s += (s.contains("?") ? "&" : "?") + pair
            }
        }
        return s
    }

    /// 候选探活：Range bytes=0-0 拿到响应头即取消，不下整片。
    /// 返回 HTTP 状态码，网络错误/超时回 -1（探活失败不等于地址坏）。
    private func probeStatus(_ urlString: String, useRange: Bool = true) async -> Int {
        guard let url = URL(string: urlString) else { return -2 }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        if useRange { req.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
        for (k, v) in playbackHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let delegate = EmbyProbeDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // 调用方取消（切集/退页）须真停探活：旧版无取消处理，
        // 6 路并行探活在后台跑满 8s 超时才收尾
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                delegate.continuation = cont
                if Task.isCancelled { delegate.finish(-1); return }
                let task = session.dataTask(with: req)
                delegate.attach(task: task)
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    /// 兜底直链（PlaybackInfo 失败时）：官方文档 stream 必带 MediaSourceId+PlaySessionId，
    /// 不走 MediaSource API 时 PlaySessionId 随机生成、MediaSourceId 常用 itemId（dev.emby.media 实锤）。
    /// 旧版两参全缺、无容器后缀，双内核都播不了（1.1.18 真机）。
    func streamURL(itemId: String) -> String {
        let ps = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return "\(normalizedBase)/Videos/\(enc(itemId))/stream?static=true&MediaSourceId=\(enc(itemId))&PlaySessionId=\(ps)&api_key=\(enc(server.token))"
    }
    /// 正规取流：POST PlaybackInfo 拿 MediaSources，组候选链逐个探活取首个可用：
    /// DirectStreamUrl → stream.{Container} → stream（无后缀）→ TranscodingUrl。
    /// 真机曾单候选源站 404 已供 0 字节（1.1.19），单点形态错就全灭，故探活择优；
    /// 全 404 抛诊断（路径形态+状态码，不带 token）供截图定点。
    private func playbackInfo(itemId: String) async throws -> (sources: [[String: Any]], playSession: String) {
        let profile: [String: Any] = ["Name": "MerlinPlayer", "MaxStreamingBitrate": 120_000_000,
            "DirectPlayProfiles": [["Container": "mp4,mkv,mov,ts,m2ts,avi,wmv,flv,webm", "Type": "Video"]],
            "TranscodingProfiles": [["Container": "ts", "Type": "Video", "Protocol": "hls",
                                     "VideoCodec": "h264,hevc", "AudioCodec": "aac,ac3,eac3,mp3"]]]
        let body: [String: Any] = ["UserId": server.userId, "DeviceProfile": profile,
                                   "EnableDirectPlay": true, "EnableDirectStream": true,
                                   "EnableTranscoding": true, "AllowVideoStreamCopy": true,
                                   "AllowAudioStreamCopy": true]
        let data = try await request("/Items/\(enc(itemId))/PlaybackInfo?UserId=\(enc(server.userId))",
                                     method: "POST", body: body)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sources = obj["MediaSources"] as? [[String: Any]], !sources.isEmpty else {
            throw JSError.message("Emby PlaybackInfo 无 MediaSources")
        }
        let playSession = (obj["PlaySessionId"] as? String) ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return (sources, playSession)
    }
    /// 版本变体单一构造（自审P0）：主视频轨按IsDefault->最大面积选
    /// （首流可能是封面图轨/杜比EL轨在后，宽高与标记全漏）；HDR标记
    /// 合并全部视频流的VideoRange/ExtendedVideoType/SubType/DisplayTitle，
    /// 任一流带杜比即判杜比，不把杜比当HDR10送FS。
    private func mediaSourceVariant(_ src: [String: Any], itemId: String) -> EmbyMediaSource {
        let streams = src["MediaStreams"] as? [[String: Any]] ?? []
        let videos = streams.filter { ($0["Type"] as? String) == "Video" }
        let video = videos.first { ($0["IsDefault"] as? Bool) == true }
            ?? videos.max {
                (($0["Width"] as? Int) ?? 0) * (($0["Height"] as? Int) ?? 0)
                    < (($1["Width"] as? Int) ?? 0) * (($1["Height"] as? Int) ?? 0)
            }
        let ranges = videos.flatMap { v in
            ["VideoRange", "VideoRangeType", "ExtendedVideoType", "ExtendedVideoSubType", "DisplayTitle"]
                .compactMap { v[$0] as? String }
        }.joined(separator: " ")
        let transfers = videos.compactMap { $0["ColorTransfer"] as? String }
            .joined(separator: " ")
        return EmbyMediaSource(
            id: (src["Id"] as? String) ?? itemId,
            name: (src["Name"] as? String) ?? "",
            container: (src["Container"] as? String) ?? "",
            width: video?["Width"] as? Int,
            height: video?["Height"] as? Int,
            bitrate: (src["Bitrate"] as? Int) ?? (video?["BitRate"] as? Int),
            size: (src["Size"] as? NSNumber)?.int64Value,
            videoRange: ranges,
            colorTransfer: transfers)
    }
    /// 同集多版本全列（详情资源区择优三用）：去重只去同 Id 完全相同版本
    func mediaSources(itemId: String) async throws -> [EmbyMediaSource] {
        let (sources, _) = try await playbackInfo(itemId: itemId)
        var seen = Set<String>()
        return sources.compactMap { src -> EmbyMediaSource? in
            let id = (src["Id"] as? String) ?? itemId
            guard seen.insert(id).inserted else { return nil }
            return mediaSourceVariant(src, itemId: itemId)
        }
    }
    /// preferredRank：切集/下一集/预载带首集选定档位（qualityRank 单一真源），
    /// 同档择优（格式杜比>HDR、码率/大小），无同档取最接近的低档、再高档；
    /// 未指定且无偏好时按画质优先选最高档，不再选首个 SupportsDirectStream
    /// （旧版首集 4K、切集丢版本掉档）。
    func playbackURL(itemId: String, mediaSourceId: String? = nil,
                     preferredRank: Int? = nil) async throws -> EmbyPlayback {
        let (sources, playSession) = try await playbackInfo(itemId: itemId)
        func sourceVariant(_ s: [String: Any]) -> EmbyMediaSource {
            mediaSourceVariant(s, itemId: itemId)
        }
        let ranked = sources.enumerated().sorted { a, b in
            let va = sourceVariant(a.element), vb = sourceVariant(b.element)
            if let preferredRank {
                // 同档最先；无同档：低档（rank 大）近者先于高档，保用户选档不擅自升
                func distance(_ r: Int) -> Int {
                    r == preferredRank ? 0 : (r > preferredRank ? r - preferredRank : 10 + (preferredRank - r))
                }
                let da = distance(va.qualityRank), db = distance(vb.qualityRank)
                if da != db { return da < db }
            } else if va.qualityRank != vb.qualityRank {
                return va.qualityRank < vb.qualityRank
            }
            let fa = QualityBucket.formatRank(va.bucketText)
            let fb = QualityBucket.formatRank(vb.bucketText)
            if fa != fb { return fa < fb }
            let ba = va.bitrate ?? 0, bb = vb.bitrate ?? 0
            if ba > 0, bb > 0, ba != bb { return ba > bb }
            let sa = va.size ?? 0, sb = vb.size ?? 0
            if sa > 0, sb > 0, sa != sb { return sa > sb }
            let directA = (a.element["SupportsDirectStream"] as? Bool) == true
                || (a.element["SupportsDirectPlay"] as? Bool) == true
            let directB = (b.element["SupportsDirectStream"] as? Bool) == true
                || (b.element["SupportsDirectPlay"] as? Bool) == true
            if directA != directB { return directA }
            return a.offset < b.offset
        }.map(\.element)
        // 指定版本（详情资源卡点选）优先；否则同档/最高画质择优
        // 指定版本匹配：源 Id 缺失时 mediaSources 以 itemId 兜底作 id，
        // 此处须同口径认首个无 Id 源，否则点选版本被静默换成 ranked[0]
        let src = sources.first { ($0["Id"] as? String) == mediaSourceId }
            ?? (mediaSourceId == itemId
                ? sources.first { ($0["Id"] as? String) == nil } : nil)
            ?? ranked[0]
        let srcVariant = sourceVariant(src)
        let msId = (src["Id"] as? String) ?? itemId
        // Container 可能是逗号列表（如 "mkv,mp4"）/大写/带点，拼 stream.mkv,mp4 必坏：
        // 取首段、小写、只留字母数字；strm 是指针文件不是媒体容器，后缀必 404，按无后缀处理
        var container = (((src["Container"] as? String) ?? "")
            .split(whereSeparator: { ",;| ".contains($0) }).first.map(String.init) ?? "")
            .lowercased().filter { $0.isLetter || $0.isNumber }
        container = ["mpegts": "ts", "matroska": "mkv", "quicktime": "mov", "strm": ""][container] ?? container
        let supportsDirect = (src["SupportsDirectStream"] as? Bool) == true
            || (src["SupportsDirectPlay"] as? Bool) == true
        func constructed(ext: String) -> String {
            "\(normalizedBase)/Videos/\(enc(itemId))/stream\(ext)?static=true&MediaSourceId=\(enc(msId))&PlaySessionId=\(enc(playSession))&api_key=\(enc(server.token))"
        }
        var candidates: [(label: String, url: String)] = []
        if let direct = src["DirectStreamUrl"] as? String, !direct.isEmpty {
            candidates.append(("DirectStreamUrl", absolutize(direct)))
        }
        if supportsDirect {
            if !container.isEmpty { candidates.append(("stream.\(container)", constructed(ext: ".\(container)"))) }
            candidates.append(("stream", constructed(ext: "")))
        }
        if let trans = src["TranscodingUrl"] as? String, !trans.isEmpty {
            candidates.append(("TranscodingUrl", absolutize(trans)))
        }
        if !supportsDirect {
            if !container.isEmpty { candidates.append(("stream.\(container)", constructed(ext: ".\(container)"))) }
            candidates.append(("stream", constructed(ext: "")))
        }
        // 兜底形态：MediaSourceId 作 Videos id / 无 static / Download
        candidates.append(("stream-msId", "\(normalizedBase)/Videos/\(enc(msId))/stream?static=true&MediaSourceId=\(enc(msId))&PlaySessionId=\(enc(playSession))&api_key=\(enc(server.token))"))
        candidates.append(("stream-nostatic", "\(normalizedBase)/Videos/\(enc(itemId))/stream?MediaSourceId=\(enc(msId))&PlaySessionId=\(enc(playSession))&api_key=\(enc(server.token))"))
        // 去重保序
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0.url).inserted }
        guard !candidates.isEmpty else {
            throw JSError.message("Emby 无可播 MediaSource（容器 \(container.isEmpty ? "未知" : container)）")
        }
        // R4：候选并行探活（旧串行最坏 6 候选×2 探×8s≈96s，加载页 15s
        // 提示不截断干等）。并行后最坏≈16s；择优仍按候选优先级序取首个
        // 200/206，不因谁先回谁赢改变画质/形态优先级
        let probed: [(Int, Int)] = await withTaskGroup(of: (Int, Int).self) { group in
            for (i, cand) in candidates.enumerated() {
                group.addTask {
                    var status = await self.probeStatus(cand.url)
                    // 部分 Emby/反代对 Range bytes=0-0 回 404/416，地址本身可播：无 Range 复探一次
                    if status == 404 || status == 405 || status == 416 {
                        let plain = await self.probeStatus(cand.url, useRange: false)
                        if plain == 200 || plain == 206 { status = plain }
                    }
                    return (i, status)
                }
            }
            var out: [(Int, Int)] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }
        }
        var results: [(label: String, url: String, status: Int)] = []
        for (i, status) in probed {
            let cand = candidates[i]
            if status == 200 || status == 206 {
                return EmbyPlayback(url: cand.url, playSessionId: playSession,
                                    mediaSourceId: msId, candidateLabel: cand.label,
                                    probeStatus: status,
                                    isDolbyVision: srcVariant.isDolbyVision,
                                    isHDR10: srcVariant.isHDR10)
            }
            results.append((cand.label, cand.url, status))
        }
        let diag = results.map { "\($0.label) HTTP\($0.status) \(Self.diagnosticForm($0.url))" }
            .joined(separator: "；")
        // 全 404/410：形态全错，抛诊断不兜底（兜底直链同形态只会再 404 一遍）
        if results.allSatisfy({ $0.status == 404 || $0.status == 410 }) {
            throw JSError.message("Emby 取流全 404：\(diag)")
        }
        // 401/403 是鉴权实锤失败，不拿去播放器再失败一遍无诊断
        if results.allSatisfy({ $0.status == 401 || $0.status == 403
            || $0.status == 404 || $0.status == 410 }) {
            throw JSError.message("Emby 取流鉴权失败：\(diag)")
        }
        // 探活 inconclusive（网络错/405 等）：优先首个非 404 候选，探活不误杀
        // 可播地址；选中 label+状态随结果回传，播放器再失败可对照诊断
        if let first = results.first(where: { $0.status != 404 && $0.status != 410 }) {
            return EmbyPlayback(url: first.url, playSessionId: playSession,
                                mediaSourceId: msId, candidateLabel: first.label,
                                probeStatus: first.status,
                                isDolbyVision: srcVariant.isDolbyVision,
                                isHDR10: srcVariant.isHDR10)
        }
        return EmbyPlayback(url: candidates[0].url, playSessionId: playSession,
                            mediaSourceId: msId, candidateLabel: candidates[0].label,
                            probeStatus: results.first?.status ?? -1,
                            isDolbyVision: srcVariant.isDolbyVision,
                            isHDR10: srcVariant.isHDR10)
    }
}

/// 探活代理：拿到响应头即回状态码并取消，避免服务器忽略 Range 时下整片
private final class EmbyProbeDelegate: NSObject, URLSessionDataDelegate {
    var continuation: CheckedContinuation<Int, Never>?
    var task: URLSessionDataTask?
    private let lock = NSLock()
    func attach(task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }
    func cancel() {
        lock.lock()
        let t = task
        lock.unlock()
        t?.cancel()
        finish(-1)
    }
    func finish(_ status: Int) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: status)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        finish((response as? HTTPURLResponse)?.statusCode ?? -1)
        completionHandler(.cancel)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(-1)
    }
}
@MainActor
final class EmbyStore: ObservableObject {
    @Published var servers: [EmbyServer] = []
    private let key = "emby.servers.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([EmbyServer].self, from: data) {
            // P0-2：token 只存 Keychain；旧包明文 token 迁移后 save() 会以空 token 重写
            var migrated = false
            servers = list.map { s in
                var s = s
                if let t = CredentialStore.get("emby.token.\(s.id)"), !t.isEmpty {
                    s.token = t
                } else if !s.token.isEmpty {
                    CredentialStore.set("emby.token.\(s.id)", s.token); migrated = true
                }
                return s
            }
            if migrated { save() }
        }
    }
    func add(_ s: EmbyServer) {
        servers.removeAll { $0.id == s.id }
        servers.append(s)
        save()
    }
    func remove(_ s: EmbyServer) {
        servers.removeAll { $0.id == s.id }
        CredentialStore.delete("emby.token.\(s.id)")
        save()
    }
    private func save() {
        // Keychain 写失败时不许再把 UD 里的 token 剥掉（旧版无条件剥，
        // 写失败即下次启动丢 token 掉登录）；失败保留 UD 兜底，
        // 下次启动 init 迁移路重试（与 CredentialStore 旧值保留口径一致）
        let stripped = servers.map { s -> EmbyServer in
            var c = s
            if !s.token.isEmpty, CredentialStore.set("emby.token.\(s.id)", s.token) {
                c.token = ""
            }
            return c
        }
        if let data = try? JSONEncoder().encode(stripped) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
