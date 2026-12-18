import Foundation
import Combine

struct ModuleImportResult {
    var title: String
    var isSubscription = false
    var installed = 0
    var updated = 0
    var removed = 0
    var skipped: [String] = []
    var failures: [String] = []
    var summary: String {
        var parts = ["\(title)：新增 \(installed) 个"]
        if updated > 0 { parts.append("更新 \(updated) 个") }
        if removed > 0 { parts.append("移除 \(removed) 个") }
        if !skipped.isEmpty { parts.append("跳过旧版/同版 \(skipped.count) 个") }
        var text = parts.joined(separator: "，")
        if !skipped.isEmpty {
            text += "\n跳过 \(skipped.count) 个（现行版保留，不降版）：\n" + skipped.joined(separator: "\n")
        }
        if !failures.isEmpty {
            text += "\n失败 \(failures.count) 个（旧版保留）：\n" + failures.joined(separator: "\n")
        }
        return text
    }
}

@MainActor
final class ModuleStore: ObservableObject {
    @Published var modules: [JSModule] = []
    @Published var importProgress: String?
    private var importing = false
    private let key = "modules.v1"
    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("modules.json")
    }

    init() { load() }

    func load() {
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([JSModule].self, from: data) {
            modules = list; return
        }
        // 旧版 UserDefaults 迁移
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([JSModule].self, from: data) {
            modules = list; save()
        }
    }
    private func save() {
        if let data = try? JSONEncoder().encode(modules) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
    enum UpsertOutcome {
        case installed
        case updated
        case skipped(existingVersion: String)
    }

    /// 版本比较：容忍 v 前缀、x.y.z、缺段补 0、非数字段按数字前缀+字符串兜底。
    /// 返回 -1（a<b）/ 0（相等）/ 1（a>b）。
    static func compareVersions(_ a: String, _ b: String) -> Int {
        func segments(_ v: String) -> [String] {
            var s = v.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.hasPrefix("v") { s.removeFirst() }
            if s.isEmpty { return ["0"] }
            return s.split(separator: ".").map(String.init)
        }
        // 预发布后缀（-beta 等）单独比：主版本相等时无后缀 > 有后缀
        func splitPre(_ v: String) -> (String, String?) {
            let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let dash = s.firstIndex(of: "-") else { return (s, nil) }
            return (String(s[..<dash]), String(s[s.index(after: dash)...]).lowercased())
        }
        let (mainA, preA) = splitPre(a)
        let (mainB, preB) = splitPre(b)
        func leadingNumber(_ s: String) -> (Int?, String) {
            let digits = s.prefix(while: { $0.isNumber })
            return (Int(digits), String(s.dropFirst(digits.count)))
        }
        let sa = segments(mainA), sb = segments(mainB)
        for i in 0..<max(sa.count, sb.count) {
            let x = i < sa.count ? sa[i] : "0"
            let y = i < sb.count ? sb[i] : "0"
            if x == y { continue }
            let (nx, rx) = leadingNumber(x)
            let (ny, ry) = leadingNumber(y)
            if let nx, let ny {
                if nx != ny { return nx < ny ? -1 : 1 }
                if rx != ry { return rx < ry ? -1 : 1 }
            } else {
                return x < y ? -1 : 1
            }
        }
        switch (preA, preB) {
        case (nil, nil): return 0
        case (nil, _): return 1
        case (_, nil): return -1
        case let (x?, y?): return x == y ? 0 : (x < y ? -1 : 1)
        }
    }

    /// 版本择优落盘：同 id 现行版 >= 传入版时不覆盖（旧不盖新、同版不刷新代码），
    /// 只有传入版严格更高才更新。effectiveVersion 为实际比较口径（订阅取清单/脚本两者较低者）。
    @discardableResult
    func upsertVersioned(_ m: JSModule, effectiveVersion: String? = nil) -> UpsertOutcome {
        let incoming = effectiveVersion ?? m.version
        if let i = modules.firstIndex(where: { $0.id == m.id }) {
            let existing = modules[i]
            guard Self.compareVersions(existing.version, incoming) < 0 else {
                // 同版订阅重导只补订阅归属（长按更新入口/同步删除），不换代码；旧版不认领
                if Self.compareVersions(existing.version, incoming) == 0,
                   let subId = m.subscriptionId {
                    modules[i].subscriptionId = subId
                    modules[i].subscriptionName = m.subscriptionName
                    // 文件/粘贴重导无直链（subscriptionURL=nil）不冲掉已存订阅直链，
                    // 否则长按「更新订阅」入口丢失（FEAT-04 边界）
                    if let url = m.subscriptionURL { modules[i].subscriptionURL = url }
                    save()
                }
                return .skipped(existingVersion: existing.version)
            }
            var next = m
            if next.subscriptionURL == nil, let subId = next.subscriptionId,
               existing.subscriptionId == subId {
                next.subscriptionURL = existing.subscriptionURL
            }
            modules[i] = next
            save()
            return .updated
        }
        modules.append(m)
        save()
        return .installed
    }
    func remove(_ m: JSModule) {
        modules.removeAll { $0.id == m.id }
        save()
    }

    private func probeModule(code: String, sourceURL: String?,
                             subscriptionId: String? = nil,
                             subscriptionName: String? = nil,
                             subscriptionURL: String? = nil) async throws -> JSModule {
        let probe = JSModule(id: "probe", name: "probe", version: "0", icon: nil, code: code, sourceURL: sourceURL)
        let meta = try await JSModuleHost(module: probe).meta()
        return JSModule(id: meta.id, name: meta.name, version: meta.version,
                        icon: meta.icon, code: code, sourceURL: sourceURL, configSchemaJSON: meta.configSchemaJSON,
                        capabilities: meta.capabilities, envPaths: meta.envPaths, readme: meta.readme,
                        subscriptionId: subscriptionId, subscriptionName: subscriptionName,
                        subscriptionURL: subscriptionURL)
    }

    /// 手动单导入与订阅同口径版本择优：旧版/同版不覆盖现行版，明细报跳过。
    func importCode(_ code: String, sourceURL: String?) async throws -> ModuleImportResult {
        let m = try await probeModule(code: code, sourceURL: sourceURL)
        var result = ModuleImportResult(title: m.name)
        switch upsertVersioned(m) {
        case .installed: result.installed = 1
        case .updated: result.updated = 1
        case .skipped(let existing):
            result.skipped.append("\(m.name)（\(m.id)）：现行 v\(existing) ≥ 导入 v\(m.version)，跳过保留现行")
        }
        return result
    }

    private func download(_ urlString: String, maxBytes: Int) async throws -> Data {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil, url.user == nil, url.password == nil else {
            throw JSError.message("链接无效（须为 http/https 直链）")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw JSError.message("下载失败 HTTP \(http.statusCode)")
        }
        guard !data.isEmpty else { throw JSError.message("下载内容为空") }
        guard data.count <= maxBytes else {
            throw JSError.message("文件过大（\(data.count) 字节，上限 \(maxBytes)）")
        }
        return data
    }

    /// 直链导入：自动识别单个 .js 模块与 .hawk 订阅清单（JSON）。
    func importURL(_ urlString: String) async throws -> ModuleImportResult {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = try await download(trimmed, maxBytes: 1_500_000)
        return try await importAny(data: data, sourceURL: trimmed)
    }

    /// 粘贴导入：代码或订阅清单 JSON 均可。
    func importAnyCode(_ text: String) async throws -> ModuleImportResult {
        guard let data = text.data(using: .utf8), !data.isEmpty else {
            throw JSError.message("内容为空")
        }
        guard data.count <= 1_500_000 else {
            throw JSError.message("粘贴内容过大（\(data.count) 字节，上限 1,500,000）")
        }
        return try await importAny(data: data, sourceURL: nil)
    }

    /// 文件/直链/粘贴共用入口：带 schemaVersion+modules 的 JSON 按订阅处理，其余按单模块。
    func importAny(data: Data, sourceURL: String?) async throws -> ModuleImportResult {
        guard data.count <= 1_500_000 else {
            throw JSError.message("文件过大（\(data.count) 字节，上限 1,500,000）")
        }
        guard !importing else { throw JSError.message("正在导入中，请稍候") }
        importing = true
        defer { importing = false; importProgress = nil }
        if Self.looksLikeSubscription(data) {
            return try await importSubscription(data: data, sourceURL: sourceURL)
        }
        guard let code = String(data: data, encoding: .utf8),
              !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw JSError.message("内容不是 UTF-8 文本")
        }
        return try await importCode(code, sourceURL: sourceURL)
    }

    private static func looksLikeSubscription(_ data: Data) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return false
        }
        return obj["schemaVersion"] != nil && obj["modules"] != nil
    }

    private struct SubscriptionManifest: Decodable {
        var schemaVersion: Int
        var id: String
        var name: String
        var modules: [Entry]
        struct Entry: Decodable {
            var id: String
            var name: String
            var type: String
            var version: String
            var url: String
            var apiVersion: Int?
            var category: String?
            var icon: String?
        }
    }

    /// .hawk 订阅：逐项下载+校验脚本 meta.id 与清单一致后才落盘；
    /// 同订阅重导同步新增/更新/删除，失败项保留旧版不误删。
    func importSubscription(data: Data, sourceURL: String?) async throws -> ModuleImportResult {
        guard data.count <= 1_500_000 else {
            throw JSError.message("订阅文件过大（上限 1,500,000 字节）")
        }
        let manifest: SubscriptionManifest
        do {
            manifest = try JSONDecoder().decode(SubscriptionManifest.self, from: data)
        } catch {
            throw JSError.message("订阅清单格式不对：\(error.localizedDescription)")
        }
        let subId = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let subName = manifest.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard manifest.schemaVersion == 1 else {
            throw JSError.message("不支持的订阅 schemaVersion \(manifest.schemaVersion)（只认 1）")
        }
        guard !subId.isEmpty, !subName.isEmpty, !manifest.modules.isEmpty else {
            throw JSError.message("订阅清单缺 id/name/modules")
        }
        guard manifest.modules.count <= 500 else {
            throw JSError.message("订阅模块数超限（\(manifest.modules.count) > 500）")
        }
        var seen = Set<String>()
        for e in manifest.modules {
            let eid = e.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !eid.isEmpty, !e.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !e.type.isEmpty, !e.version.isEmpty, !e.url.isEmpty else {
                throw JSError.message("订阅条目缺必填字段（id/name/type/version/url）")
            }
            guard seen.insert(eid).inserted else {
                throw JSError.message("订阅条目 id 重复：\(eid)")
            }
        }

        var result = ModuleImportResult(title: subName, isSubscription: true)
        var fetched: [(module: JSModule, manifestVersion: String)] = []
        for (index, entry) in manifest.modules.enumerated() {
            importProgress = "导入订阅 \(index + 1)/\(manifest.modules.count)：\(entry.name)"
            let eid = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if entry.type != "source" {
                result.failures.append("\(entry.name)：不支持的类型 \(entry.type)，已跳过")
                continue
            }
            if let api = entry.apiVersion, api != 3 {
                result.failures.append("\(entry.name)：apiVersion \(api) 不支持（只认 3），已跳过")
                continue
            }
            if let cat = entry.category, !["video", "music", "audiobook"].contains(cat) {
                result.failures.append("\(entry.name)：category \(cat) 不合法，已跳过")
                continue
            }
            do {
                // 条目相对 URL 按订阅直链解析；粘贴/文件订阅无基准则逐项报错不猜
                let entryURL: String
                if let u = URL(string: entry.url), u.scheme != nil {
                    entryURL = entry.url
                } else if let sourceURL, let base = URL(string: sourceURL),
                          let resolved = URL(string: entry.url, relativeTo: base)?.absoluteURL {
                    entryURL = resolved.absoluteString
                } else {
                    throw JSError.message("条目 URL 是相对地址且订阅无直链基准：\(entry.url)")
                }
                let codeData = try await download(entryURL, maxBytes: 1_500_000)
                guard let code = String(data: codeData, encoding: .utf8), !code.isEmpty else {
                    throw JSError.message("脚本不是 UTF-8 文本")
                }
                var m = try await probeModule(code: code, sourceURL: entryURL,
                                              subscriptionId: subId, subscriptionName: subName,
                                              subscriptionURL: sourceURL)
                guard m.id == eid else {
                    throw JSError.message("脚本 meta.id \(m.id) 与清单 \(eid) 不一致")
                }
                if m.icon == nil { m.icon = entry.icon }
                fetched.append((module: m, manifestVersion: entry.version))
            } catch {
                result.failures.append("\(entry.name)：\(error.localizedDescription)")
            }
        }
        guard !fetched.isEmpty else {
            throw JSError.message(result.summary)
        }

        // 版本择优：比较口径取清单 version 与脚本 meta.version 较低者，
        // 现行版 >= 该口径即跳过不覆盖（旧订阅重导不降版），逐个报明
        for item in fetched {
            let m = item.module
            let effective = Self.compareVersions(item.manifestVersion, m.version) <= 0
                ? item.manifestVersion : m.version
            switch upsertVersioned(m, effectiveVersion: effective) {
            case .installed: result.installed += 1
            case .updated: result.updated += 1
            case .skipped(let existing):
                result.skipped.append("\(m.name)（\(m.id)）：现行 v\(existing) ≥ 订阅 v\(effective)（清单 v\(item.manifestVersion) / 脚本 v\(m.version)），跳过保留现行")
            }
        }
        // 同步删除：清单里已移除的本订阅模块删掉；清单内失败/跳过项保留旧版
        let manifestIds = Set(manifest.modules.map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) })
        let before = modules.count
        modules.removeAll { $0.subscriptionId == subId && !manifestIds.contains($0.id) }
        result.removed = before - modules.count
        save()
        return result
    }
}
