import Foundation
import SwiftUI

// MARK: - 测试专用桩（只进 MerlinPlayerTests target，绝不进 App）
//
// 纯逻辑单测采用「logic test」形态：把依赖闭包干净的源码文件直接编进
// 测试 bundle，不设 TEST_HOST、不依赖 MerlinPlayer App target。原因：
// App 依赖的 RemuxKit（ffmpeg-work/out-ios 为真机 arm64 静态库）、
// FSPlayer（postBuildScript 只拷 ios-arm64 slice）、NodeMobile 均无
// 已验证的模拟器 slice，宿主式单测在 CI 模拟器上大概率链接失败。
//
// Danmaku.swift / ModuleStore.swift 本体是纯逻辑为主，但拖外部符号：
//   - Danmaku.swift 的面板 View 引用 Theme.accent / Theme.Radius.m（定义在 App.swift）
//   - Danmaku.swift 的 userBases() 引用 SettingsKey.danmakuBase（定义在 Views2.swift）
//   - ModuleStore.swift 的 probeModule 引用 JSModuleHost / JSError（定义在 JSModuleHost.swift）
//   - ModuleStore.swift 的 purgeModuleData 引用 HistoryStore.shared（定义在 History.swift）
// 下面是满足编译的最小桩。纯逻辑用例不会调用 meta()/removeModule()；
// 若生产代码在编入测试的文件里新增外部引用，测试 target 会编译失败——
// 这是有意的门禁信号。推编译前先跑 test-closure-audit.py 一次性查全
// 闭包（run328 缺 DataGuard、run329 缺 HistoryStore/SettingsKey 都是
// 逐轮试编译才暴露一处）；修法是给桩补一行、把依赖干净的真文件加进
// project.yml 测试 sources（如 DataGuard），或把新逻辑抽到无依赖文件，
// 不要把 App.swift/Views2.swift/History.swift 拖进测试 target
// （History.swift 还拖 Theme.card/Radius.s/SettingsKey.progress 与 View）。

enum Theme {
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)
    enum Radius { static let m: CGFloat = 12 }
}

enum JSError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

struct JSModuleHost {
    init(module: JSModule) {}
    // 元组形态与生产 JSModuleHost.meta() 14 元组逐字同步（监工 F3：
    // 旧桩 8 元组，ModuleStore 解构时测试 target 编不过；i18nJSON
    // 为片⑤集成第 13 项、baseUrl 为集成收口片①第 14 项，桩同步）
    func meta() async throws -> (id: String, name: String, version: String, icon: String?, configSchemaJSON: String?, capabilities: [String]?, envPaths: [String]?, readme: String?, requiredVersion: String?, contentType: String?, paramsJSON: String?, actionsJSON: String?, i18nJSON: String?, baseUrl: String?) {
        throw JSError.message("测试桩：纯逻辑单测不执行 JS 模块")
    }
    // ModuleStore upsert/purge 引用（片② F4）：桩空实现，
    // 纯逻辑用例不真清缓存
    static func clearResultCache(moduleId: String) {}
    static func purgeModuleData(moduleId: String) {}
}

// Danmaku 控制器并列模块弹幕源引用 ModuleDanmuHit/Source
// （监工二轮片②-2，定义在 JSModuleHost.swift 不进测试
// target）；桩回无模块源，纯逻辑用例走 danmu_api 口径
struct ModuleDanmuHit {
    var moduleId: String
    var moduleName: String
    var animeId: String
    var title: String
    var episodeCount: Int?
    var typeDescription: String?
}
enum ModuleDanmuSource {
    static func search(keyword: String, seriesName: String)
        async -> [ModuleDanmuHit]? { nil }
    static func loadItems(moduleId: String, animeId: String,
                          episode: Int, season: Int? = nil,
                          seriesName: String)
        async -> (items: [DanmakuItem], episodeTitle: String) { ([], "") }
}

// ModuleStore commitContract/purge 引用 RexContract.commit/clear
// （片② F4，定义在 JSModuleHost.swift 不进测试 target）；桩与
// 生产同签名，commit 回 nil=无错误，纯逻辑用例不落契约兜底
enum RexContract {
    static func commit(for module: JSModule) -> String? { nil }
    static func clear(moduleId: String) {}
}

// 值必须与 Sources/Views2.swift 的 SettingsKey.danmakuBase 逐字一致，
// 否则单测读的 UserDefaults 键与生产不一致、掩盖真 bug；只补闭包用到的
// 这一项，其余键被引用时审计会报、再逐项补并同样核对原值。
enum SettingsKey {
    static let danmakuBase = "settings.danmakuBase"
}

// 形态照 Sources/History.swift 的真 HistoryStore（@MainActor 单例），
// 只补闭包用到的 shared/removeModule；纯逻辑用例不调用，空实现即可。
@MainActor
final class HistoryStore {
    static let shared = HistoryStore()
    private init() {}
    func removeModule(_ moduleId: String) {}
}

// Danmaku 面板字体候选引用 FontLibraryStore.shared.allChoices（定义在
// Sources/Extras.swift，拖 CoreText/文件导入不进测试 target）；桩只回
// 系统预置，纯逻辑用例不调用面板。
@MainActor
final class FontLibraryStore {
    static let shared = FontLibraryStore()
    private init() {}
    var allChoices: [(String, String)] { DanmakuController.fontChoices }
}

// Danmaku 字体横滚行引用横滚吸附共用 modifier（定义在
// Sources/Views2.swift，不拖进测试 target）；桩与生产同实现，
// 纯逻辑用例不渲染面板。
extension View {
    func horizontalScrollSnap(inset: CGFloat = 0) -> some View {
        scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, inset, for: .scrollContent)
    }
    func horizontalScrollSnapLayout() -> some View {
        scrollTargetLayout()
    }
}

// Danmaku 弹幕基址探测引用 CatNode.base/ensureReady（定义在
// Sources/CatNode.swift，拖 NodeMobile 不进测试 target）；桩回
// 首选端口且不等待，纯逻辑用例不真连猫源。
@MainActor
final class CatNode {
    static let shared = CatNode()
    private init() {}
    nonisolated static var base: String { "http://127.0.0.1:9988" }
    func ensureReady(timeout: TimeInterval = 35) async -> Bool { false }
}

// PythonSpiderHost.swift（py 消费接线单测编入）引用的猫源类型
// 最小桩：真定义在 Sources/Cat.swift（拖 AetherKit/详情 UI
// 不进测试 target）。字段/初始化形态与生产逐项对齐：
// CatSite(key:name:type:api:)、CatList.class_/list、
// CatItem.vod_pic、CatClient.PlayResult(url:) 及可变字段、
// CatSiteView(base:site:)、AetherExternalSubtitle(url:label:headers:)。
struct CatSite: Identifiable, Hashable {
    var key: String
    var name: String
    var type: Int?
    var api: String?
    var id: String { key }
}

struct CatClass: Codable, Identifiable, Hashable {
    var type_id: String
    var type_name: String
    var id: String { type_id }
}

struct CatItem: Codable, Identifiable, Hashable {
    var vod_id: String
    var vod_name: String
    var vod_pic: String?
    var id: String { vod_id }
}

struct CatList: Codable {
    var class_: [CatClass]?
    var list: [CatItem]?
    enum CodingKeys: String, CodingKey { case class_ = "class", list }
}

struct AetherExternalSubtitle: Equatable {
    var url: URL
    var label: String?
    var headers: [String: String]?
    init(url: URL, label: String? = nil, headers: [String: String]? = nil) {
        self.url = url; self.label = label; self.headers = headers
    }
}

final class CatClient {
    struct PlayResult {
        var url: String
        var headers: [String: String] = [:]
        var danmaku: String?
        var variants: [(String, String)] = []
        var subtitles: [AetherExternalSubtitle] = []
        var isLive: Bool? = nil
        var type: String? = nil
        var duration: Double? = nil
    }
}

struct CatSiteView: View {
    let base: String
    let site: CatSite
    var body: some View { Text(site.name) }
}
