import Foundation

// 正则编译缓存：集号/大小/徽标/分组在详情 body 与排序比较器里被反复调用，
// 旧版每次现编译 NSRegularExpression（单次几十~上百微秒），滚动+匹配期
// body 重算时成千次编译是详情页轻微卡的主因。编译结果按 pattern 缓存复用
enum RegexCache {
    private static var cache: [String: NSRegularExpression] = [:]
    private static let lock = NSLock()
    static func regex(_ pattern: String) -> NSRegularExpression? {
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[pattern] { return hit }
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        cache[pattern] = re
        return re
    }
    static func matches(_ pattern: String, in text: String) -> Bool {
        guard let re = regex(pattern) else { return false }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    static func firstRange(_ pattern: String, in text: String) -> Range<String.Index>? {
        guard let re = regex(pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return Range(m.range, in: text)
    }
}

/// Rex 内存清单兼容（FCJAV 等模块）：loadResource 回
/// `async:data:application/vnd.apple.mpegurl;base64,<清单>=/index.m3u8`，
/// 清单本体 base64 塞 data: URL。Merlin 内核只认 http/file，
/// async: scheme 直接交播放器必挂。解码层单源落地：剥 async:
/// 与 =/index.m3u8 尾、base64 解出清单写临时 .m3u8 文件，
/// 回 file:// 地址；分片在清单内为绝对地址、headers 仍走
/// 资源 customHeaders 通道。非内存清单原样返回，解码失败
/// 回原值不编造（下游报错留痕）。
enum MemoryPlaylist {
    /// file 放行单源（FC 真机：清单落地 file:// 后被两宿主
    /// playURL/validURL 只认 http 拦下、进不了播放器）。
    /// 只认自家临时目录 memory-playlists 下已存在的 .m3u8，
    /// 模块直回任意 file://（本地文件）不放行。
    static func isPlayableFile(_ u: URL) -> Bool {
        guard u.isFileURL, u.pathExtension.lowercased() == "m3u8"
        else { return false }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memory-playlists", isDirectory: true)
            .standardizedFileURL.path
        let path = u.standardizedFileURL.path
        guard path.hasPrefix(dir + "/"),
              !path.dropFirst(dir.count + 1).contains("/")
        else { return false }
        return FileManager.default.fileExists(atPath: path)
    }
    static func materialize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return materialize(raw)
    }
    static func materialize(_ raw: String) -> String {
        // Stripchat/PUBJAV 高档：doppiocdn Mouflon 清单址改写
        // 宿主本地清单端点（现拉现解密长播，不走 Worker/快照）
        if MouflonLocal.isMouflonURL(raw) {
            return LocalPlaylistServer.shared.rewriteIfNeeded(raw)
        }
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("async:") { s = String(s.dropFirst(6)) }
        guard s.lowercased().hasPrefix("data:"),
              let comma = s.firstIndex(of: ",") else { return raw }
        let head = s[s.startIndex..<comma].lowercased()
        guard head.contains("mpegurl") || head.contains("m3u8")
                || head.contains("x-mpegurl") else { return raw }
        var b64 = String(s[s.index(after: comma)...])
        if let tail = b64.range(of: "=/") { b64 = String(b64[..<tail.lowerBound]) }
        b64 = b64.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              String(data: data, encoding: .utf8)?.contains("#EXTM3U") == true
        else { return raw }
        var hash: UInt64 = 1469598103934665603
        for b in data { hash = (hash ^ UInt64(b)) &* 1099511628211 }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memory-playlists", isDirectory: true)
        let file = dir.appendingPathComponent("pl-\(String(hash, radix: 16)).m3u8")
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) {
                try data.write(to: file, options: .atomic)
            }
        } catch { return raw }
        return file.absoluteString
    }
}

// 容错字符串：数字/布尔自动转字符串
// P0-13：整数先走 Int64/UInt64 精确转串（大整数 id 不丢精度）；
// 超出整数范围的数值（如模块回 id:1e30）只格式化 Double，
// 绝不 Int(n) 强转——旧版 1e30 直接 trap 崩 App
struct FlexString: Codable, Hashable {
    var value: String
    init(_ v: String) { value = v }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let b = try? c.decode(Bool.self) { value = String(b) }
        else if let n = try? c.decode(Int64.self) { value = String(n) }
        else if let n = try? c.decode(UInt64.self) { value = String(n) }
        else if let n = try? c.decode(Double.self) {
            if !n.isFinite { value = "" }
            else if n == n.rounded() { value = String(format: "%.0f", n) }
            else { value = String(n) }
        } else { value = "" }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer(); try c.encode(value)
    }
}

/// stringList 元素：标量（串/数/布尔）或对象 {title|name|url|path}。
/// value=nil 表示形态全错（对象无可用键/嵌套数组），由 stringList
/// 整字段判 dropped，不拿空串冒充解析成功。
struct StringListElement: Decodable {
    var value: String?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = ""; return }
        if let s = try? c.decode(String.self) { value = s; return }
        if let b = try? c.decode(Bool.self) { value = String(b); return }
        if let n = try? c.decode(Int64.self) { value = String(n); return }
        if let n = try? c.decode(UInt64.self) { value = String(n); return }
        if let n = try? c.decode(Double.self) {
            value = n.isFinite ? String(n) : nil; return
        }
        if let dict = try? c.decode([String: FlexString].self) {
            value = LiveClassifier.firstNonEmpty(
                [dict["title"]?.value, dict["name"]?.value,
                 dict["url"]?.value, dict["path"]?.value])
                ?? (dict.isEmpty ? "" : nil)
            return
        }
        value = nil
    }
}

/// 演职员清洗单源（真机：演员/导演显 [a=cr:{...}] 原始代码、
/// 头像显 [ " ]a）：模块把 cast/director 给成字符串形态
/// （JSON 串/BBCode 串/顿号串）或字段里塞代码时，解码层提取
/// 真名、提取不到整条丢弃，原始代码绝不上屏。头像只认
/// URL/路径形态，代码串一律 nil 走首字占位。
enum PeopleCleaner {
    static func cleanName(_ raw: String?) -> String? {
        guard var t = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !t.isEmpty else { return nil }
        // JSON 对象串：先抽 name/title 真值
        for key in ["name", "title", "actor", "director"] {
            if let v = jsonField(key, in: t) { t = v; break }
        }
        t = t.replacingOccurrences(of: "<[^>]+>", with: " ",
                                   options: .regularExpression)
        for (e, ch) in [("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&"),
                        ("&nbsp;", " ")] {
            t = t.replacingOccurrences(of: e, with: ch)
        }
        // BBCode/代码块整段剥：[a=cr:{...}]、{...}
        t = t.replacingOccurrences(of: "\\[[^\\]]*\\]", with: " ",
                                   options: .regularExpression)
        t = t.replacingOccurrences(of: "\\{[^}]*\\}", with: " ",
                                   options: .regularExpression)
        for label in ["演员", "导演", "主演", "饰演"] {
            guard t.hasPrefix(label) else { continue }
            let rest = String(t.dropFirst(label.count))
            // 标签须带分隔符才剥（演员：张三/导演 李四）；无分隔
            // 的演员甲/导演甲是真名，剥了只剩甲（#414 实锤）
            if rest.isEmpty
                || rest.first.map({ "：: 　\t".contains($0) }) == true {
                t = rest.trimmingCharacters(
                    in: CharacterSet(charactersIn: "：: 　"))
            }
        }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\"'“”‘’·•|/\\"))
        // 残留代码特征（括号/等号/协议/纯符号）整条丢，不上屏
        guard !t.isEmpty, t.count <= 60,
              !t.contains(where: { "{}[]<>=\\".contains($0) }),
              !t.contains("://"),
              t.contains(where: { $0.isLetter }) else { return nil }
        return t
    }
    static func cleanRole(_ raw: String?) -> String? {
        guard let t = cleanName(raw) else { return nil }
        return t
    }
    static func cleanAvatar(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !t.isEmpty else { return nil }
        // 代码串里埋真 URL 时只抽 URL，其余整串丢
        if let r = RegexCache.firstRange("https?://[^\\s\"'\\]<>]+", in: t) {
            return String(t[r])
        }
        let bad = CharacterSet(charactersIn: " \t\n\"'[]{}<>")
        guard t.rangeOfCharacter(from: bad) == nil,
              t.hasPrefix("/") || t.hasPrefix("image://")
                || t.hasPrefix("data:image") || t.contains(".")
                || t.contains("/") || t.contains(":")
        else { return nil }
        return t
    }
    /// 封面候选链逐个清洗取首个有效（监工 F3）：首个非空是
    /// 代码串/废值时不得遮蔽后面有效兜底，旧版
    /// cleanAvatar(firstString([...])) 正是此遮蔽（清洗回 nil
    /// 后整链放弃，有效 coverUrl/detailPoster 永不进链）。
    static func firstCleanAvatar(_ raws: [String?]) -> String? {
        for raw in raws {
            if let v = cleanAvatar(raw) { return v }
        }
        return nil
    }
    /// 封面候选全链清洗去重：头图/海报主备图共用，主图失败
    /// 切下一候选，不只取首个就钉死等待重试。
    static func cleanAvatarChain(_ raws: [String?]) -> [String] {
        ResourceLabelPolicy.coverChain(raws.map { cleanAvatar($0) })
    }
    /// backdropPaths 原始表同口径逐条清洗：废条丢弃、去重保序，
    /// 非空全废回 nil 记 dropped；空集合回 [] 是「未报内容」
    /// 不是形态错，不误报 dropped（同 stringList/genres 口径，
    /// #414 实锤：[] 清洗回 nil 被 dropped 误报）
    static func cleanAvatarList(_ raws: [String]?) -> [String]? {
        guard let raws else { return nil }
        if raws.isEmpty { return [] }
        var seen = Set<String>()
        let cleaned = raws.compactMap { cleanAvatar($0) }
            .filter { seen.insert($0).inserted }
        return cleaned.isEmpty ? nil : cleaned
    }
    /// 字符串形态人名表：JSON 数组/对象串、顿号/逗号/斜杠分隔串。
    /// 猫源（玩偶系）演职员是 BBCode 串
    /// `[a=cr:{"id":"s-1-x","name":"皮弗"}]皮弗[/a],…`：必须先
    /// 整段抽段再拆分隔符，先按逗号/斜杠拆会把 JSON 内部切碎
    /// 成 `[a=cr:{…`/`"name":"皮弗"}]皮弗[`/`a]` 碎片上屏
    /// （2026-12-22 猫源详情真机实锤，导演同形态原样上屏）。
    static func names(from raw: String) -> [String] {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return [] }
        if let bb = bbCodeNames(in: t) { return bb }
        if t.hasPrefix("[") || t.hasPrefix("{"),
           let data = t.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            var out: [String] = []
            collectNames(obj, into: &out)
            if !out.isEmpty { return deduped(out) }
        }
        let parts = t.components(separatedBy: CharacterSet(charactersIn: "、，,;/|\n"))
        return deduped(parts.compactMap { cleanName($0) })
    }
    /// BBCode 人名段整段抽取：`[a=cr:{json}]显示名[/a]`（json 后
    /// `]` 可缺）与通用 `[a=…]显示名[/a]`/`[url=…]显示名[/url]`。
    /// 显示名优先、json 内 name/title 兜底；段外纯名按原序合并。
    /// 无 BBCode 段回 nil 走原拆分；有段但全抽不到真名回 []
    /// （原始代码绝不回退拆碎片上屏）。
    private static func bbCodeNames(in t: String) -> [String]? {
        let pattern = "\\[(?:a|url)(?:=cr:\\{(.*?)\\}|=[^\\]]*)\\]?\\s*([^\\[]*?)\\[/(?:a|url)\\]"
        guard let re = try? NSRegularExpression(
            pattern: pattern, options: [.dotMatchesLineSeparators])
        else { return nil }
        let full = NSRange(t.startIndex..., in: t)
        let matches = re.matches(in: t, range: full)
        guard !matches.isEmpty else { return nil }
        var out: [String] = []
        var cursor = t.startIndex
        for m in matches {
            guard let whole = Range(m.range, in: t) else { continue }
            // 段外纯名（分隔符切分）按原序在段前并入
            let between = String(t[cursor..<whole.lowerBound])
            out += between
                .components(separatedBy: CharacterSet(charactersIn: "、，,;/|\n"))
                .compactMap { cleanName($0) }
            let display = Range(m.range(at: 2), in: t).map { String(t[$0]) }
            let jsonInner = Range(m.range(at: 1), in: t).map { String(t[$0]) }
            let name = cleanName(display)
                ?? jsonInner.flatMap { inner in
                    ["name", "title", "actor", "director"]
                        .lazy.compactMap { jsonField($0, in: inner) }
                        .first.flatMap { cleanName($0) }
                }
            if let name { out.append(name) }
            cursor = whole.upperBound
        }
        out += String(t[cursor...])
            .components(separatedBy: CharacterSet(charactersIn: "、，,;/|\n"))
            .compactMap { cleanName($0) }
        return deduped(out)
    }
    private static func collectNames(_ obj: Any, into out: inout [String]) {
        if let s = obj as? String {
            if let n = cleanName(s) { out.append(n) }
        } else if let arr = obj as? [Any] {
            for v in arr { collectNames(v, into: &out) }
        } else if let dict = obj as? [String: Any] {
            for key in ["name", "title", "actor", "director"] {
                if let v = dict[key] as? String, let n = cleanName(v) {
                    out.append(n); return
                }
            }
        }
    }
    private static func deduped(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }
    private static func jsonField(_ key: String, in text: String) -> String? {
        let pattern = "[\"']" + key + "[\"']\\s*[:=]\\s*[\"']([^\"']+)[\"']"
        guard let re = RegexCache.regex(pattern),
              let m = re.firstMatch(in: text,
                                    range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}

extension KeyedDecodingContainer {
    // P1-宿1：字段缺失/null 回空数组（协议容忍），字段存在但形态错误抛带字段名
    // 的错误，不再吞成空列表让界面误报「无内容」
    func strictArray<T: Decodable>(_ type: [T].Type, _ key: Key) throws -> [T] {
        guard contains(key), try !decodeNil(forKey: key) else { return [] }
        do { return try decode(type, forKey: key) }
        catch {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self,
                debugDescription: "\(key.stringValue) 字段形态错误（期望数组）: \(error.localizedDescription)")
        }
    }
    /// 字段存在且非 null：null 是「未报」不是形态错，不记 droppedFields
    /// （relatedItems:null 旧版误报丢弃，监工 F5）
    func presentNonNull(_ key: Key) -> Bool {
        contains(key) && (try? decodeNil(forKey: key)) != true
    }
    /// 字段是空数组：空集合是「未报内容」不是形态错，dropped
    /// 判定不误报（peoples:[] 合并回 nil 同 backdropPaths:[]）
    func isEmptyArray(_ key: Key) -> Bool {
        guard let v = (try? decodeIfPresent(JSONValue.self,
                                            forKey: key)) ?? nil,
              case .array(let a) = v else { return false }
        return a.isEmpty
    }
    func flexString(_ key: Key) -> String? {
        (try? decodeIfPresent(FlexString.self, forKey: key))??.value
    }
    func flexStringDict(_ key: Key) -> [String: String]? {
        guard let raw = (try? decodeIfPresent([String: FlexString].self, forKey: key)) ?? nil,
              !raw.isEmpty
        else { return nil }
        // 空对象是「未报」不是真值：customHeaders:{} 不得遮蔽
        // headers 别名里的真值（别名空集合遮蔽同族）
        return raw.mapValues { $0.value }
    }
    // Rex 契约数值/布尔容错：字符串数字、0/1 布尔都认，非有限值视为未报
    func flexDouble(_ keys: [Key]) -> Double? {
        for key in keys {
            if let v = flexString(key).flatMap(Double.init), v.isFinite { return v }
        }
        return nil
    }
    /// 评分别名链：跳过 0/负数/非有限（inf/nan）取首个正有限值。
    /// Detail 旧版 compactMap(Double).first{$0>0} 把 "inf"/1e999
    /// 当真分上屏（rating inf），且 rating=0 须落 score 别名。
    func flexPositiveDouble(_ keys: [Key]) -> Double? {
        for key in keys {
            if let v = flexString(key).flatMap(Double.init),
               v.isFinite, v > 0 { return v }
        }
        return nil
    }
    func flexInt(_ keys: [Key]) -> Int? {
        for key in keys {
            // 上界须严格 < 2^63：Double(Int.max) 本身舍入为 2^63，
            // v == 2^63 时 Int(v) trap（监工 F7 崩溃钳制）
            if let v = flexString(key).flatMap(Double.init), v.isFinite,
               v >= -9223372036854775808.0, v < 9223372036854775808.0 { return Int(v) }
        }
        return nil
    }
    func flexBool(_ keys: [Key]) -> Bool? {
        LiveClassifier.boolValue(firstOf: keys.map { flexString($0) })
    }
    // 字符串表容错：["a"] / [{title|name|url|path:"a"}] / "a" /
    // {title|name|url|path:"a"} 四形态（含混排），去空去重保序。
    // 旧版先解 [FlexString]：对象元素被 FlexString 吞成空串且不抛错，
    // 对象形态分支恒为死分支（genres/backdropPaths/actors 对象数组
    // 全丢）。现逐元素形态判别：标量转串、对象取 title/name/url/path，
    // 任一元素形态全错（无可用键）整字段回 nil 记 droppedFields，
    // 不静默丢一半。字段缺失/null 回 nil；存在但为空集合/空串回 []
    // （「未报内容」不是形态错，调用方 note 不误报 dropped）。
    func stringList(_ key: Key) -> [String]? {
        guard contains(key), (try? decodeNil(forKey: key)) != true else { return nil }
        var raw: [String] = []
        if let list = (try? decodeIfPresent([StringListElement].self, forKey: key)) ?? nil {
            guard list.allSatisfy({ $0.value != nil }) else { return nil }
            raw = list.compactMap { $0.value }
        } else if let one = (try? decodeIfPresent(StringListElement.self, forKey: key)) ?? nil,
                  let v = one.value {
            raw = [v]
        } else { return nil }
        var seen = Set<String>()
        return raw.compactMap { LiveClassifier.firstNonEmpty([$0]) }
            .filter { seen.insert($0).inserted }
    }
    func firstString(_ keys: [Key]) -> String? {
        LiveClassifier.firstNonEmpty(keys.map { flexString($0) })
    }
    /// cast/peoples/director 容错：[{name,avatar}] / ["张三"] /
    /// {name:...} / "张三、李四" / JSON 串五形态归一，
    /// 无真名条目（原始代码）整条丢弃不占位
    func castList(_ key: Key) -> [DetailResult.CastMember]? {
        guard presentNonNull(key) else { return nil }
        if let list = (try? decodeIfPresent(
            [DetailResult.CastMember].self, forKey: key)) ?? nil {
            return list.filter { !$0.name.isEmpty }
        }
        if let one = (try? decodeIfPresent(
            DetailResult.CastMember.self, forKey: key)) ?? nil,
           !one.name.isEmpty {
            return [one]
        }
        if let s = flexString(key) {
            return PeopleCleaner.names(from: s)
                .map { DetailResult.CastMember(name: $0) }
        }
        return nil
    }
}

// MARK: - Rex 数据契约（1.2.0 全面对照重构 P0 单源）
// 模块只交数据、App 同壳渲染：条目/详情/资源/字幕/弹幕字段表对齐 Rex
// 官方 skill（2026-12-17 复核版），旧 Hamo 形态字段并存兼容。字段类型
// 写错不再整组静默丢：能容错的归一，不能的记 droppedFields 供诊断台
// 明示（Rex 口径：类型错整组可能丢弃且诊断标明）。

/// playerType 声明：system 优先系统播放器、app 优先软件解码。
/// 空串/缺失 = 未声明（nil，宿主自动选），只有显式 "auto" 才记 .auto
/// （监工 F6：旧版 parse("")=.auto 把未声明冒充显式声明，诊断失真）。
/// 声明优先、宿主兜底（HDR/杜比/代理档等宿主硬约束仍可覆盖并记日志）。
enum PlayerTypeHint: String, Codable, Hashable {
    case system, app, auto
    static func parse(_ raw: String?) -> PlayerTypeHint? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "system", "avplayer", "native": return .system
        case "app", "software", "ffmpeg", "aether", "fsplayer", "fs": return .app
        case "auto": return .auto
        default: return nil
        }
    }
}

/// AVPlayer 失败自动换内核单源（2026-12-22 真机：默认落 AV
/// 后失败罢工、别的内核能播）：AV 只作回退/手动档，失败必
/// 按序试未失败过的 AE/FS/重封装，不因已起播/续播位停错误
/// 页。分离音轨先重封装合流、HDR 转 SDR 先 FS、其余先
/// Aether；直播不进重封装；三者都失败过才回 nil 停错误页
/// 手动选（防互踢成环）。
enum KernelFallbackRoute {
    static func afterAVFailure(isLive: Bool,
                               hasSeparateAudio: Bool,
                               hdrRoutedFS: Bool,
                               aetherFailed: Bool,
                               fsFailed: Bool,
                               remuxFailed: Bool) -> String? {
        if !isLive && hasSeparateAudio && !remuxFailed { return "remux" }
        if hdrRoutedFS && !fsFailed { return "fsplayer" }
        if !aetherFailed { return "aether" }
        if !fsFailed { return "fsplayer" }
        if !isLive && !remuxFailed { return "remux" }
        return nil
    }
}

/// Rex 数组形态归一（监工 F1）：loadHome/search 回 [条目]、loadDetail
/// 回 [详情条目]、loadResource 回 [资源]，旧版 Home/Detail/Resolve 只
/// keyed 解码，Rex 模块首页/详情/资源全挂（loadDetail 回 [] 亦挂）。
/// 归一在 Models 解码层做，call 层（JSModuleHost）不改也成立：
/// 列表数组→items、详情数组取首（空数组人话错）、资源数组→variants。
enum RexArrayForm {
    static func isArray(_ decoder: Decoder) -> Bool {
        (try? decoder.unkeyedContainer()) != nil
    }
    static func emptyError(_ what: String) -> DecodingError {
        DecodingError.dataCorrupted(.init(
            codingPath: [],
            debugDescription: "\(what) 返回空数组：无可用内容（Rex 约定找不到应抛错，不返空数组）"))
    }
}

/// posterPath 等相对路径基址拼接：基址来源定版（退修片①）——
/// ①JSModule.baseUrl（metadata 声明 baseUrl/imageBaseUrl 落盘，
/// 优先）②用户保存的同名 globalParam 值（moduleConfig）③声明
/// 默认值（paramsJSON/configSchemaJSON 的 globalParams/config
/// 条目 value/首 placeholders）。Rex 官方字段表无 baseUrl（官网
/// SKILL.md 2026-12-21 复核：TMDB 条目给原始图片路径、type:url
/// 条目图片字段无基址声明），故 baseUrl 是宿主扩展声明：模块
/// 声明了才有，未声明不拼 link 域名、不猜站方域名。TMDB 条目
/// （type:"tmdb"）原始路径按官方口径拼 TMDB 图片 CDN。
/// 绝对 URL 原样返回，相对路径按 RFC3986 相对基址解析；
/// 基址非法回原值不编造。
enum PosterURLResolver {
    /// TMDB 原始图片路径（"/abc.jpg"）的 CDN 基址（官方口径：
    /// type:"tmdb" 条目 posterPath/backdropPath 给原始路径，
    /// 宿主拼 image.tmdb.org/t/p/<尺寸>，不拼模块/link 域名）
    static let tmdbImageBase = "https://image.tmdb.org/t/p/w500/"

    /// 基址合法性单源：trim 后须 http/https 且有 host，
    /// 否则视为未声明（不拿畸形声明拼图）
    static func validatedBase(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !t.isEmpty, let u = URL(string: t),
              u.scheme == "http" || u.scheme == "https",
              let host = u.host, !host.isEmpty
        else { return nil }
        return t
    }

    /// 条目图基址单源：任一 type 为 tmdb 走 TMDB CDN，其余走
    /// 模块声明基址（JSModule.imageBaseURL）；都无则 nil，
    /// 相对图落占位不猜域名
    static func moduleBase(_ module: JSModule?,
                           itemTypes: [String?]) -> String? {
        if itemTypes.contains(where: {
            $0?.trimmingCharacters(in: .whitespaces).lowercased() == "tmdb"
        }) { return tmdbImageBase }
        return module?.imageBaseURL
    }

    static func resolve(_ raw: String?, base: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("data:") { return raw }
        // TMDB 原始路径带前导斜杠但不是站根相对路径：RFC3986
        // 相对解析会把 /t/p/w500 整段丢掉，必须按 CDN 目录拼接
        if let base, URL(string: base)?.host == "image.tmdb.org",
           raw.hasPrefix("/") {
            return base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                + raw
        }
        guard let base, let baseURL = URL(string: base),
              baseURL.scheme == "http" || baseURL.scheme == "https",
              let joined = URL(string: raw, relativeTo: baseURL)?.absoluteString
        else { return raw }
        return joined
    }
}

/// 条目级 actions（Rex 0.0.9 长按菜单，监工片③F1）：顶层 actions
/// 全表编解码不丢——已知 id/title/functionName 类型化，未知字段
/// 原样保存在 extra 并回写（全表往返不丢字段）。
struct ItemAction: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var functionName: String
    var extra: [String: JSONValue] = [:]
    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
    init(id: String, title: String, functionName: String,
         extra: [String: JSONValue] = [:]) {
        self.id = id; self.title = title
        self.functionName = functionName; self.extra = extra
    }
    init(from decoder: Decoder) throws {
        let all = try decoder.singleValueContainer()
            .decode([String: JSONValue].self)
        functionName = all["functionName"]?.stringValue ?? ""
        id = all["id"]?.stringValue ?? (functionName.isEmpty ? "" : functionName)
        title = all["title"]?.stringValue ?? id
        extra = all.filter { !["id", "title", "functionName"].contains($0.key) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicKey.self)
        for (k, v) in extra { try c.encode(v, forKey: DynamicKey(k)) }
        try c.encode(id, forKey: DynamicKey("id"))
        try c.encode(title, forKey: DynamicKey("title"))
        try c.encode(functionName, forKey: DynamicKey("functionName"))
    }
}

struct GenreItem: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    enum CodingKeys: String, CodingKey { case id, title, name }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.firstString([.title, .name]) ?? ""
        id = nonEmptyId(c.flexString(.id), fallback: nonEmptyId(title, fallback: UUID().uuidString))
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title)
    }
    init(id: String, title: String) { self.id = id; self.title = title }
}

struct TrailerItem: Codable, Hashable {
    var coverUrl: String?
    var videoUrl: String?
    var title: String?
    enum CodingKeys: String, CodingKey { case coverUrl, videoUrl, title, name, url, poster }
    init(coverUrl: String? = nil, videoUrl: String? = nil, title: String? = nil) {
        self.coverUrl = coverUrl; self.videoUrl = videoUrl; self.title = title
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        coverUrl = c.firstString([.coverUrl, .poster])
        videoUrl = MemoryPlaylist.materialize(c.firstString([.videoUrl, .url]))
        title = c.firstString([.title, .name])
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(coverUrl, forKey: .coverUrl)
        try c.encodeIfPresent(videoUrl, forKey: .videoUrl)
        try c.encodeIfPresent(title, forKey: .title)
    }
}

/// 外挂字幕契约：Rex 用 title/lang（非 name/language），旧 label/language 并认。
/// 与卡片 subtitle（副标题）严格分开，不混用。
struct RexExternalSubtitle: Codable, Identifiable, Hashable {
    var url: String
    var title: String?
    var lang: String?
    var headers: [String: String]?
    // 复合 identity：同 url 不同语言/标题是两条字幕，只认 url
    // 会让 ForEach 身份相撞、去重误删一条
    var id: String { url + "|" + (lang ?? "") + "|" + (title ?? "") }
    enum CodingKeys: String, CodingKey {
        case url, title, lang, label, language, name, headers, customHeaders
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = c.flexString(.url) ?? ""
        title = c.firstString([.title, .label, .name])
        lang = c.firstString([.lang, .language])
        headers = c.flexStringDict(.customHeaders) ?? c.flexStringDict(.headers)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(url, forKey: .url)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(lang, forKey: .lang)
        try c.encodeIfPresent(headers, forKey: .customHeaders)
    }
    init(url: String, title: String? = nil, lang: String? = nil,
         headers: [String: String]? = nil) {
        self.url = url; self.title = title; self.lang = lang; self.headers = headers
    }
}

/// 字段诊断一行：诊断台/错误页人话展示，空字段与丢弃字段都明示不静默。
struct ContractDiagnostic: Codable, Hashable, Identifiable {
    var field: String
    var issue: String
    var id: String { field + "|" + issue }
}

/// 播放上下文全表（Rex 定死）：资源/字幕/弹幕入口同口径、全字符串、
/// title 仅字幕/弹幕入口、无 videoUrl。宿主单源拼装不散拼猜字段。
struct PlaybackContext: Hashable {
    var id: String = ""
    var type: String = ""
    var seriesName: String = ""
    var episodeName: String = ""
    var tmdbId: String = ""
    var imdbId: String = ""
    var season: String = ""
    var episode: String = ""
    var link: String = ""
    var airDate: String = ""
    var runtime: String = ""
    var title: String = ""
    /// 给入口的参数表：includeTitle 只在字幕/弹幕入口为 true（Rex 口径）；
    /// 空值不传（拿不到不传，不传空串冒充有值）。
    func params(includeTitle: Bool) -> [String: String] {
        var out: [String: String] = [:]
        let pairs: [(String, String)] = [
            ("id", id), ("type", type), ("seriesName", seriesName),
            ("episodeName", episodeName), ("tmdbId", tmdbId), ("imdbId", imdbId),
            ("season", season), ("episode", episode), ("link", link),
            ("airDate", airDate), ("runtime", runtime),
        ]
        for (k, v) in pairs {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out[k] = t }
        }
        if includeTitle {
            let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out["title"] = t }
        }
        return out
    }
}

// P0-13 id 校验：空/纯空白 id 视为缺失走兜底（空 id 会让 ForEach 身份全撞、
// 详情/取流键互相覆盖）；列表按 id 去重保首条，与 App 层 dedupe 同口径
func nonEmptyId(_ raw: String?, fallback: @autoclosure () -> String) -> String {
    guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return fallback() }
    return raw
}
extension Array where Element: Identifiable, Element.ID == String {
    func dedupedById() -> [Element] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }
}
extension Array where Element: Hashable {
    // 线路/集数 id 是 resolve 回传键：同 id 不同内容不删（删了丢可播集），
    // 只去完全相同的重复条目
    func dedupedExact() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
extension Array where Element == ResolveResult.Variant {
    // 档位逐条保留（片④边界/片⑤集成）：同 id（label 兜底 id 相同）
    // 不同 url 是不同档，dedupedById 会吞档且 App 层无法恢复；
    // 只去完全相同条目，重复 id 后缀消歧保 Identifiable 唯一，
    // 首档 id 原样（回传键不变）
    func uniquedVariantIds() -> [Element] {
        var seen = Set<String>()
        return dedupedExact().map { v in
            var v = v
            if !seen.insert(v.id).inserted {
                var n = 2
                while !seen.insert("\(v.id)#\(n)").inserted { n += 1 }
                v.id = "\(v.id)#\(n)"
            }
            return v
        }
    }
}

extension Array where Element == RexExternalSubtitle {
    /// 字幕去重：空 url 条目丢弃（点了没字幕还占位），完全相同
    /// 条目去重，同 url 不同 lang/title 保留（复合 identity 不撞）
    func dedupedSubtitles() -> [Element] {
        filter { !$0.url.trimmingCharacters(in: .whitespaces).isEmpty }
            .dedupedExact()
    }
}
extension Array where Element == ResolveResult.Subtitle {
    func dedupedSubtitles() -> [Element] {
        filter { !$0.url.trimmingCharacters(in: .whitespaces).isEmpty }
            .dedupedExact()
    }
}
extension Item {
    /// Rex childItems 可播线路判定：type:url 是取流条目
    /// （loadResource 认 link），带 videoUrl 是直达线路；
    /// type:detail 等下级条目（分类/季/文件夹）不是线路，
    /// 不合成播放源、仍走子条目下钻。
    var isPlayableChildItem: Bool {
        type?.trimmingCharacters(in: .whitespaces).lowercased() == "url"
            || !(videoUrl?.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty ?? true)
    }
}
extension Array where Element == Item {
    /// childItems 去重：可播线路常同 id 不同名/不同 videoUrl
    /// （多线路共用详情 link 作 id），按 id 去重会只剩首线；
    /// 可播按 id+名+videoUrl+link 去重，下级条目仍按 id。
    func dedupedChildItems() -> [Item] {
        var seen = Set<String>()
        return filter { item in
            let key = item.isPlayableChildItem
                ? "play|\(item.id)|\(item.title)|\(item.videoUrl ?? "")|\(item.link ?? "")"
                : "nav|\(item.id)"
            return seen.insert(key).inserted
        }
    }
    /// 条目去重：同 id、同名+同封面、同名且状态只差公开/收费类
    /// 标签（半糖同房公开/收费双卡）只留一张，公开/免费优先于收费。
    /// 同名不同封面（同名异片）不误删。
    func dedupedItems() -> [Item] {
        var out: [Item] = []
        var byKey: [String: Int] = [:]
        func norm(_ t: String) -> String {
            t.lowercased().components(
                separatedBy: CharacterSet.alphanumerics.inverted).joined()
        }
        let feeWords = ["公开", "收费", "免费", "付费", "vip", "会员"]
        for item in self {
            let name = norm(item.title)
            var keys = ["id|" + item.id]
            if !name.isEmpty, let poster = item.poster, !poster.isEmpty {
                keys.append("np|" + name + "|" + poster)
            }
            let status = (item.status ?? "").lowercased()
            if !name.isEmpty, feeWords.contains(where: { status.contains($0) }) {
                keys.append("fee|" + name)
            }
            if let hit = keys.compactMap({ byKey[$0] }).first {
                // 已留收费卡、后到公开/免费卡时换公开那张
                let oldStatus = (out[hit].status ?? "").lowercased()
                if (oldStatus.contains("收费") || oldStatus.contains("付费")),
                   status.contains("公开") || status.contains("免费") {
                    out[hit] = item
                }
                continue
            }
            for k in keys { byKey[k] = out.count }
            out.append(item)
        }
        return out
    }
}
extension Array where Element == DetailResult.Source {
    /// 线路消歧：同 id 不同线路逐条保留、重复 id 后缀消歧
    /// （首条 id 原样保回传键，同 Variant 口径）
    func uniquedSourceIds() -> [Element] {
        // 资源重复：同线路名+同集表（id/集名）只留首条，
        // 描述/url 微差不再出两张一模一样的资源卡
        var seenCard = Set<String>()
        let deduped = filter { src in
            let key = src.name.lowercased().trimmingCharacters(in: .whitespaces)
                + "|" + src.episodes.map { $0.id + ":" + $0.name }.joined(separator: ",")
            return seenCard.insert(key).inserted
        }
        var seen = Set<String>()
        return deduped.map { src in
            var src = src
            if !seen.insert(src.id).inserted {
                var n = 2
                while !seen.insert("\(src.id)#\(n)").inserted { n += 1 }
                src.id = "\(src.id)#\(n)"
            }
            return src
        }
    }
}
extension Array where Element == DetailResult.Episode {
    func uniquedEpisodeIds() -> [Element] {
        // 同 id+同集名重复集只留首条（still/简介微差不重复出卡）；
        // 同 id 不同集名（多清晰度变体）保留
        var seenCard = Set<String>()
        let deduped = filter {
            seenCard.insert($0.id + "|" + $0.name.lowercased()
                .trimmingCharacters(in: .whitespaces)).inserted
        }
        var seen = Set<String>()
        return deduped.map { ep in
            var ep = ep
            if !seen.insert(ep.id).inserted {
                var n = 2
                while !seen.insert("\(ep.id)#\(n)").inserted { n += 1 }
                ep.id = "\(ep.id)#\(n)"
            }
            return ep
        }
    }
}

// 直播判定单一口径（监工 FAIL：守卫只认集数/名称猜）：真实字段优先——
// 模块显式 isLive > type 形态 > 时长（>0 必点播）> 流形态（rtmp/rtsp/.flv，
// m3u8 须带 duration<=0 哨兵才认，裸 m3u8 点播直播都有不猜，清单
// ENDLIST 判定归 StreamProbe）。名称段级判据只作详情层兜底，不单独
// 把点播片名判直播。集数不参与判定：直播间可多线路多「集」，
// 点播电影恒 1 集，拿集数当直播守卫两个方向都错。
enum LiveClassifier {
    static func boolValue(_ raw: String?) -> Bool? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !s.isEmpty else { return nil }
        if ["true", "1", "yes", "y", "on", "live", "直播"].contains(s) { return true }
        if ["false", "0", "no", "n", "off", "vod", "video"].contains(s) { return false }
        return nil
    }
    // 别名链取首个可解析值：旧版 isLive="unknown"/"" 非 nil 即遮蔽
    // is_live/live 别名（?? 只跳 nil 不跳不可解析），模块双写字段时
    // 真值被废值挡住、直播漏判。canonical 优先序不变：首个可解析胜。
    static func boolValue(firstOf raws: [String?]) -> Bool? {
        for raw in raws { if let v = boolValue(raw) { return v } }
        return nil
    }
    // type 别名链同理：type="" 遮蔽 streamType="live" 是同族残留
    static func firstNonEmpty(_ raws: [String?]) -> String? {
        for raw in raws {
            let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !s.isEmpty { return s }
        }
        return nil
    }
    // 时长别名链：duration="abc"/"nan" 遮蔽 durationSeconds 同族；
    // 非有限值（nan/inf）视为未报，不进判定（nan 比较恒假会静默废判据）
    static func firstDuration(_ raws: [String?]) -> Double? {
        for raw in raws {
            if let v = raw.flatMap(Double.init), v.isFinite { return v }
        }
        return nil
    }
    // 回放语境：直播回放/重播是点播，名称与 type 两层都先排除。
    // 旧版只靠「直播回放」不以直播结尾侥幸不判，「直播·回放」
    // 段级命中、type="live_replay" contains 直播、线路名 hasPrefix
    // 直播三路全误判直播（藏进度/倍速/选集，点播被锁）。
    static func isReplayText(_ s: String) -> Bool {
        let t = s.lowercased()
        return t.contains("回放") || t.contains("重播") || t.contains("replay")
    }
    // type 形态：live 系 true、点播系 false、其余（flv/hls/web 等容器/入口
    // 形态）nil 不定性，交下一层判据。web 是嗅探入口不是直播。
    static func typeIndicatesLive(_ raw: String?) -> Bool? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !s.isEmpty else { return nil }
        if isReplayText(s) { return false }
        if s == "live" || s == "livestream" || s == "live_stream" || s == "live-stream"
            || s == "livetv" || s == "live_tv" || s == "live-tv"
            || s.contains("直播") { return true }
        if ["vod", "video", "movie", "episode", "series", "web",
            "playback", "点播"].contains(s) { return false }
        return nil
    }
    // 名称段级判据（与 App 播放页同口径）：分隔段恰为直播/直播间或以
    // 直播/直播间结尾；片名中间带直播二字不误判，回放语境一律不判。
    static func nameIndicatesLive(_ raw: String?) -> Bool {
        guard let s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return false }
        if isReplayText(s) { return false }
        if s.hasSuffix("直播") || s.hasSuffix("直播间") { return true }
        let separators = CharacterSet(charactersIn: "·•|/\\-—–:：()（）[]【】 \t")
        return s.components(separatedBy: separators)
            .contains { $0 == "直播" || $0 == "直播间" }
    }
    static func urlIndicatesLive(_ urlString: String, duration: Double?) -> Bool {
        if let duration, duration > 0 { return false }
        let lower = urlString.lowercased()
        if lower.hasPrefix("rtmp://") || lower.hasPrefix("rtmps://")
            || lower.hasPrefix("rtsp://") { return true }
        // query 与 fragment 都剥：旧版只剥 ?，room.flv#t=0 后缀不命中漏判
        let path = lower.split(whereSeparator: { $0 == "?" || $0 == "#" })
            .first.map(String.init) ?? lower
        if path.hasSuffix(".flv") { return true }
        // m3u8 只在模块明示无时长（duration<=0 哨兵）时认直播；
        // 裸 m3u8 不猜，ENDLIST 有无由 StreamProbe 实探。
        if let duration, duration <= 0, path.hasSuffix(".m3u8") { return true }
        return false
    }
    static func classify(explicit: Bool?, type: String?, url: String?,
                         duration: Double?) -> Bool {
        if let explicit { return explicit }
        if let byType = typeIndicatesLive(type) { return byType }
        if let duration, duration > 0 { return false }
        guard let url else { return false }
        return urlIndicatesLive(url, duration: duration)
    }
    // 直播 FLV/RTMP 硬守卫（半糖录屏 2026-12-22）：重封装本地
    // EVENT 清单贴直播边缘起不来，粘性/卡顿记忆/自动降档一律
    // 不进重封装；本集显性手动选仍尊重。HLS 直播不在此列。
    static func isLiveStreamContainer(_ urlString: String) -> Bool {
        let lower = urlString.lowercased()
        if lower.hasPrefix("rtmp://") || lower.hasPrefix("rtmps://")
            || lower.hasPrefix("rtsp://") { return true }
        let path = lower.split(whereSeparator: { $0 == "?" || $0 == "#" })
            .first.map(String.init) ?? lower
        return path.hasSuffix(".flv")
    }
    static func remuxBlockedForLive(isLive: Bool, url: String,
                                    explicitManual: Bool) -> Bool {
        isLive && !explicitManual && isLiveStreamContainer(url)
    }
    // 过期重取封顶：同集最多 1 次（计数宿主 @State 跨视图重建
    // 保留），第二次直接错误页，不探测-重取循环。
    static func expiredRefetchAllowed(count: Int) -> Bool { count < 1 }
}

// 播放阶段文案人话单源：内部词（探测流形态/重封装/预缓冲）
// 不上屏，等待页统一过此映射（半糖录屏 2026-12-22）。
enum PlayerStageText {
    static func human(_ stage: String) -> String {
        if stage.hasPrefix("解析地址") { return "正在找播放地址…" }
        if stage.hasPrefix("探测流形态") || stage.hasPrefix("重封装中")
            || stage.hasPrefix("预缓冲") { return "正在准备播放…" }
        if stage.hasPrefix("链接已过期") { return "正在重新连接…" }
        return stage
    }
}

struct JSModule: Codable, Identifiable, Hashable {
    var id: String          // meta.id
    var name: String
    var version: String
    var icon: String?
    var code: String
    var sourceURL: String?
    var configSchemaJSON: String?
    var capabilities: [String]?
    var envPaths: [String]?
    var readme: String?
    var subscriptionId: String?
    var subscriptionName: String?
    var subscriptionURL: String?
    // Rex 契约元数据（1.2.0）：requiredVersion 能力门禁、contentType
    // 原生页套装、参数/动作声明 JSON（声明即生成设置 UI 与三档按钮）。
    // 全部可选带默认，旧 modules.json 缺键照常解码。
    var requiredVersion: String? = nil
    var contentType: String? = nil
    var paramsJSON: String? = nil
    var actionsJSON: String? = nil
    // i18n 词典落盘（片⑤集成）：meta 探针序列化 WidgetMetadata.i18n
    // 原样存，展示名走 displayName(language:)；可选带默认旧盘兼容
    var i18nJSON: String? = nil
    // 图片基址声明落盘（退修片①）：metadata 顶层 baseUrl/
    // imageBaseUrl（WidgetMetadata 或 hawk meta 同名）由导入探针
    // 带回落此字段，相对 posterPath/coverUrl/avatar 的解析基址
    // 第一来源。可选带默认，旧 modules.json 缺键照常解码；
    // 未声明=nil，不拼 link 域名不猜站方域名
    var baseUrl: String? = nil

    /// 模块图片基址（相对图解析用）：落盘 baseUrl 优先，其次
    /// 用户保存的同名参数值，最后声明默认值；全无/畸形=nil。
    /// 解析结果进程内缓存（键含声明与已存值，改配置即换键），
    /// 列表逐卡调用不重复解析声明 JSON
    var imageBaseURL: String? {
        let saved = UserDefaults.standard
            .dictionary(forKey: "moduleConfig.\(id)") ?? [:]
        let savedCandidate = Self.baseUrlKeys
            .compactMap { saved[$0] as? String }.first
        let key = [id, baseUrl ?? "", savedCandidate ?? "",
                   paramsJSON ?? "", actionsJSON ?? "",
                   configSchemaJSON ?? ""].joined(separator: "\u{1}")
        Self.imageBaseCacheLock.lock()
        if let hit = Self.imageBaseCache[key] {
            Self.imageBaseCacheLock.unlock()
            return hit
        }
        Self.imageBaseCacheLock.unlock()
        let resolved = Self.resolveImageBase(
            stored: baseUrl, savedConfig: saved,
            declarationJSONs: [paramsJSON, actionsJSON, configSchemaJSON])
        Self.imageBaseCacheLock.lock()
        if Self.imageBaseCache.count > 256 { Self.imageBaseCache = [:] }
        Self.imageBaseCache.updateValue(resolved, forKey: key)
        Self.imageBaseCacheLock.unlock()
        return resolved
    }
    private static var imageBaseCache: [String: String?] = [:]
    private static let imageBaseCacheLock = NSLock()
    /// 基址声明键名全集（metadata 顶层/参数名同认）
    static let baseUrlKeys = ["baseUrl", "baseURL",
                              "imageBaseUrl", "imageBaseURL"]

    /// 基址来源优先级单源（可单测）：落盘声明 > 已存参数值 >
    /// 声明默认值；每路过 validatedBase，畸形不遮蔽下一路
    static func resolveImageBase(stored: String?,
                                 savedConfig: [String: Any],
                                 declarationJSONs: [String?]) -> String? {
        if let v = PosterURLResolver.validatedBase(stored) { return v }
        for k in baseUrlKeys {
            if let v = PosterURLResolver.validatedBase(
                savedConfig[k] as? String) { return v }
        }
        for json in declarationJSONs {
            if let v = declaredImageBase(json: json) { return v }
        }
        return nil
    }

    /// 声明 JSON 里找基址默认值：顶层同名字段、globalParams
    /// 条目（name 命中取 value/首 placeholders.value，官方
    /// input 默认即首 placeholders）、configSchema 数组条目
    /// （key/name 命中取 value/default/defaultValue）
    static func declaredImageBase(json: String?) -> String? {
        guard let json,
              let obj = try? JSONSerialization.jsonObject(
                  with: Data(json.utf8)) else { return nil }
        func entryValue(_ e: [String: Any]) -> String? {
            if let v = PosterURLResolver.validatedBase(
                e["value"] as? String) { return v }
            if let v = PosterURLResolver.validatedBase(
                e["default"] as? String) { return v }
            if let v = PosterURLResolver.validatedBase(
                e["defaultValue"] as? String) { return v }
            let ph = (e["placeholders"] as? [[String: Any]])?.first
            return PosterURLResolver.validatedBase(ph?["value"] as? String)
        }
        if let dict = obj as? [String: Any] {
            for k in baseUrlKeys {
                if let v = PosterURLResolver.validatedBase(
                    dict[k] as? String) { return v }
            }
            let params = (dict["globalParams"] as? [[String: Any]]) ?? []
            for e in params
            where baseUrlKeys.contains(e["name"] as? String ?? "") {
                if let v = entryValue(e) { return v }
            }
        }
        if let arr = obj as? [[String: Any]] {
            for e in arr where baseUrlKeys.contains(
                (e["name"] as? String) ?? (e["key"] as? String) ?? "") {
                if let v = entryValue(e) { return v }
            }
        }
        return nil
    }

    /// 已落盘声明的契约诊断（监工 F5）：把 paramsJSON/actionsJSON
    /// 里落盘的 globalParams/modules/globalActions 拼回 metadata
    /// 形态过 ModuleValidator，诊断台/设置页可直接展示；
    /// 导入时拦截/提示属 ModuleStore 跨文件集成（见报告）。
    var contractDiagnostics: [ContractDiagnostic] {
        var metadata: [String: Any] = [
            "id": id, "title": name, "version": version,
        ]
        if let requiredVersion { metadata["requiredVersion"] = requiredVersion }
        // JSON 解析失败必须明示（旧版 continue 静默吞，落盘声明
        // 损坏时诊断台一片空白像没问题）；非对象形态同样明示。
        var parseIssues: [ContractDiagnostic] = []
        for (jsonField, json) in [("paramsJSON", paramsJSON),
                              ("actionsJSON", actionsJSON),
                              ("configSchemaJSON", configSchemaJSON)] {
            guard let json,
                  !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            guard let obj = (try? JSONSerialization.jsonObject(
                      with: Data(json.utf8))) as? [String: Any]
            else {
                parseIssues.append(ContractDiagnostic(
                    field: jsonField, issue: "落盘 JSON 解析失败或不是对象，声明已丢弃"))
                continue
            }
            for key in ["globalParams", "modules", "globalActions"]
            where metadata[key] == nil {
                if let v = obj[key] { metadata[key] = v }
            }
        }
        // 旧 Hamo 模块无 Rex 声明：不拿 Rex 必填项误报，只查已声明部分
        let isRexDeclared = requiredVersion != nil || contentType != nil
            || paramsJSON != nil || actionsJSON != nil
        if !isRexDeclared { return parseIssues }
        // modules 未落盘 ≠ 模块没声明入口：旧版注入空数组再报
        // 「入口列表缺失或为空」是假诊断。未落盘时不查 modules
        // 必填，只查已落盘的 params/actions 形态。落盘 null
        // （NSNull，合并声明无此字段时写 null）同未落盘，不误报。
        let modulesPersisted = metadata["modules"] != nil
            && !(metadata["modules"] is NSNull)
        return parseIssues + ModuleValidator.validate(
            metadata: metadata, requireModules: modulesPersisted)
    }

    /// i18n 展示名（监工 F5 接线）：词典 JSON 形态
    /// {"zh-Hant": {"原文": "译文"}}，无词典/无命中回原名。
    /// Rex 人物入口判定（1.2.2 四件）：认契约 modules[] 里
    /// type="person" 的声明，不靠 capabilities 猜（模块声明了
    /// person 入口但 capabilities 没写 person 时旧版点演员落
    /// TMDB 人物页、模块人物页永不达）。capabilities 只作旧
    /// Hamo 兜底。声明 JSON 损坏/无 modules 回 false 不误判。
    var hasPersonEntry: Bool {
        capabilities?.contains("person") == true
            || Self.personEntryDeclared(paramsJSON: paramsJSON,
                                        actionsJSON: actionsJSON)
    }
    static func personEntryDeclared(paramsJSON: String?,
                                    actionsJSON: String?) -> Bool {
        for raw in [paramsJSON, actionsJSON] {
            guard let raw,
                  let obj = (try? JSONSerialization.jsonObject(
                      with: Data(raw.utf8))) as? [String: Any],
                  let mods = obj["modules"] as? [[String: Any]]
            else { continue }
            if mods.contains(where: {
                ($0["type"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() == "person"
            }) { return true }
        }
        return false
    }
    /// 落盘词典版：模块列表/诊断台直接调，不再传词典参数
    func displayName(language: String) -> String {
        displayName(language: language, i18nJSON: i18nJSON)
    }
    func displayName(language: String, i18nJSON: String?) -> String {
        guard let i18nJSON,
              let dicts = (try? JSONSerialization.jsonObject(
                  with: Data(i18nJSON.utf8))) as? [String: [String: String]]
        else { return name }
        return ModuleI18n.translate(name, language: language, dictionaries: dicts)
    }
}

// 媒体库图标候选链（2026-12-22 录屏片2，G114）：真因不是别名
// 没认——合集清单 53 条 widgets 无一带 icon、模块代码 53 个仅
// 10 个写了 icon/iconurl 字面量（花猫写了 iconurl 故独有图），
// 其余 metadata 只有 site。刷新订阅无米下锅、已装 icon 落盘
// 为空永远补不上。候选链：落盘 icon → 代码 metadata 字面量
// icon/iconurl（已装未刷新也认）→ site/baseUrl 源站 favicon
// 三档（ico/apple-touch/png，PosterImage 兜底链逐档试，HTML
// 兜底页/403 解码失败自动落下一档）。纯派生不改落盘结构，
// 结果按 id+代码长+icon+baseUrl 缓存，列表逐格不重扫代码。
extension JSModule {
    /// 空串/纯空白 icon 归 nil：清单 icon:"" 落盘成空串会堵死
    /// 一切 `icon == nil` 回填判定（ASMRHoney icon:"" 实况）。
    static func normalizedIcon(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(
            in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// emoji/短文本形态 icon（非 URL 非 data 非相对路径）：
    /// 渲染走 Text，不进图片候选链也不被 favicon 覆盖。
    var libraryIconText: String? {
        guard let t = Self.normalizedIcon(icon), t.count <= 4,
              !t.contains("/"), !t.contains("."),
              !t.contains(":") else { return nil }
        return t
    }

    private enum IconCandidateCache {
        static var map: [String: [String]] = [:]
        static let lock = NSLock()
    }

    var libraryIconURLs: [String] {
        let key = [id, String(code.count), icon ?? "", baseUrl ?? ""]
            .joined(separator: "\u{1}")
        IconCandidateCache.lock.lock()
        if let hit = IconCandidateCache.map[key] {
            IconCandidateCache.lock.unlock()
            return hit
        }
        IconCandidateCache.lock.unlock()
        let derived = Self.deriveIconCandidates(
            icon: icon, code: code, baseUrl: baseUrl)
        IconCandidateCache.lock.lock()
        if IconCandidateCache.map.count > 512 {
            IconCandidateCache.map = [:]
        }
        IconCandidateCache.map[key] = derived
        IconCandidateCache.lock.unlock()
        return derived
    }

    static func deriveIconCandidates(icon: String?, code: String,
                                     baseUrl: String?) -> [String] {
        let segment = metadataSegment(code)
        let siteLiteral = literalValue(
            in: segment,
            keys: ["site", "baseUrl", "baseURL",
                   "imageBaseUrl", "imageBaseURL"])
        let codeIcon = literalValue(
            in: segment,
            keys: ["iconurl", "iconUrl", "iconURL", "icon"])
        let base = [siteLiteral, baseUrl]
            .compactMap { validatedOrigin($0) }.first
        var out: [String] = []
        func append(_ candidate: String?) {
            guard let candidate, !out.contains(candidate) else { return }
            out.append(candidate)
        }
        append(resolvedIcon(icon, base: base))
        append(resolvedIcon(codeIcon, base: base))
        if let base, !isMisbrandHost(base) {
            for path in ["/favicon.ico", "/apple-touch-icon.png",
                         "/favicon.png"] {
                append(base + path)
            }
        }
        return out
    }

    /// metadata 区：WidgetMetadata 起 6000 字、截到 modules 数组
    /// 前（入口级 iconurl/site 不冒充模块图标）；无 WidgetMetadata
    /// 的 hawk 形态认代码头 6000 字同口径截断。
    private static func metadataSegment(_ code: String) -> String {
        var start = code.startIndex
        if let re = RegexCache.regex("WidgetMetadata\\s*="),
           let m = re.firstMatch(
               in: code,
               range: NSRange(code.startIndex..., in: code)),
           let r = Range(m.range, in: code) {
            start = r.lowerBound
        }
        let end = code.index(start, offsetBy: 6000,
                             limitedBy: code.endIndex) ?? code.endIndex
        var segment = String(code[start..<end])
        if let re = RegexCache.regex(
               "[\"']?modules[\"']?\\s*:\\s*\\["),
           let m = re.firstMatch(
               in: segment,
               range: NSRange(segment.startIndex..., in: segment)),
           let r = Range(m.range, in: segment) {
            segment = String(segment[..<r.lowerBound])
        }
        return segment
    }

    /// metadata 字面量字段：键可带引号（JSON 式 "site":）、值须
    /// 引号字符串；变量形态（site: HOST）不认、不猜。键名前不
    /// 许粘标识符字符，防 myicon/siteKey 误命中。
    private static func literalValue(in segment: String,
                                     keys: [String]) -> String? {
        for key in keys {
            let pattern = "(?<![A-Za-z0-9_$])[\"']?" + key
                + "[\"']?\\s*:\\s*[\"']([^\"']+)[\"']"
            guard let re = RegexCache.regex(pattern),
                  let m = re.firstMatch(
                      in: segment,
                      range: NSRange(segment.startIndex...,
                                     in: segment)),
                  m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: segment)
            else { continue }
            if let v = normalizedIcon(String(segment[r])) {
                return v
            }
        }
        return nil
    }

    /// icon 形态归一：data/image 直通、绝对 http(s) 直通、协议
    /// 相对补 https、相对路径按 site/baseUrl 源站解析；emoji/
    /// 短文本与异 scheme 回 nil 不进图片链。
    private static func resolvedIcon(_ raw: String?,
                                     base: String?) -> String? {
        guard let t = normalizedIcon(raw) else { return nil }
        if t.hasPrefix("data:image") || t.hasPrefix("image://") {
            return t
        }
        if t.hasPrefix("//") { return "https:" + t }
        if let u = URL(string: t), let scheme = u.scheme?.lowercased(),
           scheme == "http" || scheme == "https", u.host != nil {
            return t
        }
        guard t.contains("/") || t.contains("."),
              !t.contains(":"), let base,
              let baseURL = URL(string: base),
              let joined = URL(string: t, relativeTo: baseURL)?
                  .absoluteURL,
              joined.host != nil else { return nil }
        return joined.absoluteString
    }

    private static func validatedOrigin(_ raw: String?) -> String? {
        guard let t = normalizedIcon(raw),
              let comps = URLComponents(string: t),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty else { return nil }
        var origin = scheme + "://" + host
        if let port = comps.port { origin += ":\(port)" }
        return origin
    }

    /// site 指向代码仓/网盘而非站方本身时不拼 favicon，
    /// 免媒体库挂 GitHub/Drive 标志冒充模块图标（聚合弹幕/
    /// 다현/ONE 实况）；这类模块维持默认符号或等模块补 iconurl。
    private static func isMisbrandHost(_ origin: String) -> Bool {
        guard let host = URLComponents(string: origin)?.host?
            .lowercased() else { return true }
        return host == "github.com" || host == "drive.google.com"
            || host.hasSuffix(".github.io")
    }
}

// Rex 入口枚举子分类（2026-12-22 溏心次元分类空）：video 入口
// 的分类型 enumeration 选项作二级 chip，子 id 编码入口/参数/值，
// 宿主 resolve/compose 解码注入枚举参数。纯函数单源，测试直达。
enum RexEnumChild {
    static let separator = "\u{1F}"
    static func childId(entryId: String, param: String,
                        value: String) -> String {
        [entryId, param, value].joined(separator: separator)
    }
    static func parse(_ id: String)
        -> (entryId: String, param: String, value: String)? {
        let parts = id.split(separator: "\u{1F}",
                             maxSplits: 2,
                             omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty,
              !parts[1].isEmpty else { return nil }
        return (String(parts[0]), String(parts[1]),
                String(parts[2]))
    }
    /// 枚举值域校验：值不在选项内（调用方传入口 id/旧保存值/
    /// 声明默认写错）回落首选项，不把越界值喂模块致分类空。
    static func sanitized(_ value: String?,
                          options: [String]) -> String? {
        guard let first = options.first else { return value }
        guard let value, options.contains(value) else {
            return first
        }
        return value
    }
}

struct Category: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var filters: [Filter]?
    // 二级分类（FEAT-05）：官方协议二级靠 filters，宿主另容忍 children/subcategories
    // 分类树，模块按站方栏目给树时渲染第二行，点子分类以子 id 调 category
    var children: [Category]?
    enum CodingKeys: String, CodingKey { case id, name, filters, filter, children, subcategories }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.flexString(.name) ?? ""
        id = nonEmptyId(c.flexString(.id),
                        fallback: nonEmptyId(name, fallback: UUID().uuidString))
        // 别名空集合不遮蔽真值：filters:[] 时落 filter 别名，
        // children:[] 时落 subcategories（旧版 [] 非 nil 即遮蔽）
        filters = [((try? c.decodeIfPresent([Filter].self, forKey: .filters)) ?? nil),
                   ((try? c.decodeIfPresent([Filter].self, forKey: .filter)) ?? nil)]
            .compactMap { $0 }.first { !$0.isEmpty }?.dedupedById()
        children = [((try? c.decodeIfPresent([Category].self, forKey: .children)) ?? nil),
                    ((try? c.decodeIfPresent([Category].self, forKey: .subcategories)) ?? nil)]
            .compactMap { $0 }.first { !$0.isEmpty }?.dedupedById()
    }
    // 手写 encode 只编 canonical 键：CodingKeys 含别名 case（filter/subcategories）
    // 无存储属性，合成 Encodable 编不过（监工 00:49 编译阻断）
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
        try c.encodeIfPresent(filters, forKey: .filters)
        try c.encodeIfPresent(children, forKey: .children)
    }
    struct Filter: Codable, Identifiable, Hashable {
        var key: String
        var name: String
        var options: [Option]
        var id: String { key }
        enum CodingKeys: String, CodingKey { case key, name, options, value }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.flexString(.name) ?? ""
            key = nonEmptyId(c.flexString(.key),
                             fallback: nonEmptyId(name, fallback: UUID().uuidString))
            if name.isEmpty { name = key }
            // 官方 options:[{value,name}]；容忍猫源式 value:[{n,v}]
            options = ([((try? c.decodeIfPresent([Option].self, forKey: .options)) ?? nil),
                        ((try? c.decodeIfPresent([Option].self, forKey: .value)) ?? nil)]
                .compactMap { $0 }.first { !$0.isEmpty } ?? [])
                .dedupedById()
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(key, forKey: .key); try c.encode(name, forKey: .name)
            try c.encode(options, forKey: .options)
        }
        struct Option: Codable, Identifiable, Hashable {
            var value: String
            var name: String
            var id: String { value + "|" + name }
            enum CodingKeys: String, CodingKey { case value, name, v, n }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                value = c.flexString(.value) ?? c.flexString(.v) ?? ""
                name = c.flexString(.name) ?? c.flexString(.n) ?? value
            }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(value, forKey: .value); try c.encode(name, forKey: .name)
            }
        }
    }
}

/// 图片请求头合并单源（1.2.2 四件 customHeaders 附图）：
/// 条目/详情 customHeaders 是 Rex 契约「播放与图片加载附带」，
/// 旧版 PosterImage 只认 URL 内嵌 @Referer= 后缀，防盗链封面
/// 整屏 403。合并口径：customHeaders 打底，URL 内嵌头是单图
/// 特指、同名覆盖；键大小写不敏感去重（后者胜）；空值不附带。
/// 指纹进缓存键防同 URL 不同头串图。
enum ImageHeaderPolicy {
    static func merged(custom: [String: String]?,
                       embedded: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        var seen: [String: String] = [:]
        for dict in [custom ?? [:], embedded] {
            for (k, v) in dict {
                let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
                let val = v.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !val.isEmpty else { continue }
                if let old = seen[key.lowercased()] { out[old] = nil }
                seen[key.lowercased()] = key
                out[key] = val
            }
        }
        return out
    }
    static func fingerprint(_ headers: [String: String]) -> String {
        headers.keys.sorted { $0.lowercased() < $1.lowercased() }
            .map { "\($0)=\(headers[$0] ?? "")" }
            .joined(separator: "&")
    }
}

struct Item: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    enum CodingKeys: String, CodingKey {
        case id, title, poster, backdrop, summary, status, genres, ref, aspectRatio
        case type, streamType, isLive, is_live, live
        // Rex 条目全表（1.2.0）：图片/信息/播放/关联，旧字段并存
        case subtitle, description, releaseDate, mediaType, rating, genreTitle
        case genreItems, peoples, language, link, season, episode
        case posterPath, coverUrl, coverRatio, backdropPath, backdropPaths, detailPoster
        case videoUrl, duration, durationText, previewUrl, trailers, playerType
        case customHeaders, headers, externalSubtitles, episodeItems, childItems
        case relatedItems, tmdbId, imdbId, airDate, runtime
        case actions, droppedFields, cast, director, directors
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = c.flexString(.id)
        id = nonEmptyId(rawId, fallback: UUID().uuidString)
        title = c.flexString(.title) ?? ""
        // Rex 图片链归一进旧字段：posterPath/coverUrl/detailPoster 任一
        // 喂 poster，backdropPath/backdropPaths 喂 backdrop，
        // 壳只认一份不各拼各的（空串/代码串不遮蔽，监工 F3）
        // 原始字段同口径清洗（监工 F3）：头图链直读 detailPoster/
        // coverUrl/backdropPaths，代码串不得进链遮蔽有效兜底
        backdropPaths = PeopleCleaner.cleanAvatarList(c.stringList(.backdropPaths))
        // 逐候选清洗取首个有效（监工 F3）：旧版 cleanAvatar(
        // firstString([...])) 首个非空是代码串时整链回 nil，
        // 有效 coverUrl/detailPoster 被遮蔽；backdrop 逐个试
        // backdropPaths 全表，不只首条
        poster = PeopleCleaner.firstCleanAvatar(
            [c.flexString(.poster), c.flexString(.posterPath),
             c.flexString(.coverUrl), c.flexString(.detailPoster)])
        backdrop = PeopleCleaner.firstCleanAvatar(
            [c.flexString(.backdrop), c.flexString(.backdropPath)]
                + (backdropPaths ?? []).map { $0 as String? })
        // 封面空白兜底：poster/backdrop 互喂，卡面只认 poster 不空白
        if poster == nil { poster = backdrop }
        if backdrop == nil { backdrop = poster }
        detailPoster = PeopleCleaner.cleanAvatar(c.flexString(.detailPoster))
        coverUrl = PeopleCleaner.cleanAvatar(c.flexString(.coverUrl))
        summary = c.firstString([.summary, .description])
        description = c.flexString(.description)
        subtitle = c.flexString(.subtitle)
        status = c.flexString(.status)
        releaseDate = c.flexString(.releaseDate)
        mediaType = c.flexString(.mediaType)
        rating = c.flexDouble([.rating]).flatMap { $0 > 0 ? $0 : nil }
        genreTitle = c.flexString(.genreTitle)
        genreItems = (try? c.decodeIfPresent([GenreItem].self, forKey: .genreItems)) ?? nil
        genreItems = genreItems?.dedupedById()
        // genres:[] 是空集合不是真值，不遮蔽 genreItems 兜底
        genres = c.stringList(.genres).flatMap { list -> [String]? in
            let cleaned = list.compactMap { PeopleCleaner.cleanName($0) }
            return cleaned.isEmpty ? nil : cleaned
        } ?? genreItems?.compactMap { PeopleCleaner.cleanName($0.title) }
        if genres?.isEmpty == true { genres = nil }
        // peoples/cast/director 字符串形态同详情口径清洗合并
        var mergedPeoples: [DetailResult.CastMember] = []
        var seenPeople = Set<String>()
        for var member in (c.castList(.director) ?? [])
            + (c.castList(.directors) ?? []) {
            if member.character == nil { member.character = "导演" }
            if seenPeople.insert(member.name).inserted { mergedPeoples.append(member) }
        }
        for member in (c.castList(.peoples) ?? []) + (c.castList(.cast) ?? [])
        where seenPeople.insert(member.name).inserted {
            mergedPeoples.append(member)
        }
        peoples = mergedPeoples.isEmpty ? nil : mergedPeoples
        language = c.flexString(.language)
        link = c.flexString(.link)
        season = c.flexInt([.season]); episode = c.flexInt([.episode])
        tmdbId = c.flexString(.tmdbId); imdbId = c.flexString(.imdbId)
        airDate = c.flexString(.airDate)
        runtime = c.flexInt([.runtime])
        videoUrl = MemoryPlaylist.materialize(c.flexString(.videoUrl))
        duration = c.flexDouble([.duration])
        durationText = c.flexString(.durationText)
        previewUrl = c.flexString(.previewUrl)
        trailers = (try? c.decodeIfPresent([TrailerItem].self, forKey: .trailers)) ?? nil
        playerType = PlayerTypeHint.parse(c.flexString(.playerType))
        customHeaders = c.flexStringDict(.customHeaders) ?? c.flexStringDict(.headers)
        externalSubtitles = (try? c.decodeIfPresent([RexExternalSubtitle].self,
                                                    forKey: .externalSubtitles)) ?? nil
        externalSubtitles = externalSubtitles?.dedupedSubtitles()
        episodeItems = (try? c.decodeIfPresent([DetailResult.Episode].self,
                                               forKey: .episodeItems)) ?? nil
        episodeItems = episodeItems?.uniquedEpisodeIds()
        childItems = (try? c.decodeIfPresent([Item].self, forKey: .childItems)) ?? nil
        childItems = childItems?.dedupedChildItems()
        relatedItems = (try? c.decodeIfPresent([Item].self, forKey: .relatedItems)) ?? nil
        relatedItems = relatedItems?.dedupedItems()
        ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
        aspectRatio = c.flexDouble([.aspectRatio, .coverRatio])
        // type 不吃 mediaType（监工 F4）：mediaType 是 tv/movie 媒体形态，
        // 混进 type 会污染直播判定与上下文 type 口径，两字段分开存
        type = LiveClassifier.firstNonEmpty([c.flexString(.type), c.flexString(.streamType)])
        actions = (try? c.decodeIfPresent([ItemAction].self, forKey: .actions)) ?? nil
        actions = actions?.dedupedById()
        isLive = LiveClassifier.boolValue(firstOf: [c.flexString(.isLive),
                                          c.flexString(.is_live), c.flexString(.live)])
        // 公开/收费重复标签清洗：status 内重复段去重，subtitle/
        // genreTitle 与 status 同词整段丢，标题尾巴同词标签剥掉
        if let rawStatus = status {
            var seenTok = Set<String>()
            let toks = rawStatus.components(
                separatedBy: CharacterSet(charactersIn: "·•|/、,， "))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && seenTok.insert($0).inserted }
            status = toks.isEmpty ? nil : toks.joined(separator: "·")
            if let sub = subtitle?.trimmingCharacters(in: .whitespaces),
               toks.contains(sub) { subtitle = nil }
            if let gt = genreTitle?.trimmingCharacters(in: .whitespaces),
               toks.contains(gt) { genreTitle = nil }
            for tok in toks {
                for suffix in ["[\(tok)]", "（\(tok)）", "(\(tok))",
                               "·\(tok)", " \(tok)"] where title.hasSuffix(suffix) {
                    title = String(title.dropLast(suffix.count))
                        .trimmingCharacters(in: .whitespaces)
                }
            }
        }
        // 字段存在但形态错被丢弃的记诊断（Rex：丢弃必标明）。
        // null/空数组是「未报/无内容」不误报（监工 F5）；标量形态错
        // （rating/playerType/customHeaders 等）同样记，不静默 nil。
        droppedFields = (try? c.decodeIfPresent([String].self,
                                                forKey: .droppedFields)) ?? nil ?? []
        func note(_ name: String, _ ok: Bool) {
            if !ok, !droppedFields.contains(name) { droppedFields.append(name) }
        }
        // id/type 是 Rex 条目必填（监工 F4）：缺失合成临时 id 也必须
        // 记诊断，不静默造 UUID 冒充模块给了 id
        if LiveClassifier.firstNonEmpty([rawId]) == nil { note("id", false) }
        if type == nil { note("type", false) }
        for key in [CodingKeys.genreItems, .peoples, .trailers, .externalSubtitles,
                    .episodeItems, .childItems, .relatedItems, .backdropPaths, .actions]
        where c.presentNonNull(key) {
            let ok: Bool
            switch key {
            case .genreItems: ok = genreItems != nil
            case .peoples: ok = peoples != nil || c.isEmptyArray(.peoples)
            case .trailers: ok = trailers != nil
            case .externalSubtitles: ok = externalSubtitles != nil
            case .episodeItems: ok = episodeItems != nil
            case .childItems: ok = childItems != nil
            case .relatedItems: ok = relatedItems != nil
            case .actions: ok = actions != nil
            default: ok = backdropPaths != nil
            }
            note(key.stringValue, ok)
        }
        if c.presentNonNull(.rating) { note("rating", c.flexDouble([.rating]) != nil) }
        if c.presentNonNull(.duration) { note("duration", duration != nil) }
        if c.presentNonNull(.aspectRatio) || c.presentNonNull(.coverRatio) {
            note("aspectRatio", aspectRatio != nil)
        }
        if c.presentNonNull(.season) { note("season", season != nil) }
        if c.presentNonNull(.episode) { note("episode", episode != nil) }
        if c.presentNonNull(.runtime) { note("runtime", runtime != nil) }
        if let raw = c.flexString(.playerType),
           !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            note("playerType", playerType != nil)
        }
        if c.presentNonNull(.customHeaders) || c.presentNonNull(.headers) {
            note("customHeaders", customHeaders != nil)
        }
        if c.presentNonNull(.isLive) || c.presentNonNull(.is_live)
            || c.presentNonNull(.live) {
            note("isLive", isLive != nil)
        }
        if c.presentNonNull(.genres) {
            note("genres", c.stringList(.genres) != nil)
        }
        // 显式直播归一进 status：详情页 isLiveDetail 已认 item.status，
        // 不改 App 也能让「进入直播/直播线路」在详情层成立。
        if isLiveContent, status?.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
            status = "直播"
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(backdrop, forKey: .backdrop)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(ref, forKey: .ref)
        try c.encodeIfPresent(aspectRatio, forKey: .aspectRatio)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(isLive, forKey: .isLive)
        try c.encodeIfPresent(subtitle, forKey: .subtitle)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(releaseDate, forKey: .releaseDate)
        try c.encodeIfPresent(mediaType, forKey: .mediaType)
        try c.encodeIfPresent(rating, forKey: .rating)
        try c.encodeIfPresent(genreTitle, forKey: .genreTitle)
        try c.encodeIfPresent(genreItems, forKey: .genreItems)
        try c.encodeIfPresent(peoples, forKey: .peoples)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encodeIfPresent(link, forKey: .link)
        try c.encodeIfPresent(season, forKey: .season)
        try c.encodeIfPresent(episode, forKey: .episode)
        try c.encodeIfPresent(backdropPaths, forKey: .backdropPaths)
        try c.encodeIfPresent(detailPoster, forKey: .detailPoster)
        try c.encodeIfPresent(coverUrl, forKey: .coverUrl)
        try c.encodeIfPresent(videoUrl, forKey: .videoUrl)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(durationText, forKey: .durationText)
        try c.encodeIfPresent(previewUrl, forKey: .previewUrl)
        try c.encodeIfPresent(trailers, forKey: .trailers)
        try c.encodeIfPresent(playerType, forKey: .playerType)
        try c.encodeIfPresent(customHeaders, forKey: .customHeaders)
        try c.encodeIfPresent(externalSubtitles, forKey: .externalSubtitles)
        try c.encodeIfPresent(episodeItems, forKey: .episodeItems)
        try c.encodeIfPresent(childItems, forKey: .childItems)
        try c.encodeIfPresent(relatedItems, forKey: .relatedItems)
        try c.encodeIfPresent(tmdbId, forKey: .tmdbId)
        try c.encodeIfPresent(imdbId, forKey: .imdbId)
        try c.encodeIfPresent(airDate, forKey: .airDate)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(actions, forKey: .actions)
        if !droppedFields.isEmpty {
            try c.encode(droppedFields, forKey: .droppedFields)
        }
    }
    var poster: String?
    var backdrop: String?
    var summary: String?
    var status: String?
    var genres: [String]?
    var ref: JSONValue?
    var aspectRatio: Double?
    // 模块自报形态（直播判定真实字段）：type/isLive 缺失为 nil，不靠标题猜
    var type: String? = nil
    var isLive: Bool? = nil
    // Rex 条目全表字段（缺失为 nil，壳有才显不编造）
    var subtitle: String? = nil
    var description: String? = nil
    var releaseDate: String? = nil
    var mediaType: String? = nil
    var rating: Double? = nil
    var genreTitle: String? = nil
    var genreItems: [GenreItem]? = nil
    var peoples: [DetailResult.CastMember]? = nil
    var language: String? = nil
    var link: String? = nil
    var season: Int? = nil
    var episode: Int? = nil
    var backdropPaths: [String]? = nil
    var detailPoster: String? = nil
    var coverUrl: String? = nil
    var videoUrl: String? = nil
    var duration: Double? = nil
    var durationText: String? = nil
    var previewUrl: String? = nil
    var trailers: [TrailerItem]? = nil
    var playerType: PlayerTypeHint? = nil
    var customHeaders: [String: String]? = nil
    var externalSubtitles: [RexExternalSubtitle]? = nil
    var episodeItems: [DetailResult.Episode]? = nil
    var childItems: [Item]? = nil
    var relatedItems: [Item]? = nil
    var tmdbId: String? = nil
    var imdbId: String? = nil
    var airDate: String? = nil
    var runtime: Int? = nil
    var actions: [ItemAction]? = nil
    var droppedFields: [String] = []
    var isLiveContent: Bool {
        LiveClassifier.classify(explicit: isLive, type: type, url: nil, duration: nil)
    }
    /// Rex 人物条目判定（1.2.2 四件）：type/mediaType 任一为
    /// person 即人物条目，点开走模块人物页不走普通详情。
    var isPersonItem: Bool {
        [type, mediaType].contains {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() == "person"
        }
    }
    /// 字段存在性诊断：诊断台逐项明示，空壳不再靠真机猜
    var contractDiagnostics: [ContractDiagnostic] {
        var out = droppedFields.map { field in
            ContractDiagnostic(field: field, issue: field == "id"
                ? "缺失（已合成临时 id，详情/取流键不可靠）"
                : field == "type" ? "缺失（Rex 条目必填）"
                : "字段形态错误已丢弃")
        }
        if id.trimmingCharacters(in: .whitespaces).isEmpty,
           !droppedFields.contains("id") {
            out.append(ContractDiagnostic(field: "id", issue: "缺失"))
        }
        if type == nil, !droppedFields.contains("type") {
            out.append(ContractDiagnostic(field: "type", issue: "缺失（Rex 条目必填）"))
        }
        if title.trimmingCharacters(in: .whitespaces).isEmpty {
            out.append(ContractDiagnostic(field: "title", issue: "缺失"))
        }
        if poster == nil { out.append(ContractDiagnostic(field: "posterPath/coverUrl", issue: "缺失")) }
        if backdrop == nil { out.append(ContractDiagnostic(field: "backdropPath", issue: "缺失")) }
        if summary == nil { out.append(ContractDiagnostic(field: "description", issue: "缺失")) }
        return out
    }
    init(id: String, title: String, poster: String? = nil) {
        self.id = id; self.title = title; self.poster = poster
    }
}

struct HomeResult: Codable {
    var categories: [Category]
    var items: [Item]
    var filters: [Category.Filter]?
    enum CodingKeys: String, CodingKey { case categories, items, filters }
    init(from decoder: Decoder) throws {
        // Rex loadHome 回 [条目] 数组形态（监工 F1）：归一进 items，
        // 无分类/筛选（分区由入口声明给，不在此编造）
        if RexArrayForm.isArray(decoder) {
            categories = []
            items = try decoder.singleValueContainer()
                .decode([Item].self).dedupedItems()
            filters = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categories = try c.strictArray([Category].self, .categories).dedupedById()
        items = try c.strictArray([Item].self, .items).dedupedItems()
        filters = (try? c.decodeIfPresent([Category.Filter].self, forKey: .filters) ?? nil)?
            .dedupedById()
        if filters?.isEmpty == true { filters = nil }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(categories, forKey: .categories)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(filters, forKey: .filters)
    }
}

struct ListResult: Codable {
    var items: [Item]
    var page: Int
    var categories: [Category]?
    var filters: [Category.Filter]?
    enum CodingKeys: String, CodingKey { case items, page, categories, filters }
    init(from decoder: Decoder) throws {
        // Rex search/category 回 [条目] 数组形态同归一（监工 F1）
        if RexArrayForm.isArray(decoder) {
            items = try decoder.singleValueContainer()
                .decode([Item].self).dedupedItems()
            page = 1; categories = nil; filters = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.strictArray([Item].self, .items).dedupedItems()
        // 页码钳制：模块回 0/负数/超大数不进分页状态机（Int 解析失败已回 1）
        page = max(1, Int(c.flexString(.page) ?? "") ?? 1)
        categories = (try? c.decodeIfPresent([Category].self, forKey: .categories) ?? nil)?
            .dedupedById()
        filters = (try? c.decodeIfPresent([Category.Filter].self, forKey: .filters) ?? nil)?
            .dedupedById()
        if filters?.isEmpty == true { filters = nil }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items); try c.encode(page, forKey: .page)
        try c.encodeIfPresent(categories, forKey: .categories)
        try c.encodeIfPresent(filters, forKey: .filters)
    }
}

struct DetailResult: Codable {
    var id: String
    var title: String
    var poster: String?
    var backdrop: String?
    var previewPoster: String?
    var summary: String?
    var year: String?
    var status: String?
    var genres: [String]?
    // 站方评分（模块可选给）：rating/score/vote_average 任一，豆瓣分 doubanRating
    var rating: Double?
    var doubanRating: Double?
    var actors: [String]?
    var cast: [CastMember]?
    // Rex 详情全表（1.2.0）：缺失为 nil，壳有才显；peoples 归一进 cast、
    // backdropPaths 喂剧照行、relatedItems 喂相似行、episodeItems 无
    // sources 时合成一条线路（Rex 详情只给分集不给线路的形态）
    var subtitle: String? = nil
    var description: String? = nil
    var releaseDate: String? = nil
    var mediaType: String? = nil
    var duration: Double? = nil
    var runtime: Int? = nil
    var language: String? = nil
    var genreTitle: String? = nil
    var genreItems: [GenreItem]? = nil
    var backdropPaths: [String]? = nil
    var detailPoster: String? = nil
    var coverUrl: String? = nil
    var relatedItems: [Item]? = nil
    var childItems: [Item]? = nil
    var episodeItems: [Episode]? = nil
    var trailers: [TrailerItem]? = nil
    var previewUrl: String? = nil
    var playerType: PlayerTypeHint? = nil
    var continuousPlay: Bool? = nil
    var customHeaders: [String: String]? = nil
    var externalSubtitles: [RexExternalSubtitle]? = nil
    var link: String? = nil
    var tmdbId: String? = nil
    var imdbId: String? = nil
    var season: Int? = nil
    var episode: Int? = nil
    var airDate: String? = nil
    var videoUrl: String? = nil
    // 宿主注入的 loadResource 声明判定（JSModuleHost 按
    // stream 入口/capabilities 查得后写 merlinLoadResourceDeclared，
    // 模块自报同名键会被宿主覆盖/清除）：true 已声明、
    // false 已知未声明、nil 未知（旧缓存/旧模块兼容合成）。
    // link-only 合成认此判定，未声明不造假播放键。
    var loadResourceDeclared: Bool? = nil
    var droppedFields: [String] = []
    // id/name 走 FlexString：模块回数值 id 不整表解码失败（P0-13 同类）
    struct CastMember: Codable, Hashable {
        var id: String?; var name: String; var avatar: String?; var character: String?; var ref: JSONValue?
        // Rex peoples 可带 type/mediaType:"person" 与 customHeaders
        // （头像防盗链头）；旧版解码丢弃，人物判定与附图都无据
        var type: String? = nil; var mediaType: String? = nil
        var link: String? = nil
        var customHeaders: [String: String]? = nil
        var isPersonMember: Bool {
            [type, mediaType].contains {
                $0?.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() == "person"
            }
        }
        // Rex peoples:[{id,title,avatar,role}] 别名归一进 name/character
        enum CodingKeys: String, CodingKey {
            case id, name, avatar, character, ref, title, role
            case avatarUrl, profile, image, job
            case type, mediaType, customHeaders, headers, link
        }
        init(name: String, avatar: String? = nil, character: String? = nil) {
            self.name = PeopleCleaner.cleanName(name) ?? ""
            self.avatar = PeopleCleaner.cleanAvatar(avatar)
            self.character = PeopleCleaner.cleanRole(character)
        }
        init(from decoder: Decoder) throws {
            // 字符串元素形态："张三" / "[a=cr:{...}]" 只抽真名
            if let single = try? decoder.singleValueContainer(),
               let raw = try? single.decode(String.self) {
                id = nil; avatar = nil; character = nil; ref = nil
                type = nil; mediaType = nil; customHeaders = nil; link = nil
                name = PeopleCleaner.names(from: raw).first ?? ""
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexString(.id)
            if id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { id = nil }
            name = PeopleCleaner.cleanName(c.firstString([.name, .title])) ?? ""
            avatar = PeopleCleaner.cleanAvatar(
                c.firstString([.avatar, .avatarUrl, .profile, .image]))
            character = PeopleCleaner.cleanRole(
                c.firstString([.character, .role]))
            if character == nil,
               let job = c.flexString(.job)?.lowercased(),
               job.contains("director") || job.contains("导演") {
                character = "导演"
            }
            ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
            type = c.flexString(.type); mediaType = c.flexString(.mediaType)
            customHeaders = c.flexStringDict(.customHeaders)
                ?? c.flexStringDict(.headers)
            link = c.flexString(.link)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encodeIfPresent(avatar, forKey: .avatar)
            try c.encodeIfPresent(character, forKey: .character)
            try c.encodeIfPresent(ref, forKey: .ref)
            try c.encodeIfPresent(type, forKey: .type)
            try c.encodeIfPresent(mediaType, forKey: .mediaType)
            try c.encodeIfPresent(customHeaders, forKey: .customHeaders)
            try c.encodeIfPresent(link, forKey: .link)
        }
    }
    var sources: [Source]
    // 模块自报形态（直播判定真实字段，旧版详情解码直接丢弃、只剩名称猜）
    var type: String? = nil
    var isLive: Bool? = nil
    // 详情层直播判定：显式 isLive/type 优先；无自报才看 status/genres/
    // 线路名段级形态。集数不参与（多线路直播间 epCount>1 也判直播，
    // 单集电影 epCount==1 不误判）。显式 isLive=false 压名称兜底。
    var isLiveContent: Bool {
        if let isLive { return isLive }
        if let byType = LiveClassifier.typeIndicatesLive(type) { return byType }
        if LiveClassifier.nameIndicatesLive(status) { return true }
        if (genres ?? []).contains(where: { LiveClassifier.nameIndicatesLive($0) }) {
            return true
        }
        return sources.contains {
            // hasPrefix 认「直播线路」类段级不命中的线路名，但回放
            // 线路（直播回放线路）是点播，须与 nameIndicatesLive 同排除
            LiveClassifier.nameIndicatesLive($0.name)
                || ($0.name.hasPrefix("直播") && !LiveClassifier.isReplayText($0.name))
        }
    }
    enum CodingKeys: String, CodingKey {
        case id, title, poster, backdrop, previewPoster, summary, year, status, genres, actors, cast, sources
        case rating, score, vote_average, doubanRating, douban_score
        case type, streamType, isLive, is_live, live
        case subtitle, description, releaseDate, mediaType, duration, runtime, language
        case genreTitle, genreItems, peoples, backdropPath, backdropPaths, detailPoster
        case posterPath, coverUrl, relatedItems, childItems, episodeItems, trailers
        case previewUrl, playerType, continuousPlay, customHeaders, headers
        case externalSubtitles, link, tmdbId, imdbId, season, episode, airDate
        case videoUrl, droppedFields, director, directors
        case merlinLoadResourceDeclared
    }
    init(from decoder: Decoder) throws {
        // Rex loadDetail 回 [详情条目] 数组形态（监工 F1）：取首条；
        // 空数组人话错（旧版 keyed 解码直接挂且错误不可读）
        if RexArrayForm.isArray(decoder) {
            let arr = try decoder.singleValueContainer()
                .decode([DetailResult].self)
            guard let first = arr.first else {
                throw RexArrayForm.emptyError("loadDetail")
            }
            self = first
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.flexString(.title) ?? ""
        let rawId = c.flexString(.id)
        id = nonEmptyId(rawId,
                        fallback: nonEmptyId(title, fallback: UUID().uuidString))
        // 原始字段同口径清洗（监工 F3）：头图链直读 detailPoster/
        // coverUrl/backdropPaths，代码串不得进链遮蔽有效兜底
        backdropPaths = PeopleCleaner.cleanAvatarList(c.stringList(.backdropPaths))
        // 逐候选清洗取首个有效（监工 F3）：旧版 cleanAvatar(
        // firstString([...])) 首个非空是代码串时整链回 nil，
        // 有效 coverUrl/detailPoster 被遮蔽；backdrop 逐个试
        // backdropPaths 全表，不只首条
        poster = PeopleCleaner.firstCleanAvatar(
            [c.flexString(.poster), c.flexString(.posterPath),
             c.flexString(.coverUrl), c.flexString(.detailPoster)])
        backdrop = PeopleCleaner.firstCleanAvatar(
            [c.flexString(.backdrop), c.flexString(.backdropPath)]
                + (backdropPaths ?? []).map { $0 as String? })
        if poster == nil { poster = backdrop }
        if backdrop == nil { backdrop = poster }
        previewPoster = c.flexString(.previewPoster)
        detailPoster = PeopleCleaner.cleanAvatar(c.flexString(.detailPoster))
        coverUrl = PeopleCleaner.cleanAvatar(c.flexString(.coverUrl))
        summary = c.firstString([.summary, .description])
        description = c.flexString(.description)
        subtitle = c.flexString(.subtitle)
        releaseDate = c.flexString(.releaseDate)
        mediaType = c.flexString(.mediaType)
        duration = c.flexDouble([.duration])
        runtime = c.flexInt([.runtime])
        language = c.flexString(.language)
        genreTitle = c.flexString(.genreTitle)
        genreItems = (try? c.decodeIfPresent([GenreItem].self, forKey: .genreItems)) ?? nil
        genreItems = genreItems?.dedupedById()
        year = c.firstString([.year]) ?? releaseDate.map { String($0.prefix(4)) }
        status = c.flexString(.status)
        // genres:[] 是空集合不是真值，不遮蔽 genreItems 兜底
        genres = c.stringList(.genres).flatMap { list -> [String]? in
            let cleaned = list.compactMap { PeopleCleaner.cleanName($0) }
            return cleaned.isEmpty ? nil : cleaned
        } ?? genreItems?.compactMap { PeopleCleaner.cleanName($0.title) }
        if genres?.isEmpty == true { genres = nil }
        rating = c.flexPositiveDouble([.rating, .score, .vote_average])
        doubanRating = c.flexPositiveDouble([.doubanRating, .douban_score])
        // actors 字符串形态清洗：JSON/BBCode/分隔串只留真名
        actors = c.stringList(.actors).flatMap { list -> [String]? in
            var seen = Set<String>()
            let cleaned = list.flatMap { PeopleCleaner.names(from: $0) }
                .filter { seen.insert($0).inserted }
            return cleaned.isEmpty ? nil : cleaned
        }
        // peoples 与 cast 同口径合并：cast 优先，peoples 补缺（按名去重）；
        // director/directors 字符串/对象形态归一进 cast 首位标导演
        let castList = c.castList(.cast)
        let peoplesList = c.castList(.peoples)
        var mergedCast: [CastMember] = []
        var seenNames = Set<String>()
        for var member in (c.castList(.director) ?? [])
            + (c.castList(.directors) ?? []) {
            if member.character == nil { member.character = "导演" }
            if seenNames.insert(member.name).inserted { mergedCast.append(member) }
        }
        for member in (castList ?? []) + (peoplesList ?? [])
        where seenNames.insert(member.name).inserted {
            mergedCast.append(member)
        }
        cast = mergedCast.isEmpty ? nil : mergedCast
        relatedItems = (try? c.decodeIfPresent([Item].self, forKey: .relatedItems)) ?? nil
        relatedItems = relatedItems?.dedupedItems()
        childItems = (try? c.decodeIfPresent([Item].self, forKey: .childItems)) ?? nil
        childItems = childItems?.dedupedChildItems()
        episodeItems = (try? c.decodeIfPresent([Episode].self, forKey: .episodeItems)) ?? nil
        episodeItems = episodeItems?.uniquedEpisodeIds()
        trailers = (try? c.decodeIfPresent([TrailerItem].self, forKey: .trailers)) ?? nil
        previewUrl = c.flexString(.previewUrl)
        playerType = PlayerTypeHint.parse(c.flexString(.playerType))
        continuousPlay = c.flexBool([.continuousPlay])
        customHeaders = c.flexStringDict(.customHeaders) ?? c.flexStringDict(.headers)
        externalSubtitles = (try? c.decodeIfPresent([RexExternalSubtitle].self,
                                                    forKey: .externalSubtitles)) ?? nil
        externalSubtitles = externalSubtitles?.dedupedSubtitles()
        link = c.flexString(.link)
        tmdbId = c.flexString(.tmdbId); imdbId = c.flexString(.imdbId)
        season = c.flexInt([.season]); episode = c.flexInt([.episode])
        airDate = c.flexString(.airDate)
        videoUrl = MemoryPlaylist.materialize(c.flexString(.videoUrl))
        // isLive/type 必须在 dropped 诊断之前赋值：旧版诊断段先读
        // 尚未赋值的 isLive（恒 nil），字段明明给了也误报 dropped
        type = LiveClassifier.firstNonEmpty([c.flexString(.type), c.flexString(.streamType)])
        isLive = LiveClassifier.boolValue(firstOf: [c.flexString(.isLive),
                                          c.flexString(.is_live), c.flexString(.live)])
        loadResourceDeclared = c.flexBool([.merlinLoadResourceDeclared])
        // 本地累积再落属性：sources 未初始化前闭包捕获 self 有
        // definite-initialization 编译风险
        var dropped = (try? c.decodeIfPresent([String].self,
                                              forKey: .droppedFields)) ?? nil ?? []
        func note(_ name: String, _ ok: Bool) {
            if !ok, !dropped.contains(name) { dropped.append(name) }
        }
        if LiveClassifier.firstNonEmpty([rawId]) == nil { note("id", false) }
        for key in [CodingKeys.genreItems, .peoples, .relatedItems, .childItems,
                    .episodeItems, .trailers, .externalSubtitles, .backdropPaths]
        where c.presentNonNull(key) {
            let ok: Bool
            switch key {
            case .genreItems: ok = genreItems != nil
            case .peoples: ok = (peoplesList?.isEmpty == false) || c.isEmptyArray(.peoples)
            case .relatedItems: ok = relatedItems != nil
            case .childItems: ok = childItems != nil
            case .episodeItems: ok = episodeItems != nil
            case .trailers: ok = trailers != nil
            case .externalSubtitles: ok = externalSubtitles != nil
            default: ok = backdropPaths != nil
            }
            note(key.stringValue, ok)
        }
        // 标量形态错记诊断不静默 nil（监工 F5）；null/空不误报
        if c.presentNonNull(.rating) || c.presentNonNull(.score)
            || c.presentNonNull(.vote_average) {
            note("rating", c.flexDouble([.rating, .score, .vote_average]) != nil)
        }
        if c.presentNonNull(.doubanRating) || c.presentNonNull(.douban_score) {
            note("doubanRating", c.flexDouble([.doubanRating, .douban_score]) != nil)
        }
        if c.presentNonNull(.duration) { note("duration", duration != nil) }
        if c.presentNonNull(.runtime) { note("runtime", runtime != nil) }
        if c.presentNonNull(.season) { note("season", season != nil) }
        if c.presentNonNull(.episode) { note("episode", episode != nil) }
        if let raw = c.flexString(.playerType),
           !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            note("playerType", playerType != nil)
        }
        if c.presentNonNull(.customHeaders) || c.presentNonNull(.headers) {
            note("customHeaders", customHeaders != nil)
        }
        if c.presentNonNull(.continuousPlay) {
            note("continuousPlay", continuousPlay != nil)
        }
        if c.presentNonNull(.isLive) || c.presentNonNull(.is_live)
            || c.presentNonNull(.live) {
            note("isLive", isLive != nil)
        }
        if c.presentNonNull(.genres) {
            note("genres", c.stringList(.genres) != nil)
        }
        if c.presentNonNull(.actors) {
            note("actors", c.stringList(.actors) != nil)
        }
        sources = try c.strictArray([Source].self, .sources).uniquedSourceIds()
        // Rex 形态合成线路（1.2.2 真机一堆暂无播放源）：详情
        // 无可播集时依次认 episodeItems 分集、childItems 可播
        // 线路（type:url/videoUrl）、videoUrl 直达、link-only
        // （type:url 详情本身即取流条目，loadResource 认 link）。
        // sources 已有可播集不覆盖；全线 episodes 空同无源。
        // 声明判定登记供 App 合并兜底同口径（App 调用不带
        // 判定参数，靠登记穿透，不在合并层重造假播放键）。
        LoadResourceDeclarationCache.note(
            detailId: id, declared: loadResourceDeclared)
        if sources.allSatisfy({ $0.episodes.isEmpty }) {
            let synthesized = Self.synthesizedSources(
                id: id, episodeItems: episodeItems,
                childItems: childItems, videoUrl: videoUrl,
                link: link, type: type, mediaType: mediaType,
                isLive: isLiveContent, playerType: playerType,
                customHeaders: customHeaders,
                season: season, episode: episode,
                loadResourceDeclared: loadResourceDeclared)
            if !synthesized.isEmpty { sources = synthesized }
        }
        // 资源卡标题兜底：多条无名线路旧版全叫「线路」，卡面无法区分
        // 选哪条；按序编号（单条无名保持「线路」不编造站方名）
        if sources.count > 1 {
            for i in sources.indices where sources[i].name == "线路" {
                sources[i].name = "线路\(i + 1)"
                // id 同为兜底「线路」时一并编号：多条无名线路 id 全撞，
                // ForEach 身份与选中键互相覆盖（模块未给 id 才兜底，
                // 编号不改变回传语义）
                if sources[i].id == "线路" { sources[i].id = sources[i].name }
            }
        }
        sources = sources.uniquedSourceIds()
        if type == nil, !dropped.contains("type") { dropped.append("type") }
        droppedFields = dropped
        // 显式直播归一进 status（同 Item）：详情页现行 isLiveDetail 认
        // status，归一后「直播线路」段与选集模板守卫不靠集数成立。
        if isLiveContent, status?.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
            status = "直播"
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(backdrop, forKey: .backdrop)
        try c.encodeIfPresent(previewPoster, forKey: .previewPoster)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(year, forKey: .year)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(rating, forKey: .rating)
        try c.encodeIfPresent(doubanRating, forKey: .doubanRating)
        try c.encodeIfPresent(actors, forKey: .actors)
        try c.encodeIfPresent(cast, forKey: .cast)
        try c.encode(sources, forKey: .sources)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(isLive, forKey: .isLive)
        try c.encodeIfPresent(subtitle, forKey: .subtitle)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(releaseDate, forKey: .releaseDate)
        try c.encodeIfPresent(mediaType, forKey: .mediaType)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encodeIfPresent(genreTitle, forKey: .genreTitle)
        try c.encodeIfPresent(genreItems, forKey: .genreItems)
        try c.encodeIfPresent(backdropPaths, forKey: .backdropPaths)
        try c.encodeIfPresent(detailPoster, forKey: .detailPoster)
        try c.encodeIfPresent(coverUrl, forKey: .coverUrl)
        try c.encodeIfPresent(relatedItems, forKey: .relatedItems)
        try c.encodeIfPresent(childItems, forKey: .childItems)
        try c.encodeIfPresent(episodeItems, forKey: .episodeItems)
        try c.encodeIfPresent(trailers, forKey: .trailers)
        try c.encodeIfPresent(previewUrl, forKey: .previewUrl)
        try c.encodeIfPresent(playerType, forKey: .playerType)
        try c.encodeIfPresent(continuousPlay, forKey: .continuousPlay)
        try c.encodeIfPresent(customHeaders, forKey: .customHeaders)
        try c.encodeIfPresent(externalSubtitles, forKey: .externalSubtitles)
        try c.encodeIfPresent(link, forKey: .link)
        try c.encodeIfPresent(tmdbId, forKey: .tmdbId)
        try c.encodeIfPresent(imdbId, forKey: .imdbId)
        try c.encodeIfPresent(season, forKey: .season)
        try c.encodeIfPresent(episode, forKey: .episode)
        try c.encodeIfPresent(airDate, forKey: .airDate)
        try c.encodeIfPresent(videoUrl, forKey: .videoUrl)
        try c.encodeIfPresent(loadResourceDeclared,
                              forKey: .merlinLoadResourceDeclared)
        if !droppedFields.isEmpty {
            try c.encode(droppedFields, forKey: .droppedFields)
        }
    }
    /// 剧照全集单源：backdropPaths + 各集 still 合并去重保序
    var allStills: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for url in (backdropPaths ?? []) where seen.insert(url).inserted { out.append(url) }
        for source in sources {
            for ep in source.episodes {
                if let still = ep.still, !still.isEmpty, seen.insert(still).inserted {
                    out.append(still)
                }
            }
        }
        return out
    }
    /// 字段存在性诊断（诊断台/错误页）：丢弃与缺失都明示
    var contractDiagnostics: [ContractDiagnostic] {
        var out = droppedFields.map { field in
            ContractDiagnostic(field: field, issue: field == "id"
                ? "缺失（已合成临时 id，详情/取流键不可靠）"
                : field == "type" ? "缺失（Rex 条目必填）"
                : "字段形态错误已丢弃")
        }
        if id.trimmingCharacters(in: .whitespaces).isEmpty,
           !droppedFields.contains("id") {
            out.append(ContractDiagnostic(field: "id", issue: "缺失"))
        }
        if type == nil, !droppedFields.contains("type") {
            out.append(ContractDiagnostic(field: "type", issue: "缺失（Rex 条目必填）"))
        }
        if title.trimmingCharacters(in: .whitespaces).isEmpty {
            out.append(ContractDiagnostic(field: "title", issue: "缺失"))
        }
        if poster == nil { out.append(ContractDiagnostic(field: "posterPath/coverUrl", issue: "缺失")) }
        if backdrop == nil { out.append(ContractDiagnostic(field: "backdropPath(s)", issue: "缺失")) }
        if summary == nil { out.append(ContractDiagnostic(field: "description", issue: "缺失")) }
        if (genres ?? []).isEmpty {
            out.append(ContractDiagnostic(field: "genreItems", issue: "缺失"))
        }
        if (cast ?? []).isEmpty && (actors ?? []).isEmpty {
            out.append(ContractDiagnostic(field: "peoples", issue: "缺失"))
        }
        if allStills.isEmpty {
            out.append(ContractDiagnostic(field: "backdropPaths/episode still", issue: "缺失"))
        }
        // relatedItems null/空数组是合法「无相似」不报缺失（监工 F5 误报）
        if sources.isEmpty {
            out.append(ContractDiagnostic(field: "sources/episodeItems", issue: "缺失"))
        }
        return out
    }
    /// 播放上下文单源拼装（Rex 全表）：集级字段优先、详情兜底
    func playbackContext(episode ep: Episode? = nil) -> PlaybackContext {
        var ctx = PlaybackContext()
        ctx.id = id
        ctx.type = mediaType ?? type ?? ""
        ctx.seriesName = title
        ctx.episodeName = ep?.name ?? ""
        ctx.tmdbId = tmdbId ?? ""
        ctx.imdbId = imdbId ?? ""
        // 负数季/集号是模块脏数据，不进上下文冒充真值（字幕/弹幕
        // 入口拿 -1 查集必错）；0 季（特别篇）合法保留
        ctx.season = (ep?.season ?? season).flatMap { $0 >= 0 ? String($0) : nil } ?? ""
        ctx.episode = (ep?.episodeNumber ?? episode)
            .flatMap { $0 >= 0 ? String($0) : nil } ?? ""
        ctx.link = ep?.link ?? link ?? ""
        ctx.airDate = ep?.airDate ?? airDate ?? releaseDate ?? ""
        // duration 钳制（监工 F7）：1e30/NaN 直接 Int() trap 崩 App；
        // 非有限/负数视为未报，超大值钳到一年秒数上限
        ctx.runtime = (ep?.runtime ?? runtime)
            .flatMap { $0 > 0 ? String($0) : nil }
            ?? duration.flatMap { d -> String? in
                guard d.isFinite, d >= 0 else { return nil }
                return String(Int(min(d, 31_536_000)))
            } ?? ""
        ctx.title = title
        return ctx
    }
    struct Source: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var episodes: [Episode]
        // Rex loadResource 资源字段：description/playerType/customHeaders
        var description: String? = nil
        var playerType: PlayerTypeHint? = nil
        var customHeaders: [String: String]? = nil
        var url: String? = nil
        var droppedFields: [String] = []
        enum CodingKeys: String, CodingKey {
            case id, name, episodes, description, playerType, customHeaders, headers, url
            case droppedFields
        }
        init(id: String, name: String, episodes: [Episode]) {
            self.id = id; self.name = name
            self.episodes = episodes.uniquedEpisodeIds()
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = nonEmptyId(c.flexString(.name), fallback: "线路")
            id = nonEmptyId(c.flexString(.id), fallback: name)
            description = c.flexString(.description)
            playerType = PlayerTypeHint.parse(c.flexString(.playerType))
            customHeaders = c.flexStringDict(.customHeaders) ?? c.flexStringDict(.headers)
            url = c.flexString(.url)
            droppedFields = (try? c.decodeIfPresent([String].self,
                                                    forKey: .droppedFields)) ?? nil ?? []
            if let raw = c.flexString(.playerType),
               !raw.trimmingCharacters(in: .whitespaces).isEmpty, playerType == nil,
               !droppedFields.contains("playerType") {
                droppedFields.append("playerType")
            }
            if (c.presentNonNull(.customHeaders) || c.presentNonNull(.headers)),
               customHeaders == nil, !droppedFields.contains("customHeaders") {
                droppedFields.append("customHeaders")
            }
            episodes = try c.strictArray([Episode].self, .episodes)
            // 资源卡 desc/选集兜底：集名缺失旧版卡面只剩「其他 · 」、
            // 选集空白钮；单集「正片」、多集按序「第N集」（不拿 id
            // 充名，id 可能是令牌串）。编号后再去重，防同名误并。
            for i in episodes.indices
            where episodes[i].name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                episodes[i].name = episodes.count == 1 ? "正片" : "第\(i + 1)集"
            }
            episodes = episodes.uniquedEpisodeIds()
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encode(episodes, forKey: .episodes)
            try c.encodeIfPresent(description, forKey: .description)
            try c.encodeIfPresent(playerType, forKey: .playerType)
            try c.encodeIfPresent(customHeaders, forKey: .customHeaders)
            try c.encodeIfPresent(url, forKey: .url)
            if !droppedFields.isEmpty {
                try c.encode(droppedFields, forKey: .droppedFields)
            }
        }
    }
    struct Episode: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var ref: JSONValue?
        var still: String?
        // Rex episodeItems 集字段：集名/简介/日期/时长/季集号/链接
        var overview: String? = nil
        var airDate: String? = nil
        var runtime: Int? = nil
        var duration: Double? = nil
        var season: Int? = nil
        var episodeNumber: Int? = nil
        var link: String? = nil
        var videoUrl: String? = nil
        var playerType: PlayerTypeHint? = nil
        var droppedFields: [String] = []
        enum CodingKeys: String, CodingKey {
            case id, name, ref, still, still_path, poster, thumbnail, previewPoster, image
            case title, overview, description, airDate, air_date, runtime, duration
            case season, episode, episodeNumber, link, videoUrl, playerType, droppedFields
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.firstString([.name, .title]) ?? ""
            id = nonEmptyId(c.flexString(.id),
                            fallback: nonEmptyId(name, fallback: UUID().uuidString))
            ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
            still = [c.flexString(.still), c.flexString(.still_path), c.flexString(.poster),
                     c.flexString(.thumbnail), c.flexString(.previewPoster), c.flexString(.image)]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            overview = c.firstString([.overview, .description])
            airDate = c.firstString([.airDate, .air_date])
            runtime = c.flexInt([.runtime])
            duration = c.flexDouble([.duration])
            season = c.flexInt([.season])
            episodeNumber = c.flexInt([.episodeNumber, .episode])
            link = c.flexString(.link)
            videoUrl = MemoryPlaylist.materialize(c.flexString(.videoUrl))
            playerType = PlayerTypeHint.parse(c.flexString(.playerType))
            droppedFields = (try? c.decodeIfPresent([String].self,
                                                    forKey: .droppedFields)) ?? nil ?? []
            func note(_ name: String, _ ok: Bool) {
                if !ok, !droppedFields.contains(name) { droppedFields.append(name) }
            }
            if c.presentNonNull(.runtime) { note("runtime", runtime != nil) }
            if c.presentNonNull(.duration) { note("duration", duration != nil) }
            if c.presentNonNull(.season) { note("season", season != nil) }
            if c.presentNonNull(.episodeNumber) || c.presentNonNull(.episode) {
                note("episodeNumber", episodeNumber != nil)
            }
            if let raw = c.flexString(.playerType),
               !raw.trimmingCharacters(in: .whitespaces).isEmpty {
                note("playerType", playerType != nil)
            }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encodeIfPresent(ref, forKey: .ref)
            try c.encodeIfPresent(still, forKey: .still)
            try c.encodeIfPresent(overview, forKey: .overview)
            try c.encodeIfPresent(airDate, forKey: .airDate)
            try c.encodeIfPresent(runtime, forKey: .runtime)
            try c.encodeIfPresent(duration, forKey: .duration)
            try c.encodeIfPresent(season, forKey: .season)
            try c.encodeIfPresent(episodeNumber, forKey: .episodeNumber)
            try c.encodeIfPresent(link, forKey: .link)
            try c.encodeIfPresent(videoUrl, forKey: .videoUrl)
            try c.encodeIfPresent(playerType, forKey: .playerType)
            if !droppedFields.isEmpty {
                try c.encode(droppedFields, forKey: .droppedFields)
            }
        }
    }
}

/// 资源区通用名去重单源（Stripchat 真机：分区头「播放资源/
/// 1 条线路」+组头「播放资源 1」+卡标题「播放资源」三层同名）。
/// 通用名只是宿主合成兜底、没有区分信息：单组时组头整行抑制，
/// 卡标题退到集名/线路序号；多组真分组（网盘等）不受影响。
enum ResourceLabelPolicy {
    static let genericNames: Set<String> = [
        "播放资源", "资源", "默认线路", "默认", "线路", "正片",
    ]
    static func isGeneric(_ name: String) -> Bool {
        genericNames.contains(
            name.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    /// 组头是否显示：单组且组名通用（或与分区头同名）时抑制，
    /// 分区头已报总数，组头再报一遍纯重复。
    static func showsGroupHeader(sectionTitle: String, major: String,
                                 groupCount: Int) -> Bool {
        if groupCount > 1 { return true }
        let m = major.trimmingCharacters(in: .whitespacesAndNewlines)
        if isGeneric(m) { return false }
        return m != sectionTitle.trimmingCharacters(
            in: .whitespacesAndNewlines)
    }
    /// 卡标题：线路名通用时退集名，集名也通用/空时退「线路 N」，
    /// 不让卡标题与分区头同字。
    static func cardTitle(sourceName: String, episodeName: String,
                          index: Int) -> String {
        let s = sourceName.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !s.isEmpty, !isGeneric(s) { return s }
        let e = episodeName.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !e.isEmpty, !isGeneric(e) { return e }
        return "线路 \(index + 1)"
    }
    /// 封面备图链单源：候选按序去重去空，主图失败逐个切备图
    /// （详情快照过期时列表新图救回，不两处一起等待重试）。
    static func coverChain(_ candidates: [String?]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for c in candidates {
            guard let s = c?.trimmingCharacters(
                in: .whitespacesAndNewlines), !s.isEmpty,
                  seen.insert(s).inserted else { continue }
            out.append(s)
        }
        return out
    }
}

/// loadResource 声明判定登记（详情 id → 已声明/未声明）：
/// 解码时宿主标记落登记，App 合并兜底调用 synthesizedSources
/// 不带判定参数时按 id 查登记同口径抑制假播放键；显式参数
/// 优先于登记。未知（nil）不登记且清旧值，旧缓存/旧模块
/// 兼容合成。容量封顶防长跑膨胀，超限整表清（判定可由
/// 下次详情解码重建，不作持久真源）。
enum LoadResourceDeclarationCache {
    private static var byDetailId: [String: Bool] = [:]
    private static let lock = NSLock()
    static func note(detailId: String, declared: Bool?) {
        lock.lock()
        if let declared {
            if byDetailId.count > 256 { byDetailId = [:] }
            byDetailId[detailId] = declared
        } else {
            byDetailId[detailId] = nil
        }
        lock.unlock()
    }
    static func declared(detailId: String) -> Bool? {
        lock.lock()
        let value = byDetailId[detailId]
        lock.unlock()
        return value
    }
}

/// 磁力拦截判定单源（1.2.4 片B）：magnet: 原链与 AVDB 选集
/// link avdb:mag:<mid>:<hash> 归一成本地磁力线路，点选直走
/// 本地 libtorrent（MagnetPlaybackService）不走 115 离线；
/// ed2k 与 avdb 32 位 hex（AVDB-Hamo.js 同口径：32 位是
/// ed2k 记录）明示不支持。本类型只做字符串判定、不依赖
/// Magnet.swift（Models 编入单测 target，Magnet 不编入），
/// 引擎侧 MagnetLink.parse 复用本判定归一。
enum MagnetRoute: Equatable {
    /// 归一磁力 URI（avdb 链合成 magnet:?xt=urn:btih:<hash>，
    /// magnet 原链原样保留 tracker）+ info hash（小写）
    case magnet(uri: String, infoHash: String)
    case ed2kUnsupported(hash: String?)
    var isMagnet: Bool {
        if case .magnet = self { return true }
        return false
    }
    var normalizedLink: String? {
        if case .magnet(let uri, _) = self { return uri }
        return nil
    }
    static func classify(_ raw: String?) -> MagnetRoute? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = s.lowercased()
        if low.hasPrefix("ed2k://") {
            let hash = s.split(separator: "|")
                .first { $0.count == 32 && $0.allSatisfy(\.isHexDigit) }
            return .ed2kUnsupported(
                hash: hash.map { String($0).lowercased() })
        }
        if low.hasPrefix("avdb:mag:") {
            // avdb:mag:<mid>:<32-40 hex>（AVDB-Hamo.js 正则同形）
            let parts = s.split(separator: ":",
                                omittingEmptySubsequences: false)
            guard parts.count == 4, !parts[2].isEmpty,
                  parts[2].allSatisfy({
                      $0.isLetter || $0.isNumber || $0 == "_"
                          || $0 == "-"
                  })
            else { return nil }
            let hash = String(parts[3]).lowercased()
            guard hash.allSatisfy(\.isHexDigit) else { return nil }
            if hash.count == 40 {
                return .magnet(
                    uri: "magnet:?xt=urn:btih:" + hash,
                    infoHash: hash)
            }
            if hash.count == 32 {
                return .ed2kUnsupported(hash: hash)
            }
            return nil
        }
        if low.hasPrefix("magnet:?") {
            // 只认带 btih/btmh 的真磁力，坏链不拦截走原路报错
            for pair in s.dropFirst("magnet:?".count)
                .split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2, kv[0] == "xt" else { continue }
                let v = String(kv[1]).lowercased()
                if v.hasPrefix("urn:btih:") {
                    let h = String(v.dropFirst(9))
                    if h.count == 40, h.allSatisfy(\.isHexDigit) {
                        return .magnet(uri: s, infoHash: h)
                    }
                    if h.count == 32,
                       h.allSatisfy({
                           ("a"..."z").contains($0)
                               || ("2"..."7").contains($0)
                       }) {
                        return .magnet(uri: s, infoHash: h)
                    }
                    return nil
                }
                if v.hasPrefix("urn:btmh:") {
                    let h = String(v.dropFirst(9))
                    if h.count >= 68, h.allSatisfy(\.isHexDigit) {
                        return .magnet(uri: s, infoHash: h)
                    }
                    return nil
                }
            }
            return nil
        }
        return nil
    }
    /// 集/条目多字段判定：link 优先，id/videoUrl 兜底
    /// （AVDB episodeItems id 与 link 同为 avdb:mag: 链）
    static func classify(link: String?, id: String?,
                         videoUrl: String?) -> MagnetRoute? {
        classify(link) ?? classify(id) ?? classify(videoUrl)
    }
}

extension DetailResult.Episode {
    /// 本集磁力路由（App resolve 拦截单源：命中 magnet 直走
    /// MagnetPlaybackService.prepare，不调模块 loadResource/
    /// 115；命中 ed2k 明示不支持）
    var magnetRoute: MagnetRoute? {
        MagnetRoute.classify(link: link, id: id, videoUrl: videoUrl)
    }
}

extension DetailResult {
    /// 有无可播集单源：sources 空或全线 episodes 空都算无源，
    /// 合成兜底与播放键共用此判据，不各算各的。
    var hasPlayableEpisodes: Bool {
        sources.contains { !$0.episodes.isEmpty }
    }
    /// 无 sources 详情合成线路单源（Models 解码与 App 合并
    /// 条目兜底共用）：episodeItems > childItems 可播线路 >
    /// videoUrl 直达 > link-only。导航型详情（person/genre/
    /// folder 等）不合成，不拿分类/人物 link 硬调
    /// loadResource；type:detail 本身不是导航型（KBJ Panda
    /// 直播间即 detail+link-only），detail/url 带导航
    /// childItems 时自身 link 照常出线、子条目行并存下钻，
    /// 无 type 的目录页带下级仍不合成。link-only 与 child
    /// link 线认 loadResource 声明判定：已知未声明不合成
    /// （假播放键），未知兼容合成，videoUrl 直达不受限。
    static func synthesizedSources(
        id: String, episodeItems: [Episode]?,
        childItems: [Item]?, videoUrl: String?, link: String?,
        type: String?, mediaType: String?, isLive: Bool?,
        playerType: PlayerTypeHint?,
        customHeaders: [String: String]?,
        season: Int?, episode: Int?,
        loadResourceDeclared: Bool? = nil) -> [Source] {
        let declared = loadResourceDeclared
            ?? LoadResourceDeclarationCache.declared(detailId: id)
        // episodeItems 同认声明：未声明时只留 videoUrl 直达集，
        // 纯 link 集取流无门不造假播放键；全滤空落下方分支。
        // 磁力集例外（片B）：magnet:/avdb:mag: link 宿主本地
        // libtorrent 直播、不依赖模块 loadResource/115，未声明
        // 也保留并合成「本地磁力」线路，link 归一 magnet URI；
        // ed2k 集保留但明示不支持，不假装可播。
        let eps = (episodeItems ?? []).filter {
            declared != false
                || $0.magnetRoute != nil
                || !($0.videoUrl?.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        if !eps.isEmpty {
            let routes = eps.map(\.magnetRoute)
            let allMagnet = routes.allSatisfy { $0?.isMagnet == true }
            let allEd2k = routes.allSatisfy {
                if case .ed2kUnsupported? = $0 { return true }
                return false
            }
            let normalized = zip(eps, routes).map { ep, route in
                var ep = ep
                if let uri = route?.normalizedLink { ep.link = uri }
                if case .ed2kUnsupported? = route {
                    let note = "ed2k 不支持本地磁力播放"
                    ep.overview = [note, ep.overview]
                        .compactMap { $0 }.joined(separator: " · ")
                }
                return ep
            }
            return [Source(
                id: "default",
                name: allMagnet ? "本地磁力"
                    : (allEd2k ? "ed2k（不支持）" : "播放资源"),
                episodes: normalized)]
        }
        let playable = (childItems ?? []).filter {
            $0.isPlayableChildItem
                && (declared != false
                    || MagnetRoute.classify(
                        link: $0.link, id: $0.id,
                        videoUrl: $0.videoUrl) != nil
                    || !($0.videoUrl?.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty ?? true))
        }
        if !playable.isEmpty {
            var seenSourceIds = Set<String>()
            var seenEpisodeIds = Set<String>()
            var out: [Source] = []
            for (idx, child) in playable.enumerated() {
                let childLink = LiveClassifier.firstNonEmpty(
                    [child.link,
                     child.type?.lowercased() == "url" ? child.id : nil])
                // 磁力子条目（片B）：link 归一 magnet URI 直走
                // 本地磁力，ed2k 明示不支持，不走模块取流/115
                let route = MagnetRoute.classify(
                    link: childLink, id: child.id,
                    videoUrl: child.videoUrl)
                let isEd2k: Bool = {
                    if case .ed2kUnsupported? = route { return true }
                    return false
                }()
                guard let ep = makeSynthesizedEpisode(
                    id: uniquedSynthesizedId(child.id, seen: &seenEpisodeIds),
                    link: route?.normalizedLink ?? childLink,
                    videoUrl: route == nil ? child.videoUrl : nil,
                    still: child.poster,
                    overview: isEd2k
                        ? "ed2k 不支持本地磁力播放"
                        : child.summary ?? child.description,
                    season: child.season, episode: child.episode,
                    playerType: child.playerType, ref: child.ref)
                else { continue }
                let name = LiveClassifier.firstNonEmpty([child.title])
                    ?? "线路\(idx + 1)"
                var source = Source(
                    id: uniquedSynthesizedId(child.id, seen: &seenSourceIds),
                    name: name, episodes: [ep])
                source.description = route?.isMagnet == true
                    ? "本地磁力"
                    : child.summary ?? child.description
                source.playerType = child.playerType
                source.customHeaders = child.customHeaders
                source.url = route == nil ? child.videoUrl : nil
                out.append(source)
            }
            if !out.isEmpty { return out.uniquedSourceIds() }
        }
        // videoUrl 本身是磁力/ed2k（片B）：不作直链交播放器
        // （playURL 必拒），归一成本地磁力线路 link
        if let videoUrl = LiveClassifier.firstNonEmpty([videoUrl]),
           let route = MagnetRoute.classify(videoUrl) {
            let isEd2k: Bool = {
                if case .ed2kUnsupported = route { return true }
                return false
            }()
            if let ep = makeSynthesizedEpisode(
                id: id, link: route.normalizedLink ?? videoUrl,
                videoUrl: nil, still: nil,
                overview: isEd2k ? "ed2k 不支持本地磁力播放" : nil,
                season: season, episode: episode,
                playerType: playerType, ref: nil) {
                var source = Source(
                    id: "default",
                    name: isEd2k ? "ed2k（不支持）" : "本地磁力",
                    episodes: [ep])
                source.playerType = playerType
                source.customHeaders = customHeaders
                return [source]
            }
        }
        if let videoUrl = LiveClassifier.firstNonEmpty([videoUrl]),
           let ep = makeSynthesizedEpisode(
               id: id, link: link, videoUrl: videoUrl, still: nil,
               overview: nil, season: season, episode: episode,
               playerType: playerType, ref: nil) {
            var source = Source(id: "default", name: "播放资源",
                                episodes: [ep])
            source.playerType = playerType
            source.customHeaders = customHeaders
            source.url = videoUrl
            return [source]
        }
        // link-only：无分集/可播子项/直链、只带 link 的详情
        // （SOOP/Stripchat 等 type:url 直播间、单片取流条目；
        // KBJ Panda type:detail 直播间同形态，detail 不入
        // navTypes——真机 0 线路实锤）。detail/url/直播详情
        // 带导航 childItems 时自身 link 仍出线（子条目行
        // 并存）；无 type 目录页带下级不合成，导航型不合成，
        // 已知未声明 loadResource 不合成假播放键。
        let navTypes: Set<String> = ["person", "genre",
            "category", "folder", "album", "playlist", "series",
            "season", "search", "tmdb"]
        let typeKey = type?.trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        let mediaKey = mediaType?.trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        // 磁力 link-only（片B）：avdb:mag:/magnet: 详情自身
        // link 即磁力时不认 loadResource 声明、直合成本地
        // 磁力线路；ed2k 合成明示不支持线路
        let linkRoute = MagnetRoute.classify(
            link: link, id: id, videoUrl: nil)
        let linkIsEd2k: Bool = {
            if case .ed2kUnsupported? = linkRoute { return true }
            return false
        }()
        guard declared != false || linkRoute != nil,
              (childItems ?? []).isEmpty
                || ["detail", "url"].contains(typeKey)
                || isLive == true,
              !navTypes.contains(typeKey),
              !["person", "album", "playlist", "genre"].contains(mediaKey),
              let link = LiveClassifier.firstNonEmpty(
                  [link, linkRoute != nil ? id : nil]),
              let ep = makeSynthesizedEpisode(
                  id: id, link: linkRoute?.normalizedLink ?? link,
                  videoUrl: nil, still: nil,
                  overview: linkIsEd2k
                      ? "ed2k 不支持本地磁力播放" : nil,
                  season: season, episode: episode,
                  playerType: playerType, ref: nil)
        else { return [] }
        var source = Source(
            id: "default",
            name: linkRoute?.isMagnet == true ? "本地磁力"
                : (linkIsEd2k ? "ed2k（不支持）"
                   : (isLive == true ? "直播" : "播放资源")),
            episodes: [ep])
        source.playerType = playerType
        source.customHeaders = customHeaders
        return [source]
    }
    private static func uniquedSynthesizedId(
        _ raw: String, seen: inout Set<String>) -> String {
        let base = raw.trimmingCharacters(in: .whitespaces).isEmpty
            ? "default" : raw
        if seen.insert(base).inserted { return base }
        var n = 2
        while !seen.insert("\(base)#\(n)").inserted { n += 1 }
        return "\(base)#\(n)"
    }
    /// Episode 无 memberwise init，经 JSON 解码构造，字段
    /// 口径与模块回包一致；ref 序列化失败时去 ref 重试，
    /// 不因 ref 形态丢整条线路。
    private static func makeSynthesizedEpisode(
        id: String, link: String?, videoUrl: String?,
        still: String?, overview: String?, season: Int?,
        episode: Int?, playerType: PlayerTypeHint?,
        ref: JSONValue?) -> Episode? {
        var obj: [String: Any] = ["id": id, "name": "正片"]
        if let link = LiveClassifier.firstNonEmpty([link]) {
            obj["link"] = link
        }
        if let videoUrl = LiveClassifier.firstNonEmpty([videoUrl]) {
            obj["videoUrl"] = videoUrl
        }
        if let still = LiveClassifier.firstNonEmpty([still]) {
            obj["still"] = still
        }
        if let overview = LiveClassifier.firstNonEmpty([overview]) {
            obj["overview"] = overview
        }
        if let season { obj["season"] = season }
        if let episode { obj["episodeNumber"] = episode }
        if let playerType, playerType != .auto {
            obj["playerType"] = playerType.rawValue
        }
        if let ref { obj["ref"] = ref.foundation }
        for candidate in [obj, obj.filter { $0.key != "ref" }] {
            if let data = try? JSONSerialization.data(
                   withJSONObject: candidate),
               let ep = try? JSONDecoder().decode(Episode.self,
                                                  from: data) {
                return ep
            }
        }
        return nil
    }
}

struct ResolveResult: Codable {
    var url: String
    enum CodingKeys: String, CodingKey {
        case url, headers, type, kernel, format, variants, audio, danmaku, subtitles
        case streamType, isLive, is_live, live, duration, durationSeconds
        case name, description, playerType, customHeaders, continuousPlay, externalSubtitles
        case droppedFields
    }
    init(from decoder: Decoder) throws {
        // Rex loadResource 回 [资源] 数组形态（监工 F1）：归一进
        // variants，首个有 url 的档作主 url/name/playerType/headers；
        // 空数组人话错
        if RexArrayForm.isArray(decoder) {
            let decoded = try decoder.singleValueContainer()
                .decode([Variant].self)
            // 空 url 档是假档：过滤掉不占清晰度菜单、不蒙混可播
            let arr = decoded.filter {
                !$0.url.trimmingCharacters(in: .whitespaces).isEmpty
            }.uniquedVariantIds()
            guard let first = arr.first else {
                throw RexArrayForm.emptyError("loadResource")
            }
            url = first.url
            name = first.label.isEmpty ? nil : first.label
            description = first.description
            playerType = first.playerType
            headers = first.headers
            variants = arr
            droppedFields = Array(Set(arr.flatMap { $0.droppedFields })).sorted()
            if arr.count != decoded.count, !droppedFields.contains("variants") {
                droppedFields.append("variants")
            }
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = MemoryPlaylist.materialize(c.flexString(.url) ?? "")
        name = c.flexString(.name)
        description = c.flexString(.description)
        playerType = PlayerTypeHint.parse(c.flexString(.playerType))
        continuousPlay = c.flexBool([.continuousPlay])
        headers = c.flexStringDict(.customHeaders) ?? c.flexStringDict(.headers)
        type = LiveClassifier.firstNonEmpty([c.flexString(.type), c.flexString(.streamType)])
        kernel = c.flexString(.kernel); format = c.flexString(.format)
        isLive = LiveClassifier.boolValue(firstOf: [c.flexString(.isLive),
                                          c.flexString(.is_live), c.flexString(.live)])
        duration = LiveClassifier.firstDuration([c.flexString(.duration),
                                                 c.flexString(.durationSeconds)])
        let decodedVariants = (try? c.decodeIfPresent([Variant].self, forKey: .variants) ?? nil)?
            .uniquedVariantIds()
        // 空 url 档过滤：variants:[{url:""}] 旧版蒙混过「无 url」
        // 守卫、清晰度菜单点开是假档
        variants = decodedVariants?.filter {
            !$0.url.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if variants?.isEmpty == true { variants = nil }
        audio = try? c.decodeIfPresent(AudioTrack.self, forKey: .audio) ?? nil
        // audio.url 为空的分离音轨是假轨：留着会把内核路由带去
        // remux/AVPlayer 分离音轨路却无音可播，丢弃记诊断
        if let a = audio, a.url.trimmingCharacters(in: .whitespaces).isEmpty {
            audio = nil
        }
        // danmaku 形态：字符串 / [字符串] / [{url|api}] / {url|api}
        // 数组首项为空/非 http 不遮蔽后续可用项（别名空集合同族）
        if let s = c.flexString(.danmaku), s.hasPrefix("http") { danmaku = s }
        else if let a = (try? c.decodeIfPresent([FlexString].self, forKey: .danmaku)) ?? nil,
                let first = a.map({ $0.value }).first(where: { $0.hasPrefix("http") }) {
            danmaku = first
        } else if let a = (try? c.decodeIfPresent([[String: FlexString]].self, forKey: .danmaku)) ?? nil {
            danmaku = a.compactMap {
                LiveClassifier.firstNonEmpty([$0["url"]?.value, $0["api"]?.value])
            }.first { $0.hasPrefix("http") }
        } else if let d = (try? c.decodeIfPresent([String: FlexString].self, forKey: .danmaku)) ?? nil {
            danmaku = LiveClassifier.firstNonEmpty([d["url"]?.value, d["api"]?.value])
        } else { danmaku = nil }
        let decodedSubtitles = (try? c.decodeIfPresent([Subtitle].self, forKey: .subtitles) ?? nil)
        subtitles = decodedSubtitles?.dedupedSubtitles()
        // Rex externalSubtitles 与旧 subtitles 同口径合并：按
        // url+lang+label 复合键去重，同 url 不同语言保留两条
        if let ext = (try? c.decodeIfPresent([RexExternalSubtitle].self,
                                              forKey: .externalSubtitles)) ?? nil,
           !ext.isEmpty {
            var seen = Set((subtitles ?? []).map { $0.id })
            let extra = ext.dedupedSubtitles().map {
                Subtitle(label: $0.title, url: $0.url, headers: $0.headers, lang: $0.lang)
            }.filter { seen.insert($0.id).inserted }
            subtitles = (subtitles ?? []) + extra
        }
        if subtitles?.isEmpty == true { subtitles = nil }
        // keyed 主 url 提升：url 空但 variants 有可播档时首档升
        // 主 url（同数组形态口径），name/playerType/headers 缺失
        // 时一并补；旧版 url 空串留着，下游拿空串硬播/判形态
        if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let first = variants?.first {
            url = first.url
            if name?.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
                name = first.label.isEmpty ? nil : first.label
            }
            if playerType == nil { playerType = first.playerType }
            if headers == nil { headers = first.headers }
            if description == nil { description = first.description }
        }
        // 直播归一进 type：播放页 isLiveStream 现行只认 resolved.type，
        // 显式 isLive/时长/流形态在此折进同一通道，不改 App 也生效。
        // type=web 是嗅探入口不覆盖。名称兜底（标题/线路名含直播）
        // 在 App 播放页复判，Models 封不了，属 App 路边界见报告。
        if isLiveContent, type?.lowercased() != "web" { type = "live" }
        // 反向归一：显式 isLive=false 或回放 type（live_replay/直播回放）
        // 时 type 原样留着，下游 contains("直播")/contains("live")
        // 复判会把点播再判直播（播放页/预载守卫实查）。判定已定案
        // 非直播，type 折成 vod 封口；web 嗅探入口不覆盖。
        if !isLiveContent, let t = type, t.lowercased() != "web",
           LiveClassifier.isReplayText(t)
            || (isLive == false && LiveClassifier.typeIndicatesLive(t) == true) {
            type = "vod"
        }
        droppedFields = (try? c.decodeIfPresent([String].self,
                                                forKey: .droppedFields)) ?? nil ?? []
        func note(_ name: String, _ ok: Bool) {
            if !ok, !droppedFields.contains(name) { droppedFields.append(name) }
        }
        if let raw = c.flexString(.playerType),
           !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            note("playerType", playerType != nil)
        }
        if c.presentNonNull(.customHeaders) || c.presentNonNull(.headers) {
            note("customHeaders", headers != nil)
        }
        if c.presentNonNull(.continuousPlay) {
            note("continuousPlay", continuousPlay != nil)
        }
        if c.presentNonNull(.duration) || c.presentNonNull(.durationSeconds) {
            note("duration", duration != nil)
        }
        if c.presentNonNull(.variants) {
            // 全空档/部分空档被过滤都记诊断，不静默
            note("variants", variants != nil
                 && variants?.count == decodedVariants?.count)
        }
        if c.presentNonNull(.audio) { note("audio", audio != nil) }
        if c.presentNonNull(.subtitles) || c.presentNonNull(.externalSubtitles) {
            // 空 url 字幕被过滤记诊断；合法空数组不误报
            let hadEmptyURL = decodedSubtitles?.contains {
                $0.url.trimmingCharacters(in: .whitespaces).isEmpty
            } ?? false
            note("subtitles", !hadEmptyURL
                 && !(subtitles == nil && (decodedSubtitles?.isEmpty == false)))
        }
        if c.presentNonNull(.isLive) || c.presentNonNull(.is_live)
            || c.presentNonNull(.live) {
            note("isLive", isLive != nil)
        }
        // P1-宿1：resolve 无可播视频 url 不回空串硬播。variants
        // 空档已过滤、首档已提升主 url；只剩 audio（分离音轨无
        // 视频）同样不可播，不拿 audio 蒙混放行
        if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DecodingError.dataCorruptedError(
                forKey: .url, in: c,
                debugDescription: "resolve.url 缺失或为空（且无可播 variants 档）")
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(url, forKey: .url)
        try c.encodeIfPresent(headers, forKey: .headers)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(kernel, forKey: .kernel)
        try c.encodeIfPresent(format, forKey: .format)
        try c.encodeIfPresent(variants, forKey: .variants)
        try c.encodeIfPresent(audio, forKey: .audio)
        try c.encodeIfPresent(danmaku, forKey: .danmaku)
        try c.encodeIfPresent(subtitles, forKey: .subtitles)
        try c.encodeIfPresent(isLive, forKey: .isLive)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(playerType, forKey: .playerType)
        try c.encodeIfPresent(continuousPlay, forKey: .continuousPlay)
        if !droppedFields.isEmpty {
            try c.encode(droppedFields, forKey: .droppedFields)
        }
    }
    var name: String? = nil
    var description: String? = nil
    var playerType: PlayerTypeHint? = nil
    var continuousPlay: Bool? = nil
    var droppedFields: [String] = []
    /// 直达构造：集/线路自带 videoUrl 时 resolve 失败兜底，
    /// 不必拼 JSON 再解码
    init(url: String, headers: [String: String]? = nil,
         playerType: PlayerTypeHint? = nil,
         subtitles: [Subtitle]? = nil) {
        self.url = MemoryPlaylist.materialize(url); self.headers = headers
        self.playerType = playerType; self.subtitles = subtitles
    }
    /// 字段诊断：无档/无字幕/无声明都明示，清晰度假档不再靠猜
    var contractDiagnostics: [ContractDiagnostic] {
        var out = droppedFields.map {
            ContractDiagnostic(field: $0, issue: "字段形态错误已丢弃")
        }
        if url.trimmingCharacters(in: .whitespaces).isEmpty {
            out.append(ContractDiagnostic(field: "url", issue: "缺失"))
        }
        if (variants ?? []).count <= 1 {
            out.append(ContractDiagnostic(field: "variants", issue: "无多档（清晰度钮应隐藏）"))
        }
        if playerType == nil {
            out.append(ContractDiagnostic(field: "playerType", issue: "未声明（宿主自动选内核）"))
        }
        return out
    }
    var subtitles: [Subtitle]?
    struct Subtitle: Codable, Identifiable, Hashable {
        // 复合 identity 同 RexExternalSubtitle：同 url 不同
        // lang/label 是两条，不撞 ForEach 身份
        var id: String { url + "|" + (lang ?? "") + "|" + (label ?? "") }
        var label: String?
        var url: String
        var headers: [String: String]?
        // Rex loadSubtitle 用 title/lang，旧 label/language 并认归一
        var lang: String? = nil
        enum CodingKeys: String, CodingKey {
            case label, url, headers, title, lang, language, name, customHeaders
        }
        init(label: String?, url: String, headers: [String: String]?, lang: String? = nil) {
            self.label = label; self.url = url; self.headers = headers; self.lang = lang
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = c.firstString([.title, .label, .name])
            lang = c.firstString([.lang, .language])
            url = c.flexString(.url) ?? ""
            headers = c.flexStringDict(.customHeaders) ?? c.flexStringDict(.headers)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(label, forKey: .title); try c.encode(url, forKey: .url)
            try c.encodeIfPresent(lang, forKey: .lang)
            try c.encodeIfPresent(headers, forKey: .customHeaders)
        }
    }
    var headers: [String: String]?
    var type: String?
    var kernel: String?
    var format: String?
    var variants: [Variant]?
    var danmaku: String?
    var audio: AudioTrack?
    // 模块自报直播/时长（旧版解码丢弃）：isLive 显式值、duration 秒
    // （>0 点播实锤，<=0 无时长哨兵）。判定口径见 LiveClassifier。
    var isLive: Bool? = nil
    var duration: Double? = nil
    var isLiveContent: Bool {
        LiveClassifier.classify(explicit: isLive, type: type, url: url,
                                duration: duration)
    }
    // id/label/url 走 FlexString：数值 id（如 1080）不整表解码失败（P0-13 同类）
    struct Variant: Codable, Identifiable, Hashable {
        var id: String
        var label: String
        var url: String
        var headers: [String: String]?
        // Rex loadResource 条目：name/description/playerType/customHeaders
        var description: String? = nil
        var playerType: PlayerTypeHint? = nil
        // 画质数值字段保留（Stripchat 高档 height/bandwidth 只在
        // 数值里、label 可能只有「原画」）：丢了排序只能靠 label
        // 猜，最高档会被低档压过或菜单看不出档位。
        var height: Int? = nil
        var bandwidth: Int? = nil
        var droppedFields: [String] = []
        enum CodingKeys: String, CodingKey {
            case id, label, url, headers, name, description, playerType, customHeaders
            case height, bandwidth, resolution, droppedFields
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            url = MemoryPlaylist.materialize(c.flexString(.url) ?? "")
            label = c.firstString([.label, .name]) ?? ""
            id = nonEmptyId(c.flexString(.id),
                            fallback: nonEmptyId(label, fallback: url))
            description = c.flexString(.description)
            playerType = PlayerTypeHint.parse(c.flexString(.playerType))
            height = c.flexInt([.height])
                ?? c.flexString(.resolution).flatMap {
                    $0.split(separator: "x").last
                        .flatMap { Int($0.trimmingCharacters(
                            in: .whitespaces)) }
                }
            bandwidth = c.flexInt([.bandwidth])
            headers = c.flexStringDict(.customHeaders) ?? c.flexStringDict(.headers)
            droppedFields = (try? c.decodeIfPresent([String].self,
                                                    forKey: .droppedFields)) ?? nil ?? []
            if let raw = c.flexString(.playerType),
               !raw.trimmingCharacters(in: .whitespaces).isEmpty, playerType == nil,
               !droppedFields.contains("playerType") {
                droppedFields.append("playerType")
            }
            if (c.presentNonNull(.customHeaders) || c.presentNonNull(.headers)),
               headers == nil, !droppedFields.contains("customHeaders") {
                droppedFields.append("customHeaders")
            }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(label, forKey: .label)
            try c.encode(url, forKey: .url)
            try c.encodeIfPresent(headers, forKey: .customHeaders)
            try c.encodeIfPresent(description, forKey: .description)
            try c.encodeIfPresent(playerType, forKey: .playerType)
            try c.encodeIfPresent(height, forKey: .height)
            try c.encodeIfPresent(bandwidth, forKey: .bandwidth)
            if !droppedFields.isEmpty {
                try c.encode(droppedFields, forKey: .droppedFields)
            }
        }
    }
    struct AudioTrack: Codable, Hashable {
        var url: String
        var headers: [String: String]?
        enum CodingKeys: String, CodingKey { case url, headers }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            url = MemoryPlaylist.materialize(c.flexString(.url) ?? "")
            headers = c.flexStringDict(.headers)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(url, forKey: .url)
            try c.encodeIfPresent(headers, forKey: .headers)
        }
    }
}

// P0-13：整数走 int/uint 分支原样保存回传（ref 大整数 >2^53 旧版全走
// Double 丢精度，如 9007199254740993 变 …992）；只有小数/超 UInt64
// 范围（如 1e30）才落 Double。foundation 回 NSNumber 保整数形态进
// JSONSerialization，不被桥成 Double
enum JSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(UInt64.self) { self = .uint(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .null }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .uint(let v): try c.encode(v)
        case .number(let v): try c.encode(v.isFinite ? v : 0)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    var stringValue: String? {
        switch self {
        case .string(let v): return v.isEmpty ? nil : v
        case .int(let v): return String(v)
        case .uint(let v): return String(v)
        case .number(let v): return v.isFinite ? String(format: "%.0f", v) : nil
        case .bool(let v): return String(v)
        case .null, .array, .object: return nil
        }
    }
    var foundation: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .int(let v): return NSNumber(value: v)
        case .uint(let v): return NSNumber(value: v)
        case .number(let v): return v.isFinite ? v : 0
        case .string(let v): return v
        case .array(let v): return v.map { $0.foundation }
        case .object(let v): return v.mapValues { $0.foundation }
        }
    }
}

// MARK: - 模块校验与 i18n（R-03/R-13/R-46/R-59，1.2.0）

/// 模块静态校验（validate 口径）：元数据必填、入口固定名、参数全字符串，
/// 错误可读逐条列，不静默。输入为模块声明的 JSON 对象形态。
enum ModuleValidator {
    /// requireModules=false：落盘诊断场景 modules 未落盘时不报
    /// 入口缺失（假诊断）；完整 metadata 校验恒 true。
    static func validate(metadata: [String: Any],
                         requireModules: Bool = true) -> [ContractDiagnostic] {
        var out: [ContractDiagnostic] = []
        for key in ["id", "title", "version", "requiredVersion"] {
            guard let raw = metadata[key] else {
                out.append(ContractDiagnostic(field: key, issue: "WidgetMetadata 必填缺失"))
                continue
            }
            // 形态错与缺失分开明示：数值/对象冒充字符串不再报「缺失」
            guard let v = raw as? String else {
                out.append(ContractDiagnostic(field: key, issue: "形态错误（须为字符串）"))
                continue
            }
            if v.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(ContractDiagnostic(field: key, issue: "WidgetMetadata 必填缺失"))
            }
        }
        // 集合形态错明示：modules/globalParams/globalActions 写成
        // 对象/字符串时旧版 as? 失败当空表，要么假报缺失要么静默放行。
        // null（NSNull）视为缺失不报形态错误：合并声明无此字段时
        // 写 null（海角爱 globalActions/globalParams 诊断误报）。
        func dictList(_ raw: Any?, field: String) -> [[String: Any]]? {
            guard let raw, !(raw is NSNull) else { return nil }
            guard let list = raw as? [[String: Any]] else {
                out.append(ContractDiagnostic(
                    field: field, issue: "形态错误（须为对象数组）"))
                return nil
            }
            return list
        }
        let modules = dictList(metadata["modules"], field: "modules")
        if requireModules, metadata["modules"] == nil || metadata["modules"] is NSNull || modules?.isEmpty == true {
            out.append(ContractDiagnostic(field: "modules", issue: "入口列表缺失或为空"))
        }
        for entry in modules ?? [] {
            let id = entry["id"] as? String ?? ""
            let fn = entry["functionName"] as? String ?? ""
            let type = entry["type"] as? String ?? "video"
            if entry["id"] != nil, !(entry["id"] is String) {
                out.append(ContractDiagnostic(field: "modules.id", issue: "形态错误（须为字符串）"))
            } else if id.isEmpty {
                out.append(ContractDiagnostic(field: "modules.id", issue: "入口 id 缺失（缺省用标题计算，改标题即变入口）"))
            }
            if entry["functionName"] != nil, !(entry["functionName"] is String) {
                out.append(ContractDiagnostic(field: "modules.functionName", issue: "形态错误（须为字符串）"))
            } else if fn.isEmpty {
                out.append(ContractDiagnostic(field: "modules.functionName", issue: "入口 functionName 缺失（按钮/入口点了没回调）"))
            }
            if entry["type"] != nil, !(entry["type"] is String) {
                out.append(ContractDiagnostic(field: "modules.type", issue: "形态错误（须为字符串）"))
            }
            if type == "stream", id != "loadResource" || fn != "loadResource" {
                out.append(ContractDiagnostic(field: "loadResource", issue: "资源入口 id/functionName 必须都是 loadResource"))
            }
            if type == "subtitle", id != "loadSubtitle" || fn != "loadSubtitle" {
                out.append(ContractDiagnostic(field: "loadSubtitle", issue: "字幕入口 id/functionName 必须都是 loadSubtitle"))
            }
            if type == "danmu", !["searchDanmu", "getDetail", "getComments",
                                  "getCommentsWithSegmentTime"].contains(id) {
                out.append(ContractDiagnostic(field: "danmu", issue: "弹幕入口 id 须为 searchDanmu/getDetail/getComments"))
            }
            if type == "search" {
                out.append(ContractDiagnostic(field: "search", issue: "搜索应写顶层 search，不是 type:search 入口"))
            }
        }
        // 三档按钮声明形态：globalActions/editActions/条目 actions
        // 均须 {id,title,functionName}（functionName 缺失按钮点了没回调）
        var actionGroups: [(String, [[String: Any]])] = []
        if let ga = dictList(metadata["globalActions"], field: "globalActions") {
            actionGroups.append(("globalActions", ga))
        }
        for entry in modules ?? [] {
            if let ea = dictList(entry["editActions"], field: "editActions") {
                actionGroups.append(("editActions", ea))
            }
        }
        for (kind, group) in actionGroups {
            for action in group {
                for key in ["id", "title", "functionName"] {
                    if let raw = action[key], !(raw is String) {
                        out.append(ContractDiagnostic(
                            field: "\(kind).\(key)", issue: "形态错误（须为字符串）"))
                    } else if (action[key] as? String)?.isEmpty ?? true {
                        out.append(ContractDiagnostic(
                            field: "\(kind).\(key)", issue: "按钮声明必填缺失"))
                    }
                }
            }
        }
        // 参数一律字符串：value/enumOptions[].value/placeholders[].value
        var paramGroups: [[[String: Any]]] = []
        if let gp = dictList(metadata["globalParams"], field: "globalParams") {
            paramGroups.append(gp)
        }
        for entry in modules ?? [] {
            if let ps = dictList(entry["params"], field: "modules.params") {
                paramGroups.append(ps)
            }
        }
        for params in paramGroups {
            for param in params {
                let name = param["name"] as? String ?? "?"
                if let v = param["value"], !(v is String) {
                    out.append(ContractDiagnostic(field: "param.\(name).value", issue: "参数值必须为字符串"))
                }
                for opt in dictList(param["enumOptions"],
                                    field: "param.\(name).enumOptions") ?? [] {
                    if let v = opt["value"], !(v is String) {
                        out.append(ContractDiagnostic(field: "param.\(name).enumOptions", issue: "enumOptions value 必须为字符串"))
                    }
                }
                for ph in dictList(param["placeholders"],
                                   field: "param.\(name).placeholders") ?? [] {
                    if let v = ph["value"], !(v is String) {
                        out.append(ContractDiagnostic(field: "param.\(name).placeholders", issue: "placeholders value 必须为字符串"))
                    }
                }
                for key in ["name", "title", "type"] {
                    if let raw = param[key], !(raw is String) {
                        out.append(ContractDiagnostic(field: "param.\(name).\(key)", issue: "形态错误（须为字符串）"))
                    } else if (param[key] as? String)?.isEmpty ?? true {
                        out.append(ContractDiagnostic(field: "param.\(name).\(key)", issue: "参数声明必填缺失"))
                    }
                }
            }
        }
        return out
    }

    /// 导入诊断入口（监工 F5 死代码接线，Models 内可做部分）：
    /// 导入层把 WidgetMetadata JSON 原文喂进来即可逐条明示；
    /// ModuleStore 导入时调用并落诊断台属跨文件集成（见报告）。
    static func validate(jsonData: Data) -> [ContractDiagnostic] {
        guard let obj = (try? JSONSerialization.jsonObject(with: jsonData))
                as? [String: Any] else {
            return [ContractDiagnostic(field: "WidgetMetadata",
                                       issue: "不是 JSON 对象，无法校验")]
        }
        return validate(metadata: obj)
    }
}

/// i18n 词典解析（R-59）：键=原文，只译展示文字；查找链
/// 完整语言代码 → 文字体系（zh-TW→zh-Hant）→ 基础语言 → 原文。
enum ModuleI18n {
    static func translate(_ text: String, language: String,
                          dictionaries: [String: [String: String]]) -> String {
        let normalized = language.replacingOccurrences(of: "_", with: "-")
        var candidates = [normalized]
        let parts = normalized.lowercased().split(separator: "-").map(String.init)
        if parts.first == "zh" {
            var script = parts.dropFirst().first { $0 == "hant" || $0 == "hans" }
            let region = parts.dropFirst().first {
                $0.count == 2 && $0 != "hant" && $0 != "hans"
            }
            if script == nil, let region {
                if ["tw", "hk", "mo"].contains(region) { script = "hant" }
                if ["cn", "sg"].contains(region) { script = "hans" }
            }
            if let script { candidates.append("zh-" + script) }
            if let region, normalized.lowercased() != "zh-" + region {
                candidates.append("zh-" + region)
            }
        }
        if let base = parts.first {
            candidates.append(base)
        }
        candidates = candidates.reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        for key in candidates {
            if let hit = dictionaries[key]?[text] { return hit }
            // 大小写不敏感兜底
            if let dictKey = dictionaries.keys.first(where: {
                $0.lowercased() == key.lowercased()
            }), let hit = dictionaries[dictKey]?[text] { return hit }
        }
        return text
    }
}

/// 猫源 detail 回包播放串解析单源（2026-12-22 Da小影详情暂无
/// 播放源）：旧 findPlay 只认 vod_play_url 字符串，数组/异名键
/// （play_url/episodes/vod_play_list）全漏，detail 恒回 nil 只报
/// 通用文案、原始回包只进 NSLog 真机盲查。本枚举纯解析可单测：
/// 播放串归一（串/数组/集对象数组）、异名键递归查找、业务错误
/// 原样提取、诊断串脱敏截断、数字 id 变体。
enum CatDetailPlay {
    /// 播放串键优先级：标准键先，异名键后（同层多键不串台）。
    static let playKeys = ["vod_play_url", "play_url",
                           "vod_play_list", "episodes"]
    /// 线路名键优先级（与播放串同层取）。
    static let fromKeys = ["vod_play_from", "play_from"]

    /// 任意形态播放值归一成 `名$地址#名$地址$$$线路` 串：
    /// 字符串原样；字符串数组逐项一线路 join $$$；集对象数组
    /// （{name/title, url/link/id}）拼一线路；对象值逐值一线路
    /// （键排序保序稳定）。空/无有效项回 nil，不造假播放键。
    static func playString(from value: Any?) -> String? {
        guard let value else { return nil }
        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let a = value as? [Any] {
            // 集对象数组：每项 {name,title,url,link,id} 拼一线路
            let eps: [String] = a.compactMap { item in
                guard let d = item as? [String: Any] else { return nil }
                let url = ["url", "link", "id"].lazy
                    .compactMap { playString(from: d[$0]) }.first
                guard let url, !url.contains("$") else { return nil }
                let name = ["name", "title"].lazy
                    .compactMap { d[$0] as? String }
                    .first { !$0.isEmpty } ?? "播放"
                let clean = name
                    .replacingOccurrences(of: "$", with: " ")
                    .replacingOccurrences(of: "#", with: " ")
                return "\(clean)$\(url)"
            }
            if !eps.isEmpty { return eps.joined(separator: "#") }
            let lines = a.compactMap { playString(from: $0) }
            return lines.isEmpty ? nil : lines.joined(separator: "$$$")
        }
        if let d = value as? [String: Any] {
            let lines = d.keys.sorted().compactMap { playString(from: d[$0]) }
            return lines.isEmpty ? nil : lines.joined(separator: "$$$")
        }
        return nil
    }

    /// 递归找带播放串的层：先本层按键优先级，再子层（字典值
    /// 按键排序、数组保序，查找结果确定不随哈希序漂移）。
    /// 回 (该层字典, 归一播放串)；无播放串回 nil。
    static func findPlay(in object: Any) -> ([String: Any], String)? {
        if let d = object as? [String: Any] {
            for key in playKeys {
                // episodes 字符串数组是同一线路的集，join #；
                // 其余键字符串数组逐项一线路（playString 内 join $$$）
                if key == "episodes", let a = d[key] as? [Any],
                   a.allSatisfy({ $0 is String }) {
                    let eps = a.compactMap { playString(from: $0) }
                    if !eps.isEmpty {
                        return (d, eps.joined(separator: "#"))
                    }
                    continue
                }
                if let s = playString(from: d[key]) { return (d, s) }
            }
            for key in d.keys.sorted() {
                if let r = findPlay(in: d[key] as Any) { return r }
            }
        } else if let a = object as? [Any] {
            for v in a {
                if let r = findPlay(in: v) { return r }
            }
        }
        return nil
    }

    /// 同层线路名（字符串原样、数组 join $$$），无回 nil。
    static func playFrom(in dict: [String: Any]) -> String? {
        for key in fromKeys {
            if let s = playString(from: dict[key]) { return s }
        }
        return nil
    }

    /// detail 回包业务错误原样提取：error 串优先；message/msg
    /// 只在无播放串且非成功词时认（ok/success 不误报）。
    /// 递归一层 list/data 容器外壳。无回 nil。
    static func businessError(in object: Any) -> String? {
        guard let d = object as? [String: Any] else { return nil }
        if findPlay(in: d) != nil { return nil }
        for key in ["error", "message", "msg"] {
            guard let s = (d[key] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !s.isEmpty else { continue }
            let low = s.lowercased()
            if ["ok", "success", "成功"].contains(low) { continue }
            return s
        }
        for key in ["data", "list"] {
            if let sub = d[key], let e = businessError(in: sub) { return e }
        }
        return nil
    }

    /// 数字 id 变体：纯数字 id 才有（去重保序），非数字回空。
    static func numericIds(from ids: [String]) -> [Int] {
        var seen = Set<Int>()
        return ids.compactMap { id in
            guard !id.isEmpty, id.allSatisfy({ $0.isNumber }),
                  let n = Int(id), seen.insert(n).inserted else { return nil }
            return n
        }
    }

    /// 诊断串脱敏截断：原始回包上屏前抹 token/key/password/
    /// cookie 类键值与 URL 查询串，截 400 字。只供详情错误区
    /// 定点形态，不回完整签名直链。
    static func diagnostic(raw: String) -> String {
        var s = raw
        let patterns = [
            "(?i)\"(token|key|password|passwd|cookie|authorization|sign|signature)\"\\s*:\\s*\"[^\"]*\"",
            "(?i)(https?://[^\\s\"']+)\\?[^\\s\"']*",
        ]
        for (i, p) in patterns.enumerated() {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            let range = NSRange(s.startIndex..., in: s)
            s = re.stringByReplacingMatches(
                in: s, range: range,
                withTemplate: i == 0 ? "\"$1\":\"***\"" : "$1?***")
        }
        let flat = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return String(flat.prefix(400))
    }
}
/// TMDB 演员按名匹配单源（错配修）：旧版搜索只回 1 条就无条件
/// 直达（模糊搜索回的同名/近名陌生人冒充）、多条把模糊候选
/// 全列给用户猜。现口径：归一精确名（name/original/also_known_as）
/// 唯一才直达；多位精确先用来源作品名对 known_for 消歧、仍多
/// 位只列精确候选；零精确永不自动直达、列全部候选明示选人。
enum PersonNameMatch {
    struct Candidate: Equatable {
        var id: Int
        var names: [String]
        var knownForTitles: [String]
    }
    enum Decision: Equatable {
        case direct(Int)
        case choose([Int])
        case none
    }
    /// 归一：去空白/标点/间隔号、大小写与全半角折叠，只留字母数字
    static func normalize(_ raw: String) -> String {
        let folded = raw.folding(options: [.caseInsensitive, .widthInsensitive],
                                 locale: nil)
        return String(folded.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }).lowercased()
    }
    static func decide(query: String, workTitle: String?,
                       candidates: [Candidate]) -> Decision {
        guard !candidates.isEmpty else { return .none }
        let q = normalize(query)
        guard !q.isEmpty else { return .choose(candidates.map { $0.id }) }
        let exact = candidates.filter {
            $0.names.contains { normalize($0) == q }
        }
        if exact.count == 1 { return .direct(exact[0].id) }
        if exact.count > 1 {
            if let work = workTitle.map(normalize), !work.isEmpty {
                let inWork = exact.filter {
                    $0.knownForTitles.contains { normalize($0) == work }
                }
                if inWork.count == 1 { return .direct(inWork[0].id) }
                if inWork.count > 1 { return .choose(inWork.map { $0.id }) }
            }
            return .choose(exact.map { $0.id })
        }
        return .choose(candidates.map { $0.id })
    }
}
