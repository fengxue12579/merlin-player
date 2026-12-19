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
    private var waiters: [(moduleId: String, cont: CheckedContinuation<Void, Never>)] = []
    private var poisoned: [String: Date] = [:]   // "runKey|entry" -> 解毒时刻
    private let maxGlobal = 24
    private let maxPerModule = 8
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
    func acquire(moduleId: String) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if waiters.isEmpty && running < maxGlobal && (perModule[moduleId] ?? 0) < maxPerModule {
                running += 1
                perModule[moduleId, default: 0] += 1
                lock.unlock()
                cont.resume()
            } else {
                waiters.append((moduleId, cont))
                lock.unlock()
            }
        }
    }
    func release(moduleId: String) {
        lock.lock()
        running -= 1
        perModule[moduleId, default: 1] -= 1
        var wake: [CheckedContinuation<Void, Never>] = []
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
        wake.forEach { $0.resume() }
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
    func call<T: Decodable>(_ entry: String, params: [String: Any], forceRefresh: Bool = false) async throws -> T {
        let json: String
        do { json = try await run(entry: entry, params: params, forceRefresh: forceRefresh) }
        catch { throw JSError.message(Self.sanitizeError(error.localizedDescription)) }
        guard let data = json.data(using: .utf8) else { throw JSError.message("返回为空") }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch {
            // P1-宿1/宿7：报字段错误，不再附原始回包（可能含签名直链/token）
            throw JSError.message("\(entry) 返回格式不对: \(Self.sanitizeError(error.localizedDescription))")
        }
    }

    // P1-宿7：错误信息脱敏——URL 只留 scheme://host，敏感参数/Bearer 值打码
    static func sanitizeError(_ msg: String) -> String {
        var out = msg
        let subs: [(String, String)] = [
            (#"https?://([^/\s"']+)\S*"#, "https://$1/…"),
            (#"(?i)(token|cookie|sign|signature|api[_-]?key|password|secret|authorization)(\s*[:=]\s*)[^\s&"',}]+"#, "$1$2***"),
            (#"(?i)bearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer ***"),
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
    func meta() async throws -> (id: String, name: String, version: String, icon: String?, configSchemaJSON: String?, capabilities: [String]?, envPaths: [String]?, readme: String?) {
        let json = try await run(entry: "__meta", params: [:])
        let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        guard let id = obj["id"] as? String, !id.isEmpty,
              let name = obj["name"] as? String, !name.isEmpty else {
            throw JSError.message("模块 meta 无效（需要 apiVersion:3 + type:source + meta.id/name）")
        }
        // P1-宿6：meta.id 限定字符集（字母数字 . _ -，1-128，不以点起止、无连续点），
        // 防 id 含路径/分隔符污染 KV 键与配置键跨模块串扰
        let idOK = id.count <= 128 && !id.hasPrefix(".") && !id.hasSuffix(".")
            && !id.contains("..")
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
        guard idOK else {
            throw JSError.message("meta.id 不合法: \(id)（只许字母数字 . _ -，长度 1-128，不以点起止）")
        }
        var schemaJSON: String?
        if let schema = obj["configSchema"], !(schema is NSNull),
           let data = try? JSONSerialization.data(withJSONObject: schema) {
            schemaJSON = String(data: data, encoding: .utf8)
        }
        // capabilities 校验：声明了就必须在白名单内且函数真实存在；personCredits 须同声明 detail
        var caps: [String]?
        if let raw = obj["capabilities"], !(raw is NSNull) {
            guard let list = raw as? [String] else { throw JSError.message("capabilities 必须是字符串数组") }
            let allowed: Set<String> = ["home", "category", "search", "detail", "resolve", "lyrics", "lazyImage", "person", "personCredits"]
            let present = Set((obj["present"] as? [String]) ?? [])
            for c in list {
                if !allowed.contains(c) { throw JSError.message("capabilities 含不支持的入口: \(c)") }
                if !present.contains(c) { throw JSError.message("capabilities 声明了 \(c) 但模块没有该函数") }
            }
            if list.contains("personCredits") && !list.contains("detail") {
                throw JSError.message("声明 personCredits 必须同时声明 detail")
            }
            caps = list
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
        return (id, name, (obj["version"] as? String) ?? "1.0.0", obj["icon"] as? String, schemaJSON, caps, envPaths, obj["readme"] as? String)
    }

    // MARK: - 核心执行
    private func run(entry: String, params: [String: Any], forceRefresh: Bool = false) async throws -> String {
        let module = self.module
        // probe 占位 id 按代码哈希区分，毒化/限流不误伤其他模块导入（P0-9）
        let runKey = module.id == "probe" ? "probe:" + HamoFile.sha256(module.code) : module.id
        // lazyImage 不毒化：一张封面超时不能连坐整屏封面，靠并发上限+30 秒分档 bound
        let poisonable = entry != "lazyImage"
        if poisonable, let left = JSRunLimiter.shared.poisonRemaining(moduleId: runKey, entry: entry) {
            throw JSError.message("模块上次执行超时仍未恢复，已暂停重试（约 \(Int(left.rounded())) 秒后再试）")
        }
        await JSRunLimiter.shared.acquire(moduleId: runKey)
        // 排队期间同入口可能刚超时被毒化，拿到名额后再查一次（P0-9）
        if poisonable, let left = JSRunLimiter.shared.poisonRemaining(moduleId: runKey, entry: entry) {
            JSRunLimiter.shared.release(moduleId: runKey)
            throw JSError.message("模块上次执行超时仍未恢复，已暂停重试（约 \(Int(left.rounded())) 秒后再试）")
        }
        let token = JSCallToken()
        // 超时分档（P0-9）：meta 10 秒、封面 lazyImage 30 秒、其余入口 90 秒
        let timeout: TimeInterval = entry == "__meta" ? 10 : (entry == "lazyImage" ? 30 : 90)
        return try await withCheckedThrowingContinuation { cont in
            let queue: DispatchQueue = DispatchQueue(label: "js.host.\(module.id)")
            queue.async(execute: DispatchWorkItem {
                let lock = NSLock()
                var finished = false
                let finish2: (Result<String, Error>, Bool) -> Void = { r, timedOut in
                    lock.lock()
                    if finished { lock.unlock(); return }
                    finished = true
                    lock.unlock()
                    // 结束/超时即取消令牌：迟到桥调用与回调投递全被拦（P0-9）
                    token.cancel()
                    if timedOut && poisonable { JSRunLimiter.shared.poison(moduleId: runKey, entry: entry) }
                    JSRunLimiter.shared.release(moduleId: runKey)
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
                let isMeta = entry == "__meta"
                self.installBridges(ctx: ctx, queue: queue, token: token, allowNetwork: !isMeta)
                ctx.evaluateScript(Self.shim)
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
                let cfgJSON = (try? JSONSerialization.data(withJSONObject: cfgObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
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
                                guard let paramsJSON = (try? JSONSerialization.data(withJSONObject: params))
                    .flatMap({ String(data: $0, encoding: .utf8) }) else {
                    finish(.failure(JSError.message("params 序列化失败")))
                    return
                }
                let script: String
                if entry == "__meta" {
                    script = """
                    (function(){
                      var h = globalThis.hawk;
                      if (!h || h.apiVersion !== 3 || h.type !== 'source') throw new Error('不是 apiVersion 3 source 模块');
                      var names=['home','category','search','detail','resolve','lyrics','lazyImage','person','personCredits'];
                      var present=names.filter(function(n){return typeof h[n]==='function';});
                      return JSON.stringify({id:h.meta.id, name:h.meta.name, version:h.meta.version, icon:h.meta.icon||null, configSchema:h.configSchema||null, capabilities:h.capabilities||null, env:h.env||null, readme:(h.meta&&h.meta.readme)||h.readme||null, present:present});
                    })()
                    """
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
                let allowedEntries: Set<String> = ["home", "category", "search", "detail", "resolve", "lyrics", "lazyImage", "person", "personCredits", "__meta"]
                guard allowedEntries.contains(entry) else {
                    finish(.failure(JSError.message("入口不合法: \(entry)")))
                    return
                }
                let entryJSON = (try? JSONSerialization.data(withJSONObject: entry, options: [.fragmentsAllowed]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
                script = """
                (async function(){
                  var h = globalThis.hawk;
                  var __entry = \(entryJSON);
                  if (!h || typeof h[__entry] !== 'function') throw new Error('模块没有 ' + __entry + ' 入口');
                  var params = \(paramsJSON);
                  globalThis.__merlinForceRefresh = \(forceRefresh ? "true" : "false");
                  var context = {config:__config, instanceId:'default', requestId:'\(UUID().uuidString)', forceRefresh:\(forceRefresh ? "true" : "false")};
                  var r = await h[__entry](params, context);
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

    // MARK: - 原生桥
    private func installBridges(ctx: JSContext, queue: DispatchQueue, token: JSCallToken, allowNetwork: Bool) {
        let moduleId = module.id
        let moduleVersion = module.version
        // __native(name, payloadJSON, callback) callback(errString, resultJSON)
        let native: @convention(block) (String, String, JSValue) -> Void = { name, payload, cb in
            let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] ?? [:]
            func done(_ err: String?, _ result: Any?, sync: Bool = false) {
                let deliver = {
                    // P0-9：超时/结束后异步回调直接丢弃，不再唤醒 JS；
                    // 同步桥（JS 正等返回值）回取消错误让其抛错收尾
                    if token.isCancelled && !sync { return }
                    var args: [Any] = []
                    if token.isCancelled { args.append("执行已取消（超时）") }
                    else if let err { args.append(err) }
                    else { args.append(NSNull()) }
                    if let result,
                       let data = try? JSONSerialization.data(withJSONObject: result),
                       let s = String(data: data, encoding: .utf8) {
                        args.append(s)
                    } else {
                        args.append(NSNull())
                    }
                    cb.call(withArguments: args)
                }
                if sync { deliver() } else { queue.async(execute: deliver) }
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
                Self.http(obj, moduleId: moduleId) { err, res in done(err, res) }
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
                    DispatchQueue.main.async {
                        guard !token.isCancelled else { return }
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
                    guard let vc = Self.topViewController() else {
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
                Self.http(dl, moduleId: moduleId) { err, res in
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
                NSLog("[JS %@] %@", moduleId, String(describing: obj["msg"] ?? ""))
                done(nil, ["ok": true], sync: true)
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

    private static func http(_ o: [String: Any], moduleId: String, completion: @escaping (String?, Any?) -> Void) {
        guard let urlStr = o["url"] as? String, var comps = URLComponents(string: urlStr) else {
            completion("URL 无效", nil); return
        }
        if let params = o["params"] as? [String: Any], !params.isEmpty {
            var items = comps.queryItems ?? []
            for (k, v) in params {
                if let arr = v as? [Any] {
                    for e in arr { items.append(URLQueryItem(name: k, value: "\(e)")) }
                } else if v is [String: Any],
                          let d = try? JSONSerialization.data(withJSONObject: v),
                          let s = String(data: d, encoding: .utf8) {
                    items.append(URLQueryItem(name: k, value: s))
                } else if !(v is NSNull) {
                    items.append(URLQueryItem(name: k, value: "\(v)"))
                }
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
            for (k, v) in headers { req.setValue("\(v)", forHTTPHeaderField: k) }
        }
        if let data = o["data"] {
            if let s = data as? String {
                if (o["dataEncoding"] as? String) == "base64" {
                    req.httpBody = Data(base64Encoded: s)
                } else {
                    req.httpBody = s.data(using: .utf8)
                }
            } else if (req.value(forHTTPHeaderField: "Content-Type") ?? "").contains("application/x-www-form-urlencoded"),
                      let dict = data as? [String: Any] {
                let body = dict.map { k, v in
                    "\(k.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? k)=\("\(v)".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "\(v)")"
                }.joined(separator: "&")
                req.httpBody = body.data(using: .utf8)
            } else if let d = try? JSONSerialization.data(withJSONObject: data) {
                req.httpBody = d
                if req.value(forHTTPHeaderField: "Content-Type") == nil {
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            }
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
            let delegate = HTTPStreamDelegate(limit: limit, limitError: limitError,
                                              timeout: req.timeoutInterval,
                                              moduleId: moduleId, useCookies: useCookies) { err, http, body in
                if let err { completion(err, nil); return }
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

    /// 域名解析后校验：全部 A/AAAA 任一落内网/回环即拒绝；解析失败/超时失败关闭
    /// （与 URLSession 自身解析失败同口径，不放行未校验域名）。
    static func resolveAndCheck(host: String, deadline: TimeInterval,
                                completion: @escaping (String?) -> Void) {
        let lock = NSLock()
        var done = false
        let finish: (String?) -> Void = { err in
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            lock.unlock()
            completion(err)
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(deadline, 1)) {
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
        private let timeout: TimeInterval
        private let completion: (String?, HTTPURLResponse?, Data) -> Void
        private var session: URLSession?
        private var buffer = Data()
        private var response: HTTPURLResponse?
        private var storedError: String?
        private var redirectCount = 0
        private var finished = false
        private let lock = NSLock()

        private let moduleId: String
        private let useCookies: Bool
        init(limit: Int, limitError: String, timeout: TimeInterval,
             moduleId: String = "", useCookies: Bool = false,
             completion: @escaping (String?, HTTPURLResponse?, Data) -> Void) {
            self.limit = limit
            self.limitError = limitError
            self.timeout = timeout
            self.moduleId = moduleId
            self.useCookies = useCookies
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
            lock.lock()
            redirectCount += 1
            let count = redirectCount
            lock.unlock()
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
            lock.unlock()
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
      if (typeof globalThis.URL !== 'function') {
        function parseURL(u) {
          var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)?(\/\/[^/?#]*)?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(String(u));
          return {protocol: m[1] || '', host: (m[2] || '').slice(2), pathname: m[3] || '',
                  search: m[4] || '', hash: m[5] || ''};
        }
        globalThis.URLSearchParams = function(init) {
          this._pairs = [];
          var self = this;
          if (typeof init === 'string') {
            init.replace(/^\?/, '').split('&').forEach(function(p) {
              if (!p) return;
              var i = p.indexOf('=');
              self._pairs.push([decodeURIComponent((i < 0 ? p : p.slice(0, i)).replace(/\+/g, ' ')),
                                decodeURIComponent((i < 0 ? '' : p.slice(i + 1)).replace(/\+/g, ' '))]);
            });
          } else if (init && typeof init === 'object') {
            Object.keys(init).forEach(function(k) { self._pairs.push([k, String(init[k])]); });
          }
        };
        URLSearchParams.prototype.get = function(k) {
          for (var i = 0; i < this._pairs.length; i++) if (this._pairs[i][0] === k) return this._pairs[i][1];
          return null;
        };
        URLSearchParams.prototype.getAll = function(k) {
          return this._pairs.filter(function(p) { return p[0] === k; }).map(function(p) { return p[1]; });
        };
        URLSearchParams.prototype.has = function(k) { return this.get(k) !== null; };
        URLSearchParams.prototype.set = function(k, v) {
          this.delete(k); this._pairs.push([k, String(v)]);
        };
        URLSearchParams.prototype.append = function(k, v) { this._pairs.push([k, String(v)]); };
        URLSearchParams.prototype.delete = function(k) {
          this._pairs = this._pairs.filter(function(p) { return p[0] !== k; });
        };
        URLSearchParams.prototype.forEach = function(fn) {
          this._pairs.forEach(function(p) { fn(p[1], p[0]); });
        };
        URLSearchParams.prototype.toString = function() {
          return this._pairs.map(function(p) {
            return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
          }).join('&');
        };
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
            // 处理 ../ 与 ./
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
      function call(name, payload){
        return new Promise(function(resolve, reject){
          __native(name, JSON.stringify(payload || {}), function(err, res){
            if (err) reject(new Error(String(err)));
            else resolve(res ? JSON.parse(res) : null);
          });
        });
      }
      function httpReq(o){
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
        download: function(url, o){ o = o || {}; o.url = url; return call('httpDownload', o); }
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
        function decodeEntities(s){
          return String(s).replace(/&(#x?[0-9a-fA-F]+|[a-zA-Z]+);/g, function(m, e){
            if (e[0] === '#') {
              var code = (e[1] === 'x' || e[1] === 'X') ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
              return isNaN(code) ? m : String.fromCharCode(code);
            }
            return {amp:'&',lt:'<',gt:'>',quot:'"',apos:"'",nbsp:' '}[e] || m;
          });
        }
        function parse(html){
          var root = {tag:'#root', attrs:{}, children:[], parent:null};
          var stack = [root];
          var re = /<!--[\s\S]*?-->|<!\[CDATA\[([\s\S]*?)\]\]>|<(\/?)([a-zA-Z][\w:-]*)((?:\s+[\w:-]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*(\/?)>|([^<]+)/g;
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
            var attrs = {};
            var attrRe = /([\w:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
            var am;
            while ((am = attrRe.exec(m[4] || '')) !== null) {
              attrs[am[1].toLowerCase()] = decodeEntities(am[2] !== undefined ? am[2] : (am[3] !== undefined ? am[3] : (am[4] !== undefined ? am[4] : '')));
            }
            var node = {tag:tag, attrs:attrs, children:[], parent:top};
            top.children.push(node);
            if (tag === 'script' || tag === 'style') {
              var close = html.toLowerCase().indexOf('</' + tag, re.lastIndex);
              if (close >= 0) {
                node.children.push({tag:'#text', text:html.slice(re.lastIndex, close), attrs:{}, children:[], parent:node});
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
        function outerHtml(node){
          if (node.tag === '#text') return node.text;
          if (node.tag === '#root') return node.children.map(outerHtml).join('');
          var a = Object.keys(node.attrs).map(function(k){ return ' ' + k + '="' + node.attrs[k] + '"'; }).join('');
          return '<' + node.tag + a + '>' + node.children.map(outerHtml).join('') + '</' + node.tag + '>';
        }
        function matchSimple(node, sel){
          if (node.tag === '#text' || node.tag === '#root') return false;
          var rest = sel;
          var notM = rest.match(/:not\(([^)]+)\)/);
          if (notM) { if (matchSimple(node, notM[1])) return false; rest = rest.replace(notM[0], ''); }
          var hasM = rest.match(/:has\(([^)]+)\)/);
          if (hasM) { if (!queryAll([node], hasM[1]).length) return false; rest = rest.replace(hasM[0], ''); }
          var containsM = rest.match(/:contains\(([^)]+)\)/);
          if (containsM) {
            var needle = containsM[1].replace(/^['"]|['"]$/g, '');
            if (textOf(node).indexOf(needle) < 0) return false;
            rest = rest.replace(containsM[0], '');
          }
          var nthM = rest.match(/:nth-child\((\d+)\)/);
          if (nthM) {
            if (!node.parent) return false;
            var sibs = node.parent.children.filter(function(c){ return c.tag !== '#text'; });
            if (sibs.indexOf(node) !== parseInt(nthM[1], 10) - 1) return false;
            rest = rest.replace(nthM[0], '');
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
                var want = (t[5] || '').replace(/^['"]|['"]$/g, '');
                if (t[4] === '=' && v !== want) return false;
                if (t[4] === '*=' && v.indexOf(want) < 0) return false;
                if (t[4] === '^=' && v.indexOf(want) !== 0) return false;
                if (t[4] === '$=' && v.slice(-want.length) !== want) return false;
                if (t[4] === '~=' && v.split(/\s+/).indexOf(want) < 0) return false;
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
        function queryAll(roots, selector){
          var groups = selector.split(',').map(function(s){ return s.trim(); }).filter(Boolean);
          var result = [];
          groups.forEach(function(group){
            var parts = group.split(/\s*>\s*|\s+/).filter(Boolean);
            var childFlags = [];
            var tokens = group.match(/[^>\s]+|>/g) || [];
            parts = []; var pendingChild = false;
            tokens.forEach(function(tok){
              if (tok === '>') { pendingChild = true; }
              else { parts.push(tok); childFlags.push(pendingChild); pendingChild = false; }
            });
            var current = roots;
            parts.forEach(function(part, idx){
              var next = [];
              current.forEach(function(base){
                var pool = (idx > 0 && childFlags[idx])
                  ? base.children.filter(function(c){ return c.tag !== '#text'; })
                  : descendants(base, []);
                pool.forEach(function(n){ if (matchSimple(n, part) && next.indexOf(n) < 0) next.push(n); });
              });
              current = next;
            });
            current.forEach(function(n){ if (result.indexOf(n) < 0) result.push(n); });
          });
          return result;
        }
        function wrap(nodes, root){
          var sel = function(arg){
            if (typeof arg === 'string') return wrap(queryAll([root], arg), root);
            if (Array.isArray(arg)) return wrap(arg, root);
            if (arg && arg.tag) return wrap([arg], root);
            return wrap([], root);
          };
          Object.defineProperty(sel, 'length', {value: nodes.length});
          sel.find = function(s){ return wrap(queryAll(nodes, s), root); };
          sel.first = function(){ return wrap(nodes.slice(0, 1), root); };
          sel.last = function(){ return wrap(nodes.slice(-1), root); };
          sel.eq = function(i){ return wrap(i < 0 ? nodes.slice(i, i + 1 || undefined) : nodes.slice(i, i + 1), root); };
          sel.get = function(i){ return i === undefined ? nodes.slice() : nodes[i < 0 ? nodes.length + i : i]; };
          sel.toArray = function(){ return nodes.slice(); };
          sel.text = function(){ return nodes.map(function(n){ return textOf(n); }).join(''); };
          sel.ownText = function(){ return nodes.map(function(n){ return textOf(n, true); }).join(''); };
          sel.attr = function(name){ return nodes.length ? nodes[0].attrs[name.toLowerCase()] : undefined; };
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
            return { get: function(){ return out; }, length: out.length };
          };
          sel.root = function(){ return wrap([root], root); };
          return sel;
        }
        return {
          load: function(htmlText, opts){
            var root = parse(String(htmlText || ''));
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
        guard let raw = defaults.dictionary(forKey: key(module, "cache", k))
                ?? defaults.dictionary(forKey: legacyKey(module, "cache", k)) else { return nil }
        guard let exp = raw["exp"] as? Double, exp > Date().timeIntervalSince1970 else {
            cacheDelete(module, k)
            return nil
        }
        guard let json = raw["json"] as? String,
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        else { return nil }
        return obj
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
        // storage 可能存 token：走 Keychain（get 自动迁移旧 UserDefaults 明文并删键）
        guard let json = CredentialStore.get(key(module, "storage", k))
                ?? CredentialStore.get(legacyKey(module, "storage", k)),
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        else { return nil }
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
        if !ok { NSLog("[KVStore] storage keychain write failed module=%@", module) }
        defaults.removeObject(forKey: legacyKey(module, "storage", k))
        return ok
    }
    func storageDelete(_ module: String, _ k: String) {
        CredentialStore.delete(key(module, "storage", k))
        CredentialStore.delete(legacyKey(module, "storage", k))
    }
    func storageClear(_ module: String) {
        clearPrefix("kv.\(escaped(module)).storage.")
        clearPrefix("kv.\(module).storage.")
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
