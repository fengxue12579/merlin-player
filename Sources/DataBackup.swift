import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 播放进度落盘（P1-8：progress.v1 上限）
//
// 旧版各播放页直接改 progress.v1 字典只增不减，长年用无限增长。
// 统一走这里：每次保存打时间戳边车 progress.updated.v1，超上限按
// 最近保存保留、淘汰最久未播的（无时间戳的旧键视为最旧先淘汰，
// 当前正在写的键永不淘汰）。读路径不变，仍读 progress.v1。
enum ProgressStore {
    static let cap = 500
    private static let stampKey = "progress.updated.v1"

    static func save(key: String, seconds: Int) {
        guard !key.isEmpty, seconds > 0 else { return }
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        var stamps = d.dictionary(forKey: stampKey) as? [String: Double] ?? [:]
        dict[key] = seconds
        stamps[key] = Date().timeIntervalSince1970
        prune(dict: &dict, stamps: &stamps, protecting: [key])
        d.set(dict, forKey: SettingsKey.progress)
        d.set(stamps, forKey: stampKey)
    }

    static func remove(key: String) {
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        var stamps = d.dictionary(forKey: stampKey) as? [String: Double] ?? [:]
        dict.removeValue(forKey: key)
        stamps.removeValue(forKey: key)
        d.set(dict, forKey: SettingsKey.progress)
        d.set(stamps, forKey: stampKey)
    }

    /// 启动/记历史时顺手清一遍存量超限（旧版攒下的无时间戳键）。
    /// 历史条目引用的 progressKey（含其下级集键）受保护不淘汰，
    /// 继续观看的续播点不因清理丢失。
    static func pruneIfNeeded(protectingPrefixes: [String] = []) {
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        guard dict.count > cap else { return }
        var stamps = d.dictionary(forKey: stampKey) as? [String: Double] ?? [:]
        let protected = Set(dict.keys.filter { k in
            protectingPrefixes.contains { k == $0 || k.hasPrefix($0 + "|") }
        })
        prune(dict: &dict, stamps: &stamps, protecting: protected)
        d.set(dict, forKey: SettingsKey.progress)
        d.set(stamps, forKey: stampKey)
    }

    private static func prune(dict: inout [String: Int], stamps: inout [String: Double],
                              protecting: Set<String>) {
        guard dict.count > cap else { return }
        let ranked = dict.keys.sorted { a, b in
            let pa = protecting.contains(a), pb = protecting.contains(b)
            if pa != pb { return pa }
            return (stamps[a] ?? 0) > (stamps[b] ?? 0)
        }
        let keep = Set(ranked.prefix(cap))
        dict = dict.filter { keep.contains($0.key) }
        stamps = stamps.filter { keep.contains($0.key) }
    }
}

// MARK: - 选集区间筛选（P1-13）
//
// 各详情选集已是 Lazy 横滚/网格，长剧（几百集）仍要横滑找集。
// 超过一页（50 集）时出区间条 1-50/51-100/…+全部，默认定位到
// 当前集所在区间，只渲染该区间（Lazy 之上再减量）。
enum EpisodeRange {
    static let pageSize = 50
    static func rangeCount(total: Int) -> Int {
        total <= pageSize ? 0 : (total + pageSize - 1) / pageSize
    }
    /// rangeIndex -1 = 全部；越界回全部，不回空（索引 0 条落兜底）。
    static func slice(total: Int, rangeIndex: Int) -> Range<Int> {
        guard total > 0 else { return 0..<0 }
        guard rangeIndex >= 0, rangeIndex < rangeCount(total: total) else { return 0..<total }
        let lo = rangeIndex * pageSize
        return lo..<min(lo + pageSize, total)
    }
}

struct EpisodeRangeBar: View {
    let total: Int
    let current: Int
    @Binding var rangeIndex: Int
    var body: some View {
        let count = EpisodeRange.rangeCount(total: total)
        if count > 0 {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    chip("全部", index: -1)
                    ForEach(0..<count, id: \.self) { i in
                        let r = EpisodeRange.slice(total: total, rangeIndex: i)
                        chip("\(r.lowerBound + 1)-\(r.upperBound)", index: i)
                    }
                }
                .padding(.trailing, 4)
                .horizontalScrollSnapLayout()
            }
            .horizontalScrollSnap()
            .onAppear {
                // 首次出现定位当前集区间；用户选过（>=0 或主动选全部后
                // 由调用方置位）不强改——这里只在未初始化哨兵 -2 时定位
                if rangeIndex == -2 {
                    rangeIndex = min(max(current, 0), total - 1) / EpisodeRange.pageSize
                }
            }
        }
    }
    private func chip(_ label: String, index: Int) -> some View {
        Button(label) { rangeIndex = index }
            .font(.subheadline.weight(rangeIndex == index ? .bold : .regular))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(rangeIndex == index ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card),
                        in: Capsule())
            .foregroundStyle(rangeIndex == index ? .white : .primary)
            .buttonStyle(PressableButtonStyle())
    }
}

// MARK: - 数据备份导出/导入（P1-10 基础版）
//
// 导出：历史/待看/播放进度/非敏感设置/首页编排/订阅清单（名+地址）。
// 不导出任何凭据：TMDB Key、Emby token、网盘 Cookie、env.custom、
// 模块配置（含 secret）一律不进备份文件，导入后需重新登录/填写。
// 导入为合并（不清空现有）：历史按 id 取较新、待看取并集、进度取
// 较大值、设置覆盖同名键；订阅只报清单数量不自动拉取（导入订阅
// 须走媒体库正常入口看权限来源）。加密备份留待后续。
struct MerlinBackup: Codable {
    var schemaVersion: Int
    var exportedAt: Date
    var appVersion: String?
    var history: [HistoryEntry]
    var watchlistTitles: [String]
    var watchlistItems: [TMDBItem]
    var watchlistModule: [WatchlistStore.ModuleEntry]
    var progress: [String: Int]
    var settings: [String: BackupSettingValue]
    var subscriptions: [SubscriptionRef]
    struct SubscriptionRef: Codable {
        var name: String
        var url: String
    }
}

enum BackupSettingValue: Codable {
    case bool(Bool)
    case double(Double)
    case int(Int)
    case string(String)
    case stringArray([String])
    private enum CodingKeys: String, CodingKey { case type, bool, double, int, string, stringArray }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "bool": self = .bool(try c.decode(Bool.self, forKey: .bool))
        case "double": self = .double(try c.decode(Double.self, forKey: .double))
        case "int": self = .int(try c.decode(Int.self, forKey: .int))
        case "stringArray": self = .stringArray(try c.decode([String].self, forKey: .stringArray))
        default: self = .string(try c.decode(String.self, forKey: .string))
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bool(let v): try c.encode("bool", forKey: .type); try c.encode(v, forKey: .bool)
        case .double(let v): try c.encode("double", forKey: .type); try c.encode(v, forKey: .double)
        case .int(let v): try c.encode("int", forKey: .type); try c.encode(v, forKey: .int)
        case .string(let v): try c.encode("string", forKey: .type); try c.encode(v, forKey: .string)
        case .stringArray(let v): try c.encode("stringArray", forKey: .type); try c.encode(v, forKey: .stringArray)
        }
    }
    var foundation: Any {
        switch self {
        case .bool(let v): return v
        case .double(let v): return v
        case .int(let v): return v
        case .string(let v): return v
        case .stringArray(let v): return v
        }
    }
}

@MainActor
enum BackupManager {
    /// 非敏感设置白名单（凭据类键永不进此表）。
    private static let boolKeys = [SettingsKey.aspectFill, SettingsKey.rememberProgress,
                                   SettingsKey.autoRotate, SettingsKey.autoPiP,
                                   "danmakuOn", "showShortcuts"]
    private static let doubleKeys = [SettingsKey.defaultRate, SettingsKey.bufferSeconds,
                                     "danmakuSize", "danmakuOpacity", "danmakuSpeed"]
    private static let intKeys = ["seekSeconds", "controlHide", "danmakuDensity", "danmakuArea"]
    private static let stringKeys = [SettingsKey.danmakuBase, SettingsKey.defaultKernel, "catBase"]
    private static let stringArrayKeys = ["home.sectionOrder", "home.hiddenSections"]

    static func makeBackup(modules: [JSModule]) -> MerlinBackup {
        let d = UserDefaults.standard
        var settings: [String: BackupSettingValue] = [:]
        for k in boolKeys { if let v = d.object(forKey: k) as? Bool { settings[k] = .bool(v) } }
        for k in doubleKeys { if let v = d.object(forKey: k) as? Double { settings[k] = .double(v) } }
        for k in intKeys { if let v = d.object(forKey: k) as? Int { settings[k] = .int(v) } }
        for k in stringKeys { if let v = d.string(forKey: k), !v.isEmpty { settings[k] = .string(v) } }
        for k in stringArrayKeys { if let v = d.stringArray(forKey: k) { settings[k] = .stringArray(v) } }
        var seenSub = Set<String>()
        let subs = modules.compactMap { m -> MerlinBackup.SubscriptionRef? in
            guard let url = m.subscriptionURL, !url.isEmpty, seenSub.insert(url).inserted
            else { return nil }
            // 订阅 URL 可能带 token 查询串：备份只留 scheme+host+path，导入本就手动重加
            var clean = url
            if var c = URLComponents(string: url) { c.query = nil; c.fragment = nil; c.user = nil; c.password = nil; clean = c.string ?? url }
            return .init(name: m.subscriptionName ?? m.name, url: clean)
        }
        return MerlinBackup(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            history: HistoryStore.shared.entries,
            watchlistTitles: WatchlistStore.shared.titles,
            watchlistItems: WatchlistStore.shared.items,
            watchlistModule: WatchlistStore.shared.moduleEntries,
            progress: d.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:],
            settings: settings,
            subscriptions: subs)
    }

    static func exportData(modules: [JSModule]) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(makeBackup(modules: modules))
    }

    /// 合并导入，返回给用户看的汇总。格式不对抛错，不动现有数据
    /// （先全量解码校验，再逐项合并）。
    static func importData(_ data: Data) throws -> String {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let backup = try dec.decode(MerlinBackup.self, from: data)
        guard backup.schemaVersion >= 1, backup.schemaVersion <= 1 else {
            throw NSError(domain: "MerlinBackup", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "备份版本 \(backup.schemaVersion) 本版 App 不认识，未导入"])
        }
        let d = UserDefaults.standard
        // 历史：按 id 合并取较新，按日期倒序截 100
        var historyById: [String: HistoryEntry] = [:]
        for e in HistoryStore.shared.entries + backup.history {
            if let old = historyById[e.id], old.date >= e.date { continue }
            historyById[e.id] = e
        }
        let mergedHistory = Array(historyById.values.sorted { $0.date > $1.date }.prefix(100))
        HistoryStore.shared.replaceAll(mergedHistory)
        // 待看：三路并集去重
        WatchlistStore.shared.merge(titles: backup.watchlistTitles,
                                    items: backup.watchlistItems,
                                    moduleEntries: backup.watchlistModule)
        // 进度：同键取较大值，合并后过上限清理
        var progress = d.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        for (k, v) in backup.progress { progress[k] = max(progress[k] ?? 0, v) }
        d.set(progress, forKey: SettingsKey.progress)
        ProgressStore.pruneIfNeeded(protectingPrefixes: mergedHistory.compactMap { $0.progressKey })
        // 设置：只认白名单键，备份里混入的其它键（哪怕是凭据键）不写
        let allowed = Set(boolKeys + doubleKeys + intKeys + stringKeys + stringArrayKeys)
        var appliedSettings = 0
        for (k, v) in backup.settings where allowed.contains(k) {
            d.set(v.foundation, forKey: k)
            appliedSettings += 1
        }
        var parts = ["历史 \(mergedHistory.count) 条",
                     "待看 \(WatchlistStore.shared.titles.count + WatchlistStore.shared.items.count + WatchlistStore.shared.moduleEntries.count) 条",
                     "进度 \(backup.progress.count) 条",
                     "设置 \(appliedSettings) 项"]
        if !backup.subscriptions.isEmpty {
            parts.append("订阅清单 \(backup.subscriptions.count) 个未自动导入（请在媒体库按地址重新添加）")
        }
        return "导入完成（合并，未清空现有数据）：\n" + parts.joined(separator: "，")
    }
}

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// 设置页「数据备份」区：导出走系统文件保存，导入走文件选择+合并。
struct BackupSettingsSection: View {
    let modules: [JSModule]
    @State private var exporting = false
    @State private var importing = false
    @State private var exportDoc = BackupDocument(data: Data())
    @State private var message: String?
    var body: some View {
        Section("数据备份") {
            Button {
                do {
                    exportDoc = BackupDocument(data: try BackupManager.exportData(modules: modules))
                    exporting = true
                } catch { message = "导出失败：\(error.localizedDescription)" }
            } label: {
                Label("导出备份", systemImage: "square.and.arrow.up")
            }
            Button { importing = true } label: {
                Label("导入备份（合并）", systemImage: "square.and.arrow.down")
            }
            Text("含历史、待看、播放进度、首页编排与非敏感设置；不含 TMDB Key、Emby/网盘登录、模块配置等凭据，导入后需重新登录。订阅只导出清单不自动导入。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .fileExporter(isPresented: $exporting, document: exportDoc,
                      contentType: .json,
                      defaultFilename: "MerlinPlayer-备份.json") { result in
            if case .failure(let e) = result { message = "导出失败：\(e.localizedDescription)" }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    message = try BackupManager.importData(data)
                } catch {
                    message = "导入失败，未改动现有数据：\(error.localizedDescription)"
                }
            case .failure(let e):
                message = "导入失败：\(e.localizedDescription)"
            }
        }
        .alert("数据备份", isPresented: Binding(get: { message != nil },
                                              set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) { message = nil }
        } message: { Text(message ?? "") }
    }
}
