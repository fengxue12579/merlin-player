import Foundation
import Network
import CommonCrypto

/// 内嵌 Node 猫源：下载 index.js（MD5 校验）后在 App 内跑，
/// 壳子契约经沙箱实测：注入 catDartServerPort/catServerFactory、
/// DEV_HTTP_PORT=9988、NODE_PATH=数据目录、require 后显式 start(profile)。
/// 脚本更新/切换须重启 App（Node 一生一次）。
@MainActor
final class CatNode: ObservableObject {
    static let shared = CatNode()
    @Published var status = "未启动"
    @Published var running = false
    private var started = false
    private var listener: NWListener?

    static let md5URL = "https://raw.githubusercontent.com/fiihxrt/cat/refs/heads/main/index.js.md5"
    static let jsURL = "https://raw.githubusercontent.com/fiihxrt/cat/refs/heads/main/index.js"
    static let base = "http://127.0.0.1:9988"

    private var dataDir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CatNode")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func importAndStart(md5Address: String) async {
        status = "下载脚本中…"
        do {
            let md5Text = try await fetchText(md5Address.isEmpty ? Self.md5URL : md5Address)
            let expected = md5Text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let md5Addr = md5Address.isEmpty ? Self.md5URL : md5Address
            let jsAddr = md5Addr.hasSuffix(".md5") ? String(md5Addr.dropLast(4)) : Self.jsURL
            let js = try await fetchData(jsAddr)
            guard Self.md5(js) == expected else {
                status = "MD5 校验失败，不启动"
                return
            }
            try js.write(to: dataDir.appendingPathComponent("index.js"), options: .atomic)
            UserDefaults.standard.set(expected, forKey: "cat.md5")
            status = "脚本已下载，启动中…（更新脚本后须重启 App 生效）"
            startNode()
        } catch {
            status = "下载失败：\(error.localizedDescription)"
        }
    }

    func startIfDownloaded() {
        guard !started,
              FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("index.js").path)
        else { return }
        status = "启动中…"
        startNode()
    }

    private func startNode() {
        guard !started else { return }
        started = true
        startMsgServer()
        let dir = dataDir.path
        let profile = UserDefaults.standard.string(forKey: "cat.profile") ?? "undefined"
        let boot = """
        process.env.DEV_HTTP_PORT = '9988';
        process.env.NODE_PATH = \(jsString(dir));
        try { process.chdir(\(jsString(dir))); } catch (e) {}
        globalThis.catDartServerPort = function(){ return 9989; };
        globalThis.catServerFactory = function(handler){ return require('http').createServer(handler); };
        var m = require(\(jsString(dir + "/index.js")));
        var profile;
        try { profile = \(profile); } catch (e) { profile = undefined; }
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
        Promise.resolve(m.start(profile)).catch(function(e){ console.log('cat start error', e); });
        """
        let bootURL = dataDir.appendingPathComponent("boot.js")
        try? boot.write(to: bootURL, atomically: true, encoding: .utf8)
        let thread = Thread {
            var args: [UnsafeMutablePointer<CChar>?] = [
                strdup("node"), strdup(bootURL.path), nil
            ]
            _ = node_start(2, &args)
        }
        thread.stackSize = 2 * 1024 * 1024
        thread.start()
        Task { await pollCheck() }
    }

    private func pollCheck() async {
        for _ in 0..<60 {
            if let url = URL(string: Self.base + "/check"),
               let (data, _) = try? await URLSession.shared.data(from: url),
               String(data: data, encoding: .utf8)?.contains("true") == true {
                running = true
                status = "运行中"
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        status = "启动超时（60 秒未就绪）"
    }

    // msg 服务：收 saveProfile 持久化，其余 action 暂存日志
    private func startMsgServer() {
        guard listener == nil,
              let port = NWEndpoint.Port(rawValue: 9989) else { return }
        let l = try? NWListener(using: .tcp, on: port)
        listener = l
        l?.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global())
            func recv(_ acc: Data) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { data, _, isComplete, _ in
                    var buf = acc
                    if let data { buf.append(data) }
                    let text = String(data: buf, encoding: .utf8) ?? ""
                    var need = -1
                    if let r = text.range(of: "Content-Length:"),
                       let end = text[r.upperBound...].firstIndex(of: "\r") {
                        need = Int(text[r.upperBound..<end].trimmingCharacters(in: .whitespaces)) ?? -1
                    }
                    let bodyStart = text.range(of: "\r\n\r\n")?.upperBound
                    let bodyLen = bodyStart.map { text[$0...].utf8.count } ?? 0
                    if !isComplete && (need < 0 || bodyLen < need) && buf.count < 4_194_304 {
                        recv(buf); return
                    }
                    if let brace = text.firstIndex(of: "{") {
                        let json = String(text[brace...])
                        Task { @MainActor in self?.handleMsg(json) }
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}"
                    conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
            recv(Data())
        }
        l?.start(queue: .global())
    }

    private func handleMsg(_ json: String) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        else { return }
        let action = obj["action"] as? String ?? ""
        if action == "saveProfile", let opt = obj["opt"] {
            // opt 可能是对象，也可能是 JSON 字符串；两种都持久化，
            // 否则网盘（UC/夸克等）配置重启就丢、资源加载不出
            if let s = opt as? String {
                UserDefaults.standard.set(s, forKey: "cat.profile")
            } else if let data = try? JSONSerialization.data(withJSONObject: opt),
                      let s = String(data: data, encoding: .utf8) {
                UserDefaults.standard.set(s, forKey: "cat.profile")
            }
        }
    }

    private func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data()
        let arr = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }
    private func fetchText(_ u: String) async throws -> String {
        String(data: try await fetchData(u), encoding: .utf8) ?? ""
    }
    private func fetchData(_ u: String) async throws -> Data {
        guard let url = URL(string: u) else { throw JSError.message("地址无效") }
        let (data, resp) = try await URLSession.shared.data(from: url)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("HTTP \(http.statusCode)")
        }
        return data
    }
    static func md5(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
