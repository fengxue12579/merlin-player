import Foundation
import Darwin
import UIKit
import JavaScriptCore
import CommonCrypto
import CryptoKit
import Security

enum JSError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

// MARK: - Rex 运行时契约（1.2.0 片B + 监工五片 FAIL 退修片②）
// 口径源：Rex 官方 skill 提炼（官网 2026-12-17 复核，引擎最高 0.1.0）。
// 声明来源两路同认：Hamo 形态 hawk.{globalParams,modules,globalActions,
// meta.requiredVersion/contentType/detailCacheDuration} 与 Rex 形态
// WidgetMetadata 同名字段（title/iconurl 别名认）；双形态并存时
// 门禁字段取严。契约交付：①meta() tuple requiredVersion/
// contentType/paramsJSON/actionsJSON 落 JSModule 同名字段；
// ②configSchemaJSON 通道并入 Rex 全局参数原始声明；③导入成功后
// ModuleStore 调 RexContract.commit 落 UserDefaults
// rexContract.<id> 兜底（meta 探针不 persist，空契约清旧）。
// 入口契约 entries 驱动：id→functionName 映射、loadDetail 无条件
// 别名、数组返回 run 层归一。旧 Hamo 模块无任何 Rex 声明时
// contract=nil，行为与 1.1.x 一致（不加结果缓存、不改参数形态，
// 仅 detail/resolve/subtitle 函数缺失时认 Rex 固定名兜底）。

struct RexParamDeclRuntime: Codable {
    var name: String
    var title: String
    var type: String
    var value: String?
    var description: String?
    var enumOptions: [[String: String]] = []
    var placeholders: [[String: String]] = []
    var belongTo: [RexBelongTo] = []
    var startPage: Int?
    /// Rex 默认值：value > input 首 placeholders / enumeration 首
    /// enumOptions > 类型默认（count/offset "0"、page startPage??1、
    /// folder "-1"）；constant 须显式 value（解析期校验）；注入型无默认。
    var defaultValue: String? {
        if let value { return value }
        switch type {
        case "input": return placeholders.first?["value"] ?? ""
        case "enumeration": return enumOptions.first?["value"]
        case "count", "offset": return "0"
        case "page": return String(startPage ?? 1)
        case "folder": return "-1"
        case "password": return ""
        default: return nil
        }
    }
    var isInjected: Bool {
        ["language", "timezone", "userId", "configId"].contains(type)
    }
}

struct RexBelongTo: Codable {
    var paramName: String
    var values: [String]
}

struct RexActionDeclRuntime: Codable {
    var id: String
    var title: String
    var functionName: String
}

struct RexEntryDeclRuntime: Codable {
    var id: String
    var functionName: String
    var type: String            // video/person/detail/stream/subtitle/danmu
    var title: String?
    var subtitle: String?
    var iconurl: String?
    var cacheDuration: Double   // 秒，默认 86400，0=不缓存
    var params: [RexParamDeclRuntime] = []
    var editActions: [RexActionDeclRuntime] = []
}

struct RexModuleContract: Codable {
    var requiredVersion: String?
    var contentType: String?
    var detailCacheDuration: Double = 60
    var continuousPlay: Bool = false
    var globalParams: [RexParamDeclRuntime] = []
    var entries: [RexEntryDeclRuntime] = []
    var globalActions: [RexActionDeclRuntime] = []
    var searchFunctionName: String?
    var searchParams: [RexParamDeclRuntime] = []
    // 显式声明标记（可选字段保旧 rexContract 解码兼容）：只声明
    // detailCacheDuration=60 / continuousPlay=false 也是契约，
    // 不能因等于默认值被 isEmpty 吞掉（监工 F4）。
    var detailCacheDurationDeclared: Bool? = nil
    var continuousPlayDeclared: Bool? = nil

    var isEmpty: Bool {
        requiredVersion == nil && contentType == nil
            && globalParams.isEmpty && entries.isEmpty
            && globalActions.isEmpty && searchFunctionName == nil
            && searchParams.isEmpty
            && !(detailCacheDurationDeclared ?? (detailCacheDuration != 60))
            && !(continuousPlayDeclared ?? continuousPlay)
    }
    func entry(for name: String) -> RexEntryDeclRuntime? {
        entries.first { $0.functionName == name || $0.id == name }
    }
    /// 声明里能查到的 functionName 全集。条目 actions 写在返回
    /// 条目里、不在声明中，天然不在此表——条目动作走专用放行
    /// 通道（callAction / actionId+itemId 形态），不靠此表（F2）。
    var declaredFunctionNames: Set<String> {
        var s = Set(entries.map { $0.functionName })
        s.formUnion(globalActions.map { $0.functionName })
        for e in entries { s.formUnion(e.editActions.map { $0.functionName }) }
        if let f = searchFunctionName { s.insert(f) }
        // loadDetail 是 Rex 固定名、不在 modules[] 声明，但属契约
        // 入口：别名无条件触发，不以声明为前提（监工 F1）。
        s.insert("loadDetail")
        return s
    }
    func isGlobalAction(_ functionName: String) -> Bool {
        globalActions.contains { $0.functionName == functionName }
    }
    func isAction(_ functionName: String) -> Bool {
        isGlobalAction(functionName)
            || entries.contains { $0.editActions.contains { $0.functionName == functionName } }
    }
}

/// 三档按钮回调结果（global/edit/条目 actions 共用）。globalParams
/// 只回写已声明全局参数；openUrl 交 UI 呈现网页（运行时不擅自跳）。
struct RexActionResult {
    var message: String?
    var refresh: Bool = false
    var globalParams: [String: String] = [:]
    var openUrl: String?
    var callbackAction: String?
}

/// 网页回调 URL 解析结果：action 非空交 UI 调 host.call(action,…)
/// （query 为网页追加参数）；否则 KV 已回写（written* 为实际落盘键）。
struct RexCallbackOutcome {
    var moduleId: String
    var actionFunctionName: String?
    var query: [String: String] = [:]
    var writtenGlobalParams: [String] = []
    var writtenStorageKeys: [String] = []
}

enum RexContract {
    /// 宿主能力档位定死：支持到 Rex 引擎 0.1.0 语义
    /// （0.0.6 基线/0.0.7 contentType/0.0.9 按钮/0.1.0 全局动作+
    /// openWebView/alert/网页回调）。超档可读报错，不静默失效。
    static let hostCapabilityVersion = "0.1.0"
    static let paramTypes: Set<String> = [
        "input", "enumeration", "password", "language", "page",
        "count", "offset", "folder", "constant", "timezone",
        "userId", "configId",
    ]
    // detail：聚合短剧等 Rex 模块把 loadDetail 显式声明进
    // modules[] 且 type="detail"（真机导入被拒实锤），须认；
    // detail 入口不进 video 分区（entryCategories 只认 video），
    // 调用走 loadDetail 固定名别名，与未声明时同路。
    static let entryTypes: Set<String> = [
        "video", "person", "detail", "stream", "subtitle", "danmu",
    ]

    static func stringify(_ v: Any?) -> String? {
        guard let v, !(v is NSNull) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber {
            // Bool 在 JSON 里也是 NSNumber：objCType "c" 区分
            if String(cString: n.objCType) == "c" {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        }
        return nil
    }

    /// 版本比较：点分数字段逐段比，缺段补 0；非法格式回 nil。
    static func versionParts(_ v: String) -> [Int]? {
        let parts = v.split(separator: ".").map(String.init)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var out: [Int] = []
        for p in parts {
            guard let n = Int(p), n >= 0 else { return nil }
            out.append(n)
        }
        return out
    }
    static func versionExceeds(_ v: String, _ cap: String) -> Bool? {
        guard let a = versionParts(v), let b = versionParts(cap) else { return nil }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// 能力门禁：超档/音乐听书/未知 contentType 一律可读错误。
    /// shortDrama 允许运行（无专用壳，边界见报告）；video/未声明放行。
    static func gateError(requiredVersion: String?,
                          contentType: String?) -> String? {
        if let rv = requiredVersion, !rv.isEmpty {
            guard let over = versionExceeds(rv, hostCapabilityVersion) else {
                return "模块 requiredVersion 格式不合法: \(rv)（须点分数字，如 0.1.0）"
            }
            if over {
                return "模块需要 Rex 引擎 \(rv)，MerlinPlayer 宿主能力档位到 \(hostCapabilityVersion)，缺 \(rv) 能力，未运行（不静默失效）"
            }
        }
        if let ct = contentType, !ct.isEmpty {
            switch ct {
            case "video", "shortDrama":
                break
            case "music", "audiobook":
                return "该模块是\(ct == "music" ? "音乐" : "听书")模块（contentType=\(ct)），MerlinPlayer 不做音乐/听书原生页，无法运行"
            default:
                return "模块 contentType 不支持: \(ct)（只认 video/shortDrama，音乐/听书不做）"
            }
        }
        return nil
    }

    // MARK: 声明解析（meta 原始 JSON → 契约，非法声明可读报错）
    // 畸形声明一律抛可读错误，不静默丢弃/降级（监工 F5）。
    static func isIdentifier(_ s: String) -> Bool {
        guard let first = s.first,
              first.isLetter || first == "_" || first == "$" else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
    }
    /// 声明字段若出现必须是字符串（数字/对象不静默 stringify 掩盖畸形）。
    private static func rawString(_ o: [String: Any], _ key: String,
                                  scope: String) throws -> String? {
        guard let v = o[key], !(v is NSNull) else { return nil }
        guard let s = v as? String else {
            throw JSError.message("\(scope) 字段 \(key) 必须是字符串")
        }
        return s
    }
    private static func options(_ raw: Any?, scope: String,
                                field: String) throws -> [[String: String]] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let arr = raw as? [Any] else {
            throw JSError.message("\(scope) \(field) 必须是数组")
        }
        return try arr.enumerated().map { idx, el in
            if let s = el as? String { return ["value": s, "title": s] }
            guard let o = el as? [String: Any] else {
                throw JSError.message("\(scope) \(field)[\(idx)] 必须是字符串或 {value,title} 对象")
            }
            guard let v = stringify(o["value"]) else {
                throw JSError.message("\(scope) \(field)[\(idx)] 缺 value")
            }
            if let t = o["title"], !(t is NSNull), stringify(t) == nil {
                throw JSError.message("\(scope) \(field)[\(idx)] title 必须是字符串")
            }
            return ["value": v, "title": stringify(o["title"]) ?? v]
        }
    }
    static func parseParams(_ raw: Any?, scope: String) throws -> [RexParamDeclRuntime] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let arr = raw as? [Any] else {
            throw JSError.message("\(scope) 必须是参数声明数组")
        }
        var seen = Set<String>()
        return try arr.enumerated().map { idx, el in
            guard let o = el as? [String: Any] else {
                throw JSError.message("\(scope)[\(idx)] 必须是参数声明对象")
            }
            guard let name = try rawString(o, "name", scope: scope),
                  !name.isEmpty else {
                throw JSError.message("\(scope) 有参数缺 name（必填）")
            }
            guard seen.insert(name).inserted else {
                throw JSError.message("\(scope) 参数重名: \(name)")
            }
            // Rex 参数必填 name/title/type，缺 title 不再拿 name 冒充
            guard let title = try rawString(o, "title", scope: scope),
                  !title.isEmpty else {
                throw JSError.message("\(scope) 参数 \(name) 缺 title（必填）")
            }
            guard let type = try rawString(o, "type", scope: scope),
                  paramTypes.contains(type) else {
                throw JSError.message("\(scope) 参数 \(name) 类型不支持: \(stringify(o["type"]) ?? "未声明")（类型表 input/enumeration/password/language/page/count/offset/folder/constant/timezone/userId/configId）")
            }
            if let v = o["value"], !(v is NSNull), stringify(v) == nil {
                throw JSError.message("\(scope) 参数 \(name) value 必须是字符串")
            }
            let value = stringify(o["value"])
            let enums = try options(o["enumOptions"], scope: "\(scope) 参数 \(name)",
                                    field: "enumOptions")
            if type == "constant", value == nil {
                throw JSError.message("\(scope) 参数 \(name) 是 constant，必须显式写 value")
            }
            if type == "enumeration", enums.isEmpty {
                throw JSError.message("\(scope) 参数 \(name) 是 enumeration，必须给 enumOptions")
            }
            var belong: [RexBelongTo] = []
            if let rawBelong = o["belongTo"], !(rawBelong is NSNull) {
                let belongList: [[String: Any]]
                if let d = rawBelong as? [String: Any] { belongList = [d] }
                else if let a = rawBelong as? [Any] {
                    belongList = try a.enumerated().map { bi, bel in
                        guard let bd = bel as? [String: Any] else {
                            throw JSError.message("\(scope) 参数 \(name) belongTo[\(bi)] 必须是 {paramName,value} 对象")
                        }
                        return bd
                    }
                } else {
                    throw JSError.message("\(scope) 参数 \(name) belongTo 必须是 {paramName,value} 或其数组")
                }
                for b in belongList {
                    guard let pn = stringify(b["paramName"]) ?? stringify(b["name"]),
                          !pn.isEmpty else {
                        throw JSError.message("\(scope) 参数 \(name) belongTo 缺 paramName")
                    }
                    let vals: [String]
                    if let list = b["value"] as? [Any] {
                        vals = try list.map { v in
                            guard let sv = stringify(v) else {
                                throw JSError.message("\(scope) 参数 \(name) belongTo value 必须是字符串数组")
                            }
                            return sv
                        }
                    } else if let one = stringify(b["value"]) {
                        vals = [one]
                    } else {
                        throw JSError.message("\(scope) 参数 \(name) belongTo 缺 value")
                    }
                    guard !vals.isEmpty else {
                        throw JSError.message("\(scope) 参数 \(name) belongTo value 不能为空数组")
                    }
                    belong.append(RexBelongTo(paramName: pn, values: vals))
                }
            }
            var startPage: Int?
            if let sp = o["startPage"], !(sp is NSNull) {
                guard let n = sp as? NSNumber,
                      String(cString: n.objCType) != "c",
                      n.doubleValue == Double(n.intValue), n.intValue >= 0 else {
                    throw JSError.message("\(scope) 参数 \(name) startPage 必须是非负整数")
                }
                startPage = n.intValue
            }
            if let d = o["description"], !(d is NSNull), stringify(d) == nil {
                throw JSError.message("\(scope) 参数 \(name) description 必须是字符串")
            }
            return RexParamDeclRuntime(
                name: name, title: title, type: type, value: value,
                description: stringify(o["description"]),
                enumOptions: enums,
                placeholders: try options(o["placeholders"],
                                          scope: "\(scope) 参数 \(name)",
                                          field: "placeholders"),
                belongTo: belong,
                startPage: startPage)
        }
    }
    static func parseActions(_ raw: Any?, scope: String) throws -> [RexActionDeclRuntime] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let arr = raw as? [Any] else {
            throw JSError.message("\(scope) 必须是按钮声明数组")
        }
        var seen = Set<String>()
        return try arr.enumerated().map { idx, el in
            guard let o = el as? [String: Any] else {
                throw JSError.message("\(scope)[\(idx)] 必须是按钮声明对象")
            }
            guard let fn = try rawString(o, "functionName", scope: scope),
                  !fn.isEmpty else {
                throw JSError.message("\(scope) 有按钮缺 functionName（必填）")
            }
            guard isIdentifier(fn) else {
                throw JSError.message("\(scope) 按钮 functionName 不是合法函数名: \(fn)")
            }
            // Rex 按钮必填 {id,title,functionName}，缺 id/title 不再兜底冒充
            guard let aid = try rawString(o, "id", scope: scope),
                  !aid.isEmpty else {
                throw JSError.message("\(scope) 按钮 \(fn) 缺 id（必填）")
            }
            guard seen.insert(aid).inserted else {
                throw JSError.message("\(scope) 按钮 id 重复: \(aid)")
            }
            guard let title = try rawString(o, "title", scope: scope),
                  !title.isEmpty else {
                throw JSError.message("\(scope) 按钮 \(aid) 缺 title（必填）")
            }
            return RexActionDeclRuntime(id: aid, title: title, functionName: fn)
        }
    }
    /// 从 meta 脚本回包解析契约。固定名门禁：stream 入口 id 与
    /// functionName 必须都是 loadResource，subtitle 必须
    /// loadSubtitle（换名 App 不会调用，声明期就可读报错）；
    /// danmu 入口 id 固定三段+分段，functionName 任意但须合法
    /// 标识符且函数真实存在（存在性在 meta() 用 present 验，F5）。
    /// 双形态（hawk + WidgetMetadata）requiredVersion 取最高、
    /// contentType 取最严，不许一形态声明绕过另一形态门禁（F5）。
    static func parse(meta obj: [String: Any]) throws -> RexModuleContract {
        var c = RexModuleContract()
        // requiredVersion 候选（单值 + 双形态数组）：逐个验字符串
        // 与格式，取最高档作门禁口径
        var rvCandidates: [String] = []
        if let v = obj["requiredVersion"], !(v is NSNull) {
            guard let s = v as? String else {
                throw JSError.message("requiredVersion 必须是字符串（如 \"0.1.0\"）")
            }
            if !s.isEmpty { rvCandidates.append(s) }
        }
        if let raw = obj["requiredVersions"], !(raw is NSNull) {
            guard let arr = raw as? [Any] else {
                throw JSError.message("requiredVersion 声明畸形（双形态候选非数组）")
            }
            for v in arr where !(v is NSNull) {
                // candidates 畸形标记（循环引用等）抛错不跳过绕门禁
                if let d = v as? [String: Any],
                   d["__malformed"] != nil {
                    throw JSError.message("requiredVersion 声明畸形（不可 JSON 化）")
                }
                guard let s = v as? String else {
                    throw JSError.message("requiredVersion 必须是字符串（如 \"0.1.0\"）")
                }
                if !s.isEmpty, !rvCandidates.contains(s) { rvCandidates.append(s) }
            }
        }
        for rv in rvCandidates where versionParts(rv) == nil {
            throw JSError.message("模块 requiredVersion 格式不合法: \(rv)（须点分数字，如 0.1.0）")
        }
        c.requiredVersion = rvCandidates.max {
            (versionExceeds($1, $0) ?? false)
        }
        var ctCandidates: [String] = []
        if let v = obj["contentType"], !(v is NSNull) {
            guard let s = v as? String else {
                throw JSError.message("contentType 必须是字符串")
            }
            if !s.isEmpty { ctCandidates.append(s) }
        }
        if let raw = obj["contentTypes"], !(raw is NSNull) {
            guard let arr = raw as? [Any] else {
                throw JSError.message("contentType 声明畸形（双形态候选非数组）")
            }
            for v in arr where !(v is NSNull) {
                if let d = v as? [String: Any],
                   d["__malformed"] != nil {
                    throw JSError.message("contentType 声明畸形（不可 JSON 化）")
                }
                guard let s = v as? String else {
                    throw JSError.message("contentType 必须是字符串")
                }
                if !s.isEmpty, !ctCandidates.contains(s) { ctCandidates.append(s) }
            }
        }
        // 最严优先：任一形态声明 music/audiobook/未知值都进门禁，
        // 不被另一形态的 video 盖掉
        c.contentType = ctCandidates.first {
            !["video", "shortDrama"].contains($0)
        } ?? ctCandidates.first
        if let raw = obj["detailCacheDuration"], !(raw is NSNull) {
            guard let n = raw as? NSNumber,
                  String(cString: n.objCType) != "c",
                  n.doubleValue.isFinite, n.doubleValue >= 0 else {
                throw JSError.message("detailCacheDuration 必须是非负数字（秒）")
            }
            c.detailCacheDuration = min(n.doubleValue, 86400 * 30)
            c.detailCacheDurationDeclared = true
        }
        if let raw = obj["continuousPlay"], !(raw is NSNull) {
            guard let n = raw as? NSNumber,
                  String(cString: n.objCType) == "c" else {
                throw JSError.message("continuousPlay 必须是布尔值")
            }
            c.continuousPlay = n.boolValue
            c.continuousPlayDeclared = true
        }
        c.globalParams = try parseParams(obj["globalParams"], scope: "globalParams")
        c.globalActions = try parseActions(obj["globalActions"], scope: "globalActions")
        if let rawSearch = obj["searchDecl"], !(rawSearch is NSNull) {
            if let search = rawSearch as? [String: Any] {
                // functionName 缺省（未写/null）认固定名 search；
                // 显式空串/非字符串仍是畸形，不静默兜底
                let fn = try rawString(search, "functionName",
                                       scope: "search") ?? "search"
                guard !fn.isEmpty else {
                    throw JSError.message("search functionName 不能为空字符串（缺省认 search）")
                }
                guard isIdentifier(fn) else {
                    throw JSError.message("search functionName 不是合法函数名: \(fn)")
                }
                c.searchFunctionName = fn
                c.searchParams = try parseParams(search["params"],
                                                 scope: "search.params")
            } else if let s = rawSearch as? String, !s.isEmpty {
                guard isIdentifier(s) else {
                    throw JSError.message("search functionName 不是合法函数名: \(s)")
                }
                c.searchFunctionName = s
            } else {
                throw JSError.message("search 声明必须是 {functionName,params} 对象或函数名字符串")
            }
        }
        if let raw = obj["modules"], !(raw is NSNull) {
            guard let arr = raw as? [Any] else {
                throw JSError.message("modules 必须是入口声明数组")
            }
            var seenIds = Set<String>()
            c.entries = try arr.enumerated().map { idx, el in
                guard let o = el as? [String: Any] else {
                    throw JSError.message("modules[\(idx)] 必须是入口声明对象")
                }
                guard let fn = try rawString(o, "functionName",
                                             scope: "modules[\(idx)]"),
                      !fn.isEmpty else {
                    throw JSError.message("modules 有入口缺 functionName（必填）")
                }
                guard isIdentifier(fn) else {
                    throw JSError.message("入口 functionName 不是合法函数名: \(fn)")
                }
                var type: String
                let typeDeclared: Bool
                if let t = try rawString(o, "type", scope: "入口 \(fn)") {
                    type = t
                    typeDeclared = true
                } else {
                    type = "video"
                    typeDeclared = false
                }
                guard entryTypes.contains(type) else {
                    throw JSError.message("入口 \(fn) type 不支持: \(type)（video/person/detail/stream/subtitle/danmu）")
                }
                // id 缺省：Rex 用标题计算（算法未公开不猜），
                // Merlin 用 functionName 兜底，改标题不丢入口身份；
                // id 出现则必须是非空字符串且不重复
                let eid: String
                if let declaredId = try rawString(o, "id", scope: "入口 \(fn)") {
                    guard !declaredId.isEmpty else {
                        throw JSError.message("入口 \(fn) id 不能为空字符串")
                    }
                    eid = declaredId
                } else {
                    eid = fn
                }
                guard seenIds.insert(eid).inserted else {
                    throw JSError.message("modules 入口 id 重复: \(eid)")
                }
                // type 未声明时按固定 id 推断（danmu 三段/
                // loadResource/loadSubtitle/loadDetail），不让
                // 弹幕/资源/详情入口冒充 video 分区进首页
                // categories（片②二轮；detail 兼容补 loadDetail）
                if !typeDeclared {
                    if ["searchDanmu", "getDetail", "getComments",
                        "getCommentsWithSegmentTime"].contains(eid) {
                        type = "danmu"
                    } else if eid == "loadResource" {
                        type = "stream"
                    } else if eid == "loadSubtitle" {
                        type = "subtitle"
                    } else if ["loadDetail", "detail"].contains(eid)
                        || ["loadDetail", "detail"].contains(fn) {
                        type = "detail"
                    }
                }
                // detail 入口 functionName 必须是固定名（调用走
                // loadDetail 别名候选，换自定义名不会被调用，
                // 与 stream/subtitle 同口径可读报错不静默失效）
                if type == "detail",
                   !["loadDetail", "detail"].contains(fn) {
                    throw JSError.message("详情入口 functionName 必须是 loadDetail 或 detail（当前 id=\(eid) functionName=\(fn)），换名不会被调用")
                }
                if type == "stream", eid != "loadResource" || fn != "loadResource" {
                    throw JSError.message("资源入口 id 与 functionName 必须都是 loadResource（当前 id=\(eid) functionName=\(fn)），换名不会被调用")
                }
                if type == "subtitle", eid != "loadSubtitle" || fn != "loadSubtitle" {
                    throw JSError.message("字幕入口 id 与 functionName 必须都是 loadSubtitle（当前 id=\(eid) functionName=\(fn)），换名不会被调用")
                }
                if type == "danmu",
                   !["searchDanmu", "getDetail", "getComments",
                     "getCommentsWithSegmentTime"].contains(eid) {
                    throw JSError.message("弹幕入口 id 必须是 searchDanmu/getDetail/getComments/getCommentsWithSegmentTime（当前 \(eid)）")
                }
                var cache = 86400.0
                if let rawCache = o["cacheDuration"], !(rawCache is NSNull) {
                    guard let n = rawCache as? NSNumber,
                          String(cString: n.objCType) != "c",
                          n.doubleValue.isFinite, n.doubleValue >= 0 else {
                        throw JSError.message("入口 \(eid) cacheDuration 必须是非负数字（秒）")
                    }
                    cache = min(n.doubleValue, 86400 * 30)
                }
                for field in ["title", "subtitle", "iconurl", "iconUrl", "iconURL"] {
                    _ = try rawString(o, field, scope: "入口 \(eid)")
                }
                return RexEntryDeclRuntime(
                    id: eid, functionName: fn, type: type,
                    title: stringify(o["title"]),
                    subtitle: stringify(o["subtitle"]),
                    iconurl: stringify(o["iconurl"]) ?? stringify(o["iconUrl"])
                        ?? stringify(o["iconURL"]),
                    cacheDuration: cache,
                    params: try parseParams(o["params"], scope: "入口 \(eid) params"),
                    editActions: try parseActions(o["editActions"],
                                                  scope: "入口 \(eid) editActions"))
            }
        }
        // belongTo 目标必须真实声明（全局或同入口/search），
        // 指向不存在参数的声明是畸形，不静默当永远隐藏
        func checkBelong(_ params: [RexParamDeclRuntime],
                         scopeNames: Set<String>, scope: String) throws {
            for p in params {
                for cond in p.belongTo where !scopeNames.contains(cond.paramName) {
                    throw JSError.message("\(scope) 参数 \(p.name) belongTo 指向未声明参数: \(cond.paramName)")
                }
            }
        }
        let globalNames = Set(c.globalParams.map { $0.name })
        try checkBelong(c.globalParams, scopeNames: globalNames,
                        scope: "globalParams")
        try checkBelong(c.searchParams,
                        scopeNames: globalNames.union(c.searchParams.map { $0.name }),
                        scope: "search.params")
        for e in c.entries {
            try checkBelong(e.params,
                            scopeNames: globalNames.union(e.params.map { $0.name }),
                            scope: "入口 \(e.id) params")
        }
        return c
    }

    // MARK: 契约持久化与读取
    // 优先 JSModule 落盘字段（paramsJSON/actionsJSON/requiredVersion/
    // contentType），否则读导入成功后 commit 落的 rexContract.<id>
    // 兜底。meta 探针不 persist（探针可能被跳过/拒绝，落盘归导入
    // 成功后 ModuleStore 调 commit，监工 F4）。模块字段在场时解析
    // 结果为权威：解析失败/空契约不回退旧 rexContract（防旧门禁/
    // 旧入口复活），失败以可读错误上抛不静默当无契约运行。
    private static let cacheLock = NSLock()
    private static var cache: [String: (fingerprint: String,
                                        contract: RexModuleContract)] = [:]
    private static func fingerprint(_ module: JSModule) -> String {
        "\(module.version)|\(module.code.utf8.count)|\(module.paramsJSON?.count ?? -1)|\(module.actionsJSON?.count ?? -1)"
    }
    static func persist(_ contract: RexModuleContract, moduleId: String) {
        // 编码失败记诊断不静默（监工二轮片②-8）：内存缓存仍更新，
        // 但兜底落盘缺失须可见，不冒充已 persist
        do {
            let data = try JSONEncoder().encode(contract)
            guard let s = String(data: data, encoding: .utf8) else {
                throw JSError.message("契约编码非 UTF-8")
            }
            UserDefaults.standard.set(s, forKey: "rexContract.\(moduleId)")
        } catch {
            JSModuleHost.recordDiagError(
                moduleId: moduleId,
                message: "rexContract 兜底落盘失败: \(error.localizedDescription)")
        }
        cacheLock.lock()
        cache[moduleId] = ("", contract)
        cacheLock.unlock()
    }
    /// 清旧契约（空契约导入成功/删模块）：UD 兜底 + 内存缓存同清。
    static func clear(moduleId: String) {
        UserDefaults.standard.removeObject(forKey: "rexContract.\(moduleId)")
        cacheLock.lock(); cache[moduleId] = nil; cacheLock.unlock()
    }
    /// 导入成功后提交契约（ModuleStore upsert 成功路调用）：
    /// 有契约字段则解析落兜底，无字段（空契约）则清旧契约。
    /// 解析失败清旧并回可读错误串，调用方记导入结果不静默。
    @discardableResult
    static func commit(for module: JSModule) -> String? {
        let hasFields = module.paramsJSON != nil || module.actionsJSON != nil
            || module.requiredVersion != nil || module.contentType != nil
        guard hasFields else {
            clear(moduleId: module.id)
            return nil
        }
        do {
            let c = try parsePersistedFields(module)
            if c.isEmpty {
                clear(moduleId: module.id)
            } else {
                persist(c, moduleId: module.id)
                cacheLock.lock()
                cache[module.id] = (fingerprint(module), c)
                cacheLock.unlock()
            }
            return nil
        } catch {
            clear(moduleId: module.id)
            return error.localizedDescription
        }
    }
    /// 契约加载结果：error 非空 = 声明在场但解析失败，调用方须
    /// 抛错（不回退旧契约、不当无契约 Hamo 放行绕门禁）。
    static func load(for module: JSModule)
        -> (contract: RexModuleContract?, error: String?) {
        let hasFields = module.paramsJSON != nil || module.actionsJSON != nil
            || module.requiredVersion != nil || module.contentType != nil
        if hasFields {
            do {
                let c = try parsePersistedFields(module)
                if c.isEmpty {
                    // 空契约权威：清旧兜底防复活
                    clear(moduleId: module.id)
                    return (nil, nil)
                }
                cacheLock.lock()
                cache[module.id] = (fingerprint(module), c)
                cacheLock.unlock()
                return (c, nil)
            } catch {
                // 解析失败不回退旧契约：兜底记录同清，防字段移除后复活
                clear(moduleId: module.id)
                return (nil, "模块契约声明解析失败: \(error.localizedDescription)（请重新导入模块）")
            }
        }
        cacheLock.lock()
        let hit = cache[module.id]
        cacheLock.unlock()
        if let hit, hit.fingerprint.isEmpty
            || hit.fingerprint == fingerprint(module) {
            return (hit.contract.isEmpty ? nil : hit.contract, nil)
        }
        guard let s = UserDefaults.standard.string(forKey: "rexContract.\(module.id)")
        else { return (nil, nil) }
        guard let data = s.data(using: .utf8),
              let c = try? JSONDecoder().decode(RexModuleContract.self, from: data)
        else {
            return (nil, "模块契约兜底记录损坏，无法校验门禁（请重新导入模块）")
        }
        if c.isEmpty {
            clear(moduleId: module.id)
            return (nil, nil)
        }
        cacheLock.lock()
        cache[module.id] = (fingerprint(module), c)
        cacheLock.unlock()
        return (c, nil)
    }
    static func contract(for module: JSModule) -> RexModuleContract? {
        load(for: module).contract
    }
    /// paramsJSON 形态 {globalParams,modules[],detailCacheDuration,
    /// continuousPlay,search}；actionsJSON {globalActions,modules[]}
    /// （与 meta() 产出同形，UI 片多形态认读兼容）。JSON 本身
    /// 损坏也抛可读错误，不静默当空声明。
    private static func parsePersistedFields(_ module: JSModule) throws -> RexModuleContract {
        var obj: [String: Any] = [:]
        if let rv = module.requiredVersion { obj["requiredVersion"] = rv }
        if let ct = module.contentType { obj["contentType"] = ct }
        func merge(_ raw: String?, field: String) throws {
            guard let raw else { return }
            guard let data = raw.data(using: .utf8),
                  let dict = (try? JSONSerialization.jsonObject(with: data))
                    as? [String: Any] else {
                throw JSError.message("\(field) 不是合法 JSON 对象")
            }
            for (k, v) in dict where obj[k] == nil { obj[k] = v }
            // actionsJSON.modules 只带 editActions：按 id 并回
            // paramsJSON.modules 全声明，不整表覆盖丢入口
            if field == "actionsJSON",
               let actMods = dict["modules"] as? [[String: Any]],
               var mods = obj["modules"] as? [[String: Any]] {
                for am in actMods {
                    guard let aid = am["id"] as? String,
                          let edits = am["editActions"] else { continue }
                    if let i = mods.firstIndex(where: {
                        ($0["id"] as? String) == aid
                            || ($0["functionName"] as? String) == aid
                    }), mods[i]["editActions"] == nil {
                        mods[i]["editActions"] = edits
                    }
                }
                obj["modules"] = mods
            }
        }
        try merge(module.paramsJSON, field: "paramsJSON")
        try merge(module.actionsJSON, field: "actionsJSON")
        if obj["searchDecl"] == nil, let s = obj["search"] {
            obj["searchDecl"] = s
        }
        return try parse(meta: obj)
    }
    /// paramsJSON/actionsJSON 产出（meta tuple 与落盘同形）
    static func paramsJSON(_ c: RexModuleContract,
                           rawGlobalParams: Any?, rawModules: Any?,
                           rawSearch: Any?) throws -> String {
        var obj: [String: Any] = [
            "globalParams": rawGlobalParams ?? [],
            "modules": rawModules ?? [],
            "detailCacheDuration": c.detailCacheDuration,
            "continuousPlay": c.continuousPlay,
        ]
        if let rawSearch, !(rawSearch is NSNull) { obj["search"] = rawSearch }
        // 序列化失败抛可读错不回 nil 静默丢声明（片②-8）
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: obj)
        } catch {
            throw JSError.message("paramsJSON 序列化失败: \(error.localizedDescription)")
        }
        guard let s = String(data: data, encoding: .utf8) else {
            throw JSError.message("paramsJSON 序列化非 UTF-8")
        }
        return s
    }
    static func actionsJSON(rawGlobalActions: Any?,
                            rawModules: Any?) throws -> String {
        var obj: [String: Any] = ["globalActions": rawGlobalActions ?? []]
        if let mods = rawModules as? [[String: Any]] {
            obj["modules"] = mods.compactMap { m -> [String: Any]? in
                guard m["editActions"] != nil else { return nil }
                return ["id": m["id"] ?? m["functionName"] ?? "",
                        "editActions": m["editActions"] ?? []]
            }
        }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: obj)
        } catch {
            throw JSError.message("actionsJSON 序列化失败: \(error.localizedDescription)")
        }
        guard let s = String(data: data, encoding: .utf8) else {
            throw JSError.message("actionsJSON 序列化非 UTF-8")
        }
        return s
    }

    // MARK: 参数组合六步（Rex 定死顺序，监工 F3 重排）
    // ①调用方传入（标量一律字符串化，未声明 page 也不数字直达）
    // ②用户保存的全局参数覆盖同名（含空串；只覆盖 globalParams
    //   声明名，不覆盖 page/offset/constant/注入型——page/offset
    //   是宿主翻页位置、constant 只读、注入型宿主给）
    // ③补默认：global 与入口同名时入口声明生效（入口默认优先于
    //   全局默认），其余依次 globalParams、入口 params
    // ④belongTo 隐藏不补默认、已保存值仍传（②已生效）；快照取
    //   ②覆盖后的有效值（保存值决定显隐，不被调用方旧值误导）
    // ⑤language/timezone/userId/configId 声明才注入（覆盖一切）
    // ⑥page/offset 无显式值宿主提供（可见才补；隐藏不补值）
    // constant 可见时恒为声明 value，调用方/保存值都改不了；
    // constant 隐藏时不传（④）。未声明调用方参数原样透传但标量
    // 字符串化（Rex 函数收到的参数全是字符串；extra/ref 等对象
    // 形态是 Merlin 宿主上下文，保留对象不猜）。
    static func compose(contract: RexModuleContract,
                        entryDecl: RexEntryDeclRuntime?,
                        includeSearchParams: Bool,
                        caller: [String: Any],
                        saved: [String: Any],
                        moduleId: String) -> [String: Any] {
        let globalNames = Set(contract.globalParams.map { $0.name })
        // 同名去重：入口/search 声明替换全局声明（入口默认生效）
        var declared = contract.globalParams
        var extra: [RexParamDeclRuntime] = []
        if includeSearchParams { extra += contract.searchParams }
        if let entryDecl { extra += entryDecl.params }
        for d in extra {
            declared.removeAll { $0.name == d.name }
            declared.append(d)
        }
        var result = caller
        // ① 调用方标量字符串化（含未声明 page/keyword 等）
        for (k, v) in result {
            if let s = stringify(v) { result[k] = s }
        }
        // ② 保存全局覆盖（含空串）：只认 globalParams 声明名，
        // 不覆盖 page/offset/constant/注入型
        for d in declared where globalNames.contains(d.name)
            && !d.isInjected && d.type != "constant"
            && d.type != "page" && d.type != "offset" {
            if let v = saved[d.name], let s = stringify(v) {
                result[d.name] = s
            }
        }
        // ②b 二级 chip 子 id 解码：categoryId 编码入口/枚举参数/
        // 值时注入该参数（chip 选中值优先于保存值），categoryId
        // 还原入口 id 不把编码串喂模块（参数名恰为 categoryId
        // 时保留枚举值本身）。
        if let entryDecl,
           let child = RexEnumChild.parse(
               stringify(result["categoryId"]) ?? ""),
           child.entryId == entryDecl.id,
           entryDecl.params.contains(where: {
               $0.name == child.param && $0.type == "enumeration"
           }) {
            result[child.param] = child.value
            if child.param != "categoryId" {
                result["categoryId"] = entryDecl.id
            }
        }
        // ②b2 filters 筛选行注入(2026-12-22 聚合短剧二级分类):
        // UI 点 sub 筛选以 filters:{sub:值} 传 category,声明为
        // enumeration 的同名参数取筛选值(优先保存值),随后②c
        // 值域校验越界回落首选项。未声明键不注入不污染。
        if let fdict = result["filters"] as? [String: Any] {
            for d in declared where d.type == "enumeration" {
                if let v = stringify(fdict[d.name]) {
                    result[d.name] = v
                }
            }
        }
        // ②c 枚举值域校验（溏心次元分类空）：调用方/保存值越界
        // （如 categoryId 枚举收到入口 id）回落首选项，快照与
        // belongTo 按回落后的有效值判。
        for d in declared where d.type == "enumeration" {
            if let v = stringify(result[d.name]) {
                result[d.name] = RexEnumChild.sanitized(
                    v, options: d.enumOptions.compactMap { $0["value"] })
            }
        }
        // belongTo 快照：②覆盖后的有效值，缺失用声明默认
        // （控制参数未传时其默认值决定显隐）
        var snapshot: [String: String] = [:]
        for d in declared {
            // constant 以声明值为准（调用方值不算），注入型以宿主
            // 将注入的值为准，其余取②后有效值/声明默认
            let effective: String?
            if d.type == "constant" {
                effective = d.value
            } else if d.type == "language" {
                effective = Locale.preferredLanguages.first ?? "zh-CN"
            } else if d.type == "timezone" {
                effective = TimeZone.current.identifier
            } else if d.type == "userId" {
                // 注入型快照须与⑤注入值同源，否则 belongTo
                // 指向 userId/configId 恒判隐藏（片②二轮）
                effective = stableId(key: "rexUserId")
            } else if d.type == "configId" {
                effective = stableId(key: "rexConfigId.\(moduleId)")
            } else {
                effective = stringify(result[d.name]) ?? d.defaultValue
            }
            if let effective { snapshot[d.name] = effective }
        }
        func visible(_ d: RexParamDeclRuntime) -> Bool {
            d.belongTo.allSatisfy { cond in
                guard let cur = snapshot[cond.paramName] else { return false }
                return cond.values.contains(cur)
            }
        }
        // ③④ 补默认（隐藏不补；已保存的隐藏参数②已传入保留）。
        // constant 例外：可见恒声明值（防调用方/保存值改），
        // 隐藏则删调用方值不传。
        for d in declared {
            if d.type == "constant" {
                if visible(d), let v = d.value {
                    result[d.name] = v
                } else {
                    result[d.name] = nil
                }
                continue
            }
            guard result[d.name] == nil, visible(d),
                  let def = d.defaultValue else { continue }
            // 全局参数空串默认不注入（Stripchat/红果 workerUrl）：
            // 显式空串会被模块当「清空配置」覆写其 storage 里
            // 已保存地址，最高画质档整档消失；用户在设置里
            // 主动清空走②保存空串覆写，不受此限。
            if globalNames.contains(d.name), def.isEmpty,
               saved[d.name] == nil { continue }
            result[d.name] = def
        }
        // ③b 补默认后枚举再校验：声明 value/default 写错越界
        // 同样回落首选项（②c 只管调用方/保存值）。
        for d in declared where d.type == "enumeration" {
            if let v = stringify(result[d.name]) {
                result[d.name] = RexEnumChild.sanitized(
                    v, options: d.enumOptions.compactMap { $0["value"] })
            }
        }
        // ⑤ 注入型声明才注入（覆盖调用方/保存值）
        for d in declared where d.isInjected {
            switch d.type {
            case "language":
                result[d.name] = Locale.preferredLanguages.first ?? "zh-CN"
            case "timezone":
                result[d.name] = TimeZone.current.identifier
            case "userId":
                result[d.name] = stableId(key: "rexUserId")
            case "configId":
                result[d.name] = stableId(key: "rexConfigId.\(moduleId)")
            default:
                break
            }
        }
        // ⑥ page/offset 无显式值宿主提供：可见才补，隐藏不补值
        for d in declared where (d.type == "page" || d.type == "offset")
            && result[d.name] == nil && visible(d) {
            result[d.name] = d.defaultValue ?? (d.type == "page" ? "1" : "0")
        }
        return result
    }
    /// 表单 belongTo/只读展示与运行时注入同源（监工二轮片②-4）：
    /// userId/configId 读同一 stableId 落盘键，不各造一份。
    static func injectedStableId(moduleId: String, type: String) -> String? {
        switch type {
        case "userId": return stableId(key: "rexUserId")
        case "configId": return stableId(key: "rexConfigId.\(moduleId)")
        default: return nil
        }
    }
    private static func stableId(key: String) -> String {
        if let s = UserDefaults.standard.string(forKey: key), !s.isEmpty {
            return s
        }
        let s = UUID().uuidString
        UserDefaults.standard.set(s, forKey: key)
        return s
    }

    // MARK: 网页回调
    /// callback URL 形态 merlin://module-kv|module-callback
    /// ?moduleId=<id>&action=<callbackAction>（scheme 注册与
    /// onOpenURL 转发归 App/UI 片；运行时只生成与解析）。
    static func callbackURL(moduleId: String, action: String?) -> String {
        var comps = URLComponents()
        comps.scheme = "merlin"
        comps.host = (action?.isEmpty == false) ? "module-callback" : "module-kv"
        var items = [URLQueryItem(name: "moduleId", value: moduleId)]
        if let action, !action.isEmpty {
            items.append(URLQueryItem(name: "action", value: action))
        }
        comps.queryItems = items
        return comps.string ?? "merlin://module-kv"
    }
    /// 解析网页跳回的 callback URL：带 action → 交 UI 调全局动作
    /// （query 全量透传，含网页追加 KV）；无 action → KV 回写，
    /// 已声明全局参数进 moduleConfig、其余进模块 storage。
    /// 不读网页 Cookie/DOM（Rex 安全边界照守）。
    static func handleCallbackURL(_ url: URL) throws -> RexCallbackOutcome {
        guard url.scheme?.lowercased() == "merlin",
              let host = url.host?.lowercased(),
              host == "module-kv" || host == "module-callback" else {
            // 错误信息只带 scheme/host，不带 query（可能含 token）
            throw JSError.message("不是模块回调 URL: \(url.scheme ?? "?")://\(url.host ?? "?")")
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems ?? []
        var query: [String: String] = [:]
        for item in items { query[item.name] = item.value ?? "" }
        guard let moduleId = query["moduleId"], !moduleId.isEmpty else {
            throw JSError.message("模块回调 URL 缺 moduleId")
        }
        let action = query["action"]
        query.removeValue(forKey: "moduleId")
        query.removeValue(forKey: "action")
        var outcome = RexCallbackOutcome(moduleId: moduleId,
                                         actionFunctionName: nil)
        let probe = JSModule(id: moduleId, name: moduleId, version: "0",
                             icon: nil, code: "", sourceURL: nil)
        let knownContract = contract(for: probe)
        if host == "module-callback", let action, !action.isEmpty {
            // callbackAction 必须是已声明全局动作；契约已知时
            // 未声明动作拒绝，不许网页任意指定函数名回调（F6）。
            // 契约未知（旧导入无兜底记录）时生成侧已校验，放行
            // 交 UI 用真实模块 callAction，边界见报告。
            if let knownContract,
               !knownContract.isGlobalAction(action) {
                throw JSError.message("模块回调动作未声明为 globalActions: \(action)")
            }
            outcome.actionFunctionName = action
            outcome.query = query
            return outcome
        }
        let declared = Set(knownContract?.globalParams.map { $0.name } ?? [])
        var saved = UserDefaults.standard
            .dictionary(forKey: "moduleConfig.\(moduleId)") ?? [:]
        for (k, v) in query {
            if declared.contains(k) {
                saved[k] = v
                outcome.writtenGlobalParams.append(k)
            } else if KVStore.shared.storageSet(moduleId, k, v) {
                outcome.writtenStorageKeys.append(k)
            }
        }
        if !outcome.writtenGlobalParams.isEmpty {
            UserDefaults.standard.set(saved, forKey: "moduleConfig.\(moduleId)")
        }
        outcome.query = query
        return outcome
    }
}

/// 单次 JS 调用的取消令牌（P0-9）：超时/结束即取消，桥入口与回调投递都查它，
/// 超时后 toast/openURL/storage/http 回调一律不再触发。同步死循环线程本身
/// JSCore 无公开中断 API 停不掉，靠 JSRunLimiter 毒化+并发上限 bound 住。
final class JSCallToken {
    private let lock = NSLock()
    private var cancelledFlag = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelledFlag }
    func cancel() { lock.lock(); cancelledFlag = true; lock.unlock() }
}

/// JS 执行并发上限 + 超时毒化（P0-9）：全局/同模块在跑数封顶，超限排队；
/// 某模块某入口超时后 120 秒内同入口直接拒跑，不再新起线程，连点不累积 CPU。
/// 死循环线程占住名额不释放（诚实计数），毒化保证它最多占 1 个/入口。
final class JSRunLimiter {
    static let shared = JSRunLimiter()
    private let lock = NSLock()
    private var running = 0
    private var perModule: [String: Int] = [:]
    private var waiters: [(id: UUID, moduleId: String, cont: CheckedContinuation<Bool, Never>)] = []
    private var poisoned: [String: Date] = [:]   // "runKey|entry" -> 解毒时刻
    private let maxGlobal = 2
    private let maxPerModule = 3
    private let poisonSeconds: TimeInterval = 120

    func poisonRemaining(moduleId: String, entry: String) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        let key = moduleId + "|" + entry
        guard let until = poisoned[key] else { return nil }
        let left = until.timeIntervalSinceNow
        if left <= 0 { poisoned[key] = nil; return nil }
        return left
    }
    func poison(moduleId: String, entry: String) {
        lock.lock()
        poisoned[moduleId + "|" + entry] = Date().addingTimeInterval(poisonSeconds)
        lock.unlock()
    }
    func acquire(moduleId: String, timeout: TimeInterval = 30) async -> Bool {
        let wid = UUID()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if waiters.isEmpty && running < maxGlobal && (perModule[moduleId] ?? 0) < maxPerModule {
                running += 1
                perModule[moduleId, default: 0] += 1
                lock.unlock()
                cont.resume(returning: true)
            } else {
                waiters.append((wid, moduleId, cont))
                lock.unlock()
                // 排队超时摘除续体快速失败（2026-12-23 首页卡死：
                // acquire 无超时，僵尸占满后 home/lazy 无限等）
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    if let i = self.waiters.firstIndex(where: { $0.id == wid }) {
                        let c = self.waiters.remove(at: i).cont
                        self.lock.unlock(); c.resume(returning: false)
                    } else { self.lock.unlock() }
                }
            }
        }
    }
    func release(moduleId: String) {
        lock.lock()
        running -= 1
        perModule[moduleId, default: 1] -= 1
        var wake: [CheckedContinuation<Bool, Never>] = []
        var i = 0
        while i < waiters.count && running < maxGlobal {
            let w = waiters[i]
            if (perModule[w.moduleId] ?? 0) < maxPerModule {
                waiters.remove(at: i)
                running += 1
                perModule[w.moduleId, default: 0] += 1
                wake.append(w.cont)
            } else {
                i += 1
            }
        }
        lock.unlock()
        wake.forEach { $0.resume(returning: true) }
    }
}

/// 数组结果标记：call<T> 的 T 是数组时不做对象归一
/// （调用方明确要 [Variant] 等原始数组形态，Models 数组解码接）
protocol RexArrayResult {}
extension Array: RexArrayResult where Element: Decodable {}

// MARK: - 模块弹幕源（监工二轮片②-2：三段接播放弹幕源）
// Rex 弹幕三段固定 id searchDanmu → getDetail → getComments
// （commentId=episodeId），分段 getCommentsWithSegmentTime
// （segmentTime 参数）。与 danmu_api 并列：DanmakuController
// 搜索合并两源候选、loadFromAnime 按来源分发；本源只管
// 模块调用与条目转换（comments/{p,m}/danmuku/XML 复用
// DanmakuLoader.parse 钳制口径），匹配/候选 UI 归控制器。
struct ModuleDanmuHit {
    var moduleId: String
    var moduleName: String
    var animeId: String
    var title: String
    var episodeCount: Int?
    var typeDescription: String?
}
enum ModuleDanmuSource {
    /// 已装弹幕模块：契约 danmu 入口或 capabilities 声明
    /// searchDanmu 者。模块库读 GuardedFileStore 同一文件
    /// （只读加载，不写盘），与 ModuleStore 现行列表同源。
    static func installedModules() -> [JSModule] {
        let store = GuardedFileStore<[JSModule]>(
            name: "模块库", fileName: "modules.json")
        let modules: [JSModule]
        switch store.load() {
        case .loaded(let loadedList):
            modules = loadedList
        case .recoveredFromBackup(let recoveredList, _):
            modules = recoveredList
        case .empty, .corrupt:
            modules = []
        }
        return modules.filter { m in
            if (m.capabilities ?? []).contains("searchDanmu") {
                return true
            }
            return RexContract.contract(for: m)?.entries
                .contains { $0.type == "danmu" } == true
        }
    }
    private static func rows(_ v: JSONValue, keys: [String])
        -> [[String: Any]] {
        let f = v.foundation
        if let arr = f as? [Any] {
            return arr.compactMap { $0 as? [String: Any] }
        }
        if let dict = f as? [String: Any] {
            for k in keys {
                if let arr = dict[k] as? [Any], !arr.isEmpty {
                    return arr.compactMap { $0 as? [String: Any] }
                }
            }
            for k in keys {
                if let arr = dict[k] as? [Any] {
                    return arr.compactMap { $0 as? [String: Any] }
                }
            }
        }
        return []
    }
    /// searchDanmu 一段：params 带 title/seriesName（Rex 弹幕
    /// 上下文口径，值全字符串经 compose 组合）。无弹幕模块
    /// 回 nil（与 danmu_api 无基址同口径），搜了无结果回 []。
    static func search(keyword: String, seriesName: String)
        async -> [ModuleDanmuHit]? {
        let modules = Array(installedModules().prefix(4))
        guard !modules.isEmpty else { return nil }
        var hits: [ModuleDanmuHit] = []
        var searched = false
        await withTaskGroup(of: [ModuleDanmuHit]?.self) { group in
            for m in modules {
                group.addTask {
                    do {
                        let raw: JSONValue = try await JSModuleHost(
                            module: m).call("searchDanmu", params: [
                                "title": keyword,
                                "seriesName": seriesName,
                                "keyword": keyword,
                            ])
                        return rows(raw, keys: ["animes", "items", "data"])
                            .compactMap { o in
                                // bangumiId 优先（Rex 口径），
                                // animeId 兜底；id 字符串化保形态
                                guard let aid = RexContract.stringify(
                                        o["bangumiId"])
                                        ?? RexContract.stringify(
                                            o["animeId"])
                                        ?? RexContract.stringify(o["id"]),
                                      !aid.isEmpty,
                                      let title = RexContract.stringify(
                                        o["animeTitle"])
                                        ?? RexContract.stringify(o["title"])
                                        ?? RexContract.stringify(o["name"]),
                                      !title.isEmpty
                                else { return nil }
                                return ModuleDanmuHit(
                                    moduleId: m.id, moduleName: m.name,
                                    animeId: aid, title: title,
                                    episodeCount: RexContract.stringify(
                                        o["episodeCount"])
                                        .flatMap { Int($0) },
                                    typeDescription: RexContract.stringify(
                                        o["typeDescription"])
                                        ?? RexContract.stringify(o["type"]))
                            }
                    } catch {
                        JSModuleHost.recordDiagError(
                            moduleId: m.id,
                            message: "searchDanmu 失败: \(error.localizedDescription)")
                        return nil
                    }
                }
            }
            for await part in group {
                if let part {
                    searched = true
                    hits += part
                }
            }
        }
        return searched ? hits : nil
    }
    /// getDetail → 选集（集号对位 episodeNumber/标题集号，
    /// 对不上按索引，越界不回退第 1 集）→ getComments；
    /// 模块声明分段入口时先试 getCommentsWithSegmentTime
    /// （segmentTime=0 整集段），空/失败回退 getComments。
    /// 回包转 DanmakuItem：{comments:[{p,m}]}/[{p,m}]/
    /// {danmuku:[[…]]}/XML 文本全走 DanmakuLoader.parse。
    static func loadItems(moduleId: String, animeId: String,
                          episode: Int, season: Int? = nil,
                          seriesName: String)
        async -> (items: [DanmakuItem], episodeTitle: String) {
        guard let m = installedModules()
            .first(where: { $0.id == moduleId }) else { return ([], "") }
        let host = JSModuleHost(module: m)
        do {
            let detailRaw: JSONValue = try await host.call(
                "getDetail", params: [
                    "animeId": animeId,
                    "seriesName": seriesName,
                    "title": seriesName,
                    "episode": String(episode),
                ])
            let eps = rows(detailRaw,
                           keys: ["episodes", "items", "data"])
            guard !eps.isEmpty else { return ([], "") }
            func epId(_ o: [String: Any]) -> String? {
                RexContract.stringify(o["episodeId"])
                    ?? RexContract.stringify(o["commentId"])
                    ?? RexContract.stringify(o["id"])
            }
            let titles = eps.map {
                RexContract.stringify($0["episodeTitle"])
                    ?? RexContract.stringify($0["title"]) ?? ""
            }
            let declared = eps.map {
                RexContract.stringify($0["episodeNumber"])
                    .flatMap { Int($0) }
            }
            guard let pickIdx = DanmakuEpisodeMapping.pickIndex(
                titles: titles, declared: declared,
                episode: episode, season: season)
            else { return ([], "") }
            let pick = eps[pickIdx]
            let pickTitle = titles[pickIdx]
            guard let commentId = epId(pick),
                  !commentId.isEmpty else { return ([], pickTitle) }
            let contract = RexContract.contract(for: m)
            let hasSegment = contract?.entries.contains {
                $0.id == "getCommentsWithSegmentTime"
            } == true
                || (m.capabilities ?? [])
                    .contains("getCommentsWithSegmentTime")
            if hasSegment {
                if let raw: JSONValue = try? await host.call(
                    "getCommentsWithSegmentTime", params: [
                        "commentId": commentId,
                        "episodeId": commentId,
                        "animeId": animeId,
                        "segmentTime": "0",
                        "seriesName": seriesName,
                        "title": seriesName,
                    ]) {
                    let items = items(from: raw)
                    if !items.isEmpty { return (items, pickTitle) }
                }
            }
            let raw: JSONValue = try await host.call(
                "getComments", params: [
                    "commentId": commentId,
                    "episodeId": commentId,
                    "animeId": animeId,
                    "seriesName": seriesName,
                    "title": seriesName,
                ])
            return (items(from: raw), pickTitle)
        } catch {
            JSModuleHost.recordDiagError(
                moduleId: m.id,
                message: "模块弹幕取集失败: \(error.localizedDescription)")
            return ([], "")
        }
    }
    private static func items(from raw: JSONValue) -> [DanmakuItem] {
        if case .string(let text) = raw {
            // XML 文本形态
            return DanmakuLoader.parse(Data(text.utf8))
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: raw.foundation) else { return [] }
        return DanmakuLoader.parse(data)
    }
}

/// Hamo 协议 (apiVersion 3) JS 宿主：每次调用新建 JSContext，顶层代码重跑，
/// 状态走 $cache/$storage（UserDefaults，按模块隔离）。
final class JSModuleHost {
    let module: JSModule
    init(module: JSModule) { self.module = module }

    // P1-宿7：toast 限频——同模块最小间隔 1 秒、每分钟最多 5 条，超限静默丢弃回 false
    private static let toastLock = NSLock()
    private static var toastLog: [String: [Date]] = [:]
    static func toastAllowed(moduleId: String) -> Bool {
        toastLock.lock(); defer { toastLock.unlock() }
        let now = Date()
        var log = (toastLog[moduleId] ?? []).filter { now.timeIntervalSince($0) < 60 }
        let allowed = log.count < 5 && (log.last.map { now.timeIntervalSince($0) >= 1 } ?? true)
        if allowed { log.append(now) }
        toastLog[moduleId] = log
        return allowed
    }
    static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var vc = scene?.keyWindow?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }

    // MARK: - 对外入口
    /// 本模块 Rex 契约（UI 片生成设置页/三档按钮/分区声明用）；
    /// 无 Rex 声明的旧 Hamo 模块为 nil。
    var rexContract: RexModuleContract? { RexContract.contract(for: module) }
    static func contract(moduleId: String) -> RexModuleContract? {
        RexContract.contract(for: JSModule(id: moduleId, name: moduleId,
                                           version: "0", icon: nil,
                                           code: "", sourceURL: nil))
    }
    /// 清本模块声明式结果缓存（动作 refresh/参数回写后 UI 可调；
    /// 参数回写另有 moduleConfig 哈希进缓存键自动失效双保险）。
    static func clearResultCache(moduleId: String) {
        KVStore.shared.clearCachePrefix(moduleId, prefix: "rexResult.")
    }
    /// 删模块清 cookie jar（监工二轮片②-5）：进程内 jar 按
    /// moduleId 隔离，删模块不清则同 id 重装继承旧登录态
    static func clearCookieJar(moduleId: String) {
        jarLock.lock()
        jars[moduleId] = nil
        jarLock.unlock()
    }
    /// 删模块清全部 KV（片②-5）：storageClear（Keychain 新旧
    /// 两格式+storageIndex）+ cacheClear（escaped/legacy 前缀）
    /// + cookie jar，ModuleStore.purgeModuleData 调用
    static func purgeModuleData(moduleId: String) {
        KVStore.shared.storageClear(moduleId)
        KVStore.shared.cacheClear(moduleId)
        clearCookieJar(moduleId: moduleId)
    }
    // 模块诊断落盘（与 UI 片 ModuleDiagStore 同键同格式，运行时
    // 写最近错误/请求日志，诊断台直接读；请求只记方法+host+状态，
    // 不记 query/token）
    static func recordDiagError(moduleId: String, message: String) {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        UserDefaults.standard.set(
            "\(f.string(from: Date())) \(sanitizeError(message))",
            forKey: "moduleDiag.lastError.\(moduleId)")
    }
    static func recordDiagRequest(moduleId: String, line: String) {
        let key = "moduleDiag.requestLog.\(moduleId)"
        var log = UserDefaults.standard.stringArray(forKey: key) ?? []
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        log.insert("\(f.string(from: Date())) \(line)", at: 0)
        UserDefaults.standard.set(Array(log.prefix(20)), forKey: key)
    }
    // console.log 进诊断台（监工 F7）：写诊断台现读的 requestLog
    // 键（前缀 console）+ 专用 consoleLog 键（50 条）；限频
    // 30 条/分钟/模块防刷爆请求日志，行脱敏截断。Rex 口径正常
    // 运行不记录，Merlin 诊断台取舍与请求日志同口径。
    private static let diagLogLock = NSLock()
    private static var diagLogTimes: [String: [Date]] = [:]
    static func recordDiagConsole(moduleId: String, message: String) {
        diagLogLock.lock()
        let now = Date()
        var times = (diagLogTimes[moduleId] ?? [])
            .filter { now.timeIntervalSince($0) < 60 }
        let allowed = times.count < 30
        if allowed { times.append(now) }
        diagLogTimes[moduleId] = times
        diagLogLock.unlock()
        guard allowed else { return }
        let line = String(sanitizeError(message).prefix(240))
        recordDiagRequest(moduleId: moduleId, line: "console \(line)")
        let key = "moduleDiag.consoleLog.\(moduleId)"
        var log = UserDefaults.standard.stringArray(forKey: key) ?? []
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        log.insert("\(f.string(from: Date())) \(line)", at: 0)
        UserDefaults.standard.set(Array(log.prefix(50)), forKey: key)
    }

    // MARK: - 入口解析（契约 entries 驱动，监工 F1/F2）
    /// 宿主固定名 → 实际 JS 函数候选。纯 Rex：loadDetail/
    /// loadResource/loadSubtitle 不在 modules[] 声明也无条件
    /// 别名；video/search 入口 functionName
    /// 任意，靠入口 id→functionName 映射（home→loadHome 等）；
    /// category 靠 categoryId=入口 id 映射；条目 actions 不在
    /// 声明表，走专用放行通道（actionChannel）。
    struct ResolvedEntry {
        var raw: String
        var functionName: String
        var candidates: [String]
        var decl: RexEntryDeclRuntime?
        var isSearch = false
        var isAction = false
        var isGlobalAction = false
        var actionChannel = false
    }
    static func resolveEntry(raw: String, params: [String: Any],
                             contract: RexModuleContract?,
                             actionChannel: Bool) -> ResolvedEntry {
        // 别名单源（negative-gate G63 针脚字面量保留）
        let alias = ["resolve": "loadResource",
                     "detail": "loadDetail",
                     "subtitle": "loadSubtitle"]
        if actionChannel {
            // 同名冒用防线（监工二轮片②-3）：通道默认非全局，
            // isGlobalAction 只由 callInternal 按 actionId 精确
            // 对上 globalActions 声明 id 才置真，同 functionName
            // 的条目/edit 动作不借 global 名开 openWebView/alert
            return ResolvedEntry(
                raw: raw, functionName: raw, candidates: [raw], decl: nil,
                isAction: true,
                isGlobalAction: false,
                actionChannel: true)
        }
        guard let contract else {
            // 无契约旧模块：固定名优先，Rex 固定名作函数缺失兜底
            // （旧导入纯 Rex 模块 detail 仍能落 loadDetail）
            let candidates: [String]
            switch raw {
            case "detail": candidates = ["detail", "loadDetail"]
            case "loadDetail": candidates = ["loadDetail", "detail"]
            case "resolve": candidates = ["resolve", "loadResource"]
            case "loadResource": candidates = ["loadResource", "resolve"]
            case "subtitle": candidates = ["subtitle", "loadSubtitle"]
            case "loadSubtitle": candidates = ["loadSubtitle", "subtitle"]
            default: candidates = [raw]
            }
            return ResolvedEntry(raw: raw, functionName: raw,
                                 candidates: candidates, decl: nil)
        }
        func unique(_ list: [String]) -> [String] {
            var seen = Set<String>()
            return list.filter { seen.insert($0).inserted }
        }
        switch raw {
        case "detail", "loadDetail":
            // 无条件别名：不以 modules[] 声明为前提；loadDetail
            // 缺失时 JS 侧回退 detail(params) 保混合模块
            return ResolvedEntry(raw: raw, functionName: alias["detail"]!,
                                 candidates: ["loadDetail", "detail"],
                                 decl: nil)
        case "resolve", "loadResource":
            // 无条件别名（同 detail）：modules[] 没声明 stream
            // 入口的纯 Rex 模块（半糖 v1.0.7 实锤）也落
            // loadResource，缺失时 JS 侧回退 resolve(params)；
            // 有 stream 声明时 decl 照带（缓存/参数口径不变）
            let decl = contract.entries.first { $0.type == "stream" }
            return ResolvedEntry(raw: raw,
                                 functionName: alias["resolve"]!,
                                 candidates: ["loadResource", "resolve"],
                                 decl: decl)
        case "subtitle", "loadSubtitle":
            // 无条件别名（同 detail/resolve）
            let decl = contract.entries.first { $0.type == "subtitle" }
            return ResolvedEntry(raw: raw,
                                 functionName: alias["subtitle"]!,
                                 candidates: ["loadSubtitle", "subtitle"],
                                 decl: decl)
        case "home":
            let decl = contract.entries.first { $0.id == "home" }
                ?? contract.entries.first { $0.functionName == "home" }
                ?? contract.entries.first { $0.type == "video" }
            let fn = decl?.functionName ?? "home"
            return ResolvedEntry(raw: raw, functionName: fn,
                                 candidates: unique([fn, "home"]), decl: decl)
        case "category":
            let catId = RexContract.stringify(params["categoryId"]) ?? ""
            // 二级 chip 子 id 编码入口 id，先解码按入口对位
            let entryId = RexEnumChild.parse(catId)?.entryId ?? catId
            let decl = contract.entries.first { $0.id == entryId }
                ?? contract.entries.first { $0.functionName == entryId }
            if let decl {
                return ResolvedEntry(raw: raw, functionName: decl.functionName,
                                     candidates: unique([decl.functionName, "category"]),
                                     decl: decl)
            }
            return ResolvedEntry(raw: raw, functionName: "category",
                                 candidates: ["category"], decl: nil)
        case "search":
            let decl = contract.entries.first { $0.id == "search" }
            let fn = contract.searchFunctionName
                ?? decl?.functionName ?? "search"
            return ResolvedEntry(raw: raw, functionName: fn,
                                 candidates: unique([fn, "search"]),
                                 decl: decl, isSearch: true)
        case "person":
            let decl = contract.entries.first { $0.type == "person" }
                ?? contract.entries.first { $0.id == "person" }
            let fn = decl?.functionName ?? "person"
            return ResolvedEntry(raw: raw, functionName: fn,
                                 candidates: unique([fn, "person"]), decl: decl)
        default:
            if let decl = contract.entries.first(where: {
                $0.id == raw || $0.functionName == raw
            }) {
                return ResolvedEntry(raw: raw, functionName: decl.functionName,
                                     candidates: [decl.functionName], decl: decl,
                                     isSearch: decl.functionName
                                         == contract.searchFunctionName)
            }
            if raw == contract.searchFunctionName {
                return ResolvedEntry(raw: raw, functionName: raw,
                                     candidates: [raw], decl: nil,
                                     isSearch: true)
            }
            let isAct = contract.isAction(raw)
            // 直调同名函数不算全局上下文（无 actionId 精确对位，
            // 见 callInternal 复核）；isAction 仍认声明动作归一
            return ResolvedEntry(raw: raw, functionName: raw,
                                 candidates: [raw], decl: nil,
                                 isAction: isAct,
                                 isGlobalAction: false)
        }
    }
    /// 入口放行判定：宿主固定名 / 契约声明入口 id 与 functionName /
    /// search / 动作通道。未声明任意名拒绝并列出已声明入口。
    static func entryAllowed(_ resolved: ResolvedEntry,
                             contract: RexModuleContract?) -> Bool {
        if resolved.actionChannel { return true }
        let fixed: Set<String> = ["home", "category", "search", "detail",
                                  "resolve", "lyrics", "lazyImage", "person",
                                  "personCredits", "subtitle", "loadDetail",
                                  "loadResource", "loadSubtitle",
                                  "searchDanmu", "getDetail", "getComments",
                                  "getCommentsWithSegmentTime", "__meta"]
        if fixed.contains(resolved.raw) { return true }
        guard let contract else { return false }
        if resolved.decl != nil || resolved.isSearch { return true }
        return contract.declaredFunctionNames.contains(resolved.raw)
    }

    /// 声明式缓存时长（秒）：入口 cacheDuration（默认 86400）/
    /// detail·loadDetail 用 detailCacheDuration（默认 60）。
    /// 无契约的旧 Hamo 模块不加结果缓存（防首页 24h 陈旧回归）；
    /// resolve/loadResource/lazyImage/动作/search 不缓存
    /// （流地址会过期、动作有副作用、搜索须实时）。
    private func resultCacheTTL(resolved: ResolvedEntry,
                                contract: RexModuleContract?) -> Double? {
        guard let contract, !resolved.actionChannel, !resolved.isAction
        else { return nil }
        if resolved.functionName == "loadDetail" {
            return contract.detailCacheDuration > 0
                ? contract.detailCacheDuration : nil
        }
        guard let decl = resolved.decl,
              decl.type == "video" || decl.type == "person",
              decl.cacheDuration > 0 else { return nil }
        return decl.cacheDuration
    }
    /// 缓存键带 version/code 哈希/契约哈希/组合后有效参数
    /// （含默认值与保存值），任一变化自动失效（监工 F4）。
    /// 缓存键序列化失败回 nil 禁用本次缓存（监工片②三轮
    /// F7）：旧版 jsonOf 失败回 "{}" 与空参数碰撞、契约
    /// 编码失败回 "none" 与无契约碰撞，不同参数/契约
    /// 共用一键串缓存。失败记诊断，本次真跑不读不写缓存。
    private func resultCacheKey(resolved: ResolvedEntry,
                                effectiveParams: [String: Any],
                                contract: RexModuleContract?,
                                resultType: String) -> String? {
        func jsonOf(_ v: Any) -> String? {
            (try? JSONSerialization.data(withJSONObject: v,
                                         options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) }
        }
        let saved = UserDefaults.standard
            .dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
        var contractHash = "none"
        if let contract {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            guard let data = try? enc.encode(contract),
                  let text = String(data: data,
                                    encoding: .utf8) else {
                Self.recordDiagError(
                    moduleId: module.id,
                    message: "结果缓存键契约序列化失败，本次禁用缓存")
                return nil
            }
            contractHash = HamoFile.sha256(text)
        }
        guard let paramsJSON = jsonOf(effectiveParams),
              let savedJSON = jsonOf(saved) else {
            Self.recordDiagError(
                moduleId: module.id,
                message: "结果缓存键参数序列化失败，本次禁用缓存")
            return nil
        }
        let material = [
            module.version,
            HamoFile.sha256(module.code),
            contractHash,
            resolved.raw, resolved.functionName,
            resolved.decl?.id ?? "",
            resultType,
            paramsJSON,
            savedJSON,
        ].joined(separator: "|")
        return "rexResult.\(resolved.functionName)."
            + HamoFile.sha256(material)
    }

    /// 归一后处理单源（片C 三修，内层归一形态不变）：
    /// ①AVDB 图默认走 img-proxy/裁图代理，代理不可达整屏
    /// 等待重试：图字段改直连原图，代理原址留 coverUrl 作
    /// 备图链尾（poster→detailPoster→coverUrl→backdrop），
    /// 同 dict 注入 customHeaders Referer（已有不覆盖），
    /// 封面/演员 avatar/剧照 backdropPaths 同链；
    /// ②海角爱 loadResource 回 data:…;base64,<清单>=.m3u8，
    /// 宿主 MemoryPlaylist 只认 =/index.m3u8 尾剥离，=.m3u8
    /// 尾使 base64 严格解码失败、data: 址被 playURL 拒
    /// （详情合成线路后取流播不了）；归一改尾为宿主认形态；
    /// ③resolve 数组归一顶层只派生首档 url/name/headers，
    /// type/isLive/duration 丢弃后点播无 ENDLIST 被误判
    /// 直播锁定：首档形态字段提升顶层（已有不覆盖）。
    static func normalizeResult(resolved: ResolvedEntry,
                                params: [String: Any],
                                contract: RexModuleContract?,
                                json: String,
                                resultIsArray: Bool = false,
                                capabilities: [String]? = nil) throws -> String {
        let inner = try normalizeResultInner(
            resolved: resolved, params: params, contract: contract,
            json: json, resultIsArray: resultIsArray,
            capabilities: capabilities)
        guard let data = inner.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(
                with: data, options: [.fragmentsAllowed])
        else { return inner }
        var changed = false
        var out = Self.postProcessResult(obj, changed: &changed)
        let isResolve = resolved.decl?.type == "stream"
            || ["resolve", "loadResource"].contains(resolved.raw)
        if isResolve, var dict = out as? [String: Any],
           let variants = dict["variants"] as? [[String: Any]],
           let first = variants.first(where: {
               !(($0["url"] as? String) ?? "").isEmpty
           }) {
            for k in ["type", "streamType", "isLive", "is_live",
                      "live", "duration", "durationSeconds",
                      "kernel", "format"]
            where dict[k] == nil && first[k] != nil {
                dict[k] = first[k]
                changed = true
            }
            out = dict
        }
        guard changed,
              let encoded = try? JSONSerialization.data(
                withJSONObject: out),
              let s = String(data: encoded, encoding: .utf8)
        else { return inner }
        return s
    }

    /// AVDB 图代理原址拆直连：img-proxy ?url= 与裁图代理
    /// ?u= 两形态，解出 http(s) 原图才认，其余原样。
    private static func directImageURL(_ s: String) -> String? {
        let prefixes = [
            "https://avdb.5569999.xyz/api/v1/img-proxy/?url=",
            "http://avdb.5569999.xyz/api/v1/img-proxy/?url=",
            "http://23.238.54.221/avdb/poster?u=",
            "https://23.238.54.221/avdb/poster?u=",
        ]
        for p in prefixes where s.hasPrefix(p) {
            let raw = String(s.dropFirst(p.count))
            guard let direct = raw.removingPercentEncoding,
                  direct.hasPrefix("http://")
                    || direct.hasPrefix("https://")
            else { return nil }
            return direct
        }
        return nil
    }

    private static func postProcessResult(
        _ v: Any, changed: inout Bool) -> Any {
        if let arr = v as? [Any] {
            return arr.map { postProcessResult($0, changed: &changed) }
        }
        guard var dict = v as? [String: Any] else {
            if let s = v as? String {
                // 海角爱内存清单尾形态归一（见上②）
                let lower = s.lowercased()
                if lower.hasPrefix("data:"),
                   lower.contains("mpegurl") || lower.contains("m3u8"),
                   !s.contains("=/"), s.hasSuffix(".m3u8") {
                    changed = true
                    // 剥 .m3u8 尾与全部 base64 padding 再补宿主
                    // 尾：宿主按首个 =/ 截断后自补 padding，
                    // 留 padding 会截出多余 = 使严格解码失败
                    var core = String(s.dropLast(".m3u8".count))
                    while core.hasSuffix("=") { core.removeLast() }
                    return core + "=/index.m3u8"
                }
            }
            return v
        }
        let imageKeys: Set<String> = [
            "posterPath", "backdropPath", "detailPoster",
            "coverUrl", "poster", "backdrop", "previewPoster",
            "avatar", "avatarUrl", "still", "thumbnail",
            "image", "cover_url", "thumb_url",
        ]
        var proxyOriginal: String? = nil
        for (k, rawField) in dict {
            if imageKeys.contains(k), let s = rawField as? String,
               let direct = directImageURL(s) {
                dict[k] = direct
                if proxyOriginal == nil { proxyOriginal = s }
                changed = true
            } else if k == "backdropPaths",
                      let list = rawField as? [Any] {
                var unwrapped = false
                let mapped: [Any] = list.map { el in
                    if let s = el as? String,
                       let direct = directImageURL(s) {
                        unwrapped = true
                        if proxyOriginal == nil { proxyOriginal = s }
                        return direct
                    }
                    return el
                }
                if unwrapped {
                    dict[k] = mapped
                    changed = true
                }
            } else {
                dict[k] = postProcessResult(rawField, changed: &changed)
            }
        }
        if let proxyOriginal {
            // 备图链尾：coverUrl 空缺时留代理原址，直连全
            // 失败后 PosterImage 链尾仍可试代理；已有
            // coverUrl（自身已改直连）不覆盖。
            if dict["coverUrl"] == nil,
               dict["posterPath"] != nil || dict["detailPoster"] != nil
                || dict["backdropPath"] != nil {
                dict["coverUrl"] = proxyOriginal
            }
            // customHeaders 透传：直连原图带 Referer 防盗链，
            // 模块自带头优先不覆盖同名键
            var headers = dict["customHeaders"] as? [String: Any]
                ?? dict["headers"] as? [String: Any] ?? [:]
            if headers["Referer"] == nil && headers["referer"] == nil {
                headers["Referer"] = "https://javdb.com/"
                dict["customHeaders"] = headers
                changed = true
            }
        }
        return dict
    }

    /// 数组返回归一（run 层，配合 Models 数组解码）：Rex 入口回
    /// [条目]/[详情]/[资源]，宿主模型认对象形态。home 另合成
    /// categories=video 入口声明（分区切换靠 categoryId=入口 id
    /// 映射回任意 functionName，F1）。
    private static func normalizeResultInner(resolved: ResolvedEntry,
                                params: [String: Any],
                                contract: RexModuleContract?,
                                json: String,
                                resultIsArray: Bool = false,
                                capabilities: [String]? = nil) throws -> String {
        // null 前移（监工二轮片②-1）：未知 kind 也先判 null 可读
        // 抛错，不落解码格式错；解析失败的非 JSON 原样交解码器
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(
                with: data, options: [.fragmentsAllowed])
        else { return json }
        if obj is NSNull {
            // 搜索无结果回 null 归一空结果（1.2.2 四件）：Rex
            // 显空结果、旧版 Merlin 显错误页。其余入口 null
            // 仍人话抛错（详情/取流回 null 是真故障不吞）。
            if resolved.isSearch || resolved.raw == "search" {
                let page = Int(RexContract.stringify(params["page"]) ?? "") ?? 1
                return resultIsArray ? "[]"
                    : "{\"items\":[],\"page\":\(max(1, page))}"
            }
            throw JSError.message("\(resolved.functionName) 返回 null（无结果应返回 [] 或空对象，不返 null）")
        }
        // 归一键认 resolved 种类（decl type/id/functionName/isSearch），
        // 不只认 raw 固定名：直调入口 id/functionName（如 loadHome、
        // 自定义 search/personCredits 名、danmu 三段）同样归一
        let kind: String
        if resolved.isSearch || resolved.raw == "search" {
            kind = "search"
        } else if resolved.functionName == "loadDetail"
            || ["detail", "loadDetail"].contains(resolved.raw) {
            kind = "detail"
        } else if resolved.decl?.type == "stream"
            || ["resolve", "loadResource"].contains(resolved.raw) {
            kind = "resolve"
        } else if resolved.decl?.type == "danmu"
            || ["searchDanmu", "getDetail", "getComments",
                "getCommentsWithSegmentTime"].contains(resolved.raw) {
            kind = resolved.decl?.id ?? resolved.raw
        } else if resolved.decl?.type == "subtitle"
            || ["subtitle", "loadSubtitle"].contains(resolved.raw)
            || resolved.functionName == "loadSubtitle" {
            kind = "subtitle"
        } else if resolved.raw == "personCredits"
            || resolved.decl?.id == "personCredits" {
            // 自定义 functionName 直调：decl.id 认 personCredits
            kind = "personCredits"
        } else if resolved.raw == "lyrics"
            || resolved.decl?.id == "lyrics" {
            kind = "lyrics"
        } else if resolved.raw == "lazyImage"
            || resolved.decl?.id == "lazyImage" {
            kind = "lazyImage"
        } else if resolved.decl?.type == "person"
            || resolved.raw == "person" {
            kind = "person"
        } else if resolved.raw == "home"
            || resolved.decl?.id == "home" {
            kind = "home"
        } else if resolved.raw == "category"
            || resolved.decl?.type == "video" {
            kind = "category"
        } else {
            return json
        }
        // 归一编码失败抛可读错（监工片②三轮 F7）：旧版回
        // 原始 json 冒充归一成功，宿主按归一形态解码错位
        // （如 1e999 解析成 inf 后重编码必失败）
        func encode(_ v: Any) throws -> String {
            do {
                let d = try JSONSerialization.data(
                    withJSONObject: v)
                guard let s = String(data: d,
                                     encoding: .utf8) else {
                    throw JSError.message(
                        "\(resolved.functionName) 返回归一序列化非 UTF-8")
                }
                return s
            } catch let e as JSError {
                throw e
            } catch {
                throw JSError.message(
                    "\(resolved.functionName) 返回归一序列化失败: \(error.localizedDescription)")
            }
        }
        func entryCategories() -> [[String: Any]] {
            (contract?.entries ?? [])
                .filter { $0.type == "video" }
                .map { entry in
                    var cat: [String: Any] = [
                        "id": entry.id,
                        "name": entry.title ?? entry.id]
                    // 入口分类型枚举选项作二级 chip（溏心次元）：
                    // 优先 cat/category/genre 等分类型参数，单枚
                    // 枚举兜底；多枚非分类枚举（排序等）不混入。
                    let enums = entry.params.filter {
                        $0.type == "enumeration"
                            && !$0.enumOptions.isEmpty
                    }
                    let catNames: Set<String> = [
                        "cat", "category", "categoryId", "genre",
                        "type", "class", "channel", "cate"]
                    let param = enums.first {
                        catNames.contains($0.name)
                            || $0.title.contains("分类")
                            || $0.title.contains("类别")
                            || $0.title.contains("栏目")
                    } ?? (enums.count == 1 ? enums.first : nil)
                    // sub 子分类枚举作 filters 筛选行(2026-12-22
                    // 聚合短剧:黄果sub80项/聚合平台子分类):cat
                    // 作 children 二级 chip,sub 不再被丢弃;sort
                    // 等非分类枚举不混入。点选经 compose filters
                    // 注入 sub 参数。
                    let subParam = enums.first {
                        $0.name != param?.name
                            && (["sub", "subcat", "subcategory",
                                 "subCategory", "child"].contains($0.name)
                                || $0.title.contains("子分类")
                                || $0.title.contains("二级"))
                    }
                    if let subParam {
                        cat["filters"] = [[
                            "key": subParam.name,
                            "name": subParam.title.isEmpty
                                ? "子分类" : subParam.title,
                            "options": subParam.enumOptions.compactMap {
                                opt -> [String: Any]? in
                                guard let v = opt["value"] else {
                                    return nil
                                }
                                return ["value": v,
                                        "name": opt["title"] ?? v]
                            }]]
                    }
                    if let param {
                        cat["children"] = param.enumOptions.compactMap {
                            opt -> [String: Any]? in
                            guard let v = opt["value"] else {
                                return nil
                            }
                            return [
                                "id": RexEnumChild.childId(
                                    entryId: entry.id,
                                    param: param.name, value: v),
                                "name": opt["title"] ?? v]
                        }
                    }
                    return cat
                }
        }
        // loadResource 声明判定（link-only 合成查声明）：
        // stream 入口或 capabilities 含 loadResource/resolve
        // 为已声明；capabilities 已知（声明或导入合成，合成
        // 认函数在场）且两者皆无为未声明；capabilities 未知
        // 且无 stream 入口回 nil 兼容（纯 Rex 函数可未声明
        // 进 modules[]，半糖实锤，不凭缺声明误杀）。
        let loadResourceDeclared: Bool? = {
            if contract?.entries.contains(
                where: { $0.type == "stream" }) == true {
                return true
            }
            guard let capabilities else { return nil }
            return capabilities.contains("loadResource")
                || capabilities.contains("resolve")
        }()
        // 判定标记注入详情回包供 Models 合成认（宿主真源：
        // 已知覆盖模块自报同名键，未知清除防冒充已声明）
        func markLoadResource(
            _ dict: [String: Any]) -> [String: Any] {
            var out = dict
            if let loadResourceDeclared {
                out["merlinLoadResourceDeclared"] =
                    loadResourceDeclared
            } else {
                out["merlinLoadResourceDeclared"] = nil
            }
            return out
        }
        let page = Int(RexContract.stringify(params["page"]) ?? "") ?? 1
        // 防御三件(1.2.1 审计):字符串数组档位/字幕归一 {url}
        func urlDicts(_ v: Any?) -> [Any]? {
            guard let arr = v as? [Any] else { return nil }
            return arr.map { ($0 as? String).map { ["url": $0] } ?? $0 }
        }
        // 包装对象解包:{detail/data:{...}} 且外层无本体键才解,
        // 本体自带 data 字段不误拆
        // 返回 nil=未解包;解包即防御命中须回写,不靠
        // count/id/url 比对判变化(等量包装/非字符串
        // id/url 会漏检回原 json,监工退修)
        func unwrapped(_ dict: [String: Any],
                       coreKeys: [String]) -> [String: Any]? {
            if coreKeys.contains(where: { dict[$0] != nil }) { return nil }
            for k in ["detail", "data", "resource"] {
                if let inner = dict[k] as? [String: Any],
                   coreKeys.contains(where: { inner[$0] != nil }) {
                    return inner
                }
            }
            return nil
        }
        // T 为数组且回包已是数组：原样交 Models 数组形态
        // （subtitle/danmu 等）；回包是对象才走下方抽数组归一
        if resultIsArray, kind == "subtitle",
           let arr0 = obj as? [Any],
           arr0.contains(where: { $0 is String }) {
            return try encode(urlDicts(arr0) ?? arr0)
        }
        if resultIsArray, obj is [Any] { return json }
        if let arr = obj as? [Any] {
            switch kind {
            case "home":
                return try encode(["items": arr,
                               "categories": entryCategories(),
                               "page": page])
            case "category":
                return try encode(["items": arr, "page": page,
                               "categories": entryCategories()])
            case "search", "personCredits", "lyrics":
                return try encode(["items": arr, "page": page])
            case "subtitle":
                return try encode(["subtitles": urlDicts(arr) ?? arr])
            case "lazyImage":
                guard let first = arr.first else {
                    throw JSError.message("lazyImage 返回空数组")
                }
                if let str = first as? String {
                    return try encode(["base64": str])
                }
                guard first is [String: Any] else {
                    throw JSError.message("lazyImage 返回数组首项不是图片对象")
                }
                return try encode(first)
            case "searchDanmu":
                return try encode(["animes": arr])
            case "getDetail":
                return try encode(["episodes": arr])
            case "getComments", "getCommentsWithSegmentTime":
                return try encode(["comments": arr])
            case "detail":
                guard let first = arr.first else {
                    throw JSError.message("loadDetail 返回空数组（未找到应抛错，不返 []/null）")
                }
                guard let firstDict = first as? [String: Any] else {
                    throw JSError.message("loadDetail 返回数组首项不是详情对象")
                }
                return try encode(markLoadResource(
                    unwrapped(firstDict, coreKeys: [
                        "id", "title", "sources", "episodeItems",
                        "videoUrl"]) ?? firstDict))
            case "resolve":
                let normArr = urlDicts(arr) ?? arr
                guard let first = normArr.first as? [String: Any] else {
                    throw JSError.message("loadResource 返回空数组（无可用资源）")
                }
                var out: [String: Any] = ["variants": normArr]
                for k in ["url", "name", "description", "playerType",
                          "customHeaders", "headers", "continuousPlay",
                          "externalSubtitles"] where first[k] != nil {
                    out[k] = first[k]
                }
                if out["url"] == nil { out["url"] = "" }
                return try encode(out)
            case "person":
                // Rex person 入口回作品条目数组（入口函数通用
                // 回数组形态）；旧版只取首项当人物对象，作品
                // 列表整表丢。归一 {items,page} 供人物页认
                // 作品，人物对象形态走 dict 分支不变。
                return try encode(["items": arr, "page": page])
            default:
                return json
            }
        }
        if var dict = obj as? [String: Any] {
            // 防御三件:详情/资源包装解包、列表 list/data 归一、
            // variants/subtitles 字符串数组归一 {url}
            var defensiveChanged = false
            if kind == "detail",
               let inner = unwrapped(dict, coreKeys: [
                   "id", "title", "sources", "episodeItems", "videoUrl"]) {
                dict = inner
                defensiveChanged = true
            }
            if kind == "detail" {
                // 声明标记与宿主判定不一致才回写（一致保原
                // json 不重编码）；未知判定清模块自报标记
                let curMark = RexContract.stringify(
                    dict["merlinLoadResourceDeclared"])
                let wantMark = loadResourceDeclared.map {
                    $0 ? "true" : "false" }
                if curMark != wantMark {
                    dict = markLoadResource(dict)
                    defensiveChanged = true
                }
            }
            if kind == "resolve" {
                if let inner = unwrapped(dict,
                                         coreKeys: ["url", "variants"]) {
                    dict = inner
                    defensiveChanged = true
                }
                for k in ["variants", "subtitles", "externalSubtitles"]
                where (dict[k] as? [Any])?
                    .contains(where: { $0 is String }) == true {
                    if let norm = urlDicts(dict[k]) {
                        dict[k] = norm
                        defensiveChanged = true
                    }
                }
            }
            if ["home", "category", "search", "personCredits",
                "lyrics"].contains(kind), dict["items"] == nil {
                if let inner = (dict["list"] as? [Any])
                    ?? (dict["data"] as? [Any]) {
                    dict["items"] = inner
                    defensiveChanged = true
                } else if let wrap = dict["data"] as? [String: Any],
                          let inner = (wrap["items"] as? [Any])
                              ?? (wrap["list"] as? [Any]) {
                    dict["items"] = inner
                    defensiveChanged = true
                }
            }
            // T 为数组、回包为对象：抽内层数组（subtitle
            // {subtitles/items/data}、列表 {items}、danmu 三段）
            if resultIsArray {
                let innerKeys: [String]
                switch kind {
                case "subtitle":
                    innerKeys = ["subtitles", "items", "data", "list"]
                case "searchDanmu":
                    innerKeys = ["animes", "items", "data"]
                case "getDetail":
                    innerKeys = ["episodes", "items", "data"]
                case "getComments", "getCommentsWithSegmentTime":
                    innerKeys = ["comments", "danmuku", "data"]
                default:
                    innerKeys = ["items", "data", "list"]
                }
                for k in innerKeys {
                    if let inner = dict[k] as? [Any] {
                        if kind == "subtitle" {
                            return try encode(urlDicts(inner) ?? inner)
                        }
                        return try encode(inner)
                    }
                }
                if kind == "subtitle", dict["url"] is String {
                    return try encode([dict])
                }
            }
            if kind == "lazyImage" {
                // {data:"base64…"}/{image:…} 归一到宿主 {base64}
                if dict["base64"] == nil,
                   let b64 = (dict["data"] as? String)
                       ?? (dict["image"] as? String) {
                    dict["base64"] = b64
                    return try encode(dict)
                }
                return json
            }
            if kind == "subtitle" || kind == "lyrics" {
                // 对象形态补内层键别名，对象模型调用方同认
                if kind == "subtitle", dict["subtitles"] == nil,
                   let inner = (dict["items"] as? [Any])
                       ?? (dict["data"] as? [Any])
                       ?? (dict["list"] as? [Any]) {
                    dict["subtitles"] = urlDicts(inner) ?? inner
                    return try encode(dict)
                }
                if kind == "subtitle",
                   let norm = urlDicts(dict["subtitles"]),
                   norm.contains(where: { $0 is [String: Any] }),
                   (dict["subtitles"] as? [Any])?
                       .contains(where: { $0 is String }) == true {
                    dict["subtitles"] = norm
                    return try encode(dict)
                }
                if kind == "lyrics", dict["items"] == nil,
                   let inner = (dict["lyrics"] as? [Any])
                       ?? (dict["lines"] as? [Any])
                       ?? (dict["data"] as? [Any]) {
                    dict["items"] = inner
                    dict["page"] = page
                    return try encode(dict)
                }
                // lyrics 防御 list/data 归一已设 items 时
                // 须回写,不回原 json 吞归一(监工退修)
                return defensiveChanged ? try encode(dict) : json
            }
            // 对象形态缺宿主必填键时补齐（Rex {items} 无 categories/page；
            // categories 空数组同样补声明分区，不让空表遮蔽真分区；
            // 非空同样合并声明二级：同 id 分区缺 children/filters
            // 时嫁接枚举二级/子分类筛选，模块自带二级优先不覆盖；
            // 声明入口不在回包且带二级时追加该分区，不让非空
            // categories 遮蔽二级，纯入口分区不追加防重复 chip）
            var changed = false
            if ["home", "category"].contains(kind),
               dict["items"] != nil {
                let cats = entryCategories()
                let cur = dict["categories"] as? [Any]
                if !cats.isEmpty, cur == nil || cur?.isEmpty == true {
                    dict["categories"] = cats
                    changed = true
                } else if !cats.isEmpty, var merged = cur {
                    func hasNonEmpty(_ d: [String: Any],
                                     _ keys: [String]) -> Bool {
                        keys.contains {
                            ((d[$0] as? [Any])?.isEmpty == false)
                        }
                    }
                    var touched = false
                    for declared in cats {
                        guard let declaredId =
                            declared["id"] as? String
                        else { continue }
                        if let idx = merged.firstIndex(where: {
                            RexContract.stringify(
                                ($0 as? [String: Any])?["id"])
                                == declaredId
                        }), var existing =
                            merged[idx] as? [String: Any] {
                            if !hasNonEmpty(
                                existing,
                                ["children", "subcategories"]),
                               let children = declared["children"] {
                                existing["children"] = children
                                touched = true
                            }
                            if !hasNonEmpty(
                                existing, ["filters", "filter"]),
                               let filters = declared["filters"] {
                                existing["filters"] = filters
                                touched = true
                            }
                            merged[idx] = existing
                        } else if declared["children"] != nil
                            || declared["filters"] != nil {
                            merged.append(declared)
                            touched = true
                        }
                    }
                    if touched {
                        dict["categories"] = merged
                        changed = true
                    }
                }
            }
            if ["home", "category", "search", "personCredits",
                "person"].contains(kind),
               dict["items"] != nil, dict["page"] == nil {
                dict["page"] = page
                changed = true
            }
            if kind == "resolve",
               let variants = dict["variants"] as? [[String: Any]],
               let first = variants.first(where: {
                   !(($0["url"] as? String) ?? "").isEmpty
               }) {
                let curURL = (dict["url"] as? String) ?? ""
                if curURL.isEmpty {
                    for k in ["url", "name", "description", "playerType",
                              "customHeaders", "headers", "continuousPlay",
                              "externalSubtitles"]
                    where dict[k] == nil && first[k] != nil {
                        dict[k] = first[k]
                    }
                    changed = true
                }
            }
            if changed || defensiveChanged { return try encode(dict) }
        }
        if let str = obj as? String, kind == "resolve",
           !str.trimmingCharacters(in: .whitespaces).isEmpty {
            return try encode(["url": str])
        }
        if let str = obj as? String, kind == "subtitle",
           !str.trimmingCharacters(in: .whitespaces).isEmpty {
            return try encode(["subtitles": [["url": str]]])
        }
        if let str = obj as? String, kind == "lazyImage" {
            // 裸 base64/data URL 字符串 → {base64}（data: 前缀
            // 剥离并带 mimeType，宿主 LazyResult 直认）
            if str.hasPrefix("data:"),
               let comma = str.firstIndex(of: ",") {
                let head = String(str[str.startIndex..<comma])
                let mime = head.dropFirst(5)
                    .split(separator: ";").first.map(String.init)
                var out: [String: Any] = [
                    "base64": String(str[str.index(after: comma)...])]
                if let mime, !mime.isEmpty { out["mimeType"] = mime }
                return try encode(out)
            }
            return try encode(["base64": str])
        }
        return json
    }
    func call<T: Decodable>(_ entry: String, params: [String: Any], forceRefresh: Bool = false) async throws -> T {
        // 条目 actions 专用放行通道（F2）：UI 条目长按菜单走
        // call 通道带 actionId+itemId，函数名不在声明表也放行，
        // 结果归一与声明动作同口径（run 内 isAction）。
        let itemAction = params["actionId"] != nil
            && params["itemId"] != nil
            && !(params["actionId"] is NSNull)
            && !(params["itemId"] is NSNull)
        return try await callInternal(entry, params: params,
                                      forceRefresh: forceRefresh,
                                      actionChannel: itemAction)
    }
    private func callInternal<T: Decodable>(
        _ entry: String, params: [String: Any],
        forceRefresh: Bool, actionChannel: Bool) async throws -> T {
        // 门禁先于缓存（F4）：契约解析失败/超档/音乐听书先抛，
        // 缓存命中不许绕过
        let loaded = RexContract.load(for: module)
        if let loadError = loaded.error {
            Self.recordDiagError(moduleId: module.id,
                                 message: "\(entry): \(loadError)")
            throw JSError.message(loadError)
        }
        let contract = loaded.contract
        if let contract,
           let gate = RexContract.gateError(
               requiredVersion: contract.requiredVersion,
               contentType: contract.contentType) {
            Self.recordDiagError(moduleId: module.id,
                                 message: "\(entry): \(gate)")
            throw JSError.message(gate)
        }
        var resolved = Self.resolveEntry(raw: entry, params: params,
                                         contract: contract,
                                         actionChannel: actionChannel)
        // 全局动作上下文按 actionId 精确复核（监工二轮片②-3）：
        // 仅 actionId == 已声明 globalActions 的 id 且该声明
        // functionName == entry 才算全局；actionId=functionName、
        // 缺 actionId、条目 itemId/edit entryId 在场一律非全局，
        // 同名条目/edit 动作不借 global 名开 openWebView/alert。
        // 网页回调路由 Views2 按 functionName 查声明 id 后传入。
        if let contract,
           let actionId = RexContract.stringify(params["actionId"]),
           !actionId.isEmpty,
           params["itemId"] == nil, params["entryId"] == nil {
            resolved.isGlobalAction = contract.globalActions.contains {
                $0.id == actionId && $0.functionName == entry
            }
        }
        // edit 动作按 entryId 查 decl compose（监工二轮片②-3）：
        // 入口 params 默认/belongTo 与入口调用同口径组合；entryId
        // 对不上入口或该入口 editActions 未声明此 id+functionName
        // 时不冒用入口参数（decl 保持 nil，只组合全局参数）
        if actionChannel, let contract,
           let entryId = RexContract.stringify(params["entryId"]),
           !entryId.isEmpty,
           let decl = contract.entries.first(where: { $0.id == entryId }),
           decl.editActions.contains(where: {
               $0.functionName == entry
                   && $0.id == RexContract.stringify(params["actionId"])
           }) {
            resolved.decl = decl
        }
        guard Self.entryAllowed(resolved, contract: contract) else {
            let declared = (contract?.entries.map {
                "\($0.id)→\($0.functionName)"
            } ?? []).joined(separator: ", ")
            let msg = "入口不合法: \(entry)（Rex 入口/动作须先在 modules/globalActions/editActions 声明，条目 actions 走 actionId+itemId 通道；已声明入口: \(declared.isEmpty ? "无" : declared)）"
            Self.recordDiagError(moduleId: module.id, message: msg)
            throw JSError.message(msg)
        }
        let effectiveParams: [String: Any]
        if let contract {
            let saved = UserDefaults.standard
                .dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
            effectiveParams = RexContract.compose(
                contract: contract,
                // edit 动作 decl 已按 entryId 精确查得（见上），
                // 条目/global 动作 decl 为 nil 只组合全局参数
                entryDecl: resolved.decl,
                includeSearchParams: resolved.isSearch,
                caller: params, saved: saved, moduleId: module.id)
        } else {
            effectiveParams = params
        }
        let ttl = resultCacheTTL(resolved: resolved, contract: contract)
        let cacheKey = ttl != nil
            ? resultCacheKey(resolved: resolved,
                             effectiveParams: effectiveParams,
                             contract: contract,
                             resultType: String(describing: T.self))
            : nil
        if let cacheKey, !forceRefresh,
           let hit = KVStore.shared.cacheGet(module.id, cacheKey) as? String,
           let data = hit.data(using: .utf8) {
            do {
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                // 缓存解码失败：逐出坏缓存并记 codingPath 后真跑
                KVStore.shared.cacheDelete(module.id, cacheKey)
                Self.recordDiagError(
                    moduleId: module.id,
                    message: "\(entry) 缓存解码失败已逐出: \(Self.describeDecodeError(error))")
            }
        }
        let rawJSON: String
        do {
            rawJSON = try await runResolved(resolved,
                                           params: effectiveParams,
                                           forceRefresh: forceRefresh,
                                           contract: contract)
            // 返回结果内存上限（Rex 1.3 靠齐片1）：模块回
            // 超大 JSON 时在解码/归一前截断报错并记超限，
            // 不让后续多份拷贝继续放大内存。32MiB 对列表/
            // 详情/弹幕均宽裕，lazyImage 封面不记异常。
            if rawJSON.utf8.count > 32 * 1024 * 1024 {
                if resolved.functionName != "lazyImage" {
                    ModulePauseStore.shared.recordAnomaly(
                        moduleId: module.id, kind: .overLimit,
                        entry: resolved.functionName)
                }
                throw JSError.message(
                    "返回结果超过 32MiB 上限，已取消处理")
            }
        } catch {
            let msg = Self.sanitizeError(error.localizedDescription)
            Self.recordDiagError(moduleId: module.id, message: "\(entry): \(msg)")
            throw JSError.message(msg)
        }
        let json: String
        do {
            // T 为数组时回包数组原样保留、回包对象抽内层数组
            // （subtitle {subtitles:[…]} 等）；null 一律前移抛错
            json = try Self.normalizeResult(
                resolved: resolved, params: effectiveParams,
                contract: contract, json: rawJSON,
                resultIsArray: T.self is RexArrayResult.Type,
                capabilities: module.capabilities)
        } catch {
            let msg = Self.sanitizeError(error.localizedDescription)
            Self.recordDiagError(moduleId: module.id, message: "\(entry): \(msg)")
            throw JSError.message(msg)
        }
        guard let data = json.data(using: .utf8) else {
            throw JSError.message("返回为空")
        }
        do {
            let decoded = try JSONDecoder().decode(T.self, from: data)
            if let cacheKey, let ttl, json.utf8.count < 4_000_000 {
                KVStore.shared.cacheSet(module.id, cacheKey, json, ttl: ttl)
            }
            return decoded
        } catch {
            // P1-宿1/宿7：报字段错误+codingPath，不附原始回包
            let msg = "\(entry) 返回格式不对: \(Self.describeDecodeError(error))"
            Self.recordDiagError(moduleId: module.id, message: msg)
            throw JSError.message(msg)
        }
    }

    /// 三档按钮回调（运行时 canonical 入口）：global/edit/条目
    /// actions 共用专用放行通道（条目动作不在声明表，F2），
    /// 额外做 globalParams 回写与结果归一。params 须含 actionId
    /// （+条目 itemId/分区 entryId/回调 query），全局参数组合
    /// 六步在 callInternal 内完成。openUrl 交 UI 呈现。
    func callAction(functionName: String,
                    params: [String: Any]) async throws -> RexActionResult {
        struct Raw: Decodable {
            var message: String?
            var refresh: Bool?
            var globalParams: [String: JSONValue]?
            var openUrl: String?
            var callbackAction: String?
        }
        let raw: Raw = try await callInternal(functionName, params: params,
                                              forceRefresh: false,
                                              actionChannel: true)
        var result = RexActionResult(message: raw.message,
                                     refresh: raw.refresh ?? false,
                                     openUrl: raw.openUrl,
                                     callbackAction: raw.callbackAction)
        if let gp = raw.globalParams, !gp.isEmpty {
            let declared = Set(rexContract?.globalParams.map { $0.name } ?? [])
            var saved = UserDefaults.standard
                .dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
            var dropped: [String] = []
            for (k, v) in gp {
                // 未声明键/非标量值不静默丢弃：记诊断明示
                // （动作已执行不回滚，不抛错冒充动作失败）
                guard declared.contains(k),
                      let s = RexContract.stringify(v.foundation) else {
                    dropped.append(k)
                    continue
                }
                saved[k] = s
                result.globalParams[k] = s
            }
            if !dropped.isEmpty {
                Self.recordDiagError(
                    moduleId: module.id,
                    message: "动作 globalParams 回写丢弃未声明/非字符串键: \(dropped.sorted().joined(separator: ", "))")
            }
            if !result.globalParams.isEmpty {
                UserDefaults.standard.set(saved,
                                          forKey: "moduleConfig.\(module.id)")
                Self.clearResultCache(moduleId: module.id)
            }
        }
        if result.refresh { Self.clearResultCache(moduleId: module.id) }
        return result
    }

    /// 解码错误带 codingPath（监工 F7）：items[3].title 形态，
    /// 不附原始回包值。
    static func describeDecodeError(_ error: Error) -> String {
        func path(_ keys: [CodingKey]) -> String {
            var out = ""
            for k in keys {
                if let i = k.intValue {
                    out += "[\(i)]"
                } else {
                    if !out.isEmpty { out += "." }
                    out += k.stringValue
                }
            }
            return out.isEmpty ? "(根)" : out
        }
        let detail: String
        switch error {
        case let DecodingError.keyNotFound(key, ctx):
            detail = "缺字段 \(path(ctx.codingPath + [key]))"
        case let DecodingError.typeMismatch(type, ctx):
            detail = "字段 \(path(ctx.codingPath)) 类型不对（期望 \(type)）"
        case let DecodingError.valueNotFound(type, ctx):
            detail = "字段 \(path(ctx.codingPath)) 为空（期望 \(type)）"
        case let DecodingError.dataCorrupted(ctx):
            detail = "字段 \(path(ctx.codingPath)) 数据损坏: \(ctx.debugDescription)"
        default:
            detail = error.localizedDescription
        }
        return sanitizeError(detail)
    }

    // P1-宿7/F7：错误信息脱敏——URL 只留 scheme://host（去
    // userinfo 账密），敏感参数/Bearer/Basic 值打码
    static func sanitizeError(_ msg: String) -> String {
        var out = msg
        let subs: [(String, String)] = [
            (#"file://\S*"#, "file:///…"),
            // Bearer/Basic 先打码，防通用敏感参数式只吃掉 Bearer 词
            (#"(?i)bearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer ***"),
            (#"(?i)basic\s+[A-Za-z0-9+/=]+"#, "Basic ***"),
            // scheme://user:pass@host/path → scheme://host/…
            // host 字符集排除 ?#，无路径带 query 时不把 query 吃进 host
            (#"([a-zA-Z][a-zA-Z0-9+.-]*)://(?:[^@/\s"']+@)?([^/\s"':?#]+(?::\d+)?)\S*"#, "$1://$2/…"),
            // 裸 user:pass@host 形态
            (#"[^\s"':@]+:[^\s"'@]+@"#, "***@"),
            (#"(?i)(access[_-]?token|refresh[_-]?token|token|cookie|sign|signature|api[_-]?key|password|passwd|pwd|secret|client[_-]?secret|authorization|sesskey|session[_-]?id|auth)(\s*[:=]\s*)[^\s&"',};)]+"#, "$1$2***"),
        ]
        for (pat, tpl) in subs {
            if let re = try? NSRegularExpression(pattern: pat) {
                out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: tpl)
            }
        }
        return String(out.prefix(500))
    }

    // 旧模块（P0-1 前导入）envPaths 为 nil，网盘 Cookie 全空致 401。
    // 从代码字面引用推断声明：env:[...] 数组 + $env.cookies/custom.<name> 直引，
    // 只注入代码明说要用的项，不恢复八家全集。
    static func inferredEnvPaths(code: String) -> [String]? {
        var found: [String] = []
        let patterns = [#"["'](cookies|custom)\.([A-Za-z0-9_-]+)["']"#,
                        #"\$env\.(cookies|custom)\.([A-Za-z0-9_-]+)"#]
        for pat in patterns {
            guard let re = try? NSRegularExpression(pattern: pat) else { continue }
            let ns = code as NSString
            for m in re.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
                let path = ns.substring(with: m.range(at: 1)) + "." + ns.substring(with: m.range(at: 2))
                if !found.contains(path) { found.append(path) }
            }
        }
        return found.isEmpty ? nil : Array(found.prefix(128))
    }
    func meta() async throws -> (id: String, name: String, version: String, icon: String?, configSchemaJSON: String?, capabilities: [String]?, envPaths: [String]?, readme: String?, requiredVersion: String?, contentType: String?, paramsJSON: String?, actionsJSON: String?, i18nJSON: String?, baseUrl: String?) {
        // meta 探针只读声明不 persist（落盘归导入成功后 commit，
        // 监工 F4）：探针被跳过/拒绝时不污染现行模块契约。
        let metaResolved = ResolvedEntry(raw: "__meta",
                                         functionName: "__meta",
                                         candidates: ["__meta"], decl: nil)
        let json = try await runResolved(metaResolved, params: [:],
                                         forceRefresh: false, contract: nil)
        guard let obj = (try? JSONSerialization.jsonObject(
            with: Data(json.utf8))) as? [String: Any] else {
            throw JSError.message("模块 meta 读取失败（回包不是 JSON 对象）")
        }
        let isHawk = (obj["isHawk"] as? NSNumber)?.boolValue ?? false
        let isRex = (obj["isRex"] as? NSNumber)?.boolValue ?? false
        // Rex 必填 enforced（F5）：纯 Rex 形态 id/title/version/
        // requiredVersion/modules 缺一逐项可读报错；混合形态
        // hawk 必填在场时不拿 Rex 必填误杀，但双形态门禁字段
        // 仍合并取严（parse 内）。
        if isRex && !isHawk {
            let missing = (obj["rexMissing"] as? [String]) ?? []
            if !missing.isEmpty {
                throw JSError.message("WidgetMetadata 缺必填字段: \(missing.joined(separator: ", "))（必填 id/title/version/requiredVersion/modules）")
            }
        }
        if let d = obj["id"] as? [String: Any],
           d["__malformed"] != nil {
            throw JSError.message("模块 id 声明畸形（双形态任一 id 必须是字符串，不被另一形态合法 id 盖掉）")
        }
        guard let id = obj["id"] as? String, !id.isEmpty,
              let name = obj["name"] as? String, !name.isEmpty else {
            throw JSError.message("模块 meta 无效（需要 apiVersion:3 + type:source + meta.id/name，或 Rex WidgetMetadata id/title/modules）")
        }
        // P1-宿6：meta.id 限定字符集（字母数字 . _ -，1-128，不以点起止、无连续点），
        // 防 id 含路径/分隔符污染 KV 键与配置键跨模块串扰
        let idOK = id.count <= 128 && !id.hasPrefix(".") && !id.hasSuffix(".")
            && !id.contains("..")
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
        guard idOK else {
            throw JSError.message("meta.id 不合法: \(id)（只许字母数字 . _ -，长度 1-128，不以点起止）")
        }
        if let rexId = obj["rexId"] as? String,
           let hawkId = obj["hawkId"] as? String,
           rexId != hawkId {
            throw JSError.message("双形态模块 id 不一致: hawk meta.id=\(hawkId) 与 WidgetMetadata.id=\(rexId)")
        }
        if let d = obj["version"] as? [String: Any],
           d["__malformed"] != nil {
            throw JSError.message("模块 version 声明畸形（双形态任一 version 必须是字符串）")
        }
        if let v = obj["version"], !(v is NSNull), !(v is String) {
            throw JSError.message("模块 version 必须是字符串")
        }
        // 图片基址声明校验（集成收口片①）：metadata 顶层
        // baseUrl/imageBaseUrl 非字符串声明可读报错（同
        // version 口径），不静默当未声明丢相对图基址
        if let v = obj["baseUrl"], !(v is NSNull), !(v is String) {
            throw JSError.message("模块 baseUrl 必须是字符串")
        }
        // i18n 词典形态校验（畸形不静默丢）：{locale:{原文:译文}}；
        // meta 脚本逐形态验对象，任一形态畸形回 __malformed
        if let rawI18n = obj["i18n"], !(rawI18n is NSNull) {
            if let d = rawI18n as? [String: Any],
               d["__malformed"] != nil {
                throw JSError.message("i18n 声明畸形（须 {语言:{原文:译文}} 对象，逐形态验）")
            }
            guard let dict = rawI18n as? [String: Any] else {
                throw JSError.message("i18n 必须是 {语言:{原文:译文}} 对象")
            }
            for (locale, table) in dict {
                guard let table = table as? [String: Any],
                      table.values.allSatisfy({ $0 is String }) else {
                    throw JSError.message("i18n[\(locale)] 必须是 {原文:译文} 字符串表")
                }
            }
        }
        // Rex 契约解析+能力门禁（超档/音乐听书/非法声明导入期可读
        // 报错，不静默失效）；无声明旧模块 contract 为空、原行为
        let contract = try RexContract.parse(meta: obj)
        if let gate = RexContract.gateError(
            requiredVersion: contract.requiredVersion,
            contentType: contract.contentType) {
            throw JSError.message(gate)
        }
        let present = Set((obj["present"] as? [String]) ?? [])
        // 声明 functionName 必须真实存在（入口/search/三档动作，
        // 含 danmu 入口 functionName，监工 F5）；loadDetail 固定名
        // 不在声明表，不在此强求（列表直达播放模块可无详情）。
        var declaredFns: [(String, String)] = []
        for e in contract.entries {
            declaredFns.append(("入口 \(e.id)", e.functionName))
            for a in e.editActions {
                declaredFns.append(("入口 \(e.id) editActions \(a.id)",
                                    a.functionName))
            }
        }
        for a in contract.globalActions {
            declaredFns.append(("globalActions \(a.id)", a.functionName))
        }
        if let sf = contract.searchFunctionName {
            declaredFns.append(("search", sf))
        }
        for (scope, fn) in declaredFns where !present.contains(fn) {
            throw JSError.message("\(scope) 声明 functionName=\(fn) 但模块没有该函数")
        }
        let paramsJSON = contract.isEmpty ? nil : try RexContract.paramsJSON(
            contract, rawGlobalParams: obj["globalParams"],
            rawModules: obj["modules"], rawSearch: obj["searchDecl"])
        let actionsJSON = contract.isEmpty ? nil : try RexContract.actionsJSON(
            rawGlobalActions: obj["globalActions"],
            rawModules: obj["modules"])
        // configSchema 通道并存：旧字段原样 + Rex 全局参数原始声明
        // （name/type/enumOptions/belongTo 原样追加；旧表单认 key
        // 自动跳过、新设置页按 Rex 声明生成，同名以 Rex 为准去重）
        var schemaJSON: String?
        var schemaFields: [[String: Any]] = []
        if let rawSchema = obj["configSchema"], !(rawSchema is NSNull) {
            guard let schema = rawSchema as? [[String: Any]] else {
                throw JSError.message("configSchema 必须是字段声明数组")
            }
            schemaFields = schema
        }
        if let rexParams = obj["globalParams"] as? [[String: Any]],
           !rexParams.isEmpty {
            let rexNames = Set(rexParams.compactMap { $0["name"] as? String })
            schemaFields.removeAll {
                ($0["key"] as? String).map { rexNames.contains($0) } ?? false
            }
            schemaFields += rexParams
        }
        if !schemaFields.isEmpty {
            // 序列化失败抛错不静默丢配置声明（片②-8）
            do {
                let data = try JSONSerialization.data(
                    withJSONObject: schemaFields)
                schemaJSON = String(data: data, encoding: .utf8)
                if schemaJSON == nil {
                    throw JSError.message("configSchema 序列化非 UTF-8")
                }
            } catch let e as JSError {
                throw e
            } catch {
                throw JSError.message(
                    "configSchema 序列化失败: \(error.localizedDescription)")
            }
        }
        // capabilities 校验：声明了就必须在白名单内且函数真实存在
        // （别名等价认：detail↔loadDetail、resolve↔loadResource、
        // subtitle↔loadSubtitle、home/category 认 video 入口）；
        // personCredits 认 detail 或 loadDetail（监工 F5）；
        // 白名单含 subtitle（片⑤F3）与弹幕四名。
        var caps: [String]?
        if let raw = obj["capabilities"], !(raw is NSNull) {
            guard let list = raw as? [String] else {
                throw JSError.message("capabilities 必须是字符串数组")
            }
            let allowed: Set<String> = ["home", "category", "search", "detail", "resolve", "lyrics", "lazyImage", "person", "personCredits", "subtitle", "loadDetail", "loadResource", "loadSubtitle", "searchDanmu", "getDetail", "getDanmuDetail", "getComments", "getCommentsWithSegmentTime"]
            let hasVideoEntry = contract.entries.contains { $0.type == "video" }
            func capPresent(_ c: String) -> Bool {
                if present.contains(c) { return true }
                switch c {
                case "detail": return present.contains("loadDetail")
                case "loadDetail": return present.contains("detail")
                case "resolve": return present.contains("loadResource")
                case "loadResource": return present.contains("resolve")
                case "subtitle": return present.contains("loadSubtitle")
                case "loadSubtitle": return present.contains("subtitle")
                case "home", "category": return hasVideoEntry
                case "search":
                    return contract.searchFunctionName
                        .map { present.contains($0) } ?? false
                case "person":
                    return contract.entries.contains { $0.type == "person" }
                default: return false
                }
            }
            for c in list {
                if !allowed.contains(c) {
                    throw JSError.message("capabilities 含不支持的入口: \(c)")
                }
                if !capPresent(c) {
                    throw JSError.message("capabilities 声明了 \(c) 但模块没有该函数")
                }
            }
            if list.contains("personCredits"),
               !list.contains("detail"), !list.contains("loadDetail"),
               !present.contains("detail"), !present.contains("loadDetail") {
                throw JSError.message("声明 personCredits 必须同时声明 detail 或 loadDetail")
            }
            caps = list
        } else if !contract.isEmpty || isRex {
            // 未声明 capabilities 的 Rex/契约模块按声明+present
            // 合成（App 字幕/人物门禁认 capabilities，纯 Rex 模块
            // 不合成则 loadSubtitle/person 永不被调，F1 链断点）
            var synth: [String] = []
            if contract.entries.contains(where: { $0.type == "video" }) {
                synth += ["home", "category"]
            }
            if contract.searchFunctionName != nil || present.contains("search") {
                synth.append("search")
            }
            if present.contains("loadDetail") { synth.append("loadDetail") }
            if present.contains("detail") { synth.append("detail") }
            // present 固定名同样合成：函数在场但 modules[] 未
            // 声明 stream/subtitle/danmu 入口时，App 门禁不
            // 误杀（片②二轮）
            if contract.entries.contains(where: { $0.type == "stream" })
                || present.contains("loadResource") {
                synth += ["resolve", "loadResource"]
            }
            if contract.entries.contains(where: { $0.type == "subtitle" })
                || present.contains("loadSubtitle") {
                synth += ["subtitle", "loadSubtitle"]
            }
            if contract.entries.contains(where: { $0.type == "person" }) {
                synth.append("person")
            }
            for e in contract.entries where e.type == "danmu" {
                synth.append(e.id)
            }
            for name in ["searchDanmu", "getDetail", "getComments",
                         "getCommentsWithSegmentTime"]
            where present.contains(name) && !synth.contains(name) {
                synth.append(name)
            }
            caps = synth.isEmpty ? nil : synth
        }
        // env 声明校验：路径形如 cookies.xxx / custom.xxx，≤128 条不重复
        var envPaths: [String]?
        if let raw = obj["env"], !(raw is NSNull) {
            guard let list = raw as? [String] else { throw JSError.message("env 必须是字符串数组") }
            if list.count > 128 { throw JSError.message("env 声明超过 128 条") }
            if Set(list).count != list.count { throw JSError.message("env 声明有重复") }
            let re = try? NSRegularExpression(pattern: "^(cookies|custom)\\.[A-Za-z0-9_-]+$")
            for p in list {
                let ok = re?.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)) != nil
                if !ok { throw JSError.message("env 路径不合法: \(p)（须 cookies.xxx 或 custom.xxx）") }
            }
            envPaths = list
        }
        // i18n 词典落盘（片⑤集成）：形态已在上方校验，序列化原样
        // 带回 ModuleStore 存 JSModule.i18nJSON，展示名真翻译
        var i18nJSON: String?
        if let rawI18n = obj["i18n"], !(rawI18n is NSNull) {
            do {
                let data = try JSONSerialization.data(
                    withJSONObject: rawI18n)
                i18nJSON = String(data: data, encoding: .utf8)
                if i18nJSON == nil {
                    throw JSError.message("i18n 序列化非 UTF-8")
                }
            } catch let e as JSError {
                throw e
            } catch {
                throw JSError.message(
                    "i18n 序列化失败: \(error.localizedDescription)")
            }
        }
        // 图片基址落盘带回（集成收口片①）：空串归 nil，
        // ModuleStore 落 JSModule.baseUrl，相对图解析第一来源
        let baseUrl = (obj["baseUrl"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        return (id, name, (obj["version"] as? String) ?? "1.0.0", obj["icon"] as? String, schemaJSON, caps, envPaths, obj["readme"] as? String, contract.requiredVersion, contract.contentType, paramsJSON, actionsJSON, i18nJSON, baseUrl)
    }

    // MARK: - 核心执行
    /// 已解析入口执行：门禁/组合/放行判定在 callInternal 完成，
    /// 这里只管 JSContext、桥、候选函数分发与超时毒化。
    /// __meta 探针走同一路（contract=nil、不组合不门禁，门禁在
    /// meta() 解析声明后判，探针须先读到声明）。
    private func runResolved(_ resolved: ResolvedEntry,
                             params effectiveParams: [String: Any],
                             forceRefresh: Bool,
                             contract: RexModuleContract?) async throws -> String {
        let module = self.module
        let entry = resolved.functionName
        let isMeta = resolved.raw == "__meta"
        // openWebView/alert 仅全局动作/网页回调上下文可用
        let actionContext = resolved.isGlobalAction
        let isActionEntry = resolved.isAction
        // probe 占位 id 按代码哈希区分，毒化/限流不误伤其他模块导入（P0-9）
        let runKey = module.id == "probe" ? "probe:" + HamoFile.sha256(module.code) : module.id
        // lazyImage 不毒化：一张封面超时不能连坐整屏封面，靠并发上限+30 秒分档 bound
        let poisonable = entry != "lazyImage"
        // 异常自动暂停门禁（Rex 1.3 靠齐片1）：已暂停模块
        // 入口快速失败明示原因，不起 JS 线程、不发请求；
        // meta 探针（导入）与 lazyImage（封面）不拦不记，
        // 恢复只认媒体库一键恢复/模块更新/删除清状态。
        let pauseTracked = poisonable && !isMeta && module.id != "probe"
        if pauseTracked,
           let paused = ModulePauseStore.shared.pausedState(
               moduleId: module.id),
           let message = ModulePausePolicy.pausedMessage(paused) {
            throw JSError.message(message)
        }
        if poisonable, let left = JSRunLimiter.shared.poisonRemaining(moduleId: runKey, entry: entry) {
            throw JSError.message("模块上次执行超时仍未恢复，已暂停重试（约 \(Int(left.rounded())) 秒后再试）")
        }
        guard await JSRunLimiter.shared.acquire(moduleId: runKey) else {
            throw JSError.message("模块执行排队超时，已快速失败防卡死")
        }
        // 排队期间可能刚达异常阈值被暂停，拿到名额后再查
        // 一次（与毒化复查同口径），已暂停释放名额快速失败
        if pauseTracked,
           let paused = ModulePauseStore.shared.pausedState(
               moduleId: module.id),
           let message = ModulePausePolicy.pausedMessage(paused) {
            JSRunLimiter.shared.release(moduleId: runKey)
            throw JSError.message(message)
        }
        // 排队期间同入口可能刚超时被毒化，拿到名额后再查一次（P0-9）
        if poisonable, let left = JSRunLimiter.shared.poisonRemaining(moduleId: runKey, entry: entry) {
            JSRunLimiter.shared.release(moduleId: runKey)
            throw JSError.message("模块上次执行超时仍未恢复，已暂停重试（约 \(Int(left.rounded())) 秒后再试）")
        }
        let token = JSCallToken()
        // 超时分档（P0-9）：meta 10 秒、封面 lazyImage 30 秒、
        // 弹幕搜索10秒/取集20秒（慢模块不堵面板搜索按钮）、其余90秒
        let timeout: TimeInterval = isMeta ? 10
            : entry == "lazyImage" ? 30
            : entry == "searchDanmu" ? 10
            : ["getDetail", "getComments",
               "getCommentsWithSegmentTime"].contains(entry) ? 20 : 90
        return try await withCheckedThrowingContinuation { cont in
            let queue: DispatchQueue = DispatchQueue(label: "js.host.\(module.id)", qos: .utility)
            queue.async(execute: DispatchWorkItem {
                let lock = NSLock()
                var finished = false
                var released = false
                let finish2: (Result<String, Error>, Bool) -> Void = { r, timedOut in
                    lock.lock()
                    if finished {
                        // 超时后 JS 真结束才释放名额（2026-12-23
                        // 首页卡死主因：超时即 release，僵尸续跑
                        // 新调用继续起线程无上限烧 CPU 饿死主线程）
                        let doRelease = !released; released = true
                        lock.unlock()
                        if doRelease { JSRunLimiter.shared.release(moduleId: runKey) }
                        return
                    }
                    finished = true
                    let doRelease = !timedOut
                    if doRelease { released = true }
                    lock.unlock()
                    // 结束/超时即取消令牌：迟到桥调用与回调投递全被拦（P0-9）
                    token.cancel()
                    if timedOut && poisonable { JSRunLimiter.shared.poison(moduleId: runKey, entry: entry) }
                    // 异常自动暂停上报（Rex 1.3 靠齐片1）：finish2
                    // 是全部成功/失败路径单点收口，在此记不漏；
                    // 超限已在 http 源头记 overLimit，分类器对
                    // 超限文案回 nil 防一次失败计两次；成功清零
                    // 未暂停计数。meta/lazyImage 不记（pauseTracked）。
                    if pauseTracked {
                        switch r {
                        case .success:
                            ModulePauseStore.shared.recordSuccess(
                                moduleId: module.id)
                        case .failure(let error):
                            if timedOut {
                                ModulePauseStore.shared.recordAnomaly(
                                    moduleId: module.id, kind: .timeout,
                                    entry: entry)
                            } else if let kind = ModulePausePolicy
                                .classifyFailure(
                                    message: error.localizedDescription) {
                                ModulePauseStore.shared.recordAnomaly(
                                    moduleId: module.id, kind: kind,
                                    entry: entry)
                            }
                        }
                    }
                    if doRelease { JSRunLimiter.shared.release(moduleId: runKey) }
                    cont.resume(with: r)
                }
                let finish: (Result<String, Error>) -> Void = { r in finish2(r, false) }
                guard let ctx = JSContext() else {
                    finish2(.failure(JSError.message("JS 引擎初始化失败")), false)
                    return
                }
                // 记录未捕获异常：handler 吞掉后 ctx.exception 可能为空，靠它兜底报错不挂超时
                var recordedException: String?
                ctx.exceptionHandler = { _, exc in
                    recordedException = exc?.toString() ?? "未知 JS 异常"
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    finish2(.failure(JSError.message("入口超时（\(Int(timeout)) 秒）")), true)
                }
                // P0-1：__meta 是导入探针，顶层代码在 meta 校验前就执行，此时 env 声明
                // 尚不可知（探针模块 envPaths 恒为 nil），故 meta 阶段一律不注入任何凭据、
                // 不开放真实 $http/openURL；正式入口也只按已存声明逐项注入，未声明
                // （envPaths == nil）给空 cookies/custom，绝不给八家全集。
                self.installBridges(ctx: ctx, queue: queue, token: token,
                                    allowNetwork: !isMeta,
                                    actionContext: actionContext,
                                    globalActionNames: Set(contract?.globalActions.map { $0.functionName } ?? []),
                                    isLazyImage: entry == "lazyImage")
                ctx.evaluateScript(Self.shim)
                // i18n 查找 locale 注入（词典在模块 WidgetMetadata/
                // hawk.i18n，shim Widget.i18n 按查找链取，F6）
                let locale = Locale.preferredLanguages.first ?? "zh-CN"
                let localeJSON = (try? JSONSerialization.data(
                    withJSONObject: locale, options: [.fragmentsAllowed]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "\"zh-CN\""
                ctx.evaluateScript("globalThis.__merlinLocale = \(localeJSON);")
                var envObj: [String: Any] = ["cookies": [String: Any](), "custom": [String: Any]()]
                let declaredPaths = module.envPaths ?? Self.inferredEnvPaths(code: module.code)
                if !isMeta, let paths = declaredPaths {
                    // 按声明逐项读凭据（P0-2 走 CredentialStore/Keychain，get 内含旧值迁移）：
                    // 未声明的项连读都不读；cookie 名只认八家 canonical + 别名，未知名给 null，
                    // 防 cookies.<任意名> 借道读其它凭据键；无值给 null（与旧口径一致）。
                    let canonical: [String: String] = [
                        "uc": "uc", "xunlei": "xunlei", "quark": "quark", "baidu": "baidu",
                        "aliyun": "aliyun", "pan115": "pan115", "pan123": "pan123", "tianyi": "tianyi",
                        "ali": "aliyun", "123": "pan123", "189": "tianyi",
                    ]
                    var cookies: [String: Any] = [:]
                    var custom: [String: Any] = [:]
                    for p in paths {
                        let parts = p.split(separator: ".", maxSplits: 1).map(String.init)
                        guard parts.count == 2 else { continue }
                        if parts[0] == "cookies" {
                            if let name = canonical[parts[1]] {
                                let v = CredentialStore.get("cookie.\(name)")
                                cookies[parts[1]] = (v?.isEmpty == false) ? v! : NSNull()
                            } else {
                                cookies[parts[1]] = NSNull()
                            }
                        } else {
                            let v = CredentialStore.get("env.custom.\(parts[1])")
                            custom[parts[1]] = (v?.isEmpty == false) ? v! : NSNull()
                        }
                    }
                    envObj = ["cookies": cookies, "custom": custom]
                }
                let envJSON = (try? JSONSerialization.data(withJSONObject: envObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                // meta 阶段同样不注入已保存 config（里面可能有用户填的 token 类字段）
                var cfgObj: [String: Any] = [:]
                if !isMeta {
                    cfgObj = UserDefaults.standard.dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
                    // configSchema default 未打开配置页也注入（已保存值优先）
                    if let schemaJSON = module.configSchemaJSON,
                       let data = schemaJSON.data(using: .utf8),
                       let fields = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                        for f in fields {
                            if let k = f["key"] as? String, cfgObj[k] == nil, let d = f["default"] {
                                cfgObj[k] = d
                            }
                        }
                    }
                }
                // moduleConfig 不可 JSON 化（UD 里 Date/Data
                // 等 plist 型）抛可读错（监工片②三轮 F7）：
                // 旧版静默 {} 让模块拿空配置跑（token 类字段
                // 消失还查不到因），不冒充无配置
                let cfgJSON: String
                do {
                    let data = try JSONSerialization.data(
                        withJSONObject: cfgObj)
                    guard let text = String(
                        data: data, encoding: .utf8) else {
                        throw JSError.message(
                            "moduleConfig 序列化非 UTF-8")
                    }
                    cfgJSON = text
                } catch {
                    let msg = "moduleConfig 不可 JSON 化，未运行: \(error.localizedDescription)"
                    Self.recordDiagError(
                        moduleId: module.id, message: msg)
                    finish(.failure(JSError.message(msg)))
                    return
                }
                ctx.evaluateScript("var __config = \(cfgJSON);")
                let idJSON = (try? JSONSerialization.data(withJSONObject: module.id, options: [.fragmentsAllowed]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
                let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
                let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
                ctx.evaluateScript("$env.module.id = \(idJSON); $env.app.version = '\(appVersion)'; $env.app.build = '\(appBuild)'; Object.assign($env, \(envJSON));")
                ctx.evaluateScript(module.code)
                if let exc = ctx.exception {
                    finish(.failure(JSError.message(exc.toString() ?? "模块加载失败")))
                    return
                }
                if let recordedException {
                    finish(.failure(JSError.message(recordedException)))
                    return
                }
                guard let paramsJSON = (try? JSONSerialization.data(withJSONObject: effectiveParams))
                    .flatMap({ String(data: $0, encoding: .utf8) }) else {
                    finish(.failure(JSError.message("params 序列化失败")))
                    return
                }
                let script: String
                if isMeta {
                    script = Self.metaScript
                    ctx.exception = nil
                    recordedException = nil
                    if let v = ctx.evaluateScript(script), !v.isUndefined {
                        finish(.success(v.toString() ?? "{}"))
                    } else if let exc = ctx.exception {
                        finish(.failure(JSError.message(exc.toString() ?? "meta 读取失败")))
                    } else if let recordedException {
                        finish(.failure(JSError.message(recordedException)))
                    } else {
                        finish(.failure(JSError.message("meta 执行无返回")))
                    }
                    return
                }
                let candidatesJSON = (try? JSONSerialization.data(
                    withJSONObject: resolved.candidates))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                script = """
                (async function(){
                  var h = globalThis.hawk;
                  var wm = globalThis.WidgetMetadata;
                  var __candidates = \(candidatesJSON);
                  function lookup(name){
                    if (h && typeof h[name] === 'function') return h[name];
                    if (typeof globalThis[name] === 'function') return globalThis[name];
                    if (wm && typeof wm[name] === 'function') return wm[name];
                    // const/let 顶层声明不挂 globalThis，间接 eval 认全局词法域
                    if (!/^[A-Za-z_$][A-Za-z0-9_$]*$/.test(name)) return null;
                    try {
                      var v = (0, eval)(name);
                      if (typeof v === 'function') return v;
                    } catch (e) {}
                    return null;
                  }
                  var params = \(paramsJSON);
                  var link = (params && typeof params.link === 'string' && params.link)
                    ? params.link
                    : (params && params.id !== undefined && params.id !== null
                        ? String(params.id)
                        : (params && params.itemId !== undefined && params.itemId !== null
                            ? String(params.itemId) : ''));
                  var chosen = null, fn = null;
                  for (var i = 0; i < __candidates.length; i++) {
                    var cand = __candidates[i];
                    var f = lookup(cand);
                    if (!f) continue;
                    // loadDetail 无 link 且有 detail 候选时让 detail 接
                    if (cand === 'loadDetail' && !link
                        && __candidates.indexOf('detail') >= 0
                        && lookup('detail')) continue;
                    chosen = cand; fn = f; break;
                  }
                  if (!fn) throw new Error('模块没有 ' + __candidates.join('/') + ' 入口');
                  globalThis.__merlinForceRefresh = \(forceRefresh ? "true" : "false");
                  var context = {config:__config, params:params, instanceId:'default', requestId:'\(UUID().uuidString)', forceRefresh:\(forceRefresh ? "true" : "false")};
                  var r;
                  if (chosen === 'loadDetail') {
                    // Rex 定死：loadDetail 只收 link 字符串，不收参数对象
                    if (!link) throw new Error('loadDetail 缺 link（条目须 type:url + link）');
                    r = await fn(link);
                    if (r === null || r === undefined) throw new Error('loadDetail 返回空（找不到应抛错或返回 []，不返 null）');
                  } else {
                    r = await fn(params, context);
                  }
                  if (\(isActionEntry ? "true" : "false")) {
                    if (r === null || r === undefined) r = {};
                    else if (typeof r === 'string') r = {message: r};
                  }
                  return JSON.stringify(r === undefined ? null : r);
                })()
                """
                ctx.exception = nil
                recordedException = nil
                guard let promise = ctx.evaluateScript(script) else {
                    finish(.failure(JSError.message(recordedException ?? ctx.exception?.toString() ?? "入口执行失败")))
                    return
                }
                if let exc = ctx.exception {
                    finish(.failure(JSError.message(exc.toString() ?? "入口执行失败")))
                    return
                }
                if let recordedException {
                    finish(.failure(JSError.message(recordedException)))
                    return
                }
                let onOK: @convention(block) (JSValue) -> Void = { v in
                    finish(.success(v.toString() ?? "null"))
                }
                let onErr: @convention(block) (JSValue) -> Void = { v in
                    let msg = v.objectForKeyedSubscript("message")?.toString() ?? v.toString() ?? "未知错误"
                    finish(.failure(JSError.message(msg)))
                }
                promise.invokeMethod("then", withArguments: [unsafeBitCast(onOK, to: AnyObject.self),
                                                              unsafeBitCast(onErr, to: AnyObject.self)])
                // then 调用本身抛错时立即失败，不等 90 秒超时（finish 有防重入）
                if let exc = ctx.exception {
                    finish(.failure(JSError.message(exc.toString() ?? "入口 then 调用失败")))
                } else if let recordedException {
                    finish(.failure(JSError.message(recordedException)))
                }
            })
        }
    }

    /// meta 探针脚本：双形态合并读声明（WidgetMetadata 优先、
    /// hawk 兜底，门禁字段候选全带回 Swift 取严），present 探
    /// Rex 固定名 + 全部声明 functionName 真实存在性（F5）。
    static let metaScript = #"""
    (function(){
      function J(v){ try { return v===undefined?null:JSON.parse(JSON.stringify(v)); } catch(e){ return null; } }
      var h = globalThis.hawk;
      var wm = globalThis.WidgetMetadata;
      var isHawk = !!(h && h.apiVersion === 3 && h.type === 'source');
      var isRex = !!(wm && typeof wm === 'object');
      if (!isHawk && !isRex) throw new Error('不是 apiVersion 3 source 模块，也不是 Rex WidgetMetadata 模块');
      var hmeta = isHawk ? (h.meta || {}) : {};
      // 双形态逐字段合并取严非空（监工二轮片②-6）：一形态
      // null/空串/空数组不遮蔽另一形态真声明；畸形（非数组
      // 声明、循环引用）不被另一形态合法值盖掉，Swift 可读抛错
      function forms(key){
        return [isRex ? wm[key] : undefined,
                isHawk ? h[key] : undefined,
                hmeta[key]];
      }
      function nonEmpty(v){
        return v !== undefined && v !== null
          && !(Array.isArray(v) && v.length === 0)
          && !(typeof v === 'string' && !v)
          && !(typeof v === 'object' && !Array.isArray(v)
               && Object.keys(v).length === 0);
      }
      function pick(key){
        var vs = forms(key);
        for (var i = 0; i < vs.length; i++) {
          if (nonEmpty(vs[i])) return vs[i];
        }
        return undefined;
      }
      // 数组声明字段合并（监工片②三轮 F4）：任一身份键
      // 交叉匹配（Rex {id,functionName} 与 hawk 只写
      // functionName、或反之，是同一声明不拆两条）；
      // 嵌套 params 按 name、editActions 按 id/functionName
      // 交叉合并（不只补空丢另一形态的嵌套声明）；任一
      // 形态字段非数组、嵌套 params/editActions 非数组、
      // 身份键在场但非非空字符串 → __malformed 取严，
      // 不被另一形态合法值盖掉洗白
      function cloneDecl(el){
        if (!el || typeof el !== 'object') return el;
        var copy = Object.assign({}, el);
        ['params', 'editActions'].forEach(function(k){
          if (Array.isArray(copy[k])) {
            copy[k] = copy[k].map(function(e){
              return (e && typeof e === 'object')
                ? Object.assign({}, e) : e;
            });
          }
        });
        return copy;
      }
      function mergeElements(out, els, idKeys){
        for (var n = 0; n < els.length; n++) {
          var el = els[n];
          if (!el || typeof el !== 'object'
              || Array.isArray(el)) { out.push(el); continue; }
          for (var j = 0; j < idKeys.length; j++) {
            var iv = el[idKeys[j]];
            if (iv !== undefined && iv !== null
                && (typeof iv !== 'string' || !iv)) {
              return false;
            }
          }
          var dst = null;
          for (var a = 0; a < out.length && !dst; a++) {
            var cand = out[a];
            if (!cand || typeof cand !== 'object') continue;
            for (var b = 0; b < idKeys.length; b++) {
              var key = idKeys[b];
              if (typeof el[key] === 'string' && el[key]
                  && cand[key] === el[key]) {
                dst = cand; break;
              }
            }
          }
          if (dst) {
            if (!mergeDecl(dst, el)) return false;
          } else {
            out.push(cloneDecl(el));
          }
        }
        return true;
      }
      function mergeDecl(dst, src){
        var keys = Object.keys(src);
        for (var i = 0; i < keys.length; i++) {
          var k = keys[i], dv = dst[k], sv = src[k];
          if (k === 'params' || k === 'editActions') {
            var badD = dv !== undefined && dv !== null
              && !Array.isArray(dv);
            var badS = sv !== undefined && sv !== null
              && !Array.isArray(sv);
            if (badD || badS) {
              dst[k] = {__malformed: true};
              continue;
            }
            if (Array.isArray(dv) && Array.isArray(sv)) {
              var merged = [];
              var idKeys = k === 'params'
                ? ['name'] : ['id', 'functionName'];
              if (!mergeElements(merged, dv, idKeys)
                  || !mergeElements(merged, sv, idKeys)) {
                dst[k] = {__malformed: true};
              } else {
                dst[k] = merged;
              }
              continue;
            }
            if (!nonEmpty(dv) && nonEmpty(sv)) {
              dst[k] = Array.isArray(sv)
                ? sv.map(cloneDecl) : sv;
            }
            continue;
          }
          if (dv && sv && typeof dv === 'object'
              && typeof sv === 'object'
              && !Array.isArray(dv) && !Array.isArray(sv)) {
            if (!mergeDecl(dv, sv)) return false;
            continue;
          }
          if (!nonEmpty(dv) && nonEmpty(sv)) dst[k] = sv;
        }
        return true;
      }
      function mergeArrayField(key, idKeys){
        var out = [], saw = false;
        var vs = forms(key);
        for (var i = 0; i < vs.length; i++) {
          var v = vs[i];
          if (v === undefined || v === null) continue;
          saw = true;
          if (!Array.isArray(v)) return {__malformed: true};
          if (!mergeElements(out, v, idKeys)) {
            return {__malformed: true};
          }
        }
        if (!saw) return null;
        var j = J(out);
        return j === null ? {__malformed: true} : j;
      }
      function lookup(name){
        if (isHawk && typeof h[name] === 'function') return true;
        if (typeof globalThis[name] === 'function') return true;
        if (isRex && typeof wm[name] === 'function') return true;
        if (!/^[A-Za-z_$][A-Za-z0-9_$]*$/.test(name)) return false;
        try { return typeof (0, eval)(name) === 'function'; }
        catch (e) { return false; }
      }
      var rexMissing = [];
      if (isRex) {
        // 必填须非空字符串，数字 id/version 不算声明齐全
        if (typeof wm.id !== 'string' || !wm.id) rexMissing.push('id');
        if (typeof wm.title !== 'string' || !wm.title) rexMissing.push('title');
        if (typeof wm.version !== 'string' || !wm.version) rexMissing.push('version');
        if (typeof wm.requiredVersion !== 'string' || !wm.requiredVersion) rexMissing.push('requiredVersion');
        if (!Array.isArray(wm.modules) || wm.modules.length === 0) {
          rexMissing.push('modules');
        }
      }
      var names = ['home','category','search','detail','resolve','lyrics',
        'lazyImage','person','personCredits','subtitle','loadDetail',
        'loadResource','loadSubtitle','searchDanmu','getDetail',
        'getComments','getCommentsWithSegmentTime'];
      var modulesMerged = mergeArrayField('modules', ['id', 'functionName']);
      var globalActionsMerged = mergeArrayField('globalActions', ['id', 'functionName']);
      var globalParamsMerged = mergeArrayField('globalParams', ['name']);
      var modules = Array.isArray(modulesMerged) ? modulesMerged : null;
      var globalActions = Array.isArray(globalActionsMerged)
        ? globalActionsMerged : null;
      // search 双形态合并（F4）：任一形态在场畸形（非
      // 字符串/对象、functionName 显式空串/非字符串、params
      // 非数组）→ __malformed，不被另一形态合法声明
      // 盖掉；对象缺 functionName（未写/null）缺省认固定名
      // search 并归一写回；双形态同 functionName 时 params
      // 按 name 合并，functionName 冲突亦畸形不静默取一
      var searchDecl = null, searchSaw = false;
      var searchBad = false, searchObj = null, searchFn = null;
      forms('search').forEach(function(v){
        if (v === undefined || v === null) return;
        searchSaw = true;
        var fn = null, obj = null;
        if (typeof v === 'string' && v) {
          fn = v;
        } else if (v && typeof v === 'object'
                   && !Array.isArray(v)
                   && (v.functionName === undefined
                       || v.functionName === null
                       || (typeof v.functionName === 'string'
                           && v.functionName))) {
          fn = v.functionName || 'search';
          obj = v;
          if (v.params !== undefined && v.params !== null
              && !Array.isArray(v.params)) searchBad = true;
        } else {
          searchBad = true;
          return;
        }
        if (searchFn && searchFn !== fn) searchBad = true;
        searchFn = searchFn || fn;
        if (obj) {
          if (!searchObj) searchObj = cloneDecl(obj);
          else mergeDecl(searchObj, obj);
        }
      });
      if (searchBad) {
        searchDecl = {__malformed: true};
      } else if (searchObj) {
        if (searchObj.params
            && searchObj.params.__malformed) {
          searchDecl = {__malformed: true};
        } else {
          searchObj.functionName = searchFn;
          searchDecl = J(searchObj) || {__malformed: true};
        }
      } else if (searchFn) {
        searchDecl = searchFn;
      } else if (searchSaw) {
        searchDecl = {__malformed: true};
      }
      var searchRaw = searchDecl;
      function collectFn(list){
        if (!Array.isArray(list)) return;
        list.forEach(function(o){
          if (o && typeof o.functionName === 'string') names.push(o.functionName);
          if (o && Array.isArray(o.editActions)) collectFn(o.editActions);
        });
      }
      collectFn(modules);
      collectFn(globalActions);
      if (searchRaw && typeof searchRaw === 'object'
          && typeof searchRaw.functionName === 'string') {
        names.push(searchRaw.functionName);
      } else if (typeof searchRaw === 'string') {
        names.push(searchRaw);
      }
      var seen = {}, present = [];
      names.forEach(function(n){
        if (seen[n]) return;
        seen[n] = 1;
        if (lookup(n)) present.push(n);
      });
      // 字段在场但 JSON 化失败（循环引用等）回 __malformed，
      // 不回 null 静默当未声明（片②二轮）
      function field(v){
        if (v === undefined || v === null) return null;
        var j = J(v);
        return j === null ? {__malformed: true} : j;
      }
      function firstString(){
        for (var i = 0; i < arguments.length; i++) {
          if (typeof arguments[i] === 'string' && arguments[i]) {
            return arguments[i];
          }
        }
        return null;
      }
      // id/version 严版（F4）：扫全部候选，任一形态在场
      // 非字符串（数字/对象等）→ __malformed，不被另一
      // 形态合法字符串洗白；全合法才按优先序取首个
      function strictFirstString(){
        var first = null;
        for (var i = 0; i < arguments.length; i++) {
          var v = arguments[i];
          if (v === undefined || v === null || v === '') {
            continue;
          }
          if (typeof v !== 'string') {
            return {__malformed: true};
          }
          if (!first) first = v;
        }
        return first;
      }
      // 门禁候选：畸形（循环引用/函数等 JSON 化失败）回
      // __malformed 标记，Swift 抛错，不回 null 被跳过绕门禁
      function candidates(key){
        var out = [];
        forms(key).forEach(function(v){
          if (v === undefined || v === null) return;
          var j = J(v);
          out.push(j === null ? {__malformed: true} : j);
        });
        return out;
      }
      // detailCacheDuration 取严=较小者（缓存更短更新鲜）；
      // 任一形态非数字在场原样带回 Swift 抛错不遮蔽
      function strictCache(){
        var vals = forms('detailCacheDuration').filter(function(v){
          return v !== undefined && v !== null;
        });
        if (!vals.length) return null;
        for (var i = 0; i < vals.length; i++) {
          // NaN/Infinity 也是 number：JSON 化变 null 会
          // 静默走默认 60（F4），非有限一律畸形带回抛错
          if (typeof vals[i] !== 'number'
              || !isFinite(vals[i])) {
            return {__malformed: true};
          }
        }
        return Math.min.apply(null, vals);
      }
      // continuousPlay 任一形态 true 即 true；非布尔在场带回抛错
      function strictContinuous(){
        var vals = forms('continuousPlay').filter(function(v){
          return v !== undefined && v !== null;
        });
        if (!vals.length) return null;
        for (var i = 0; i < vals.length; i++) {
          if (typeof vals[i] !== 'boolean') return J(vals[i]) ?? {__malformed: true};
        }
        return vals.indexOf(true) >= 0;
      }
      // i18n 逐形态验对象（片②-6）：任一形态 i18n 非对象、
      // locale 表非对象、译文非字符串 → __malformed，不被
      // 另一形态合法词典盖掉；合法多形态按 locale 逐键合并
      // （Rex 优先，hawk 补缺）
      function mergedI18n(){
        var out = null;
        var vs = forms('i18n');
        for (var i = vs.length - 1; i >= 0; i--) {
          var v = vs[i];
          if (v === undefined || v === null) continue;
          if (typeof v !== 'object' || Array.isArray(v)) {
            return {__malformed: true};
          }
          var locales = Object.keys(v);
          for (var a = 0; a < locales.length; a++) {
            var table = v[locales[a]];
            if (!table || typeof table !== 'object'
                || Array.isArray(table)) return {__malformed: true};
            var keys = Object.keys(table);
            for (var b = 0; b < keys.length; b++) {
              if (typeof table[keys[b]] !== 'string') {
                return {__malformed: true};
              }
            }
          }
          if (!out) out = {};
          locales.forEach(function(loc){
            var normLoc = String(loc).toLowerCase()
              .replace(/_/g, '-');
            out[normLoc] = Object.assign(
              {}, out[normLoc] || {}, v[loc]);
          });
        }
        if (!out) return null;
        var j = J(out);
        return j === null ? {__malformed: true} : j;
      }
      return JSON.stringify({
        isHawk: isHawk,
        isRex: isRex,
        rexMissing: rexMissing,
        // 双形态字符串优先：一形态数字 id/version 不遮蔽
        // 另一形态合法字符串声明（片②二轮）
        id: strictFirstString(hmeta.id,
                              isRex ? wm.id : null,
                              isHawk ? h.id : null),
        rexId: strictFirstString(isRex ? wm.id : null),
        hawkId: strictFirstString(hmeta.id,
                                  isHawk ? h.id : null),
        name: firstString(hmeta.name, hmeta.title,
                          isRex ? wm.title : null),
        version: strictFirstString(hmeta.version,
                                   isRex ? wm.version : null,
                                   isHawk ? h.version : null),
        // icon 别名全认(2026-12-22媒体库图标全默认):Rex官方
        // 字段iconurl,但存量模块普遍写ForwardWidget式icon,
        // 只认iconurl则meta.icon恒nil、媒体库全默认符号
        icon: firstString(hmeta.icon, hmeta.iconurl, hmeta.iconUrl,
                          hmeta.iconURL,
                          isRex ? wm.icon : null,
                          isRex ? wm.iconurl : null,
                          isRex ? wm.iconUrl : null,
                          isRex ? wm.iconURL : null,
                          isHawk ? h.icon : null,
                          isHawk ? h.iconurl : null),
        configSchema: field(isHawk ? h.configSchema : null),
        capabilities: field(isHawk ? h.capabilities : null),
        env: field(isHawk ? h.env : null),
        readme: firstString(hmeta.readme, pick('readme'),
                            pick('description')),
        present: present,
        requiredVersions: candidates('requiredVersion'),
        contentTypes: candidates('contentType'),
        detailCacheDuration: strictCache(),
        continuousPlay: strictContinuous(),
        globalParams: globalParamsMerged,
        modules: modulesMerged,
        globalActions: globalActionsMerged,
        searchDecl: searchDecl,
        i18n: mergedI18n(),
        // 图片基址声明（集成收口片①）：metadata 顶层
        // baseUrl 优先、imageBaseUrl 兜底，pick 认双形态
        // （WidgetMetadata/hawk/hmeta）；非字符串原样带回
        // Swift 抛错，不静默当未声明
        baseUrl: field(pick('baseUrl') ?? pick('imageBaseUrl'))
      });
    })()
    """#

    // MARK: - 原生桥
    private func installBridges(ctx: JSContext, queue: DispatchQueue, token: JSCallToken, allowNetwork: Bool, actionContext: Bool = false, globalActionNames: Set<String> = [], isLazyImage: Bool = false) {
        let moduleId = module.id
        let moduleVersion = module.version
        // __native(name, payloadJSON, callback) callback(errString, resultJSON)
        let native: @convention(block) (String, String, JSValue) -> Void = { name, payload, cb in
            // payload 解析失败回桥错误不拿空对象静默跑（片②-8）：
            // 空对象会把 http/storage 等误判缺参或写空键
            let parsedPayload: [String: Any]?
            do {
                parsedPayload = try JSONSerialization.jsonObject(
                    with: Data(payload.utf8)) as? [String: Any]
            } catch {
                parsedPayload = nil
                Self.recordDiagError(
                    moduleId: moduleId,
                    message: "桥 \(name) payload 解析失败: \(error.localizedDescription)")
            }
            let obj = parsedPayload ?? [:]
            func done(_ err: String?, _ result: Any?, sync: Bool = false) {
                let deliver = {
                    // P0-9：超时/结束后异步回调直接丢弃，不再唤醒 JS；
                    // 同步桥（JS 正等返回值）回取消错误让其抛错收尾
                    if token.isCancelled && !sync { return }
                    var args: [Any] = []
                    let cancelled = token.isCancelled
                    if cancelled {
                        args.append("执行已取消（超时）")
                        args.append(NSNull())
                    } else if let err {
                        args.append(err)
                        args.append(NSNull())
                    } else if let result {
                        // result 序列化失败回桥错误（监工片②
                        // 三轮 F7）：旧版回 NSNull 冒充成功，
                        // JS 拿到 null 当正常空结果静默错位
                        do {
                            let data = try JSONSerialization
                                .data(withJSONObject: result)
                            guard let s = String(
                                data: data, encoding: .utf8)
                            else {
                                throw JSError.message(
                                    "桥 \(name) result 序列化非 UTF-8")
                            }
                            args.append(NSNull())
                            args.append(s)
                        } catch {
                            let msg = "桥 \(name) result 序列化失败: \(error.localizedDescription)"
                            Self.recordDiagError(
                                moduleId: moduleId, message: msg)
                            args.append(msg)
                            args.append(NSNull())
                        }
                    } else {
                        args.append(NSNull())
                        args.append(NSNull())
                    }
                    cb.call(withArguments: args)
                }
                if sync { deliver() } else { queue.async(execute: deliver) }
            }
            if parsedPayload == nil {
                done("桥 payload 不是合法 JSON 对象", nil, sync: true)
                return
            }
            // P0-9 桥入口查取消令牌：超时后 storage/toast/openURL/http 等副作用全拦
            if token.isCancelled {
                done("执行已取消（超时）", nil, sync: true)
                return
            }
            switch name {
            case "timer":
                // setTimeout/setInterval shim 的原生一次性定时器（P0-9）；
                // 到期经 done 异步回投，取消后被丢弃，回调不触发
                let ms = min(max((obj["ms"] as? NSNumber)?.doubleValue ?? 0, 0), 60000)
                let tid = (obj["id"] as? NSNumber)?.intValue ?? 0
                queue.asyncAfter(deadline: .now() + ms / 1000) { done(nil, ["id": tid]) }
            case "http":
                // P0-1：__meta 探针阶段 $http 直接拒绝，顶层代码无法借探针外发任何数据
                guard allowNetwork else { done("__meta 阶段禁止 $http 网络访问", nil); break }
                // lazyImage 总预算:入口 30 秒含 evaluate+DNS
                // 预检(封顶6)+取图+纯JS解密/base64,模块自报
                // 20 秒取图超时与前项叠加必被入口先杀且无
                // 可重试错误。封面取图封顶 15 秒 fail-fast,
                // 失败走宿主退避重试换新连接。
                var httpObj = obj
                if isLazyImage {
                    let t = (obj["timeout"] as? NSNumber)?.doubleValue ?? 15000
                    httpObj["timeout"] = min(t, 15000)
                }
                Self.http(httpObj, moduleId: moduleId,
                          recordAnomaly: !isLazyImage) { err, res in
                    // 诊断请求日志只记方法+host+状态（不记 query/token）
                    let host = URL(string: obj["url"] as? String ?? "")?.host ?? "?"
                    let method = (obj["method"] as? String ?? "GET").uppercased()
                    if let err {
                        Self.recordDiagRequest(moduleId: moduleId,
                            line: "\(method) \(host) 失败 \(Self.sanitizeError(err))")
                    } else {
                        let status = (res as? [String: Any])?["status"] as? NSNumber
                        Self.recordDiagRequest(moduleId: moduleId,
                            line: "\(method) \(host) HTTP \(status?.intValue ?? 0)")
                    }
                    done(err, res)
                }
            case "sleep":
                let ms = min(max((obj["ms"] as? NSNumber)?.doubleValue ?? 0, 0), 60000)
                queue.asyncAfter(deadline: .now() + ms / 1000) { done(nil, ["ok": true]) }
            case "cacheGet":
                done(nil, ["value": KVStore.shared.cacheGet(moduleId, obj["key"] as? String ?? "") ?? NSNull()], sync: true)
            case "cacheSet":
                if KVStore.shared.cacheSet(moduleId, obj["key"] as? String ?? "",
                                           obj["value"], ttl: (obj["ttl"] as? NSNumber)?.doubleValue ?? 3600) {
                    done(nil, ["ok": true], sync: true)
                } else {
                    done("KV 写入失败：值不可 JSON 序列化", nil, sync: true)
                }
            case "cacheDelete":
                KVStore.shared.cacheDelete(moduleId, obj["key"] as? String ?? "")
                done(nil, ["ok": true], sync: true)
            case "cacheClear":
                KVStore.shared.cacheClear(moduleId)
                done(nil, ["ok": true], sync: true)
            case "storageGet":
                done(nil, ["value": KVStore.shared.storageGet(moduleId, obj["key"] as? String ?? "") ?? NSNull()], sync: true)
            case "storageSet":
                if KVStore.shared.storageSet(moduleId, obj["key"] as? String ?? "", obj["value"]) {
                    done(nil, ["ok": true], sync: true)
                } else {
                    done("KV 写入失败：值不可 JSON 序列化", nil, sync: true)
                }
            case "storageDelete":
                KVStore.shared.storageDelete(moduleId, obj["key"] as? String ?? "")
                done(nil, ["ok": true], sync: true)
            case "storageClear":
                KVStore.shared.storageClear(moduleId)
                done(nil, ["ok": true], sync: true)
            case "crypto":
                done(nil, CryptoBridge.handle(obj), sync: true)
            case "toast":
                let msg = String((obj["msg"] as? String ?? "").prefix(256))
                let allowed = Self.toastAllowed(moduleId: moduleId)
                if allowed {
                    // 投递竞态（监工FAIL）：入口已查 token 且同步
                    // 回 ok，内层再查 token 会在动作刚结束/超时
                    // 取消与主队列投递竞态时静默吞 toast（回了
                    // ok 却没显）；已受理即投递，不再内层守卫。
                    // openURL/alert 是交互呈现、未受理，保留守卫
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: Notification.Name("MerlinToast"), object: msg)
                    }
                }
                done(nil, ["ok": allowed], sync: true)
            case "openURL":
                guard allowNetwork else { done("__meta 阶段禁止 openURL", nil); break }
                guard let u = URL(string: obj["url"] as? String ?? ""),
                      let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      let host = u.host, !host.isEmpty, u.user == nil, u.password == nil else {
                    done("不支持的 URL（只许带 host、无账密的 http/https）", nil, sync: true)
                    break
                }
                // P1-宿7：无手势跳浏览器须用户确认域名，取消抛错（协议：打开失败抛错）
                DispatchQueue.main.async {
                    guard !token.isCancelled else { return }
                    guard let vc = Self.topViewController(),
                          vc.view.window != nil else {
                        done("当前无法打开链接（无前台界面）", nil); return
                    }
                    let alert = UIAlertController(
                        title: "打开外部链接？",
                        message: "模块 \(moduleId) 请求打开 \(host)\n\(String(u.absoluteString.prefix(200)))",
                        preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                        done("用户取消打开链接", nil)
                    })
                    alert.addAction(UIAlertAction(title: "打开", style: .default) { _ in
                        UIApplication.shared.open(u) { ok in
                            if ok { done(nil, ["ok": true]) } else { done("打开链接失败", nil) }
                        }
                    })
                    vc.present(alert, animated: true)
                }
            case "httpDownload":
                guard allowNetwork else { done("__meta 阶段禁止 $http 网络访问", nil); break }
                // $http.download(url, {key, ext, headers}) → {url: file://...}
                let key = obj["key"] as? String ?? (obj["url"] as? String ?? "")
                let ext = obj["ext"] as? String ?? "mp4"
                if let hit = HamoFile.cachedURL(moduleId: moduleId, version: moduleVersion, key: key, ext: ext) {
                    done(nil, ["url": hit, "cached": true]); break
                }
                var dl = obj
                dl["responseType"] = "base64"
                dl["maxBytes"] = HamoFile.maxBytes
                Self.http(dl, moduleId: moduleId,
                          recordAnomaly: !isLazyImage) { err, res in
                    if token.isCancelled { return }
                    if let err { done(err, nil); return }
                    let r = res as? [String: Any] ?? [:]
                    guard let b64 = r["dataBase64"] as? String,
                          let data = Data(base64Encoded: b64) else {
                        done("下载为空", nil); return
                    }
                    if data.count > HamoFile.maxBytes {
                        done("文件超过 4MiB 上限", nil); return
                    }
                    if let saved = HamoFile.save(moduleId: moduleId, version: moduleVersion,
                                                 key: key, ext: ext, data: data) {
                        done(nil, ["url": saved, "cached": false])
                    } else {
                        done("保存失败（扩展名不在白名单？）", nil)
                    }
                }
            case "fileCachedURL":
                let hit = HamoFile.cachedURL(moduleId: moduleId, version: moduleVersion,
                                             key: obj["key"] as? String ?? "",
                                             ext: obj["ext"] as? String ?? "mp4")
                done(nil, ["url": hit ?? NSNull()] as [String: Any], sync: true)
            case "fileRead":
                if let data = HamoFile.read(moduleId: moduleId, version: moduleVersion,
                                            key: obj["key"] as? String ?? "",
                                            ext: obj["ext"] as? String ?? "mp4") {
                    done(nil, ["dataBase64": data.base64EncodedString()], sync: true)
                } else {
                    done(nil, ["dataBase64": NSNull()], sync: true)
                }
            case "fileWrite", "fileSave", "fileCreate":
                guard let b64 = obj["dataBase64"] as? String,
                      let data = Data(base64Encoded: b64) else {
                    done("dataBase64 无效", nil); break
                }
                if let saved = HamoFile.save(moduleId: moduleId, version: moduleVersion,
                                             key: obj["key"] as? String ?? "",
                                             ext: obj["ext"] as? String ?? "mp4", data: data) {
                    done(nil, ["url": saved], sync: true)
                } else {
                    done("保存失败（超 4MiB 或扩展名不在白名单）", nil)
                }
            case "fileRemove":
                HamoFile.remove(moduleId: moduleId, version: moduleVersion,
                                key: obj["key"] as? String ?? "",
                                ext: obj["ext"] as? String ?? "mp4")
                done(nil, ["ok": true], sync: true)
            case "log":
                // console.log 进诊断台（F7）；__meta 探针不落诊断
                // （probe 占位 id 会污染），NSLog 脱敏截断
                let logMsg = String(describing: obj["msg"] ?? "")
                NSLog("[JS %@] %@", moduleId,
                      String(Self.sanitizeError(logMsg).prefix(500)))
                if allowNetwork {
                    Self.recordDiagConsole(moduleId: moduleId,
                                           message: logMsg)
                }
                done(nil, ["ok": true], sync: true)
            case "storageKeys":
                done(nil, ["keys": KVStore.shared.storageKeys(moduleId)], sync: true)
            case "sharedCacheGet", "sharedCacheSet", "sharedCacheRemove",
                 "sharedCacheKeys", "sharedCacheClear":
                // Widget.sharedCache 跨模块命名空间、无自动过期；
                // 命名空间放宽（F6）：中文/冒号/斜杠等可读名都认，
                // 只拒空、超长与控制字符；落键时 %/. 转义防串键
                let ns = obj["ns"] as? String ?? ""
                let nsOK = !ns.isEmpty && ns.count <= 256
                    && ns.unicodeScalars.allSatisfy {
                        !CharacterSet.controlCharacters.contains($0)
                    }
                guard nsOK else {
                    done("sharedCache 命名空间不合法（须非空、≤256 字、无控制字符）", nil, sync: true)
                    break
                }
                let skey = obj["key"] as? String ?? ""
                if name != "sharedCacheKeys" && name != "sharedCacheClear",
                   skey.isEmpty {
                    done("sharedCache key 不能为空", nil, sync: true)
                    break
                }
                switch name {
                case "sharedCacheGet":
                    done(nil, ["value": KVStore.shared.sharedCacheGet(ns, skey) ?? NSNull()], sync: true)
                case "sharedCacheSet":
                    if KVStore.shared.sharedCacheSet(ns, skey, obj["value"]) {
                        done(nil, ["ok": true], sync: true)
                    } else {
                        done("sharedCache 写入失败：值不可 JSON 序列化", nil, sync: true)
                    }
                case "sharedCacheRemove":
                    KVStore.shared.sharedCacheRemove(ns, skey)
                    done(nil, ["ok": true], sync: true)
                case "sharedCacheKeys":
                    done(nil, ["keys": KVStore.shared.sharedCacheKeys(ns)], sync: true)
                default:
                    KVStore.shared.sharedCacheClear(ns)
                    done(nil, ["ok": true], sync: true)
                }
            case "tmdbGet":
                guard allowNetwork else { done("__meta 阶段禁止 Widget.tmdb 网络访问", nil); break }
                Self.tmdb(obj, moduleId: moduleId) { err, res in done(err, res) }
            case "openWebView":
                // 仅全局动作/网页回调上下文可用；呈现归 UI 片
                // （MerlinOpenWebView 通知），运行时负责上下文门禁、
                // URL 校验与 callback URL 生成附挂。不读 Cookie/DOM。
                guard actionContext else {
                    done("Widget.openWebView 仅全局设置动作/网页回调中可用，后台加载/搜索/播放不可用", nil, sync: true)
                    break
                }
                guard var comps = URLComponents(string: obj["url"] as? String ?? ""),
                      let scheme = comps.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      let host = comps.host, !host.isEmpty,
                      comps.user == nil, comps.password == nil else {
                    done("openWebView URL 不支持（只许带 host、无账密的 http/https）", nil, sync: true)
                    break
                }
                let callbackAction = obj["callbackAction"] as? String
                // callbackAction 必须是已声明全局动作（F6）
                if let callbackAction, !callbackAction.isEmpty,
                   !globalActionNames.contains(callbackAction) {
                    done("openWebView callbackAction 未声明为 globalActions: \(callbackAction)", nil, sync: true)
                    break
                }
                let callback = RexContract.callbackURL(
                    moduleId: moduleId, action: callbackAction)
                // App 生成的 callback 覆盖 URL 已有 callback 参数
                // （模块/网页预置 callback 不许冒充宿主回调，F6）
                var items = (comps.queryItems ?? [])
                    .filter { $0.name != "callback" }
                items.append(URLQueryItem(name: "callback", value: callback))
                comps.queryItems = items
                let finalURL = comps.string ?? (obj["url"] as? String ?? "")
                // 投递竞态同 toast：入口已查 token+上下文/URL
                // 校验且同步回 ok，内层 token 守卫会在动作结束
                // 取消与主队列投递竞态时静默吞 openWebView；
                // 已受理即投递（openURL/alert 交互呈现保留守卫）
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: Notification.Name("MerlinOpenWebView"),
                        object: nil,
                        userInfo: ["moduleId": moduleId,
                                   "url": finalURL,
                                   "title": obj["title"] as? String ?? "",
                                   "callbackAction": callbackAction ?? "",
                                   "callbackUrl": callback,
                                   "authSession": (obj["authSession"] as? NSNumber)?.boolValue ?? false,
                                   "ephemeral": (obj["ephemeral"] as? NSNumber)?.boolValue ?? false])
                }
                done(nil, ["ok": true, "callbackUrl": callback], sync: true)
            case "alert":
                guard actionContext else {
                    done("Widget.alert 仅全局设置动作/网页回调中可用，后台加载/搜索/播放不可用", nil, sync: true)
                    break
                }
                let title = String((obj["title"] as? String ?? "").prefix(200))
                let message = String((obj["message"] as? String ?? "").prefix(1000))
                let confirmTitle = obj["confirmTitle"] as? String ?? "确定"
                let cancelTitle = obj["cancelTitle"] as? String
                // 无前台 VC/window 立即抛错，不挂到入口 90 秒超时
                // （监工 F6）；呈现后看门狗查 alert 真上屏，未上屏
                // 同样快速失败。只回一次。
                let answerLock = NSLock()
                var answered = false
                func answer(_ err: String?, _ result: Any?) {
                    answerLock.lock()
                    if answered { answerLock.unlock(); return }
                    answered = true
                    answerLock.unlock()
                    done(err, result)
                }
                DispatchQueue.main.async {
                    if token.isCancelled {
                        answer("执行已取消（超时）", nil)
                        return
                    }
                    guard let vc = Self.topViewController(),
                          vc.view.window != nil else {
                        answer("当前无法弹窗（无前台界面）", nil)
                        return
                    }
                    let alert = UIAlertController(
                        title: title.isEmpty ? nil : title,
                        message: message.isEmpty ? nil : message,
                        preferredStyle: .alert)
                    if let cancelTitle {
                        alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel) { _ in
                            answer(nil, ["confirmed": false, "cancelled": true])
                        })
                    }
                    alert.addAction(UIAlertAction(title: confirmTitle, style: .default) { _ in
                        answer(nil, ["confirmed": true, "cancelled": false])
                    })
                    vc.present(alert, animated: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        answerLock.lock()
                        let pending = !answered
                        answerLock.unlock()
                        if pending, alert.view.window == nil {
                            alert.dismiss(animated: false)
                            answer("当前无法弹窗（界面未就绪）", nil)
                        }
                    }
                }
            default:
                done("未知桥: \(name)", nil)
            }
        }
        ctx.setObject(unsafeBitCast(native, to: AnyObject.self), forKeyedSubscript: "__native" as NSString)
    }

    private static func decodeText(_ body: Data, charset: String?) -> String {
        if let cs = charset?.lowercased(), cs.contains("gb") || cs.contains("18030") || cs.contains("2312") {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringConvertIANACharSetNameToEncoding("GB18030" as CFString)))
            if let s = String(data: body, encoding: enc) { return s }
        }
        return String(data: body, encoding: .utf8) ?? String(decoding: body, as: UTF8.self)
    }

    // MARK: - HTTP
    // P1-宿5：按模块隔离的 cookie jar（进程内，不落盘、不跨模块共享）。
    // 手动实现：裸 HTTPCookieStorage() 是惰性的会静默丢 cookie，不能用；
    // shared 又会跨模块串。存/发/重定向捕获全走这里
    private static let jarLock = NSLock()
    private static var jars: [String: [HTTPCookie]] = [:]

    private static func jarCookies(moduleId: String, url: URL) -> [HTTPCookie] {
        jarLock.lock(); defer { jarLock.unlock() }
        let now = Date()
        let host = (url.host ?? "").lowercased()
        return (jars[moduleId] ?? []).filter { c in
            if let exp = c.expiresDate, exp <= now { return false }
            if c.isSecure && url.scheme?.lowercased() != "https" { return false }
            let domain = c.domain.lowercased().hasPrefix(".")
                ? String(c.domain.lowercased().dropFirst()) : c.domain.lowercased()
            guard host == domain || host.hasSuffix("." + domain) else { return false }
            return url.path.hasPrefix(c.path.isEmpty ? "/" : c.path)
        }
    }

    private static func jarStore(moduleId: String, cookies: [HTTPCookie]) {
        guard !cookies.isEmpty else { return }
        jarLock.lock(); defer { jarLock.unlock() }
        var jar = jars[moduleId] ?? []
        for c in cookies {
            jar.removeAll { $0.name == c.name && $0.domain == c.domain && $0.path == c.path }
            if c.expiresDate.map({ $0 > Date() }) ?? true { jar.append(c) }
        }
        jars[moduleId] = Array(jar.suffix(200))   // 单模块上限防无限涨
    }

    /// 从响应头解析 Set-Cookie（多值）并入 jar，返回解析出的 cookie 列表
    @discardableResult
    fileprivate static func captureCookies(moduleId: String, response: HTTPURLResponse,
                                           store: Bool) -> [HTTPCookie] {
        guard let url = response.url else { return [] }
        let fields = Dictionary(uniqueKeysWithValues:
            response.allHeaderFields.map { ("\($0.key)", "\($0.value)") })
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        if store { jarStore(moduleId: moduleId, cookies: cookies) }
        return cookies
    }

    /// 给请求挂 jar cookie；模块显式 Cookie 头同名优先，不覆盖
    fileprivate static func attachCookies(moduleId: String, to req: inout URLRequest) {
        guard let url = req.url else { return }
        let explicit = req.value(forHTTPHeaderField: "Cookie") ?? ""
        let explicitNames = Set(explicit.split(separator: ";").compactMap {
            $0.split(separator: "=", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces)
        })
        let pairs = jarCookies(moduleId: moduleId, url: url)
            .filter { !explicitNames.contains($0.name) }
            .map { "\($0.name)=\($0.value)" }
        guard !pairs.isEmpty else { return }
        let merged = explicit.isEmpty ? pairs.joined(separator: "; ")
            : explicit + "; " + pairs.joined(separator: "; ")
        req.setValue(merged, forHTTPHeaderField: "Cookie")
    }

    /// 表单/查询标量字符串化定死（监工二轮片②-7）：null 跳过
    /// （不发 "<null>"/"null"）、数组逐元素重复键、bool 发
    /// true/false、嵌套对象 JSON 串、其余 NSNumber stringValue。
    private static func formScalar(_ v: Any) -> String? {
        if v is NSNull { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber {
            if String(cString: n.objCType) == "c" {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        }
        if v is [String: Any] || v is [Any] {
            guard let d = try? JSONSerialization.data(
                withJSONObject: v),
                  let s = String(data: d, encoding: .utf8)
            else { return nil }
            return s
        }
        return "\(v)"
    }
    /// dict/pairs 展开为有序键值对：数组重复键、null 元素跳过；
    /// dict 按键排序保确定性（旧版字典序随机），pairs 保原序
    /// （URLSearchParams/FormData/serializeArray 顺序语义）。
    private static func formPairs(dict: [String: Any]?,
                                  pairs: [[Any]]?) -> [(String, String)] {
        var out: [(String, String)] = []
        func add(_ k: String, _ v: Any) {
            if let arr = v as? [Any] {
                for e in arr {
                    if let s = formScalar(e) { out.append((k, s)) }
                }
            } else if let s = formScalar(v) {
                out.append((k, s))
            }
        }
        if let pairs {
            for pair in pairs where pair.count >= 2 {
                if let k = formScalar(pair[0]) { add(k, pair[1]) }
            }
        }
        if let dict {
            for k in dict.keys.sorted() { add(k, dict[k]!) }
        }
        return out
    }
    /// application/x-www-form-urlencoded 编码：空格 +、
    /// 非保留字符 %XX（旧版 alphanumerics 集把 -_.~ 也编码）
    private static func formEncode(_ pairs: [(String, String)]) -> String {
        func enc(_ s: String) -> String {
            var out = ""
            for byte in s.utf8 {
                switch byte {
                case 0x41...0x5A, 0x61...0x7A, 0x30...0x39,
                     0x2D, 0x5F, 0x2E, 0x7E:
                    out.append(Character(UnicodeScalar(byte)))
                case 0x20:
                    out.append("+")
                default:
                    out += String(format: "%%%02X", byte)
                }
            }
            return out
        }
        return pairs.map { "\(enc($0.0))=\(enc($0.1))" }
            .joined(separator: "&")
    }
    private static func http(_ o: [String: Any], moduleId: String,
                             recordAnomaly: Bool = true,
                             completion: @escaping (String?, Any?) -> Void) {
        guard let urlStr = o["url"] as? String, var comps = URLComponents(string: urlStr) else {
            completion("URL 无效", nil); return
        }
        // params dict + paramsPairs（URLSearchParams 重复键保序）
        let queryPairs = formPairs(dict: o["params"] as? [String: Any],
                                   pairs: o["paramsPairs"] as? [[Any]])
        if !queryPairs.isEmpty {
            var items = comps.queryItems ?? []
            for (k, v) in queryPairs {
                items.append(URLQueryItem(name: k, value: v))
            }
            comps.queryItems = items
        }
        guard let url = comps.url else { completion("URL 无效", nil); return }
        // P0-5：只许 http/https，字面量内网/回环/链路本地/元数据 host 直接拒绝
        let hostCheck = httpHostCheck(url)
        if let err = hostCheck.error { completion(err, nil); return }
        var req = URLRequest(url: url)
        req.httpMethod = (o["method"] as? String ?? "GET").uppercased()
        req.timeoutInterval = min(max(((o["timeout"] as? NSNumber)?.doubleValue ?? 30000) / 1000, 1), 60)
        if let headers = o["headers"] as? [String: Any] {
            for (k, v) in headers {
                if let s = formScalar(v) {
                    req.setValue(s, forHTTPHeaderField: k)
                }
            }
        }
        // dataPairs：URLSearchParams/FormData 转表单（shim 展开，
        // 重复键保序）；data dict + form CT 同走 formPairs
        if let dataPairs = o["dataPairs"] as? [[Any]] {
            let pairs = formPairs(dict: nil, pairs: dataPairs)
            req.httpBody = formEncode(pairs).data(using: .utf8)
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                req.setValue("application/x-www-form-urlencoded",
                             forHTTPHeaderField: "Content-Type")
            }
        } else if let data = o["data"] {
            if let s = data as? String {
                if (o["dataEncoding"] as? String) == "base64" {
                    guard let body = Data(base64Encoded: s) else {
                        completion("请求体 base64 无效", nil); return
                    }
                    req.httpBody = body
                } else {
                    req.httpBody = s.data(using: .utf8)
                }
            } else if (req.value(forHTTPHeaderField: "Content-Type") ?? "").contains("application/x-www-form-urlencoded"),
                      let dict = data as? [String: Any] {
                req.httpBody = formEncode(
                    formPairs(dict: dict, pairs: nil)).data(using: .utf8)
            } else {
                // JSON 体序列化失败回错误不静默空体（片②-8/2796）
                do {
                    req.httpBody = try JSONSerialization.data(
                        withJSONObject: data)
                } catch {
                    completion(
                        "请求体 JSON 序列化失败: \(error.localizedDescription)",
                        nil)
                    return
                }
                if req.value(forHTTPHeaderField: "Content-Type") == nil {
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            }
        }
        // 请求体内存上限（Rex 1.3 靠齐片1）：模块拼超大
        // body（base64/JSON）时发送前截断并记超限，不让
        // 请求体与响应缓冲叠加撑爆内存。32MiB 与响应默认
        // 上限同档，正常表单/JSON 请求远达不到。
        if let body = req.httpBody, body.count > 32 * 1024 * 1024 {
            if recordAnomaly {
                ModulePauseStore.shared.recordAnomaly(
                    moduleId: moduleId, kind: .overLimit, entry: "http")
            }
            completion("请求体超过 32MiB 上限", nil); return
        }
        // P1-宿5：默认启用本模块 cookie jar（登录态跨请求保留）；opts.cookies=false 可关。
        // 系统 cookie 处理全关，存/发走手动 jar，防 shared 存储跨模块串
        let useCookies = (o["cookies"] as? Bool) != false
        if useCookies { attachCookies(moduleId: moduleId, to: &req) }
        req.httpShouldHandleCookies = false
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        // P0-5 流式限长：显式 maxBytes 沿用旧语义（超限报错、文案不变，httpDownload 靠它）；
        // 未给 maxBytes 时默认 32MiB 上限防超大响应整包入内存撑爆（旧版无上限）。
        let limit: Int
        let limitError: String
        if let explicitMax = (o["maxBytes"] as? NSNumber)?.doubleValue {
            limit = explicitMax.isFinite ? Int(min(max(explicitMax, -1), 512 * 1024 * 1024)) : 32 * 1024 * 1024
            limitError = "文件超过 \(limit / 1024 / 1024)MiB 上限"
        } else {
            limit = 32 * 1024 * 1024
            limitError = "响应超过 32MiB 上限"
        }
        let start = {
            let cumulativeError = "模块请求累计响应超限，已取消"
                + "（并发合计上限 \(max(64, limit / 1024 / 1024))MiB）"
            let delegate = HTTPStreamDelegate(limit: limit, limitError: limitError,
                                              cumulativeError: cumulativeError,
                                              timeout: req.timeoutInterval,
                                              moduleId: moduleId, useCookies: useCookies,
                                              followRedirects: (o["allowRedirects"] as? Bool) != false) { err, http, body in
                if let err {
                    // 超限源头记异常（Rex 1.3 靠齐片1）：单请求
                    // 超限与并发累计超限同记 overLimit；入口
                    // 失败分类对超限文案回 nil，一次只计一次。
                    if recordAnomaly,
                       err == limitError || err == cumulativeError {
                        ModulePauseStore.shared.recordAnomaly(
                            moduleId: moduleId, kind: .overLimit,
                            entry: "http")
                    }
                    completion(err, nil); return
                }
                let status = http?.statusCode ?? 0
                var headers: [String: Any] = [:]
                http?.allHeaderFields.forEach { headers["\($0.key)"] = "\($0.value)" }
                // P1-宿5：Set-Cookie 多值保留——allHeaderFields 把多条并成一串，
                // 按 HTTPCookie 解析拆回逐条放 setCookies，headers 原串保留兼容旧模块
                var setCookies: [String] = []
                if let http {
                    setCookies = Self.captureCookies(moduleId: moduleId, response: http,
                                                     store: useCookies)
                        .map { c in
                            var parts = ["\(c.name)=\(c.value)", "Domain=\(c.domain)", "Path=\(c.path)"]
                            if let exp = c.expiresDate {
                                parts.append("Expires=\(ISO8601DateFormatter().string(from: exp))")
                            }
                            if c.isSecure { parts.append("Secure") }
                            if c.isHTTPOnly { parts.append("HttpOnly") }
                            return parts.joined(separator: "; ")
                        }
                }
                if let maxB = (o["maxBytes"] as? NSNumber)?.intValue, body.count > maxB {
                    completion("文件超过 \(maxB / 1024 / 1024)MiB 上限", nil); return
                }
                let type = o["responseType"] as? String ?? "auto"
                var result: [String: Any] = ["status": status, "headers": headers,
                                             "setCookies": setCookies,
                                             "url": http?.url?.absoluteString ?? urlStr]
                switch type {
                case "base64", "binary":
                    result["dataBase64"] = body.base64EncodedString()
                case "text":
                    result["data"] = Self.decodeText(body, charset: o["charset"] as? String)
                case "json":
                    if let j = try? JSONSerialization.jsonObject(with: body) {
                        result["data"] = j
                    } else {
                        // P1-宿5：解析失败不丢 status/body，回原文 + parseError 标记
                        result["data"] = Self.decodeText(body, charset: o["charset"] as? String)
                        result["parseError"] = "JSON 解析失败"
                    }
                default:
                    if let j = try? JSONSerialization.jsonObject(with: body) {
                        result["data"] = j
                    } else {
                        result["data"] = Self.decodeText(body, charset: o["charset"] as? String)
                    }
                }
                completion(nil, result)
            }
            delegate.start(request: req, configuration: config)
        }
        // P0-5：域名先解析校验全部 A/AAAA，任一落内网/回环即拒绝，再真实出站。
        // 预解析与 URLSession 连接时二次解析之间有 DNS rebinding 窗口（URLSession 无
        // IP pinning API），只能缩小不能根除；字面量与重定向逐跳为硬拦。
        if let dnsHost = hostCheck.dnsHost {
            resolveAndCheck(host: dnsHost, deadline: req.timeoutInterval) { err in
                if let err { completion(err, nil) } else { start() }
            }
        } else {
            start()
        }
    }

    /// Widget.tmdb.get(path, {params})：key 只在宿主（设置里的
    /// TMDB API Key），直返响应体不带 key；无 key 可读错误不编造；
    /// 非 2xx 抛 HTTP <code>（与 Widget.http 同口径）。
    private static func tmdb(_ o: [String: Any], moduleId: String,
                             completion: @escaping (String?, Any?) -> Void) {
        let key = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
        guard !key.isEmpty else {
            completion("Widget.tmdb 需要先在设置里填 TMDB API Key（模块不放 key）", nil)
            return
        }
        var path = (o["path"] as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        while path.hasPrefix("/") { path.removeFirst() }
        guard !path.isEmpty, !path.contains("://"), !path.contains(".."),
              !path.contains("?"), !path.contains("#") else {
            completion("Widget.tmdb 路径不合法: \(path.prefix(80))（只许相对路径，如 movie/popular）", nil)
            return
        }
        var params = (o["params"] as? [String: Any]) ?? [:]
        params["api_key"] = key
        let req: [String: Any] = [
            "url": "https://api.themoviedb.org/3/" + path,
            "method": "GET",
            "params": params,
            "timeout": 20000,
            "cookies": false,
        ]
        http(req, moduleId: moduleId) { err, res in
            if let err {
                recordDiagRequest(moduleId: moduleId,
                    line: "tmdb \(path) 失败 \(sanitizeError(err))")
                completion(err, nil); return
            }
            let r = res as? [String: Any] ?? [:]
            let status = (r["status"] as? NSNumber)?.intValue ?? 0
            recordDiagRequest(moduleId: moduleId,
                              line: "tmdb \(path) HTTP \(status)")
            guard (200...299).contains(status) else {
                completion("HTTP \(status): tmdb \(path)", nil); return
            }
            completion(nil, r["data"] ?? NSNull())
        }
    }

    // MARK: - P0-5 SSRF 校验与流式限长

    /// 校验 scheme/host 字面量。返回 error 非空即拒绝；dnsHost 非空表示域名还需
    /// 解析后 IP 校验（字面量公网 IP / IDN 跳过，见 resolveAndCheck 注释）。
    static func httpHostCheck(_ url: URL) -> (error: String?, dnsHost: String?) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return ("只许 http/https 请求", nil)
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            return ("URL 无效（须带 host）", nil)
        }
        var host = (rawHost.removingPercentEncoding ?? rawHost).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.isEmpty { return ("URL 无效（须带 host）", nil) }
        let blocked = "禁止访问内网/回环地址: \(host)"
        if host == "localhost" || host.hasSuffix(".localhost")
            || host == "metadata.google.internal" || host == "metadata.google"
            || host.hasSuffix(".local") || host.hasSuffix(".internal") {
            return (blocked, nil)
        }
        if host.contains(":") {
            // IPv6 字面量（可带 zone id，校验时剥掉）
            let addrPart = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
            var addr = in6_addr()
            guard inet_pton(AF_INET6, addrPart, &addr) == 1 else {
                return ("URL 无效（IPv6 host 不合法）", nil)
            }
            let bytes = withUnsafeBytes(of: addr) { Array($0) }
            return isBlockedIPv6(bytes) ? (blocked, nil) : (nil, nil)
        }
        let v4 = parseIPv4Literal(host)
        if v4.looksNumeric {
            // 异形/越界数值 host（如 127.0.0.999）失败关闭，不当域名放行
            guard let bytes = v4.bytes else { return (blocked, nil) }
            return isBlockedIPv4(bytes) ? (blocked, nil) : (nil, nil)
        }
        if !host.contains(".") {
            // 单标签名只能靠搜索域/mDNS 解析，基本等于内网设备名
            return (blocked, nil)
        }
        // 非 ASCII（IDN）host：getaddrinfo 不做 IDNA 编码，跳过解析校验免误杀公网模块；
        // 字面量/localhost 校验已在上方完成，IDN 指向内网为已知边界。
        if !host.allSatisfy({ $0.isASCII }) { return (nil, nil) }
        return (nil, host)
    }

    /// inet_aton 形态 IPv4 解析：127.1 / 2130706433 / 0x7f000001 / 0177.0.0.1 全认，
    /// 防异形字面量绕过点分十进制校验。looksNumeric=true 且 bytes=nil 表示数值形态但越界。
    private static func parseIPv4Literal(_ host: String) -> (bytes: [UInt8]?, looksNumeric: Bool) {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var values: [UInt64] = []
        for part in parts {
            guard let v = parseIPNumber(part) else { return (nil, false) }
            values.append(v)
        }
        guard (1...4).contains(values.count) else { return (nil, true) }
        for v in values.dropLast() where v > 255 { return (nil, true) }
        guard let last = values.last, last < (UInt64(1) << UInt64(8 * (5 - values.count))) else {
            return (nil, true)
        }
        var bytes: [UInt8] = values.dropLast().map { UInt8($0) }
        let tailCount = 4 - bytes.count
        for i in stride(from: tailCount - 1, through: 0, by: -1) {
            bytes.append(UInt8((last >> UInt64(8 * i)) & 0xff))
        }
        return (bytes, true)
    }

    private static func parseIPNumber(_ s: String) -> UInt64? {
        if s.isEmpty { return nil }
        if s.hasPrefix("0x") || s.hasPrefix("0X") {
            let hex = String(s.dropFirst(2))
            if hex.isEmpty || !hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) { return nil }
            return UInt64(hex, radix: 16) ?? UInt64.max
        }
        if !s.allSatisfy({ $0.isASCII && $0.isNumber }) { return nil }
        if s.count > 1, s.hasPrefix("0") {
            // inet_aton 前导零按八进制；含 8/9 的按越界处理触发拦截
            if s.contains("8") || s.contains("9") { return UInt64.max }
            return UInt64(s, radix: 8) ?? UInt64.max
        }
        return UInt64(s, radix: 10) ?? UInt64.max
    }

    private static func isBlockedIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return true }
        let (a, c, d) = (b[0], b[1], b[2])
        if a == 0 || a == 10 || a == 127 { return true }              // 本网 / 私网 / 回环
        if a == 169, c == 254 { return true }                          // 链路本地（含云元数据 169.254.169.254）
        if a == 172, c >= 16, c <= 31 { return true }                  // 私网 172.16/12
        if a == 192, c == 168 { return true }                          // 私网
        if a == 192, c == 0, d == 0 { return true }                    // IETF 特殊登记 192.0.0.0/24
        if (a == 192 && c == 0 && d == 2) || (a == 198 && c == 51 && d == 100)
            || (a == 203 && c == 0 && d == 113) { return true }        // 文档 TEST-NET
        if a >= 224 { return true }                                    // 组播/保留/广播
        if b == [100, 100, 100, 200] { return true }                   // 阿里云元数据（CGNAT 段内单点）
        // 198.18/15（代理 fake-ip）与 100.64/10（CGNAT）不整段拦，免误杀公网模块
        return false
    }

    private static func isBlockedIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return true }
        if b.allSatisfy({ $0 == 0 }) { return true }                   // :: 未指定
        if b[0..<15].allSatisfy({ $0 == 0 }), b[15] == 1 { return true } // ::1 回环
        if b[0] & 0xfe == 0xfc { return true }                         // fc00::/7 唯一本地（含 fd00:ec2::254）
        if b[0] == 0xfe, b[1] & 0xc0 == 0x80 { return true }           // fe80::/10 链路本地
        if b[0] == 0xff { return true }                                // ff00::/8 组播
        if b[0] == 0x01, b[1] == 0, b[2] == 0, b[3] == 0 { return true } // 100::/64 丢弃
        if b[0] == 0x20, b[1] == 0x01, b[2] == 0x0d, b[3] == 0xb8 { return true } // 文档
        if b[0] == 0x20, b[1] == 0x01, b[2] == 0, b[3] == 0 { return true }       // Teredo
        // 内嵌 IPv4 的形态按内嵌地址同口径判：mapped / compatible / NAT64 / 6to4
        if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {
            return isBlockedIPv4(Array(b[12..<16]))
        }
        if b[0..<12].allSatisfy({ $0 == 0 }) {
            return isBlockedIPv4(Array(b[12..<16]))
        }
        if Array(b[0..<4]) == [0x00, 0x64, 0xff, 0x9b] {
            if b[4] == 0, b[5] == 0x01 { return true }                 // 64:ff9b:1::/48 本地 NAT64
            if b[4..<12].allSatisfy({ $0 == 0 }) {
                return isBlockedIPv4(Array(b[12..<16]))                // 64:ff9b::/96 公共 NAT64
            }
        }
        if b[0] == 0x20, b[1] == 0x02 {
            return isBlockedIPv4(Array(b[2..<6]))                      // 6to4 内嵌 v4
        }
        return false
    }

    // DNS 预检成功缓存(2026-12-22 录屏封面整屏等待重试):
    // 整屏 20 张同 CDN host 封面旧版每张 getaddrinfo 预检,
    // 代理/fake-ip 下解析慢且系统解析器串行,预检 deadline
    // 原等于请求 timeout(20 秒)+请求再 20 秒,超 lazyImage
    // 入口 30 秒先被宿主杀,每张必失败重试。同 host 校验
    // 成功缓存 300 秒(rebinding 窗口由秒级扩到 300 秒,
    // 字面量/重定向逐跳校验不变,边界明示),预检封顶
    // 6 秒 fail-fast 不吃请求预算。
    private static let dnsCacheLock = NSLock()
    private static var dnsOKUntil: [String: Date] = [:]
    /// 域名解析后校验：全部 A/AAAA 任一落内网/回环即拒绝；解析失败/超时失败关闭
    /// （与 URLSession 自身解析失败同口径，不放行未校验域名）。
    static func resolveAndCheck(host: String, deadline: TimeInterval,
                                completion: @escaping (String?) -> Void) {
        dnsCacheLock.lock()
        let cached = dnsOKUntil[host].map { $0 > Date() } ?? false
        if dnsOKUntil.count > 512 {
            let now = Date()
            dnsOKUntil = dnsOKUntil.filter { $0.value > now }
        }
        dnsCacheLock.unlock()
        if cached { completion(nil); return }
        let lock = NSLock()
        var done = false
        let finish: (String?) -> Void = { err in
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            lock.unlock()
            if err == nil {
                dnsCacheLock.lock()
                dnsOKUntil[host] = Date().addingTimeInterval(300)
                dnsCacheLock.unlock()
            }
            completion(err)
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(min(deadline, 6), 1)) {
            finish("域名解析超时: \(host)")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(host, nil, &hints, &result)
            guard rc == 0, let first = result else {
                finish("域名解析失败: \(host)")
                return
            }
            defer { freeaddrinfo(first) }
            var seen = false
            var ptr: UnsafeMutablePointer<addrinfo>? = first
            while let cur = ptr {
                ptr = cur.pointee.ai_next
                guard let addr = cur.pointee.ai_addr else { continue }
                if cur.pointee.ai_family == AF_INET {
                    seen = true
                    let bytes: [UInt8] = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
                    }
                    if isBlockedIPv4(bytes) {
                        finish("禁止访问内网/回环地址: \(host) 解析到 \(bytes.map { String($0) }.joined(separator: "."))")
                        return
                    }
                } else if cur.pointee.ai_family == AF_INET6 {
                    seen = true
                    let bytes: [UInt8] = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                    }
                    if isBlockedIPv6(bytes) {
                        finish("禁止访问内网/回环地址: \(host) 解析到内网 IPv6")
                        return
                    }
                }
            }
            finish(seen ? nil : "域名解析失败: \(host)")
        }
    }

    /// $http 流式接收：累计超限即取消（不整包入内存再查）；重定向逐跳同口径校验，
    /// 拦截时以 storedError 收尾，不把 302 当成功返回给模块。
    private final class HTTPStreamDelegate: NSObject, URLSessionDataDelegate {
        private let limit: Int
        private let limitError: String
        private let cumulativeError: String
        private let timeout: TimeInterval
        private let completion: (String?, HTTPURLResponse?, Data) -> Void
        private var session: URLSession?
        private var buffer = Data()
        private var response: HTTPURLResponse?
        private var storedError: String?
        private var redirectCount = 0
        private var finished = false
        // 本请求已向模块累计预算预留的字节（与 buffer 同步
        // 增减，完成/重定向时归还，见 ModuleByteBudget）
        private var reservedBytes = 0
        private let lock = NSLock()

        private let moduleId: String
        private let useCookies: Bool
        private let followRedirects: Bool
        init(limit: Int, limitError: String,
             cumulativeError: String = "模块请求累计响应超限，已取消",
             timeout: TimeInterval,
             moduleId: String = "", useCookies: Bool = false,
             followRedirects: Bool = true,
             completion: @escaping (String?, HTTPURLResponse?, Data) -> Void) {
            self.limit = limit
            self.limitError = limitError
            self.cumulativeError = cumulativeError
            self.timeout = timeout
            self.moduleId = moduleId
            self.useCookies = useCookies
            self.followRedirects = followRedirects
            self.completion = completion
            super.init()
        }

        func start(request: URLRequest, configuration: URLSessionConfiguration) {
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            self.session = session
            session.dataTask(with: request).resume()
        }

        private func setStoredError(_ msg: String) {
            lock.lock()
            if storedError == nil { storedError = msg }
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            // Widget.http allow_redirects:false：3xx 原样作最终响应
            // 返回（JS 侧非 2xx 抛异常），不跟随、不当错误吞掉
            if !followRedirects {
                if useCookies {
                    JSModuleHost.captureCookies(moduleId: moduleId,
                                                response: response, store: true)
                }
                completionHandler(nil)
                return
            }
            lock.lock()
            redirectCount += 1
            let count = redirectCount
            // 跳转前已收的响应体不属于最终结果：清缓冲并
            // 归还累计预留，最终响应重新累计（Rex 1.3 片1）
            let staleReserved = reservedBytes
            reservedBytes = 0
            buffer = Data()
            lock.unlock()
            if staleReserved > 0 {
                ModuleByteBudgetStore.shared.release(
                    moduleId: moduleId, bytes: staleReserved)
            }
            func reject(_ msg: String) {
                setStoredError(msg)
                completionHandler(nil)
                task.cancel()
            }
            if count > 20 { reject("重定向次数过多（超过 20 跳）"); return }
            guard let url = request.url else { reject("重定向 URL 无效"); return }
            // P1-宿5：重定向途中捕获 Set-Cookie 并给新请求挂 jar，登录跳转链不断
            var next = request
            if useCookies {
                JSModuleHost.captureCookies(moduleId: moduleId, response: response, store: true)
                next.httpShouldHandleCookies = false
                JSModuleHost.attachCookies(moduleId: moduleId, to: &next)
            }
            let check = JSModuleHost.httpHostCheck(url)
            if let err = check.error { reject(err); return }
            if let dnsHost = check.dnsHost {
                JSModuleHost.resolveAndCheck(host: dnsHost, deadline: timeout) { err in
                    if let err { reject(err) } else { completionHandler(next) }
                }
            } else {
                completionHandler(next)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            lock.lock()
            self.response = http
            lock.unlock()
            // Content-Length 已超限且未压缩时提前断；压缩时长度口径不同，靠累计校验
            let encoding = http?.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? ""
            let compressed = encoding.contains("gzip") || encoding.contains("deflate") || encoding.contains("br")
            if !compressed, response.expectedContentLength > Int64(limit) {
                setStoredError(limitError)
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if storedError != nil { lock.unlock(); return }
            if buffer.count + data.count > limit {
                storedError = limitError
                lock.unlock()
                dataTask.cancel()
                return
            }
            // 并发累计上限（Rex 1.3 靠齐片1）：同模块多请求
            // 合计在途缓冲封顶，超限取消本请求不整包入内存；
            // 预留成功才追加，额度在完成/重定向时归还。
            if !ModuleByteBudgetStore.shared.tryReserve(
                moduleId: moduleId, bytes: data.count,
                requestLimit: limit) {
                storedError = cumulativeError
                lock.unlock()
                dataTask.cancel()
                return
            }
            reservedBytes += data.count
            buffer.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            let stored = storedError
            let resp = response ?? (task.response as? HTTPURLResponse)
            let body = buffer
            buffer = Data()
            let reserved = reservedBytes
            reservedBytes = 0
            lock.unlock()
            if reserved > 0 {
                ModuleByteBudgetStore.shared.release(
                    moduleId: moduleId, bytes: reserved)
            }
            session.finishTasksAndInvalidate()
            self.session = nil
            if let stored { completion(stored, nil, Data()); return }
            if let error { completion(error.localizedDescription, nil, Data()); return }
            completion(nil, resp, body)
        }
    }

    // MARK: - JS shim
    static let shim = #"""
    (function(){
      // JSCore 缺失的 Web 全局 polyfill
      if (typeof globalThis.atob !== 'function') {
        var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
        globalThis.btoa = function(s) {
          var out = '', i = 0;
          s = String(s);
          while (i < s.length) {
            var a = s.charCodeAt(i++), b = i < s.length ? s.charCodeAt(i++) : NaN, c = i < s.length ? s.charCodeAt(i++) : NaN;
            out += B64[a >> 2] + B64[((a & 3) << 4) | (isNaN(b) ? 0 : b >> 4)] +
                   (isNaN(b) ? '=' : B64[((b & 15) << 2) | (isNaN(c) ? 0 : c >> 6)]) +
                   (isNaN(c) ? '=' : B64[c & 63]);
          }
          return out;
        };
        globalThis.atob = function(s) {
          s = String(s).replace(/[^A-Za-z0-9+/=]/g, '');
          var out = '', i = 0;
          while (i < s.length) {
            var a = B64.indexOf(s[i++]), b = B64.indexOf(s[i++]);
            var c = s[i] === '=' ? -1 : B64.indexOf(s[i]); i++;
            var d = s[i] === '=' ? -1 : B64.indexOf(s[i]); i++;
            out += String.fromCharCode((a << 2) | (b >> 4));
            if (c >= 0) out += String.fromCharCode(((b & 15) << 4) | (c >> 2));
            if (d >= 0) out += String.fromCharCode(((c & 3) << 6) | d);
          }
          return out;
        };
      }
      if (typeof globalThis.TextEncoder !== 'function') {
        globalThis.TextEncoder = function() {};
        globalThis.TextEncoder.prototype.encode = function(s) {
          var utf8 = unescape(encodeURIComponent(String(s)));
          var bytes = new Uint8Array(utf8.length);
          for (var i = 0; i < utf8.length; i++) bytes[i] = utf8.charCodeAt(i);
          return bytes;
        };
        globalThis.TextDecoder = function() {};
        globalThis.TextDecoder.prototype.decode = function(bytes) {
          var bin = '';
          var arr = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
          for (var i = 0; i < arr.length; i++) bin += String.fromCharCode(arr[i]);
          try { return decodeURIComponent(escape(bin)); } catch (e) { return bin; }
        };
      }
      // URLSearchParams/FormData 按 WHATWG（监工片②三轮
      // F6）：序列/记录/字符串三构造、set 原位替换、迭代器
      // entries/keys/values、toString 表单编码（空格 +、
      // 只保留字母数字与 * - . _）、has/delete 带 value
      // 形参、size/sort。JSCore 无 URL 时才装 polyfill，
      // URL 与 URLSearchParams 分开判缺不互相绑死。
      function usvString(v){
        if (typeof v === 'symbol') {
          throw new TypeError('Symbol 不能转字符串参数');
        }
        return String(v);
      }
      function utf8BytesOf(str){
        var bytes = [];
        for (var i = 0; i < str.length; i++) {
          var cp = str.charCodeAt(i);
          if (cp >= 0xD800 && cp <= 0xDBFF) {
            var lo = str.charCodeAt(i + 1);
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
              cp = 0x10000 + ((cp - 0xD800) << 10)
                + (lo - 0xDC00);
              i++;
            } else cp = 0xFFFD;
          } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
            cp = 0xFFFD;
          }
          if (cp < 0x80) bytes.push(cp);
          else if (cp < 0x800) {
            bytes.push(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F));
          } else if (cp < 0x10000) {
            bytes.push(0xE0 | (cp >> 12),
                       0x80 | ((cp >> 6) & 0x3F),
                       0x80 | (cp & 0x3F));
          } else {
            bytes.push(0xF0 | (cp >> 18),
                       0x80 | ((cp >> 12) & 0x3F),
                       0x80 | ((cp >> 6) & 0x3F),
                       0x80 | (cp & 0x3F));
          }
        }
        return bytes;
      }
      function utf8DecodeLossy(bytes){
        var out = '', i = 0;
        while (i < bytes.length) {
          var b = bytes[i];
          if (b < 0x80) { out += String.fromCharCode(b); i++; continue; }
          var need = b >= 0xF0 ? 3 : (b >= 0xE0 ? 2
                     : (b >= 0xC2 ? 1 : 0));
          var cp = need === 3 ? (b & 0x07) : need === 2
            ? (b & 0x0F) : need === 1 ? (b & 0x1F) : -1;
          var ok = need > 0 && i + need < bytes.length;
          if (ok) {
            for (var j = 1; j <= need; j++) {
              var cb = bytes[i + j];
              if ((cb & 0xC0) !== 0x80) { ok = false; break; }
              cp = (cp << 6) | (cb & 0x3F);
            }
          }
          if (ok && ((need === 1 && cp < 0x80)
              || (need === 2 && cp < 0x800)
              || (need === 3 && cp < 0x10000)
              || cp > 0x10FFFF
              || (cp >= 0xD800 && cp <= 0xDFFF))) ok = false;
          if (!ok) { out += '\uFFFD'; i++; continue; }
          if (cp < 0x10000) out += String.fromCharCode(cp);
          else {
            cp -= 0x10000;
            out += String.fromCharCode(
              0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF));
          }
          i += need + 1;
        }
        return out;
      }
      function formComponentEncode(s){
        var bytes = utf8BytesOf(String(s)), out = '';
        bytes.forEach(function(b){
          if ((b >= 0x41 && b <= 0x5A)
              || (b >= 0x61 && b <= 0x7A)
              || (b >= 0x30 && b <= 0x39)
              || b === 0x2A || b === 0x2D
              || b === 0x2E || b === 0x5F) {
            out += String.fromCharCode(b);
          } else if (b === 0x20) out += '+';
          else {
            out += '%' + (b < 16 ? '0' : '')
              + b.toString(16).toUpperCase();
          }
        });
        return out;
      }
      function formComponentDecode(s){
        var bytes = [];
        for (var i = 0; i < s.length; i++) {
          var ch = s[i];
          if (ch === '+') { bytes.push(0x20); continue; }
          if (ch === '%'
              && /^[0-9A-Fa-f]{2}$/.test(s.slice(i + 1, i + 3))) {
            bytes.push(parseInt(s.slice(i + 1, i + 3), 16));
            i += 2;
            continue;
          }
          var cp = s.charCodeAt(i);
          if (cp >= 0xD800 && cp <= 0xDBFF
              && i + 1 < s.length) {
            utf8BytesOf(s.slice(i, i + 2))
              .forEach(function(b){ bytes.push(b); });
            i++;
          } else {
            utf8BytesOf(ch)
              .forEach(function(b){ bytes.push(b); });
          }
        }
        return utf8DecodeLossy(bytes);
      }
      function pairsIterator(pairs, kind){
        var i = 0;
        var it = {next: function(){
          if (i >= pairs.length) {
            return {value: undefined, done: true};
          }
          var p = pairs[i++];
          return {value: kind === 'keys' ? p[0]
                   : kind === 'values' ? p[1]
                   : [p[0], p[1]], done: false};
        }};
        if (typeof Symbol !== 'undefined'
            && Symbol.iterator) {
          it[Symbol.iterator] = function(){ return it; };
        }
        return it;
      }
      function setPairInPlace(pairs, k, v){
        // WHATWG set：原位替换首个、删其余同名，不移位
        var found = false;
        for (var i = 0; i < pairs.length; i++) {
          if (pairs[i][0] !== k) continue;
          if (!found) { pairs[i] = [k, v]; found = true; }
          else { pairs.splice(i, 1); i--; }
        }
        if (!found) pairs.push([k, v]);
      }
      if (typeof globalThis.URLSearchParams !== 'function') {
        globalThis.URLSearchParams = function(init) {
          this._pairs = [];
          if (init === undefined) return;
          var self = this;
          if (typeof init === 'string') {
            init.replace(/^\?/, '').split('&')
              .forEach(function(p) {
                if (!p) return;
                var i = p.indexOf('=');
                self._pairs.push([
                  formComponentDecode(
                    i < 0 ? p : p.slice(0, i)),
                  formComponentDecode(
                    i < 0 ? '' : p.slice(i + 1))]);
              });
            return;
          }
          if (init && typeof init === 'object'
              && typeof Symbol !== 'undefined'
              && typeof init[Symbol.iterator] === 'function') {
            var seq = [];
            var iter = init[Symbol.iterator]();
            var step;
            while (!(step = iter.next()).done) {
              seq.push(step.value);
            }
            seq.forEach(function(entry) {
              if (!entry || typeof entry !== 'object'
                  || typeof entry[Symbol.iterator]
                     !== 'function') {
                throw new TypeError(
                  'URLSearchParams 序列项必须是 [name, value] 对');
              }
              var pair = [];
              var it2 = entry[Symbol.iterator]();
              var s2;
              while (!(s2 = it2.next()).done) {
                pair.push(s2.value);
              }
              if (pair.length !== 2) {
                throw new TypeError(
                  'URLSearchParams 序列项必须是 [name, value] 对');
              }
              self._pairs.push([usvString(pair[0]),
                                usvString(pair[1])]);
            });
            return;
          }
          if (init && typeof init === 'object') {
            Object.keys(init).forEach(function(k) {
              self._pairs.push([k, usvString(init[k])]);
            });
            return;
          }
          // null/数字/布尔按 USVString 解析（WHATWG）
          var asStr = usvString(init);
          asStr.split('&').forEach(function(p) {
            if (!p) return;
            var i = p.indexOf('=');
            self._pairs.push([
              formComponentDecode(i < 0 ? p : p.slice(0, i)),
              formComponentDecode(i < 0 ? '' : p.slice(i + 1))]);
          });
        };
        URLSearchParams.prototype.get = function(k) {
          k = usvString(k);
          for (var i = 0; i < this._pairs.length; i++) {
            if (this._pairs[i][0] === k) {
              return this._pairs[i][1];
            }
          }
          return null;
        };
        URLSearchParams.prototype.getAll = function(k) {
          k = usvString(k);
          return this._pairs
            .filter(function(p) { return p[0] === k; })
            .map(function(p) { return p[1]; });
        };
        URLSearchParams.prototype.has = function(k, v) {
          k = usvString(k);
          var checkValue = arguments.length > 1;
          if (checkValue) v = usvString(v);
          return this._pairs.some(function(p) {
            return p[0] === k
              && (!checkValue || p[1] === v);
          });
        };
        URLSearchParams.prototype.set = function(k, v) {
          setPairInPlace(this._pairs, usvString(k),
                         usvString(v));
        };
        URLSearchParams.prototype.append = function(k, v) {
          this._pairs.push([usvString(k), usvString(v)]);
        };
        URLSearchParams.prototype.delete = function(k, v) {
          k = usvString(k);
          var checkValue = arguments.length > 1;
          if (checkValue) v = usvString(v);
          this._pairs = this._pairs.filter(function(p) {
            return !(p[0] === k
                     && (!checkValue || p[1] === v));
          });
        };
        URLSearchParams.prototype.forEach = function(fn, thisArg) {
          if (typeof fn !== 'function') {
            throw new TypeError('forEach 需要函数');
          }
          var self = this;
          this._pairs.slice().forEach(function(p) {
            fn.call(thisArg, p[1], p[0], self);
          });
        };
        URLSearchParams.prototype.entries = function() {
          return pairsIterator(this._pairs.slice(), 'entries');
        };
        URLSearchParams.prototype.keys = function() {
          return pairsIterator(this._pairs.slice(), 'keys');
        };
        URLSearchParams.prototype.values = function() {
          return pairsIterator(this._pairs.slice(), 'values');
        };
        if (typeof Symbol !== 'undefined'
            && Symbol.iterator) {
          URLSearchParams.prototype[Symbol.iterator] =
            URLSearchParams.prototype.entries;
        }
        URLSearchParams.prototype.sort = function() {
          this._pairs = this._pairs
            .map(function(p, i) { return [p, i]; })
            .sort(function(a, b) {
              if (a[0][0] < b[0][0]) return -1;
              if (a[0][0] > b[0][0]) return 1;
              return a[1] - b[1];
            })
            .map(function(x) { return x[0]; });
        };
        Object.defineProperty(URLSearchParams.prototype,
          'size', {get: function() {
            return this._pairs.length;
          }});
        URLSearchParams.prototype.toString = function() {
          return this._pairs.map(function(p) {
            return formComponentEncode(p[0]) + '='
              + formComponentEncode(p[1]);
          }).join('&');
        };
      }
      if (typeof globalThis.URL !== 'function') {
        function parseURL(u) {
          var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)?(\/\/[^/?#]*)?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(String(u));
          return {protocol: m[1] || '', host: (m[2] || '').slice(2), pathname: m[3] || '',
                  search: m[4] || '', hash: m[5] || ''};
        }
        globalThis.URL = function(url, base) {
          var u = String(url);
          if (base && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(u)) {
            var b = parseURL(base);
            if (u.slice(0, 2) === '//') u = b.protocol + u;
            else if (u[0] === '/') u = b.protocol + '//' + b.host + u;
            else if (u[0] === '?' || u[0] === '#') u = b.protocol + '//' + b.host + b.pathname + u;
            else {
              var dir = b.pathname.replace(/[^/]*$/, '');
              u = b.protocol + '//' + b.host + dir + u;
            }
            var p = parseURL(u);
            var segs = [];
            p.pathname.split('/').forEach(function(seg) {
              if (seg === '..') segs.pop();
              else if (seg !== '.') segs.push(seg);
            });
            u = p.protocol + '//' + p.host + segs.join('/') + p.search + p.hash;
          }
          var parts = parseURL(u);
          if (!parts.protocol) throw new TypeError('Invalid URL: ' + u);
          this.protocol = parts.protocol;
          this.host = parts.host;
          this.hostname = parts.host.split(':')[0];
          this.port = parts.host.indexOf(':') >= 0 ? parts.host.split(':')[1] : '';
          this.pathname = parts.pathname || '/';
          this.hash = parts.hash;
          this.origin = parts.protocol + '//' + parts.host;
          this.searchParams = new URLSearchParams(parts.search);
          var self = this;
          Object.defineProperty(this, 'search', {get: function() {
            var q = self.searchParams.toString();
            return q ? '?' + q : '';
          }});
          Object.defineProperty(this, 'href', {get: function() {
            return self.protocol + '//' + self.host + self.pathname + self.search + self.hash;
          }});
        };
      }
      // FormData polyfill（JSCore 无）：append/set 原位替换/
      // get/getAll/has/delete/forEach/entries/keys/values/
      // 迭代器；字符串值 USVString 化，Blob 形值原样留待
      // normalizeHttp 明示抛错（无字节通道）
      if (typeof globalThis.FormData !== 'function') {
        globalThis.FormData = function(){
          if (arguments[0] !== undefined) {
            throw new TypeError(
              'FormData 构造不支持 form 元素，请逐个 append');
          }
          this._pairs = [];
        };
        function formDataValue(v, filename){
          var blobLike = v && typeof v === 'object'
            && ((typeof Blob === 'function'
                 && v instanceof Blob)
                || typeof v.arrayBuffer === 'function'
                || (typeof v.type === 'string'
                    && typeof v.size === 'number'));
          if (blobLike) return v;
          return usvString(v);
        }
        FormData.prototype.append = function(k, v, filename){
          this._pairs.push([usvString(k),
                            formDataValue(v, filename)]);
        };
        FormData.prototype.set = function(k, v, filename){
          setPairInPlace(this._pairs, usvString(k),
                         formDataValue(v, filename));
        };
        FormData.prototype.get = function(k){
          k = usvString(k);
          for (var i = 0; i < this._pairs.length; i++) {
            if (this._pairs[i][0] === k) {
              return this._pairs[i][1];
            }
          }
          return null;
        };
        FormData.prototype.getAll = function(k){
          k = usvString(k);
          return this._pairs.filter(function(p){
            return p[0] === k;
          }).map(function(p){ return p[1]; });
        };
        FormData.prototype.has = function(k){
          k = usvString(k);
          return this._pairs.some(function(p){
            return p[0] === k;
          });
        };
        FormData.prototype.delete = function(k){
          k = usvString(k);
          this._pairs = this._pairs.filter(function(p){
            return p[0] !== k;
          });
        };
        FormData.prototype.forEach = function(fn, thisArg){
          if (typeof fn !== 'function') {
            throw new TypeError('forEach 需要函数');
          }
          var self = this;
          this._pairs.slice().forEach(function(p){
            fn.call(thisArg, p[1], p[0], self);
          });
        };
        FormData.prototype.entries = function(){
          return pairsIterator(this._pairs.slice(), 'entries');
        };
        FormData.prototype.keys = function(){
          return pairsIterator(this._pairs.slice(), 'keys');
        };
        FormData.prototype.values = function(){
          return pairsIterator(this._pairs.slice(), 'values');
        };
        if (typeof Symbol !== 'undefined'
            && Symbol.iterator) {
          FormData.prototype[Symbol.iterator] =
            FormData.prototype.entries;
        }
      }
      function isURLSearchParams(v){
        return typeof URLSearchParams === 'function'
          && v instanceof URLSearchParams;
      }
      function pairsOf(v){
        if (Array.isArray(v._pairs)) {
          return v._pairs.map(function(p){
            return [String(p[0]), p[1]];
          });
        }
        var out = [];
        if (typeof v.forEach === 'function') {
          v.forEach(function(val, key){
            out.push([String(key), val]);
          });
        }
        return out;
      }
      function isFormData(v){
        return typeof FormData === 'function'
          && v instanceof FormData;
      }
      // params 标量校验单源（F6）：对象/嵌套数组/Date/
      // 函数等不静默发 [object Object] 或 JSON 串，可读
      // 抛错让模块先序列化；标量数组重复键、null 跳过
      function isPlainObject(v){
        if (!v || typeof v !== 'object' || Array.isArray(v)) {
          return false;
        }
        var proto = Object.getPrototypeOf(v);
        return proto === null || proto === Object.prototype;
      }
      function checkScalarParams(obj, label){
        if (!isPlainObject(obj)) {
          throw new Error(label
            + ' 必须是普通对象/URLSearchParams/FormData');
        }
        Object.keys(obj).forEach(function(k){
          var v = obj[k];
          var vals = Array.isArray(v) ? v : [v];
          vals.forEach(function(one){
            if (one === null || one === undefined) return;
            var t = typeof one;
            if (t === 'number' && !isFinite(one)) {
              throw new Error(label + '.' + k
                + ' 数字必须是有限值，收到 ' + String(one));
            }
            if (t !== 'string' && t !== 'number'
                && t !== 'boolean') {
              throw new Error(label + '.' + k
                + ' 必须是字符串/数字/布尔或其数组，收到'
                + (Array.isArray(one) ? '嵌套数组' : t)
                + '（请先自行序列化）');
            }
          });
        });
      }
      function paramsPairsChecked(v, label){
        return pairsOf(v).map(function(p){
          if (p[1] && typeof p[1] === 'object') {
            throw new Error(label + '.' + p[0]
              + ' 是文件/对象值，不能作查询参数');
          }
          return [p[0], String(p[1])];
        });
      }
      // URLSearchParams/FormData 转表单（监工二轮片②-7 +
      // 三轮 F6）：params/body 单源归一，$http 与
      // Widget.http 共用；multipart 字段名按 WHATWG
      // 转义 CR/LF/引号防伪 header 注入，值换行归一 CRLF
      function normalizeHttp(o){
        o = Object.assign({}, o || {});
        o.headers = Object.assign({}, o.headers || {});
        function hasCT(){
          return Object.keys(o.headers).some(function(k){
            return k.toLowerCase() === 'content-type';
          });
        }
        if (o.params !== undefined && o.params !== null) {
          if (isURLSearchParams(o.params)
              || isFormData(o.params)) {
            o.paramsPairs = paramsPairsChecked(
              o.params, 'params');
            delete o.params;
          } else if (isPlainObject(o.params)) {
            checkScalarParams(o.params, 'params');
          } else {
            throw new Error(
              'params 必须是对象/URLSearchParams/FormData');
          }
        }
        var body = (o.body !== undefined && o.body !== null)
          ? o.body : o.data;
        if (isURLSearchParams(body)) {
          o.dataPairs = pairsOf(body).map(function(p){
            if (p[1] && typeof p[1] === 'object') {
              throw new Error(
                'body.' + p[0] + ' 是对象值，不能作表单参数');
            }
            return [p[0], String(p[1])];
          });
          delete o.body; delete o.data;
          if (!hasCT()) {
            o.headers['Content-Type'] =
              'application/x-www-form-urlencoded;charset=UTF-8';
          }
        } else if (isFormData(body)) {
          var boundary = '----MerlinFormBoundary'
            + Math.random().toString(16).slice(2)
            + Date.now().toString(16);
          var parts = [];
          pairsOf(body).forEach(function(p){
            if (p[1] && typeof p[1] === 'object') {
              throw new Error('FormData 文件/Blob 值暂不支持（无字节通道），请传字符串');
            }
            var fieldName = String(p[0])
              .replace(/\r/g, '%0D')
              .replace(/\n/g, '%0A')
              .replace(/"/g, '%22');
            var fieldValue = String(
              p[1] === null || p[1] === undefined
                ? '' : p[1])
              .replace(/\r\n|\r|\n/g, '\r\n');
            parts.push('--' + boundary + '\r\n'
              + 'Content-Disposition: form-data; name="'
              + fieldName + '"\r\n\r\n'
              + fieldValue + '\r\n');
          });
          parts.push('--' + boundary + '--\r\n');
          o.data = parts.join('');
          delete o.body;
          if (!hasCT()) {
            o.headers['Content-Type'] =
              'multipart/form-data; boundary=' + boundary;
          }
        } else if (body && typeof body === 'object'
                   && !Array.isArray(body) && hasCT()
                   && Object.keys(o.headers).some(function(k){
                     return k.toLowerCase()
                       === 'content-type'
                       && String(o.headers[k]).indexOf(
                         'application/x-www-form-urlencoded')
                         >= 0;
                   })) {
          // 表单体 dict 同 params 口径，不静默 JSON 化嵌套值
          checkScalarParams(body, 'data');
        }
        return o;
      }
      function call(name, payload){
        return new Promise(function(resolve, reject){
          __native(name, JSON.stringify(payload || {}), function(err, res){
            if (err) reject(new Error(String(err)));
            else resolve(res ? JSON.parse(res) : null);
          });
        });
      }
      function httpReq(o){
        o = normalizeHttp(o || {});
        return call('http', o).then(function(r){
          if (r && r.dataBase64 !== undefined) {
            var bin = atob(r.dataBase64);
            var bytes = new Uint8Array(bin.length);
            for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            r.data = bytes;
            delete r.dataBase64;
          }
          r.config = o;
          return r;
        });
      }
      globalThis.$http = {
        request: function(o){ return httpReq(o || {}); },
        get: function(url, o){ o = o || {}; o.url = url; o.method = 'GET'; return httpReq(o); },
        head: function(url, o){ o = o || {}; o.url = url; o.method = 'HEAD'; return httpReq(o); },
        delete: function(url, o){ o = o || {}; o.url = url; o.method = 'DELETE'; return httpReq(o); },
        post: function(url, data, o){ o = o || {}; o.url = url; o.method = 'POST'; if (data !== undefined) o.data = data; return httpReq(o); },
        put: function(url, data, o){ o = o || {}; o.url = url; o.method = 'PUT'; if (data !== undefined) o.data = data; return httpReq(o); },
        patch: function(url, data, o){ o = o || {}; o.url = url; o.method = 'PATCH'; if (data !== undefined) o.data = data; return httpReq(o); },
        // download 同走 normalizeHttp 单源（监工片②F6旁路）：
        // params 校验/展开与 $http 其余入口一致，NaN/Date/Map
        // 不再原样 JSON 过桥静默丢参，USP/FormData 转 paramsPairs
        download: function(url, o){ o = normalizeHttp(o || {}); o.url = url; return call('httpDownload', o); }
      };
      function toB64(data){
        if (typeof data === 'string') return btoa(unescape(encodeURIComponent(data)));
        var bytes = (data instanceof Uint8Array) ? data : new Uint8Array(data);
        var bin = '';
        for (var i = 0; i < bytes.length; i += 8192) {
          bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
        }
        return btoa(bin);
      }
      globalThis.$file = {
        cachedURL: function(key, ext){ return call('fileCachedURL', {key: String(key), ext: ext || 'mp4'}).then(function(r){ return r ? r.url : null; }); },
        read: function(key, ext){
          return call('fileRead', {key: String(key), ext: ext || 'mp4'}).then(function(r){
            if (!r || r.dataBase64 == null) return null;
            var bin = atob(r.dataBase64), bytes = new Uint8Array(bin.length);
            for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            return bytes;
          });
        },
        write: function(key, data, ext){ return call('fileWrite', {key: String(key), ext: ext || 'mp4', dataBase64: toB64(data)}); },
        save: function(key, data, ext){ return call('fileSave', {key: String(key), ext: ext || 'mp4', dataBase64: toB64(data)}); },
        create: function(key, data, ext){ return call('fileCreate', {key: String(key), ext: ext || 'mp4', dataBase64: toB64(data || '')}); },
        remove: function(key, ext){ return call('fileRemove', {key: String(key), ext: ext || 'mp4'}); }
      };
      // setTimeout/setInterval shim（P0-9）：原生一次性定时器回投本 run 队列；
      // 超时取消后回投被原生丢弃，回调不再触发。活跃定时器封顶 64。
      var __timers = {}, __timerSeq = 0;
      function __armTimer(id, ms){
        call('timer', {id: id, ms: ms}).then(function(){
          var t = __timers[id];
          if (!t) return;
          if (t.repeat) { __armTimer(id, t.ms); } else { delete __timers[id]; }
          t.fn.apply(null, t.args);
        }).catch(function(){ delete __timers[id]; });
      }
      globalThis.setTimeout = function(fn, ms){
        if (typeof fn !== 'function') return 0;
        if (Object.keys(__timers).length >= 64) return 0;
        var id = ++__timerSeq;
        var delay = Math.min(Math.max(Number(ms) || 0, 0), 60000);
        __timers[id] = {fn: fn, args: Array.prototype.slice.call(arguments, 2), ms: delay, repeat: false};
        __armTimer(id, delay);
        return id;
      };
      globalThis.setInterval = function(fn, ms){
        if (typeof fn !== 'function') return 0;
        if (Object.keys(__timers).length >= 64) return 0;
        var id = ++__timerSeq;
        var delay = Math.min(Math.max(Number(ms) || 0, 50), 60000);
        __timers[id] = {fn: fn, args: Array.prototype.slice.call(arguments, 2), ms: delay, repeat: true};
        __armTimer(id, delay);
        return id;
      };
      globalThis.clearTimeout = function(id){ delete __timers[id]; };
      globalThis.clearInterval = function(id){ delete __timers[id]; };
      if (typeof globalThis.queueMicrotask !== 'function') {
        globalThis.queueMicrotask = function(fn){ Promise.resolve().then(fn); };
      }
      globalThis.$sleep = function(ms){
        if (typeof ms !== 'number' || !isFinite(ms) || ms < 0 || ms > 60000) {
          return Promise.reject(new RangeError('$sleep ms 须为 0-60000'));
        }
        return call('sleep', {ms: ms}).then(function(){});
      };
      globalThis.$cache = {
        get: function(key, fallback){
          return call('cacheGet', {key: String(key)}).then(function(r){
            return (r && r.value !== null && r.value !== undefined) ? r.value : fallback;
          });
        },
        set: function(key, value, opts){
          return call('cacheSet', {key: String(key), value: value, ttl: (opts && opts.ttl !== undefined) ? opts.ttl : 3600}).then(function(){});
        },
        delete: function(key){ return call('cacheDelete', {key: String(key)}).then(function(){}); },
        clear: function(){ return call('cacheClear', {}).then(function(){}); },
        remember: function(key, a, b){
          var loader = (typeof a === 'function') ? a : b;
          var opts = (typeof a === 'function') ? {} : (a || {});
          var self = this;
          var load = function(){
            return Promise.resolve().then(loader).then(function(v){
              return self.set(key, v, opts).then(function(){ return v; });
            });
          };
          if (opts.forceRefresh || globalThis.__merlinForceRefresh) return load();
          return self.get(key).then(function(v){ return v !== undefined ? v : load(); });
        }
      };
      globalThis.$storage = {
        get: function(key, fallback){
          return call('storageGet', {key: String(key)}).then(function(r){
            return (r && r.value !== null && r.value !== undefined) ? r.value : fallback;
          });
        },
        set: function(key, value){ return call('storageSet', {key: String(key), value: value}).then(function(){}); },
        delete: function(key){ return call('storageDelete', {key: String(key)}).then(function(){}); },
        clear: function(){ return call('storageClear', {}).then(function(){}); }
      };
      function logFn(level){
        return function(){
          var parts = [];
          for (var i = 0; i < arguments.length; i++) {
            var a = arguments[i];
            try { parts.push(typeof a === 'string' ? a : JSON.stringify(a)); } catch (e) { parts.push(String(a)); }
          }
          call('log', {msg: level + ' ' + parts.join(' ')}).catch(function(){});
        };
      }
      globalThis.$log = {log: logFn('log'), debug: logFn('debug'), info: logFn('info'), warn: logFn('warn'), error: logFn('error')};
      globalThis.console = globalThis.$log;
      globalThis.$toast = {
        show: function(msg){ return call('toast', {msg: String(msg || '')}).then(function(r){ return !!(r && r.ok); }); },
        success: function(msg){ return call('toast', {msg: String(msg || '')}).then(function(r){ return !!(r && r.ok); }); },
        error: function(msg){ return call('toast', {msg: String(msg || '')}).then(function(r){ return !!(r && r.ok); }); }
      };
      globalThis.$url = {
        resolve: function(rel, base){
          try { return new URL(rel, base).href; } catch (e) { return rel; }
        },
        query: function(url, params){
          var u = new URL(url);
          Object.keys(params || {}).forEach(function(k){
            if (params[k] === null || params[k] === undefined) u.searchParams.delete(k);
            else u.searchParams.set(k, String(params[k]));
          });
          return u.href;
        }
      };
      globalThis.$env = {app: {version: '1.0.0', build: '1', platform: 'ios', locale: 'zh-CN'}, module: {id: ''}, library: {id: null}};
      // $crypto 同步桥：原生直接返回 JSON 字符串
      globalThis.$crypto = (function(){
        function sync(op, payload){
          var out = null, err = null;
          __native('crypto', JSON.stringify(Object.assign({op: op}, payload || {})), function(e, r){ err = e; out = r; });
          if (err) throw new Error(String(err));
          var r = out ? JSON.parse(out) : {};
          if (r && r.__error) throw new Error(r.__error);
          return r ? r.value : null;
        }
        function bytesArg(v){
          if (v && typeof v === 'object' && v.value !== undefined) return v;
          if (typeof v === 'string') return {value: v, encoding: 'utf8'};
          if (v instanceof Uint8Array) {
            var bin = '';
            for (var i = 0; i < v.length; i++) bin += String.fromCharCode(v[i]);
            return {value: btoa(bin), encoding: 'base64'};
          }
          return {value: String(v), encoding: 'utf8'};
        }
        var c = {};
        ['md5','sha1','sha256','sha512'].forEach(function(alg){
          c[alg] = function(data, opts){ return sync('digest', {alg: alg, data: bytesArg(data), opts: opts || {}}); };
        });
        c.encode = function(data, opts){ return sync('encode', {data: bytesArg(data), opts: opts || {}}); };
        c.randomBytes = function(count, opts){ return sync('random', {count: count, opts: opts || {}}); };
        c.hmac = function(alg, data, key, opts){ return sync('hmac', {alg: alg, data: bytesArg(data), key: bytesArg(key), opts: opts || {}}); };
        function aesCall(op, data, opts, defaultInput, defaultOutput){
          opts = Object.assign({}, opts || {});
          var wantBytes = (data instanceof Uint8Array) && opts.output === undefined &&
                          String(opts.mode || '').toUpperCase() !== 'GCM';
          if (typeof data === 'string') {
            data = {value: data, encoding: opts.input || defaultInput};
          } else {
            data = bytesArg(data);
          }
          if (opts.output === undefined && !wantBytes) opts.output = defaultOutput;
          if (wantBytes) opts.output = 'base64';
          var r = sync(op, {data: data, opts: opts});
          if (wantBytes && typeof r === 'string') {
            var bin = atob(r), bytes = new Uint8Array(bin.length);
            for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            return bytes;
          }
          return r;
        }
        c.aes = {
          encrypt: function(data, opts){ return aesCall('aesEncrypt', data, opts, 'utf8', 'base64'); },
          decrypt: function(data, opts){ return aesCall('aesDecrypt', data, opts, 'base64', 'utf8'); }
        };
        function rsaCall(op, data, opts, defaultInput){
          opts = Object.assign({}, opts || {});
          if (typeof data === 'string') data = {value: data, encoding: opts.input || defaultInput};
          else data = bytesArg(data);
          return sync(op, {data: data, opts: opts});
        }
        c.rsa = {
          encrypt: function(data, opts){ return rsaCall('rsaEncrypt', data, opts, 'utf8'); },
          decrypt: function(data, opts){ return rsaCall('rsaDecrypt', data, opts, 'base64'); },
          sign: function(data, opts){ return rsaCall('rsaSign', data, opts, 'utf8'); },
          verify: function(data, opts){ return rsaCall('rsaVerify', data, opts, 'utf8'); }
        };
        return c;
      })();
      // $html: Cheerio 子集（静态解析）
      globalThis.$html = (function(){
        var VOID = {area:1,base:1,br:1,col:1,embed:1,hr:1,img:1,input:1,link:1,meta:1,param:1,source:1,track:1,wbr:1};
        var ENTITIES = {amp:'&',lt:'<',gt:'>',quot:'"',apos:"'",
          nbsp:'\u00A0',copy:'©',reg:'®',trade:'™',hellip:'…',
          mdash:'—',ndash:'–',lsquo:'‘',rsquo:'’',ldquo:'“',
          rdquo:'”',laquo:'«',raquo:'»',middot:'·',bull:'•',
          deg:'°',plusmn:'±',times:'×',divide:'÷',frac12:'½',
          iexcl:'¡',iquest:'¿',cent:'¢',pound:'£',yen:'¥',
          euro:'€',sect:'§',para:'¶',dagger:'†',permil:'‰',
          larr:'←',uarr:'↑',rarr:'→',darr:'↓',harr:'↔',
          alpha:'α',beta:'β',gamma:'γ',delta:'δ',pi:'π',
          omega:'ω',infin:'∞',ne:'≠',le:'≤',ge:'≥',
          minus:'−',lowast:'∗',radic:'√',prop:'∝',part:'∂',
          exist:'∃',empty:'∅',nabla:'∇',isin:'∈',notin:'∉',
          ni:'∋',prod:'∏',sum:'∑',asymp:'≈',equiv:'≡',
          oplus:'⊕',otimes:'⊗',perp:'⊥',sdot:'⋅',
          lceil:'⌈',rceil:'⌉',lfloor:'⌊',rfloor:'⌋',
          lang:'〈',rang:'〉',loz:'◊',spades:'♠',clubs:'♣',
          hearts:'♥',diams:'♦',ensp:'\u2002',emsp:'\u2003',
          thinsp:'\u2009',zwnj:'\u200C',zwj:'\u200D',
          lrm:'\u200E',rlm:'\u200F',shy:'\u00AD',
          Agrave:'À',Aacute:'Á',Acirc:'Â',Atilde:'Ã',Auml:'Ä',
          Aring:'Å',AElig:'Æ',Ccedil:'Ç',Egrave:'È',Eacute:'É',
          Ecirc:'Ê',Euml:'Ë',Igrave:'Ì',Iacute:'Í',Icirc:'Î',
          Iuml:'Ï',ETH:'Ð',Ntilde:'Ñ',Ograve:'Ò',Oacute:'Ó',
          Ocirc:'Ô',Otilde:'Õ',Ouml:'Ö',Oslash:'Ø',Ugrave:'Ù',
          Uacute:'Ú',Ucirc:'Û',Uuml:'Ü',Yacute:'Ý',THORN:'Þ',
          szlig:'ß',agrave:'à',aacute:'á',acirc:'â',atilde:'ã',
          auml:'ä',aring:'å',aelig:'æ',ccedil:'ç',egrave:'è',
          eacute:'é',ecirc:'ê',euml:'ë',igrave:'ì',iacute:'í',
          icirc:'î',iuml:'ï',eth:'ð',ntilde:'ñ',ograve:'ò',
          oacute:'ó',ocirc:'ô',otilde:'õ',ouml:'ö',oslash:'ø',
          ugrave:'ù',uacute:'ú',ucirc:'û',uuml:'ü',yacute:'ý',
          thorn:'þ',yuml:'ÿ'};
        function decodeEntities(s){
          return String(s).replace(/&(#x?[0-9a-fA-F]+|[a-zA-Z][a-zA-Z0-9]*);/g, function(m, e){
            if (e[0] === '#') {
              var code = (e[1] === 'x' || e[1] === 'X') ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
              if (isNaN(code) || code <= 0 || code > 0x10FFFF) return m;
              return String.fromCodePoint
                ? String.fromCodePoint(code)
                : String.fromCharCode(code);
            }
            return ENTITIES[e] !== undefined ? ENTITIES[e] : m;
          });
        }
        // 隐含闭合（htmlparser2/Cheerio 口径）：新开 li/p/td 等
        // 先关掉同级未闭合标签，不嵌套成父子（片②二轮）
        var IMPLIED_CLOSE = {
          li:['li'], p:['p'], dt:['dt','dd'], dd:['dt','dd'],
          option:['option'], optgroup:['option','optgroup'],
          tr:['tr','td','th'], td:['td','th'], th:['td','th'],
          thead:['tbody','tfoot'], tbody:['tbody','tfoot'],
          rt:['rt','rp'], rp:['rt','rp']};
        var P_CLOSERS = {address:1,article:1,aside:1,blockquote:1,
          div:1,dl:1,fieldset:1,footer:1,form:1,h1:1,h2:1,h3:1,
          h4:1,h5:1,h6:1,header:1,hr:1,main:1,nav:1,ol:1,p:1,
          pre:1,section:1,table:1,ul:1};
        function parse(html){
          var root = {tag:'#root', attrs:{}, children:[], parent:null};
          var stack = [root];
          var orderSeq = 0;
          // 属性名放宽 @ : . 等（Vue/Alpine 形态），不整段吞标签
          var re = /<!--[\s\S]*?-->|<!\[CDATA\[([\s\S]*?)\]\]>|<(\/?)([a-zA-Z][\w:-]*)((?:\s+[^\s"'=<>`\/]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*(\/?)>|([^<]+)/g;
          var m;
          while ((m = re.exec(html)) !== null) {
            var top = stack[stack.length - 1];
            if (m[1] !== undefined) { top.children.push({tag:'#text', text:m[1], attrs:{}, children:[], parent:top}); continue; }
            if (m[6] !== undefined) { top.children.push({tag:'#text', text:decodeEntities(m[6]), attrs:{}, children:[], parent:top}); continue; }
            if (m[3] === undefined) continue;
            var tag = m[3].toLowerCase();
            if (m[2] === '/') {
              for (var i = stack.length - 1; i > 0; i--) {
                if (stack[i].tag === tag) { stack.length = i; break; }
              }
              continue;
            }
            var closes = IMPLIED_CLOSE[tag]
              || (P_CLOSERS[tag] ? ['p'] : null);
            if (closes) {
              while (stack.length > 1
                     && closes.indexOf(stack[stack.length - 1].tag) >= 0) {
                stack.pop();
              }
              top = stack[stack.length - 1];
            }
            var attrs = {};
            var attrRe = /([^\s"'=<>`\/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
            var am;
            while ((am = attrRe.exec(m[4] || '')) !== null) {
              attrs[am[1].toLowerCase()] = decodeEntities(am[2] !== undefined ? am[2] : (am[3] !== undefined ? am[3] : (am[4] !== undefined ? am[4] : '')));
            }
            var node = {tag:tag, attrs:attrs, children:[],
                        parent:top, _order:orderSeq++};
            top.children.push(node);
            if (tag === 'script' || tag === 'style'
                || tag === 'title' || tag === 'textarea') {
              var close = html.toLowerCase().indexOf('</' + tag, re.lastIndex);
              if (close >= 0) {
                var rawText = html.slice(re.lastIndex, close);
                // textarea 首换行浏览器解析即剥（F5）：
                // <textarea>\nhello 的 value 是 hello，
                // 只剥紧跟开标签的一个 CRLF/LF/CR
                if (tag === 'textarea') {
                  rawText = rawText.replace(/^\r\n|^\n|^\r/, '');
                }
                node.children.push({tag:'#text',
                  text:(tag === 'title' || tag === 'textarea')
                    ? decodeEntities(rawText) : rawText,
                  attrs:{}, children:[], parent:node});
                re.lastIndex = close;
              }
              continue;
            }
            if (!VOID[tag] && m[5] !== '/') stack.push(node);
          }
          return root;
        }
        function textOf(node, own){
          if (node.tag === '#text') return node.text;
          var out = '';
          node.children.forEach(function(c){
            if (own && c.tag !== '#text') return;
            out += textOf(c, false);
          });
          return out;
        }
        function escapeText(t){
          return String(t).replace(/&/g, '&amp;')
            .replace(/</g, '&lt;').replace(/>/g, '&gt;');
        }
        function escapeAttr(t){
          return escapeText(t).replace(/"/g, '&quot;');
        }
        function outerHtml(node){
          if (node.tag === '#text') {
            // script/style 原文不转义，其余文本转义防破版
            var pt = node.parent && node.parent.tag;
            return (pt === 'script' || pt === 'style')
              ? node.text : escapeText(node.text);
          }
          if (node.tag === '#root') return node.children.map(outerHtml).join('');
          var a = Object.keys(node.attrs).map(function(k){
            return ' ' + k + '="' + escapeAttr(node.attrs[k]) + '"';
          }).join('');
          if (VOID[node.tag]) return '<' + node.tag + a + '>';
          return '<' + node.tag + a + '>' + node.children.map(outerHtml).join('') + '</' + node.tag + '>';
        }
        function splitTopLevel(s, sep){
          // 按顶层 sep 切分，括号/方括号/引号内不切
          var out = [], depth = 0, quote = null, cur = '';
          for (var i = 0; i < s.length; i++) {
            var c = s[i];
            if (quote) {
              cur += c;
              if (c === quote && s[i - 1] !== '\\') quote = null;
              continue;
            }
            if (c === '"' || c === "'") { quote = c; cur += c; continue; }
            if (c === '(' || c === '[') depth++;
            if (c === ')' || c === ']') depth--;
            if (c === sep && depth === 0) { out.push(cur); cur = ''; }
            else cur += c;
          }
          out.push(cur);
          return out;
        }
        function extractPseudo(sel, name){
          // 取 :name(...) 平衡括号内容，返回 {arg, rest} 或 null
          var idx = sel.indexOf(':' + name + '(');
          if (idx < 0) return null;
          var start = idx + name.length + 2, depth = 1, quote = null;
          for (var i = start; i < sel.length; i++) {
            var c = sel[i];
            if (quote) { if (c === quote) quote = null; continue; }
            if (c === '"' || c === "'") quote = c;
            else if (c === '(') depth++;
            else if (c === ')') {
              depth--;
              if (depth === 0) {
                return {arg: sel.slice(start, i),
                        rest: sel.slice(0, idx) + sel.slice(i + 1)};
              }
            }
          }
          return null;
        }
        function nthMatches(pos, expr){
          // pos 1 起；认 odd/even/n/an+b/-n+b/整数
          var e = String(expr).replace(/\s+/g, '').toLowerCase();
          if (e === 'odd') return pos % 2 === 1;
          if (e === 'even') return pos % 2 === 0;
          var m = e.match(/^([+-]?\d*)n([+-]\d+)?$/);
          if (m) {
            var a = (m[1] === '' || m[1] === '+') ? 1
              : (m[1] === '-' ? -1 : parseInt(m[1], 10));
            var b = m[2] ? parseInt(m[2], 10) : 0;
            if (a === 0) return pos === b;
            var d = pos - b;
            return d % a === 0 && d / a >= 0;
          }
          return pos === parseInt(e, 10);
        }
        function matchSimple(node, sel){
          if (node.tag === '#text' || node.tag === '#root') return false;
          var rest = sel;
          var ex;
          while ((ex = extractPseudo(rest, 'not'))) {
            var notParts = splitTopLevel(ex.arg, ',');
            for (var ni = 0; ni < notParts.length; ni++) {
              if (matchSimple(node, notParts[ni].trim())) return false;
            }
            rest = ex.rest;
          }
          while ((ex = extractPseudo(rest, 'has'))) {
            if (!queryAll([node], ex.arg).length) return false;
            rest = ex.rest;
          }
          while ((ex = extractPseudo(rest, 'contains'))) {
            var needle = ex.arg.trim().replace(/^['"]|['"]$/g, '');
            if (textOf(node).indexOf(needle) < 0) return false;
            rest = ex.rest;
          }
          var childPseudos = [
            ['nth-child', false], ['nth-last-child', true],
            ['nth-of-type', false], ['nth-last-of-type', true]];
          for (var ci = 0; ci < childPseudos.length; ci++) {
            while ((ex = extractPseudo(rest, childPseudos[ci][0]))) {
              if (!node.parent) return false;
              var ofType = childPseudos[ci][0].indexOf('of-type') >= 0;
              var sibs = node.parent.children.filter(function(c){
                return c.tag !== '#text'
                  && (!ofType || c.tag === node.tag);
              });
              var pos = sibs.indexOf(node) + 1;
              if (childPseudos[ci][1]) pos = sibs.length - pos + 1;
              if (!nthMatches(pos, ex.arg)) return false;
              rest = ex.rest;
            }
          }
          var simplePseudos = ['first-child', 'last-child',
            'only-child', 'first-of-type', 'last-of-type',
            'only-of-type', 'empty', 'parent', 'root',
            'checked', 'selected', 'disabled', 'enabled'];
          for (var pi = 0; pi < simplePseudos.length; pi++) {
            var pname = simplePseudos[pi];
            if (rest.indexOf(':' + pname) < 0) continue;
            var sibs2 = node.parent ? node.parent.children.filter(
              function(c){ return c.tag !== '#text'; }) : [node];
            var sameTag = sibs2.filter(function(c){
              return c.tag === node.tag; });
            var ok = true;
            if (pname === 'first-child') ok = sibs2[0] === node;
            else if (pname === 'last-child') {
              ok = sibs2[sibs2.length - 1] === node;
            } else if (pname === 'only-child') ok = sibs2.length === 1;
            else if (pname === 'first-of-type') ok = sameTag[0] === node;
            else if (pname === 'last-of-type') {
              ok = sameTag[sameTag.length - 1] === node;
            } else if (pname === 'only-of-type') ok = sameTag.length === 1;
            else if (pname === 'empty') ok = node.children.length === 0;
            else if (pname === 'parent') ok = node.children.length > 0;
            else if (pname === 'root') {
              ok = !!node.parent && node.parent.tag === '#root';
            } else if (pname === 'checked' || pname === 'selected') {
              ok = node.attrs.checked !== undefined
                || node.attrs.selected !== undefined;
            } else if (pname === 'disabled') {
              ok = isDisabled(node);
            } else if (pname === 'enabled') {
              ok = ['button','input','select','textarea',
                    'option','optgroup','fieldset','keygen']
                     .indexOf(node.tag) >= 0
                && !isDisabled(node);
            }
            if (!ok) return false;
            rest = rest.replace(':' + pname, '');
          }
          var tagM = rest.match(/^([a-zA-Z][\w-]*|\*)/);
          if (tagM) {
            if (tagM[1] !== '*' && node.tag !== tagM[1].toLowerCase()) return false;
            rest = rest.slice(tagM[0].length);
          }
          var tokenRe = /([#.])([\w-]+)|\[([\w:-]+)(?:([*^$~|]?=)("[^"]*"|'[^']*'|[^\]]+))?\]/g;
          var t, consumed = '';
          while ((t = tokenRe.exec(rest)) !== null) {
            consumed += t[0];
            if (t[1] === '#') { if (node.attrs.id !== t[2]) return false; }
            else if (t[1] === '.') {
              var cls = (node.attrs.class || '').split(/\s+/);
              if (cls.indexOf(t[2]) < 0) return false;
            } else if (t[3]) {
              var v = node.attrs[t[3].toLowerCase()];
              if (v === undefined) return false;
              if (t[4]) {
                var want = (t[5] || '').trim()
                  .replace(/^['"]|['"]$/g, '');
                if (t[4] === '=' && v !== want) return false;
                if (t[4] === '*=' && v.indexOf(want) < 0) return false;
                if (t[4] === '^=' && v.indexOf(want) !== 0) return false;
                if (t[4] === '$=' && v.slice(-want.length) !== want) return false;
                if (t[4] === '~=' && v.split(/\s+/).indexOf(want) < 0) return false;
                if (t[4] === '|=' && v !== want
                    && v.indexOf(want + '-') !== 0) return false;
              }
            }
          }
          return consumed === rest;
        }
        function descendants(node, out){
          node.children.forEach(function(c){
            if (c.tag !== '#text') { out.push(c); descendants(c, out); }
          });
          return out;
        }
        function elementSiblings(node){
          if (!node.parent) return [];
          return node.parent.children.filter(function(c){
            return c.tag !== '#text';
          });
        }
        function queryAll(roots, selector){
          var groups = splitTopLevel(String(selector), ',')
            .map(function(s){ return s.trim(); }).filter(Boolean);
          var result = [];
          groups.forEach(function(group){
            // 切组合符：> + ~ 与后代空格，括号/引号内不切
            var parts = [], combinators = [], cur = '';
            var depth = 0, quote = null, pending = ' ';
            function flush(){
              var part = cur.trim();
              if (part) {
                parts.push(part);
                combinators.push(pending);
                pending = ' ';
              }
              cur = '';
            }
            for (var i = 0; i < group.length; i++) {
              var c = group[i];
              if (quote) {
                cur += c;
                if (c === quote && group[i - 1] !== '\\') quote = null;
                continue;
              }
              if (c === '"' || c === "'") { quote = c; cur += c; continue; }
              if (c === '(' || c === '[') depth++;
              if (c === ')' || c === ']') depth--;
              if (depth === 0 && (c === '>' || c === '+' || c === '~')) {
                flush();
                pending = c;
                continue;
              }
              if (depth === 0 && /\s/.test(c)) {
                var before = cur;
                flush();
                if (before.trim() && pending === ' ') pending = ' ';
                continue;
              }
              cur += c;
            }
            flush();
            var current = roots;
            parts.forEach(function(part, idx){
              // 集合伪类 :first/:last/:eq/:gt/:lt/:even/:odd
              // 在本段结果集上过滤，不进 matchSimple
              var setOps = [];
              ['eq', 'gt', 'lt'].forEach(function(nm){
                var ex;
                while ((ex = extractPseudo(part, nm))) {
                  setOps.push([nm, parseInt(ex.arg, 10)]);
                  part = ex.rest || '*';
                }
              });
              ['first', 'last', 'even', 'odd'].forEach(function(nm){
                if (part.indexOf(':' + nm) >= 0
                    && part.indexOf(':' + nm + '-') < 0) {
                  setOps.push([nm, 0]);
                  part = part.replace(':' + nm, '') || '*';
                }
              });
              var comb = combinators[idx];
              var next = [];
              current.forEach(function(base){
                var pool;
                if (comb === '>') {
                  pool = base.children.filter(function(c){
                    return c.tag !== '#text';
                  });
                } else if (comb === '+' || comb === '~') {
                  var sibs = elementSiblings(base);
                  var at = sibs.indexOf(base);
                  pool = at < 0 ? []
                    : (comb === '+' ? sibs.slice(at + 1, at + 2)
                                    : sibs.slice(at + 1));
                } else {
                  pool = descendants(base, []);
                }
                pool.forEach(function(n){
                  if (matchSimple(n, part) && next.indexOf(n) < 0) {
                    next.push(n);
                  }
                });
              });
              setOps.forEach(function(op){
                if (op[0] === 'first') next = next.slice(0, 1);
                else if (op[0] === 'last') next = next.slice(-1);
                else if (op[0] === 'even') {
                  next = next.filter(function(_, i){ return i % 2 === 0; });
                } else if (op[0] === 'odd') {
                  next = next.filter(function(_, i){ return i % 2 === 1; });
                } else if (op[0] === 'eq') {
                  var at = op[1] < 0 ? next.length + op[1] : op[1];
                  next = (at >= 0 && at < next.length) ? [next[at]] : [];
                } else if (op[0] === 'gt') {
                  next = next.filter(function(_, i){ return i > op[1]; });
                } else if (op[0] === 'lt') {
                  next = next.filter(function(_, i){ return i < op[1]; });
                }
              });
              current = next;
            });
            current.forEach(function(n){
              if (result.indexOf(n) < 0) result.push(n);
            });
          });
          // 逗号组结果按文档序（Cheerio 口径）
          result.sort(function(a, b){
            return (a._order || 0) - (b._order || 0);
          });
          return result;
        }
        // 表单值语义对照 cheerio（cheeriojs/cheerio
        // src/api/attributes.ts val/prop、src/api/forms.ts
        // serialize/serializeArray，监工二轮片②-7/9）：
        // checkbox/radio 无 value 回 'on'、option 无 value 用
        // 文本（空白折叠）、select multiple 回数组、serialize
        // 只收成功控件（有名/未 disabled/非 submit 等）且
        // 空格 +、换行 CRLF。解析层隐含闭合对照 htmlparser2
        // （fb55/htmlparser2 openImpliesClose）。
        function optionValue(opt){
          if (opt.attrs.value !== undefined) return opt.attrs.value;
          return textOf(opt).replace(/[ \t\n\f\r]+/g, ' ')
            .replace(/^ | $/g, '');
        }
        function selectOptions(sel){
          var out = [];
          (function walk(n){
            n.children.forEach(function(c){
              if (c.tag === 'option') out.push(c);
              else if (c.tag !== '#text') walk(c);
            });
          })(sel);
          return out;
        }
        // 成功控件 disabled 祖先判定（监工片②三轮 F5，
        // 浏览器/Cheerio 语义）：自身 disabled、option 在
        // disabled optgroup 内、控件在 disabled fieldset
        // 内（该 fieldset 首个 legend 子元素后代除外）
        function isDisabled(n){
          if (n.attrs.disabled !== undefined) return true;
          var cur = n.parent;
          while (cur && cur.tag !== '#root') {
            if (cur.tag === 'optgroup' && n.tag === 'option'
                && cur.attrs.disabled !== undefined) {
              return true;
            }
            if (cur.tag === 'fieldset'
                && cur.attrs.disabled !== undefined) {
              var legend = null;
              for (var i = 0; i < cur.children.length; i++) {
                if (cur.children[i].tag === 'legend') {
                  legend = cur.children[i];
                  break;
                }
              }
              var inLegend = false;
              if (legend) {
                var up = n;
                while (up) {
                  if (up === legend) { inLegend = true; break; }
                  up = up.parent;
                }
              }
              if (!inLegend) return true;
            }
            cur = cur.parent;
          }
          return false;
        }
        function controlValue(n){
          if (n.tag === 'textarea') return textOf(n);
          // option 本身 val()：无 value 属性用折叠文本（F5，
          // 旧版落通用分支回空串）
          if (n.tag === 'option') return optionValue(n);
          if (n.tag === 'select') {
            var opts = selectOptions(n);
            var picked = opts.filter(function(o){
              return o.attrs.selected !== undefined;
            });
            if (n.attrs.multiple !== undefined) {
              return picked.map(optionValue);
            }
            // 单选 val 认选中项本身（disabled selected
            // placeholder 的 value 照回，不跳到下一项
            // 误报）；多个 selected 属性浏览器认最后一个
            if (picked.length) {
              return optionValue(picked[picked.length - 1]);
            }
            var first = opts.filter(function(o){
              return !isDisabled(o);
            })[0] || opts[0];
            return first ? optionValue(first) : null;
          }
          if (n.tag === 'input') {
            var t = String(n.attrs.type || 'text').toLowerCase();
            if ((t === 'checkbox' || t === 'radio')
                && n.attrs.value === undefined) return 'on';
          }
          return n.attrs.value !== undefined ? n.attrs.value : '';
        }
        function setControlValue(n, value){
          if (n.tag === 'textarea') {
            n.children = [{tag: '#text', text: String(value),
                           attrs: {}, children: [], parent: n}];
            delete n.attrs.value;
            return;
          }
          if (n.tag === 'select') {
            var wanted = (Array.isArray(value) ? value : [value])
              .map(function(v){ return String(v); });
            selectOptions(n).forEach(function(o){
              if (wanted.indexOf(optionValue(o)) >= 0) {
                o.attrs.selected = '';
              } else {
                delete o.attrs.selected;
              }
            });
            return;
          }
          if (n.tag === 'input') {
            var t = String(n.attrs.type || 'text').toLowerCase();
            if (t === 'checkbox' || t === 'radio') {
              // jQuery val(array) 按值勾选；val(string) 只改 value
              if (Array.isArray(value)) {
                var cur = n.attrs.value !== undefined
                  ? n.attrs.value : 'on';
                if (value.map(String).indexOf(cur) >= 0) {
                  n.attrs.checked = '';
                } else {
                  delete n.attrs.checked;
                }
                return;
              }
            }
          }
          n.attrs.value = String(value);
        }
        function wrap(nodes, root){
          var sel = function(arg){
            if (typeof arg === 'string') return wrap(queryAll([root], arg), root);
            if (Array.isArray(arg)) return wrap(arg, root);
            if (arg && arg.tag) return wrap([arg], root);
            return wrap([], root);
          };
          Object.defineProperty(sel, 'length', {value: nodes.length});
          // 索引访问与迭代（Cheerio 口径）：$('a')[0]、[...$('a')]
          nodes.forEach(function(n, i){ sel[i] = n; });
          if (typeof Symbol !== 'undefined' && Symbol.iterator) {
            sel[Symbol.iterator] = function(){
              var i = 0;
              return {next: function(){
                return i < nodes.length
                  ? {value: nodes[i++], done: false}
                  : {value: undefined, done: true};
              }};
            };
          }
          sel.find = function(s){ return wrap(queryAll(nodes, s), root); };
          sel.first = function(){ return wrap(nodes.slice(0, 1), root); };
          sel.last = function(){ return wrap(nodes.slice(-1), root); };
          sel.eq = function(i){ return wrap(i < 0 ? nodes.slice(i, i + 1 || undefined) : nodes.slice(i, i + 1), root); };
          sel.get = function(i){ return i === undefined ? nodes.slice() : nodes[i < 0 ? nodes.length + i : i]; };
          sel.toArray = function(){ return nodes.slice(); };
          sel.text = function(){ return nodes.map(function(n){ return textOf(n); }).join(''); };
          sel.ownText = function(){ return nodes.map(function(n){ return textOf(n, true); }).join(''); };
          sel.attr = function(name, value){
            if (name && typeof name === 'object') {
              Object.keys(name).forEach(function(k){
                sel.attr(k, name[k]);
              });
              return sel;
            }
            if (value === undefined) {
              return nodes.length ? nodes[0].attrs[String(name).toLowerCase()] : undefined;
            }
            // attr(name, null) 删属性（cheerio/jQuery 口径）
            nodes.forEach(function(n){
              if (value === null) {
                delete n.attrs[String(name).toLowerCase()];
              } else {
                n.attrs[String(name).toLowerCase()] = String(value);
              }
            });
            return sel;
          };
          sel.html = function(){ return nodes.length ? nodes[0].children.map(outerHtml).join('') : null; };
          sel.outerHtml = function(){ return nodes.map(outerHtml).join(''); };
          sel.children = function(s){
            var kids = [];
            nodes.forEach(function(n){ n.children.forEach(function(c){ if (c.tag !== '#text') kids.push(c); }); });
            if (s) kids = kids.filter(function(c){ return matchSimple(c, s); });
            return wrap(kids, root);
          };
          sel.parent = function(){
            var ps = [];
            nodes.forEach(function(n){ if (n.parent && n.parent.tag !== '#root' && ps.indexOf(n.parent) < 0) ps.push(n.parent); });
            return wrap(ps, root);
          };
          sel.each = function(cb){
            for (var i = 0; i < nodes.length; i++) {
              if (cb.call(nodes[i], i, nodes[i]) === false) break;
            }
            return sel;
          };
          sel.map = function(cb){
            var out = [];
            nodes.forEach(function(n, i){
              var v = cb.call(n, i, n);
              if (v !== null && v !== undefined) out.push(v);
            });
            return {
              get: function(i){
                return i === undefined ? out.slice()
                  : out[i < 0 ? out.length + i : i];
              },
              toArray: function(){ return out.slice(); },
              length: out.length
            };
          };
          // Cheerio 常用补齐（F6）：仍是子集，完整 jQuery/Cheerio
          // 语义（事件/动画/表单序列化等）不在沙箱内，缺口见报告
          sel.filter = function(arg){
            var kept = nodes.filter(function(n, i){
              return typeof arg === 'function'
                ? !!arg.call(n, i, n) : matchSimple(n, String(arg));
            });
            return wrap(kept, root);
          };
          sel.not = function(arg){
            var kept = nodes.filter(function(n, i){
              return typeof arg === 'function'
                ? !arg.call(n, i, n) : !matchSimple(n, String(arg));
            });
            return wrap(kept, root);
          };
          sel.is = function(arg){
            return nodes.some(function(n, i){
              return typeof arg === 'function'
                ? !!arg.call(n, i, n) : matchSimple(n, String(arg));
            });
          };
          sel.hasClass = function(cls){
            return nodes.some(function(n){
              return (n.attrs.class || '').split(/\s+/).indexOf(cls) >= 0;
            });
          };
          sel.addClass = function(cls){
            nodes.forEach(function(n){
              var list = (n.attrs.class || '').split(/\s+/).filter(Boolean);
              String(cls).split(/\s+/).forEach(function(c){
                if (c && list.indexOf(c) < 0) list.push(c);
              });
              n.attrs.class = list.join(' ');
            });
            return sel;
          };
          sel.removeClass = function(cls){
            nodes.forEach(function(n){
              if (cls === undefined) { n.attrs.class = ''; return; }
              var drop = String(cls).split(/\s+/);
              n.attrs.class = (n.attrs.class || '').split(/\s+/)
                .filter(function(c){ return c && drop.indexOf(c) < 0; })
                .join(' ');
            });
            return sel;
          };
          sel.removeAttr = function(name){
            nodes.forEach(function(n){
              delete n.attrs[String(name).toLowerCase()];
            });
            return sel;
          };
          sel.val = function(value){
            if (value === undefined) {
              if (!nodes.length) return undefined;
              return controlValue(nodes[0]);
            }
            nodes.forEach(function(n){ setControlValue(n, value); });
            return sel;
          };
          // serializeArray/serialize（cheerio forms.ts）：
          // form 取后代控件、控件集合取自身；成功控件=
          // 有 name、未 disabled、input/select/textarea/keygen，
          // 排除 submit/button/image/reset/file，checkbox/radio
          // 只收 checked，multiple 逐选中项重复键
          sel.serializeArray = function(){
            var controls = [];
            nodes.forEach(function(n){
              if (n.tag === 'form') {
                (function walk(x){
                  x.children.forEach(function(c){
                    if (['input','select','textarea','keygen']
                        .indexOf(c.tag) >= 0) controls.push(c);
                    if (c.tag !== '#text') walk(c);
                  });
                })(n);
              } else if (['input','select','textarea','keygen']
                         .indexOf(n.tag) >= 0) {
                controls.push(n);
              }
            });
            var out = [];
            controls.forEach(function(n){
              var name = n.attrs.name;
              // 祖先 disabled（fieldset/optgroup）同样不是
              // 成功控件（F5），不只查自身属性
              if (!name || isDisabled(n)) return;
              if (n.tag === 'input') {
                var t = String(n.attrs.type || 'text').toLowerCase();
                if (['submit','button','image','reset','file']
                    .indexOf(t) >= 0) return;
                if ((t === 'checkbox' || t === 'radio')
                    && n.attrs.checked === undefined) return;
              }
              var values;
              if (n.tag === 'select') {
                // 提交语义与 val 分开（F5）：只提交选中且
                // 未 disabled 的 option；disabled selected
                // placeholder 在场时整项省略，不回退提交
                // 下一个可用项；无选中才默认首个可用项
                var opts = selectOptions(n);
                var picked = opts.filter(function(o){
                  return o.attrs.selected !== undefined;
                });
                if (n.attrs.multiple !== undefined) {
                  values = picked.filter(function(o){
                    return !isDisabled(o);
                  }).map(optionValue);
                } else if (picked.length) {
                  var chosen = picked[picked.length - 1];
                  values = isDisabled(chosen)
                    ? [] : [optionValue(chosen)];
                } else {
                  var firstOk = opts.filter(function(o){
                    return !isDisabled(o);
                  })[0];
                  values = firstOk
                    ? [optionValue(firstOk)] : [];
                }
              } else {
                var v = controlValue(n);
                values = Array.isArray(v) ? v : [v];
              }
              values.forEach(function(one){
                out.push({name: name,
                          value: String(one === null ? '' : one)
                            .replace(/\r?\n/g, '\r\n')});
              });
            });
            return out;
          };
          sel.serialize = function(){
            return sel.serializeArray().map(function(pair){
              // name 与 value 同编码（F5）：空格都转 +
              return encodeURIComponent(pair.name)
                       .replace(/%20/g, '+') + '='
                + encodeURIComponent(pair.value)
                    .replace(/%20/g, '+');
            }).join('&');
          };
          var BOOL_PROPS = {checked: 'checked', selected: 'selected',
            disabled: 'disabled', multiple: 'multiple',
            readOnly: 'readonly', required: 'required',
            hidden: 'hidden', autofocus: 'autofocus'};
          sel.prop = function(name, value){
            if (value === undefined) {
              if (!nodes.length) return undefined;
              var n0 = nodes[0];
              if (name === 'tagName') return n0.tag.toUpperCase();
              if (name === 'textContent') return textOf(n0);
              if (name === 'innerHTML') {
                return n0.children.map(outerHtml).join('');
              }
              if (name === 'outerHTML') return outerHtml(n0);
              if (name === 'className') return n0.attrs.class || '';
              if (name === 'id') return n0.attrs.id || '';
              if (name === 'value') return controlValue(n0);
              // 布尔 prop 回真 bool，不回属性字符串/undefined；
              // disabled 认祖先判定（F5，fieldset/optgroup）
              if (name === 'disabled') return isDisabled(n0);
              if (BOOL_PROPS[name]) {
                return n0.attrs[BOOL_PROPS[name]] !== undefined;
              }
              return n0.attrs[String(name).toLowerCase()];
            }
            nodes.forEach(function(n){
              if (BOOL_PROPS[name]) {
                if (value) n.attrs[BOOL_PROPS[name]] = '';
                else delete n.attrs[BOOL_PROPS[name]];
              } else if (name === 'value') {
                setControlValue(n, value);
              } else if (name === 'className') {
                n.attrs.class = String(value);
              } else if (value === null) {
                delete n.attrs[String(name).toLowerCase()];
              } else {
                n.attrs[String(name).toLowerCase()] = String(value);
              }
            });
            return sel;
          };
          sel.data = function(name, value){
            function dataKey(nm){
              return 'data-' + String(nm).replace(
                /([A-Z])/g, function(_, c){
                  return '-' + c.toLowerCase();
                });
            }
            if (name === undefined) {
              var all = {};
              if (nodes.length) {
                Object.keys(nodes[0].attrs).forEach(function(k){
                  if (k.indexOf('data-') === 0) {
                    var camel = k.slice(5).replace(
                      /-([a-z])/g, function(_, c){
                        return c.toUpperCase();
                      });
                    all[camel] = nodes[0].attrs[k];
                  }
                });
              }
              return all;
            }
            if (value === undefined) {
              return nodes.length
                ? nodes[0].attrs[dataKey(name)] : undefined;
            }
            nodes.forEach(function(n){
              n.attrs[dataKey(name)] = String(value);
            });
            return sel;
          };
          sel.slice = function(a, b){ return wrap(nodes.slice(a, b), root); };
          sel.next = function(s){
            var out = [];
            nodes.forEach(function(n){
              if (!n.parent) return;
              var sibs = n.parent.children
                .filter(function(c){ return c.tag !== '#text'; });
              var nx = sibs[sibs.indexOf(n) + 1];
              if (nx && (!s || matchSimple(nx, s)) && out.indexOf(nx) < 0) {
                out.push(nx);
              }
            });
            return wrap(out, root);
          };
          sel.prev = function(s){
            var out = [];
            nodes.forEach(function(n){
              if (!n.parent) return;
              var sibs = n.parent.children
                .filter(function(c){ return c.tag !== '#text'; });
              var pv = sibs[sibs.indexOf(n) - 1];
              if (pv && (!s || matchSimple(pv, s)) && out.indexOf(pv) < 0) {
                out.push(pv);
              }
            });
            return wrap(out, root);
          };
          sel.siblings = function(s){
            var out = [];
            nodes.forEach(function(n){
              if (!n.parent) return;
              n.parent.children.forEach(function(c){
                if (c.tag !== '#text' && c !== n
                    && (!s || matchSimple(c, s)) && out.indexOf(c) < 0) {
                  out.push(c);
                }
              });
            });
            return wrap(out, root);
          };
          sel.closest = function(s){
            var out = [];
            nodes.forEach(function(n){
              var cur = n;
              while (cur && cur.tag !== '#root') {
                if (matchSimple(cur, s)) {
                  if (out.indexOf(cur) < 0) out.push(cur);
                  break;
                }
                cur = cur.parent;
              }
            });
            return wrap(out, root);
          };
          sel.parents = function(s){
            var out = [];
            nodes.forEach(function(n){
              var cur = n.parent;
              while (cur && cur.tag !== '#root') {
                if ((!s || matchSimple(cur, s)) && out.indexOf(cur) < 0) {
                  out.push(cur);
                }
                cur = cur.parent;
              }
            });
            return wrap(out, root);
          };
          sel.contents = function(){
            var out = [];
            nodes.forEach(function(n){
              n.children.forEach(function(c){ out.push(c); });
            });
            return wrap(out, root);
          };
          sel.root = function(){ return wrap([root], root); };
          return sel;
        }
        return {
          load: function(htmlText, opts){
            if (typeof htmlText !== 'string') {
              throw new Error('Widget.html.load 需要 HTML 字符串');
            }
            var root = parse(htmlText);
            var $ = wrap([root], root);
            $.root = function(){ return wrap([root], root); };
            $.html = function(){ return outerHtml(root); };
            return $;
          }
        };
      })();
      globalThis.$xml = {
        parse: function(str){
          var $ = globalThis.$html.load(String(str || ''));
          function convert(node){
            var kids = node.children.filter(function(c){ return c.tag !== '#text'; });
            var text = node.children.filter(function(c){ return c.tag === '#text'; })
              .map(function(c){ return c.text; }).join('').trim();
            return {name: node.tag, attributes: node.attrs, text: text, children: kids.map(convert)};
          }
          var roots = $.root().children().get();
          return roots.length ? convert(roots[0]) : {name:'', attributes:{}, text:'', children:[]};
        }
      };
      // Widget.*（Rex 运行时契约 1.2.0）：与 $http/$storage 并存，
      // 语义按 Rex skill 定死，不改 Hamo 桥行为。
      function syncCall(name, payload){
        var out = null, err = null;
        __native(name, JSON.stringify(payload || {}), function(e, r){ err = e; out = r; });
        if (err) throw new Error(String(err));
        return out ? JSON.parse(out) : null;
      }
      var HTTP_TEXT = {400:'bad request',401:'unauthorized',403:'forbidden',
        404:'not found',405:'method not allowed',408:'request timeout',
        429:'too many requests',500:'internal server error',
        502:'bad gateway',503:'service unavailable',504:'gateway timeout'};
      function widgetHttp(o, isRequest){
        o = normalizeHttp(o || {});
        if (!o.url || typeof o.url !== 'string') {
          throw new Error('Widget.http 缺 url');
        }
        var method = String(o.method || 'GET').toUpperCase();
        var payload = {url: o.url, method: method,
                       headers: o.headers || {}};
        // timeout/decodable 只有 request 可设，快捷方法忽略；
        // timeout 秒、默认 20、范围 3-40：timeout=0 按规格
        // clamp 到 3（不是回落默认 20），非数字可读抛错
        var timeoutSec = 20;
        if (isRequest && o.timeout !== undefined && o.timeout !== null) {
          var tnum = Number(o.timeout);
          if (!isFinite(tnum)) {
            throw new Error('Widget.http timeout 必须是数字（秒，范围 3-40）');
          }
          timeoutSec = Math.min(Math.max(tnum, 3), 40);
        }
        payload.timeout = timeoutSec * 1000;
        // base64Data(Rex二进制无损通道,海角/SOOP/密钥取数依赖):
        // 快捷方法同样认(get/post带此选项的模块实存),原生回
        // dataBase64,下方映射回data=base64串;与decodable:false
        // 同给时base64优先(文本解码会毁二进制)
        var wantBase64 = o.base64Data === true || o.base64Data === 1;
        payload.responseType = wantBase64 ? 'base64'
          : ((isRequest && o.decodable === false) ? 'text' : 'auto');
        if (o.allow_redirects === false || o.allowRedirects === false) {
          payload.allowRedirects = false;
        }
        // post/put 无体 params 表单提交；有体 params 上网址、体原样
        // （对象由原生 JSON 发送）。请求体认 body 也认 data
        // （axios/Hamo 形态，监工 F6），body 优先
        var reqBody = (o.body !== undefined && o.body !== null)
          ? o.body : o.data;
        if (o.dataPairs) {
          // URLSearchParams body 已转表单对，params 仍上网址
          payload.dataPairs = o.dataPairs;
          if (o.params) payload.params = o.params;
          if (o.paramsPairs) payload.paramsPairs = o.paramsPairs;
        } else if (reqBody !== undefined && reqBody !== null) {
          payload.data = reqBody;
          if (o.params) payload.params = o.params;
          if (o.paramsPairs) payload.paramsPairs = o.paramsPairs;
        } else if ((method === 'POST' || method === 'PUT')
                   && o.paramsPairs) {
          payload.dataPairs = o.paramsPairs;
          var hasCT2 = Object.keys(payload.headers).some(function(k){
            return k.toLowerCase() === 'content-type'; });
          if (!hasCT2) payload.headers['Content-Type'] =
            'application/x-www-form-urlencoded';
        } else if ((method === 'POST' || method === 'PUT') && o.params) {
          payload.data = o.params;
          var hasCT = Object.keys(payload.headers).some(function(k){
            return k.toLowerCase() === 'content-type'; });
          if (!hasCT) payload.headers['Content-Type'] =
            'application/x-www-form-urlencoded';
        } else if (o.params || o.paramsPairs) {
          if (o.params) payload.params = o.params;
          if (o.paramsPairs) payload.paramsPairs = o.paramsPairs;
        }
        return call('http', payload).then(function(r){
          var status = r ? r.status : 0;
          // 非 2xx 抛异常、拿不到响应体（Rex 定死语义）
          if (status < 200 || status > 299) {
            throw new Error('HTTP ' + status +
              (HTTP_TEXT[status] ? ': ' + HTTP_TEXT[status] : ''));
          }
          return {data: wantBase64
                    ? (r.dataBase64 !== undefined && r.dataBase64 !== null
                       ? r.dataBase64 : r.data)
                    : r.data,
                  statusCode: status, headers: r.headers || {}};
        });
      }
      function widgetShortcut(method){
        return function(url, a, b){
          var o = {};
          if (method === 'POST' || method === 'PUT') {
            o = b || {};
            if (a !== undefined && a !== null && typeof a === 'object'
                && !isURLSearchParams(a) && !isFormData(a)
                && (a.params !== undefined || a.headers !== undefined
                    || a.body !== undefined) && b === undefined) {
              o = a;
            } else if (a !== undefined) {
              o.body = a;
            }
          } else {
            o = a || {};
          }
          o.url = url; o.method = method;
          return widgetHttp(o, false);
        };
      }
      globalThis.Widget = {
        http: {
          request: function(o){ return widgetHttp(o, true); },
          get: widgetShortcut('GET'),
          post: widgetShortcut('POST'),
          put: widgetShortcut('PUT'),
          delete: widgetShortcut('DELETE')
        },
        // Rex 旧式写法别名（1.2.2 四件）：只写
        // Widget.callAsync("request", opts) 的模块旧版直接
        // TypeError 整挂；别名到 widgetHttp request 语义
        // （含 base64Data 二进制通道）。未知 name 可读抛错。
        callAsync: function(name, opts){
          if (name !== 'request') {
            throw new Error('Widget.callAsync 不支持: ' + String(name));
          }
          return widgetHttp(opts, true);
        },
        tmdb: {
          // 直返响应体（body.results），key 只在宿主；
          // params 同 normalizeHttp 单源校验（F6），
          // URLSearchParams/FormData 展开重复键为数组
          get: function(path, opts){
            var raw = (opts && opts.params) || {};
            var params;
            if (isURLSearchParams(raw) || isFormData(raw)) {
              params = {};
              paramsPairsChecked(raw, 'params')
                .forEach(function(pair){
                  if (params[pair[0]] === undefined) {
                    params[pair[0]] = pair[1];
                  } else if (Array.isArray(params[pair[0]])) {
                    params[pair[0]].push(pair[1]);
                  } else {
                    params[pair[0]] =
                      [params[pair[0]], pair[1]];
                  }
                });
            } else if (isPlainObject(raw)) {
              checkScalarParams(raw, 'params');
              params = raw;
            } else {
              throw new Error(
                'params 必须是对象/URLSearchParams/FormData');
            }
            return call('tmdbGet', {path: String(path || ''),
                                    params: params});
          }
        },
        html: globalThis.$html,
        // storage 同步、按模块隔离（对齐 $storage 同一存储）
        storage: {
          get: function(key){
            if (key === undefined || key === null || String(key) === '') {
              throw new Error('Widget.storage.get 缺 key');
            }
            var r = syncCall('storageGet', {key: String(key)});
            return r ? r.value : null;
          },
          set: function(key, value){
            if (key === undefined || key === null || String(key) === '') {
              throw new Error('Widget.storage.set 缺 key');
            }
            syncCall('storageSet', {key: String(key), value: value});
          },
          remove: function(key){
            if (key === undefined || key === null || String(key) === '') {
              throw new Error('Widget.storage.remove 缺 key');
            }
            syncCall('storageDelete', {key: String(key)});
          },
          keys: function(){
            var r = syncCall('storageKeys', {});
            return (r && r.keys) || [];
          },
          clear: function(){ syncCall('storageClear', {}); }
        },
        // sharedCache 跨模块命名空间、无自动过期
        sharedCache: {
          get: function(ns, key){
            if (!ns || key === undefined || key === null || String(key) === '') {
              throw new Error('Widget.sharedCache.get 缺命名空间或 key');
            }
            var r = syncCall('sharedCacheGet',
                             {ns: String(ns), key: String(key)});
            return r ? r.value : null;
          },
          set: function(ns, key, value){
            if (!ns || key === undefined || key === null || String(key) === '') {
              throw new Error('Widget.sharedCache.set 缺命名空间或 key');
            }
            syncCall('sharedCacheSet',
                     {ns: String(ns), key: String(key), value: value});
          },
          remove: function(ns, key){
            if (!ns || key === undefined || key === null || String(key) === '') {
              throw new Error('Widget.sharedCache.remove 缺命名空间或 key');
            }
            syncCall('sharedCacheRemove',
                     {ns: String(ns), key: String(key)});
          },
          keys: function(ns){
            if (!ns) throw new Error('Widget.sharedCache.keys 缺命名空间');
            var r = syncCall('sharedCacheKeys', {ns: String(ns)});
            return (r && r.keys) || [];
          },
          clear: function(ns){
            if (!ns) throw new Error('Widget.sharedCache.clear 缺命名空间');
            syncCall('sharedCacheClear', {ns: String(ns)});
          }
        },
        // 仅全局动作/网页回调上下文可用（原生门禁），其余可读抛错
        openWebView: function(opts){
          return call('openWebView', opts || {});
        },
        alert: function(opts){
          if (typeof opts === 'string') opts = {message: opts};
          return call('alert', opts || {});
        },
        // i18n 词典查找链（F6）：完整语言代码 → 文字体系
        // （zh-TW→zh-Hant、zh-CN→zh-Hans）→ 基础语言 → 原文；
        // 词典认 WidgetMetadata.i18n / hawk.i18n，大小写与
        // _/- 不敏感。无词典/无译文回原文（Rex 查找链末档）。
        i18n: function(s){
          // 双形态按 locale 逐键合并（监工片②三轮 F8，
          // 同 meta mergedI18n 口径）：Rex 优先、hawk 次之、
          // hawk.meta 补缺；旧版 Rex||hawk 整表二选一，
          // Rex 表缺的键/locale 拿不到 hawk 译文。
          // locale 先规范化再合并（zh_CN 与 zh-CN 同表）
          function norm(x){ return String(x).toLowerCase().replace(/_/g, '-'); }
          var sources = [
            globalThis.hawk && globalThis.hawk.meta
              && globalThis.hawk.meta.i18n,
            globalThis.hawk && globalThis.hawk.i18n,
            globalThis.WidgetMetadata
              && globalThis.WidgetMetadata.i18n];
          var byNorm = {};
          var sawDict = false;
          sources.forEach(function(dict){
            if (!dict || typeof dict !== 'object'
                || Array.isArray(dict)) return;
            sawDict = true;
            Object.keys(dict).forEach(function(loc){
              var table = dict[loc];
              if (!table || typeof table !== 'object'
                  || Array.isArray(table)) return;
              var merged = byNorm[norm(loc)] || {};
              Object.keys(table).forEach(function(k){
                if (typeof table[k] === 'string') {
                  merged[k] = table[k];
                }
              });
              byNorm[norm(loc)] = merged;
            });
          });
          if (!sawDict) return s;
          var locale = String(globalThis.__merlinLocale || 'zh-CN');
          var full = norm(locale);
          var parts = full.split('-');
          var chain = [full];
          if (parts[0] === 'zh') {
            var script = null;
            var region = null;
            parts.slice(1).forEach(function(part){
              if (part === 'hant' || part === 'hans') {
                script = part;
              } else if (!region && /^[a-z]{2}$/.test(part)) {
                region = part;
              }
            });
            if (!script && region) {
              if (['tw','hk','mo'].indexOf(region) >= 0) {
                script = 'hant';
              } else if (['cn','sg'].indexOf(region) >= 0) {
                script = 'hans';
              }
            }
            if (script) chain.push('zh-' + script);
            if (region && full !== 'zh-' + region) {
              chain.push('zh-' + region);
            }
          }
          if (parts.length > 1) chain.push(parts[0]);
          chain = chain.filter(function(loc, idx){
            return chain.indexOf(loc) === idx;
          });
          for (var i = 0; i < chain.length; i++) {
            var table = byNorm[chain[i]];
            if (table && typeof table === 'object'
                && typeof table[s] === 'string') return table[s];
          }
          return s;
        }
      };
      globalThis.$app = {
        openURL: function(url){ return call('openURL', {url: String(url || '')}); },
        toast: function(msg){ return call('toast', {msg: String(msg || '')}); },
        alert: function(msg){ return call('toast', {msg: String(msg || '')}); },
        confirm: function(){ return Promise.resolve(false); },
        prompt: function(){ return Promise.resolve(null); }
      };
    })();
    """#
}

// MARK: - KV 存储
final class KVStore {
    static let shared = KVStore()
    private let defaults = UserDefaults.standard
    // P1-宿6：键中模块段转义（. 与 % 编码），id=x 的 clear 前缀不再命中
    // id=x.cache.y 的键。旧格式键只读兜底、写入/删除时顺带清理（过渡期）
    private func escaped(_ module: String) -> String {
        module.replacingOccurrences(of: "%", with: "%25")
              .replacingOccurrences(of: ".", with: "%2E")
    }
    private func key(_ module: String, _ kind: String, _ k: String) -> String {
        "kv.\(escaped(module)).\(kind).\(k)"
    }
    private func legacyKey(_ module: String, _ kind: String, _ k: String) -> String {
        "kv.\(module).\(kind).\(k)"
    }

    func cacheGet(_ module: String, _ k: String) -> Any? {
        // 新键过期/损坏只删新键，再试旧格式键，不连坐删旧值
        for fullKey in [key(module, "cache", k),
                        legacyKey(module, "cache", k)] {
            guard let raw = defaults.dictionary(forKey: fullKey)
            else { continue }
            guard let exp = raw["exp"] as? Double,
                  exp > Date().timeIntervalSince1970,
                  let json = raw["json"] as? String,
                  let obj = try? JSONSerialization.jsonObject(
                    with: Data(json.utf8),
                    options: [.fragmentsAllowed])
            else {
                defaults.removeObject(forKey: fullKey)
                continue
            }
            return obj
        }
        return nil
    }
    /// 返回 false = 值不可 JSON 序列化、未写入（调用方须回错误，不静默丢写）；nil/NSNull/ttl<=0 为删除语义，算成功
    @discardableResult
    func cacheSet(_ module: String, _ k: String, _ value: Any?, ttl: Double) -> Bool {
        if ttl <= 0 || value == nil || value is NSNull { cacheDelete(module, k); return true }
        guard let value,
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return false }
        defaults.set(["exp": Date().timeIntervalSince1970 + ttl, "json": json],
                     forKey: key(module, "cache", k))
        defaults.removeObject(forKey: legacyKey(module, "cache", k))
        return true
    }
    func cacheDelete(_ module: String, _ k: String) {
        defaults.removeObject(forKey: key(module, "cache", k))
        defaults.removeObject(forKey: legacyKey(module, "cache", k))
    }
    func cacheClear(_ module: String) {
        clearPrefix("kv.\(escaped(module)).cache.")
        clearPrefix("kv.\(module).cache.")   // 旧格式过渡清理（旧键本身有歧义，见上）
    }
    func storageGet(_ module: String, _ k: String) -> Any? {
        // storage 可能存 token：走 Keychain（get 自动迁移旧
        // UserDefaults 明文并删键）；新键 JSON 损坏时再试旧
        // 格式键，不拿坏值遮蔽旧值（片②二轮）
        var obj: Any?
        for fullKey in [key(module, "storage", k),
                        legacyKey(module, "storage", k)] {
            guard let json = CredentialStore.get(fullKey) else { continue }
            if let parsed = try? JSONSerialization.jsonObject(
                with: Data(json.utf8), options: [.fragmentsAllowed]) {
                obj = parsed
                break
            }
        }
        guard let obj else { return nil }
        // 旧键命中补进索引（F6）：索引建立前写入的键 keys()/clear()
        // 才认得到，不再成孤儿残留
        storageIndexAdd(module, k)
        return obj
    }
    /// 返回 false = 值不可 JSON 序列化、未写入；nil/NSNull 为删除语义，算成功
    @discardableResult
    func storageSet(_ module: String, _ k: String, _ value: Any?) -> Bool {
        if value == nil || value is NSNull { storageDelete(module, k); return true }
        guard let value,
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return false }
        let ok = CredentialStore.set(key(module, "storage", k), json)
        if !ok {
            NSLog("[KVStore] storage keychain write failed module=%@", module)
            // 写失败保留旧格式值不删（删了就真丢 token），
            // 调用方拿 false 抛错，下次写成功再清理
            return false
        }
        // 旧格式同键清理：Keychain 旧键 + UD 明文旧键都删，
        // 防 clear/get 读到旧值复活
        CredentialStore.delete(legacyKey(module, "storage", k))
        defaults.removeObject(forKey: legacyKey(module, "storage", k))
        storageIndexAdd(module, k)
        return ok
    }
    func storageDelete(_ module: String, _ k: String) {
        CredentialStore.delete(key(module, "storage", k))
        CredentialStore.delete(legacyKey(module, "storage", k))
        defaults.removeObject(forKey: key(module, "storage", k))
        defaults.removeObject(forKey: legacyKey(module, "storage", k))
        storageIndexRemove(module, k)
    }
    func storageClear(_ module: String) {
        // 值在 Keychain：索引 + UD 旧明文扫描出的键逐个删新旧
        // 两格式（旧版只清 UD 前缀，Keychain/旧键残留 clear 后
        // get 仍读得到——F6 旧键清理）
        for k in storageKeys(module) {
            CredentialStore.delete(key(module, "storage", k))
            CredentialStore.delete(legacyKey(module, "storage", k))
        }
        defaults.removeObject(forKey: storageIndexKey(module))
        defaults.removeObject(
            forKey: legacyStorageIndexKey(module))
        clearPrefix("kv.\(escaped(module)).storage.")
        clearPrefix("kv.\(module).storage.")
    }
    // Widget.storage.keys()：Keychain 不可枚举，维护键索引
    // （只存键名不存值，值仍走 Keychain）；keys 合并索引与 UD
    // 旧明文键扫描（索引建立前的旧键也报，F6）。Keychain 里
    // 无索引无 UD 痕迹的极旧键不可枚举，靠 get 命中补索引。
    private func storageIndexKey(_ module: String) -> String {
        "kv.\(escaped(module)).storageIndex"
    }
    private func legacyStorageIndexKey(_ module: String) -> String {
        "kv.\(module).storageIndex"
    }
    /// 索引合并新旧两格式（监工片②三轮 F3）：旧版索引写在
    /// 未转义键 kv.<module>.storageIndex，带点 moduleId 的
    /// Keychain 键只登记在旧索引里；只读转义索引时
    /// keys()/clear()/purge 枚举不到，删模块后 Keychain
    /// 残留。枚举前合并去重（转义索引在前保序）。
    private func storageIndexRaw(_ module: String) -> [String] {
        var keys = defaults.stringArray(
            forKey: storageIndexKey(module)) ?? []
        var seen = Set(keys)
        for k in defaults.stringArray(
            forKey: legacyStorageIndexKey(module)) ?? []
        where seen.insert(k).inserted {
            keys.append(k)
        }
        return keys
    }
    func storageKeys(_ module: String) -> [String] {
        var keys = storageIndexRaw(module)
        var seen = Set(keys)
        for prefix in ["kv.\(escaped(module)).storage.",
                       "kv.\(module).storage."] {
            for full in defaults.dictionaryRepresentation().keys
            where full.hasPrefix(prefix) {
                let k = String(full.dropFirst(prefix.count))
                if !k.isEmpty, seen.insert(k).inserted { keys.append(k) }
            }
        }
        return keys
    }
    private func storageIndexAdd(_ module: String, _ k: String) {
        // 写合并后的全集回转义索引并删旧索引（F3 迁移）：
        // 只追加新键会把旧索引独有的键留在旧键里继续漏枚举
        var keys = storageIndexRaw(module)
        if !keys.contains(k) { keys.append(k) }
        defaults.set(keys, forKey: storageIndexKey(module))
        defaults.removeObject(
            forKey: legacyStorageIndexKey(module))
    }
    private func storageIndexRemove(_ module: String, _ k: String) {
        var keys = storageIndexRaw(module)
        keys.removeAll { $0 == k }
        defaults.set(keys, forKey: storageIndexKey(module))
        defaults.removeObject(
            forKey: legacyStorageIndexKey(module))
    }
    /// 声明式结果缓存失效：只清本模块 cache 下指定前缀，
    /// 不动模块自家 $cache 其它键
    func clearCachePrefix(_ module: String, prefix: String) {
        clearPrefix("kv.\(escaped(module)).cache.\(prefix)")
        clearPrefix("kv.\(module).cache.\(prefix)")
    }
    /// 删模块 KV 全清（片②-5）：storage（Keychain）+ cache
    func purgeModule(_ module: String) {
        storageClear(module)
        cacheClear(module)
    }
    // Widget.sharedCache：跨模块命名空间、无自动过期（手动清）。
    // 值 JSON 存 UserDefaults（非凭据语义；token 类应走 storage）。
    private func sharedKey(_ ns: String, _ k: String) -> String {
        "sharedCache.\(escaped(ns)).\(k)"
    }
    func sharedCacheGet(_ ns: String, _ k: String) -> Any? {
        guard let json = defaults.string(forKey: sharedKey(ns, k)),
              let obj = try? JSONSerialization.jsonObject(
                with: Data(json.utf8), options: [.fragmentsAllowed])
        else { return nil }
        return obj
    }
    @discardableResult
    func sharedCacheSet(_ ns: String, _ k: String, _ value: Any?) -> Bool {
        if value == nil || value is NSNull {
            sharedCacheRemove(ns, k); return true
        }
        guard let value,
              let data = try? JSONSerialization.data(
                withJSONObject: value, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return false }
        defaults.set(json, forKey: sharedKey(ns, k))
        return true
    }
    func sharedCacheRemove(_ ns: String, _ k: String) {
        defaults.removeObject(forKey: sharedKey(ns, k))
    }
    func sharedCacheKeys(_ ns: String) -> [String] {
        let prefix = "sharedCache.\(escaped(ns))."
        return defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
            .sorted()
    }
    func sharedCacheClear(_ ns: String) {
        clearPrefix("sharedCache.\(escaped(ns)).")
    }
    private func clearPrefix(_ prefix: String) {
        for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(prefix) {
            defaults.removeObject(forKey: k)
        }
    }
}

// MARK: - Crypto 桥
enum CryptoBridge {
    static func handle(_ o: [String: Any]) -> [String: Any] {
        do {
            let op = o["op"] as? String ?? ""
            let opts = o["opts"] as? [String: Any] ?? [:]
            switch op {
            case "digest":
                let alg = o["alg"] as? String ?? "md5"
                let data = try bytes(o["data"])
                let out = try digest(alg, data)
                return ["value": encode(out, opts["output"] as? String ?? "hex")]
            case "encode":
                let data = try bytes(o["data"])
                return ["value": encode(data, opts["output"] as? String ?? "hex")]
            case "random":
                let count = min(max((o["count"] as? NSNumber)?.intValue ?? 16, 1), 65536)
                var buf = [UInt8](repeating: 0, count: count)
                guard SecRandomCopyBytes(kSecRandomDefault, count, &buf) == errSecSuccess else {
                    throw JSError.message("随机数生成失败")
                }
                return ["value": encode(Data(buf), opts["output"] as? String ?? "hex")]
            case "hmac":
                let alg = o["alg"] as? String ?? "sha256"
                let data = try bytes(o["data"])
                let key = try bytes(o["key"])
                return ["value": encode(try hmac(alg, key: key, data: data), opts["output"] as? String ?? "hex")]
            case "aesEncrypt", "aesDecrypt":
                let data = try bytes(o["data"])
                if (opts["mode"] as? String ?? "").uppercased() == "GCM" {
                    return ["value": try aesGCM(data, opts: opts, encrypt: op == "aesEncrypt")]
                }
                let out = try aes(data, opts: opts, encrypt: op == "aesEncrypt")
                return ["value": encode(out, opts["output"] as? String ?? "base64")]
            case "rsaEncrypt", "rsaDecrypt", "rsaSign", "rsaVerify":
                return ["value": try rsa(op, data: try bytes(o["data"]), opts: opts)]
            default:
                return ["__error": "不支持的 crypto 操作: \(op)"]
            }
        } catch {
            return ["__error": error.localizedDescription]
        }
    }

    static func bytes(_ v: Any?) throws -> Data {
        guard let d = v as? [String: Any], let value = d["value"] as? String else {
            throw JSError.message("字节参数无效")
        }
        switch d["encoding"] as? String ?? "utf8" {
        case "hex":
            var data = Data()
            var idx = value.startIndex
            while idx < value.endIndex {
                let next = value.index(idx, offsetBy: 2, limitedBy: value.endIndex) ?? value.endIndex
                guard let b = UInt8(value[idx..<next], radix: 16) else { throw JSError.message("hex 无效") }
                data.append(b)
                idx = next
            }
            return data
        case "base64":
            guard let data = Data(base64Encoded: value) else { throw JSError.message("base64 无效") }
            return data
        default:
            return Data(value.utf8)
        }
    }

    static func encode(_ data: Data, _ output: String) -> String {
        switch output {
        case "base64": return data.base64EncodedString()
        case "utf8": return String(data: data, encoding: .utf8) ?? ""
        default: return data.map { String(format: "%02x", $0) }.joined()
        }
    }

    static func normAlg(_ alg: String) -> String {
        alg.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
    }
    static func digest(_ alg: String, _ data: Data) throws -> Data {
        var out: [UInt8]
        switch normAlg(alg) {
        case "sha1":
            out = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(data.count), &out) }
        case "sha256":
            out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &out) }
        case "sha512":
            out = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA512($0.baseAddress, CC_LONG(data.count), &out) }
        case "md5":
            out = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG(data.count), &out) }
        default:
            throw JSError.message("不支持的 digest 算法: \(alg)")
        }
        return Data(out)
    }

    static func hmac(_ alg: String, key: Data, data: Data) throws -> Data {
        let algo: CCHmacAlgorithm
        let len: Int
        switch normAlg(alg) {
        case "sha1": algo = CCHmacAlgorithm(kCCHmacAlgSHA1); len = Int(CC_SHA1_DIGEST_LENGTH)
        case "sha256": algo = CCHmacAlgorithm(kCCHmacAlgSHA256); len = Int(CC_SHA256_DIGEST_LENGTH)
        case "sha512": algo = CCHmacAlgorithm(kCCHmacAlgSHA512); len = Int(CC_SHA512_DIGEST_LENGTH)
        case "md5": algo = CCHmacAlgorithm(kCCHmacAlgMD5); len = Int(CC_MD5_DIGEST_LENGTH)
        default: throw JSError.message("不支持的 hmac 算法: \(alg)")
        }
        var out = [UInt8](repeating: 0, count: len)
        key.withUnsafeBytes { k in
            data.withUnsafeBytes { d in
                CCHmac(algo, k.baseAddress, key.count, d.baseAddress, data.count, &out)
            }
        }
        return Data(out)
    }

    static func aes(_ data: Data, opts: [String: Any], encrypt: Bool) throws -> Data {
        let key = try bytes(opts["key"])
        guard [16, 24, 32].contains(key.count) else {
            throw JSError.message("AES key 长度须为 16/24/32 字节，实际 \(key.count)")
        }
        let mode = (opts["mode"] as? String ?? "CBC").uppercased()
        guard ["CBC", "ECB", "CTR"].contains(mode) else {
            throw JSError.message("不支持的 AES mode: \(mode)（只许 CBC/ECB/CTR/GCM）")
        }
        // P1-宿4：CBC/CTR 的 IV 必须恰 16 字节，缺失/长度不对直接抛错，
        // 不再静默补零/截断解出垃圾；ECB 不用 IV
        let iv: Data
        if mode == "ECB" {
            iv = Data()
        } else {
            guard opts["iv"] != nil else {
                throw JSError.message("AES-\(mode) 需要 iv（16 字节）")
            }
            iv = try bytes(opts["iv"])
            guard iv.count == 16 else {
                throw JSError.message("AES iv 长度须为 16 字节，实际 \(iv.count)")
            }
        }
        let paddingRaw = opts["padding"] as? String ?? "PKCS7"
        let padding = paddingRaw.uppercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        let usePKCS7: Bool
        switch padding {
        case "PKCS7", "PKCS5", "PKCS7PADDING", "PKCS5PADDING":
            usePKCS7 = true
        case "NONE", "NOPADDING", "NO":
            usePKCS7 = false
        default:
            throw JSError.message("不支持的 AES padding: \(paddingRaw)（只许 PKCS7/PKCS5/NONE）")
        }
        var options: CCOptions = 0
        if usePKCS7 && mode != "CTR" { options |= CCOptions(kCCOptionPKCS7Padding) }
        if mode == "ECB" { options |= CCOptions(kCCOptionECBMode) }
        let outCap = data.count + kCCBlockSizeAES128
        var out = Data(count: outCap)
        var moved = 0
        let status: CCCryptorStatus
        if mode == "CTR" {
            status = try aesCTR(data, key: key, iv: iv, out: &out, moved: &moved)
        } else {
            status = out.withUnsafeMutableBytes { outBuf in
                data.withUnsafeBytes { inBuf in
                    key.withUnsafeBytes { keyBuf in
                        iv.withUnsafeBytes { ivBuf in
                            CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                                    CCAlgorithm(kCCAlgorithmAES), options,
                                    keyBuf.baseAddress, key.count,
                                    iv.isEmpty ? nil : ivBuf.baseAddress,
                                    inBuf.baseAddress, data.count,
                                    outBuf.baseAddress, outCap, &moved)
                        }
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw JSError.message("AES 失败 status=\(status)") }
        return out.prefix(moved)
    }

    static func aesCTR(_ data: Data, key: Data, iv: Data, out: inout Data, moved: inout Int) throws -> CCCryptorStatus {
        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyBuf in
            iv.withUnsafeBytes { ivBuf in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR),
                                        CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                        ivBuf.baseAddress, keyBuf.baseAddress, key.count,
                                        nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
            }
        }
        guard createStatus == kCCSuccess, let cryptor else { return createStatus }
        defer { CCCryptorRelease(cryptor) }
        let outCount = out.count
        let dataCount = data.count
        let status = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                CCCryptorUpdate(cryptor, inBuf.baseAddress, dataCount,
                                outBuf.baseAddress, outCount, &moved)
            }
        }
        return status
    }

    // P1-宿4：AES-GCM（协议 11.5）——加密回 {ciphertext,nonce,tag,encoding}，
    // nonce 省略自动生成 12 字节；解密须 nonce+tag，aad 可选须一致
    static func aesGCM(_ data: Data, opts: [String: Any], encrypt: Bool) throws -> Any {
        let keyData = try bytes(opts["key"])
        guard [16, 24, 32].contains(keyData.count) else {
            throw JSError.message("AES key 长度须为 16/24/32 字节，实际 \(keyData.count)")
        }
        let key = SymmetricKey(data: keyData)
        let aad = opts["aad"] != nil ? try bytes(opts["aad"]) : nil
        if encrypt {
            let nonce: AES.GCM.Nonce
            if opts["nonce"] != nil {
                let n = try bytes(opts["nonce"])
                guard n.count == 12 else {
                    throw JSError.message("AES-GCM nonce 长度须为 12 字节，实际 \(n.count)")
                }
                nonce = try AES.GCM.Nonce(data: n)
            } else {
                nonce = AES.GCM.Nonce()
            }
            let sealed: AES.GCM.SealedBox
            if let aad {
                sealed = try AES.GCM.seal(data, using: key, nonce: nonce, authenticating: aad)
            } else {
                sealed = try AES.GCM.seal(data, using: key, nonce: nonce)
            }
            let output = opts["output"] as? String ?? "base64"
            return ["ciphertext": encode(sealed.ciphertext, output),
                    "nonce": encode(Data(sealed.nonce), output),
                    "tag": encode(sealed.tag, output),
                    "encoding": output] as [String: Any]
        }
        guard opts["nonce"] != nil, opts["tag"] != nil else {
            throw JSError.message("AES-GCM 解密需要 nonce 与 tag")
        }
        let nonceData = try bytes(opts["nonce"])
        guard nonceData.count == 12 else {
            throw JSError.message("AES-GCM nonce 长度须为 12 字节，实际 \(nonceData.count)")
        }
        let tag = try bytes(opts["tag"])
        guard tag.count == 16 else {
            throw JSError.message("AES-GCM tag 长度须为 16 字节，实际 \(tag.count)")
        }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonceData),
                                        ciphertext: data, tag: tag)
        let plain: Data
        if let aad {
            plain = try AES.GCM.open(box, using: key, authenticating: aad)
        } else {
            plain = try AES.GCM.open(box, using: key)
        }
        return encode(plain, opts["output"] as? String ?? "utf8")
    }

    // P1-宿4：RSA（协议 11.5）——key 为 PKCS#1 DER Base64 或 RSA PUBLIC/PRIVATE
    // KEY PEM；padding OAEP-SHA256（默认）/OAEP-SHA1/PKCS1；sign/verify PS256（默认）/RS256
    static func rsaKey(_ opts: [String: Any], privateKey: Bool) throws -> SecKey {
        let raw: String
        if let str = opts["key"] as? String {
            raw = str
        } else if let d = opts["key"] as? [String: Any], let v = d["value"] as? String {
            raw = v
        } else {
            throw JSError.message("RSA 需要 key（PKCS#1 DER Base64 或 PEM）")
        }
        let b64 = raw.components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") }
            .joined()
            .filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: b64), !der.isEmpty else {
            throw JSError.message("RSA key 不是有效的 Base64/PEM")
        }
        // SecKeyCreateWithData 需声明位数：按常见位数试，块长吻合者为准
        for bits in [4096, 3072, 2048, 1024] {
            let attrs: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: privateKey ? kSecAttrKeyClassPrivate : kSecAttrKeyClassPublic,
                kSecAttrKeySizeInBits as String: bits,
            ]
            var err: Unmanaged<CFError>?
            if let key = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, &err),
               SecKeyGetBlockSize(key) * 8 == bits {
                return key
            }
        }
        throw JSError.message("RSA key 解析失败（须 PKCS#1 DER，不接受 PKCS#8/SPKI）")
    }

    static func rsa(_ op: String, data: Data, opts: [String: Any]) throws -> Any {
        let output = opts["output"] as? String
            ?? (op == "rsaDecrypt" ? "utf8" : "base64")
        switch op {
        case "rsaEncrypt", "rsaDecrypt":
            let padding = (opts["padding"] as? String ?? "OAEP-SHA256").uppercased()
            let algorithm: SecKeyAlgorithm
            switch padding {
            case "OAEP-SHA256": algorithm = .rsaEncryptionOAEPSHA256
            case "OAEP-SHA1": algorithm = .rsaEncryptionOAEPSHA1
            case "PKCS1": algorithm = .rsaEncryptionPKCS1
            default: throw JSError.message("不支持的 RSA padding: \(padding)（只许 OAEP-SHA256/OAEP-SHA1/PKCS1）")
            }
            let key = try rsaKey(opts, privateKey: op == "rsaDecrypt")
            var err: Unmanaged<CFError>?
            let out = op == "rsaEncrypt"
                ? SecKeyCreateEncryptedData(key, algorithm, data as CFData, &err)
                : SecKeyCreateDecryptedData(key, algorithm, data as CFData, &err)
            guard let out else {
                throw JSError.message("RSA \(op == "rsaEncrypt" ? "加密" : "解密")失败: \(err?.takeRetainedValue().localizedDescription ?? "未知")")
            }
            return encode(out as Data, output)
        default:   // rsaSign / rsaVerify
            let algName = (opts["algorithm"] as? String ?? "PS256").uppercased()
            let algorithm: SecKeyAlgorithm
            switch algName {
            case "PS256": algorithm = .rsaSignatureMessagePSSSHA256
            case "RS256": algorithm = .rsaSignatureMessagePKCS1v15SHA256
            default: throw JSError.message("不支持的 RSA 签名算法: \(algName)（只许 PS256/RS256）")
            }
            var err: Unmanaged<CFError>?
            if op == "rsaSign" {
                let key = try rsaKey(opts, privateKey: true)
                guard let sig = SecKeyCreateSignature(key, algorithm, data as CFData, &err) else {
                    throw JSError.message("RSA 签名失败: \(err?.takeRetainedValue().localizedDescription ?? "未知")")
                }
                return encode(sig as Data, output)
            }
            let key = try rsaKey(opts, privateKey: false)
            guard opts["signature"] != nil else {
                throw JSError.message("RSA verify 需要 signature 字节对象")
            }
            let sig = try bytes(opts["signature"])
            return SecKeyVerifySignature(key, algorithm, data as CFData, sig as CFData, &err)
        }
    }
}
