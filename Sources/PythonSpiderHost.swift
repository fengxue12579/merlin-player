import Foundation
import Darwin
import Network
import SwiftUI
import UniformTypeIdentifiers
import UIKit
// AetherExternalSubtitle 真定义在 AetherKit(主 App 依赖);
// 本文件同时编入 MerlinPlayerTests,该 target 不依赖
// AetherKit、由 Tests/SupportStubs.swift 桩定义同名类型,
// 故条件导入:无条件 import 会让测试 target 找不到模块,
// 完全不 import 则主 App 编译报 cannot find type(run#487)。
#if canImport(AetherKit)
import AetherKit
#endif

// Hawk py 入 App 最小试验（2026-12-22）：内嵌 CPython 跑 TVBox/FongMi
// Python 源，与 CatNode（NodeMobile）同级的新运行时。
//
// 设计要点（为什么能先入 Sources 不拖垮现行编译）：
// - 不 `import Python`、不加链接依赖：运行时 dlopen
//   Frameworks/Python.framework，CI 未嵌框架时 isAvailable=false、
//   调用回人话错误，App 其余功能零影响。框架嵌好即自动可用，
//   不用再改代码切开关。
// - 桥契约：Swift 只传 JSON 字符串 ↔ host_bridge.dispatch 回 JSON
//   字符串（cpython-trial/host_bridge.py，CI 拷入 App 资源 app/）。
// - 解释器单例 + 串行队列 + GIL：spider 实例有状态（token/线路），
//   并发调用不安全，串行口径与 CatNode 一致。
// - 超时口径：Python 线程无法安全强杀，超时只回错误并标记中毒，
//   后续调用直接失败提示重启 App，不假装可恢复。
// 未证实：本文件未经 swiftc/Xcode 编译（沙箱无 swiftc），C API
// 指针形态与 BeeWare 框架布局以 CI 首编 + 真机为准，关闭 0。
final class PythonSpiderHost {
    static let shared = PythonSpiderHost()

    private let queue = DispatchQueue(label: "merlin.python-spider", qos: .userInitiated)
    private var initialized = false
    private var poisoned = false
    private let poisonLock = NSLock()
    private var isPoisoned: Bool {
        poisonLock.lock(); defer { poisonLock.unlock() }
        return poisoned
    }
    private func markPoisoned() {
        poisonLock.lock(); poisoned = true; poisonLock.unlock()
    }
    private var api: PythonAPI?

    /// Python.framework 是否已嵌进包（CI 集成前恒 false）。
    var isAvailable: Bool {
        guard let dir = Bundle.main.privateFrameworksPath else { return false }
        return FileManager.default.fileExists(
            atPath: dir + "/Python.framework/Python")
    }

    // MARK: - CPython C API（dlopen/dlsym，避开 variadic 函数）
    private struct PythonAPI {
        typealias Initialize = @convention(c) () -> Void;
        typealias IsInitialized = @convention(c) () -> Int32;
        typealias GILEnsure = @convention(c) () -> Int32;
        typealias GILRelease = @convention(c) (Int32) -> Void;
        typealias ImportModule = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?;
        typealias GetAttr = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> OpaquePointer?;
        typealias UnicodeFromString = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?;
        typealias TupleNew = @convention(c) (Int) -> OpaquePointer?;
        typealias TupleSetItem = @convention(c) (OpaquePointer, Int, OpaquePointer) -> Int32;
        typealias CallObject = @convention(c) (OpaquePointer, OpaquePointer) -> OpaquePointer?;
        typealias UnicodeAsUTF8 = @convention(c) (OpaquePointer) -> UnsafePointer<CChar>?;
        typealias DecRef = @convention(c) (OpaquePointer) -> Void;
        typealias ErrClear = @convention(c) () -> Void
;
        let initialize: Initialize
        let isInitialized: IsInitialized
        let gilEnsure: GILEnsure
        let gilRelease: GILRelease
        let importModule: ImportModule
        let getAttr: GetAttr
        let unicodeFromString: UnicodeFromString
        let tupleNew: TupleNew
        let tupleSetItem: TupleSetItem
        let callObject: CallObject
        let unicodeAsUTF8: UnicodeAsUTF8
        let decRef: DecRef
        let errClear: ErrClear
    }

    private func loadAPI() -> PythonAPI? {
        if let api { return api }
        guard let dir = Bundle.main.privateFrameworksPath else { return nil }
        let path = dir + "/Python.framework/Python"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL) else { return nil }
        func sym<T>(_ name: String, as type: T.Type) -> T? {
            guard let p = dlsym(handle, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard let initialize = sym("Py_Initialize", as: PythonAPI.Initialize.self),
              let isInitialized = sym("Py_IsInitialized", as: PythonAPI.IsInitialized.self),
              let gilEnsure = sym("PyGILState_Ensure", as: PythonAPI.GILEnsure.self),
              let gilRelease = sym("PyGILState_Release", as: PythonAPI.GILRelease.self),
              let importModule = sym("PyImport_ImportModule", as: PythonAPI.ImportModule.self),
              let getAttr = sym("PyObject_GetAttrString", as: PythonAPI.GetAttr.self),
              let unicodeFromString = sym("PyUnicode_FromString", as: PythonAPI.UnicodeFromString.self),
              let tupleNew = sym("PyTuple_New", as: PythonAPI.TupleNew.self),
              let tupleSetItem = sym("PyTuple_SetItem", as: PythonAPI.TupleSetItem.self),
              let callObject = sym("PyObject_CallObject", as: PythonAPI.CallObject.self),
              let unicodeAsUTF8 = sym("PyUnicode_AsUTF8", as: PythonAPI.UnicodeAsUTF8.self),
              let decRef = sym("Py_DecRef", as: PythonAPI.DecRef.self),
              let errClear = sym("PyErr_Clear", as: PythonAPI.ErrClear.self)
        else { return nil }
        let loaded = PythonAPI(
            initialize: initialize, isInitialized: isInitialized,
            gilEnsure: gilEnsure, gilRelease: gilRelease,
            importModule: importModule, getAttr: getAttr,
            unicodeFromString: unicodeFromString, tupleNew: tupleNew,
            tupleSetItem: tupleSetItem, callObject: callObject,
            unicodeAsUTF8: unicodeAsUTF8, decRef: decRef, errClear: errClear)
        api = loaded
        return loaded
    }

    private func ensureInitialized() -> PythonAPI? {
        if isPoisoned { return nil }
        guard let api = loadAPI() else { return nil }
        if initialized { return api }
        guard let resourcePath = Bundle.main.resourcePath else { return nil }
        // CI 布局（project.yml「Embed Python」postBuildScript）：
        // python/lib/python3.13 标准库、app/ 放 host_bridge + base/。
        // 随包 app/ 缺失（本地未跑拷贝脚本等）时用内嵌字符串落盘
        // Documents/PyRuntime/app 兜底，桥不成为单点故障。
        guard let appDir = Self.resolveBridgeDir(resourcePath: resourcePath)
        else { return nil }
        setenv("PYTHONHOME", resourcePath + "/python", 1)
        setenv("PYTHONPATH",
               appDir + ":" + PySpiderStore.directory.path, 1)
        setenv("PYTHONDONTWRITEBYTECODE", "1", 1)
        api.initialize()
        initialized = api.isInitialized() != 0
        return initialized ? api : nil
    }

    /// 调用 spider 方法。argsJSON 为 JSON 数组字符串。
    /// 返回 dispatch 的 JSON 字符串；失败回 {"__error__": 人话}。
    func call(spiderPath: String, method: String, argsJSON: String,
              extendJSON: String = "null", timeout: TimeInterval = 30) async -> String {
        await withCheckedContinuation { cont in
            var resumed = false
            let lock = NSLock()
            func finish(_ s: String) {
                lock.lock(); defer { lock.unlock() }
                if !resumed { resumed = true; cont.resume(returning: s) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                // 已完成不毒化（监工③ FAIL-1：旧版无条件置位，
                // 成功调用 30 秒后也把解释器毒死，用一次就死）。
                lock.lock()
                let done = resumed
                if !done { resumed = true }
                lock.unlock()
                guard !done else { return }
                // 真超时才毒化：被卡住的 Python 线程还在串行
                // 队列里，后续调用排队也只会一起卡死，直接拒。
                self?.markPoisoned()
                cont.resume(returning:
                    #"{"__error__":"Python 源超时，请重启 App 后重试"}"#)
            }
            queue.async {
                finish(self.callSync(spiderPath: spiderPath, method: method,
                                     argsJSON: argsJSON, extendJSON: extendJSON))
            }
        }
    }

    private func callSync(spiderPath: String, method: String,
                          argsJSON: String, extendJSON: String) -> String {
        if isPoisoned {
            return #"{"__error__":"Python 运行时已中毒（上次超时），请重启 App"}"#
        }
        guard isAvailable else {
            return #"{"__error__":"Python 运行时未随包提供（CI 未嵌 Python.framework）"}"#
        }
        guard let api = ensureInitialized() else {
            return #"{"__error__":"Python 运行时初始化失败"}"#
        }
        let gil = api.gilEnsure()
        defer { api.gilRelease(gil) }

        guard let bridge = "host_bridge".withCString({ api.importModule($0) }) else {
            api.errClear()
            return #"{"__error__":"host_bridge 导入失败"}"#
        }
        defer { api.decRef(bridge) }
        guard let dispatch = "dispatch".withCString({ api.getAttr(bridge, $0) }) else {
            api.errClear()
            return #"{"__error__":"host_bridge 无 dispatch"}"#
        }
        defer { api.decRef(dispatch) }
        guard let tuple = api.tupleNew(4) else {
            api.errClear()
            return #"{"__error__":"Python 参数组装失败"}"#
        }
        // PyTuple_SetItem 偷引用：unicode 对象所有权移交 tuple，
        // tuple 释放时一并释放，不再单独 DecRef。
        let parts = [spiderPath, method, argsJSON, extendJSON]
        for (i, part) in parts.enumerated() {
            guard let s = part.withCString({ api.unicodeFromString($0) }) else {
                api.errClear()
                api.decRef(tuple)
                return #"{"__error__":"Python 参数组装失败"}"#
            }
            _ = api.tupleSetItem(tuple, i, s)
        }
        defer { api.decRef(tuple) }
        guard let result = api.callObject(dispatch, tuple) else {
            api.errClear()
            return #"{"__error__":"dispatch 调用失败"}"#
        }
        defer { api.decRef(result) }
        guard let cstr = api.unicodeAsUTF8(result) else {
            return #"{"__error__":"dispatch 返回非字符串"}"#
        }
        return String(cString: cstr)
    }
}

// MARK: - Cat 模型映射（与 CatClient 同形，UI 层可同壳复用）

/// 一个 .py 源文件 = 一个站。home/category/detail/search/play
/// 回 CatList/CatItem/PlayResult，与猫源详情/播放链同形，CatClient
/// 按 CatSite.key 的 "py:" 前缀分流到这里，复用猫源列表/详情/
/// 播放 UI（2026-12-22 消费接线，监工 FAIL「导入≠可用」退修）。
/// localProxy 形态的封面/播放地址（127.0.0.1:<port>/proxy?…）
/// 在回 UI 前改写到 PyLocalProxyServer 本地端点，播放器/封面
/// 每次请求都经 localProxy dispatch 拿回 body，不留死端口地址。
struct PythonCatClient {
    let spiderPath: String
    var extendJSON: String = "null"

    private func dispatch(_ method: String, _ args: [Any],
                          timeout: TimeInterval = 30) async throws -> Data {
        let argsData = try JSONSerialization.data(withJSONObject: args)
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        let raw = await PythonSpiderHost.shared.call(
            spiderPath: spiderPath, method: method,
            argsJSON: argsJSON, extendJSON: extendJSON, timeout: timeout)
        let data = Data(raw.utf8)
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = obj["__error__"] as? String {
            throw JSError.message(err)
        }
        return data
    }

    func name() async throws -> String {
        let data = try await dispatch("getName", [])
        return (try? JSONDecoder().decode(String.self, from: data)) ?? "Python 源"
    }

    /// 封面 localProxy 形态改写到本地端点；改写失败（端点起不来）
    /// 保留原址让封面占位，不拖死整个列表。
    private func rewritePics(_ list: CatList) -> CatList {
        var out = list
        out.list = list.list?.map { item in
            var it = item
            if let pic = it.vod_pic {
                it.vod_pic = PyLocalProxyServer.shared
                    .rewriteIfNeeded(pic, spiderPath: spiderPath) ?? pic
            }
            return it
        }
        return out
    }

    func home() async throws -> CatList {
        let data = try await dispatch("homeContent", [true])
        var home = try JSONDecoder().decode(CatList.self, from: data)
        // TVBox 契约：homeContent 只回分类、推荐条目在
        // homeVideoContent 的源不少；list 空时补拉合并，
        // 否则首页恒空（分类在也只能靠点分类，推荐段死）。
        if (home.list ?? []).isEmpty,
           let videoData = try? await dispatch("homeVideoContent", []),
           let video = try? JSONDecoder().decode(CatList.self, from: videoData),
           let items = video.list, !items.isEmpty {
            home.list = items
        }
        return rewritePics(home)
    }

    func category(tid: String, page: Int,
                  filters: [String: String] = [:]) async throws -> CatList {
        // filter=true 与猫源 category 同口径：用户选的二级筛选
        // 真传 extend，旧版写死 false 站方筛选永远不生效。
        let data = try await dispatch(
            "categoryContent", [tid, String(page), true, filters])
        return rewritePics(try JSONDecoder().decode(CatList.self, from: data))
    }

    func detail(id: String) async throws -> CatItem? {
        let data = try await dispatch("detailContent", [[id]])
        guard var item = try JSONDecoder().decode(CatList.self, from: data)
            .list?.first else { return nil }
        if let pic = item.vod_pic {
            item.vod_pic = PyLocalProxyServer.shared
                .rewriteIfNeeded(pic, spiderPath: spiderPath) ?? pic
        }
        return item
    }

    func search(keyword: String, page: Int) async throws -> CatList {
        let data = try await dispatch(
            "searchContent", [keyword, false, String(page)], timeout: 60)
        return rewritePics(try JSONDecoder().decode(CatList.self, from: data))
    }

    func play(flag: String, id: String) async throws -> CatClient.PlayResult {
        let data = try await dispatch("playerContent", [flag, id, [String]()])
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { throw JSError.message("Python 源 play 返回非 JSON") }
        var result = CatClient.PlayResult(url: "")
        if let s = obj["url"] as? String {
            result.url = s
        } else if let arr = obj["url"] as? [Any] {
            // [清晰度名, 地址, ...] 成对，与 CatClient.play 同口径取首档
            var pairs: [(String, String)] = []
            var i = 0
            while i + 1 < arr.count {
                pairs.append(("\(arr[i])", "\(arr[i + 1])"))
                i += 2
            }
            result.variants = pairs
            result.url = pairs.first?.1 ?? ""
        }
        if let h = (obj["header"] as? [String: Any]) ?? (obj["headers"] as? [String: Any]) {
            result.headers = h.mapValues { "\($0)" }
        }
        // 直播/时长字段与 CatClient.play 同口径透传，旧版全丢弃
        // 入口只剩 URL 形态、裸 m3u8 直播漏判。
        func liveField(_ keys: [String]) -> String? {
            for k in keys {
                if let v = obj[k] as? String, !v.isEmpty { return v }
                if let v = obj[k] as? NSNumber { return v.stringValue }
            }
            return nil
        }
        result.isLive = LiveClassifier.boolValue(firstOf: [
            liveField(["isLive"]), liveField(["is_live"]), liveField(["live"])])
        result.type = LiveClassifier.firstNonEmpty([
            liveField(["type"]), liveField(["streamType"])])
        result.duration = LiveClassifier.firstDuration([
            liveField(["duration"]), liveField(["durationSeconds"])])
        // 弹幕/外挂字幕：字符串与 {url} 形态（extra 与顶层同认，
        // 与 CatClient.play 同口径的最小面）。
        func danmakuURL(_ v: Any?) -> String? {
            if let s = v as? String { return s.hasPrefix("http") ? s : nil }
            if let a = v as? [Any] {
                for el in a { if let u = danmakuURL(el) { return u } }
                return nil
            }
            if let d = v as? [String: Any] {
                return danmakuURL(d["url"]) ?? danmakuURL(d["api"])
            }
            return nil
        }
        result.danmaku = danmakuURL((obj["extra"] as? [String: Any])?["danmaku"])
            ?? danmakuURL(obj["danmaku"])
        func parseSubs(_ v: Any?) -> [AetherExternalSubtitle] {
            if let str = v as? String, let u = URL(string: str),
               u.scheme?.hasPrefix("http") == true {
                return [AetherExternalSubtitle(url: u)]
            }
            if let a = v as? [Any] { return a.flatMap { parseSubs($0) } }
            if let d = v as? [String: Any], let str = d["url"] as? String,
               let u = URL(string: str), u.scheme?.hasPrefix("http") == true {
                let label = (d["label"] as? String) ?? (d["name"] as? String)
                    ?? (d["title"] as? String)
                let hdrs = ((d["headers"] as? [String: Any])
                    ?? (d["header"] as? [String: Any]))?.mapValues { "\($0)" }
                return [AetherExternalSubtitle(url: u, label: label, headers: hdrs)]
            }
            return []
        }
        result.subtitles = parseSubs((obj["extra"] as? [String: Any])?["subtitles"])
        if result.subtitles.isEmpty {
            result.subtitles = parseSubs(obj["subtitles"])
        }
        if result.url.hasPrefix("push://") {
            result.url = String(result.url.dropFirst(7))
        }
        if result.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let msg = (obj["msg"] as? String) ?? (obj["message"] as? String)
            throw JSError.message(msg ?? "Python 源未返回播放地址")
        }
        // localProxy 形态播放址（getProxyUrl 拼的 127.0.0.1:9978
        // /proxy?… 本机没有 TVBox 服务在听）改写到本地端点，
        // 档位同口径；端点起不来明确报错，不喂死端口黑屏。
        func consumable(_ raw: String) throws -> String {
            guard PyProxyURL.isLocalProxyURL(raw) else { return raw }
            guard let rewritten = PyLocalProxyServer.shared
                .rewriteIfNeeded(raw, spiderPath: spiderPath)
            else { throw JSError.message("Python 源本地代理服务启动失败") }
            return rewritten
        }
        result.url = try consumable(result.url)
        result.variants = try result.variants.map { ($0.0, try consumable($0.1)) }
        return result
    }

    func localProxy(params: [String: String]) async throws
        -> (status: Int, contentType: String, body: Data, headers: [String: String]) {
        // 分片/清单经 spider 现拉上游，30 秒对慢站不够，封顶 60。
        let data = try await dispatch("localProxy", [params], timeout: 60)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let b64 = obj["bodyBase64"] as? String
        else { throw JSError.message("Python 源 localProxy 返回形态不对") }
        return (status: (obj["status"] as? NSNumber)?.intValue ?? 200,
                contentType: (obj["contentType"] as? String) ?? "application/octet-stream",
                body: Data(base64Encoded: b64) ?? Data(),
                headers: ((obj["headers"] as? [String: Any]) ?? [:]).mapValues { "\($0)" })
    }
}

// MARK: - localProxy URL 纯逻辑（识别/改写/清单重写/Range 切片）

/// TVBox 约定：spider 用 getProxyUrl() 拼
/// http://127.0.0.1:9978/proxy?do=py&<params>，壳的本地服务
/// 把 query 解析成 params 调 spider.localProxy(params)。
/// 本机没有 9978 服务，这类地址原样喂播放器/封面必连不上；
/// 识别后改写到 PyLocalProxyServer 端点（随机端口+源 token），
/// query 原样保留（参数编码形态不二次加工，spider 自己 quote
/// 的值不被宿主改写毁掉）。
enum PyProxyURL {
    /// 回环 /proxy 形态才认：外部站的 /proxy 路径、猫源 Node 的
    /// 127.0.0.1:9988/spider|website 路径都不劫持。
    static func isLocalProxyURL(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        // 相对形态 /proxy?…（spider 只回路径）
        if t.hasPrefix("/proxy?") || t == "/proxy" || t.hasPrefix("/proxy/") {
            return true
        }
        guard let u = URL(string: t),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = u.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host)
        else { return false }
        let path = u.path.lowercased()
        return path == "/proxy" || path.hasPrefix("/proxy/")
    }

    /// query 解析成 params（TVBox 同口径：值 URL 解码、同名后者
    /// 覆盖、无 = 的键值为空串）。入参可为完整 URL 或 /proxy?…
    /// 相对形态或裸 query 串。
    static func queryParams(from raw: String) -> [String: String] {
        var query = raw
        if let q = raw.firstIndex(of: "?") {
            query = String(raw[raw.index(after: q)...])
        }
        if let hash = query.firstIndex(of: "#") {
            query = String(query[..<hash])
        }
        var params: [String: String] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1,
                                omittingEmptySubsequences: false)
            let key = String(kv[0])
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? String(kv[0])
            let value = kv.count == 2
                ? (String(kv[1])
                    .replacingOccurrences(of: "+", with: " ")
                    .removingPercentEncoding ?? String(kv[1]))
                : ""
            if !key.isEmpty { params[key] = value }
        }
        return params
    }

    /// 改写到本地端点：<serverBase>/pyproxy/<token>?<原 query>。
    /// 非 localProxy 形态回 nil（调用方保留原址）。
    static func rewritten(_ raw: String, serverBase: String,
                          token: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLocalProxyURL(t) else { return nil }
        var query = ""
        if let q = t.firstIndex(of: "?") {
            query = String(t[q...])
            if let hash = query.firstIndex(of: "#") {
                query = String(query[..<hash])
            }
        }
        let base = serverBase.hasSuffix("/")
            ? String(serverBase.dropLast()) : serverBase
        return base + "/pyproxy/" + token + query
    }

    /// HLS 清单内 localProxy 地址重写：spider 在 localProxy 里
    /// 重写清单时用 getProxyUrl() 拼分片/KEY 地址，播放器直连
    /// 9978 必死；服务端回写前把整行 URI 与 URI="..." 两种
    /// 形态的回环 /proxy 地址换成本地端点，其余行原样。
    static func rewritePlaylist(_ text: String, serverBase: String,
                                token: String) -> String {
        text.components(separatedBy: "\n").map { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.hasPrefix("#"),
               let r = rewritten(trimmed, serverBase: serverBase, token: token) {
                return r
            }
            if trimmed.hasPrefix("#"),
               let start = line.range(of: "URI=\""),
               let end = line[start.upperBound...].firstIndex(of: "\"") {
                let uri = String(line[start.upperBound..<end])
                if let r = rewritten(uri, serverBase: serverBase, token: token) {
                    return String(line[..<start.upperBound]) + r
                        + String(line[end...])
                }
            }
            return line
        }.joined(separator: "\n")
    }

    /// 单段 Range 切片（mp4 经 localProxy 拖动靠它；spider 回
    /// 全量 body，服务端按 Range 切 206）。无 Range 头回 nil
    /// （整包 200）；形态非法/越界回 status 416 空 body。
    static func slice(body: Data, rangeHeader: String?)
        -> (status: Int, body: Data, contentRange: String?)? {
        guard let header = rangeHeader?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            header.lowercased().hasPrefix("bytes=")
        else { return nil }
        let spec = String(header.dropFirst(6))
            .split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1,
                               omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return (416, Data(), "bytes */\(body.count)")
        }
        let total = body.count
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)
        var start: Int
        var end: Int
        if startText.isEmpty {
            // 后缀段 bytes=-N：取尾部 N 字节
            guard let n = Int(endText), n > 0, total > 0 else {
                return (416, Data(), "bytes */\(total)")
            }
            start = max(0, total - n)
            end = total - 1
        } else {
            guard let s = Int(startText), s >= 0, s < total else {
                return (416, Data(), "bytes */\(total)")
            }
            start = s
            if endText.isEmpty {
                end = total - 1
            } else if let e = Int(endText), e >= s {
                end = min(e, total - 1)
            } else {
                return (416, Data(), "bytes */\(total)")
            }
        }
        return (206, body.subdata(in: start..<(end + 1)),
                "bytes \(start)-\(end)/\(total)")
    }
}

// MARK: - localProxy 本地 HTTP 服务（127.0.0.1 随机端口）

/// 播放器/封面只认 http 地址：本服务把 /pyproxy/<token>?<query>
/// 转成对应 spider 的 localProxy(params) 调用，status/
/// contentType/headers/body 原样回写（清单 body 先重写内嵌
/// localProxy 地址、Range 请求切片）。token 按源文件路径注册，
/// 同一源多条代理址共用一个 token；只绑回环，局域网连不上。
/// 已知边界：Python 串行队列下分片请求逐个经 spider 现拉，
/// 慢站长播可能卡（TVBox 同为单实例口径）；未真机，关闭 0。
final class PyLocalProxyServer {
    static let shared = PyLocalProxyServer()
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var pathByToken: [String: String] = [:]
    private var tokenByPath: [String: String] = [:]

    /// localProxy 形态地址改写到本服务；非该形态原样回，
    /// 服务起不来回 nil（调用方决定报错还是保留原址）。
    func rewriteIfNeeded(_ raw: String, spiderPath: String) -> String? {
        guard PyProxyURL.isLocalProxyURL(raw) else { return raw }
        guard ensureStarted() else { return nil }
        lock.lock()
        let token: String
        if let existing = tokenByPath[spiderPath] {
            token = existing
        } else {
            token = UUID().uuidString.lowercased()
            tokenByPath[spiderPath] = token
            pathByToken[token] = spiderPath
        }
        let p = port
        lock.unlock()
        guard p > 0 else { return nil }
        return PyProxyURL.rewritten(raw,
                                    serverBase: "http://127.0.0.1:\(p)",
                                    token: token)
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
        // 首次改写同步等端口就绪（通常毫秒级），封顶 1.5 秒，
        // 与 LocalPlaylistServer 同口径。
        for _ in 0..<150 {
            lock.lock(); let p = port; lock.unlock()
            if p > 0 { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, _, _ in
            guard let self, let data,
                  let req = String(data: data, encoding: .utf8)
            else { conn.cancel(); return }
            let lines = req.components(separatedBy: "\r\n")
            guard let first = lines.first else { conn.cancel(); return }
            let parts = first.split(separator: " ")
            guard parts.count >= 2 else { conn.cancel(); return }
            let method = String(parts[0]).uppercased()
            guard method == "GET" || method == "HEAD" else {
                self.send(conn, status: 405, contentType: "text/plain",
                          headers: [:], body: Data(), isHead: false)
                return
            }
            let target = String(parts[1])
            let pathOnly = target.split(separator: "?").first
                .map(String.init) ?? target
            let segments = pathOnly.split(separator: "/").map(String.init)
            guard segments.count == 2, segments[0] == "pyproxy" else {
                self.send(conn, status: 404, contentType: "text/plain",
                          headers: [:], body: Data(), isHead: method == "HEAD")
                return
            }
            self.lock.lock()
            let spiderPath = self.pathByToken[segments[1]]
            let serverPort = self.port
            self.lock.unlock()
            guard let spiderPath else {
                self.send(conn, status: 404, contentType: "text/plain",
                          headers: [:], body: Data(), isHead: method == "HEAD")
                return
            }
            var rangeHeader: String?
            for line in lines.dropFirst() {
                if line.lowercased().hasPrefix("range:") {
                    rangeHeader = String(line.dropFirst(6))
                        .trimmingCharacters(in: .whitespaces)
                }
            }
            let params = PyProxyURL.queryParams(from: target)
            let token = segments[1]
            let isHead = method == "HEAD"
            Task {
                do {
                    let r = try await PythonCatClient(spiderPath: spiderPath)
                        .localProxy(params: params)
                    var body = r.body
                    // 清单 body 内嵌的 9978 代理址换成本服务地址，
                    // 播放器拉分片/KEY 才回得来。
                    if r.status == 200, serverPort > 0,
                       r.contentType.lowercased().contains("mpegurl")
                        || String(decoding: body.prefix(64), as: UTF8.self)
                            .contains("#EXTM3U"),
                       let text = String(data: body, encoding: .utf8) {
                        body = Data(PyProxyURL.rewritePlaylist(
                            text,
                            serverBase: "http://127.0.0.1:\(serverPort)",
                            token: token).utf8)
                    }
                    self.send(conn, status: r.status,
                              contentType: r.contentType,
                              headers: r.headers, body: body,
                              isHead: isHead, rangeHeader: rangeHeader)
                } catch {
                    // 错误详情可能带签名直链，只记 token 不记原文。
                    NSLog("[PyProxy] localProxy failed token=%@", token)
                    self.send(conn, status: 502, contentType: "text/plain",
                              headers: [:], body: Data(), isHead: isHead)
                }
            }
        }
    }

    private func send(_ conn: NWConnection, status: Int,
                      contentType: String, headers: [String: String],
                      body: Data, isHead: Bool,
                      rangeHeader: String? = nil) {
        var status = status
        var body = body
        var extra: [String: String] = [:]
        if status == 200,
           let sliced = PyProxyURL.slice(body: body, rangeHeader: rangeHeader) {
            status = sliced.status
            body = sliced.body
            if let cr = sliced.contentRange { extra["Content-Range"] = cr }
        }
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 301: reason = "Moved Permanently"
        case 302: reason = "Found"
        case 304: reason = "Not Modified"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 416: reason = "Range Not Satisfiable"
        case 500: reason = "Internal Server Error"
        case 502: reason = "Bad Gateway"
        default: reason = "Status"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        // spider 自带头透传（Location/Set-Cookie 等），长度/连接
        // 类由本服务单源给出，不双写。
        let drop: Set<String> = ["content-length", "content-type",
                                 "connection", "transfer-encoding",
                                 "content-range", "accept-ranges",
                                 "cache-control"]
        for (k, v) in headers where !drop.contains(k.lowercased()) {
            let cleanKey = k.components(separatedBy: .newlines).joined()
            let cleanValue = v.components(separatedBy: .newlines).joined()
            if !cleanKey.isEmpty {
                head += "\(cleanKey): \(cleanValue)\r\n"
            }
        }
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "Accept-Ranges: bytes\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        if !isHead { payload.append(body) }
        conn.send(content: payload,
                  completion: .contentProcessed { _ in conn.cancel() })
    }
}

// MARK: - .py 源 = 猫源站映射（CatClient 分流键）

/// 启用的 .py 源映射成 CatSite：key="py:<文件名>" 是分流键，
/// api="py://<文件名>" 进历史记录（fromHistory 认此形态），
/// 站名先用文件主名（getName 要起解释器逐源 init，站表阶段
/// 不付这个代价；导入页「测试」可看真名）。
enum PySpiderSite {
    static func site(for file: PySpiderFile) -> CatSite {
        let stem = (file.fileName as NSString).deletingPathExtension
        return CatSite(key: "py:" + file.fileName,
                       name: stem.isEmpty ? file.fileName : stem,
                       type: 3, api: "py://" + file.fileName)
    }

    static func fileName(fromKey key: String) -> String? {
        guard key.hasPrefix("py:") else { return nil }
        let name = String(key.dropFirst(3))
        return name.isEmpty ? nil : name
    }

    /// 分流键 -> 源文件路径；文件已被删/停用回 nil，
    /// 调用方报错明说，不拿旧路径硬跑。
    static func spiderPath(forKey key: String) -> String? {
        guard let name = fileName(fromKey: key),
              let file = PySpiderStore.enabledSpiders()
                .first(where: { $0.fileName == name })
        else { return nil }
        return file.url.path
    }

    static func enabledSites() -> [CatSite] {
        PySpiderStore.enabledSpiders().map { site(for: $0) }
    }
}

// MARK: - 桥落盘（随包资源优先，内嵌字符串兜底）

extension PythonSpiderHost {
    /// 返回含 host_bridge.py + base/ 的目录：随包 app/ 在则用它，
    /// 否则把内嵌副本写到 Documents/PyRuntime/app（内容与
    /// cpython-trial/ 同名文件逐字节一致，改桥须两处同步）。
    fileprivate static func resolveBridgeDir(resourcePath: String) -> String? {
        let fm = FileManager.default
        let bundled = resourcePath + "/app"
        // 随包垫片须含消费接线必需的 getProxyUrl（localProxy
        // 地址拼装口）；CI 拷的 cpython-trial 副本未同步时落
        // 内嵌新版，不让旧垫片把 localProxy 链打死。同步后
        // 两处逐字节一致，本守卫自然走随包。
        if fm.fileExists(atPath: bundled + "/host_bridge.py"),
           let shim = try? String(
               contentsOfFile: bundled + "/base/spider.py",
               encoding: .utf8),
           shim.contains("def getProxyUrl") {
            return bundled
        }
        guard let docs = fm.urls(for: .documentDirectory,
                                 in: .userDomainMask).first else { return nil }
        let dir = docs.appendingPathComponent("PyRuntime/app", isDirectory: true)
        do {
            try fm.createDirectory(
                at: dir.appendingPathComponent("base", isDirectory: true),
                withIntermediateDirectories: true)
            try PyBridgeEmbedded.hostBridge.write(
                to: dir.appendingPathComponent("host_bridge.py"),
                atomically: true, encoding: .utf8)
            try PyBridgeEmbedded.baseSpider.write(
                to: dir.appendingPathComponent("base/spider.py"),
                atomically: true, encoding: .utf8)
            try "".write(to: dir.appendingPathComponent("base/__init__.py"),
                         atomically: true, encoding: .utf8)
            return dir.path
        } catch {
            return nil
        }
    }
}

/// 内嵌桥副本：与 cpython-trial/host_bridge.py、base/spider.py
/// 逐字节一致（生成时核对）。改桥先改 cpython-trial 再同步此处。
private enum PyBridgeEmbedded {
    static let hostBridge = ##"""
# -*- coding: utf-8 -*-
"""宿主桥：Swift 只传 JSON 字符串进来、拿 JSON 字符串出去。

dispatch(spider_path, method, args_json, extend_json) -> result_json
- 按文件路径加载 spider 模块（源文件可放沙盒，import base.spider 走垫片）
- 实例缓存：同一路径复用一个 Spider 实例（init 只跑一次）；
  文件 mtime/size 变化（用户更新了 .py）自动重载，不用重启 App
- localProxy 归一：TVBox 约定回 [status, contentType, body, headers?]，
  body 可为 bytes/str；统一回 {status, contentType, bodyBase64, headers}
  给 Swift 本地 HTTP 服务回写（播放器只认 http 地址）
- bytes 结果统一标 {"__bytes_b64__": ...}，不让 json default=str 把
  二进制毁成 "b'...'" 字符串
- 异常不抛回 Swift：回 {"__error__": "类型: 信息"}，宿主转人话
本地 harness 与真机内嵌 CPython 共用本文件。
"""
import base64
import importlib.util
import json
import os
import sys
import traceback

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

# key -> (mtime_ns, size, instance)
_INSTANCES = {}


def _load_instance(spider_path, extend):
    key = os.path.abspath(spider_path)
    st = os.stat(key)
    hit = _INSTANCES.get(key)
    if hit and hit[0] == st.st_mtime_ns and hit[1] == st.st_size:
        return hit[2]
    # spider 同目录入 sys.path：源里 import 同目录依赖模块能找到
    spider_dir = os.path.dirname(key)
    if spider_dir not in sys.path:
        sys.path.insert(0, spider_dir)
    # 唯一模块名带 mtime：重载时旧模块不与新模块串符号
    name = "merlin_spider_%x_%x" % (abs(hash(key)), st.st_mtime_ns)
    spec = importlib.util.spec_from_file_location(name, key)
    if spec is None or spec.loader is None:
        raise ImportError("无法加载 spider 文件: " + spider_path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    cls = getattr(mod, "Spider", None)
    if cls is None:
        raise AttributeError("spider 文件无 Spider 类")
    inst = cls()
    if hasattr(inst, "setExtendInfo"):
        try:
            inst.setExtendInfo(extend)
        except Exception:
            pass
    if hasattr(inst, "init"):
        inst.init(extend if extend is not None else "")
    _INSTANCES[key] = (st.st_mtime_ns, st.st_size, inst)
    return inst


def _jsonable(v):
    if isinstance(v, (bytes, bytearray)):
        return {"__bytes_b64__": base64.b64encode(bytes(v)).decode("ascii")}
    if isinstance(v, dict):
        return {str(k): _jsonable(x) for k, x in v.items()}
    if isinstance(v, (list, tuple)):
        return [_jsonable(x) for x in v]
    if isinstance(v, (str, int, float, bool)) or v is None:
        return v
    return str(v)


def _normalize_local_proxy(result):
    """TVBox localProxy 回包三形态归一：
    [status, contentType, body] / [status, contentType, body, headers] /
    已是 dict 则原样补 bodyBase64。"""
    if isinstance(result, dict):
        out = dict(result)
        body = out.pop("body", b"")
        if isinstance(body, str):
            body = body.encode("utf-8")
        out.setdefault("status", 200)
        out.setdefault("contentType", "application/octet-stream")
        out.setdefault("headers", {})
        out["bodyBase64"] = base64.b64encode(body or b"").decode("ascii")
        return out
    if isinstance(result, (list, tuple)) and len(result) >= 3:
        status, ctype, body = result[0], result[1], result[2]
        headers = result[3] if len(result) > 3 and isinstance(result[3], dict) else {}
        if isinstance(body, str):
            body = body.encode("utf-8")
        return {
            "status": int(status),
            "contentType": str(ctype or "application/octet-stream"),
            "headers": {str(k): str(v) for k, v in headers.items()},
            "bodyBase64": base64.b64encode(body or b"").decode("ascii"),
        }
    return {"status": 404, "contentType": "text/plain", "headers": {},
            "bodyBase64": ""}


def dispatch(spider_path, method, args_json="[]", extend_json="null"):
    try:
        args = json.loads(args_json) if args_json else []
        extend = json.loads(extend_json) if extend_json else None
        inst = _load_instance(spider_path, extend)
        fn = getattr(inst, method, None)
        if fn is None:
            return json.dumps({"__error__": "spider 无方法 " + method}, ensure_ascii=False)
        result = fn(*args)
        if method == "localProxy":
            result = _normalize_local_proxy(result)
        return json.dumps(_jsonable(result), ensure_ascii=False)
    except Exception as e:
        traceback.print_exc(file=sys.stderr)
        return json.dumps(
            {"__error__": type(e).__name__ + ": " + str(e)[:500]},
            ensure_ascii=False,
        )
"""##
    static let baseSpider = ##"""
# -*- coding: utf-8 -*-
"""base.spider 兼容垫片（MerlinPlayer 内嵌 CPython 最小试验）。

TVBox/FongMi Python 源 `from base.spider import Spider` 后继承，
宿主（Chaquopy 沙盒）提供 fetch/post/html/log/loadModule 等。
iOS 内嵌 CPython 没有这层，本垫片用标准库补齐最小面：
- fetch/post: urllib 实现，返回带 .text/.content/.status_code/.headers/.json() 的响应对象
- html: 无 lxml/bs4 时回原文字符串（xpath 类源需另带纯 Python 解析库，见报告缺口）
- log: 结构化打印到 stderr（宿主日志通道）
- loadModule: 从同目录 import 依赖模块
只用标准库，真机与本地 harness 同一份代码。
"""
import importlib
import json
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request


class _Response:
    def __init__(self, status_code, headers, content):
        self.status_code = status_code
        self.headers = headers or {}
        self.content = content or b""

    @property
    def text(self):
        charset = "utf-8"
        ctype = ""
        for k, v in self.headers.items():
            if k.lower() == "content-type":
                ctype = v
                break
        if "charset=" in ctype:
            charset = ctype.split("charset=")[-1].split(";")[0].strip() or charset
        return self.content.decode(charset, errors="ignore")

    def json(self):
        return json.loads(self.text)


class Spider:
    def __init__(self):
        self.extend = None
        self._ctx = ssl.create_default_context()
        self._ctx.check_hostname = False
        self._ctx.verify_mode = ssl.CERT_NONE

    # ---- 宿主兼容面 ----
    def getName(self):
        return self.__class__.__name__

    def getDependence(self):
        return []

    def getProxyUrl(self):
        # TVBox 约定形态：宿主 Swift 侧识别回环 /proxy 地址并
        # 改写到 PyLocalProxyServer 本地端点，再以 query params
        # 调本源 localProxy；9978 本身没有服务在听，不要直连。
        # （2026-12-22 与 PythonSpiderHost 内嵌垫片同步）
        return "http://127.0.0.1:9978/proxy?do=py"

    def setExtendInfo(self, extend):
        self.extend = extend

    def init(self, extend=""):
        self.extend = extend

    def log(self, msg):
        try:
            text = msg if isinstance(msg, str) else json.dumps(msg, ensure_ascii=False)
        except Exception:
            text = str(msg)
        print("[spider] " + text[:2000], file=sys.stderr)

    def loadModule(self, name):
        return importlib.import_module(name)

    def html(self, content):
        # 随包带 bs4（纯 Python）：回 BeautifulSoup 对象，
        # .select/.find_all 类源可用；xpath 需 lxml（C 扩展，
        # 未随包）仍不可用，不假装。bs4 缺失回原文字符串。
        try:
            from bs4 import BeautifulSoup
            return BeautifulSoup(content or "", "html.parser")
        except Exception:
            return content

    # ---- 网络（标准库）----
    def _request(self, url, data=None, headers=None, timeout=15):
        hdrs = dict(headers or {})
        hdrs.setdefault("User-Agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)")
        body = None
        if data is not None:
            if isinstance(data, (dict, list)):
                body = json.dumps(data).encode("utf-8")
                hdrs.setdefault("Content-Type", "application/json")
            elif isinstance(data, str):
                body = data.encode("utf-8")
            else:
                body = data
        req = urllib.request.Request(url, data=body, headers=hdrs)
        try:
            with urllib.request.urlopen(req, timeout=timeout, context=self._ctx) as r:
                return _Response(r.status, dict(r.headers.items()), r.read())
        except urllib.error.HTTPError as e:
            return _Response(e.code, dict(e.headers.items()) if e.headers else {}, e.read())

    def fetch(self, url, params=None, headers=None, timeout=15):
        if params:
            sep = "&" if "?" in url else "?"
            url = url + sep + urllib.parse.urlencode(params)
        return self._request(url, headers=headers, timeout=timeout)

    def post(self, url, data=None, headers=None, timeout=15, **kw):
        if "json" in kw and data is None:
            data = kw["json"]
        return self._request(url, data=data, headers=headers, timeout=timeout)

    # ---- 接口默认空结构（子类覆盖）----
    def homeContent(self, filter=False):
        return {"class": [], "filters": {}, "list": []}

    def homeVideoContent(self):
        return {"list": []}

    def categoryContent(self, tid, pg, filter=False, extend=None):
        return {"page": int(pg or 1), "pagecount": 1, "limit": 20, "total": 0, "list": []}

    def detailContent(self, ids):
        return {"list": []}

    def searchContent(self, key, quick=False, pg="1"):
        return {"list": []}

    def playerContent(self, flag, id, vipFlags=None):
        return {"parse": 0, "url": id}

    def liveContent(self, url):
        return ""

    def localProxy(self, params):
        return [404, "text/plain", b""]

    def isVideoFormat(self, url):
        return any(x in (url or "") for x in (".m3u8", ".mp4"))

    def manualVideoCheck(self):
        return False

    def action(self, action):
        return ""

    def destroy(self):
        pass
"""##
}

// MARK: - .py 源存储（Documents/PySpiders）

public struct PySpiderFile: Identifiable, Hashable {
    public var id: String { fileName }
    public let fileName: String
    public let url: URL
    public let size: Int64
    public let modified: Date?
    public var enabled: Bool
}

public enum PySpiderStore {
    private static let disabledKey = "pySpiders.disabledFileNames"
    /// 单文件上限：正常 spider 几十 KB，5MB 足够且防误选大文件。
    static let maxBytes: Int64 = 5 * 1024 * 1024

    public static var directory: URL {
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("PySpiders", isDirectory: true)
    }

    private static var disabled: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: disabledKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: disabledKey) }
    }

    public static func list() -> [PySpiderFile] {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        let off = disabled
        return names
            .filter { $0.lowercased().hasSuffix(".py") && !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { name in
                let url = directory.appendingPathComponent(name)
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                return PySpiderFile(
                    fileName: name, url: url,
                    size: (attrs?[.size] as? NSNumber)?.int64Value ?? 0,
                    modified: attrs?[.modificationDate] as? Date,
                    enabled: !off.contains(name))
            }
    }

    /// 启用的源：单独空间，导入页「打开」直达该源列表；
    /// 不并入猫源站表/首页，停用的不参与。
    public static func enabledSpiders() -> [PySpiderFile] {
        list().filter(\.enabled)
    }

    public static func setEnabled(_ enabled: Bool, fileName: String) {
        var off = disabled
        if enabled { off.remove(fileName) } else { off.insert(fileName) }
        disabled = off
    }

    public static func delete(fileName: String) throws {
        try FileManager.default.removeItem(
            at: directory.appendingPathComponent(fileName))
        setEnabled(true, fileName: fileName) // 清掉禁用残留记录
    }

    /// 导入（同名覆盖=更新源）。回 (成功文件名, 逐条人话错误/警告)。
    public static func importFiles(_ urls: [URL]) -> (imported: [String], notes: [String]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var imported: [String] = []
        var notes: [String] = []
        for src in urls {
            let name = src.lastPathComponent
            guard name.lowercased().hasSuffix(".py"), !name.hasPrefix(".") else {
                notes.append("\(name)：不是 .py 文件，已跳过")
                continue
            }
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: src)
                guard Int64(data.count) <= maxBytes else {
                    notes.append("\(name)：超过 5MB 上限，已跳过")
                    continue
                }
                guard let text = String(data: data, encoding: .utf8) else {
                    notes.append("\(name)：不是 UTF-8 文本，已跳过")
                    continue
                }
                let dest = directory.appendingPathComponent(name)
                try data.write(to: dest, options: .atomic)
                imported.append(name)
                if !text.contains("class Spider") {
                    notes.append("\(name)：已导入，但未见 class Spider，可能不是 TVBox 源")
                }
            } catch {
                notes.append("\(name)：导入失败（\(error.localizedDescription)）")
            }
        }
        return (imported, notes)
    }
}

// MARK: - .py 导入页（设置页挂载：NavigationLink { PySpiderImportView() }）

public struct PySpiderImportView: View {
    public init() {}

    @State private var spiders: [PySpiderFile] = []
    @State private var picking = false
    @State private var status: String?
    @State private var testing: String?

    public var body: some View {
        List {
            Section {
                Label(
                    PythonSpiderHost.shared.isAvailable
                        ? "Python 运行时已随包提供"
                        : "Python 运行时未随包提供（导入的源暂时跑不了）",
                    systemImage: PythonSpiderHost.shared.isAvailable
                        ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    picking = true
                } label: {
                    Label("导入 .py 源（可多选）", systemImage: "square.and.arrow.down")
                }
                if let status {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("源文件存 Documents/PySpiders，同名导入即更新。py 源单独空间不上首页：点「打开」进该源列表；停用的不参与；删除左滑。")
            }

            Section("已导入（\(spiders.count)）") {
                if spiders.isEmpty {
                    Text("还没有 Python 源，点上方导入。")
                        .foregroundStyle(.secondary)
                }
                ForEach(spiders) { spider in
                    HStack(spacing: 12) {
                        // 整块名称区可点进源（真机报「打开」点不动：
                        // List 行内 borderless 小按钮与 Toggle/测试
                        // 抢点击，改 NavigationLink 包名称区）
                        if spider.enabled {
                            NavigationLink {
                                CatSiteView(base: "",
                                            site: PySpiderSite.site(for: spider))
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(spider.fileName).lineLimit(1)
                                    Text(detailLine(spider))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(spider.fileName).lineLimit(1)
                                Text(detailLine(spider))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button(testing == spider.fileName ? "测试中…" : "测试") {
                            test(spider)
                        }
                        .font(.footnote)
                        .buttonStyle(.borderless)
                        .disabled(testing != nil
                                  || !PythonSpiderHost.shared.isAvailable)
                        Toggle("", isOn: Binding(
                            get: { spider.enabled },
                            set: { on in
                                PySpiderStore.setEnabled(on, fileName: spider.fileName)
                                reload()
                            }))
                            .labelsHidden()
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            do {
                                try PySpiderStore.delete(fileName: spider.fileName)
                                status = "已删除 \(spider.fileName)"
                            } catch {
                                status = "删除失败：\(error.localizedDescription)"
                            }
                            reload()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .navigationTitle("Python 源")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .sheet(isPresented: $picking) {
            PyDocumentPicker { urls in
                status = "导入中…"
                Task.detached(priority: .userInitiated) {
                    let outcome = PySpiderStore.importFiles(urls)
                    await MainActor.run {
                        var lines: [String] = []
                        if !outcome.imported.isEmpty {
                            lines.append("已导入 \(outcome.imported.count) 个："
                                         + outcome.imported.joined(separator: "、"))
                        }
                        lines.append(contentsOf: outcome.notes)
                        status = lines.isEmpty ? "没有导入任何文件" : lines.joined(separator: "\n")
                        reload()
                    }
                }
            }
        }
    }

    private func detailLine(_ spider: PySpiderFile) -> String {
        let size = ByteCountFormatter.string(
            fromByteCount: spider.size, countStyle: .file)
        guard let modified = spider.modified else { return size }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return "\(size) · \(fmt.string(from: modified))"
            + (spider.enabled ? "" : " · 已停用")
    }

    private func reload() { spiders = PySpiderStore.list() }

    /// 跑 getName + homeContent 验源能加载（不联网保证由源本身决定）。
    private func test(_ spider: PySpiderFile) {
        testing = spider.fileName
        status = nil
        let path = spider.url.path
        Task {
            let client = PythonCatClient(spiderPath: path)
            let message: String
            do {
                let name = try await client.name()
                let home = try await client.home()
                message = "\(spider.fileName)：\(name)，首页分类 "
                    + "\(home.class_?.count ?? 0) 个、条目 \(home.list?.count ?? 0) 条"
            } catch {
                message = "\(spider.fileName) 测试失败：\(error.localizedDescription)"
            }
            await MainActor.run {
                status = message
                testing = nil
            }
        }
    }
}

// SwiftUI fileImporter 真机点「打开」无回调（58-60 三版），
// 改 UIKit 文档选择器 asCopy：系统先把文件拷进 App 沙盒再回调。
struct PyDocumentPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController,
                                context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) { onPick(urls) }
    }
}
