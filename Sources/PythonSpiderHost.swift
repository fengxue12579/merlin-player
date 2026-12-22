import Foundation
import Darwin
import SwiftUI
import UniformTypeIdentifiers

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
        if poisoned { return nil }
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
                // 超时只回错误并毒化解释器：被卡住的 Python 线程还在
                // 串行队列里，后续调用排队也只会一起卡死，直接拒。
                self?.queue.async { self?.poisoned = true }
                finish(#"{"__error__":"Python 源超时，请重启 App 后重试"}"#)
            }
            queue.async {
                finish(self.callSync(spiderPath: spiderPath, method: method,
                                     argsJSON: argsJSON, extendJSON: extendJSON))
            }
        }
    }

    private func callSync(spiderPath: String, method: String,
                          argsJSON: String, extendJSON: String) -> String {
        if poisoned {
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
/// 回 CatList/CatItem/PlayResult，与猫源详情/播放链同形；
/// localProxy 回归一后的 (status, contentType, body, headers)，
/// 本地 HTTP 服务接线是下一步（播放器只认 http 地址）。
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

    func home() async throws -> CatList {
        let data = try await dispatch("homeContent", [false])
        return try JSONDecoder().decode(CatList.self, from: data)
    }

    func category(tid: String, page: Int,
                  filters: [String: String] = [:]) async throws -> CatList {
        let data = try await dispatch(
            "categoryContent", [tid, String(page), false, filters])
        return try JSONDecoder().decode(CatList.self, from: data)
    }

    func detail(id: String) async throws -> CatItem? {
        let data = try await dispatch("detailContent", [[id]])
        return try JSONDecoder().decode(CatList.self, from: data).list?.first
    }

    func search(keyword: String, page: Int) async throws -> CatList {
        let data = try await dispatch(
            "searchContent", [keyword, false, String(page)], timeout: 60)
        return try JSONDecoder().decode(CatList.self, from: data)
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
        if result.url.isEmpty {
            throw JSError.message("Python 源未返回播放地址")
        }
        return result
    }

    func localProxy(params: [String: String]) async throws
        -> (status: Int, contentType: String, body: Data, headers: [String: String]) {
        let data = try await dispatch("localProxy", [params])
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let b64 = obj["bodyBase64"] as? String
        else { throw JSError.message("Python 源 localProxy 返回形态不对") }
        return (status: (obj["status"] as? NSNumber)?.intValue ?? 200,
                contentType: (obj["contentType"] as? String) ?? "application/octet-stream",
                body: Data(base64Encoded: b64) ?? Data(),
                headers: ((obj["headers"] as? [String: Any]) ?? [:]).mapValues { "\($0)" })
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
        if fm.fileExists(atPath: bundled + "/host_bridge.py"),
           fm.fileExists(atPath: bundled + "/base/spider.py") {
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
        # 最小试验不带 lxml/bs4：原样回字符串。
        # 用 self.html(x).xpath(...) 的源在此形态下不可用，须带纯 Python 解析库。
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

    /// 启用的源（供首页/搜索接线用；本片只落导入与存储）。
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
                Text("源文件存 Documents/PySpiders，同名导入即更新。停用的源不参与后续接线；删除左滑。")
            }

            Section("已导入（\(spiders.count)）") {
                if spiders.isEmpty {
                    Text("还没有 Python 源，点上方导入。")
                        .foregroundStyle(.secondary)
                }
                ForEach(spiders) { spider in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(spider.fileName).lineLimit(1)
                            Text(detailLine(spider))
                                .font(.caption).foregroundStyle(.secondary)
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
        .fileImporter(
            isPresented: $picking,
            // 部分文件提供方把 .py 标成纯文本，一并放行后按扩展名过滤
            allowedContentTypes: [.pythonScript, .plainText],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                let outcome = PySpiderStore.importFiles(urls)
                var lines: [String] = []
                if !outcome.imported.isEmpty {
                    lines.append("已导入 \(outcome.imported.count) 个："
                                 + outcome.imported.joined(separator: "、"))
                }
                lines.append(contentsOf: outcome.notes)
                status = lines.isEmpty ? "没有导入任何文件" : lines.joined(separator: "\n")
            case .failure(let error):
                status = "导入取消或失败：\(error.localizedDescription)"
            }
            reload()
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
