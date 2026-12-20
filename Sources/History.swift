import Foundation
import SwiftUI
import WidgetKit

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var poster: String?
    var date: Date
    var progressKey: String?
    var moduleId: String?
    var itemId: String?
    var itemRef: JSONValue?
    var moduleVersion: String?   // P1-宿2：记录写入时模块版本，旧记录 nil
}

// P1-宿2：ref 落盘前清洗——敏感键过滤 + 深度/节点/字符串上限 + 总大小上限；
// poster 剥 @Cookie= 后缀。模块把 token/直链塞 ref 不再长期落 UserDefaults
enum HistorySanitizer {
    private static let sensitiveExact: Set<String> = [
        "token", "cookie", "cookies", "authorization", "auth", "password", "passwd",
        "secret", "apikey", "api_key", "access_token", "refresh_token", "session",
        "credential", "credentials", "private_key", "sign", "signature",
    ]
    static func isSensitiveKey(_ k: String) -> Bool {
        let l = k.lowercased()
        return sensitiveExact.contains(l) || l.hasSuffix("_token") || l.hasSuffix("token")
            || l.contains("cookie") || l.contains("secret") || l.contains("password")
    }
    static func cleanPoster(_ poster: String?) -> String? {
        guard let poster else { return nil }
        // @Cookie= 后缀（含其后 & 拼接的其它标记）整体剥掉，Referer 等标记保留
        for marker in ["@Cookie=", "&Cookie="] {
            if let r = poster.range(of: marker) {
                let head = String(poster[..<r.lowerBound])
                // &Cookie= 形态保留 @ 起的其它标记时无法可靠切分，保守截到 @
                if marker.hasPrefix("&"), let at = head.range(of: "@") {
                    return String(head[..<at.lowerBound])
                }
                return head
            }
        }
        return poster
    }
    static func cleanRef(_ ref: JSONValue?) -> JSONValue? {
        guard let ref else { return nil }
        var budget = 200   // 节点总数上限
        guard let cleaned = clean(ref, depth: 0, budget: &budget) else { return nil }
        // 总大小上限 16KB，超限整 ref 不落盘（详情重开走 itemId 兜底）
        if let data = try? JSONEncoder().encode(cleaned), data.count > 16 * 1024 { return nil }
        return cleaned
    }
    private static func clean(_ v: JSONValue, depth: Int, budget: inout Int) -> JSONValue? {
        guard depth <= 6, budget > 0 else { return nil }
        budget -= 1
        switch v {
        case .null, .bool, .int, .uint, .number:
            return v
        case .string(let str):
            return .string(String(str.prefix(2048)))
        case .array(let arr):
            return .array(arr.prefix(100).compactMap { clean($0, depth: depth + 1, budget: &budget) })
        case .object(let obj):
            var out: [String: JSONValue] = [:]
            for (k, val) in obj.prefix(100) where !isSensitiveKey(k) {
                if let c = clean(val, depth: depth + 1, budget: &budget) { out[k] = c }
            }
            return .object(out)
        }
    }
}

@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()
    @Published var entries: [HistoryEntry] = []
    /// P0-6 可见状态：保存失败 / 已用备份恢复 / 双槽损坏暂停保存时非空，
    /// 历史页横幅展示；保存成功后清除。禁止静默吞错。
    @Published var dataError: String?
    /// 双槽都不可读时为 true：暂停自动保存防覆盖原文件，
    /// 直到用户确认 discardCorruptDataAndResume() 隔离损坏文件。
    @Published private(set) var dataRecoveryBlocked = false
    private let key = "history.entries.v1"
    private let guarded = GuardedFileStore<[HistoryEntry]>(name: "观看历史", fileName: "history.json")
    init() {
        load()
        // 存量进度超限顺手清（P1-8），历史引用的续播点受保护
        ProgressStore.pruneIfNeeded(protectingPrefixes: entries.compactMap { $0.progressKey })
        // 靠齐1 小组件：启动时同步一次，覆盖上次会话播放落盘的进度与待看数；
        // 双槽损坏暂停保存时不覆盖小组件旧数据（entries 为空非真实状态）。
        if !dataRecoveryBlocked { syncWidgetSummary() }
    }
    /// 靠齐1 桌面小组件：继续观看首条标题/进度分数/待看数同步到 App Group
    /// 三键，Widget 扩展只读。进度秒数落盘在播放器（NativePlayer/App.swift）、
    /// 待看变更在 WatchlistStore（Views2.swift），本文件只能在历史落盘成功、
    /// 删模块与启动加载后同步；播放中途/待看增删后要等下次上述时机才刷新
    /// （边界未证，App Group 签名与真机显示待 CI+真机验）。
    /// continueProgress 无总时长时写 -1（未知），小组件据此不显进度条。
    func syncWidgetSummary() {
        guard let defaults = UserDefaults(suiteName: "group.com.merlin.player") else { return }
        if let first = entries.first {
            defaults.set(first.title, forKey: "widget.continueTitle")
            defaults.set(progressFraction(first) ?? -1, forKey: "widget.continueProgress")
        } else {
            defaults.removeObject(forKey: "widget.continueTitle")
            defaults.removeObject(forKey: "widget.continueProgress")
        }
        let watchlist = WatchlistStore.shared
        defaults.set(watchlist.titles.count + watchlist.items.count + watchlist.moduleEntries.count,
                     forKey: "widget.watchCount")
        WidgetCenter.shared.reloadAllTimelines()
    }
    /// 左滑/批量删除（P1-8）。只删历史条目，不动待看/模块/进度
    /// （进度留作详情续播，超限由 ProgressStore 清理）。
    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        entries.removeAll { ids.contains($0.id) }
        save(allowEmptyOverwrite: entries.isEmpty)
    }
    func clearAll() {
        entries = []
        save(allowEmptyOverwrite: true)
    }
    /// 备份导入合并后整表替换（DataBackup）；导入条目同样过清洗。
    func replaceAll(_ list: [HistoryEntry]) {
        entries = sanitized(Array(list.prefix(100)))
        save(allowEmptyOverwrite: entries.isEmpty)
    }

    /// 存量记录清洗一遍（P1-宿2），旧版已落盘的敏感 ref 不继续留存
    private func sanitized(_ list: [HistoryEntry]) -> [HistoryEntry] {
        list.map { e in
            var e = e
            e.poster = HistorySanitizer.cleanPoster(e.poster)
            e.itemRef = HistorySanitizer.cleanRef(e.itemRef)
            return e
        }
    }

    func load() {
        switch guarded.load() {
        case .loaded(let list):
            entries = sanitized(list)
            dataRecoveryBlocked = false
            // 清洗改动了存量才回写（顺带升级信封格式）；未改动不在加载时写盘
            dataError = nil
            if entries != list { save() }
        case .recoveredFromBackup(let list, let primaryError):
            // 恢复上一版到内存；损坏主文件保留未覆盖，下次保存时隔离留档，
            // 故此处不因清洗自动写盘（清洗结果随下次 record 落盘）
            entries = sanitized(list)
            dataRecoveryBlocked = false
            dataError = "history.json 无法读取（\(primaryError)），已恢复上一版备份（\(list.count) 条）；损坏文件已保留，下次保存时隔离留档。"
        case .empty:
            dataRecoveryBlocked = false
            // 旧版 UserDefaults 裸数组迁移（仅双槽都不存在时；文件损坏绝不走此路覆盖）
            guard let data = UserDefaults.standard.data(forKey: key) else { return }
            do {
                entries = sanitized(try JSONDecoder().decode([HistoryEntry].self, from: data))
                if save() {
                    // 已落双槽文件，删旧 UD 副本防古董历史复活、敏感 ref 双份留存
                    UserDefaults.standard.removeObject(forKey: key)
                }
            } catch {
                // 旧数据损坏：原样保留在 UserDefaults 不删不覆盖，状态可见；
                // 新记录写文件不销毁它，故不暂停保存
                dataError = "旧版观看历史（UserDefaults）无法读取（\(error.localizedDescription)），已保留未删除；新记录将存入 history.json。"
                DataGuard.logger.error("观看历史旧 UserDefaults 数据解码失败，保留未动：\(error.localizedDescription, privacy: .public)")
            }
        case .corrupt(let primaryError, let backupError):
            entries = []
            dataRecoveryBlocked = true
            dataError = "history.json 与备份均无法读取（主文件：\(primaryError)；备份：\(backupError ?? "无")）。原文件已保留并暂停自动保存以防覆盖，确认放弃后可隔离损坏文件恢复保存。"
        }
    }

    /// 保存失败可见：返回 false 并置 dataError + 日志，磁盘保留上一版。
    @discardableResult
    private func save(allowEmptyOverwrite: Bool = false) -> Bool {
        if dataRecoveryBlocked {
            dataError = "观看历史数据文件损坏待恢复，已暂停保存以防覆盖原文件（本次记录未落盘）。"
            DataGuard.logger.error("观看历史处于恢复模式，拒绝保存以防覆盖损坏原文件")
            return false
        }
        do {
            try guarded.save(entries, allowEmptyOverwrite: allowEmptyOverwrite)
            dataError = nil
            // 历史落盘成功后同步小组件（record/remove/clear/replaceAll 共用此路）
            syncWidgetSummary()
            return true
        } catch {
            dataError = "观看历史保存失败：\(error.localizedDescription)（磁盘仍为上一版）。"
            DataGuard.logger.error("观看历史保存失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 用户确认放弃损坏数据后调用：隔离双槽损坏文件（保留原字节）并恢复保存。
    @discardableResult
    func discardCorruptDataAndResume() -> Bool {
        do {
            try guarded.quarantineCorruptFiles()
        } catch {
            dataError = "隔离损坏历史文件失败：\(error.localizedDescription)"
            DataGuard.logger.error("观看历史隔离损坏文件失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
        dataRecoveryBlocked = false
        return save(allowEmptyOverwrite: true)
    }
    func record(id: String, title: String, poster: String?, progressKey: String?, moduleId: String? = nil, itemId: String? = nil, itemRef: JSONValue? = nil, moduleVersion: String? = nil) {
        // 新记录 poster 为空（detail 没回图/folder 型合成条目）时保留旧图，
        // 旧版直接覆盖，继续观看越播越没图
        let cleanPoster = HistorySanitizer.cleanPoster(poster)
        let keptPoster = (cleanPoster?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? cleanPoster : entries.first { $0.id == id }?.poster
        entries.removeAll { $0.id == id }
        entries.insert(HistoryEntry(id: id, title: title, poster: keptPoster,
                                   date: Date(), progressKey: progressKey, moduleId: moduleId, itemId: itemId,
                                   itemRef: HistorySanitizer.cleanRef(itemRef), moduleVersion: moduleVersion), at: 0)
        entries = Array(entries.prefix(100))
        save()
    }
    /// P0-11 删模块清历史与播放进度（进度 key 形如 <moduleId>|<detailId>|…）
    func removeModule(_ moduleId: String) {
        entries.removeAll { $0.moduleId == moduleId }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
        if var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] {
            let before = dict.count
            dict = dict.filter { !$0.key.hasPrefix(moduleId + "|") }
            if dict.count != before {
                UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
            }
        }
        // 删模块改了 entries 但不走 save()，单独同步小组件
        syncWidgetSummary()
    }
    // 继续观看进度条：位置/总时长（时长由三内核落盘时同写；旧记录无时长回nil只显文字）
    func progressFraction(_ e: HistoryEntry) -> Double? {
        guard let pos = progressSeconds(e), pos > 0,
              let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progressDuration) as? [String: Int]
        else { return nil }
        var dur: Int? = e.progressKey.flatMap { dict[$0] }
        if dur == nil, let k = e.progressKey {
            dur = dict.filter { $0.key.hasPrefix(k + "|") }
                .max(by: { (Int($0.key.split(separator: "|").last ?? "") ?? -1) < (Int($1.key.split(separator: "|").last ?? "") ?? -1) })?.value
        }
        guard let dur, dur > 0 else { return nil }
        return min(1, Double(pos) / Double(dur))
    }
    func progressSeconds(_ e: HistoryEntry) -> Int? {
        guard let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int]
        else { return nil }
        if let k = e.progressKey {
            if let exact = dict[k] { return exact }
            // 旧记录只存到剧级 key（猫源缺 flag/集序），保存 key 是它的下级：取集序最大的一条兜底
            let candidates = dict.filter { $0.key.hasPrefix(k + "|") }
            if let best = candidates.max(by: {
                (Int($0.key.split(separator: "|").last ?? "") ?? -1, $0.value)
                    < (Int($1.key.split(separator: "|").last ?? "") ?? -1, $1.value)
            }) { return best.value }
            return nil
        }
        // 旧 Emby 记录 progressKey 为 nil，id 形如 emby|<itemId>，保存 key 形如 emby|<serverId>|<itemId>|<集序>
        if e.id.hasPrefix("emby|") {
            let itemId = String(e.id.dropFirst("emby|".count))
            let candidates = dict.filter {
                let parts = $0.key.split(separator: "|").map(String.init)
                return parts.count >= 4 && parts.first == "emby" && parts[parts.count - 2] == itemId
            }
            return candidates.max(by: { $0.value < $1.value })?.value
        }
        return nil
    }
}

struct HistoryView: View {
    @ObservedObject var store = HistoryStore.shared
    @EnvironmentObject var modules: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @AppStorage("catBase") private var catBase = ""
    @State private var query = ""
    @State private var sourceFilter = "全部"
    @State private var selection: Set<String> = []
    @State private var editMode: EditMode = .inactive
    @State private var confirmClear = false
    @State private var confirmBatchDelete = false
    private static let filters = ["全部", "模块", "猫源", "Emby", "其他"]
    private func sourceKind(_ e: HistoryEntry) -> String {
        guard let mid = e.moduleId else { return "其他" }
        if mid.hasPrefix("cat|") { return "猫源" }
        if mid.hasPrefix("emby|") { return "Emby" }
        return "模块"
    }
    private var filtered: [HistoryEntry] {
        store.entries.filter { e in
            (sourceFilter == "全部" || sourceKind(e) == sourceFilter)
                && (query.isEmpty || e.title.localizedCaseInsensitiveContains(query))
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Self.filters, id: \.self) { f in
                        Button(f) { sourceFilter = f }
                            .font(.subheadline.weight(sourceFilter == f ? .bold : .regular))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(sourceFilter == f ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card),
                                        in: Capsule())
                            .foregroundStyle(sourceFilter == f ? .white : .primary)
                    }
                }
                .padding(.vertical, 8)
                .horizontalScrollSnapLayout()
            }
            .horizontalScrollSnap(inset: 16)
        List(selection: $selection) {
            // P0-6：数据损坏/恢复/保存失败可见，不静默当空
            if let dataError = store.dataError {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(dataError).font(.footnote).foregroundStyle(.orange)
                        if store.dataRecoveryBlocked {
                            Button("隔离损坏文件并恢复保存", role: .destructive) {
                                store.discardCorruptDataAndResume()
                            }
                            .font(.footnote.bold())
                        }
                    }
                }
            }
            ForEach(filtered) { e in
            if let mid = e.moduleId, mid.hasPrefix("cat|"), let iid = e.itemId {
                // moduleId 新格式 cat|<base>|<key>|<api>|<name>，旧格式无 api，与继续观看同口径
                if let rec = CatSite.fromHistory(moduleId: mid, currentBase: catBase) {
                    NavigationLink {
                        CatDetailView(base: rec.base, site: rec.site,
                                      item: CatItem(vod_id: iid, vod_name: e.title, vod_pic: e.poster, vod_remarks: nil, vod_year: nil, vod_content: nil, vod_play_from: nil, vod_play_url: nil))
                    } label: { row(e) }
                } else { row(e) }
            } else if let mid = e.moduleId, mid.hasPrefix("emby|"), let iid = e.itemId,
                      let server = embyStore.servers.first(where: { "emby|" + $0.id == mid }) {
                NavigationLink {
                    EmbyDetailView(server: server,
                                   item: EmbyItem(Id: iid, Name: e.title,
                                                  type: { if case .string(let t)? = e.itemRef { return t }; return nil }()))
                } label: { row(e) }
            } else if let mid = e.moduleId, let iid = e.itemId,
               let m = modules.modules.first(where: { $0.id == mid }) {
                NavigationLink { DetailView(module: m, item: { var it = Item(id: iid, title: e.title, poster: e.poster); it.ref = e.itemRef; return it }()) } label: { row(e) }
            } else { row(e) }
            }
            .onDelete { offsets in
                store.remove(ids: Set(offsets.map { filtered[$0].id }))
            }
        }
        .overlay {
            if store.entries.isEmpty, store.dataError == nil {
                Text("还没有观看记录").foregroundStyle(.secondary)
            } else if filtered.isEmpty, !store.entries.isEmpty {
                Text("没有符合条件的记录").foregroundStyle(.secondary)
            }
        }
        }
        .environment(\.editMode, $editMode)
        .searchable(text: $query, prompt: "搜索历史")
        .navigationTitle("历史记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !store.entries.isEmpty { EditButton() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) { confirmClear = true } label: {
                        Label("清空全部历史", systemImage: "trash")
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .disabled(store.entries.isEmpty)
            }
            if editMode == .active {
                ToolbarItem(placement: .bottomBar) {
                    HStack {
                        Button(selection.count == filtered.count && !filtered.isEmpty ? "取消全选" : "全选") {
                            selection = selection.count == filtered.count ? [] : Set(filtered.map { $0.id })
                        }
                        Spacer()
                        Button(role: .destructive) { confirmBatchDelete = true } label: {
                            Text("删除所选（\(selection.count)）")
                        }
                        .disabled(selection.isEmpty)
                    }
                }
            }
        }
        .confirmationDialog("清空全部历史记录？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空历史", role: .destructive) { store.clearAll(); selection = [] }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删历史条目，不删待看、模块与播放进度。")
        }
        .confirmationDialog("删除所选 \(selection.count) 条历史？",
                            isPresented: $confirmBatchDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                store.remove(ids: selection); selection = []
            }
            Button("取消", role: .cancel) {}
        }
    }
    @ViewBuilder private func row(_ e: HistoryEntry) -> some View {
        HStack(spacing: 12) {
            PosterImage(urlString: e.poster,
                        module: e.moduleId.flatMap { mid in modules.modules.first { $0.id == mid } },
                        baseURL: (e.moduleId?.hasPrefix("cat|") == true) ? catBase : nil)
                .frame(width: 46, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
            VStack(alignment: .leading, spacing: 4) {
                Text(e.title).font(.subheadline.bold()).lineLimit(2)
                Text(e.date, style: .relative).font(.caption).foregroundStyle(.secondary)
                if let s = store.progressSeconds(e), s > 0 {
                    Text("看到 \(s / 60):\(String(format: "%02d", s % 60))")
                        .font(.caption).foregroundStyle(Theme.accent)
                }
            }
        }
    }
}
