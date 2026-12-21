import Foundation
import Darwin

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
        // CI 布局（见 cpython-trial/ci-fetch-python.snippet.yml）：
        // python/lib/python3.13 标准库、app/ 放 host_bridge + base/
        setenv("PYTHONHOME", resourcePath + "/python", 1)
        setenv("PYTHONPATH", resourcePath + "/app", 1)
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
