import Foundation
import JavaScriptCore
import CommonCrypto

enum JSError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

/// Hamo 协议 (apiVersion 3) JS 宿主：每次调用新建 JSContext，顶层代码重跑，
/// 状态走 $cache/$storage（UserDefaults，按模块隔离）。
final class JSModuleHost {
    let module: JSModule
    init(module: JSModule) { self.module = module }

    // MARK: - 对外入口
    func call<T: Decodable>(_ entry: String, params: [String: Any]) async throws -> T {
        let json = try await run(entry: entry, params: params)
        guard let data = json.data(using: .utf8) else { throw JSError.message("返回为空") }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw JSError.message("返回格式不对: \(error.localizedDescription)\n\(String(json.prefix(300)))") }
    }

    func meta() async throws -> (id: String, name: String, version: String, icon: String?) {
        let json = try await run(entry: "__meta", params: [:])
        let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        guard let id = obj["id"] as? String, !id.isEmpty,
              let name = obj["name"] as? String, !name.isEmpty else {
            throw JSError.message("模块 meta 无效（需要 apiVersion:3 + type:source + meta.id/name）")
        }
        return (id, name, (obj["version"] as? String) ?? "1.0.0", obj["icon"] as? String)
    }

    // MARK: - 核心执行
    private func run(entry: String, params: [String: Any]) async throws -> String {
        let module = self.module
        return try await withCheckedThrowingContinuation { cont in
            let queue = DispatchQueue(label: "js.host.\(module.id)")
            queue.async {
                let ctx = JSContext()!
                var finished = false
                let finish: (Result<String, Error>) -> Void = { r in
                    if finished { return }
                    finished = true
                    cont.resume(with: r)
                }
                ctx.exceptionHandler = { _, exc in
                    finish(.failure(JSError.message(exc?.toString() ?? "JS 异常")))
                }
                self.installBridges(ctx: ctx, queue: queue)
                ctx.evaluateScript(Self.shim)
                ctx.evaluateScript(module.code)
                if let exc = ctx.exception {
                    finish(.failure(JSError.message(exc.toString() ?? "模块加载失败")))
                    return
                }
                let paramsJSON = (try? JSONSerialization.data(withJSONObject: params))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let script: String
                if entry == "__meta" {
                    script = """
                    (function(){
                      var h = globalThis.hawk;
                      if (!h || h.apiVersion !== 3 || h.type !== 'source') throw new Error('不是 apiVersion 3 source 模块');
                      return JSON.stringify({id:h.meta.id, name:h.meta.name, version:h.meta.version, icon:h.meta.icon||null});
                    })()
                    """
                    if let v = ctx.evaluateScript(script), !v.isUndefined {
                        finish(.success(v.toString() ?? "{}"))
                    } else if let exc = ctx.exception {
                        finish(.failure(JSError.message(exc.toString() ?? "meta 读取失败")))
                    }
                    return
                }
                script = """
                (async function(){
                  var h = globalThis.hawk;
                  if (!h || typeof h['\(entry)'] !== 'function') throw new Error('模块没有 \(entry) 入口');
                  var params = \(paramsJSON);
                  var context = {config:{}, instanceId:'default', requestId:'r'+Date.now(), forceRefresh:false};
                  var r = await h['\(entry)'](params, context);
                  return JSON.stringify(r === undefined ? null : r);
                })()
                """
                guard let promise = ctx.evaluateScript(script) else {
                    finish(.failure(JSError.message("入口执行失败")))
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
                // 90 秒超时
                queue.asyncAfter(deadline: .now() + 90) {
                    finish(.failure(JSError.message("入口超时（90 秒）")))
                }
            }
        }
    }

    // MARK: - 原生桥
    private func installBridges(ctx: JSContext, queue: DispatchQueue) {
        let moduleId = module.id
        // __native(name, payloadJSON, callback) callback(errString, resultJSON)
        let native: @convention(block) (String, String, JSValue) -> Void = { name, payload, cb in
            let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] ?? [:]
            func done(_ err: String?, _ result: Any?) {
                queue.async {
                    var args: [Any] = [err ?? NSNull()]
                    if let result,
                       let data = try? JSONSerialization.data(withJSONObject: result),
                       let s = String(data: data, encoding: .utf8) {
                        args.append(s)
                    } else {
                        args.append(NSNull())
                    }
                    cb.call(withArguments: args)
                }
            }
            switch name {
            case "http":
                Self.http(obj) { err, res in done(err, res) }
            case "sleep":
                let ms = min(max((obj["ms"] as? NSNumber)?.doubleValue ?? 0, 0), 60000)
                queue.asyncAfter(deadline: .now() + ms / 1000) { done(nil, ["ok": true]) }
            case "cacheGet":
                done(nil, ["value": KVStore.shared.cacheGet(moduleId, obj["key"] as? String ?? "") ?? NSNull()])
            case "cacheSet":
                KVStore.shared.cacheSet(moduleId, obj["key"] as? String ?? "",
                                        obj["value"], ttl: (obj["ttl"] as? NSNumber)?.doubleValue ?? 3600)
                done(nil, ["ok": true])
            case "cacheDelete":
                KVStore.shared.cacheDelete(moduleId, obj["key"] as? String ?? "")
                done(nil, ["ok": true])
            case "cacheClear":
                KVStore.shared.cacheClear(moduleId)
                done(nil, ["ok": true])
            case "storageGet":
                done(nil, ["value": KVStore.shared.storageGet(moduleId, obj["key"] as? String ?? "") ?? NSNull()])
            case "storageSet":
                KVStore.shared.storageSet(moduleId, obj["key"] as? String ?? "", obj["value"])
                done(nil, ["ok": true])
            case "storageDelete":
                KVStore.shared.storageDelete(moduleId, obj["key"] as? String ?? "")
                done(nil, ["ok": true])
            case "storageClear":
                KVStore.shared.storageClear(moduleId)
                done(nil, ["ok": true])
            case "crypto":
                done(nil, CryptoBridge.handle(obj))
            case "log":
                print("[JS \(moduleId)] \(obj["msg"] ?? "")")
                done(nil, ["ok": true])
            default:
                done("未知桥: \(name)", nil)
            }
        }
        ctx.setObject(unsafeBitCast(native, to: AnyObject.self), forKeyedSubscript: "__native" as NSString)
    }

    // MARK: - HTTP
    private static func http(_ o: [String: Any], completion: @escaping (String?, Any?) -> Void) {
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
        var req = URLRequest(url: url)
        req.httpMethod = (o["method"] as? String ?? "GET").uppercased()
        req.timeoutInterval = min(max(((o["timeout"] as? NSNumber)?.doubleValue ?? 30000) / 1000, 1), 60)
        if let headers = o["headers"] as? [String: String] {
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        }
        if let data = o["data"] {
            if let s = data as? String {
                if (o["dataEncoding"] as? String) == "base64" {
                    req.httpBody = Data(base64Encoded: s)
                } else {
                    req.httpBody = s.data(using: .utf8)
                }
            } else if let d = try? JSONSerialization.data(withJSONObject: data) {
                req.httpBody = d
                if req.value(forHTTPHeaderField: "Content-Type") == nil {
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        session.dataTask(with: req) { data, resp, err in
            defer { session.finishTasksAndInvalidate() }
            if let err {
                completion(err.localizedDescription, nil); return
            }
            let http = resp as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            var headers: [String: String] = [:]
            http?.allHeaderFields.forEach { headers["\($0.key)"] = "\($0.value)" }
            let body = data ?? Data()
            let type = o["responseType"] as? String ?? "auto"
            var result: [String: Any] = ["status": status, "headers": headers,
                                         "url": resp?.url?.absoluteString ?? urlStr]
            switch type {
            case "base64", "binary":
                result["dataBase64"] = body.base64EncodedString()
            case "text":
                result["data"] = String(data: body, encoding: .utf8) ?? ""
            case "json":
                if let j = try? JSONSerialization.jsonObject(with: body) {
                    result["data"] = j
                } else {
                    completion("JSON 解析失败", nil); return
                }
            default:
                if let j = try? JSONSerialization.jsonObject(with: body) {
                    result["data"] = j
                } else {
                    result["data"] = String(data: body, encoding: .utf8) ?? ""
                }
            }
            completion(nil, result)
        }.resume()
    }

    // MARK: - JS shim
    static let shim = #"""
    (function(){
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
        patch: function(url, data, o){ o = o || {}; o.url = url; o.method = 'PATCH'; if (data !== undefined) o.data = data; return httpReq(o); }
      };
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
          return call('cacheSet', {key: String(key), value: value, ttl: (opts && opts.ttl) || 3600}).then(function(){});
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
          if (opts.forceRefresh) return load();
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
            parts.push(typeof a === 'string' ? a : JSON.stringify(a));
          }
          call('log', {msg: level + ' ' + parts.join(' ')}).catch(function(){});
        };
      }
      globalThis.$log = {log: logFn('log'), debug: logFn('debug'), info: logFn('info'), warn: logFn('warn'), error: logFn('error')};
      globalThis.console = globalThis.$log;
      globalThis.$toast = {
        show: function(){ return Promise.resolve(true); },
        success: function(){ return Promise.resolve(true); },
        error: function(){ return Promise.resolve(true); }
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
        c.aes = {
          encrypt: function(data, opts){ return sync('aesEncrypt', {data: bytesArg(data), opts: opts || {}}); },
          decrypt: function(data, opts){ return sync('aesDecrypt', {data: bytesArg(data), opts: opts || {}}); }
        };
        return c;
      })();
    })();
    """#
}

// MARK: - KV 存储
final class KVStore {
    static let shared = KVStore()
    private let defaults = UserDefaults.standard
    private func key(_ module: String, _ kind: String, _ k: String) -> String { "kv.\(module).\(kind).\(k)" }

    func cacheGet(_ module: String, _ k: String) -> Any? {
        guard let raw = defaults.dictionary(forKey: key(module, "cache", k)),
              let exp = raw["exp"] as? Double, exp > Date().timeIntervalSince1970,
              let json = raw["json"] as? String,
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        else { return nil }
        return obj
    }
    func cacheSet(_ module: String, _ k: String, _ value: Any?, ttl: Double) {
        if ttl <= 0 { cacheDelete(module, k); return }
        guard let value, !(value is NSNull),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return }
        defaults.set(["exp": Date().timeIntervalSince1970 + ttl, "json": json],
                     forKey: key(module, "cache", k))
    }
    func cacheDelete(_ module: String, _ k: String) { defaults.removeObject(forKey: key(module, "cache", k)) }
    func cacheClear(_ module: String) { clearPrefix("kv.\(module).cache.") }
    func storageGet(_ module: String, _ k: String) -> Any? {
        guard let json = defaults.string(forKey: key(module, "storage", k)),
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        else { return nil }
        return obj
    }
    func storageSet(_ module: String, _ k: String, _ value: Any?) {
        guard let value, !(value is NSNull),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return }
        defaults.set(json, forKey: key(module, "storage", k))
    }
    func storageDelete(_ module: String, _ k: String) { defaults.removeObject(forKey: key(module, "storage", k)) }
    func storageClear(_ module: String) { clearPrefix("kv.\(module).storage.") }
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
                let out = digest(alg, data)
                return ["value": encode(out, opts["output"] as? String ?? "hex")]
            case "encode":
                let data = try bytes(o["data"])
                return ["value": encode(data, opts["output"] as? String ?? "hex")]
            case "random":
                let count = min(max((o["count"] as? NSNumber)?.intValue ?? 16, 1), 65536)
                var buf = [UInt8](repeating: 0, count: count)
                _ = SecRandomCopyBytes(kSecRandomDefault, count, &buf)
                return ["value": encode(Data(buf), opts["output"] as? String ?? "hex")]
            case "hmac":
                let alg = o["alg"] as? String ?? "sha256"
                let data = try bytes(o["data"])
                let key = try bytes(o["key"])
                return ["value": encode(hmac(alg, key: key, data: data), opts["output"] as? String ?? "hex")]
            case "aesEncrypt", "aesDecrypt":
                let data = try bytes(o["data"])
                let out = try aes(data, opts: opts, encrypt: op == "aesEncrypt")
                return ["value": encode(out, opts["output"] as? String ?? "base64")]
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

    static func digest(_ alg: String, _ data: Data) -> Data {
        var out: [UInt8]
        switch alg {
        case "sha1":
            out = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(data.count), &out) }
        case "sha256":
            out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &out) }
        case "sha512":
            out = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA512($0.baseAddress, CC_LONG(data.count), &out) }
        default:
            out = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG(data.count), &out) }
        }
        return Data(out)
    }

    static func hmac(_ alg: String, key: Data, data: Data) -> Data {
        let algo: CCHmacAlgorithm
        let len: Int
        switch alg {
        case "sha1": algo = CCHmacAlgorithm(kCCHmacAlgSHA1); len = Int(CC_SHA1_DIGEST_LENGTH)
        case "sha512": algo = CCHmacAlgorithm(kCCHmacAlgSHA512); len = Int(CC_SHA512_DIGEST_LENGTH)
        case "md5": algo = CCHmacAlgorithm(kCCHmacAlgMD5); len = Int(CC_MD5_DIGEST_LENGTH)
        default: algo = CCHmacAlgorithm(kCCHmacAlgSHA256); len = Int(CC_SHA256_DIGEST_LENGTH)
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
        let iv = (try? bytes(opts["iv"])) ?? Data()
        let mode = (opts["mode"] as? String ?? "CBC").uppercased()
        let padding = (opts["padding"] as? String ?? "PKCS7").uppercased()
        var options: CCOptions = 0
        if padding != "NONE" && mode != "CTR" { options |= CCOptions(kCCOptionPKCS7Padding) }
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
}
