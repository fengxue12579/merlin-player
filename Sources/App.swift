import SwiftUI
import UIKit
import AetherKit
import FSKit
import UniformTypeIdentifiers
import ImageIO
import WebKit
import CommonCrypto

// 集号单源（退修片4二轮）：声明 episodeNumber 优先、集名解析次之，
// 下标/集序不冒充集号。详情选集/资源匹配/播放上下文/弹幕共用，
// 旧版各处只解析集名，声明集号与集名不一致时选集与取流串集。
private extension DetailResult.Episode {
    var declaredNumber: Int? {
        if let n = episodeNumber, n > 0 { return n }
        return DanmakuTitle.episodeNumber(in: name)
    }
}

// MARK: - 主题
enum Theme {
    // P2-1 深色：语义动态色跟随系统外观，不再强制浅色
    static let bg = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1)
        : UIColor(red: 0.96, green: 0.96, blue: 0.98, alpha: 1) })
    static let card = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.13, green: 0.13, blue: 0.16, alpha: 1) : .white })
    static let separator = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.12) : UIColor.black.withAlphaComponent(0.08) })
    // 主色/三方色/圆角/间距/动效单源 DesignTokens.swift（模块蓝/
    // Emby绿/猫源橙），此处只引用不重定义（gate G117）
    static let accent = MerlinDesignTokens.accent
    static let accentSoft = MerlinDesignTokens.accentSoft
    static let live = MerlinDesignTokens.live
    // chip 未选描边：与 bg 边界对比 ≥3:1（旧未选白底对 bg 仅约 1.09:1）
    static let chipBorder = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.45) : UIColor.black.withAlphaComponent(0.45) })
    typealias Radius = MerlinDesignTokens.Radius
    typealias Space = MerlinDesignTokens.Space
    typealias Motion = MerlinDesignTokens.Motion
    static let embyGradient = MerlinDesignTokens.embyGradient
    static let catGradient = MerlinDesignTokens.catGradient
    static let gradient = MerlinDesignTokens.moduleGradient
}

// 错误契约单源（Rex：空/失败给可读错误、不返 null、不静默错结构）：
// 宿主把模块/网络原始错误翻成人话标题+可重试提示，原始诊断保留在
// 次行与日志，不再一墙 URL/英文栈。详情/播放/字幕共用。
enum HostErrorText {
    static func human(_ raw: String, action: String) -> String {
        let r = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = r.lowercased()
        let head: String
        if r.isEmpty || lower == "null" || lower.contains("返回为空") {
            head = "\(action)失败：内容没加载出来"
        } else if lower.contains("timeout") || r.contains("超时") {
            head = "\(action)超时：源站响应太慢"
        } else if lower.contains("404") || r.contains("未找到") || r.contains("找不到") {
            head = "\(action)失败：源站没有这条内容（可能已下架或链接失效）"
        } else if lower.contains("403") || lower.contains("401") || r.contains("签名") {
            head = "\(action)失败：链接已过期或被源站拒绝"
        } else if lower.contains("network") || lower.contains("offline")
                    || r.contains("网络") || lower.contains("connection") {
            head = "\(action)失败：网络连接异常"
        } else if r.contains("格式不对") || r.contains("形态错误") {
            head = "\(action)失败：返回的内容有问题"
        } else {
            head = "\(action)失败"
        }
        // 内部诊断只进日志不上屏（真机：服务端未返回/字段格式类
        // 原文外漏）；屏上只留人话+可重试。例外：模块自带
        // 版本/主机链的脱敏诊断走 diagnostic() 次行上屏定点
        // （SupJav 1.4.6 真机仍失败、错误页只有泛话无法区分
        // 设备未更新/末跳 CF，2026-12-22）
        if !r.isEmpty { NSLog("[HostError] action=%@ raw=%@", action, r) }
        return head + "，可重试"
    }

    /// 错误页诊断次行：模块名+设备现行版本恒显（先证设备装的
    /// 是哪版）；原文含「已试 …→…」主机链时脱敏上屏（剥 URL
    /// 查询串与长 token，只留 host/状态/形态），无链不编造。
    static func diagnostic(_ raw: String, moduleName: String,
                           moduleVersion: String) -> String {
        var line = "模块 \(moduleName) v\(moduleVersion)"
        let r = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = r.range(of: "已试 ") {
            var chain = String(r[range.lowerBound...])
            if let end = chain.firstIndex(of: "）") {
                chain = String(chain[...end])
            }
            chain = chain.replacingOccurrences(
                of: #"https?://([^/\s）]+)[^\s）]*"#,
                with: "$1", options: .regularExpression)
            chain = chain.replacingOccurrences(
                of: #"[A-Za-z0-9_\-]{32,}"#,
                with: "…", options: .regularExpression)
            line += " · " + String(chain.prefix(220))
        } else if r.contains("PLAYER_CONFIG") {
            line += " · 播放页未返回 PLAYER_CONFIG（模块未带主机链，疑旧版）"
        }
        return line
    }
}

// 来源大卡片统一规格：全宽行卡，图标56+标题+副标题+chevron，模块/猫源/Emby 共用
struct SourceRowCard<Icon: View>: View {
    // P2-2 VoiceOver：整卡合并为一个元素，读标题+副标题
    let title: String
    let subtitle: String
    @ViewBuilder var icon: Icon
    var body: some View {
        HStack(spacing: 14) {
            icon.frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(title).font(.headline).foregroundStyle(.primary).lineLimit(1)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Theme.Space.s)
            Image(systemName: "chevron.right")
                .font(.subheadline.bold()).foregroundStyle(.tertiary)
        }
        .padding(Theme.Space.l)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.xl).stroke(Theme.separator, lineWidth: 1))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，\(subtitle)")
    }
}

// 按压反馈：缩放 + 轻触觉。卡片/chip/播放按钮/控制层共用，替代 .plain 无反馈。
struct PressableButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.96
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(Theme.Motion.base, value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
    }
}


// 筛选折叠条（1.1.19 片C）：筛选行多时（猫源花卷 6 行）固定占上半屏挤列表，
// 默认折叠只留一行「筛选+已选摘要」，点开才展全部行。猫源/Hamo 共用同一组件。
struct FilterCollapseBar: View {
    @Binding var expanded: Bool
    let summary: String
    var body: some View {
        Button {
            withAnimation(Theme.Motion.base) { expanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.subheadline.bold())
                    .foregroundStyle(summary.isEmpty ? Color.secondary : Theme.accent)
                Text("筛选").font(.subheadline.bold()).foregroundStyle(.primary)
                Text(summary.isEmpty ? "全部" : summary)
                    .font(.subheadline)
                    .foregroundStyle(summary.isEmpty ? Color.secondary : Theme.accent)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(expanded ? "收起筛选" : "展开筛选")
        .accessibilityValue(summary.isEmpty ? "全部" : summary)
    }
}

// Rex1.3靠齐片3-6 长筛选可滚动选择器：选项多时横滚 chip
// 找不到选中项，改竖向可滚动列表并打开即跳到当前选中项
// （居中），>20 项带搜索过滤。模块分类/筛选、TMDB 年份/
// 类型、详情选季共用；选中回调走调用方原接线，不另造状态。
struct FilterPickerRequest: Identifiable {
    let id = UUID()
    var title: String
    var options: [(id: String, label: String)]
    var selectedId: String?
    var onSelect: (String) -> Void
}
struct LongFilterPickerSheet: View {
    let request: FilterPickerRequest
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    private var shown: [(id: String, label: String)] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return request.options }
        return request.options.filter {
            $0.label.localizedCaseInsensitiveContains(q)
        }
    }
    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown, id: \.id) { opt in
                            Button {
                                AddToFeedback.tap()
                                request.onSelect(opt.id)
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    Text(opt.label)
                                        .font(.body.weight(
                                            opt.id == request.selectedId
                                                ? .bold : .regular))
                                        .foregroundStyle(.primary)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 8)
                                    if opt.id == request.selectedId {
                                        Image(systemName: "checkmark")
                                            .font(.body.bold())
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(opt.id)
                            Divider().padding(.leading, 16)
                        }
                        if shown.isEmpty {
                            Text("没有匹配的选项")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .padding(.vertical, 32)
                        }
                    }
                }
                .background(Theme.bg.ignoresSafeArea())
                // 打开即跳当前选中项（无动画首跳，不从顶部滚过去）
                .onAppear {
                    if let sel = request.selectedId,
                       request.options.contains(where: { $0.id == sel }) {
                        proxy.scrollTo(sel, anchor: .center)
                    }
                }
            }
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "筛选选项")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
extension View {
    func filterPickerSheet(
        _ request: Binding<FilterPickerRequest?>
    ) -> some View {
        sheet(item: request) { LongFilterPickerSheet(request: $0) }
    }
}
/// chip 行尾「全部（n）」入口：长列表才显，点开选择器
struct FilterPickerButton: View {
    var count: Int
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text("全部 \(count)")
                Image(systemName: "chevron.down")
            }
            .font(.subheadline.bold())
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Theme.accent.opacity(0.14), in: Capsule())
            .foregroundStyle(Theme.accent)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("打开全部 \(count) 个选项")
    }
}

// MARK: - 即时反馈（BUG-22）：骨架屏与阶段加载
extension Theme {
    // 骨架灰：与 bg 有区分、与卡片同位替换不跳版
    // run347 停线实锤：extension 不许存属性（static let 亦然），改计算属性
    // 深色下黑10%比bg(0.07灰)还暗、骨架整片看不见=空白(f7实锤);
    // 动态色:深色白14%、浅色黑10%,与bg/card同口径
    static var surfaceMuted: Color { Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.14)
        : UIColor.black.withAlphaComponent(0.10) }) }
}

// 骨架块：微光扫过，reduce motion 时静态
struct SkeletonBlock: View {
    var height: CGFloat = 16
    var radius: CGFloat = Theme.Radius.s
    // 海报位用宽高比而非固定高：列宽随设备变，固定 150 与真实卡
    // aspect 0.72 对不齐，骨架→内容整行跳版（四视频片A）
    var aspect: CGFloat? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shimmer = false
    @ViewBuilder private var base: some View {
        let shape = RoundedRectangle(cornerRadius: radius).fill(Theme.surfaceMuted)
        if let aspect { shape.aspectRatio(aspect, contentMode: .fit) }
        else { shape.frame(height: height) }
    }
    var body: some View {
        base
            .overlay {
                if !reduceMotion {
                    GeometryReader { geo in
                        LinearGradient(colors: [.clear, .white.opacity(0.45), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: geo.size.width * 0.5)
                            .offset(x: shimmer ? geo.size.width : -geo.size.width * 0.5)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: radius))
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(Theme.Motion.shimmer) { shimmer = true }
            }
    }
}

// 首页数据落盘：冷启动先显上次 home（6 小时内），网络回包原位替换；
// 旧版冷启动整页转圈等模块 home 回包
enum HomeCache {
    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HomeCache")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static func file(_ module: JSModule) -> URL {
        dir.appendingPathComponent("\(module.id)-\(module.version).json")
    }
    static func load(_ module: JSModule) -> HomeResult? {
        let f = file(module)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
              let mtime = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(mtime) < 6 * 3600,
              let data = try? Data(contentsOf: f) else { return nil }
        do { return try JSONDecoder().decode(HomeResult.self, from: data) }
        catch {
            NSLog("[HomeCache] decode failed module=%@ err=%@", module.id,
                  String(describing: error))
            return nil
        }
    }
    static func save(_ module: JSModule, _ r: HomeResult) {
        do {
            let data = try JSONEncoder().encode(r)
            try data.write(to: file(module), options: .atomic)
        } catch {
            NSLog("[HomeCache] save failed module=%@ err=%@", module.id,
                  String(describing: error))
        }
    }
}

// 首页骨架：与真实网格同列宽同间距，内容到齐原位替换不跳版
struct HomeSkeletonView: View {
    var onRetry: (() -> Void)? = nil
    // 真实 chip 行已在骨架上方渲染时（切分类/分类已回包条目未回）关掉
    // 骨架自带 chip 占位行：旧版双 chip 行叠显、内容到齐少一行整页上跳
    var showChipPlaceholder = true
    // 卡片文字区预留高（模块标题 34 / 猫源标题+备注 54），骨架同高不跳版
    var textReserve: CGFloat = 34
    // 调用方加载代次:骨架常驻期间外部触发新一轮加载(chip/重试)时
    // 计时归零,旧版 started 只在建视图时定格,8 秒出口按上一轮
    // 累计、刚切分类就弹重试(L-007 骨架出口假接线)
    var resetKey: Int = 0
    // 真实网格列数口径：模块 adaptive(minimum:104) 与骨架同；猫源真实
    // 网格固定 3 列，骨架 adaptive 在横屏/iPad 列数更多、卡宽不一致，
    // 骨架→内容整行跳版（L-007 残留），猫源传 fixedColumns=3 对齐
    var fixedColumns: Int? = nil
    @State private var started = Date()
    private var gridColumns: [GridItem] {
        if let fixedColumns {
            return Array(repeating: GridItem(.flexible(), spacing: 12), count: fixedColumns)
        }
        return [GridItem(.adaptive(minimum: 104), spacing: 12)]
    }
    var body: some View {
        VStack(spacing: 0) {
            if showChipPlaceholder {
                // 分类 chip 行占位：骨架期预留同高，chip 到齐不把网格顶下去跳版
                // 真实 chip 行是横滚；骨架固定 4×72+边距=344，窄窗
                // （分屏/<344pt）右端被裁，同改横滚不溢出（L-007 裁切残留）
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(0..<4, id: \.self) { _ in
                            SkeletonBlock(height: 32, radius: 16).frame(width: 72)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
                .background(Theme.card)
            }
            ScrollView {
                // 分区标题占位：真实内容有标题行（推荐/分类名+计数），
                // 旧骨架无此行，内容到齐网格被顶下约 40pt 跳版
                HStack(spacing: 8) {
                    SkeletonBlock(height: 24).frame(width: 90)
                    SkeletonBlock(height: 14).frame(width: 28)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.top, 12)
                LazyVGrid(columns: gridColumns, spacing: 16) {
                    ForEach(0..<18, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 6) {
                            SkeletonBlock(radius: Theme.Radius.m, aspect: 0.72)
                            VStack(alignment: .leading, spacing: 6) {
                                SkeletonBlock(height: 12)
                                SkeletonBlock(height: 10).frame(width: 60)
                                if textReserve > 40 {
                                    SkeletonBlock(height: 10).frame(width: 44)
                                }
                            }
                            .frame(height: textReserve, alignment: .topLeading)
                        }
                    }
                }
                .padding(16)
            }
        }
        // 骨架等待常驻（补-15）：已等待秒数+细进度从 0 秒起显，超 8 秒
        // 追加重试出口不干等 90 秒超时；走浮层不进布局流（旧版页脚
        // 插入把骨架网格顶缩跳版，与详情骨架同口径）
        .overlay(alignment: .bottom) {
            TimelineView(.periodic(from: started, by: 1)) { ctx in
                SkeletonWaitIndicator(
                    elapsed: max(0, Int(ctx.date.timeIntervalSince(started))),
                    onRetry: onRetry.map { retry -> () -> Void in
                        { started = Date(); retry() } })
            }
            .id(started)
        }
        .onChange(of: resetKey) { _ in started = Date() }
    }
}

// 骨架等待指示（补-15）：常驻已等待秒数+细进度，旧版 8 秒前整段
// 无任何反馈、用户分不清卡死还是在加载；超 8 秒追加慢提示+重试出口
struct SkeletonWaitIndicator: View {
    let elapsed: Int
    var onRetry: (() -> Void)? = nil
    var body: some View {
        VStack(spacing: 6) {
            Text(elapsed >= 5 ? "加载有点慢，可以再等等，或重试" : "正在加载…")
                .font(.footnote).foregroundStyle(.secondary)
            ProgressView().progressViewStyle(.linear).tint(Theme.accent)
                .frame(width: 160)
            if elapsed >= 5, let onRetry {
                Button("重试") { onRetry() }
                    .font(.footnote.bold())
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.bottom, 24)
        .accessibilityLabel("正在加载")
    }
}

// 慢加载出口（共享）：超 8 秒显已等待+重试，骨架/转圈五处统一接入防漏
struct SlowLoadingOverlay: View {
    var onRetry: (() -> Void)? = nil
    // 调用方加载代次：外部触发新一轮加载（非本浮层重试钮）时计时
    // 归零，与 Home/Detail 骨架同口径，旧版只认建视图时刻累计
    var resetKey: Int = 0
    @State private var started = Date()
    var body: some View {
        TimelineView(.periodic(from: started, by: 1)) { ctx in
            let elapsed = Int(ctx.date.timeIntervalSince(started))
            if elapsed >= 5 {
                SkeletonWaitIndicator(
                    elapsed: elapsed,
                    onRetry: onRetry.map { retry -> () -> Void in
                        { started = Date(); retry() } })
            }
        }
        .id(started)
        .onChange(of: resetKey) { _ in started = Date() }
    }
}

// 空列表态（四视频片A）：回包成功但条目为空（分类无内容/搜索无结果/
// 首页无推荐且无分类/猫源无站源）旧版落空网格整页空白无文案无出口；
// 模块页与猫源共用，认上下文给重试/返回
struct EmptyListView: View {
    var icon = "tray"
    let title: String
    var subtitle: String? = nil
    var actionLabel = "重试"
    var action: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(.secondary)
            Text(title).font(.headline)
            if let subtitle {
                Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
            Button(actionLabel) { action() }.font(.subheadline.bold())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(subtitle.map { "\(title)，\($0)" } ?? title)
    }
}

// 详情骨架：海报位（已缓存海报直接显）+标题+简介三行+线路 chip+选集网格，与真实布局同位
struct DetailSkeletonView: View {
    var posterURL: String? = nil
    var module: JSModule? = nil
    // 相对海报基址（退修片①）：调用方按条目 type/模块声明给，
    // 骨架与真头图同口径，相对图骨架期就不空白
    var baseURL: String? = nil
    var headers: [String: String]? = nil
    var title: String = ""
    var onRetry: (() -> Void)? = nil
    var resetKey: Int = 0
    @State private var started = Date()
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 头图高与真实 DetailHeroHeader 同口径（屏高 0.46）：
                // 旧骨架 16:9（390 宽仅 219pt，真头图约 354pt），
                // 内容到齐标题/下半页整块下跳（L-007 骨架残留）
                ZStack(alignment: .bottom) {
                    // 纯空白地址等同无图不挂灰框（真头图 hasImage
                    // 同口径）；无图透出 DetailBackdrop 取色背景
                    if let cleanPoster = LiveClassifier.firstNonEmpty([posterURL]) {
                        PosterImage(urlString: cleanPoster, module: module,
                                    baseURL: baseURL, headers: headers)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                    }
                    // 与真头图同渐变口径（含末端 bg 0.90 半透接
                    // 取色背景），骨架→内容不换边界形态
                    LinearGradient(stops: [.init(color: .black.opacity(0.38), location: 0),
                                           .init(color: .clear, location: 0.30),
                                           .init(color: .clear, location: 0.52),
                                           .init(color: Theme.bg.opacity(0.55), location: 0.78),
                                           .init(color: Theme.bg.opacity(0.80), location: 0.93),
                                           .init(color: Theme.bg.opacity(0.90), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                    HStack(alignment: .bottom, spacing: 14) {
                        SkeletonBlock(height: 112, radius: Theme.Radius.m)
                            .frame(width: 78)
                        VStack(alignment: .leading, spacing: 10) {
                        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            SkeletonBlock(height: 24).frame(width: 180)
                        }
                        else {
                            Text(title).font(.title2.bold()).multilineTextAlignment(.leading)
                                .lineLimit(3)
                        }
                        SkeletonBlock(height: 14).frame(width: 120)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                }
                .frame(height: UIScreen.main.bounds.height * 0.46)
                .clipped()
                VStack(alignment: .leading, spacing: 20) {
                    SkeletonBlock(height: 54, radius: Theme.Radius.xl)
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(height: 14)
                        SkeletonBlock(height: 14)
                        SkeletonBlock(height: 14).frame(width: 160)
                    }
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { _ in
                            SkeletonBlock(height: 32, radius: 16).frame(width: 84)
                        }
                    }
                    EpisodeStillCardSkeleton()
                    // 演员行骨架:真详情演员异步到齐整段出现,骨架期下半页
                    // 空白+到齐顶版(f7 7-18s);与真卡同尺寸76圆+名条横滚
                    VStack(alignment: .leading, spacing: 10) {
                        SkeletonBlock(height: 20).frame(width: 72)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 14) {
                                ForEach(0..<6, id: \.self) { _ in
                                    VStack(spacing: 6) {
                                        SkeletonBlock(height: 76, radius: 38)
                                            .frame(width: 76)
                                        SkeletonBlock(height: 10).frame(width: 56)
                                    }
                                    .frame(width: 84)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
            .detailPageWidth()
        }
        // 详情骨架等待常驻（补-15）：秒数+细进度从 0 秒起显，超 8 秒
        // 追加重试出口，detail 超时 90 秒内不干等
        .overlay(alignment: .bottom) {
            TimelineView(.periodic(from: started, by: 1)) { ctx in
                SkeletonWaitIndicator(
                    elapsed: max(0, Int(ctx.date.timeIntervalSince(started))),
                    onRetry: onRetry.map { retry -> () -> Void in
                        { started = Date(); retry() } })
            }
            .id(started)
        }
        .onChange(of: resetKey) { _ in started = Date() }
        .accessibilityLabel("正在加载")
    }
}

// 选集剧照占位：无剧照时集号+播放标占位，与真实剧照同尺寸同圆角，不跳版
struct EpisodeStillPlaceholder: View {
    var episode: Int? = nil
    // 诊断区分（BUG-25）：still 为空 vs 有地址拉图失败，占位上直接标明
    var reason: String? = nil
    var body: some View {
        ZStack {
            Theme.accentSoft
            VStack(spacing: 2) {
                Image(systemName: "play.rectangle.fill")
                    .foregroundStyle(Theme.accent)
                if let episode {
                    Text("第\(episode)集").font(.caption2.bold())
                        .foregroundStyle(Theme.accent)
                }
                if let reason {
                    Text(reason).font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
        .accessibilityLabel(episode.map { "第\($0)集，\(reason ?? "无剧照")" } ?? (reason ?? "无剧照"))
    }
}

// 播放页阶段加载：黑底+顶栏叉/标题立即显可点+中央菊花+阶段文案；
// 超时（默认解析 10 秒）显诊断与重试/取消出口，不干等
struct PlayerLoadingView: View {
    let title: String
    let stage: String
    // 海报底（录屏实锤：探测期纯黑+灰菊花干等 3.7 秒）：详情海报
    // 模糊压暗垫底，解析/探测/切集三阶段同口径，不再整屏黑
    var poster: String? = nil
    var posterModule: JSModule? = nil
    var posterBaseURL: String? = nil
    var timeout: Double = 10
    var onCancel: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var extraActionLabel: String? = nil
    var onExtraAction: (() -> Void)? = nil
    @State private var started = Date()
    @State private var elapsed: Double = 0
    // 阶段文案人话化：内部词（解析地址/探测流形态）不上屏
    private var humanStage: String { PlayerStageText.human(stage) }
    // 慢出口提前：不等满 timeout（解析 8 秒干等实锤），4 秒起
    // 给重试/取消，timeout 只作上限口径保留接口
    private var slowAfter: Double { min(timeout, 4) }
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // 无海报/海报拉不到时不纯黑干等(f7黑屏):深色渐变底无条件垫,
            // 海报只作增强叠加
            LinearGradient(colors: [Color(red:0.07,green:0.09,blue:0.14),
                                    Color.black],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea().allowsHitTesting(false)
            if let poster, !poster.isEmpty {
                PosterImage(urlString: poster, module: posterModule,
                            baseURL: posterBaseURL, transparentPlaceholder: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .scaleEffect(1.12)
                    .ignoresSafeArea()
                    .blur(radius: 28)
                    .overlay(Color.black.opacity(0.55).ignoresSafeArea())
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if let onCancel {
                        Button { onCancel() } label: {
                            Image(systemName: "xmark").font(.headline)
                                .frame(width: 44, height: 44)
                                .background(.ultraThinMaterial, in: Circle())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("关闭")
                    }
                    Text(title).font(.headline).foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                Spacer()
                VStack(spacing: 16) {
                    // 加载图标与三内核缓冲卡同款像素条（旧版系统菊花
                    // 灰小如星号，与播放期等待屏割裂，录屏实锤）
                    PixelWaitBar()
                    Text(humanStage).font(.subheadline).foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                    if elapsed >= slowAfter {
                        Text("有点慢，可能是网络或源站的问题，可以重试或换一条线路")
                            .font(.footnote).foregroundStyle(.orange)
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        HStack(spacing: 14) {
                            if let onRetry {
                                Button("重试") { started = Date(); elapsed = 0; onRetry() }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20).padding(.vertical, 10)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                            }
                            if let extraActionLabel, let onExtraAction {
                                Button(extraActionLabel) { onExtraAction() }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20).padding(.vertical, 10)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                            }
                            if let onCancel {
                                Button("取消") { onCancel() }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20).padding(.vertical, 10)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                            }
                        }
                    } else if let extraActionLabel, let onExtraAction {
                        Button(extraActionLabel) { onExtraAction() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                            .buttonStyle(PressableButtonStyle())
                    }
                }
                Spacer()
            }
        }
        .task {
            started = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                elapsed = Date().timeIntervalSince(started)
            }
        }
        // 根层黑底真全屏：一圈白边根治，呈现/导航容器底色不露
        .background(Color.black.ignoresSafeArea())
        .ignoresSafeArea()
        // 探测/解析期同播放期藏状态栏（直连/猫源入口旧版漏藏，
        // 顶部浅灰状态条压黑屏，录屏实锤；模块路宿主已藏不冲突）
        .statusBarHidden(true)
    }
}

// 简介展开：3 行截断 + 展开/收起，高度动画。TMDB/Emby/猫源/Hamo 详情共用。
struct ExpandableText: View {
    let text: String
    var color: Color = .primary
    @State private var showSheet = false
    var body: some View {
        // Rex：简介 2 行截断，点开底部大圆角 sheet 全文（四详情共用）
        Button { if text.count > 60 { showSheet = true } } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(text).font(.subheadline).foregroundStyle(color)
                    .lineLimit(2).multilineTextAlignment(.leading)
                    // 简介必须在栏宽内换行不撑页：禁横向 fixedSize
                    // 理想宽（长简介单行理想宽曾参与整页宽度协商）
                    .fixedSize(horizontal: false, vertical: true)
                if text.count > 60 {
                    Text("更多").font(.subheadline.bold()).foregroundStyle(Theme.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .sheet(isPresented: $showSheet) {
            VStack(alignment: .leading, spacing: 16) {
                Text("简介").font(.title3.bold())
                ScrollView {
                    Text(text).font(.body).lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.regularMaterial)
            .presentationDetents([.medium, .large])
            .presentationCornerRadius(28)
            .presentationDragIndicator(.visible)
        }
    }
}

@main
struct MerlinPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = ModuleStore()
    @StateObject private var embyStore = EmbyStore()
    var body: some Scene {
        WindowGroup {
            RootView()
                .task {
                    CatNode.shared.startIfDownloaded()
                    // P1-播8 启动清重封装孤儿临时目录（杀 App 残留），
                    // 后台跑不挡首屏；活跃会话目录登记在册不会误删
                    Task.detached(priority: .background) {
                        RemuxSession.cleanupOrphans()
                    }
                }
                .environmentObject(store)
                .environmentObject(embyStore)
                // P2-1 跟随系统深色；动态字体封顶 accessibility3 防网格爆版
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        }
    }
}

// LibraryView（媒体库方块网格 + 文件夹，FEAT-08）已移至 LibraryGrid.swift

struct ModuleCard: View {
    let module: JSModule
    var body: some View {
        SourceRowCard(title: module.name, subtitle: module.subscriptionName.map { "Hamo 模块 · v\(module.version) · \($0)" } ?? "Hamo 模块 · v\(module.version)") {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.l).fill(Theme.gradient)
                // 底符号常驻（BUG-46）：旧版只在无 icon 时画符号，icon
                // 有值但加载失败时透明占位露纯渐变空白；符号垫底，
                // 图到齐盖住、失败露符号不空白
                Image(systemName: "film.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                if let icon = module.icon, !icon.isEmpty {
                    // 改走 PosterImage 三级缓存+命中计数（旧 AsyncImage 绕过缓存）
                    PosterImage(urlString: icon, module: module,
                                baseURL: module.imageBaseURL,
                                transparentPlaceholder: true)
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                }
            }
        }
    }
}

struct ImportView: View {
    @EnvironmentObject var store: ModuleStore
    @Environment(\.dismiss) var dismiss
    @State private var urlText = ""
    @State private var busy = false
    @State private var error: String?
    @State private var showFile = false
    @State private var pasteText = ""
    @State private var result: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 18) {
                    Text("从直链导入（模块 / 订阅）").font(.headline)
                    TextField("https://…/module.js 或 subscription.hawk", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(14)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                    Button {
                        Task { await importURL() }
                    } label: {
                        HStack {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? (store.importProgress ?? "导入中…") : "导入")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                        .foregroundStyle(.white)
                    }
                    .disabled(busy || urlText.isEmpty)
                    Button { showFile = true } label: {
                        Label("从文件导入（.js / .hawk）", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                    }
                    Text("粘贴代码 / 订阅清单导入").font(.headline)
                    TextEditor(text: $pasteText)
                        .frame(height: 90)
                        .padding(8)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                        .scrollContentBackground(.hidden)
                    Button {
                        Task { await importPaste() }
                    } label: {
                        Text("导入粘贴的内容").font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                    }
                    .disabled(busy || pasteText.isEmpty)
                    if let result {
                        Text(result).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                    Spacer()
                }
                .padding(20)
            }
            .navigationTitle("导入模块 / 订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? "取消" : "完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showFile) {
                DocumentPicker { url in
                    Task { await importFile(url) }
                }
            }
        }
    }

    private func importURL() async {
        busy = true; error = nil; result = nil
        do {
            let r = try await store.importURL(urlText)
            if r.isSubscription || !r.failures.isEmpty || !r.skipped.isEmpty { result = r.summary } else { dismiss() }
        } catch { self.error = error.localizedDescription }
        busy = false
    }
    private func importPaste() async {
        busy = true; error = nil; result = nil
        do {
            let r = try await store.importAnyCode(pasteText)
            if r.isSubscription || !r.failures.isEmpty || !r.skipped.isEmpty { result = r.summary } else { dismiss() }
        } catch { self.error = error.localizedDescription }
        busy = false
    }
    private func importFile(_ url: URL) async {
        busy = true; error = nil; result = nil
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            guard data.count <= 1_500_000 else {
                throw JSError.message("文件过大（上限 1,500,000 字节）")
            }
            let r = try await store.importAny(data: data, sourceURL: nil)
            if r.isSubscription || !r.failures.isEmpty || !r.skipped.isEmpty { result = r.summary } else { dismiss() }
        } catch { self.error = error.localizedDescription }
        busy = false
    }
}

// MARK: - 模块首页
struct ModuleHomeView: View {
    let module: JSModule
    var initialKeyword: String = ""
    @State private var categories: [Category] = []
    @State private var selected: Category?
    @State private var selectedChild: Category?
    @State private var topFilters: [Category.Filter] = []
    private var effectiveCategory: Category? { selectedChild ?? selected }
    private var effectiveFilters: [Category.Filter] {
        if let f = effectiveCategory?.filters, !f.isEmpty { return f }
        if let f = selected?.filters, !f.isEmpty { return f }
        return topFilters
    }
    @State private var items: [Item] = []
    @State private var page = 1
    @State private var filters: [String: String] = [:]
    // 筛选默认折叠（片C）：只留折叠条一行，点开才展全部筛选行
    @State private var filterExpanded = false
    private var filterSummary: String {
        effectiveFilters.compactMap { f -> String? in
            guard let v = filters[f.key], !v.isEmpty,
                  let opt = f.options.first(where: { $0.value == v }),
                  !["全部", "不限", "默认"].contains(opt.name) else { return nil }
            return "\(f.name):\(opt.name)"
        }.joined(separator: "·")
    }
    // 初始即 loading：推入首帧出骨架，不先空网格白闪一帧等 .task 置位（L-007 过渡）
    @State private var loading = true
    @State private var error: String?
    @State private var keyword = ""
    @State private var searching = false
    @State private var hasMore = true
    @State private var generation = 0
    @State private var homeMode = true
    // 切分类闪旧：分区标题只认条目归属（回包成功才换），旧版 chip 一点
    // 标题先变新分类、条目还是旧的整屏闪旧；switching 同步置位压暗禁点，
    // 回顶等回包后，不在旧内容上先跳顶
    @State private var itemsOwnerTitle = "推荐"
    @State private var switching = false
    @State private var pendingScrollTop = false
    // 条目 actions 长按（监工FAIL覆盖面）：与首页分区同口径，
    // running 串行防连点，refresh 认当前态 retryCurrent 重拉
    @State private var runningItemActionId: String? = nil
    // 片3-6 长分类/长筛选选择器（>12 项出「全部」入口）
    @State private var filterPicker: FilterPickerRequest? = nil
    @Namespace private var chipNS

    private var host: JSModuleHost { JSModuleHost(module: module) }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                // 搜索期保留 chip 行（旧版整行消失、内容上跳，取消搜索又顶下）；
                // 点 chip 走 loadCategory 并清 searching，与猫源同口径
                if !categories.isEmpty || !effectiveFilters.isEmpty {
                    categoryRow
                    let f = effectiveFilters
                    if !f.isEmpty {
                        VStack(spacing: 0) {
                            FilterCollapseBar(expanded: $filterExpanded, summary: filterSummary)
                            if filterExpanded {
                        VStack(alignment: .leading, spacing: 6) {
                            if effectiveCategory == nil {
                                // 协议（hamo_source §5/§6）：filters 只挂分类下、categoryId
                                // 必填为 home 分类 id，home 入参只有 extra。模块无分类只回
                                // 顶层筛选时无协议入口可调，chip 不可点并明说，不做死按钮
                                Text("模块未给分类，筛选不可用")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(f) { filter in
                                filterRow(filter)
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 10)
                            }
                        }
                        .background(Theme.card)
                        .overlay(alignment: .bottom) { Rectangle().fill(Theme.separator).frame(height: 1) }
                        .animation(nil, value: effectiveCategory?.id)
                    } else {
                        Rectangle().fill(Theme.separator).frame(height: 1)
                    }
                }
                // 切分类/搜索细进度：固定 4pt 槽位常驻（旧版进度条插入/移除
                // 把下方内容顶下又弹回跳版）；旧内容保留不整页清空（BUG-22）
                Color.clear.frame(height: 4)
                    .overlay {
                        if loading && !items.isEmpty {
                            ProgressView().progressViewStyle(.linear).tint(Theme.accent)
                        }
                    }
                if error != nil, !items.isEmpty, !loading {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text("加载失败，仍显示「\(itemsOwnerTitle)」").font(.caption)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button("重试") { switching = true; Task { await retryCurrent() } }
                            .font(.caption.bold())
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Theme.card)
                }
                if loading && items.isEmpty {
                    HomeSkeletonView(onRetry: { Task { await retryCurrent() } },
                                     showChipPlaceholder: categories.isEmpty && effectiveFilters.isEmpty,
                                     resetKey: generation)
                } else if let error, items.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal)
                        Button("重试") { Task { await retryCurrent() } }
                    }
                    Spacer()
                } else if items.isEmpty && !switching {
                    // 成功回包但为空（分类无内容/搜索无结果/首页无推荐无分类）：
                    // 旧版落空网格整页空白；认上下文给出口
                    if searching {
                        EmptyListView(icon: "magnifyingglass", title: "无搜索结果",
                                      subtitle: "换个关键词试试，或返回首页",
                                      actionLabel: "返回首页") {
                            keyword = ""; searching = false
                            Task { await loadHome() }
                        }
                    } else {
                        EmptyListView(title: homeMode ? "暂无内容" : "该分类暂无内容",
                                      subtitle: "这里暂时没有内容，可重试或换个分类") {
                            Task { await retryCurrent() }
                        }
                    }
                } else {
                    ScrollViewReader { proxy in
                    ScrollView {
                        Color.clear.frame(height: 1).id("top")
                        if !items.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(itemsOwnerTitle)
                                    .font(.title3.bold())
                                Text("\(items.count)").font(.subheadline).foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 16).padding(.top, 12)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)],
                                  spacing: 16) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                NavigationLink {
                                    ModuleItemDestination(module: module, item: item)
                                } label: { ItemCard(item: item, module: module,
                                                baseURL: module.imageBaseURL) }
                                .buttonStyle(PressableButtonStyle())
                                .modifier(ItemActionsMenu(module: module, item: item,
                                                          runningId: $runningItemActionId,
                                                          onRefresh: { Task { await retryCurrent() } }))
                                .onAppear {
                                    // 提前 9 条触发：只等最后一条 onAppear 在 LazyVGrid 里不可靠
                                    // （末行未完全进入/复用时可能不触发，列表就停在第一页）
                                    if idx >= items.count - 9 { Task { await loadMore() } }
                                }
                            }
                        }
                        .padding(16)
                        // 1.1.22 切分类：去 id 换身份+offset 上移（旧版旧内容停留、
                        // 回包后整块从下面弹上）；加载中旧内容压暗明示非新分类，
                        // 回包直接替换。generation 守卫不变，快速连切不串台。
                        // 压暗不带动画：chip 滑动+回顶+压暗三动画叠加是过渡瑕疵源（L-007）
                        .allowsHitTesting(!switching)
                        if loading { ProgressView().padding(.bottom, 20) }
                        else if hasMore {
                            // 页脚兜底：自动触发失效时用户可手动续拉，不停在第一页；
                            // 首页态同样给入口（home 无 page，续拉走首分类，见 continueHome）
                            Button("加载更多") { Task { await loadMore() } }
                                .padding(.bottom, 20)
                        }
                    }
                    .refreshable { await loadHome(forceRefresh: true) }
                    // 切分类骨架层（补-11）：switching 期叠骨架（秒数+
                    // 细进度常驻）；旧网格 switching 期 opacity 0 +
                    // 骨架背景不透明，旧分类不透骨架残影（猫源片同病
                    // 同修法），回包整层撤下
                    // 整表同隐含标题行，骨架与旧表不同时渲染
                    // （监工FAIL模块双份：旧版只隐网格、标题行与
                    // 骨架双份同屏）
                    .opacity(switching ? 0 : 1)
                    .animation(nil, value: switching)
                    .overlay {
                        if switching {
                            HomeSkeletonView(onRetry: { Task { await retryCurrent() } },
                                             showChipPlaceholder: false,
                                             resetKey: generation)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Theme.bg)
                        }
                    }
                    .onChange(of: switching) { now in
                        // 回包落地才回顶：旧版点 chip 先在旧内容上跳顶闪旧
                        if !now && pendingScrollTop {
                            pendingScrollTop = false
                            proxy.scrollTo("top", anchor: .top)
                        }
                    }
                    }
                }
            }
        }
        .navigationTitle(module.name)
        .navigationBarTitleDisplayMode(.inline)
        .filterPickerSheet($filterPicker)
        .searchable(text: $keyword, prompt: "搜索")
        .onChange(of: keyword) { newValue in
            if newValue.isEmpty && searching {
                searching = false
                Task { await loadHome() }
            }
        }
        .onSubmit(of: .search) {
            if keyword.isEmpty {
                searching = false
                Task { await loadHome() }
            } else {
                searching = true; switching = true; pendingScrollTop = true
                Task { await loadSearch(reset: true) }
            }
        }
                .task {
            if !initialKeyword.isEmpty && items.isEmpty {
                keyword = initialKeyword
                searching = true
                await loadSearch(reset: true)
            } else if items.isEmpty { await loadHome() }
        }
    }

    // 分类行抽出 body（type-check 跨度门禁）：逻辑零改动
    @ViewBuilder private var categoryRow: some View {
                    if !categories.isEmpty {
                    // 分类+子分类合并一行横滚（补-10）：旧版双 chip 行
                    // 占两行高、子分类出现/消失整页跳版；子分类接在
                    // 分类后以分隔线分段，选中滑动/点击接线不变。
                    // chip 行不套横滚吸附（变宽 chip 吸附停位半截）
                    ScrollViewReader { catProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if categories.count > 12 {
                                FilterPickerButton(count: categories.count) {
                                    filterPicker = FilterPickerRequest(
                                        title: "分类",
                                        options: categories.map {
                                            (id: $0.id, label: $0.name) },
                                        selectedId: selected?.id,
                                        onSelect: { id in
                                            guard let c = categories.first(
                                                where: { $0.id == id }),
                                                  selected?.id != c.id
                                            else { return }
                                            selected = c
                                            switching = true
                                            pendingScrollTop = true
                                            selectedChild = nil
                                            filters = [:]
                                            filterExpanded = false
                                            Task { await loadCategory(reset: true) }
                                        })
                                }
                            }
                            ForEach(categories) { c in
                                chip(c.name, active: selected?.id == c.id, slideId: "chip-cat",
                                     select: { selected = c }) {
                                    switching = true; pendingScrollTop = true
                                    selectedChild = nil
                                    filters = [:]
                                    filterExpanded = false
                                    Task { await loadCategory(reset: true) }
                                }
                                .id("cat|" + c.id)
                            }
                            if let kids = selected?.children, !kids.isEmpty {
                                Rectangle().fill(Theme.separator)
                                    .frame(width: 1, height: 18)
                                Group {
                                    chip("全部", active: selectedChild == nil, slideId: "chip-subcat",
                                         select: { selectedChild = nil }) {
                                        switching = true; pendingScrollTop = true
                                        filters = [:]
                                        filterExpanded = false
                                        Task { await loadCategory(reset: true) }
                                    }
                                    if kids.count > 12 {
                                        FilterPickerButton(count: kids.count) {
                                            filterPicker = FilterPickerRequest(
                                                title: "子分类",
                                                options: kids.map {
                                                    (id: $0.id, label: $0.name) },
                                                selectedId: selectedChild?.id,
                                                onSelect: { id in
                                                    guard let c = kids.first(
                                                        where: { $0.id == id }),
                                                          selectedChild?.id != c.id
                                                    else { return }
                                                    selectedChild = c
                                                    switching = true
                                                    pendingScrollTop = true
                                                    filters = [:]
                                                    filterExpanded = false
                                                    Task { await loadCategory(reset: true) }
                                                })
                                        }
                                    }
                                    ForEach(kids) { c in
                                        chip(c.name, active: selectedChild?.id == c.id, slideId: "chip-subcat",
                                             select: { selectedChild = c }) {
                                            switching = true; pendingScrollTop = true
                                            filters = [:]
                                            filterExpanded = false
                                            Task { await loadCategory(reset: true) }
                                        }
                                        .id("sub|" + c.id)
                                    }
                                }
                                .animation(nil, value: selected?.id)
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                    }
                    .background(Theme.card)
                    // 片3-6 选中分类跳入可见区（长列表选中在
                    // 屏外时打开/切换都滚到选中 chip 居中）
                    .onAppear {
                        if let sel = selected,
                           let idx = categories.firstIndex(
                               where: { $0.id == sel.id }), idx >= 4 {
                            catProxy.scrollTo("cat|" + sel.id, anchor: .center)
                        }
                    }
                    .onChange(of: selected?.id) { _, newId in
                        guard let newId,
                              let idx = categories.firstIndex(
                                  where: { $0.id == newId }), idx >= 4
                        else { return }
                        withAnimation(Theme.Motion.scroll) {
                            catProxy.scrollTo("cat|" + newId, anchor: .center)
                        }
                    }
                    }
                    }
    }

    // 片3-6 单行筛选：>12 项出「全部」选择器入口，选中
    // chip 打开/切换时滚入可见区；选择接线与旧 chip 一致
    @ViewBuilder private func filterRow(_ filter: Category.Filter) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(filter.name).font(.caption.bold())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if filter.options.count > 12 {
                            FilterPickerButton(count: filter.options.count) {
                                filterPicker = FilterPickerRequest(
                                    title: filter.name,
                                    options: filter.options.map {
                                        (id: $0.value, label: $0.name) },
                                    selectedId: filters[filter.key] ?? "",
                                    onSelect: { value in
                                        guard effectiveCategory != nil,
                                              filters[filter.key] != value
                                        else { return }
                                        filters[filter.key] = value
                                        switching = true
                                        pendingScrollTop = true
                                        Task { await loadCategory(reset: true) }
                                    })
                            }
                            .disabled(effectiveCategory == nil)
                            .opacity(effectiveCategory == nil ? 0.45 : 1)
                        }
                        ForEach(filter.options) { opt in
                            chip(opt.name, active: (filters[filter.key] ?? "") == opt.value, slideId: "chip-\(filter.key)",
                                 select: { if effectiveCategory != nil { filters[filter.key] = opt.value } }) {
                                guard effectiveCategory != nil else { return }
                                switching = true; pendingScrollTop = true
                                Task { await loadCategory(reset: true) }
                            }
                            .disabled(effectiveCategory == nil)
                            .opacity(effectiveCategory == nil ? 0.45 : 1)
                            .id("f|" + filter.key + "|" + opt.value)
                        }
                    }
                }
                .onAppear {
                    let sel = filters[filter.key] ?? ""
                    if let idx = filter.options.firstIndex(
                        where: { $0.value == sel }), idx >= 4 {
                        proxy.scrollTo("f|" + filter.key + "|" + sel,
                                       anchor: .center)
                    }
                }
                .onChange(of: filters[filter.key]) { _, newValue in
                    guard let sel = newValue,
                          let idx = filter.options.firstIndex(
                              where: { $0.value == sel }), idx >= 4
                    else { return }
                    withAnimation(Theme.Motion.scroll) {
                        proxy.scrollTo("f|" + filter.key + "|" + sel,
                                       anchor: .center)
                    }
                }
            }
        }
    }

    // 只让选中高亮滑动进动画事务:switching/子分类行/筛选行/回顶
    // 跟着 withAnimation 一起变是过渡残影与整块弹跳源(L-007),
    // select 动画、after 同帧无动画落地
    private func chip(_ title: String, active: Bool, slideId: String,
                      select: @escaping () -> Void,
                      after: @escaping () -> Void) -> some View {
        Button {
            withAnimation(Theme.Motion.base) { select() }
            after()
        } label: {
            Text(title)
                .font(.subheadline.weight(active ? .bold : .regular))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background {
                    // 选中高亮在 chip 间滑动（matchedGeometry），同行共用 slideId、行间隔离防串
                    if active {
                        Capsule().fill(Theme.accent)
                            .matchedGeometryEffect(id: slideId, in: chipNS)
                    } else {
                        Capsule().fill(Theme.accentSoft)
                            .overlay(Capsule().stroke(Theme.chipBorder, lineWidth: 1))
                    }
                }
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(PressableButtonStyle())
    }

    // 骨架/错误重试认上下文（自审P1）：搜索/分类骨架点重试旧版
    // 一律回首页换页；按当前态分发
    private func retryCurrent() async {
        if searching { await loadSearch(reset: true) }
        else if !homeMode, effectiveCategory != nil { await loadCategory(reset: true) }
        else { await loadHome(forceRefresh: true) }
    }
    private func loadHome(forceRefresh: Bool = false) async {
        generation += 1; let gen = generation
        loading = true; error = nil; searching = false; homeMode = true
        if !items.isEmpty { switching = true }
        // 落盘先显：冷启动不等网络，骨架只在无缓存时出现
        if items.isEmpty, !forceRefresh, let cached = HomeCache.load(module) {
            categories = cached.categories
            if let f = cached.filters, !f.isEmpty { topFilters = f }
            items = dedupe(cached.items)
            selected = cached.categories.first
        }
        do {
            let r: HomeResult = try await host.call("home", params: ["extra": [:]], forceRefresh: forceRefresh)
            guard gen == generation else { return }
            HomeCache.save(module, r)
            categories = r.categories
            if let f = r.filters, !f.isEmpty { topFilters = f }
            items = dedupe(r.items)
            page = 1
            // 每次刷新按 id 重绑选中分类：旧对象 filters/children 过时会导致筛选行消失
            selected = r.categories.first { $0.id == selected?.id } ?? r.categories.first
            selectedChild = selected?.children?.first { $0.id == selectedChild?.id }
            // home 按协议无 page（只回推荐第一批，如半糖 home 恒 50 条），
            // 有分类时首页可续拉：滚到底/页脚走 continueHome 接首分类分页；
            // 无分类的模块 home 即全部，协议无分页入口，hasMore=false 明说边界
            hasMore = !items.isEmpty && selected != nil
            itemsOwnerTitle = "推荐"
            if items.isEmpty, selected != nil {
                // home 只给分类不给条目：落首分类第一页，分页由 loadCategory 接管
                loading = false
                await loadCategory(reset: true)
                return
            }
        } catch { if gen == generation { self.error = error.localizedDescription } }
        if gen == generation { loading = false; switching = false }
    }
    private func dedupe(_ list: [Item]) -> [Item] {
        var seen = Set<String>(); return list.filter { seen.insert($0.id).inserted }
    }
    private func loadCategory(reset: Bool) async {
        guard let c = effectiveCategory else { switching = false; return }
        // 搜索期 chip 行保留可点：切分类即退出搜索态（旧版 searching 不清，
        // loadMore/retryCurrent 仍按搜索分发串台）；与猫源 loadCategory 同口径
        if reset { page = 1; generation += 1; homeMode = false; switching = true; searching = false }
        let gen = generation
        loading = true; error = nil
        do {
            // Rex 参数全字符串：未声明 page 时宿主 compose 不字符串化，
            // 传 Int 数字会原样进 JS（监工 R-21），一律传字符串
            let r: ListResult = try await host.call("category", params: [
                "categoryId": c.id, "page": String(page), "filters": filters, "extra": [:]])
            guard gen == generation else { return }
            if reset {
                items = dedupe(r.items); hasMore = !r.items.isEmpty
                itemsOwnerTitle = c.name
            } else {
                let known = Set(items.map { $0.id })
                let fresh = dedupe(r.items).filter { !known.contains($0.id) }
                items += fresh
                // 空页结束（协议 6.3）；整页重复也结束，否则没有新末条触发下一页、假死在当前页
                if fresh.isEmpty { hasMore = false }
            }
            if let f = r.filters, !f.isEmpty { topFilters = f }
            if let cats = r.categories, !cats.isEmpty {
                categories = cats
                selected = cats.first { $0.id == selected?.id } ?? selected
                selectedChild = selected?.children?.first { $0.id == selectedChild?.id } ?? selectedChild
            }
        } catch {
            if gen == generation {
                self.error = error.localizedDescription
                if !reset { page = max(1, page - 1) }
            }
        }
        if gen == generation { loading = false; if reset { switching = false } }
    }
    private func loadSearch(reset: Bool) async {
        if reset { page = 1; generation += 1; homeMode = false; switching = true }
        let gen = generation
        loading = true; error = nil
        do {
            let r: ListResult = try await host.call("search", params: [
                "keyword": keyword, "page": String(page), "extra": [:]])
            guard gen == generation else { return }
            if reset {
                items = dedupe(r.items); hasMore = !r.items.isEmpty
                itemsOwnerTitle = "搜索结果"
            } else {
                let known = Set(items.map { $0.id })
                let fresh = dedupe(r.items).filter { !known.contains($0.id) }
                items += fresh
                if fresh.isEmpty { hasMore = false }
            }
        } catch {
            if gen == generation {
                self.error = error.localizedDescription
                if !reset { page = max(1, page - 1) }
            }
        }
        if gen == generation { loading = false; if reset { switching = false } }
    }
    private func loadMore() async {
        if loading || !hasMore { return }
        if searching {
            page += 1
            await loadSearch(reset: false)
        } else if homeMode {
            await continueHome()
        } else if selected != nil {
            page += 1
            await loadCategory(reset: false)
        }
    }
    // 首页续拉（BUG-24 片B）：home 协议无 page、只回第一批（半糖恒 50 条），
    // 旧版 homeMode 直接禁 loadMore+藏页脚，首页滚到底停在 50 条不能续拉。
    // 修法不编造 home 分页字段：先探当前分类第 1 页与首页条目重合度——
    // 首页即该分类第一页（半糖 home=公开房 page1）则接第 2 页 append；
    // 不重合（首页是精选推荐）则切到该分类全表第一页再分页，不混排不跳页。
    private func continueHome() async {
        guard let c = effectiveCategory else { hasMore = false; return }
        generation += 1; let gen = generation
        loading = true; error = nil
        do {
            let first: ListResult = try await host.call("category", params: [
                "categoryId": c.id, "page": "1", "filters": filters, "extra": [:]])
            guard gen == generation else { return }
            let firstItems = dedupe(first.items)
            if firstItems.isEmpty { hasMore = false; loading = false; return }
            let known = Set(items.map { $0.id })
            let overlap = firstItems.filter { known.contains($0.id) }.count
            homeMode = false
            if overlap * 2 >= firstItems.count && items.count >= firstItems.count {
                // 首页已是整页：直接接第 2 页（去重、整页无新条目判结束）
                page = 2
                let second: ListResult = try await host.call("category", params: [
                    "categoryId": c.id, "page": "2", "filters": filters, "extra": [:]])
                guard gen == generation else { return }
                let fresh = dedupe(second.items).filter { !known.contains($0.id) }
                items += fresh
                hasMore = !fresh.isEmpty
                if let f = second.filters, !f.isEmpty { topFilters = f }
            } else {
                // 首页是精选：切分类全表第一页，后续滚到底走 loadCategory 分页
                items = firstItems
                itemsOwnerTitle = c.name
                page = 1
                hasMore = true
                if let f = first.filters, !f.isEmpty { topFilters = f }
            }
        } catch {
            // 失败不跳页不丢首页：留在 homeMode，hasMore 保留，页脚可重试
            if gen == generation { homeMode = true; page = 1 }
        }
        if gen == generation { loading = false }
    }
}

struct ItemCard: View {
    let item: Item
    var module: JSModule? = nil
    // 相对封面基址（退修片①）：调用方传模块声明基址
    // （JSModule.imageBaseURL），tmdb 条目在卡内覆盖为 TMDB
    // CDN 基址；未传时回落 module 自身声明，不猜 link 域名
    var baseURL: String? = nil
    // 直播形态（显式 isLive/type 含 live 且非回放）或横图走横卡
    // ~1.6（BUG-36）：旧版无 aspectRatio 恒 0.72 竖卡，直播横封面
    // 被竖裁、左下角状态/主播信息全切掉；横卡+左下对齐填充保
    // 左下角不裁。竖图/无形态信息维持 0.72 竖卡
    private var isLiveForm: Bool {
        if let v = item.isLive { return v }
        if item.isLiveContent { return true }
        guard let t = item.type?.lowercased(), !LiveClassifier.isReplayText(t)
        else { return false }
        return t.contains("live") || t.contains("直播")
    }
    private var cardAspect: CGFloat {
        if isLiveForm { return 1.6 }
        if let a = item.aspectRatio, a.isFinite, a > 0 {
            // 横图按横卡封顶 1.78、竖图按原比例封底 0.3
            return CGFloat(a >= 1 ? min(max(a, 1.3), 1.78)
                                  : min(max(a, 0.3), 1.0))
        }
        return 0.72
    }
    private var isLandscapeCard: Bool { cardAspect >= 1 }
    // 列表卡备图链（全量自查5）：旧版只传 item.poster 单图，
    // 主图过期/404 时列表卡同详情旧病等待重试不切备图。候选
    // 同详情 posterChain 口径全表清洗去重，主图失败逐个切
    // detailPoster/coverUrl/backdrop/backdropPaths。构造时算
    // 一次存下，body 多次求值不重复清洗
    private let coverChain: [String]
    init(item: Item, module: JSModule? = nil, baseURL: String? = nil) {
        self.item = item
        self.module = module
        self.baseURL = baseURL
        self.coverChain = PeopleCleaner.cleanAvatarChain(
            [item.poster, item.detailPoster, item.coverUrl, item.backdrop]
            + (item.backdropPaths ?? []).map { $0 as String? })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                Color.clear
                    .aspectRatio(cardAspect, contentMode: .fit)
                    .overlay {
                        PosterImage(urlString: coverChain.first, module: module,
                                    baseURL: PosterURLResolver.moduleBase(
                                        module, itemTypes: [item.type])
                                        ?? baseURL,
                                    headers: item.customHeaders,
                                    fallbackURLStrings: Array(coverChain.dropFirst()),
                                    fillAlignment: isLandscapeCard ? .bottomLeading : .center)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
                if let status = item.status, !status.isEmpty {
                    Text(status)
                        .font(.caption2.weight(.medium)).lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            Text(item.title).font(.footnote.weight(.medium)).lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.status.map { "\(item.title)，\($0)" } ?? item.title)
    }
}

// 封面缓存命中计数（效率自查缺口：命中率无日志未证）：内存/磁盘/网络/lazy
// 四路计数，每 100 次落一条 [CoverCache] 日志，真机滚动一轮可算命中率
enum CoverCacheStats {
    private static let lock = NSLock()
    private static var mem = 0, disk = 0, net = 0, lazy = 0
    static func hit(_ kind: String) {
        lock.lock()
        switch kind { case "mem": mem += 1; case "disk": disk += 1
                      case "lazy": lazy += 1; default: net += 1 }
        let total = mem + disk + net + lazy
        let snapshot = (mem, disk, net, lazy)
        lock.unlock()
        if total % 100 == 0 {
            NSLog("[CoverCache] total=%d mem=%d disk=%d lazy=%d net=%d hitRate=%.2f",
                  total, snapshot.0, snapshot.1, snapshot.2, snapshot.3,
                  Double(snapshot.0 + snapshot.1 + snapshot.2) / Double(total))
        }
    }
}
struct PosterImage: View {
    // 缓存限量：旧版无上限，全尺寸图越积越多触发内存警告整表清空，
    // 滚动中批量重解码掉帧。按解码后字节计 cost
    static let lazyCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.totalCostLimit = 50 * 1024 * 1024
        return c
    }()
    static let imageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 150 * 1024 * 1024
        c.countLimit = 300
        return c
    }()
    // 在途去重+负缓存：同图多 cell 只发一请求（旧版各拉各的）；
    // 失败图 30 秒内不再重试（旧版 5 分钟：首进冷启动批量失败后整屏
    // 空白封面钉死 5 分钟，半糖/SM 首进空白实锤 L-007）
    private static let flightLock = NSLock()
    private static var negativeUntil: [String: Date] = [:]
    private static var lastPruneAt = Date.distantPast
    static func clearNegative(_ key: String) {
        flightLock.lock(); negativeUntil[key] = nil; flightLock.unlock()
    }
    static func negativeRemaining(_ key: String) -> TimeInterval {
        flightLock.lock(); defer { flightLock.unlock() }
        return max(negativeUntil[key]?.timeIntervalSinceNow ?? 0, 0)
    }
    // 封面并发门:整屏 50 张同时拉图打爆站方/JS 宿主,批量超时后负缓存
    // 整屏空白。封顶 12 路排队(L-007 封面空白)。
    // 排队可取消(监工 F2):等待者带 id 登记,任务取消即摘除续体;
    // 同图多 cell 兴趣计数,无人需要且未开跑的排队请求直接取消,
    // 不占并发位、不把取消误记成失败写 30 秒负缓存(离屏旧图
    // 失败钉死同图新 cell 是首进空白复发源)。已开跑的让它跑完
    // 入缓存,不浪费已占的位。唤醒 LIFO:新屏可见图先于离屏旧图。
    private struct Flight {
        let id: UUID
        let task: Task<(UIImage?, Bool), Never> // (图, 是否取消)
        var interested: Int
        var started: Bool
    }
    private static var inflight: [String: Flight] = [:]
    private static var fetchRunning = 0
    private static var fetchWaiters: [(UUID, CheckedContinuation<Bool, Never>)] = []
    // lazyImage 专用池(2026-12-22 黄果整屏等待重试):每张走
    // JSContext+整模块 evaluate+纯JS解密,与普通图共用12路时
    // 冷启动整屏互挤批量失败进负缓存。专用封顶4路排队。
    private static var lazyRunning = 0
    private static var lazyWaiters: [(UUID, CheckedContinuation<Bool, Never>)] = []
    // 取消三窗口全覆盖,不留标记集(旧版fetchCancelled标记在任务
    // 已开跑后取消会泄漏、超256全清又可能误删未登记等待者的
    // 取消标记):登记前取消由登记时Task.isCancelled自查拒绝;
    // 排队中取消由onCancel摘除续体;已被唤醒后取消由调用方
    // sharedFetch在acquire后Task.isCancelled自查并fetchRelease。
    private static func fetchAcquire(lazy: Bool = false) async -> Bool {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                flightLock.lock()
                if Task.isCancelled {
                    flightLock.unlock(); cont.resume(returning: false)
                } else if lazy {
                    if lazyWaiters.isEmpty && lazyRunning < 4 {
                        lazyRunning += 1; flightLock.unlock()
                        cont.resume(returning: true)
                    } else {
                        lazyWaiters.append((waiterID, cont))
                        flightLock.unlock()
                    }
                } else if fetchWaiters.isEmpty && fetchRunning < 12 {
                    fetchRunning += 1; flightLock.unlock(); cont.resume(returning: true)
                } else { fetchWaiters.append((waiterID, cont)); flightLock.unlock() }
            }
        } onCancel: {
            flightLock.lock()
            if lazy, let idx = lazyWaiters.firstIndex(where: { $0.0 == waiterID }) {
                let cont = lazyWaiters.remove(at: idx).1
                flightLock.unlock(); cont.resume(returning: false)
            } else if let idx = fetchWaiters.firstIndex(where: { $0.0 == waiterID }) {
                let cont = fetchWaiters.remove(at: idx).1
                flightLock.unlock(); cont.resume(returning: false)
            } else {
                flightLock.unlock()
            }
        }
    }
    private static func fetchRelease(lazy: Bool = false) {
        flightLock.lock()
        var wake: CheckedContinuation<Bool, Never>? = nil
        if lazy {
            lazyRunning -= 1
            if !lazyWaiters.isEmpty && lazyRunning < 4 {
                // lazy 池 FIFO(2026-12-22 录屏整屏等待重试):旧
                // LIFO+失败2秒重试重入队头,先入队的可见图被
                // 重试流反复插队饿死,整屏无一完成。先到先跑,
                // 离屏排队仍由取消摘除不占位。普通图池 LIFO 不变。
                wake = lazyWaiters.removeFirst().1; lazyRunning += 1
            }
        } else {
            fetchRunning -= 1
            if !fetchWaiters.isEmpty && fetchRunning < 12 {
                wake = fetchWaiters.removeLast().1; fetchRunning += 1
            }
        }
        flightLock.unlock()
        wake?.resume(returning: true)
    }
    static func sharedFetch(key: String, lazy: Bool = false,
                            make: @escaping () async -> UIImage?) async -> UIImage? {
        flightLock.lock()
        if negativeUntil.count > 512 {
            let now = Date(); negativeUntil = negativeUntil.filter { $0.value > now }
        }
        if let until = negativeUntil[key], until > Date() {
            flightLock.unlock(); return nil
        }
        // 已无人需要且未开跑的条目是取消在途,不加入等它 nil:
        // 覆盖登记新请求,旧创建者按 id 核对不会误清新条目
        if var entry = inflight[key], !(entry.interested <= 0 && !entry.started) {
            entry.interested += 1; inflight[key] = entry
            let flightID = entry.id; let task = entry.task
            flightLock.unlock()
            return await awaitFlight(key: key, flightID: flightID, task: task, creator: false)
        }
        let flightID = UUID()
        let t = Task { () -> (UIImage?, Bool) in
            guard await fetchAcquire(lazy: lazy) else { return (nil, true) }
            flightLock.lock()
            if var e = inflight[key], e.id == flightID { e.started = true; inflight[key] = e }
            flightLock.unlock()
            if Task.isCancelled { fetchRelease(lazy: lazy); return (nil, true) }
            let r = await make()
            fetchRelease(lazy: lazy)
            return (r, r == nil && Task.isCancelled)
        }
        inflight[key] = Flight(id: flightID, task: t, interested: 1, started: false)
        flightLock.unlock()
        return await awaitFlight(key: key, flightID: flightID, task: t,
                                 creator: true, lazy: lazy)
    }
    private static func awaitFlight(key: String, flightID: UUID,
                                    task: Task<(UIImage?, Bool), Never>,
                                    creator: Bool,
                                    lazy: Bool = false) async -> UIImage? {
        let (ui, cancelled) = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            flightLock.lock()
            var toCancel: Task<(UIImage?, Bool), Never>? = nil
            if var e = inflight[key], e.id == flightID {
                e.interested -= 1
                if e.interested <= 0 && !e.started { toCancel = e.task }
                inflight[key] = e
            }
            flightLock.unlock()
            toCancel?.cancel()
        }
        if creator {
            flightLock.lock()
            // 只清自己那条:同 key 新任务已登记时旧创建者不得误清
            // 新条目、不得用旧结果覆盖其负缓存;取消不写负缓存
            if inflight[key]?.id == flightID {
                inflight[key] = nil
                if !cancelled {
                    if ui == nil { negativeUntil[key] = Date().addingTimeInterval(lazy ? 5 : 30) }
                    else { negativeUntil[key] = nil }
                }
            }
            flightLock.unlock()
        }
        return ui
    }
    // 原生封面快路(2026-12-22 录屏黄果/麻豆整屏等待重试):
    // 已知两模块的 image:// 封面方案(aggdrama v0.6.18
    // aggcov/mdgw v1.1.12 mdgwcov,密钥/还原序与模块
    // lazyImage 逐字同)由宿主 URLSession 直拉+CommonCrypto
    // 本机还原,不再每张新起 JSContext evaluate 整模块
    // (aggdrama 722KB)+JS http DNS预检+纯JS AES/base64
    // 三趟 175KB 级 base64 JSON 过桥。任一步失败/形态
    // 不符一律回落模块 lazyImage 原路,方案漂移不回归。
    // 只认两模块 id+自家 scheme,其他模块 lazyImage 不动。
    static func nativeLazyCover(module: JSModule,
                                address: String) async -> Data? {
        let isAgg = module.id == "forward.aggdrama"
            && address.hasPrefix("image://aggcov?")
        let isMdgw = module.id == "forward.mdgw"
            && address.hasPrefix("image://mdgwcov?")
        guard isAgg || isMdgw,
              let comps = URLComponents(string: address) else {
            return nil
        }
        var q: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            if let v = item.value { q[item.name] = v }
        }
        guard let raw = q["u"], let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15
        req.setValue("image/*,*/*;q=0.8",
                     forHTTPHeaderField: "Accept")
        if isMdgw {
            req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
            req.setValue("https://mdgw.com/",
                         forHTTPHeaderField: "Referer")
        } else {
            switch q["e"] {
            case "hguo":
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
                req.setValue("https://huangguoai.com/",
                             forHTTPHeaderField: "Referer")
                req.setValue("https://huangguoai.com",
                             forHTTPHeaderField: "Origin")
            case "yg":
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
                req.setValue("https://yeguodj.com/",
                             forHTTPHeaderField: "Referer")
                req.setValue("https://yeguodj.com",
                             forHTTPHeaderField: "Origin")
            case "md":
                req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                             forHTTPHeaderField: "User-Agent")
                req.setValue("https://madouai.xyz/",
                             forHTTPHeaderField: "Referer")
                req.setValue("https://madouai.xyz",
                             forHTTPHeaderField: "Origin")
            default:
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            }
        }
        let fetched: Data
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(status),
                  data.count >= 100,
                  data.count <= 8 * 1024 * 1024 else { return nil }
            fetched = data
        } catch { return nil }
        func isImage(_ d: Data) -> Bool {
            let b = [UInt8](d.prefix(12))
            guard b.count >= 3 else { return false }
            if b[0] == 0xff, b[1] == 0xd8, b[2] == 0xff { return true }
            if b.count >= 4, b[0] == 0x89, b[1] == 0x50,
               b[2] == 0x4e, b[3] == 0x47 { return true }
            if b.count >= 12, b[0] == 0x52, b[1] == 0x49,
               b[2] == 0x46, b[3] == 0x46, b[8] == 0x57,
               b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 {
                return true
            }
            return b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46
        }
        func xor100(_ d: Data, _ key: String) -> Data {
            var out = d
            let kb = [UInt8](key.utf8)
            for i in 0..<min(100, out.count) {
                out[i] ^= kb[i % kb.count]
            }
            return out
        }
        func aesDecrypt(_ d: Data) -> Data? {
            guard d.count >= 16, d.count % 16 == 0 else { return nil }
            let key = [UInt8]("f5d965df75336270".utf8)
            let iv = [UInt8]("97b60394abc2fbe1".utf8)
            var out = Data(count: d.count + 16)
            var moved = 0
            let status = out.withUnsafeMutableBytes { outBuf in
                d.withUnsafeBytes { inBuf in
                    CCCrypt(CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            key, key.count, iv,
                            inBuf.baseAddress, d.count,
                            outBuf.baseAddress, outBuf.count,
                            &moved)
                }
            }
            guard status == CCCryptorStatus(kCCSuccess),
                  moved > 0 else { return nil }
            return out.prefix(moved)
        }
        if isImage(fetched) { return fetched }
        // 还原序与模块 lazyImage 同:agg AES→XOR(2020-zq3-888);
        // mdgw AES→AES+XOR(2019ysapp7527)→XOR。每路验魔数。
        let dec = aesDecrypt(fetched)
        if let dec, isImage(dec) { return dec }
        if isMdgw {
            if let dec {
                let dx = xor100(dec, "2019ysapp7527")
                if isImage(dx) { return dx }
            }
            let x = xor100(fetched, "2019ysapp7527")
            if isImage(x) { return x }
        } else {
            let x = xor100(fetched, "2020-zq3-888")
            if isImage(x) { return x }
        }
        return nil
    }
    /// 缓存键归一：同图不同防盗链头顺序/相对绝对形态只存一份；
    /// 头指纹进键防同 URL 不同头串图
    static func cacheKey(_ s: String, baseURL: String? = nil,
                         headers: [String: String]? = nil) -> String {
        guard let parsed = parse(s, baseURL: baseURL) else { return s }
        let fp = ImageHeaderPolicy.fingerprint(
            ImageHeaderPolicy.merged(custom: headers,
                                     embedded: parsed.headers))
        return fp.isEmpty ? parsed.url.absoluteString
                          : parsed.url.absoluteString + "@" + fp
    }
    // 降采样解码（后台线程调用）：长边封顶 1280（详情头图 w1280 够用，
    // 卡片/剧照/头像更小），旧版全尺寸图主线程懒解码+GPU 缩放是滚动卡源。
    // 返回已预解码图，绘制时不再解码
    static func decodeDownsampled(_ data: Data) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1280,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }
    static func cacheCost(_ ui: UIImage) -> Int {
        Int(ui.size.width * ui.scale) * Int(ui.size.height * ui.scale) * 4
    }
    // 背景取色（退修·背景随海报）：16x16 采样、跳过透明/近黑/近白像素、
    // 按饱和度加权取主色——旧版 1x1 全图平均被黑边/白底/透明预乘拉成
    // 灰褐，红海报也显脏（复检 FAIL）。后台线程调用，结果按图身份缓存。
    static let tintCache: NSCache<NSString, UIColor> = {
        let c = NSCache<NSString, UIColor>()
        c.countLimit = 200
        return c
    }()
    static func averageColor(of ui: UIImage) -> UIColor? {
        guard let cg = ui.cgImage else { return nil }
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &pixels, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        var rSum = 0.0, gSum = 0.0, bSum = 0.0, wSum = 0.0
        var rAll = 0.0, gAll = 0.0, bAll = 0.0, nAll = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = Double(pixels[i + 3]) / 255
            guard a > 0.5 else { continue }
            // 预乘还原：透明像素 RGB 被 alpha 压暗，不还原必偏黑
            let r = min(Double(pixels[i]) / 255 / a, 1)
            let g = min(Double(pixels[i + 1]) / 255 / a, 1)
            let b = min(Double(pixels[i + 2]) / 255 / a, 1)
            rAll += r; gAll += g; bAll += b; nAll += 1
            let mx = max(r, g, b), mn = min(r, g, b)
            if mx < 0.09 || mn > 0.96 { continue }  // 黑边/白底不参与主色
            let sat = mx > 0 ? (mx - mn) / mx : 0
            let w = 0.25 + sat * sat * 2
            rSum += r * w; gSum += g * w; bSum += b * w; wSum += w
        }
        let (r, g, b): (Double, Double, Double)
        if wSum > 0 {
            (r, g, b) = (rSum / wSum, gSum / wSum, bSum / wSum)
        } else if nAll > 0 {
            (r, g, b) = (rAll / nAll, gAll / nAll, bAll / nAll)
        } else { return nil }
        // 过亮主色压到 0.78 亮度上限，渐变不洗白详情文字区
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let scale = lum > 0.78 ? 0.78 / lum : 1
        return UIColor(red: CGFloat(r * scale), green: CGFloat(g * scale),
                       blue: CGFloat(b * scale), alpha: 1)
    }
    // 只读缓存取色：内存图/磁盘原图/lazyImage/data URI 四路命中才算，
    // 不为背景色单独发网络请求（海报本体加载后自然入缓存）。
    // 缓存键带模块/base 身份：不同模块同名 image://、不同站同相对路径
    // 旧版共用一键串色。
    static func cachedTint(urlString: String?, module: JSModule?,
                           baseURL: String? = nil,
                           headers: [String: String]? = nil,
                           memoryOnly: Bool = false) -> UIColor? {
        let t = urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !t.isEmpty else { return nil }
        let key = (module?.id ?? baseURL ?? "") + "|" + t
        if let hit = tintCache.object(forKey: key as NSString) { return hit }
        // 内存/磁盘键与写入侧同口径 cacheKey（归一 URL+头指纹）：
        // 旧版拿原始串 t 查，相对/协议相对/带防盗链后缀的图写入键
        // 是归一串，cachedTint 恒 miss、背景取色只靠 onLoaded 事件
        let ck = cacheKey(t, baseURL: baseURL, headers: headers)
        var ui: UIImage? = imageCache.object(forKey: ck as NSString)
        if ui == nil, t.hasPrefix("image://"), let module,
           let data = lazyCache.object(forKey: (module.id + "|" + t) as NSString) {
            ui = decodeDownsampled(data as Data)
        }
        if ui == nil, t.hasPrefix("data:image"),
           let comma = t.firstIndex(of: ","),
           let data = Data(base64Encoded: String(t[t.index(after: comma)...])) {
            ui = decodeDownsampled(data)
        }
        if ui == nil, !memoryOnly, !t.hasPrefix("image://"), !t.hasPrefix("data:image"),
           let disk = diskData(ck) { ui = decodeDownsampled(disk) }
        guard let ui, let tint = averageColor(of: ui) else { return nil }
        tintCache.setObject(tint, forKey: key as NSString)
        return tint
    }
    static func clearCaches() {
        clearMemoryCaches()
        clearDiskCache()
    }
    /// 分项清理：只清内存层（磁盘保留，重启仍命中）
    static func clearMemoryCaches() {
        lazyCache.removeAllObjects()
        imageCache.removeAllObjects()
        tintCache.removeAllObjects()
    }
    // 磁盘层（P1-7）：重启命中海报，不再全量重拉。原图落盘、上限 200MB、
    // 30 天过期；键为 URL 串 sha256（带防盗链后缀的串只作键不落盘明文）
    static let diskLimit: Int64 = 200 * 1024 * 1024
    static var diskDir: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PosterDiskCache")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static func diskFile(_ key: String) -> URL {
        diskDir.appendingPathComponent(HamoFile.sha256(key))
    }
    static func diskData(_ key: String) -> Data? {
        let f = diskFile(key)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        if Date().timeIntervalSince(mtime) > 30 * 24 * 3600 { // 映匣口径 30 天
            try? FileManager.default.removeItem(at: f)
            return nil
        }
        // 命中续期：热门图不再按写入时间过期/被 prune 先删；
        // mtime 超 1 天才 touch，防每次命中都写文件系统
        if Date().timeIntervalSince(mtime) > 24 * 3600 {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: f.path)
        }
        return try? Data(contentsOf: f)
    }
    /// 坏磁盘文件清除：解码失败的落盘图删掉，防每次命中重复解码失败
    static func removeDisk(_ key: String) {
        try? FileManager.default.removeItem(at: diskFile(key))
    }
    static func storeDisk(_ key: String, _ data: Data) {
        let f = diskFile(key)
        do { try data.write(to: f, options: .atomic) }
        catch {
            NSLog("[Cover] disk store failed err=%@", String(describing: error))
        }
        // prune 节流：批量落盘每张全目录扫描 O(n²)，60 秒内只跑一次
        flightLock.lock()
        let due = Date().timeIntervalSince(lastPruneAt) > 60
        if due { lastPruneAt = Date() }
        flightLock.unlock()
        if due { Task.detached(priority: .utility) { pruneDisk() } }
    }
    private static func pruneDisk() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
        else { return }
        var entries: [(URL, Int64, Date)] = []
        var total: Int64 = 0
        for u in files {
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(v?.fileSize ?? 0)
            total += size
            entries.append((u, size, v?.contentModificationDate ?? .distantPast))
        }
        guard total > diskLimit else { return }
        for e in entries.sorted(by: { $0.2 < $1.2 }) {
            if total <= diskLimit { break }
            try? FileManager.default.removeItem(at: e.0)
            total -= e.1
        }
    }
    static func diskUsageBytes() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskDir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { sum, u in
            sum + Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }
    static func clearDiskCache() {
        try? FileManager.default.removeItem(at: diskDir)
    }
    // Rex1.3靠齐片3-5 首页缓存预热：列表到齐后把将滚到的
    // 封面提前拉进内存/磁盘缓存（与 PosterImage 本体同
    // cacheKey/同并发门/同负缓存，不另开拉图通道）。
    // 边界：只预热普通 http(s) 图；image:// lazy 图走 JS
    // 解密专用池、预热会挤可见图，不预热；data: 图无缓存
    // 意义。已在内存/磁盘的跳过；单批封顶 24 张，新一批
    // 作废上一批未跑完的（快滚换批不堆积）。
    struct PreheatTarget {
        var urlString: String?
        var module: JSModule? = nil
        var baseURL: String? = nil
        var headers: [String: String]? = nil
    }
    private static var preheatGen = 0
    static func preheat(_ targets: [PreheatTarget]) {
        Self.flightLock.lock(); Self.preheatGen += 1; let gen = Self.preheatGen
        Self.flightLock.unlock()
        let batch = Array(targets.prefix(24))
        guard !batch.isEmpty else { return }
        Task.detached(priority: .utility) {
            for target in batch {
                Self.flightLock.lock(); let stale = gen != Self.preheatGen
                Self.flightLock.unlock()
                if stale || Task.isCancelled { return }
                let t = target.urlString?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !t.isEmpty, !t.hasPrefix("image://"),
                      !t.hasPrefix("data:image"),
                      let parsed = Self.parse(t, baseURL: target.baseURL)
                else { continue }
                let ck = Self.cacheKey(t, baseURL: target.baseURL,
                                  headers: target.headers)
                if Self.imageCache.object(forKey: ck as NSString) != nil {
                    continue
                }
                if FileManager.default.fileExists(
                    atPath: Self.diskFile(ck).path) { continue }
                _ = await Self.sharedFetch(key: ck) {
                    var req = URLRequest(url: parsed.url)
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                    req.timeoutInterval = 15
                    ImageHeaderPolicy.merged(custom: target.headers,
                                             embedded: parsed.headers)
                        .forEach {
                            req.setValue($0.value,
                                         forHTTPHeaderField: $0.key)
                        }
                    // Emby 图片 token 走头（与本体同口径，origin
                    // 精确匹配防前缀骗 token）
                    if parsed.url.path.contains("/Items/"),
                       parsed.url.path.contains("/Images/"),
                       let data = UserDefaults.standard
                           .data(forKey: "emby.servers.v1"),
                       let servers = try? JSONDecoder()
                           .decode([EmbyServer].self, from: data),
                       let srv = servers.first(where: {
                           EmbyClient.isSameOrigin(
                               parsed.url.absoluteString,
                               EmbyClient(server: $0).normalizedBase)
                       }),
                       let tok = CredentialStore
                           .get("emby.token.\(srv.id)"), !tok.isEmpty {
                        req.setValue(tok,
                                     forHTTPHeaderField: "X-Emby-Token")
                    }
                    if req.value(forHTTPHeaderField: "User-Agent") == nil {
                        req.setValue(
                            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                            forHTTPHeaderField: "User-Agent")
                    }
                    guard let (data, resp) = try? await URLSession
                        .shared.data(for: req),
                          (resp as? HTTPURLResponse)
                              .map({ $0.statusCode < 400 }) ?? true,
                          let ui = Self.decodeDownsampled(data)
                    else { return nil }
                    Self.imageCache.setObject(ui, forKey: ck as NSString,
                                         cost: Self.cacheCost(ui))
                    Self.storeDisk(ck, data)
                    return ui
                }
            }
        }
    }
    let urlString: String?
    var module: JSModule? = nil
    // 猫源相对封面（/proxy?…、pic/…）的解析基准（猫源 base）；Hamo/TMDB 不传
    var baseURL: String? = nil
    // Rex customHeaders 附图（1.2.2 四件）：条目/详情防盗链头，
    // 与 URL 内嵌头合并（内嵌同名胜），指纹进身份/缓存键
    var headers: [String: String]? = nil
    // 兜底链（BUG-25）：主图为空/解析不出/加载失败时依次试 fallbackURLStrings，
    // 全失败且给了 fallbackEpisode 时显集号占位，不留空白/破图
    var fallbackURLStrings: [String] = []
    var fallbackEpisode: Int? = nil
    // 主图失败原因透传兜底链（BUG-25 诊断）：最终占位标明 still 空还是拉图失败
    var primaryReason: String? = nil
    // 图标位用：占位透明，露出底下渐变+符号（模块图标 AsyncImage 残留改走缓存）
    var transparentPlaceholder = false
    // 填充对齐：横卡（直播/横图）传 .bottomLeading 保左下角不裁
    // （BUG-36），其余居中裁切不变
    var fillAlignment: Alignment = .center
    // 图加载完成事件（背景取色用）：decodedImage 落位即回调，替代轮询等缓存
    var onLoaded: ((UIImage) -> Void)? = nil
    // 身份键带 module/base:同相对路径换站/换模块是另一张图,
    // 只认 url 串会串显旧图、retryGen 不重置、backdrop 不重取色
    private var identity: String {
        (module?.id ?? "") + "|" + (baseURL ?? "") + "|" + (normalized ?? "")
            + "|" + ImageHeaderPolicy.fingerprint(headers ?? [:])
    }
    private var currentReason: String {
        if normalized == nil { return "无剧照地址" }
        if failedURL == identity { return "剧照加载失败" }
        return "剧照地址无效"
    }
    private var normalized: String? {
        let t = urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }
    // 图与 URL 绑定存放：cell 复用换 URL 时旧图不串显（只靠 task 里清 nil 会先闪一帧旧图）
    @State private var decodedImage: (url: String, image: UIImage)?
    @State private var failedURL: String?
    // 封面自动重试（L-007）：首进冷启动/批量限流失败不钉死空白，
    // 退避重试（清负缓存），耗尽才落失败占位/兜底链
    @State private var retryGen = 0
    @State private var retryPending = false
    @State private var retryToken = UUID() // 换图作废旧重试任务（A→B→A不串）
    @State private var retryTask: Task<Void, Never>? = nil // 可取消，离屏不抢并发位
    private func scheduleRetry(key: String, maxAttempts: Int = 4) {
        // 四视频片A：旧版 remaining>7 直接 failedURL 落空白占位且无后续
        // 重试；更甚自身拉取失败时 sharedFetch 先写 30 秒负缓存，
        // remaining 恒≈30>7，自动重试主路径是死代码，封面一失败就钉死。
        // 改总预算 4 次：前 2 次短退避清负缓存真拉（抖动+并发门 12 防
        // 整屏同步重试），后 2 次等负缓存周期再拉，耗尽才落兜底。
        guard !retryPending else { return } // 同图重复失败回调不叠重试任务
        // 有备图时主图失败 2 次即切备图显图，不拖分钟级空白等耗尽
        if retryGen >= 1, fallbackURLStrings.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0 != normalized }) {
            retryPending = false; failedURL = identity; return
        }
        guard retryGen < maxAttempts else { retryPending = false; failedURL = identity; return }
        let remaining = Self.negativeRemaining(key)
        // lazy(maxAttempts 6)短退避 1.5/3/6/12/20:首轮冷失败
        // 多为并发/DNS/连接未预热,等 15 秒级只显等待重试;
        // 普通图原退避不变
        let delay = (maxAttempts > 4
            ? (retryGen == 0 ? 1.5 : retryGen == 1 ? 3.0
               : retryGen == 2 ? 6.0 : retryGen == 3 ? 12.0
               : max(remaining, 20.0))
            : (retryGen == 0 ? 2.0 : retryGen == 1 ? 5.0
               : max(remaining, 15.0)))
            + Double.random(in: 0...(retryGen < 2 ? 1.5 : 0.8))
        let scheduledFor = identity
        let token = UUID(); retryToken = token
        retryPending = true
        retryTask?.cancel()
        retryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            // cell 已复用换图：旧重试不许清新图的失败态/推进其 retryGen;
            // token 仍是自己的却对不上图(经无图态绕过 onChange)时
            // 必须解开 retryPending,否则同图回来永远不再重试钉死占位
            guard !Task.isCancelled, identity == scheduledFor, retryToken == token else {
                if retryToken == token { retryPending = false }
                return
            }
            Self.clearNegative(key)
            failedURL = nil
            retryPending = false
            retryGen += 1
        }
    }
    private var unusable: Bool {
        // 主图为空、或已实测加载失败（failedURL 与当前图绑定，换图不误触发）
        normalized == nil || failedURL == identity
            || (normalized?.hasPrefix("image://") == true && module == nil)
            || (normalized.map { !$0.hasPrefix("image://") && !$0.hasPrefix("data:image")
                                  && Self.parse($0, baseURL: baseURL) == nil } ?? false)
    }
    var body: some View {
        Group {
        if unusable {
            if let idx = fallbackURLStrings.firstIndex(where: {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return !t.isEmpty && t != normalized
            }) {
                PosterImage(urlString: fallbackURLStrings[idx], module: module, baseURL: baseURL,
                            headers: headers,
                            fallbackURLStrings: Array(fallbackURLStrings.dropFirst(idx + 1)),
                            fallbackEpisode: fallbackEpisode,
                            primaryReason: primaryReason ?? currentReason,
                            transparentPlaceholder: transparentPlaceholder,
                            fillAlignment: fillAlignment,
                            onLoaded: onLoaded)
            } else if let fallbackEpisode {
                EpisodeStillPlaceholder(episode: fallbackEpisode,
                                        reason: primaryReason ?? currentReason)
            } else {
                placeholder
            }
        } else {
            mainBody
        }
        }
        .onChange(of: identity) { retryTask?.cancel(); retryGen = 0; failedURL = nil; retryPending = false; retryToken = UUID() }
        .onDisappear { retryTask?.cancel() }
        .onChange(of: decodedImage?.url) { _ in
            if let decodedImage, decodedImage.url == identity {
                onLoaded?(decodedImage.image)
            }
        }
    }
    // 详情先正常后放大根治：scaledToFill 图会报超提案尺寸，
    // 直接 frame(maxWidth:.infinity) 会把 ZStack/ScrollView 内容宽
    // 撑到图宽（骨架无图正常、图到后整页放大滑不动点不了，
    // 模块/Emby/猫源共用 PosterImage 故全中）。Color.clear 只认
    // 父提案定框，图在 overlay 内 fill+裁切，永不推宽父级。
    private func fillImage(_ ui: UIImage) -> some View {
        Color.clear
            .overlay(alignment: fillAlignment) {
                Image(uiImage: ui).resizable().scaledToFill()
            }
            .clipped()
            .contentShape(Rectangle())
    }
    @ViewBuilder private var mainBody: some View {
        if let s = normalized, s.hasPrefix("image://"), let module {
            Group {
                if let decodedImage, decodedImage.url == identity {
                    fillImage(decodedImage.image)
                } else { placeholder }
            }
            .task(id: identity + "|r\(retryGen)") {
                if decodedImage?.url != identity { decodedImage = nil }
                // 缓存键带模块 id：不同模块同名 image:// 地址不串图
                let lazyKey = module.id + "|" + s
                if let cached = Self.lazyCache.object(forKey: lazyKey as NSString) {
                    CoverCacheStats.hit("lazy")
                    let data = cached as Data
                    if let ui = await Task.detached(priority: .utility, operation: {
                        Self.decodeDownsampled(data)
                    }).value {
                        if Task.isCancelled == false, normalized == s { decodedImage = (identity, ui) }
                        return
                    }
                    // 坏图毒化缓存（全量自查1）：解码失败的缓存数据
                    // 必须 evict 内存+磁盘并穿透重取，旧版直接落
                    // failedURL 钉死失败、每次进屏重复解码同一坏图。
                    // 身份守卫：同图另一 cell 已重取好图入缓存时，
                    // 慢解码的旧 cell 不误删新好图两层缓存
                    if Self.lazyCache.object(forKey: lazyKey as NSString) === cached {
                        Self.lazyCache.removeObject(forKey: lazyKey as NSString)
                        Self.removeDisk(lazyKey)
                    }
                    NSLog("[Cover] lazy cache decode failed evicted module=%@", module.id)
                }
                // 落盘复用：重启先读磁盘（旧版只内存 lazyCache，重启全量重调）
                if let disk = await Task.detached(priority: .utility, operation: {
                        Self.diskData(lazyKey)
                    }).value {
                    if let ui = await Task.detached(priority: .utility, operation: {
                           Self.decodeDownsampled(disk)
                       }).value {
                        CoverCacheStats.hit("disk")
                        if Task.isCancelled == false, normalized == s { decodedImage = (identity, ui) }
                        return
                    }
                    Self.removeDisk(lazyKey) // 坏文件删掉走 lazy 重取
                    Self.lazyCache.removeObject(forKey: lazyKey as NSString)
                }
                // 在途去重+负缓存同网络路：同图多 cell 只调一次 lazyImage
                let fetched = await Self.sharedFetch(key: lazyKey, lazy: true) {
                    struct LazyResult: Codable { var mimeType: String?; var base64: String }
                    let startedAt = Date()
                    // 原生快路优先(已知两方案),失败回落 JS 原路
                    var data = await Self.nativeLazyCover(
                        module: module, address: s)
                    let viaNative = data != nil
                    if data == nil {
                        do {
                            // address+url 双送:两模块认 address,
                            // 部分 Rex lazyImage 认 url,只送一键
                            // 另一类整屏引用无效(沙箱变体实测)
                            let r: LazyResult = try await JSModuleHost(
                                module: module).call(
                                    "lazyImage",
                                    params: ["address": s, "url": s])
                            var b64 = r.base64.trimmingCharacters(
                                in: .whitespacesAndNewlines)
                            if b64.hasPrefix("data:"),
                               let comma = b64.firstIndex(of: ",") {
                                b64 = String(
                                    b64[b64.index(after: comma)...])
                            }
                            data = Data(base64Encoded: b64,
                                        options: .ignoreUnknownCharacters)
                        } catch {
                            NSLog("[Cover] lazyImage failed module=%@ ms=%d err=%@",
                                  module.id,
                                  Int(Date().timeIntervalSince(startedAt) * 1000),
                                  String(describing: error))
                            data = nil
                        }
                    }
                    guard let data else { return nil }
                    let elapsedMs = Int(
                        Date().timeIntervalSince(startedAt) * 1000)
                    if elapsedMs > 4000 {
                        NSLog("[Cover] lazyImage slow module=%@ ms=%d native=%@",
                              module.id, elapsedMs,
                              viaNative ? "yes" : "no")
                    }
                    // 先解码后入缓存（全量自查1）：旧版未验解码先
                    // setObject+落盘，模块返坏 base64/非图数据即
                    // 毒化内存+磁盘两层，后续恒命中坏图钉死失败
                    let ui = await Task.detached(priority: .utility) {
                        Self.decodeDownsampled(data)
                    }.value
                    guard let ui else {
                        NSLog("[Cover] lazyImage decode failed not cached module=%@",
                              module.id)
                        return nil
                    }
                    Self.lazyCache.setObject(data as NSData,
                                            forKey: lazyKey as NSString,
                                            cost: data.count)
                    Self.storeDisk(lazyKey, data)
                    return ui
                }
                if let fetched, !Task.isCancelled, normalized == s { decodedImage = (identity, fetched) }
                else if fetched == nil, !Task.isCancelled, normalized == s {
                    // lazy 重试预算 6 次(普通图 4 次不变):冷启动
                    // 整屏并发首轮批量失败后,4 次在 91 秒录屏内
                    // 耗尽/未耗尽都整屏等待重试;6 次短退避给
                    // 连接池/DNS 预热后真恢复机会,耗尽仍落兜底
                    scheduleRetry(key: lazyKey, maxAttempts: 6)
                }
            }
        } else if let s = normalized, s.hasPrefix("data:image") {
            // base64+解码只在 task 里做一次，旧版 body 每帧重解
            Group {
                if let decodedImage, decodedImage.url == identity {
                    fillImage(decodedImage.image)
                } else { placeholder }
            }
            .task(id: identity) {
                if decodedImage?.url != identity { decodedImage = nil }
                let ui = await Task.detached(priority: .utility) { () -> UIImage? in
                    guard let comma = s.firstIndex(of: ","),
                          let data = Data(base64Encoded: String(s[s.index(after: comma)...]))
                    else { return nil }
                    return Self.decodeDownsampled(data)
                }.value
                if let ui, !Task.isCancelled, normalized == s { decodedImage = (identity, ui) }
                else if ui == nil, !Task.isCancelled, normalized == s { failedURL = identity }
            }
        } else if let s = normalized, let parsed = Self.parse(s, baseURL: baseURL) {
            // 带防盗链头请求 + 内存缓存。旧版 AsyncImage 剥头直拉，防盗链封面 403，
            // 且无缓存滚动重复解码掉帧。
            Group {
                if let decodedImage, decodedImage.url == identity {
                    fillImage(decodedImage.image)
                } else { placeholder }
            }
            .task(id: identity + "|r\(retryGen)") {
                if decodedImage?.url != identity { decodedImage = nil }
                let ck = Self.cacheKey(s, baseURL: baseURL, headers: headers)
                if let cached = Self.imageCache.object(forKey: ck as NSString) {
                    CoverCacheStats.hit("mem")
                    decodedImage = (identity, cached)
                    return
                }
                if let disk = await Task.detached(priority: .utility, operation: {
                        Self.diskData(ck)
                    }).value {
                    if let ui = await Task.detached(priority: .utility, operation: {
                           Self.decodeDownsampled(disk)
                       }).value {
                        CoverCacheStats.hit("disk")
                        Self.imageCache.setObject(ui, forKey: ck as NSString,
                                                  cost: Self.cacheCost(ui))
                        if Task.isCancelled == false, normalized == s { decodedImage = (identity, ui) }
                        return
                    }
                    Self.removeDisk(ck) // 坏文件删掉走网络重取
                }
                let fetched = await Self.sharedFetch(key: ck) {
                var req = URLRequest(url: parsed.url)
                // 自管磁盘缓存已落盘，关 URLCache 防双缓存占双份
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.timeoutInterval = 15
                ImageHeaderPolicy.merged(custom: headers,
                                         embedded: parsed.headers)
                    .forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                // P0-2：Emby 图片不再拼 api_key 进 URL，请求时按服务器匹配 token 走头
                if parsed.url.path.contains("/Items/"), parsed.url.path.contains("/Images/"),
                   let data = UserDefaults.standard.data(forKey: "emby.servers.v1"),
                   let servers = try? JSONDecoder().decode([EmbyServer].self, from: data),
                   // origin 比较不用字符串前缀：https://host.evil.com
                   // 与 https://host@evil.com 都能骗过 hasPrefix 泄 token
                   let srv = servers.first(where: {
                       EmbyClient.isSameOrigin(parsed.url.absoluteString,
                                               EmbyClient(server: $0).normalizedBase)
                   }),
                   let tok = CredentialStore.get("emby.token.\(srv.id)"), !tok.isEmpty {
                    req.setValue(tok, forHTTPHeaderField: "X-Emby-Token")
                }
                if req.value(forHTTPHeaderField: "User-Agent") == nil {
                    req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                                 forHTTPHeaderField: "User-Agent")
                }
                var fetchedData: Data? = nil
                var statusCode = 0
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    fetchedData = statusCode < 400 ? data : nil
                    if fetchedData == nil {
                        NSLog("[Cover] fetch http=%d host=%@", statusCode,
                              parsed.url.host ?? "?")
                    }
                } catch {
                    NSLog("[Cover] fetch failed host=%@ err=%@",
                          parsed.url.host ?? "?", String(describing: error))
                }
                guard let data = fetchedData,
                      let ui = await Task.detached(priority: .utility, operation: {
                          Self.decodeDownsampled(data)
                      }).value else { return nil }
                CoverCacheStats.hit("net")
                Self.imageCache.setObject(ui, forKey: ck as NSString,
                                          cost: Self.cacheCost(ui))
                Self.storeDisk(ck, data)
                return ui
                }
                if let fetched, Task.isCancelled == false, normalized == s {
                    decodedImage = (identity, fetched)
                } else if fetched == nil, Task.isCancelled == false, normalized == s {
                    scheduleRetry(key: ck) // 耗尽由 scheduleRetry 落 failedURL 走兜底链
                }
            }
        } else {
            placeholder
        }
    }
    @ViewBuilder private var placeholder: some View {
        if transparentPlaceholder {
            Color.clear
        } else {
            // 四视频片A：旧占位 Theme.card 近白底+小图标与页面底色几乎
            // 同色，加载中/失败/无图三态全看成空白封面。改骨架灰底并
            // 分态标明（小尺寸位只显图标不挤文字）
            GeometryReader { geo in
                ZStack {
                    Theme.surfaceMuted
                    VStack(spacing: 4) {
                        Image(systemName: placeholderIcon)
                            .foregroundStyle(.secondary)
                        if geo.size.height > 90, let label = placeholderLabel {
                            Text(label).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .accessibilityLabel(placeholderLabel ?? "封面加载中")
        }
    }
    private var placeholderIcon: String {
        if normalized == nil { return "photo.slash" }
        if retryPending { return "arrow.clockwise" }
        // 解析不出/image:// 无模块等终态（unusable）不再假装加载中
        if unusable { return "photo.slash" }
        return "photo"
    }
    private var placeholderLabel: String? {
        if normalized == nil { return "暂无封面" }
        if retryPending { return "等待重试" }
        if unusable { return "封面加载失败" }
        return nil
    }
    /// Hamo 防盗链后缀 <url>@Referer=..&User-Agent=..，解析出头带上请求
    /// 封面地址归一化：协议相对 //cdn/… 补 https、相对路径按 baseURL 解析、
    /// 含空格/中文时百分号编码。旧版 URL(string:) 直吃，相对地址请求必失败占位。
    static func makeURL(_ raw: String, baseURL: String?) -> URL? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if t.hasPrefix("//") { t = "https:" + t }
        if let u = URL(string: t), u.scheme != nil { return u }
        // 相对路径基址拼接单源走 PosterURLResolver（片⑤集成，
        // Models 侧原为死代码）：基址由调用方显式给（猫源/Emby/
        // TMDB 已传 baseURL），无基址不猜域名落下方编码兜底
        if let joined = PosterURLResolver.resolve(t, base: baseURL),
           joined != t, let u = URL(string: joined), u.scheme != nil { return u }
        if let baseURL, let base = URL(string: baseURL),
           let u = URL(string: t, relativeTo: base)?.absoluteURL, u.scheme != nil { return u }
        // 含空格/中文先编码再解析：旧版编码后只认带 scheme 的绝对
        // 地址，相对封面（猫源 pic/中文名.jpg）编码完无 scheme 直接
        // nil 落占位。已编码的 %XX 与 #fragment 不二次编码；该形态
        // 解析失败（如裸 %）再退严格编码重试
        let keepEscapes = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%#"))
        for allowed in [keepEscapes, CharacterSet.urlQueryAllowed] {
            guard let enc = t.addingPercentEncoding(withAllowedCharacters: allowed) else { continue }
            if let u = URL(string: enc), u.scheme != nil { return u }
            if let baseURL, let base = URL(string: baseURL),
               let u = URL(string: enc, relativeTo: base)?.absoluteURL, u.scheme != nil { return u }
        }
        return nil
    }
    static func parse(_ s: String, baseURL: String? = nil) -> (url: URL, headers: [String: String])? {
        if s.hasPrefix("image://") { return nil }
        // 取最早出现的标记（UA 在 Referer 前也认）；只按已知键名切分，
        // 头值里含 & 不被拆坏（& 后不是已知键名= 就归当前值）
        let markers = ["@Referer=", "@User-Agent=", "@Cookie=", "@Origin="]
        let found = markers.compactMap { s.range(of: $0) }.min { $0.lowerBound < $1.lowerBound }
        if let at = found {
            let base = String(s[..<at.lowerBound])
            guard let url = makeURL(base, baseURL: baseURL) else { return nil }
            var headers: [String: String] = [:]
            var rest = String(s[at.lowerBound...].dropFirst()) // Referer=..&User-Agent=..
            while !rest.isEmpty {
                guard let eq = rest.firstIndex(of: "=") else { break }
                let key = String(rest[..<eq])
                var value = String(rest[rest.index(after: eq)...])
                var nextRest = ""
                // 找下一个 &已知键= 的位置作为值边界
                var searchFrom = value.startIndex
                while let amp = value.range(of: "&", range: searchFrom..<value.endIndex) {
                    let after = String(value[amp.upperBound...])
                    if markers.contains(where: { after.hasPrefix(String($0.dropFirst())) }) {
                        nextRest = after
                        value = String(value[..<amp.lowerBound])
                        break
                    }
                    searchFrom = amp.upperBound
                }
                headers[key] = value.removingPercentEncoding ?? value
                rest = nextRest
            }
            return (url, headers)
        }
        if let url = makeURL(s, baseURL: baseURL) { return (url, [:]) }
        return nil
    }
}

// MARK: - 详情（Hamo 形态）
struct DetailView: View {
    let module: JSModule
    let item: Item
    @State private var detail: DetailResult?
    @State private var error: String?
    // 初始即 loading：转场首帧出骨架，不先白屏等 .task 置位（BUG-22）
    @State private var loading = true
    // 骨架 8 秒重试与首拉并发:旧回包不得盖新请求/提前关骨架
    @State private var detailGen = 0
    @State private var sourceIndex = 0
    @State private var episodeIndex = 0
    @State private var episodeRange = -2  // -2 未初始化（定位当前集区间），-1 全部
    // 模块精选展开态：key=大组|档位子组，展开后该组全量、其余仍精选 3
    @State private var expandedResourceGroups: Set<String> = []
    @State private var lineSheet: ResourceLineSheetData?
    @State private var selectedResourceId: String?
    @State private var qualityTab = "全部"
    @State private var sourceFilter = "全部"
    // 子条目/相似推荐条目 actions 长按 running（监工FAIL覆盖面）
    @State private var runningItemActionId: String? = nil
    @ObservedObject var watchlist = WatchlistStore.shared

    var body: some View {
        // 背景取色认详情图优先、空串/纯空白不遮蔽兜底图：旧版
        // item.backdrop="" 时 ?? 不回落，背景/骨架头图整块空白，
        // detail 到齐 backdrop 也不进背景取色与头图不一致。
        // 逐候选清洗取首个有效（监工 F3）：解码层已清洗 detail/
        // item 原始字段，链上再清洗兜住成员构造 item（历史/猫源
        // poster 未过解码清洗），代码串不遮蔽后面有效图
        DetailHost(backdropURL: PeopleCleaner.firstCleanAvatar(
            [detail?.backdrop, detail?.backdropPaths?.first, detail?.detailPoster,
             detail?.coverUrl, detail?.poster, item.backdrop,
             item.backdropPaths?.first, item.detailPoster, item.coverUrl,
             item.poster]),
                   module: module,
                   baseURL: PosterURLResolver.moduleBase(
                       module, itemTypes: [detail?.type, item.type]),
                   headers: detail?.customHeaders ?? item.customHeaders) {
            if loading {
                // 骨架与转场同帧：海报/标题用列表已有数据，内容到齐原位替换
                DetailSkeletonView(posterURL: PeopleCleaner.firstCleanAvatar(
                    [item.backdrop, item.backdropPaths?.first, item.detailPoster,
                     item.coverUrl, item.poster]), module: module,
                                   baseURL: PosterURLResolver.moduleBase(
                                       module, itemTypes: [item.type]),
                                   headers: item.customHeaders,
                                   title: item.title,
                                   onRetry: { Task { await load() } }, resetKey: detailGen)
            } else if let detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        header(detail)
                        VStack(alignment: .leading, spacing: 20) {
                            playRow(detail)
                            if let sub = LiveClassifier.firstNonEmpty([detail.subtitle]),
                               sub != detail.title {
                                Text(sub).font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if let summary = DetailIntroCleaner.clean(detail.summary,
                                                                      title: detail.title) {
                                ExpandableText(text: summary)
                            }
                            DetailRatingRow(primaryLabel: "站方评分",
                                            primaryValue: detail.rating,
                                            doubanValue: detail.doubanRating)
                            episodesSection(detail)
                            castSection(detail)
                            stillsSection(detail)
                            trailersSection(detail)
                            childItemsSection(detail)
                            relatedSection(detail)
                            diagnosticsSection(detail)
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 32)
                    }
                    .detailPageWidth()
                }
            } else if let error {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                    Text(HostErrorText.human(error, action: "详情加载"))
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        // 详情头图/内容入场与骨架替换同曲线（动效令牌收口）
        .animation(Theme.Motion.detailEnter, value: loading)
        .animation(Theme.Motion.detailEnter, value: detail?.id)
        .task { if detail == nil { await load() } }
    }

    // 直播详情判定（与播放页 isLiveStream 同口径段级判据）：状态/类型/
    // 线路名段恰为直播/直播间或以直播结尾；点播片名中间带直播不误判
    private func isLiveDetail(_ d: DetailResult) -> Bool {
        // 单一真源：显式 isLive（含 false）> type > status/genres/线路名；
        // item 自报同口径。集数不参与。
        if let v = d.isLive { return v }
        if let v = item.isLive { return v }
        return d.isLiveContent || item.isLiveContent
    }

    private func header(_ d: DetailResult) -> some View {
        // 头图认详情 backdrop 优先（旧版列表 backdrop 压详情图、
        // 空串还遮蔽全部兜底）；海报小图同走清洗链（监工 F3：
        // 逐候选清洗，代码串不遮蔽有效兜底）
        // 封面主备双路：详情图与列表图全候选成链，主图过期/404
        // 切备图（Stripchat 快照同图两处等待重试根因）
        let heroChain = PeopleCleaner.cleanAvatarChain(
            [d.backdrop] + (d.backdropPaths ?? []).map { $0 as String? }
            + [item.backdrop]
            + (item.backdropPaths ?? []).map { $0 as String? }
            + [d.detailPoster, d.coverUrl, d.poster, d.previewPoster,
               item.detailPoster, item.coverUrl, item.poster])
        let posterChain = PeopleCleaner.cleanAvatarChain(
            [d.detailPoster, d.poster, d.coverUrl, d.previewPoster,
             item.detailPoster, item.poster, item.coverUrl,
             d.backdrop, item.backdrop])
        let heroURL = heroChain.first
        return DetailHeroHeader(
            title: d.title, meta: metaLine(d),
            posterURL: posterChain.first,
            posterFallbackURLStrings: Array(posterChain.dropFirst()),
            posterModule: module,
            posterBaseURL: PosterURLResolver.moduleBase(
                module, itemTypes: [d.type, item.type]),
            posterHeaders: d.customHeaders ?? item.customHeaders,
            hasImage: heroURL != nil) {
            PosterImage(urlString: heroURL, module: module,
                        baseURL: PosterURLResolver.moduleBase(
                            module, itemTypes: [d.type, item.type]),
                        headers: d.customHeaders ?? item.customHeaders,
                        fallbackURLStrings: Array(heroChain.dropFirst()))
        }
    }

    // meta 全表（Rex 详情信息密度）：媒体类型/日期/类型/时长/语言/状态/评分，
    // 字段有才显不编造；genreItems 标题优先于 genres/genreTitle
    private func metaLine(_ d: DetailResult) -> String {
        var parts: [String] = []
        if let mt = LiveClassifier.firstNonEmpty([d.mediaType, item.mediaType]) {
            switch mt.lowercased() {
            case "movie": parts.append("电影")
            case "tv", "series": parts.append("剧集")
            case "person": parts.append("人物")
            case "other": break
            default: parts.append(mt)
            }
        }
        if let date = LiveClassifier.firstNonEmpty([d.releaseDate, item.releaseDate]) {
            parts.append(date)
        } else if let year = LiveClassifier.firstNonEmpty([d.year]) {
            parts.append(year)
        }
        let genreTitles = (d.genreItems ?? item.genreItems ?? [])
            .compactMap { LiveClassifier.firstNonEmpty([$0.title]) }
        let genres = !genreTitles.isEmpty ? genreTitles
            : (d.genres ?? []).compactMap { LiveClassifier.firstNonEmpty([$0]) }
        if !genres.isEmpty {
            parts.append(genres.prefix(3).joined(separator: " / "))
        } else if let gt = LiveClassifier.firstNonEmpty([d.genreTitle, item.genreTitle]) {
            parts.append(gt)
        }
        if let dur = durationText(d) { parts.append(dur) }
        if let lang = LiveClassifier.firstNonEmpty([d.language, item.language]) {
            parts.append(lang)
        }
        if let status = LiveClassifier.firstNonEmpty([d.status]) { parts.append(status) }
        if let r = d.rating ?? item.rating, r > 0 {
            parts.append(String(format: "★ %.1f", r))
        }
        return parts.joined(separator: " · ")
    }

    private func durationText(_ d: DetailResult) -> String? {
        if let t = LiveClassifier.firstNonEmpty([item.durationText]) { return t }
        let minutes = d.runtime ?? item.runtime
            ?? d.duration.map { Int(($0 / 60).rounded()) }
            ?? item.duration.map { Int(($0 / 60).rounded()) }
        guard let minutes, minutes > 0 else { return nil }
        return minutes >= 60 ? "\(minutes / 60)小时\(minutes % 60)分" : "\(minutes)分钟"
    }

    // 资源条目单一真源：大播放键与资源卡绿勾共用同一份条目/同一目标，
    // 旧版播放键全区画质优先、绿勾认首组首卡，两边各算各的必分叉
    private typealias ResourceEntry = (String, Int, DetailResult.Source, DetailResult.Episode)
    private func detailResourceEntries(_ d: DetailResult) -> [ResourceEntry] {
        var seen = Set<String>()
        var out: [ResourceEntry] = []
        let wantedNumber = selectedEpisodeNumber(d)
        for (idx, source) in d.sources.enumerated() {
            // 资源匹配认声明集号单源：声明集号命中全量保留（同集
            // 多清晰度变体），无声明命中才走集名匹配器兜底；旧版
            // 只认集名，声明集号≠集名数字时资源串集/缺集
            let declaredHits = source.episodes.filter {
                $0.declaredNumber == wantedNumber
            }
            let matched = declaredHits.isEmpty
                ? EpisodeMatcher.matchAll(source.episodes, number: wantedNumber)
                : declaredHits
            for ep in matched {
                let entryId = "\(idx)|\(source.id)|\(ep.id)|\(ep.name)"
                guard seen.insert(entryId).inserted else { continue }
                out.append((entryId, idx, source, ep))
            }
        }
        // 大组内同卡去重在条目层先行：tab 计数/将播目标/选中
        // 勾与分组卡同认去重后条目（旧版只分组时去重，目标卡
        // 可被去重掉、计数对不上卡数）
        return DriveGroup.dedupeWithinMajor(out,
            line: { $0.2.name },
            key: { DriveGroup.dedupeKey(name: $0.3.name,
                bucket: QualityBucket.bucket($0.2.name + " " + $0.3.name))
                + "|\(QualityBucket.parseSize($0.3.name))" })
    }
    // tab 生效值单一真源：旧档位在本集消失时回落全部；tab 高亮与
    // 过滤/播放目标都认它，不再高亮旧档、列表却按全部出
    private func resolvedQualityTab(entries: [ResourceEntry]) -> String {
        if qualityTab == "全部" { return qualityTab }
        return entries.contains {
            QualityBucket.bucket($0.2.name + " " + $0.3.name) == qualityTab
        } ? qualityTab : "全部"
    }
    // 将播目标：显式选中（须在生效 tab 内）> 生效 tab 内画质优先
    // （同画质比格式/大小、再同优先当前线路）；绿勾只认此目标 id
    private func playTargetEntry(entries: [ResourceEntry]) -> ResourceEntry? {
        let tab = resolvedQualityTab(entries: entries)
        let pool = tab == "全部" ? entries
            : entries.filter { QualityBucket.bucket($0.2.name + " " + $0.3.name) == tab }
        if let id = selectedResourceId, let hit = pool.first(where: { $0.0 == id }) {
            return hit
        }
        var best: ResourceEntry?
        var bestRank = Int.max, bestFormat = Int.max, bestSize = -1.0
        for entry in pool {
            let rank = QualityBucket.rank(QualityBucket.bucket(entry.2.name + " " + entry.3.name))
            let format = QualityBucket.formatRank(entry.2.name + " " + entry.3.name)
            let size = QualityBucket.parseSize(entry.3.name)
            if best == nil || rank < bestRank
                || (rank == bestRank && format < bestFormat)
                || (rank == bestRank && format == bestFormat && size > bestSize)
                || (rank == bestRank && format == bestFormat && size == bestSize
                    && entry.1 == sourceIndex && best!.1 != sourceIndex) {
                bestRank = rank; bestFormat = format; bestSize = size; best = entry
            }
        }
        return best
    }

    private func playRow(_ d: DetailResult) -> some View {
        // 大播放键播当前选中的集（默认恢复上次看到的集），不再恒播第 1 集；
        // 播哪条资源认 playTargetEntry，与绿勾同一目标（认选中/认 tab）
        let selectedNumber = selectedEpisodeNumber(d)
        let target = playTargetEntry(entries: detailResourceEntries(d))
        let source = target?.2
        let episode = target?.3
        let epCount = d.sources.map { $0.episodes.count }.max() ?? 0
        let progressDict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let resumeKey = (source != nil && episode != nil) ? "\(module.id)|\(d.id)|\(source!.id)|\(episode!.id)|\(episode!.name)" : ""
        let resume = progressDict[resumeKey] ?? 0
        return DetailGlassActionBar {
            if let source, let episode {
                NavigationLink {
                    PlayerPage(module: module, detail: d,
                               source: source, episode: episode, sourceItem: item)
                        .onAppear { if let target { sourceIndex = target.1 } }
                } label: {
                    Label(isLiveDetail(d) ? "进入直播"
                          : (resume > 0 ? "继续播放" : (epCount > 1 ? "播放第 \(selectedNumber) 集" : "播放")),
                          systemImage: "play.fill")
                        .font(.headline).lineLimit(1)
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                        .background(Color.white, in: Capsule())
                        .foregroundStyle(.black)
                }
                .buttonStyle(PressableButtonStyle())
            } else {
                // 无播放目标明说暂无播放源（同猫源/TMDB/Emby）：
                // 旧版玻璃胶囊里只剩收藏钮、整条空白
                Label("暂无播放源", systemImage: "play.fill")
                    .font(.headline).lineLimit(1)
                    .frame(maxWidth: .infinity).padding(.vertical, 13)
                    .background(Color.gray.opacity(0.35),
                                in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                    .foregroundStyle(.white)
            }
            // 片3-7 待看/播放列表拆开双钮带确认（与 TMDB 同款）
            AddToGlassButtons(moduleId: module.id, item: item)
        }
    }

    // 选中集号：集名解析优先，无集号按集序；资源按此集号匹配，集数不足的线路跳过不错位
    private func selectedEpisodeNumber(_ d: DetailResult) -> Int {
        // 集号单源认声明（退修片4二轮）：当前线路该集声明集号
        // 优先，其余线路同位集补，集名解析在 declaredNumber 内；
        // 全无声明才退下标+1 作选集定位（不作取流集号声明）
        let ordered = d.sources.indices.sorted {
            ($0 == sourceIndex ? 0 : 1) < ($1 == sourceIndex ? 0 : 1)
        }
        for idx in ordered where d.sources[idx].episodes.indices.contains(episodeIndex) {
            if let n = d.sources[idx].episodes[episodeIndex].declaredNumber {
                return n
            }
        }
        return episodeIndex + 1
    }

    // 剧照行：backdropPaths + 集 still 合并去重横滚（allStills 单源），
    // 列表条目 backdropPaths 补尾；无剧照整段隐藏不占位
    private func stillsSection(_ d: DetailResult) -> some View {
        var seen = Set<String>()
        var urls: [String] = []
        for url in d.allStills + (item.backdropPaths ?? []) {
            let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
            if !u.isEmpty, seen.insert(u).inserted { urls.append(u) }
        }
        urls = Array(urls.prefix(30))
        return Group {
            if !urls.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("剧照").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(urls, id: \.self) { url in
                                PosterImage(urlString: url, module: module,
                                            baseURL: PosterURLResolver.moduleBase(
                                                module, itemTypes: [d.type, item.type]),
                                            headers: d.customHeaders ?? item.customHeaders)
                                    .frame(width: 240, height: 135)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    // 预告行：trailers 全表 + previewUrl 兜底，点开系统播放/网页；
    // 无预告整段隐藏，不编造封面
    private func trailersSection(_ d: DetailResult) -> some View {
        var list = d.trailers ?? item.trailers ?? []
        if list.isEmpty, let preview = d.previewUrl ?? item.previewUrl,
           !preview.isEmpty {
            list = [TrailerItem(coverUrl: nil, videoUrl: preview,
                                title: "预告")]
        }
        let playable = list.filter { !($0.videoUrl ?? "").isEmpty }
        return Group {
            if !playable.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("预告").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(Array(playable.enumerated()),
                                    id: \.offset) { _, trailer in
                                if let url = URL(string: trailer.videoUrl ?? "") {
                                    Link(destination: url) {
                                        ZStack {
                                            PosterImage(
                                                urlString: trailer.coverUrl ?? "",
                                                module: module,
                                                headers: d.customHeaders ?? item.customHeaders)
                                                .frame(width: 240, height: 135)
                                            Image(systemName: "play.circle.fill")
                                                .font(.largeTitle)
                                                .foregroundStyle(.white)
                                                .shadow(radius: 4)
                                        }
                                        .frame(width: 240, height: 135)
                                        .clipShape(RoundedRectangle(
                                            cornerRadius: Theme.Radius.l))
                                        .overlay(alignment: .bottomLeading) {
                                            Text(trailer.title ?? "预告")
                                                .font(.caption.bold())
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                                .padding(8)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private func episodesSection(_ d: DetailResult) -> some View {
        // Rex 模子：上面一整排集数点选，下面挂该集的播放资源（线路）再选
        let epCount = d.sources.map { $0.episodes.count }.max() ?? 0
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                // 直播/单集不套选集模板：无区间无集卡，资源即线路（直播详情
                // 头图下半空+选集小图裁切实锤的模板错位）
                Text(isLiveDetail(d) ? "直播线路" : (epCount > 1 ? "选集" : "播放资源"))
                    .font(.title3.bold())
                Spacer()
                Text("\(d.sources.count) 条线路").font(.subheadline).foregroundStyle(.secondary)
            }
            if epCount > 0 {
                if epCount > 1 && !isLiveDetail(d) {
                EpisodeRangeBar(total: epCount, current: episodeIndex,
                                rangeIndex: $episodeRange)
                ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    // alignment .top 与骨架/其余三详情选集行同口径
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(EpisodeRange.slice(total: epCount, rangeIndex: episodeRange),
                                id: \.self) { i in
                            let name = d.sources.first { $0.episodes.indices.contains(i) }?.episodes[i].name ?? "第\(i + 1)集"
                            let declaredEp = d.sources.lazy
                                .compactMap { $0.episodes.indices.contains(i) ? $0.episodes[i].declaredNumber : nil }
                                .first(where: { _ in true })
                            // 真实集号单一真源：集名解析优先（与
                            // selectedEpisodeNumber 同口径），无集号
                            // 才退序号；旧角标/占位恒 i+1，集名带
                            // 真实集号时错位（猫源片同类转交）
                            let epNumber = declaredEp ?? (i + 1)
                            Button { episodeIndex = i; expandedResourceGroups = []; qualityTab = "全部"; selectedResourceId = nil } label: {
                                // 共用选集剧照卡 168x94；
                                // 单集剧照优先（协议 episode.still，跨线路取首个
                                // 有图的同集）；无剧照传空图走集号占位
                                // （BUG-44：旧版退 backdrop/海报，全集同图
                                // 分不清集），剧照拉取失败同落集号占位；
                                // 无日期/时长/简介数据传空不编造，
                                // 选中态/点击接线保持原样（旧卡无进度条）
                                let still = d.sources.lazy
                                    .compactMap { $0.episodes.indices.contains(i) ? $0.episodes[i].still : nil }
                                    .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                                EpisodeStillCard(
                                    imageURL: still,
                                    module: module,
                                    headers: d.customHeaders ?? item.customHeaders,
                                    fallbackEpisode: epNumber,
                                    primaryReason: still == nil ? "无单集剧照" : nil,
                                    badge: "\(epNumber)",
                                    title: name,
                                    selected: i == episodeIndex)
                            }
                            .buttonStyle(PressableButtonStyle())
                            .id(i)
                        }
                    }
                    .padding(.trailing, 4)
                    .horizontalScrollSnapLayout()
                }
                .defaultScrollAnchor(.leading)
                .horizontalScrollSnap()
                .detailHorizontalBleed()
                // 初始定位同 TMDB/Emby 口径：区间内首屏（前 2 集）
                // 不滚停首集左对齐，首屏外锚 leading 滚入；
                // 旧无条件 center 初始推邻卡半裁
                .onAppear {
                    let slice = EpisodeRange.slice(total: epCount, rangeIndex: episodeRange)
                    if let pos = slice.firstIndex(of: episodeIndex), pos >= 2 {
                        proxy.scrollTo(episodeIndex, anchor: .leading)
                    }
                }
                .onChange(of: episodeIndex) { _, newIndex in
                    let slice = EpisodeRange.slice(total: epCount, rangeIndex: episodeRange)
                    guard let pos = slice.firstIndex(of: newIndex), pos >= 2 else { return }
                    withAnimation(Theme.Motion.scroll) { proxy.scrollTo(newIndex, anchor: .leading) }
                }
                // 换区间复位同猫源:offset保留致集号错位
                .onChange(of: episodeRange) { _, _ in
                    let slice = EpisodeRange.slice(total: epCount, rangeIndex: episodeRange)
                    proxy.scrollTo(slice.contains(episodeIndex) ? episodeIndex : slice.lowerBound,
                                   anchor: .leading)
                }
                }
                }
                if epCount > 1 && !isLiveDetail(d) {
                HStack(spacing: 8) {
                    Text("播放资源").font(.headline)
                    ResourceStrategyBadge(label: "精选")
                }
                }
                // 同壳不同策·模块精选：网盘大组→档位子组全量分组，每子组
                // 默认精选最优 3（不跨组抢名额），查看全部展开该组全量
                // 计数与列表同源（去重后条目）：旧版计数单独遍历，
                // 与去重后 tab 列表口径可分叉，tab 数字对不上卡数
                let resourceEntries = detailResourceEntries(d)
                // 片3-7 按源（线路名）筛选：生效值认现存线路，
                // 线路消失回全部；切源清显式选中同切 tab 口径
                let sourceNames = Array(Set(resourceEntries.map { $0.2.name })).sorted()
                let effectiveSource = sourceNames.contains(sourceFilter)
                    ? sourceFilter : "全部"
                let sourceEntries = effectiveSource == "全部" ? resourceEntries
                    : resourceEntries.filter { $0.2.name == effectiveSource }
                SourceFilterBar(
                    sources: sourceNames,
                    counts: Dictionary(grouping: resourceEntries,
                                       by: { $0.2.name }).mapValues(\.count),
                    selected: Binding(
                        get: { effectiveSource },
                        set: { sourceFilter = $0; selectedResourceId = nil }))
                let qualityCounts = Dictionary(
                    grouping: sourceEntries,
                    by: { QualityBucket.bucket($0.2.name + " " + $0.3.name) }
                ).mapValues(\.count)
                // 高亮认生效值不认旧 state：旧档消失时全部高亮，与过滤
                // 同口径；切 tab 清显式选中，绿勾/播放键改认新 tab 最优
                let effectiveQualityTab = resolvedQualityTab(entries: sourceEntries)
                QualityTabBar(selected: Binding(
                    get: { effectiveQualityTab },
                    set: { qualityTab = $0; selectedResourceId = nil }),
                    counts: qualityCounts)
                let driveGroups: [(major: String, subs: [(sub: String, entries: [(String, Int, DetailResult.Source, DetailResult.Episode)])])] = {
                    let tabOut = effectiveQualityTab == "全部" ? sourceEntries
                        : sourceEntries.filter { QualityBucket.bucket($0.2.name + " " + $0.3.name) == effectiveQualityTab }
                    return DriveGroup.groupTwoLevel(tabOut,
                        line: { $0.2.name },
                        bucket: { QualityBucket.bucket($0.2.name + " " + $0.3.name) },
                        size: { QualityBucket.parseSize($0.3.name) },
                        formatRank: { QualityBucket.formatRank($0.2.name + " " + $0.3.name) },
                        dedupeKey: { DriveGroup.dedupeKey(name: $0.3.name,
                            bucket: QualityBucket.bucket($0.2.name + " " + $0.3.name))
                            + "|\(QualityBucket.parseSize($0.3.name))" })
                }()
                // 绿勾只认大播放键将播目标一张：旧版回落首组首卡，
                // 首组非最高画质时绿勾与实际播放必不一致
                let effectiveSelectedResourceId = playTargetEntry(entries: resourceEntries)?.0
                if driveGroups.isEmpty {
                    Text("该集暂无播放资源").foregroundStyle(.secondary)
                }
                ForEach(driveGroups, id: \.major) { drive in
                    let driveTotal = drive.subs.reduce(0) { $0 + $1.entries.count }
                    let driveShown = drive.subs.reduce(0) { sum, subGroup in
                        sum + (expandedResourceGroups.contains("\(drive.major)|\(subGroup.sub)")
                               ? subGroup.entries.count : min(3, subGroup.entries.count))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        // 通用名去重：单组「播放资源」组头与分区头
                        // 同名同数，整行抑制（Stripchat 三层同名）
                        if ResourceLabelPolicy.showsGroupHeader(
                            sectionTitle: "播放资源", major: drive.major,
                            groupCount: driveGroups.count) {
                        ResourceGroupHeader(
                            title: drive.major, strategy: "精选",
                            shown: driveShown, total: driveTotal,
                            font: .subheadline.bold())
                        }
                        ForEach(drive.subs, id: \.sub) { subGroup in
                            if !subGroup.entries.isEmpty {
                                let groupKey = "\(drive.major)|\(subGroup.sub)"
                                let expanded = expandedResourceGroups.contains(groupKey)
                                let baseShownEntries = expanded
                                    ? subGroup.entries
                                    : QualityBucket.pickTop3(subGroup.entries,
                                          bucket: { QualityBucket.bucket($0.2.name + " " + $0.3.name) },
                                          size: { QualityBucket.parseSize($0.3.name) },
                                          formatRank: { QualityBucket.formatRank($0.2.name + " " + $0.3.name) })
                                // 选中卡不在精选 3 内（sheet 选了第 4+ 条/收起后）：
                                // 顶替末位进屏，绿勾不许只存在于未渲染条目里
                                let shownEntries: [ResourceEntry] = {
                                    guard !expanded, let selId = effectiveSelectedResourceId,
                                          let sel = subGroup.entries.first(where: { $0.0 == selId }),
                                          !baseShownEntries.contains(where: { $0.0 == selId }),
                                          !baseShownEntries.isEmpty else { return baseShownEntries }
                                    return Array(baseShownEntries.dropLast()) + [sel]
                                }()
                                // 组头去重：单子组且子组名=大组名（如百度/百度）
                                // 只留大组一行；多子组（百度+百度无限）保留子组头区分档位池
                                let showSubHeader = !DriveGroup.isRedundantSub(major: drive.major, sub: subGroup.sub, subCount: drive.subs.count)
                                VStack(alignment: .leading, spacing: 8) {
                                    if showSubHeader || subGroup.entries.count > 3 {
                                    HStack(spacing: 8) {
                                        if showSubHeader {
                                        ResourceGroupHeader(
                                            title: subGroup.sub, strategy: "精选",
                                            shown: shownEntries.count,
                                            total: subGroup.entries.count,
                                            font: .caption.bold())
                                        }
                                        if subGroup.entries.count > 3 {
                                            ShowAllResourcesButton(
                                                total: subGroup.entries.count,
                                                expanded: expanded) {
                                                if expanded {
                                                    expandedResourceGroups.remove(groupKey)
                                                } else {
                                                    expandedResourceGroups.insert(groupKey)
                                                }
                                            }
                                        }
                                    }
                                    }
                                    ScrollViewReader { proxy in
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(spacing: 10) {
                                            ForEach(shownEntries, id: \.0) { entryId, idx, source, ep in
                                                let bucket = QualityBucket.bucket(source.name + " " + ep.name)
                                                let option = ResourceLineOption(
                                                    id: entryId,
                                                    title: ResourceLabelPolicy.cardTitle(
                                                        sourceName: source.name
                                                            .components(separatedBy: .whitespacesAndNewlines)
                                                            .filter { !$0.isEmpty }
                                                            .joined(separator: " "),
                                                        episodeName: ep.name,
                                                        index: idx),
                                                    path: ResourceLineOption.displayPath(
                                                        ep.id, fallback: "\(bucket) · \(ep.name)"),
                                                    source: module.name,
                                                    desc: "\(bucket) · \(ep.name)",
                                                    badgeText: source.name + " " + ep.name,
                                                    cacheNote: ResourceCacheNote.module(
                                                        moduleId: module.id,
                                                        detailId: d.id,
                                                        sourceId: source.id,
                                                        episodeId: ep.id,
                                                        episodeName: ep.name))
                                                Button {
                                                    selectedResourceId = entryId
                                                    let all = subGroup.entries
                                                    lineSheet = ResourceLineSheetData(
                                                        title: module.name,
                                                        options: all.map { e in
                                                            let b = QualityBucket.bucket(e.2.name + " " + e.3.name)
                                                            return ResourceLineOption(
                                                                id: e.0,
                                                                title: ResourceLabelPolicy.cardTitle(
                                                                    sourceName: e.2.name,
                                                                    episodeName: e.3.name,
                                                                    index: e.1),
                                                                path: ResourceLineOption.displayPath(
                                                                    e.3.id, fallback: "\(b) · \(e.3.name)"),
                                                                source: module.name,
                                                                desc: "\(b) · \(e.3.name)",
                                                                badgeText: e.2.name + " " + e.3.name,
                                                                cacheNote: ResourceCacheNote.module(
                                                                    moduleId: module.id,
                                                                    detailId: d.id,
                                                                    sourceId: e.2.id,
                                                                    episodeId: e.3.id,
                                                                    episodeName: e.3.name))
                                                        },
                                                        selectedId: entryId,
                                                        onSelect: {
                                                            selectedResourceId = $0.id
                                                            expandedResourceGroups.insert(groupKey)
                                                        },
                                                        destination: { opt in
                                                            let hit = all.first { $0.0 == opt.id }
                                                            return AnyView(PlayerPage(
                                                                module: module, detail: d,
                                                                source: hit?.2 ?? source,
                                                                episode: hit?.3 ?? ep,
                                                                sourceItem: item)
                                                                .onAppear {
                                                                    sourceIndex = hit?.1 ?? idx
                                                                    selectedResourceId = opt.id
                                                                })
                                                        })
                                                } label: {
                                                    ResourceLineCard(
                                                        option: option,
                                                        selected: effectiveSelectedResourceId == entryId)
                                                }
                                                .buttonStyle(PressableButtonStyle())
                                                .id(entryId)
                                            }
                                        }
                                        .padding(.trailing, 4)
                                        .horizontalScrollSnapLayout()
                                    }
                                    .horizontalScrollSnap()
                                    .detailHorizontalBleed()
                                    // 选中卡滚入屏：初现/选中变化/tab 变化后
                                    // 目标在本行才滚，不抢其他行滚动位置
                                    // 资源卡定位同选集口径：首屏内不滚，
                                    // 首屏外锚 leading，不居中推邻卡
                                    .onAppear {
                                        if let selId = effectiveSelectedResourceId,
                                           let pos = shownEntries.firstIndex(where: { $0.0 == selId }),
                                           pos >= 2 {
                                            proxy.scrollTo(selId, anchor: .leading)
                                        }
                                    }
                                    .onChange(of: effectiveSelectedResourceId) { _, newId in
                                        guard let newId,
                                              let pos = shownEntries.firstIndex(where: { $0.0 == newId }),
                                              pos >= 2
                                        else { return }
                                        withAnimation(Theme.Motion.scroll) { proxy.scrollTo(newId, anchor: .leading) }
                                    }
                                    .onChange(of: expanded) { _, _ in
                                        if let selId = effectiveSelectedResourceId,
                                           let pos = shownEntries.firstIndex(where: { $0.0 == selId }),
                                           pos >= 2 {
                                            withAnimation(Theme.Motion.scroll) { proxy.scrollTo(selId, anchor: .leading) }
                                        }
                                    }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if d.sources.isEmpty || epCount == 0 {
                Text("暂无播放资源").foregroundStyle(.secondary)
            }
        }
        .resourceLineSheet($lineSheet)
    }

    private func castSection(_ d: DetailResult) -> some View {
        Group {
            // peoples/cast 角色单源：详情 cast（peoples 已归一含 role→character）
            // 优先，列表 item.peoples 补缺，最后 actors 纯名
            let members = [d.cast, item.peoples]
                .compactMap { $0 }.first { !$0.isEmpty } ?? []
            let names = !members.isEmpty ? members.map { $0.name } : (d.actors ?? [])
            if !names.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("演职人员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 18) {
                            ForEach(Array(names.enumerated()), id: \.offset) { idx, name in
                                NavigationLink {
                                    if idx < members.count,
                                       module.hasPersonEntry
                                           || members[idx].isPersonMember {
                                        ModulePersonView(module: module, cast: members[idx])
                                    } else {
                                        PersonView(name: name,
                                                   knownForTitle: LiveClassifier.firstNonEmpty([d.title, item.title]),
                                                   module: module)
                                    }
                                } label: {
                                VStack(spacing: 8) {
                                    ZStack {
                                        // 占位统一首字圆（同 TMDB/Emby/猫源）：
                                        // 旧版无图灰 person 图标、有图拉失败
                                        // 灰占位盖首字，四详情四种占位
                                        InitialIcon(name: name, size: 76, circle: true)
                                        if idx < members.count,
                                           let avatar = LiveClassifier.firstNonEmpty([members[idx].avatar]) {
                                            PosterImage(urlString: avatar, module: module,
                                                        baseURL: module.imageBaseURL,
                                                        headers: members[idx].customHeaders
                                                            ?? d.customHeaders
                                                            ?? item.customHeaders,
                                                        transparentPlaceholder: true)
                                                .frame(width: 76, height: 76)
                                                .clipShape(Circle())
                                        }
                                    }
                                    Text(name).font(.caption).foregroundStyle(.primary)
                                        .lineLimit(2).frame(width: 84)
                                    if idx < members.count,
                                       let ch = LiveClassifier.firstNonEmpty([members[idx].character]) {
                                        Text(ch).font(.caption2).foregroundStyle(.secondary)
                                            .lineLimit(1).frame(width: 84)
                                    }
                                }
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    // 子条目与相似推荐分行（监工 R-21）：childItems 是下级条目
    // （季/专辑/文件夹），relatedItems 是相似推荐，两者语义不同，
    // 旧版同一 pool 取首个非空，related 有值时 childItems 整行被
    // 遮蔽永不显。分行渲染、各自去重排自身；同 id 两行都有时
    // 子条目优先、推荐行去重不重复出卡。
    private func childItemsSection(_ d: DetailResult) -> some View {
        // 可播 childItems（type:url/videoUrl）已合成播放线路，
        // 不再出子条目卡下钻详情成环；只留下级条目
        itemRowSection(title: "子条目",
                       pool: ([d.childItems, item.childItems]
                           .compactMap { $0 }.first { !$0.isEmpty } ?? [])
                           .filter { !$0.isPlayableChildItem },
                       detail: d, excludeIds: [])
    }
    private func relatedSection(_ d: DetailResult) -> some View {
        let childIds = Set(([d.childItems, item.childItems]
            .compactMap { $0 }.first { !$0.isEmpty } ?? []).map { $0.id })
        return itemRowSection(title: "相似推荐",
                              pool: [d.relatedItems, item.relatedItems]
                                  .compactMap { $0 }.first { !$0.isEmpty } ?? [],
                              detail: d, excludeIds: childIds)
    }
    private func itemRowSection(title: String, pool: [Item],
                                detail d: DetailResult,
                                excludeIds: Set<String>) -> some View {
        var seen = Set<String>()
        let rows = pool.filter {
            $0.id != d.id && $0.id != item.id && !excludeIds.contains($0.id)
                && seen.insert($0.id).inserted
                && !$0.title.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return Group {
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text(title).font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(rows) { rel in
                                NavigationLink {
                                    ModuleItemDestination(module: module, item: rel)
                                } label: {
                                    ItemCard(item: rel, module: module,
                                             baseURL: module.imageBaseURL)
                                        .frame(width: 110)
                                }
                                .buttonStyle(PressableButtonStyle())
                                .modifier(ItemActionsMenu(module: module, item: rel,
                                                          runningId: $runningItemActionId,
                                                          onRefresh: { Task { await load() } }))
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    // 字段诊断只进日志不上屏（真机内部话外漏）：丢弃字段记
    // [DetailDiag] 供对账，详情页不显
    private func diagnosticsSection(_ d: DetailResult) -> some View {
        EmptyView()
            .task(id: d.droppedFields.joined(separator: ",")) {
                if !d.droppedFields.isEmpty {
                    NSLog("[DetailDiag] module=%@ droppedFields=%@",
                          module.id, d.droppedFields.joined(separator: ","))
                }
            }
    }

    // 详情字段兜底单一真源：模块 detail 不回 title 时头图只剩 meta
    // 胶囊（真机 2026·Cd玩偶）、播放标题/历史同空；列表 item 兜底合并
    private func mergedDetail(_ d: DetailResult) -> DetailResult {
        var d = d
        // 纯空白等同未回（旧版只认 ""，空白 poster/backdrop
        // 遮蔽列表图、头图/背景空白）；previewPoster 进海报链。
        // 1.2.0 兜底链扩 Rex 全表：空串/空数组不遮蔽列表条目同名字段
        func nonEmpty<T>(_ a: [T]?) -> [T]? {
            (a?.isEmpty == false) ? a : nil
        }
        d.title = LiveClassifier.firstNonEmpty([d.title, item.title]) ?? ""
        // 图片字段合并走清洗链（监工 F3）：previewPoster 未过解码
        // 清洗、item 可能成员构造，代码串不遮蔽有效兜底
        d.poster = PeopleCleaner.firstCleanAvatar(
            [d.poster, d.detailPoster, d.coverUrl, d.previewPoster,
             item.poster, item.detailPoster, item.coverUrl])
        d.detailPoster = PeopleCleaner.firstCleanAvatar([d.detailPoster, item.detailPoster])
        d.coverUrl = PeopleCleaner.firstCleanAvatar([d.coverUrl, item.coverUrl])
        d.backdropPaths = nonEmpty(d.backdropPaths) ?? nonEmpty(item.backdropPaths)
        d.backdrop = PeopleCleaner.firstCleanAvatar(
            [d.backdrop, d.backdropPaths?.first, item.backdrop,
             item.backdropPaths?.first])
        d.description = LiveClassifier.firstNonEmpty([d.description, item.description])
        d.summary = LiveClassifier.firstNonEmpty(
            [d.summary, d.description, item.summary, item.description])
        d.subtitle = LiveClassifier.firstNonEmpty([d.subtitle, item.subtitle])
        d.releaseDate = LiveClassifier.firstNonEmpty([d.releaseDate, item.releaseDate])
        d.mediaType = LiveClassifier.firstNonEmpty([d.mediaType, item.mediaType])
        d.language = LiveClassifier.firstNonEmpty([d.language, item.language])
        d.genreTitle = LiveClassifier.firstNonEmpty([d.genreTitle, item.genreTitle])
        d.genreItems = nonEmpty(d.genreItems) ?? nonEmpty(item.genreItems)
        d.status = LiveClassifier.firstNonEmpty([d.status, item.status])
        d.rating = d.rating ?? item.rating
        d.duration = d.duration ?? item.duration
        d.runtime = d.runtime ?? item.runtime
        d.relatedItems = nonEmpty(d.relatedItems) ?? nonEmpty(item.relatedItems)
        d.childItems = nonEmpty(d.childItems) ?? nonEmpty(item.childItems)
        d.episodeItems = nonEmpty(d.episodeItems) ?? nonEmpty(item.episodeItems)
        d.trailers = nonEmpty(d.trailers) ?? nonEmpty(item.trailers)
        d.previewUrl = LiveClassifier.firstNonEmpty([d.previewUrl, item.previewUrl])
        if d.customHeaders?.isEmpty != false { d.customHeaders = item.customHeaders }
        // 条目/详情 videoUrl 直达（监工 F3）：单片只给 videoUrl
        // 不给 sources/episodeItems 时下方合成单集线路，不显暂无播放源
        d.videoUrl = LiveClassifier.firstNonEmpty([d.videoUrl, item.videoUrl])
        // playerType 空串已在 Models 归一 nil；显式 auto 不遮蔽条目声明
        if d.playerType == nil || d.playerType == .auto {
            d.playerType = item.playerType ?? d.playerType
        }
        if d.customHeaders?.isEmpty ?? true { d.customHeaders = item.customHeaders }
        d.type = LiveClassifier.firstNonEmpty([d.type, item.type])
        d.isLive = d.isLive ?? item.isLive
        d.externalSubtitles = nonEmpty(d.externalSubtitles)
            ?? nonEmpty(item.externalSubtitles)
        d.link = LiveClassifier.firstNonEmpty([d.link, item.link])
        d.tmdbId = LiveClassifier.firstNonEmpty([d.tmdbId, item.tmdbId])
        d.imdbId = LiveClassifier.firstNonEmpty([d.imdbId, item.imdbId])
        d.season = d.season ?? item.season
        d.episode = d.episode ?? item.episode
        d.airDate = LiveClassifier.firstNonEmpty([d.airDate, item.airDate])
        if (d.cast?.isEmpty ?? true), let peoples = nonEmpty(item.peoples) {
            d.cast = peoples
        }
        if d.droppedFields.isEmpty { d.droppedFields = item.droppedFields }
        // 合成线路兜底单源（1.2.2）：详情解码已合成则不重算；
        // 详情无源但列表条目带 episodeItems/childItems 可播
        // 线路/videoUrl/link 时，用合并后字段同口径合成，
        // 不显暂无播放源。判据与 Models synthesizedSources 一致。
        if !d.hasPlayableEpisodes {
            let synthesized = DetailResult.synthesizedSources(
                id: d.id, episodeItems: d.episodeItems,
                childItems: d.childItems, videoUrl: d.videoUrl,
                link: d.link, type: d.type, mediaType: d.mediaType,
                isLive: d.isLive, playerType: d.playerType,
                customHeaders: d.customHeaders,
                season: d.season, episode: d.episode)
            if !synthesized.isEmpty { d.sources = synthesized }
        }
        let genres = (d.genres ?? []).compactMap {
            LiveClassifier.firstNonEmpty([$0]) }
        if !genres.isEmpty {
            d.genres = genres
        } else if let titles = d.genreItems?.compactMap({
            LiveClassifier.firstNonEmpty([$0.title]) }), !titles.isEmpty {
            d.genres = titles
        } else {
            d.genres = item.genres
        }
        return d
    }

    // loadDetail 不返 null 宿主校验：空对象/全空字段视为模块违约，
    // 给人话错误+重试，不拿空壳详情硬渲染（Rex 错误契约）。数组
    // 形态 [详情]/[] 已在 Models 解码层归一（[] 人话错），本校验
    // 接活判归一后仍全空的详情（如 [{}]）；内容口径含 videoUrl
    // 直达/childItems 下级/relatedItems，只给这些的详情不误杀。
    // 条目自带 videoUrl/episodeItems 时详情全空也能合成单集/线路
    // 直达（监工 F3），不因详情空壳挡单片播放。
    private func validatedDetail(_ d: DetailResult) throws -> DetailResult {
        let hasContent = !d.title.trimmingCharacters(in: .whitespaces).isEmpty
            || !d.sources.isEmpty
            || (d.episodeItems?.isEmpty == false)
            || (d.childItems?.isEmpty == false)
            || (d.relatedItems?.isEmpty == false)
            || LiveClassifier.firstNonEmpty([d.summary, d.description,
                                             d.videoUrl]) != nil
            || LiveClassifier.firstNonEmpty([item.videoUrl]) != nil
            || (item.episodeItems?.isEmpty == false)
            || (item.childItems?.isEmpty == false)
            || LiveClassifier.firstNonEmpty([d.link, item.link]) != nil
        guard hasContent else {
            throw NSError(domain: "MerlinDetail", code: -1, userInfo: [
                NSLocalizedDescriptionKey:
                    "模块返回了空详情（loadDetail 不应返回 null 或空对象）"])
        }
        let merged = mergedDetail(d)
        let diag = merged.contractDiagnostics
            .map { "\($0.field):\($0.issue)" }.joined(separator: ",")
        NSLog("[DetailContract] module=%@ id=%@ diag=%@", module.id, merged.id,
              diag.isEmpty ? "ok" : diag)
        return merged
    }
    private func load() async {
        detailGen += 1; let gen = detailGen
        loading = true; error = nil
        do {
            let host = JSModuleHost(module: module)
            // id 与 itemId 同传（监工 F1）：Rex loadDetail 只收 link
            // 字符串，宿主无 link 时取 params.id 兜底，只传 itemId
            // 会让无 link 条目以空串调 loadDetail 必挂
            var params: [String: Any] = ["id": item.id, "itemId": item.id,
                                         "extra": [:]]
            params["ref"] = item.ref?.foundation ?? [:]
            // Rex loadDetail 认 link：条目带 link 时同传（旧模块忽略未知键）
            if let link = LiveClassifier.firstNonEmpty([item.link]) {
                params["link"] = link
            }
            do {
                let d: DetailResult = try await host.call("detail", params: params)
                guard gen == detailGen else { return }
                detail = try validatedDetail(d)
            } catch {
                guard gen == detailGen else { return }
                // 旧历史记录没存 ref（聚合模块靠 ref.pluginId 路由，会报 undefined）：
                // 按标题搜回原条目，带 ref 重试详情
                guard item.ref == nil else { throw error }
                let keyword = item.title.components(separatedBy: " · ").first ?? item.title
                let r: ListResult = try await host.call("search", params: ["keyword": keyword, "page": "1", "extra": [:]])
                guard gen == detailGen else { return }
                // 搜回只认同 id 或同名条目：旧版兜底首条，无关
                // 条目的 ref/link 拿去拉详情必串剧（退修片4二轮）
                guard let hit = r.items.first(where: { $0.id == item.id })
                        ?? r.items.first(where: { $0.title == keyword })
                else { throw error }
                var p2: [String: Any] = ["id": hit.id, "itemId": hit.id,
                                         "extra": [:]]
                p2["ref"] = hit.ref?.foundation ?? [:]
                if let link = LiveClassifier.firstNonEmpty([hit.link, item.link]) {
                    p2["link"] = link
                }
                let d: DetailResult = try await host.call("detail", params: p2)
                guard gen == detailGen else { return }
                detail = try validatedDetail(d)
            }
        } catch {
            guard gen == detailGen else { return }
            self.error = error.localizedDescription
        }
        guard gen == detailGen else { return }
        if let detail { restoreSelection(detail) }
        loading = false
    }

    // 恢复上次看到的线路/集，大播放键与选集高亮都对准它
    private func restoreSelection(_ d: DetailResult) {
        guard let entry = HistoryStore.shared.entries.first(where: { $0.id == "\(module.id)|\(d.id)" }),
              let key = entry.progressKey else { return }
        let parts = key.split(separator: "|", maxSplits: 4).map(String.init)
        guard parts.count == 5 else { return }
        // 集身份恢复认下标+id/name（退修片4二轮）：旧版只认集 id，
        // id 重排/换 id（UUID 兜底每拉不同）即恢复失败或串到同 id
        // 另一集。优先级：原线路 id+name > 原线路 name > 原线路
        // 声明集号 > 跨线路 id+name/name（线路 id 失效时）。
        let savedSource = parts[2], savedEpId = parts[3], savedEpName = parts[4]
        let savedNumber = DanmakuTitle.episodeNumber(in: savedEpName)
        // 勿命名 episodeIndex：嵌套函数遮蔽 @State episodeIndex，
        // 下方 episodeIndex = ei 赋值会落到函数上编译不过
        func savedEpisodeIndex(in source: DetailResult.Source) -> Int? {
            if let i = source.episodes.firstIndex(where: {
                $0.id == savedEpId && $0.name == savedEpName }) { return i }
            if let i = source.episodes.firstIndex(where: {
                $0.name == savedEpName }) { return i }
            if let n = savedNumber,
               let i = source.episodes.firstIndex(where: {
                   $0.declaredNumber == n }) { return i }
            return nil
        }
        if let si = d.sources.firstIndex(where: { $0.id == savedSource }),
           let ei = savedEpisodeIndex(in: d.sources[si]) {
            sourceIndex = si; episodeIndex = ei; return
        }
        for (si, source) in d.sources.enumerated() {
            if let ei = source.episodes.firstIndex(where: {
                ($0.id == savedEpId && $0.name == savedEpName)
                    || $0.name == savedEpName }) {
                sourceIndex = si; episodeIndex = ei; return
            }
        }
    }
}

// MARK: - 播放页
struct PlayerPage: View {
    let module: JSModule
    let detail: DetailResult
    let source: DetailResult.Source
    @State var episode: DetailResult.Episode
    // 集身份认下标+id/name（退修片4二轮）：同 id 多集/UUID 兜底 id
    // 时 firstIndex(id) 恒指首集，下一集/当前集高亮/预载全串集；
    // 下标为身份真源，id/name 只作入页定位与校验
    @State private var episodeIndex: Int
    var sourceItem: Item? = nil
    init(module: JSModule, detail: DetailResult,
         source: DetailResult.Source, episode: DetailResult.Episode,
         sourceItem: Item? = nil) {
        self.module = module
        self.detail = detail
        self.source = source
        self.sourceItem = sourceItem
        _episode = State(initialValue: episode)
        _episodeIndex = State(initialValue:
            source.episodes.firstIndex {
                $0.id == episode.id && $0.name == episode.name
            } ?? source.episodes.firstIndex { $0.id == episode.id } ?? 0)
    }
    @State private var resolved: ResolveResult?
    // loadSubtitle 入口字幕（与 resolve/详情 externalSubtitles 合并去重）
    @State private var moduleSubtitles: [ResolveResult.Subtitle] = []
    // WidgetMetadata continuousPlay 顶层声明缓存（外层 nil=未读）：
    // declaredContinuousPlay 在 body 多处读，契约 JSON 不每帧解析
    @State private var widgetContinuousPlayCache: Bool?? = nil
    @State private var error: String?
    @State private var loading = false
    @State private var currentURL: URL?
    @State private var currentHeaders: [String: String] = [:]
    // 自动切换：Aether 起始+预探怪流直达 FS，黑屏/失败自动切 FS；
    // 设置默认内核（P1-5）非 auto 时以所选内核起始（模块自报 kernel 仍可覆盖）
    @State private var kernel: String = {
        let d = UserDefaults.standard.string(forKey: "settings.defaultKernel") ?? "auto"
        return d == "auto" ? "aether" : d
    }()
    // 用户手动切过（含自动回退降档）后，resolve 的模块自报 kernel 不得再覆盖；
    @State private var kernelManuallySet = false
    // 自动路由预探结果（按 URL 记，切集/切档重新探）：怪流预探直达 FSPlayer
    @State private var autoFSURL: String? = nil
    // FS 自动回退状态位（按 URL 记）：FS 已失败过的 URL 不再自动进 FS，防 Aether↔FS 互踢
    @State private var fsFailedURL: String? = nil
    @State private var probeDoneURL: String? = nil
    @State private var probeGeneration = 0
    @State private var detectedLiveURL: String? = nil // 预探 isLiveHLS 实锤翻直播（App 路补直连页口径）
    @State private var detectedVODURL: String? = nil // 预探 ENDLIST/VOD 实锤纠回名称/流形态误判直播（显式/type 直播不纠）
    @State private var probeDolbyURL: String? = nil
    @State private var probeHDRURL: String? = nil  // 流内 PQ 实锤身份（与怪流 autoFSURL 分开，失败回 Aether）
    @State private var hdrNameRefutedURL: String? = nil  // 名称标 HDR 但流内实锤 SDR：纠回 Aether，名称只临时起始
    // HDR 开关须被宿主观察：旧版只在 computed 里直读 UserDefaults，
    // SwiftUI 不知设置变了、body 不重算，播放中/回页切开关路由不变
    // （真机「转 SDR 无变化」一环）。@AppStorage 变化触发 body 重算，
    // 身份路由即时在 FS 转 SDR / Aether 原样间重路由（续播位置起）。
    @AppStorage(SettingsKey.hdrToSDR) private var hdrToSDRSetting = true
    @State private var lastSuccessSampleTime: Double? = nil
    @State private var lastSuccessSampleWall: Date? = nil
    // AV 直连失败自动降档只降一次（按 URL 记，防环）
    @State private var nativeFallbackURL: String? = nil
    // 重封装失败回退状态位（按 URL 记）：压过分离音轨强制重封装条件，
    // 否则失败只改 kernel、useRemux 仍 true，停在 spinner 假出口。手动再选重封装时清除重试
    @State private var remuxFailedURL: String? = nil
    // 过期重取计数上提宿主（半糖录屏）：跨内层视图重建保留，
    // 同集封顶 1 次；切集/手动重试清零（resolve 非过期路清）
    @State private var expiredRefetchCount = 0
    // Aether 自动失败状态位（按 URL 记）：杜比/HDR原样身份路由回
    // Aether 的防环凭据。旧版拿 kernel != "avplayer" 当防环，
    // 粘性/模块钉/默认选的 AV 也被当失败终点，身份压不过粘性
    @State private var aetherFailedURL: String? = nil
    // 直播 FLV 宿主首帧看门狗记账（半糖连接中 App 镜像）：真首帧
    // URL（onVideoSize 尺寸>0 / 位置真推进实锤，不认 loading 期
    // playing=true）；liveRetryGeneration 进 FS/Aether 分支 .id，
    // 重取同址（半糖 sid 固定拼址恒同 URL）/手动重试强制重挂，
    // 旧版同 URL 不重挂、内层 fellBack 已置连接中无限。
    @State private var liveFrameURL: String? = nil
    @State private var liveRetryGeneration = 0
    // 已起播证据（本 URL 位置真推进过）：起播后不自动换内核、
    // 预探身份不中途重路由。旧守卫认 aetherTime<=2+成功粘性
    // 记录，直播/抑制粘性永不记成功、长播后失败仍自动切走，
    // 且 resetSuccessTracking 会清掉证据
    @State private var startedPlayingURL: String? = nil
    // 自动回退一轮账：本 URL 每个内核只自动试一次，试过的
    // 不再回头（Emby 兜底探测/重封装/切 Aether 循环同口径
    // 防互踢）；手动选内核/切档/切集/重解析清账重开一轮
    @State private var autoTriedKernels: Set<String> = []
    @State private var autoTriedURL: String? = nil
    @State private var resolveGen = 0
    // 同剧同线路内核粘性：用户是否在菜单手动选过具体内核（区别于自动降档/
    // 卡顿记忆也置 kernelManuallySet）；手动选「自动」则抑制成功记录，不把自动
    // 路由结果又钉成粘性。stickyLine 不含集/画质，切集/切档同偏好。
    @State private var userManuallyChoseKernel = false
    // 本集/本 URL 在菜单显性手动选内核的 URL（区别于粘性带入的手动偏好：
    // applyResolved 把粘性 manual 也置 userManuallyChoseKernel，两者不分则
    // 杜比守卫压不了手动 FS 粘性——SDR 集手动选过 FS，同剧杜比集全进 FS
    // 绿紫屏，与 Views2 路自审 P1 同族）。切集/切档 URL 变即失效。
    @State private var manualKernelChosenURL: String? = nil
    @State private var stickinessSuppressed = false
    @State private var successKey: String? = nil
    @State private var successBaselineTime: Double = 0
    @State private var successBaselineWall: Date? = nil
    @State private var recordedSuccessKey: String? = nil
    // 下一集预加载：预 resolve 结果（短 TTL）+ 在途任务 + 尝试节流；
    // 时长靠 HLS 清单 EXTINF 求和自取（App 层无时长回调），非 HLS 不预载。
    @State private var preloadedEpisodeID: String? = nil
    @State private var preloadedResult: ResolveResult? = nil
    @State private var preloadedAt: Date? = nil
    @State private var preloadTask: Task<Void, Never>? = nil
    @State private var preloadAttemptEpisodeID: String? = nil
    @State private var preloadAttemptAt: Date? = nil
    @State private var currentDuration: Double? = nil
    @State private var durationProbeURL: String? = nil
    @State private var durationProbeFailedAt: Date? = nil
    @State private var durationTask: Task<Void, Never>? = nil
    @State private var lastNoteTime: Double = -1
    // 四内核续播统一（退修片4二轮）：本集会话位置单源，切档/切
    // 内核/重试都从此续；旧版 FS/Aether 认落盘进度、AV 认会话位、
    // 重封装无 start 参数恒从落盘/0 起，四路不一致
    @State private var sessionResumeAt: Double = 0
    @State private var sessionResumeKey: String? = nil
    // playerType 声明落地标记：切到无声明档时回落默认，不残留
    // 上一档声明钉的内核（退修片4二轮）
    @State private var playerTypeKernelApplied = false
    @State private var lastNoteWall: Date? = nil
    @State private var showFullscreen = false
    @State private var exitingPlayer = false
    // 退出先淡：控制层/画面先淡到黑底，再锁方向+无动画退页，
    // 旋转不落在播放画面上斜转拉伸、详情不透残影
    @State private var exitFade = false
    // 退出动画（监工FAIL假接线退修）：旧版声明 playerShrinkNS
    // 却从未 matchedGeometry 双绑，注释冒充真缩回；且
    // withAnimation 关全屏同帧就 dismiss+复位，transition
    // 被退页截断根本没播。现真时序：先转竖，动画关全屏
    // （overlay ZStack 本体 transition 缩放淡出、页内 16:9
    // 海报区同帧接位），动画完成回调里才复位+dismiss。
    private func closeFullscreen() {
        guard !exitingPlayer else { return }
        exitingPlayer = true
        showDanmakuPanel = false
        PlayerPanelSignal.post(source: "danmaku-app", open: false)
        // ①先淡控制层/画面到黑底（方向仍锁横屏不动，淡出期
        // 不旋转不拉伸）；②淡完锁竖屏+同事务无动画收全屏并
        // 退页，选集底页不露面（直播退出选集层叠详情实锤），
        // 旋转只发生在已退回的详情页
        withAnimation(.easeOut(duration: 0.18),
                      completionCriteria: .logicallyComplete) {
            exitFade = true
        } completion: {
            OrientationResolver.exitPlayer()
            var tx = Transaction(); tx.disablesAnimations = true
            withTransaction(tx) {
                showFullscreen = false
                if didAutoFullscreen { dismissPage() }
            }
            exitingPlayer = false
            if !didAutoFullscreen { exitFade = false }
        }
    }
    @State private var didAutoFullscreen = false
    @State private var currentVariant = 0
    // HLS master 真档位（预探喂入）：resolve 无档位时清晰度面板认它；
    // 切档后 currentURL 变 media 清单仍保留，master 记账防串集
    @State private var hlsVariantLabels: [String] = []
    @State private var hlsVariantURLs: [String] = []
    @State private var hlsVariantMaster: String? = nil
    @Environment(\.dismiss) private var dismissPage
    // 弹幕时钟三内核共用；状态/匹配/面板收宿主 controller 一份
    @State private var aetherTime: Double = 0
    @State private var danmakuPlaying = true
    @State private var playbackRate: Double = UserDefaults.standard.object(forKey: "settings.defaultRate") as? Double ?? 1
    @StateObject private var danmaku = DanmakuController()
    @State private var showDanmakuPanel = false
    private var danmakuInfoText: String {
        danmaku.isOn ? "开（\(danmaku.items.count) 条）" : "关"
    }
    // 清晰度真档位单源：resolve 档位>1 优先，否则 HLS master 档位；
    // 两者皆无回空，底栏整钮不显，不再灰钮假档
    private var effectiveVariantLabels: [String] {
        if let v = resolved?.variants, v.count > 1 { return v.map { $0.label } }
        return hlsVariantLabels
    }
    private var effectiveVariantURLs: [String] {
        if let v = resolved?.variants, v.count > 1 { return v.map { $0.url } }
        return hlsVariantURLs
    }
    // 播放头单源（监工 F6）：档位 > 资源返回 > 详情 > 线路 > 条目，
    // 切档/applyResolved/预载探针共用，不各拼各的（旧切档只认档位+
    // 资源、HLS 切档不重置头，上一档头残留串档）
    private func effectiveHeaders(variantHeaders: [String: String]?,
                                  resolveHeaders: [String: String]?)
        -> [String: String] {
        variantHeaders ?? resolveHeaders ?? detail.customHeaders
            ?? source.customHeaders ?? sourceItem?.customHeaders ?? [:]
    }
    private func selectEffectiveVariant(_ idx: Int) {
        if let v = resolved?.variants, v.count > 1 {
            // 选档验 URL 逐档试（退修片4二轮）：所选档地址无效
            // 不困死/不置空，按画质序试其余档首个有效直链；
            // 全档无效守卫保留当前播放
            let order = [idx] + Self.variantOrder(resolved!)
                .filter { $0 != idx }
            guard let chosen = order.first(where: {
                      v.indices.contains($0)
                          && Self.playURL(v[$0].url) != nil }),
                  let url = Self.playURL(v[chosen].url) else {
                NSLog("[Variant] select rejected idx=%d count=%d allInvalid",
                      idx, v.count)
                return
            }
            if chosen != idx {
                NSLog("[Variant] select idx=%d invalid, fallback idx=%d",
                      idx, chosen)
            }
            currentVariant = chosen
            currentURL = url
            currentHeaders = effectiveHeaders(
                variantHeaders: v[chosen].headers,
                resolveHeaders: resolved?.headers)
            // 切档后按当前档位重判 playerType，与 applyResolved
            // 同一单源判定（手动/分离音轨/软件钉/卡顿守卫全含）
            applyDeclaredPlayerType()
        } else {
            // HLS 档同口径：所选无效逐档试其余，全坏保留当前
            let order = [idx] + hlsVariantURLs.indices.filter { $0 != idx }
            guard let chosen = order.first(where: {
                      hlsVariantURLs.indices.contains($0)
                          && Self.playURL(hlsVariantURLs[$0]) != nil }),
                  let url = Self.playURL(hlsVariantURLs[chosen]) else {
                NSLog("[Variant] select rejected hls idx=%d count=%d allInvalid",
                      idx, hlsVariantURLs.count)
                return
            }
            if chosen != idx {
                NSLog("[Variant] select hls idx=%d invalid, fallback idx=%d",
                      idx, chosen)
            }
            currentVariant = chosen
            currentURL = url
            currentHeaders = effectiveHeaders(
                variantHeaders: nil, resolveHeaders: resolved?.headers)
        }
        autoFSURL = nil; probeDoneURL = nil; probeGeneration += 1
        probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
        detectedLiveURL = nil; detectedVODURL = nil
        fsFailedURL = nil; remuxFailedURL = nil; nativeFallbackURL = nil
        aetherFailedURL = nil; currentDuration = nil; durationProbeURL = nil
        // 切档清首帧账+强制重挂：同址档位头不同也重挂，旧档首帧
        // 不遮蔽新档直播看门狗
        liveFrameURL = nil; liveRetryGeneration += 1
        resetSuccessTracking()
        resetAutoFallbackRound()
    }
    // 弹幕层单源构造，注入四内核分支内部（画面上、控制下）；
    // 旧宿主 ZStack 后兄弟挂法把弹幕压在控制/等待/面板之上。
    // 切内核重挂走历史重建 epoch，controller 数据不重下。
    private var danmakuLayer: AnyView {
        AnyView(DanmakuOverlay(controller: danmaku, currentTime: aetherTime,
                               isPlaying: danmakuPlaying, playbackRate: playbackRate)
            .ignoresSafeArea())
    }

    // 各内核同一进度 key / 同一按剧标记 key，互通续播与片头片尾
    private var progressKey: String { "\(module.id)|\(detail.id)|\(source.id)|\(episode.id)|\(episode.name)" }
    // 卡顿记忆线路身份：模块+线路+画质桶（尺寸维度），集名不进 key 下一集同跳
    private var stallLine: String {
        StallMemory.lineKey(module.id, source.id, QualityBucket.bucket(source.name + " " + episode.name))
    }
    // 内核粘性 key：模块|剧|线路（不含集/画质），同剧切集同内核
    private var stickyLine: String { "\(module.id)|\(detail.id)|\(source.id)" }
    // 弹幕 task id 必须含剧/线路/集名/集号/resolved 到位标记：旧 id 只有 episode.id+danmaku，
    // resolved 无自带弹幕时 id 前后不变（"ep|"→"ep|"），task 不重跑、自动匹配永不触发；
    // 切到同 episode.id 的另一部剧也不重跑，旧弹幕串上屏（片A P0）
    private var danmakuTaskID: String {
        let epNum = episode.declaredNumber ?? (episodeIndex + 1)
        return "\(progressKey)|\(detail.title)|ep\(epNum)|live=\(isLiveStream)"
            + "|resolved=\(resolved != nil)|danmaku=\(resolved?.danmaku ?? "")"
    }
    // 播放上下文全表单源（Rex 定死）：resolve/字幕/弹幕同口径、全字符串、
    // title 仅字幕/弹幕、无 videoUrl、拿不到不传。详情 playbackContext
    // 打底，列表条目与集序补缺，不在各调用点散拼猜字段。
    private func playbackContext(for ep: DetailResult.Episode) -> PlaybackContext {
        var ctx = detail.playbackContext(episode: ep)
        if ctx.tmdbId.isEmpty { ctx.tmdbId = sourceItem?.tmdbId ?? "" }
        if ctx.imdbId.isEmpty { ctx.imdbId = sourceItem?.imdbId ?? "" }
        if ctx.link.isEmpty { ctx.link = sourceItem?.link ?? "" }
        if ctx.airDate.isEmpty { ctx.airDate = sourceItem?.airDate ?? "" }
        if ctx.runtime.isEmpty, let rt = sourceItem?.runtime {
            ctx.runtime = String(rt)
        }
        if ctx.season.isEmpty, let season = sourceItem?.season {
            ctx.season = String(season)
        }
        if ctx.episode.isEmpty {
            // 集号只认声明/集名解析（监工 R-21）：拿不到不传，
            // 不拿集序猜（线路集序≠真实集号，猜错字幕/资源串集）
            if let num = ep.declaredNumber {
                ctx.episode = String(num)
            }
        }
        // type 只认声明归一 movie/tv/other（监工 R-21）：未知形态
        // 不按集数猜 tv/movie，拿不到不传；直播是已知形态归 other
        let rawType = (detail.mediaType ?? sourceItem?.mediaType ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        if isLiveStream {
            ctx.type = "other"
        } else if rawType == "movie" || rawType == "other" {
            ctx.type = rawType
        } else if rawType == "tv" || rawType == "series" {
            ctx.type = "tv"
        } else {
            ctx.type = ""
        }
        ctx.title = detail.title
        return ctx
    }
    private func logPlaybackContext(_ ctx: PlaybackContext, entry: String,
                                    includeTitle: Bool) {
        let params = ctx.params(includeTitle: includeTitle)
        let all = ["id", "type", "seriesName", "episodeName", "tmdbId",
                   "imdbId", "season", "episode", "link", "airDate", "runtime"]
            + (includeTitle ? ["title"] : [])
        let missing = all.filter { params[$0] == nil }
        NSLog("[PlayContext] entry=%@ keys=%@ missing=%@", entry,
              params.keys.sorted().joined(separator: ","),
              missing.isEmpty ? "none" : missing.joined(separator: ","))
    }
    // playerType 声明单源：当前档位 > 资源返回 > 集 > 线路 > 详情 >
    // 条目。档位最具体先行（loadResource 数组归一后顶层 playerType
    // 是首档派生，旧序资源先行会让首档声明遮蔽当前档逐条声明，
    // 监工 F2/F6）；auto=自动不算声明，不遮蔽下层（空串 Models
    // 已归一 nil）。
    private var declaredPlayerType: (hint: PlayerTypeHint, basis: String)? {
        var variantHint: PlayerTypeHint? = nil
        if let vs = resolved?.variants, vs.indices.contains(currentVariant) {
            variantHint = vs[currentVariant].playerType
        }
        let candidates: [(PlayerTypeHint?, String)] = [
            (variantHint, "variant"), (resolved?.playerType, "resolve"),
            (episode.playerType, "episode"), (source.playerType, "source"),
            (detail.playerType, "detail"), (sourceItem?.playerType, "item"),
        ]
        for (hint, basis) in candidates {
            if let hint, hint != .auto { return (hint, basis) }
        }
        return nil
    }
    // playerType 落地单源判定（监工 F6）：applyResolved 与切档共用。
    // system→系统播放器、app→软件解码（Aether）；手动粘性/显性手动
    // 不被声明覆盖，分离音轨 system 声明被宿主守卫覆盖，app 不压
    // 模块特钉 FS/重封装，声明内核卡顿坏过跳替代路；杜比/HDR/怪流
    // 分支守卫在 useFS/useRemux 层不变。依据全记日志。
    private func applyDeclaredPlayerType() {
        guard let declared = declaredPlayerType else {
            // 无声明回落（退修片4二轮）：上一档/上集声明钉的内核
            // 不残留到无声明档，回默认起始（手动/粘性不动）
            if playerTypeKernelApplied, !userManuallyChoseKernel,
               !explicitManualSelection {
                let d = UserDefaults.standard.string(
                    forKey: "settings.defaultKernel") ?? "auto"
                // 自动粘性 AV/重封装切档不回潮（全量自查2）：同
                // applyResolved/Views2 口径，降档成功记的自动
                // 粘性不绕默认 Aether，落 else 默认起始；手动
                // 粘性与设置默认照旧尊重，失败会话内再降档
                if !isLiveStream,
                   let pref = KernelStickiness.preferred(line: stickyLine),
                   pref.manual || (pref.kernel != "avplayer" && pref.kernel != "remux") {
                    kernel = pref.kernel
                    kernelManuallySet = pref.manual
                } else {
                    kernel = d == "auto" ? "aether" : d
                    kernelManuallySet = false
                }
                NSLog("[PlayerType] declared=none fallback kernel=%@", kernel)
            }
            playerTypeKernelApplied = false
            return
        }
        // 默认 Aether（2026-12-22 用户令）：playerType=system 只作
        // 提示不钉 AV 起始，AV 只作失败回退/显性手动/设置默认；
        // 旧版 system 钉 AV、AV 失败又罢工，别的内核能播也不换
        let target = "aether"
        if userManuallyChoseKernel || explicitManualSelection {
            NSLog("[PlayerType] declared=%@ basis=%@ overriddenBy=manual kernel=%@",
                  declared.hint.rawValue, declared.basis, kernel)
        } else if declared.hint == .system, hasSeparateAudio {
            NSLog("[PlayerType] declared=system basis=%@ overriddenBy=separateAudio kernel=%@",
                  declared.basis, kernel)
        } else if declared.hint == .app,
                  kernel == "fsplayer" || kernel == "remux" {
            NSLog("[PlayerType] declared=app basis=%@ kernel=%@ (software pin kept)",
                  declared.basis, kernel)
        } else {
            kernel = target
            kernelManuallySet = false
            playerTypeKernelApplied = true
            if let pref = StallMemory.preferredKernel(
                line: stallLine, selected: kernel, avoiding: stallAvoiding) {
                NSLog("[PlayerType] declared=%@ basis=%@ overriddenBy=stallMemory kernel=%@",
                      declared.hint.rawValue, declared.basis, pref)
                kernel = pref
            } else {
                NSLog("[PlayerType] declared=%@ basis=%@ kernel=%@",
                      declared.hint.rawValue, declared.basis, kernel)
            }
        }
    }
    // continuousPlay 声明单源（监工 F5）：资源返回 > 详情 >
    // WidgetMetadata 顶层声明（RexContract 契约结构，默认 false
    // 即 Rex 口径不连播）；无契约的 Hamo 模块未声明回 nil，
    // 维持现行连播。basis 随行供日志对账。
    private var declaredContinuousPlay: (value: Bool, basis: String)? {
        if let v = resolved?.continuousPlay { return (v, "resolve") }
        if let v = detail.continuousPlay { return (v, "detail") }
        let widget = widgetContinuousPlayCache
            ?? RexContract.contract(for: module)?.continuousPlay
        if let widget { return (widget, "widgetMetadata") }
        return nil
    }
    private var continuousPlayDeclaredFalse: Bool {
        declaredContinuousPlay?.value == false
    }
    // 分离音轨清洗单源：只认 http/https 直链，垃圾/相对串视为
    // 无音轨（旧版 audio 非 nil 即强制重封装，audioURL 却 nil，
    // 无声合流假出口）；路由/文案/回退全认 hasSeparateAudio
    private var effectiveAudioURL: URL? {
        resolved?.audio.flatMap { Self.playURL($0.url) }
    }
    private var hasSeparateAudio: Bool { effectiveAudioURL != nil }
    // 外挂字幕全集单源：resolve（含 externalSubtitles 归一）+ 详情/条目
    // externalSubtitles + loadSubtitle 入口，按清洗后 url 去重
    private var effectiveSubtitles: [ResolveResult.Subtitle] {
        var seen = Set<String>()
        var out: [ResolveResult.Subtitle] = []
        let detailSubs = (detail.externalSubtitles ?? [])
            + (sourceItem?.externalSubtitles ?? [])
        let converted = detailSubs.map {
            ResolveResult.Subtitle(label: $0.title, url: $0.url,
                                   headers: $0.headers, lang: $0.lang)
        }
        for sub in (resolved?.subtitles ?? []) + converted + moduleSubtitles {
            // 字幕 URL 清洗：trim 后只认 http/https 直链并以清洗后
            // 串去重/下传（旧版相对串/带空白串直进内核加载必挂）
            guard let cleaned = Self.playURL(sub.url)?.absoluteString,
                  seen.insert(cleaned).inserted else { continue }
            out.append(ResolveResult.Subtitle(
                label: sub.label, url: cleaned,
                headers: sub.headers, lang: sub.lang))
        }
        return out
    }
    // 外挂字幕分支覆盖（监工 F4）：FS/Aether 分支已消费
    // effectiveSubtitles；AV（MerlinPlayerView）/重封装
    // （RemuxPlayerView）视图无字幕参数（不在本片可改文件内），
    // 落这两分支时明示丢弃不静默，提示切 FS/Aether。判定与
    // fullscreenPlayerContent 分支顺序同口径。
    private var subtitleDroppedNotice: String? {
        guard currentURL != nil, !probePending,
              !effectiveSubtitles.isEmpty else { return nil }
        // 认 actualKernel 单源（与分支序同口径，含直播 FLV
        // 分离音轨进 FS/Aether 例外，旧拼布尔会误报丢弃）
        if actualKernel == "fsplayer" || actualKernel == "aether" {
            return nil
        }
        return "外挂字幕在当前内核不支持，已忽略（切 FS/Aether 可用）"
    }
    // 自动路由资格：选了「自动」，或没手动切、模块没钉内核且默认 Aether 时预探怪流
    private var formatName: String {
        // 只认线路/集名/档位里的格式标记：剧名含 HDR/杜比字样是片名
        // 不是格式，旧版拼 detail.title 会误路由（HDR 名称缺口）
        source.name + " " + episode.name + " "
            + ((resolved?.variants?.indices.contains(currentVariant) ?? false)
               ? resolved!.variants![currentVariant].label : "")
    }
    private var autoRouteEligible: Bool {
        // 怪流搭车资格（同 Views2）：手动粘性/本集显性手动挡怪流直达 FS；
        // 身份路由与身份预探不看此资格（hdrRoutedFS/probe task 独立判定），
        // 预探不被此资格关死。自动粘性/卡顿记忆/自动降档不挡。
        !userManuallyChoseKernel && !explicitManualSelection
            && KernelStickiness.preferred(line: stickyLine)?.manual != true
    }
    // 预探判定怪流（HEVC-in-TS/伪装分片）直达 FS，不再绕重封装；FS 失败自动降重封装
    // HDR10 名称标记直达 FS 正规转 SDR（杜比不进 FS、设置关不路由、
    // 分离音轨/直播/手动与粘性由 autoRouteEligible+useRemux 守卫）
    // HDR 身份单一真源与 Views2 同口径：名称/流内预探合并，杜比压 HDR。
    // App 路旧版各拼名称/autoFS 布尔，probeHDR 未接路由、粘性关死预探，
    // 流内杜比/HDR 被跨集粘性送错内核（监工 06:49 FAIL）。
    private var explicitManualSelection: Bool {
        manualKernelChosenURL != nil
            && manualKernelChosenURL == currentURL?.absoluteString
    }
    private var hdrIdentity: QualityBucket.HDRContentIdentity {
        QualityBucket.resolveHDRIdentity(
            name: formatName, serverDolby: false, serverHDR: false,
            probeDolby: probeDolbyURL == currentURL?.absoluteString,
            probeHDR: probeHDRURL == currentURL?.absoluteString,
            nameRefuted: hdrNameRefutedURL == currentURL?.absoluteString)
    }
    private var isDolbyContent: Bool { hdrIdentity == .dolbyVision }
    private var isHDR10Content: Bool { !isLiveStream && hdrIdentity == .hdr10 } // 同 Views2：直播 HDR 不走转 SDR 路由/回退口径，杜比守卫含直播
    private var hdrRoutedFS: Bool {
        // HDR10 身份（名称或流内实锤）压跨集粘性/模块钉/卡顿记忆；
        // 本集显性手动选仍尊重。分离音轨合流例外见 useRemux。
        !isLiveStream && !hasSeparateAudio
            && !explicitManualSelection
            && hdrToSDRSetting
            && isHDR10Content
            && fsFailedURL != currentURL?.absoluteString
    }
    private var probeRoutedFS: Bool {
        // HDR 原样不被 probe 绕过（退修片4二轮）：怪流预探搭车 FS
        // 不得压 HDR 原样回 Aether（旧版 HDR+怪流被 probe 送 FS，
        // 设置原样失效）；杜比同理已挡
        autoRouteEligible && !isDolbyContent && !isLiveStream
            && !(isHDR10Content && !hdrToSDRSetting)
            && autoFSURL != nil && autoFSURL == currentURL?.absoluteString
            && fsFailedURL != currentURL?.absoluteString
    }
    private var dolbyRoutedAether: Bool {
        // 杜比守卫压粘性/模块钉/卡顿选的 FS·重封装·AV（FS 免费版
        // P5 绿紫屏）；本集显性手动选尊重；Aether 本 URL 已自动
        // 失败过才落 AV 终点防环（旧版 kernel != avplayer 把粘性/
        // 模块钉/默认 AV 一并当终点，杜比粘 AV 永不回 Aether）；
        // 直播杜比同守卫。分离音轨强制重封装为例外（有声优先）。
        !hasSeparateAudio
            && !explicitManualSelection
            && aetherFailedURL != currentURL?.absoluteString
            && isDolbyContent
    }
    private var hdrOriginalRoutedAether: Bool {
        // HDR10 设置原样全回 Aether（同 Views2 effectiveStartKernel
        // 身份压粘性）：旧版 useFS 只挡 FS 进口，粘性/模块钉/卡顿
        // 选的 FS 落 AV、选的重封装照进重封装，原样没回 Aether。
        // 本集显性手动尊重；怪流 probeRoutedFS 的 FS 直出在分支
        // 顺序上先于 Aether（容器救场例外）；Aether 已失败落 AV。
        !hasSeparateAudio
            && !explicitManualSelection
            && aetherFailedURL != currentURL?.absoluteString
            && isHDR10Content && !hdrToSDRSetting
    }
    // 卡顿记忆身份禁区（两处调用同源）：杜比/HDR原样禁 FS·重封装
    // （旧版 HDR 原样 avoiding 为空，Aether 坏过就被选进 FS 死路，
    // useFS 再挡回落 AV）；HDR 转 SDR 只许 FS
    private var stallAvoiding: Set<String> {
        // 不认 hdrOriginalRoutedAether：onAppear/applyResolved 时
        // currentURL 为 nil，路由标志的失败位比较恒假、禁区会失效
        if isDolbyContent || (isHDR10Content && !hdrToSDRSetting) {
            return ["fsplayer", "remux"]
        }
        if isHDR10Content && hdrToSDRSetting {
            return ["aether", "avplayer", "remux"]
        }
        return []
    }
    // 直播 FLV/RTMP 判定（半糖连接中 App 镜像，共享单源
    // LiveFLVRoute，同 Views2 liveFLV）：起始/失败去向/首帧看门狗
    // 全认此口径，自动链只许 FS<->Aether，永不 AV/重封装。
    private var liveFLV: Bool {
        LiveFLVRoute.isLiveFLV(isLive: isLiveStream,
                               url: currentURL?.absoluteString ?? "")
    }
    // 当前实际在播内核（直播看门狗记账，与 fullscreen 分支序同
    // 口径：重封装 > FS > Aether 分支 > AV；分离音轨直播 FLV
    // 例外进 FS/Aether 无声有画面，不落不认 FLV 的 AV 死路）
    private var actualKernel: String {
        if useRemux { return "remux" }
        if useFS { return "fsplayer" }
        if (dolbyRoutedAether || hdrOriginalRoutedAether
            || liveRemuxBlocked || kernel == "aether" || kernel == "auto")
            && (!hasSeparateAudio || liveFLV) { return "aether" }
        return "avplayer"
    }
    // 直播 FLV 宿主首帧看门狗触发（同 Views2）：12 秒无首帧实锤
    // 即记坏当前内核换另一路，双坏落错误页明示重试；不等内层
    // 30 秒看门狗（录屏连接中），也不落 AV/重封装。显性手动与
    // 杜比身份不抢（杜比回 Aether/AV 终点既有口径不变）。
    private func liveFLVFirstFrameTimeout(kernelAtStart: String,
                                          urlAtStart: String) {
        guard liveFLV, !explicitManualSelection, !isDolbyContent,
              error == nil, currentURL?.absoluteString == urlAtStart,
              actualKernel == kernelAtStart,
              liveFrameURL != urlAtStart,
              kernelAtStart == "fsplayer" || kernelAtStart == "aether"
        else { return }
        NSLog("[LiveFLV] first-frame timeout %.0fs kernel=%@ -> switch",
              LiveFLVRoute.firstFrameTimeout, kernelAtStart)
        if kernelAtStart == "fsplayer" { fsFailedURL = urlAtStart }
        else { aetherFailedURL = urlAtStart }
        StallMemory.record(line: stallLine, badKernel: kernelAtStart)
        KernelStickiness.recordBad(line: stickyLine, kernel: kernelAtStart)
        manualKernelChosenURL = nil; userManuallyChoseKernel = false
        kernelManuallySet = true
        resetSuccessTracking()
        if let dest = LiveFLVRoute.afterFailure(
            from: kernelAtStart, isLive: isLiveStream, url: urlAtStart,
            fsFailed: fsFailedURL == urlAtStart,
            aetherFailed: aetherFailedURL == urlAtStart) {
            kernel = dest
        } else {
            error = "直播连接失败，FSPlayer 与 Aether 均无首帧，房间可能已下线或网络不通"
            currentURL = nil
        }
    }
    private var useFS: Bool {
        // 同 Views2：杜比永不自动进 FS、FS 已失败本 URL 不再自动进，
        // 均只让本集显性手动（旧版 !isDolbyContent 在显性手动外层，
        // 手动选 FS 杜比落 AV、allowDolbyVision 成死接线）。
        // HDR10 设置原样时粘性/模块钉/卡顿选的 FS 不进（原样回 Aether，
        // 怪流搭车 probeRoutedFS 的 FS 直出除外，同 Views2 autoFS 口径）。
        // 直播 FLV 自动链 FS 优先（半糖连接中 App 镜像）：kernel
        // 残留 aether/avplayer/remux 自动值也不落 AV/重封装死路，
        // 只让本集显性手动与杜比（外层守卫）；FS 已失败本 URL 后
        // 外层挡回、落 Aether 分支不抢回成环。分离音轨直播 FLV
        // 同例外：FS 无声有画面，AV 不认 FLV 是死路。
        (!hasSeparateAudio || liveFLV)
            && (explicitManualSelection
                || (!isDolbyContent && fsFailedURL != currentURL?.absoluteString))
            && (explicitManualSelection
                ? kernel == "fsplayer"
                : hdrRoutedFS || probeRoutedFS || liveFLV
                    || (kernel == "fsplayer"
                        && !(isHDR10Content && !hdrToSDRSetting)))
    }
    // 直播 FLV/RTMP 不进重封装（半糖录屏）：粘性/卡顿/降档选的
    // remux 被挡时落 Aether 分支，不落 AV 假出口
    private var liveRemuxBlocked: Bool {
        LiveClassifier.remuxBlockedForLive(
            isLive: isLiveStream, url: currentURL?.absoluteString ?? "",
            explicitManual: explicitManualSelection)
    }
    private var useRemux: Bool {
        // 预探识别怪流直达 FS 压自动重封装（分支序 useRemux 在
        // useFS 前，旧版粘性/卡顿选的重封装把识别结果吞掉）；
        // 显性手动/分离音轨不压
        if probeRoutedFS && !hasSeparateAudio { return false }
        if liveRemuxBlocked { return false }
        if remuxFailedURL != nil && remuxFailedURL == currentURL?.absoluteString { return false }
        // 分离音轨只能重封装合流（身份例外：有声优先）；直播分离音轨不进。
        if !isLiveStream && hasSeparateAudio && kernel != "avplayer" { return true }
        // 粘性/模块钉/卡顿选的重封装不抢杜比/HDR 身份路由（含
        // HDR 原样回 Aether）；显性手动尊重
        if explicitManualSelection { return kernel == "remux" }
        return kernel == "remux" && !isDolbyContent && !hdrRoutedFS
            && !hdrOriginalRoutedAether
    }
    private var probePending: Bool {
        // 身份未知挡起播（全内核）：旧版只挡 autoRouteEligible+aether/auto，
        // 粘 FS/重封装时流内杜比先播后纠。显性手动/直播/分离音轨不挡。
        !isLiveStream && !hasSeparateAudio && !explicitManualSelection
            && hdrIdentity == .unknown
            && currentURL != nil && probeDoneURL != currentURL?.absoluteString
            // 先起播同 Views2：Aether/auto 起始不等探测，身份
            // 回来再切；FS/重封装/AV 起始才挡（杜比防错进）
            && ["fsplayer", "remux", "avplayer"].contains(kernel)
    }
    private var isLiveStream: Bool {
        // 直播判定单一口径 LiveClassifier（集数不参与）：预探清单实锤 >
        // 显式 isLive（resolve>detail>item，含 false）> type 形态 >
        // 时长/ENDLIST 点播实锤（.flv/m3u8 点播纠回，压名称兜底）>
        // 流形态（rtmp/rtsp/.flv，m3u8 须 duration<=0 哨兵，裸 m3u8
        // 交预探 ENDLIST 不猜）> 名称段级兜底。旧版 type 只认
        // live/含直播（livetv 等漏判）、type=vod/duration>0 后仍落
        // 名称判据（点播误判直播）、detail/item 自报被丢弃、线路名
        // hasPrefix 直播把「直播回放线路」误判，均在此收口。
        let cur = currentURL?.absoluteString
        // 1.2.4 红果误判直播锁定：显式 isLive=false/type=vod/
        // duration>0 点播实锤压无 ENDLIST 探针（EVENT 清单点播
        // 完整清单也无 ENDLIST）；显式 true 仍直播。
        if let v = resolved?.isLive ?? detail.isLive ?? sourceItem?.isLive {
            return v
        }
        if LiveClassifier.typeIndicatesLive(
            resolved?.type ?? detail.type ?? sourceItem?.type) == false {
            return false
        }
        if let d = resolved?.duration, d > 0 { return false }
        if detectedLiveURL != nil && detectedLiveURL == cur { return true }
        // ENDLIST 点播实锤压 type 形态：resolve 解码会把 m3u8+
        // duration<=0 哨兵折成 type=live，旧序 type 在纠回之前，
        // 清单实锤点播仍被合成 type 钉死直播（藏进度/选集/倍速）。
        // 显式 isLive 仍在纠回之上（模块明报直播不被清单推翻）
        if detectedVODURL != nil && detectedVODURL == cur { return false }
        let type = resolved?.type ?? detail.type ?? sourceItem?.type
        if let v = LiveClassifier.typeIndicatesLive(type) { return v }
        if let d = resolved?.duration, d > 0 { return false }
        let streamURL = cur ?? resolved?.url ?? ""
        if LiveClassifier.urlIndicatesLive(streamURL, duration: resolved?.duration) {
            return true
        }
        if LiveClassifier.nameIndicatesLive(detail.status)
            || (detail.genres ?? []).contains(where: { LiveClassifier.nameIndicatesLive($0) })
            || LiveClassifier.nameIndicatesLive(detail.title)
            || LiveClassifier.nameIndicatesLive(episode.name) {
            return true
        }
        let src = source.name.trimmingCharacters(in: .whitespaces)
        return LiveClassifier.nameIndicatesLive(src)
            || (src.hasPrefix("直播") && !LiveClassifier.isReplayText(src))
    }
    private var aetherStartAt: Double {
        guard !isLiveStream else { return 0 }
        let defaults = UserDefaults.standard
        let saved = (defaults.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true)
            ? Double((defaults.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:])[progressKey] ?? 0) : 0
        // 只按本剧标记跳片头，不用全局默认秒数（用户定版）；续播位置更靠后时以续播为准
        let autoSkip = defaults.object(forKey: "settings.autoSkip") as? Bool ?? true
        let stored = autoSkip ? max(saved, Double(defaults.integer(forKey: "skipIntro." + detail.title))) : saved
        // 四内核续播统一单源：落盘进度与本集会话位取靠后者，
        // 切档/切内核/重试不回退到旧落盘位（退修片4二轮）；
        // FS/Aether startAt、重封装 startAt、AV resumeAt
        // （aetherTime 会话位+内层落盘兜底）同认此口径
        let session = sessionResumeKey == progressKey ? sessionResumeAt : 0
        return max(stored, session)
    }

    var body: some View { AnyView(playerPageContent) }
    private var playerPageContent: AnyView { AnyView(
        playerBaseContent
        // 退出期底页（选集层）不露面：淡出只见黑底，退页同事务
        // 完成，不与详情层叠残影；手动继续播入口（非自动全屏）
        // 退出后恢复底页
        .opacity(exitingPlayer && didAutoFullscreen ? 0 : 1)
        .navigationTitle(episode.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        // overlay 替代 cover 后导航栏不再被呈现层遮住：全屏时显式藏
        .toolbar(showFullscreen ? .hidden : .visible, for: .navigationBar)
        .toolbarBackground(Theme.bg, for: .navigationBar)
        .task {
            widgetContinuousPlayCache = .some(
                RexContract.contract(for: module)?.continuousPlay)
            recordHistory()
            await resolve()
        }
        .onAppear {
            // 卡顿记忆：只在原本选定内核（设置默认）坏过时才换替代路；
            // 不置 kernelManuallySet 伪装手动——resolve 的模块钉/粘性
            // 仍可覆盖，钉的内核若也坏过由 applyResolved 再跳过。
            if !kernelManuallySet,
               let pref = StallMemory.preferredKernel(line: stallLine, selected: kernel,
                   avoiding: stallAvoiding) {
                kernel = pref
            }
            if !didAutoFullscreen {
                didAutoFullscreen = true
                // 进全屏黑底无动画挂载（半糖录屏斜转）：挂载与方向
                // 请求同帧+布局动画把竖屏尺寸斜拉横屏；方向请求
                // 在 PlayerOrientationModifier 延后一帧
                var tx = Transaction(); tx.disablesAnimations = true
                withTransaction(tx) { showFullscreen = true }
            }
        }
        .onChange(of: showFullscreen) { shown in
            if shown { exitFade = false }
            // 退出全屏直接回详情，不落回海报选集页；退页取消预加载/时长探测
            if !shown && didAutoFullscreen {
                // 退页由 closeFullscreen 动画完成回调统一
                // dismiss，这里同帧 dismiss 会截断退出动画
                cancelPreload()
            }
        }
        .onDisappear { cancelPreload() }
        // 退出 transition 挂条件 ZStack 本体：旧版挂内层
        // fullscreenPlayerContent，ZStack 整层移除时内层
        // transition 不跑，退出动画假接线
        .overlay {
            if showFullscreen {
                ZStack {
                    Color.black.ignoresSafeArea()
                    fullscreenPlayerContent
                        .opacity(exitFade ? 0 : 1)
                        .allowsHitTesting(!exitingPlayer)
                    // overlay 整层常挂（监工 F2）：探测/解析/退出期
                    // 只撤锁钮+边缘条（interactive=false，录屏实锤：
                    // 黑屏探测页左侧锁钮悬空、无播放可锁），其内
                    // 系统音量桥不撤，实体音量键不触发灵动岛 HUD；
                    // 旧版整 overlay 门控，桥随锁钮一并被撤
                    PlayerLockOverlay(
                        interactive: currentURL != nil && !probePending
                            && !loading && !exitingPlayer
                            && startedPlayingURL == currentURL?.absoluteString)
                        .opacity(exitFade ? 0 : 1)
                }
                // 弹幕面板开合信号给宿主 PlayerLockOverlay：面板开时
                // 边缘条/锁定钮撤下不压面板（旧版 App 路未发信号，
                // 锁定钮/音量条压在面板上）。独立 source="danmaku-app"，
                // 不与 Views2 宿主 source="danmaku" 共用——Extras 按
                // 来源集 insert/remove，共用会互相覆盖（两宿主同在
                // 导航栈时一处关面板误清另一处）。onAppear 补发当前
                // 态：面板开着退出全屏再进，overlay 重挂、onChange
                // 不触发，不补发锁定层不知面板开着仍压面板。
                .onAppear {
                    PlayerPanelSignal.post(source: "danmaku-app", open: showDanmakuPanel)
                }
                .onChange(of: showDanmakuPanel) { open in
                    PlayerPanelSignal.post(source: "danmaku-app", open: open)
                }
                .onDisappear {
                    PlayerPanelSignal.post(source: "danmaku-app", open: false)
                }
                .background(Color.black.ignoresSafeArea())
                .ignoresSafeArea()
                // 退出无缩放转场（斜转拉伸实锤）：淡出由 exitFade
                // 在层内完成，移除本身无动画
                .transition(.identity)
            }
        }
    ) }

    @ViewBuilder private var playerBaseContent: some View {
        ZStack {
            // 解析/失败态整页黑底：旧版上半16:9黑、下半白页半屏黑白实锤
            ((loading || error != nil) && currentURL == nil ? Color.black : Theme.bg)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                // 不再放内嵌播放器：旧版退出全屏落回内嵌自动出声。播放只在全屏层，
                // 这里是选集页，点播放重新进全屏。
                if currentURL != nil && !showFullscreen {
                    ZStack {
                        Color.black.aspectRatio(16 / 9, contentMode: .fit)
                            .overlay { PosterImage(urlString: detail.poster ?? sourceItem?.poster,
                                                   module: module,
                                                   baseURL: PosterURLResolver.moduleBase(
                                                       module, itemTypes: [detail.type, sourceItem?.type]),
                                                   headers: detail.customHeaders
                                                       ?? sourceItem?.customHeaders).opacity(0.55) }
                            .clipped()

                        Button {
                            var tx = Transaction(); tx.disablesAnimations = true
                            withTransaction(tx) { showFullscreen = true }
                        } label: {
                            Label("继续播放", systemImage: "play.fill")
                                .font(.headline)
                                .padding(.horizontal, 28).padding(.vertical, 14)
                                .background(.ultraThinMaterial, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                } else {
                    ZStack {
                        Color.black
                        if loading {
                            VStack(spacing: 12) {
                                ProgressView().tint(.white).controlSize(.large)
                                Text("正在找播放地址…").font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        }
                        else if let error {
                            VStack(spacing: 10) {
                                Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                                Text(HostErrorText.human(error, action: "播放解析"))
                                    .font(.footnote)
                                    .foregroundStyle(.white.opacity(0.8))
                                    .multilineTextAlignment(.center).padding(.horizontal)
                                Text(HostErrorText.diagnostic(error, moduleName: module.name, moduleVersion: module.version))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.white.opacity(0.65))
                                    .multilineTextAlignment(.center).padding(.horizontal)
                                Button("重试") { Task { await resolve() } }
                            }
                        }
                    }
                    .aspectRatio(16 / 9, contentMode: .fit)

                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(detail.title).font(.headline)
                        Text("\(source.name) · \(episode.name)")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if let variants = resolved?.variants, variants.count > 1 {
                            Text("线路").font(.subheadline.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(Array(variants.enumerated()), id: \.offset) { idx, v in
                                        Button(v.label) {
                                            // 与全屏切档同一单源入口（头/playerType/守卫）
                                            selectEffectiveVariant(idx)
                                        }
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(currentURL?.absoluteString == v.url
                                                    ? AnyShapeStyle(Theme.accent)
                                                    : AnyShapeStyle(Theme.accentSoft), in: Capsule())
                                        .overlay(Capsule().stroke(currentURL?.absoluteString == v.url ? Color.clear : Theme.chipBorder, lineWidth: 1))
                                        .foregroundStyle(currentURL?.absoluteString == v.url ? .white : .primary)
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                }
                            }
                        }
                        Text("选集").font(.subheadline.bold())
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                            ForEach(Array(source.episodes.enumerated()),
                                    id: \.offset) { idx, ep in
                                Button(ep.name) {
                                    switchEpisode(to: idx)
                                }
                                .font(.subheadline)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(idx == episodeIndex
                                            ? AnyShapeStyle(Theme.accent)
                                             : AnyShapeStyle(Theme.card),
                                            in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                .foregroundStyle(idx == episodeIndex ? .white : .primary)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    @ViewBuilder private var fullscreenPlayerContent: some View {
            ZStack {
                Color.black.ignoresSafeArea()
                if let url = currentURL {
                    if probePending {
                        PlayerLoadingView(title: "\(detail.title) · \(episode.name)",
                                          stage: "探测流形态…",
                                          poster: detail.poster ?? sourceItem?.poster,
                                          posterModule: module,
                                          posterBaseURL: PosterURLResolver.moduleBase(
                                              module, itemTypes: [detail.type, sourceItem?.type]),
                                          timeout: 5,
                                          onCancel: { closeFullscreen() },
                                          onRetry: { probeDoneURL = nil; probeGeneration += 1 },
                                          extraActionLabel: "跳过探测直接播",
                                          onExtraAction: { probeDoneURL = url.absoluteString })
                    } else if useRemux {
                        RemuxPlayerView(url: url, headers: currentHeaders,
                                        startAt: aetherStartAt,
                                        audioURL: effectiveAudioURL,
                                        audioHeaders: resolved?.audio?.headers ?? [:],
                                        title: "\(detail.title) · \(episode.name)",
                                        danmakuInfoText: danmakuInfoText,
                                        onOpenDanmakuPanel: { showDanmakuPanel = true },
                                        danmakuLayer: danmakuLayer,
                                        onTime: { aetherTime = $0; notePlaybackTime(actualKernel: "remux", time: $0, urlString: url.absoluteString) },
                                        onPlayingChange: { if $0 { OrientationResolver.reassertOnFirstFrame() }; danmakuPlaying = $0 },
                                        onRateChange: { playbackRate = $0 },
                                        autoRouted: fsFailedURL == url.absoluteString, isLive: isLiveStream,
                                        fallbackLabel: hasSeparateAudio
                                            ? "无声播放（分离音轨未合流）" : "切 Aether 播放",
                                        onClose: { closeFullscreen() },
                                        onKernelChange: { k in
                                            manualKernelChosen(k)
                                            StallMemory.clear(line: stallLine, ifBadKernel: k)
                                            if k == "remux" { remuxFailedURL = nil }
                                            kernel = k
                                        },
                                        onFallback: {
                                        guard autoSwitchAllowed(url: url, from: "remux") else { NSLog("[Kernel] auto-switch blocked pos=%.1f url=%@", aetherTime, url.absoluteString); return }
                                            // 记失败状态位压过分离音轨强制重封装；分离音轨降 AV 无声
                                            // （显性 notice），其余降 Aether。不记位会停 spinner 假出口
                                            remuxFailedURL = url.absoluteString
                                            manualKernelChosenURL = nil; userManuallyChoseKernel = false // 自动降档不冒充显性手动，身份路由恢复
                                            KernelStickiness.recordBad(line: stickyLine, kernel: "remux")
                                            liveFrameURL = nil
                                            resetSuccessTracking()
                                            StallMemory.record(line: stallLine, badKernel: "remux")
                                            kernelManuallySet = true
                                            // 直播 FLV（显性手动重封装失败）：自动降档
                                            // 只去 FS/Aether 未失败路，双坏错误页，
                                            // 永不落不认 FLV 的 AV（半糖 App 镜像）
                                            if liveFLV && !isDolbyContent {
                                                if let dest = LiveFLVRoute.afterFailure(
                                                    from: "remux", isLive: isLiveStream,
                                                    url: url.absoluteString,
                                                    fsFailed: fsFailedURL == url.absoluteString,
                                                    aetherFailed: aetherFailedURL == url.absoluteString) {
                                                    kernel = dest
                                                } else {
                                                    error = "直播连接失败，FSPlayer 与 Aether 均无首帧，房间可能已下线或网络不通"
                                                    currentURL = nil
                                                }
                                            } else {
                                                // 自动链 Aether→FS→重封装→AV：FS 已失败过不再回 Aether 互踢
                                                kernel = hasSeparateAudio ? "avplayer"
                                                    : hdrRoutedFS ? "fsplayer"
                                                    : (fsFailedURL == url.absoluteString && !isDolbyContent && !isHDR10Content
                                                       ? "avplayer" : "aether")
                                            }
                                        },
                                        onExpiredLink: {
                                            // 过期重取同集封顶 1 次（半糖录屏循环）：
                                            // 第二次直接错误页人话，不再探测-重取
                                            guard LiveClassifier.expiredRefetchAllowed(
                                                count: expiredRefetchCount) else {
                                                error = "直播源拒绝访问，房间可能已下线"
                                                currentURL = nil
                                                return
                                            }
                                            expiredRefetchCount += 1
                                            Task { await resolve(expiredRefetch: true) }
                                        },
                                        progressKey: progressKey,
                                        episodeNames: isLiveStream ? [] : source.episodes.map { $0.name },
                                        currentEpisode: episodeIndex,
                                        onSelectEpisode: { idx in
                                            switchEpisode(to: idx)
                                        },
                                        variantLabels: effectiveVariantLabels,
                                        currentVariant: currentVariant,
                                        onSelectVariant: effectiveVariantURLs.count > 1 ? { idx in selectEffectiveVariant(idx) } : nil,
                                        onNext: manualNextAction,
                                        autoNextEnabled: !continuousPlayDeclaredFalse,
                                        skipOutro: (isLiveStream || continuousPlayDeclaredFalse) ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)))
                            .ignoresSafeArea()
                            .id("remux" + url.absoluteString + "\(episodeIndex)|" + episode.id + "|\(liveRetryGeneration)")
                    } else if useFS {
                        makeFSPlayerTrialView(
                            url: url, headers: currentHeaders,
                            onClose: { closeFullscreen() },
                            onFullscreen: { OrientationResolver.toggleFullscreen() },
                            title: "\(detail.title) · \(episode.name)",
                            episodeNames: isLiveStream ? [] : source.episodes.map { $0.name },
                            currentEpisode: episodeIndex,
                            onSelectEpisode: { idx in
                                switchEpisode(to: idx)
                            },
                            variantLabels: effectiveVariantLabels,
                            currentVariant: currentVariant,
                            onSelectVariant: effectiveVariantURLs.count > 1 ? { idx in selectEffectiveVariant(idx) } : nil,
                            onNext: manualNextAction,
                                        autoNextEnabled: !continuousPlayDeclaredFalse,
                            isLive: isLiveStream, currentKernel: "fsplayer",
                            danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                            onToggleDanmaku: { danmaku.isOn = $0 },
                            onOpenDanmakuPanel: { showDanmakuPanel = true },
                            danmakuLayer: danmakuLayer,
                            externalSubtitles: effectiveSubtitles.compactMap { sub in
                                URL(string: sub.url).map {
                                    FSExternalSubtitle(
                                        url: $0,
                                        label: LiveClassifier.firstNonEmpty(
                                            [sub.label, sub.lang]),
                                        headers: sub.headers)
                                }
                            },
                            onKernel: { k in
                                manualKernelChosen(k)
                                StallMemory.clear(line: stallLine, ifBadKernel: k)
                                if k == "remux" { remuxFailedURL = nil }
                                if k == "fsplayer" { fsFailedURL = nil }
                                kernel = k
                            },
                            onTime: { [key = progressKey, live = isLiveStream] t in
                                if abs(t - aetherTime) >= 1 {
                                    aetherTime = t
                                    notePlaybackTime(actualKernel: "fsplayer", time: t, urlString: url.absoluteString)
                                    if !live && t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                                        ProgressStore.save(key: key, seconds: Int(t))
                                    }
                                }
                            },
                            onPlayingChange: { if $0 { OrientationResolver.reassertOnFirstFrame() }; danmakuPlaying = $0 },
                            onRateChange: { playbackRate = $0 },
                            onVideoSize: { size in
                                if size.width > 0 { liveFrameURL = url.absoluteString }
                                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLiveStream)
                            },
                            startAt: aetherStartAt,
                            onMarkIntro: { [show = detail.title] t in
                                UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                            },
                            onMarkOutro: { [show = detail.title] remain in
                                UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                            },
                            onResetSkip: { [show = detail.title] in
                                UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                                UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                            },
                            skipOutro: (isLiveStream || continuousPlayDeclaredFalse) ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)),
                            onFailure: fsFailedURL == url.absoluteString ? nil : { reason in
                            guard autoSwitchAllowed(url: url, from: "fsplayer") else { NSLog("[Kernel] auto-switch blocked pos=%.1f url=%@", aetherTime, url.absoluteString); return }
                                // 先捕获 HDR 身份再写失败位：hdrRoutedFS 含
                                // fsFailedURL 守卫，写完再判恒 false 回不了 Aether
                                if reason.hasPrefix("dolby-vision-in-fs") {
                                    probeDolbyURL = url.absoluteString; probeHDRURL = nil
                                }
                                let wasHDR = isHDR10Content
                                // 直播 FLV：FS 失败只去 Aether，Aether 也
                                // 失败过落错误页（dest=nil），不落 AV/重封装
                                // （旧链落 AV 又被挡回 Aether 不重挂连接中无限）
                                let dest: String? = liveFLV && !isDolbyContent
                                    ? LiveFLVRoute.afterFailure(
                                        from: "fsplayer", isLive: isLiveStream,
                                        url: url.absoluteString, fsFailed: true,
                                        aetherFailed: aetherFailedURL == url.absoluteString)
                                    : (isDolbyContent ? "avplayer"
                                       : (wasHDR || remuxFailedURL == url.absoluteString
                                          || liveRemuxBlocked)
                                           ? "aether" : "remux")
                                fsFailedURL = url.absoluteString
                                manualKernelChosenURL = nil; userManuallyChoseKernel = false
                                KernelStickiness.recordBad(line: stickyLine, kernel: "fsplayer")
                                liveFrameURL = nil
                                resetSuccessTracking()
                                StallMemory.record(line: stallLine, badKernel: "fsplayer")
                                kernelManuallySet = true
                                // HDR 路由进 FS 失败直接回 Aether（退修6），不经重封装再亮/黑一轮
                                NSLog("[HDR] FS fail ep=%@ hdrRouted=%@ reason=%@ -> %@",
                                      episode.id, wasHDR ? "yes" : "no", reason,
                                      dest ?? "error-page")
                                if let dest { kernel = dest } else {
                                    error = "直播连接失败，FSPlayer 与 Aether 均无首帧，房间可能已下线或网络不通"
                                    currentURL = nil
                                }
                            },
                            progressKey: progressKey,
                            allowDolbyVision: explicitManualSelection)
                            .ignoresSafeArea()
                            .id("fsplayer" + url.absoluteString + "\(episodeIndex)|" + episode.id + "|\(liveRetryGeneration)")
                            .onAppear { NativePiPSession.shared.takeover(except: nil) }
                    } else if (dolbyRoutedAether || hdrOriginalRoutedAether || liveRemuxBlocked || kernel == "aether" || kernel == "auto") && (!hasSeparateAudio || liveFLV) {
                        makeAetherTrialView(url: url, headers: currentHeaders,
                                            onClose: { closeFullscreen() },
                                            onFullscreen: { OrientationResolver.toggleFullscreen() },
                                            title: "\(detail.title) · \(episode.name)",
                                            episodeNames: isLiveStream ? [] : source.episodes.map { $0.name },
                                            currentEpisode: episodeIndex,
                                            onSelectEpisode: { idx in
                                                switchEpisode(to: idx)
                                            },
                                            variantLabels: effectiveVariantLabels,
                                            currentVariant: currentVariant,
                                            onSelectVariant: effectiveVariantURLs.count > 1 ? { idx in selectEffectiveVariant(idx) } : nil,
                                            onNext: manualNextAction,
                                        autoNextEnabled: !continuousPlayDeclaredFalse,
                                            isLive: isLiveStream,
                                            // 杜比守卫压粘性 FS 时实际播 Aether，菜单选中态显实际内核
                                            // （显 fsplayer 会误报且点 FS 同值无-op 成假出口）
                                            currentKernel: (dolbyRoutedAether || hdrOriginalRoutedAether) ? "aether" : kernel,
                                            danmakuOn: danmaku.isOn,
                                            danmakuCount: danmaku.items.count,
                                            onToggleDanmaku: { danmaku.isOn = $0 },
                                            onOpenDanmakuPanel: { showDanmakuPanel = true },
                                            danmakuLayer: danmakuLayer,
                                            externalSubtitles: effectiveSubtitles.compactMap { sub in
                                                URL(string: sub.url).map {
                                                    AetherExternalSubtitle(
                                                        url: $0,
                                                        label: LiveClassifier.firstNonEmpty(
                                                            [sub.label, sub.lang]),
                                                        headers: sub.headers)
                                                }
                                            },
                                            onKernel: { k in
                                                manualKernelChosen(k)
                                                // 手动切离 Aether 记坏内核下次跳过；切回清记忆可选回
                                                if k == "remux" || k == "fsplayer" {
                                                    StallMemory.record(line: stallLine, badKernel: "aether")
                                                    if k == "remux" { remuxFailedURL = nil }
                                                    if k == "fsplayer" { fsFailedURL = nil }
                                                } else {
                                                    StallMemory.clear(line: stallLine, ifBadKernel: k)
                                                }
                                                kernel = k
                                            },
                                            onAutoFailure: {
                                        guard autoSwitchAllowed(url: url, from: "aether") else { NSLog("[Kernel] auto-switch blocked pos=%.1f url=%@", aetherTime, url.absoluteString); return }
                                                // 同 Views2 回退认身份：杜比落 AV 不进 FS；HDR 原样落 AV
                                                // 不进 FS 转 SDR；转 SDR 才进 FS，FS 已失败落 AV；
                                                // 其余 FS 失败降重封装、重封装也失败落 AV 防互踢
                                                KernelStickiness.recordBad(line: stickyLine, kernel: "aether")
                                                liveFrameURL = nil
                                                resetSuccessTracking()
                                                StallMemory.record(line: stallLine, badKernel: "aether")
                                                kernelManuallySet = true
                                                aetherFailedURL = url.absoluteString
                                                manualKernelChosenURL = nil; userManuallyChoseKernel = false
                                                // 直播 FLV：Aether 失败只去 FS，FS 也
                                                // 失败过落错误页，绝不落 AV（旧链落
                                                // AV 又被挡回 Aether 不重挂、内层
                                                // fellBack 已置连接中无限，半糖录屏）
                                                if liveFLV && !isDolbyContent {
                                                    if let dest = LiveFLVRoute.afterFailure(
                                                        from: "aether", isLive: isLiveStream,
                                                        url: url.absoluteString,
                                                        fsFailed: fsFailedURL == url.absoluteString,
                                                        aetherFailed: true) {
                                                        kernel = dest
                                                    } else {
                                                        error = "直播连接失败，FSPlayer 与 Aether 均无首帧，房间可能已下线或网络不通"
                                                        currentURL = nil
                                                    }
                                                } else {
                                                    kernel = isDolbyContent ? "avplayer"
                                                        : (isHDR10Content && !QualityBucket.hdrRouteFSEnabled
                                                           ? "avplayer"
                                                           : (fsFailedURL != url.absoluteString ? "fsplayer"
                                                              : (isHDR10Content ? "avplayer"
                                                                 : (remuxFailedURL != url.absoluteString && !liveRemuxBlocked ? "remux" : "avplayer"))))
                                                }
                                            },
                                            // 粘性手动选的 Aether 黑屏不自动切走（同 Views2
                                            // autoRouteEligible 口径）；身份路由进的 Aether
                                            // 例外，黑屏仍走回退链落 AV/FS
                                            autoBlackScreenSwitch: !explicitManualSelection && !isDolbyContent && fsFailedURL != url.absoluteString
                                                && (!userManuallyChoseKernel || hdrOriginalRoutedAether),
                                            onRateChange: { playbackRate = $0 },
                                            onTime: { [key = progressKey, live = isLiveStream] t in
                                                if abs(t - aetherTime) >= 1 {
                                                    aetherTime = t
                                                    notePlaybackTime(actualKernel: "aether", time: t, urlString: url.absoluteString)
                                                    // 直播不记进度；点播按设置节流落盘（key 按值捕获，切集不串写）
                                                    if !live && t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                                                        ProgressStore.save(key: key, seconds: Int(t))
                                                    }
                                                }
                                            },
                                            onPlayingChange: { if $0 { OrientationResolver.reassertOnFirstFrame() }; danmakuPlaying = $0 },
                                            onVideoSize: { size in
                                                if size.width > 0 { liveFrameURL = url.absoluteString }
                                                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLiveStream)
                                            },
                                            startAt: aetherStartAt,
                                            onMarkIntro: { [show = detail.title] t in
                                                UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                                            },
                                            onMarkOutro: { [show = detail.title] remain in
                                                UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                                            },
                                            onResetSkip: { [show = detail.title] in
                                                UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                                                UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                                            },
                                            skipOutro: (isLiveStream || continuousPlayDeclaredFalse) ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)),
                                            progressKey: progressKey)
                            .ignoresSafeArea()
                            .id("aether" + url.absoluteString + kernel + "\(episodeIndex)|" + episode.id + "|\(liveRetryGeneration)")
                            // Aether 页接管：停旧 Native 小窗，防跨内核双播
                            .onAppear { NativePiPSession.shared.takeover(except: nil) }
                    } else {
                    MerlinPlayerView(url: url, headers: currentHeaders,
                                      title: "\(detail.title) · \(episode.name)",
                                      danmakuInfoText: danmakuInfoText,
                                      onOpenDanmakuPanel: { showDanmakuPanel = true },
                                      danmakuLayer: danmakuLayer,
                                      onTime: { aetherTime = $0; notePlaybackTime(actualKernel: "avplayer", time: $0, urlString: url.absoluteString) },
                                        onPlayingChange: { if $0 { OrientationResolver.reassertOnFirstFrame() }; danmakuPlaying = $0 },
                                      onRateChange: { playbackRate = $0 },
                                      kernel: Binding(get: { kernel }, set: {
                                          manualKernelChosen($0)
                                          StallMemory.clear(line: stallLine, ifBadKernel: $0)
                                          if $0 == "remux" { remuxFailedURL = nil }
                                          kernel = $0
                                      }),
                                      progressKey: progressKey,
                                      onPlaybackFailure: {
                                        guard autoSwitchAllowed(url: url, from: "avplayer") else { NSLog("[Kernel] auto-switch blocked pos=%.1f url=%@", aetherTime, url.absoluteString); return }
                                          // AV 直连失败自动降档一次：分离音轨降重封装合流，其余降 Aether
                                          guard nativeFallbackURL != url.absoluteString else { return }
                                          nativeFallbackURL = url.absoluteString
                                          KernelStickiness.recordBad(line: stickyLine, kernel: "avplayer")
                                          liveFrameURL = nil
                                          resetSuccessTracking()
                                          StallMemory.record(line: stallLine, badKernel: "avplayer")
                                          kernelManuallySet = true
                                          manualKernelChosenURL = nil; userManuallyChoseKernel = false
                                          // HDR10 身份 AV 失败进 FS 转 SDR（清显性手动后 hdrRoutedFS
                                          // 才成立，旧版手动 AV 的 HDR 集降 Aether 过亮）；分离音轨
                                          // 降重封装合流（已失败过不重进）；FS/重封装都失败过停
                                          // 错误页手动选，不回 Aether 互踢（同 Views2）。直播不进重封装。
                                          // 直播 FLV（显性手动 AV 失败）：自动降档
                                          // 只去 FS/Aether 未失败路，双坏错误页，
                                          // 不回 AV/重封装死路（半糖 App 镜像）
                                          if liveFLV && !isDolbyContent {
                                              if let dest = LiveFLVRoute.afterFailure(
                                                  from: "avplayer", isLive: isLiveStream,
                                                  url: url.absoluteString,
                                                  fsFailed: fsFailedURL == url.absoluteString,
                                                  aetherFailed: aetherFailedURL == url.absoluteString) {
                                                  NSLog("[Kernel] avplayer failure -> %@ pos=%.1f", dest, aetherTime)
                                                  kernel = dest
                                              } else {
                                                  error = "直播连接失败，FSPlayer 与 Aether 均无首帧，房间可能已下线或网络不通"
                                                  currentURL = nil
                                              }
                                          } else if let dest = KernelFallbackRoute.afterAVFailure(
                                              isLive: isLiveStream,
                                              hasSeparateAudio: hasSeparateAudio,
                                              hdrRoutedFS: hdrRoutedFS,
                                              aetherFailed: aetherFailedURL == url.absoluteString,
                                              fsFailed: fsFailedURL == url.absoluteString,
                                              remuxFailed: remuxFailedURL == url.absoluteString) {
                                              NSLog("[Kernel] avplayer failure -> %@ pos=%.1f", dest, aetherTime)
                                              kernel = dest
                                          }
                                      },
                                      episodeNames: isLiveStream ? [] : source.episodes.map { $0.name },
                                      currentEpisode: episodeIndex,
                                      onSelectEpisode: { idx in
                                          switchEpisode(to: idx)
                                      },
                                      variantLabels: effectiveVariantLabels,
                                      currentVariant: currentVariant,
                                      onSelectVariant: effectiveVariantURLs.count > 1 ? { idx in selectEffectiveVariant(idx) } : nil,
                                      onNext: manualNextAction,
                                        autoNextEnabled: !continuousPlayDeclaredFalse, isLive: isLiveStream,
                                      notice: (hasSeparateAudio && (kernel == "avplayer" || isLiveStream))
                                          ? "分离音轨未合流（无声）· 切重封装可合流" : nil,
                                      // 错误页手动出口与自动降档同路：分离音轨切重封装合流
                                      // （切 Aether 会被强制路由顶回重封装，是假出口），其余切 Aether；
                                      // 手动点击不走 nativeFallbackURL 一次守卫，自动降过也能再选
                                      fallbackLabel: hasSeparateAudio
                                          ? "切重封装合流播放" : "切 Aether 播放",
                                      onErrorFallback: {
                                          manualKernelChosen(hasSeparateAudio ? "remux" : "aether")
                                          StallMemory.clear(line: stallLine, ifBadKernel: hasSeparateAudio ? "remux" : "aether")
                                          if hasSeparateAudio {
                                              remuxFailedURL = nil
                                              kernel = "remux"
                                          } else {
                                              kernel = "aether"
                                          }
                                      },
                                      onCloseHost: { closeFullscreen() }, resumeAt: aetherTime,
                                      skipOutro: (isLiveStream || continuousPlayDeclaredFalse) ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)))
                        .ignoresSafeArea()
                        .id("fs" + url.absoluteString + kernel + "\(episodeIndex)|" + episode.id + "|\(liveRetryGeneration)")
                    }
                } else if let error {
                    VStack(spacing: 16) {
                        Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                        Text(HostErrorText.human(error, action: "播放解析"))
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        Text(HostErrorText.diagnostic(error, moduleName: module.name, moduleVersion: module.version))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.white.opacity(0.65))
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        HStack(spacing: 14) {
                            Button("重试") { Task { await resolve() } }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                            Button("取消") { closeFullscreen() }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                } else {
                    // 解析不等转场：进全屏立即显阶段，>10 秒出诊断+重试（BUG-22）
                    PlayerLoadingView(title: "\(detail.title) · \(episode.name)",
                                      stage: "解析地址…",
                                      poster: detail.poster ?? sourceItem?.poster,
                                      posterModule: module,
                                      posterBaseURL: PosterURLResolver.moduleBase(
                                          module, itemTypes: [detail.type, sourceItem?.type]),
                                      timeout: 6,
                                      onCancel: { closeFullscreen() },
                                      onRetry: { Task { await resolve() } })
                }
                // 字幕落 AV/重封装明示丢弃（监工 F4），不静默
                if let notice = subtitleDroppedNotice {
                    VStack {
                        Text(notice)
                            .font(.caption).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .onAppear {
                                NSLog("[Subtitle] dropped kernel=%@ count=%d",
                                      useRemux ? "remux" : "avplayer",
                                      effectiveSubtitles.count)
                            }
                        Spacer()
                    }
                    .padding(.top, 56)
                    .allowsHitTesting(false)
                }
                // 下一集只留底栏（用户令）：continuousPlay=false 时
                // onNext 传手动通道、autoNextEnabled=false 断自动
                // 连播/跳片尾，不再宿主浮钮压更多面板
                // 弹幕已注入各内核分支内部（画面上、控制/等待下），
                // 宿主只留面板（压弹幕）；锁钮在外层 overlay 更上
                if showDanmakuPanel {
                    DanmakuPanel(controller: danmaku) { showDanmakuPanel = false }
                }
            }
            .animation(Theme.Motion.drawer, value: showDanmakuPanel)
            // 方向宿主层：挂全屏 cover 外层，切集/切内核只换内层视图，
            // 不触发 begin/end，横屏切集不转竖再转回
            .playerOrientation(isLive: isLiveStream)
            .statusBarHidden(true)
            // 直播 FLV 首帧看门狗（半糖连接中 App 镜像）：按
            // URL+内核+重试代次+集序起表，换内核/重取/切集自动
            // 重起；首帧实锤后到期自检放行。显性手动/杜比不抢。
            .task(id: liveFLV && !explicitManualSelection && !isDolbyContent
                  && error == nil
                  ? "\(currentURL?.absoluteString ?? "")|\(actualKernel)|\(liveRetryGeneration)|\(episodeIndex)"
                  : "liveflv-off|\(liveRetryGeneration)") {
                guard liveFLV, !explicitManualSelection, !isDolbyContent,
                      error == nil, let urlAtStart = currentURL?.absoluteString,
                      liveFrameURL != urlAtStart else { return }
                let kernelAtStart = actualKernel
                try? await Task.sleep(nanoseconds: UInt64(
                    LiveFLVRoute.firstFrameTimeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                liveFLVFirstFrameTimeout(kernelAtStart: kernelAtStart,
                                         urlAtStart: urlAtStart)
            }
            .task(id: danmakuTaskID) {
                // resolved 到位才 prepare：自带源与自动匹配一次定案，不先搜后被自带覆盖。
                // 集号优先集名解析，解析不到用集序（废弃标题末数字组猜集）
                guard resolved != nil else { return }
                // 弹幕入口同走播放上下文全表（title 仅字幕/弹幕入口）
                let ctx = playbackContext(for: episode)
                logPlaybackContext(ctx, entry: "danmu", includeTitle: true)
                let epNum = Int(ctx.episode)
                    ?? episode.declaredNumber ?? (episodeIndex + 1)
                danmaku.prepare(title: ctx.title, episodeIndex: epNum - 1,
                                isLive: isLiveStream, providedURL: resolved?.danmaku,
                                identity: progressKey,
                                season: Int(ctx.season))
            }
            .task(id: (currentURL?.absoluteString ?? "") + "|probe|\(probeGeneration)") {
                // 身份/直播预探不看 autoRouteEligible、不被名称误判直播或
                // 分离音轨关死（同 Views2 身份预探口径）：显性手动/粘性/
                // 直播形态下仍记身份供回退，路由层守卫决定是否覆盖选择；
                // 名称误判直播时 ENDLIST 实锤靠此纠回。probePending 挡
                // 起播仍只限非直播/非分离音轨/非显性手动（见其定义）。
                guard let url = currentURL else { return }
                let gen = probeGeneration
                let hdrs = currentHeaders
                let live = isLiveStream
                // StreamProbe 内部已有 3 秒封顶竞速（RemuxRoute），
                // 宿主不再套 withTaskGroup（等全部子任务、慢源反卡）
                var r = await StreamProbe.probe(url: url, headers: hdrs, isLive: live)
                // 预探 3 秒超时 inconclusive 不定案：AE 先起播，
                // 后台识别完成写缓存，宿主隔 2 秒重探命中缓存
                // 补路由（旧版超时即 probeDone，识别结果永不
                // 落本集，AE/FS 失败后直落重封装）。已起播不重试
                var probeRetries = 0
                while r.inconclusive, probeRetries < 2,
                      startedPlayingURL != url.absoluteString {
                    probeRetries += 1
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard currentURL == url, gen == probeGeneration else { return }
                    r = await StreamProbe.probe(url: url, headers: hdrs, isLive: live)
                }
                guard currentURL == url,
                      gen == probeGeneration, currentHeaders == hdrs else { return }
                if let size = r.videoSize {
                    OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLiveStream)
                }
                if r.variantLabels.count > 1, (resolved?.variants?.count ?? 0) <= 1 {
                    hlsVariantLabels = r.variantLabels
                    hlsVariantURLs = r.variantURLs
                    hlsVariantMaster = url.absoluteString
                    currentVariant = r.currentVariantIndex
                }
                // 已起播冻结路由：预探身份/直播判定迟到不中途
                // 换内核/翻直播藏选集（已起播不自动换守卫），
                // 身份只记日志，下集/重解析再路由
                if startedPlayingURL == url.absoluteString {
                    NSLog("[Probe] late identity frozen hdr=%@ dolby=%@ live=%@",
                          r.isHDR10 ? "yes" : "no",
                          r.isDolbyVision ? "yes" : "no",
                          r.isLiveHLS.map { $0 ? "yes" : "no" } ?? "unknown")
                    probeDoneURL = url.absoluteString
                    return
                }
                // 怪流或流内实锤 HDR10（VIDEO-RANGE=PQ/HLG 非杜比）直达 FS；
                // 名称判 HDR 只临时起始，流内实锤 SDR 纠回 Aether（负样本不误转）
                NSLog("[HDR] probe basis=%@ conclusive=%@ hdr=%@ dolby=%@ nameHDR=%@",
                      r.hdrBasis, r.hdrConclusive ? "yes" : "no",
                      r.isHDR10 ? "yes" : "no", r.isDolbyVision ? "yes" : "no",
                      QualityBucket.isHDR10Name(formatName) ? "yes" : "no")
                if r.hdrConclusive, !r.isHDR10, !r.isDolbyVision {
                    hdrNameRefutedURL = url.absoluteString
                }
                // 身份无条件互斥记账（怪流/设置关也记，失败回退才认身份）；
                // HDR 路由认 probeHDRURL 身份，autoFS 只管怪流搭车且看
                // autoRouteEligible（旧版怪流无条件 autoFS 压手动粘性、
                // HDR+怪流 else-if 吞怪流原样留 Aether 黑屏，同 Views2 修）
                if r.isDolbyVision {
                    probeDolbyURL = url.absoluteString; probeHDRURL = nil
                    autoFSURL = nil
                } else {
                    if r.isHDR10 { probeHDRURL = url.absoluteString; probeDolbyURL = nil }
                    if r.useRemux, autoRouteEligible,
                       !(r.isHDR10 && !hdrToSDRSetting) {
                        autoFSURL = url.absoluteString
                    } else if r.isHDR10, hdrToSDRSetting,
                              !explicitManualSelection {
                        autoFSURL = url.absoluteString
                    }
                }
                if r.isLiveHLS == true {
                    detectedLiveURL = url.absoluteString; detectedVODURL = nil
                    NSLog("[Live] app detected basis=%@", r.liveBasis)
                } else if r.isLiveHLS == false {
                    detectedVODURL = url.absoluteString
                    if detectedLiveURL == url.absoluteString { detectedLiveURL = nil }
                }
                probeDoneURL = url.absoluteString
            }
    }

    // 下一集 auto/manual 标记分离（监工 F5）：播放器 onNext 是
    // 无参闭包，自动播完/自动跳片尾与手动点按同路，旧版靠片尾
    // 位置猜自动（skipOutro 在片尾前几十秒触发必绕拦截、时长
    // 未知放行）。新口径删位置猜测：continuousPlay=false 时
    // playerNextAction=nil（播放器自动连播/跳片尾无回调可触发，
    // FS/Aether skipOutro 参数同步置 0），手动下一集走宿主
    // manualNextAction 胶囊（auto=false）；未声明/声明 true 时
    // 播放器 onNext 走 auto=true 通道照常连播，手动点按同通道
    // 亦放行（声明不禁手动）。
    // 历史更新单源（退修片4二轮）：入页与每次切集都记，旧版只
    // 入页 .task 记一次，切集后历史/恢复仍指旧集
    private func recordHistory() {
        HistoryStore.shared.record(
            id: "\(module.id)|\(detail.id)",
            title: "\(detail.title) · \(episode.name)",
            poster: (detail.poster?.isEmpty == false
                     ? detail.poster : sourceItem?.poster),
            progressKey: progressKey, moduleId: module.id,
            itemId: sourceItem?.id ?? detail.id,
            itemRef: sourceItem?.ref, moduleVersion: module.version)
    }
    // 切集原子（退修片4二轮）：同一事务内换集身份并清旧流全部
    // 状态（旧版只换 episode 再异步 resolve，旧 URL/旧 resolved
    // 在新集名下继续播、旧 onTime 串写新集进度/弹幕/历史）。
    // 代次先 bump，旧 resolve/字幕/预载回包全失效。
    private func switchEpisode(to idx: Int) {
        guard source.episodes.indices.contains(idx),
              idx != episodeIndex || currentURL == nil else { return }
        resolveGen += 1
        probeGeneration += 1
        episodeIndex = idx
        episode = source.episodes[idx]
        currentURL = nil
        resolved = nil
        moduleSubtitles = []
        error = nil
        loading = true
        aetherTime = 0
        sessionResumeAt = 0
        sessionResumeKey = nil
        currentVariant = 0
        hlsVariantLabels = []; hlsVariantURLs = []; hlsVariantMaster = nil
        autoFSURL = nil; probeDoneURL = nil
        probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
        detectedLiveURL = nil; detectedVODURL = nil
        fsFailedURL = nil; remuxFailedURL = nil; nativeFallbackURL = nil
        aetherFailedURL = nil; manualKernelChosenURL = nil
        resetAutoFallbackRound()
        currentDuration = nil; durationProbeURL = nil
        durationProbeFailedAt = nil
        lastNoteTime = -1; lastNoteWall = nil
        playerTypeKernelApplied = false
        resetSuccessTracking()
        recordHistory()
        Task { await resolve() }
    }
    private func advanceToNextEpisode(auto: Bool) {
        guard !isLiveStream,
              episodeIndex + 1 < source.episodes.count else { return }
        let idx = episodeIndex
        if auto, let declared = declaredContinuousPlay, !declared.value {
            NSLog("[ContinuousPlay] auto-next blocked declared=false basis=%@",
                  declared.basis)
            return
        }
        NSLog("[ContinuousPlay] next auto=%@ declared=%@",
              auto ? "true" : "false",
              declaredContinuousPlay.map { "\($0.value)/\($0.basis)" }
                  ?? "undeclared")
        switchEpisode(to: idx + 1)
    }
    private var hasNextEpisode: Bool {
        !isLiveStream && episodeIndex + 1 < source.episodes.count
    }
    // 传播放器的 onNext（auto 通道）：声明 false 置 nil 断自动
    private var playerNextAction: (() -> Void)? {
        guard hasNextEpisode, !continuousPlayDeclaredFalse else { return nil }
        return { advanceToNextEpisode(auto: true) }
    }
    // 宿主手动下一集（auto=false）：声明 false 时仍可用
    private var manualNextAction: (() -> Void)? {
        guard hasNextEpisode else { return nil }
        return { advanceToNextEpisode(auto: false) }
    }

    // 只认 http/https 绝对地址 + 自家内存清单 file（FC async
    // 清单落地）：相对串/垃圾串/任意本地 file 不进播放器黑屏困死
    static func playURL(_ s: String) -> URL? {
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        if MemoryPlaylist.isPlayableFile(u) { return u }
        guard let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              u.host != nil else { return nil }
        return u
    }
    // MARK: 内核粘性 / 成功失败记录
    // 手动菜单选内核：清 autoFS 让手动生效（P1-6），具体内核立即记手动粘性
    // 跨集/重进保持；选「自动」清粘性并抑制成功记录（自动路由结果不钉死）。
    // 直播不记粘性：直播守卫优先，手动重封装等选择不带进下一间/下一集。
    private func manualKernelChosen(_ k: String) {
        // 手动选内核重开一轮：新内核未起播前失败可自动回退一次；
        // 首帧账清零，旧内核帧不遮蔽新内核/回自动后看门狗
        liveFrameURL = nil
        resetAutoFallbackRound()
        kernelManuallySet = true
        playerTypeKernelApplied = false
        autoFSURL = nil
        if k == "aether" || k == "auto" { aetherFailedURL = nil }
        resetSuccessTracking()
        // 本集显性手动选择记 URL：杜比守卫只压粘性/模块钉 FS，不压这次选择；
        // 选「自动」清标记，恢复自动路由（含杜比守卫）
        manualKernelChosenURL = k == "auto" ? nil : currentURL?.absoluteString
        if k == "auto" {
            // 手动回自动：清预探完成位让本 URL 重新预探路由（缓存命中快）
            probeDoneURL = nil
            probeGeneration += 1
            probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
            KernelStickiness.clear(line: stickyLine)
            userManuallyChoseKernel = false
            stickinessSuppressed = true
        } else {
            userManuallyChoseKernel = true
            stickinessSuppressed = false
            if !isLiveStream {
                KernelStickiness.recordGood(line: stickyLine, kernel: k, manual: true)
            }
        }
    }
    // 自动切内核守卫认本 URL 已播证据（退修片4二轮）：旧版认
    // 绝对位置 aetherTime<=2，中途切档/续播位失败时位置>2 恒
    // 挡自动回退困死黑屏；本 URL 未记成功起播即允许回退，
    // 已成功播过（recordedSuccessKey 含本 URL）才挡
    // 自动回退守卫（只试一轮+已起播不换）：from 内核本 URL
    // 已自动失败过、或本 URL 已起播，一律挡下停错误页手动选；
    // 放行即记账，同内核不二试，链走完不回头循环
    private func autoSwitchAllowed(url: URL, from: String) -> Bool {
        // AV 失败不认已起播守卫（2026-12-22 真机罢工）：AV 播几秒
        // 后 item.failed/卡死看门狗触发，旧守卫挡下停错误页，
        // AE/FS 明明能播也不换。防环靠下方 autoTried 一轮账
        // （同内核只自动试一次），不靠已起播证据。
        if from != "avplayer", startedPlayingURL == url.absoluteString {
            NSLog("[Kernel] auto-switch blocked startedPlaying from=%@ pos=%.1f",
                  from, aetherTime)
            return false
        }
        if autoTriedURL != url.absoluteString {
            autoTriedURL = url.absoluteString
            autoTriedKernels = []
        }
        if autoTriedKernels.contains(from) {
            NSLog("[Kernel] auto-switch blocked alreadyTried from=%@", from)
            return false
        }
        autoTriedKernels.insert(from)
        return true
    }
    private func resetAutoFallbackRound() {
        startedPlayingURL = nil
        autoTriedKernels = []
        autoTriedURL = nil
    }
    private func resetSuccessTracking() {
        successKey = nil
        recordedSuccessKey = nil
        successBaselineWall = nil
        lastSuccessSampleTime = nil
        lastSuccessSampleWall = nil
    }
    // 各内核 onTime 汇合点：位置真推进 ≥2 秒且在播才算成功起播，记实际
    // 内核粘性（预探直达 FS 记 fsplayer、分离音轨强制重封装记 remux；
    // 手动标志只在实际内核 == 用户手动所选时为 true，强制路由不冒充手动，
    // 已有手动偏好也不会被自动成功覆盖——API 内建保护）。同时驱动下一集
    // 预加载的健康判定（推进间隔正常且在播才算缓冲健康，卡顿/暂停不预载）。
    private func notePlaybackTime(actualKernel: String, time t: Double, urlString: String) {
        guard currentURL?.absoluteString == urlString, t.isFinite, t > 0 else { return }
        liveFrameURL = urlString  // 位置真推进=首帧实锤（直播看门狗）
        let now = Date()
        // 回拖基线回落（退修片4二轮）：旧版 lastNoteTime 只增不减，
        // 回拖后 healthy 恒假，预载/成功判定停滞到播回原位；
        // seek 大跳不算健康推进（拖动 scrub 不触发预载铸链）
        // 已起播证据：位置真推进（非首样本/非回拖）即记，
        // 直播/抑制粘性同记，不依赖成功粘性记录
        if danmakuPlaying, lastNoteTime > 0, t > lastNoteTime,
           t - lastNoteTime <= 5 {
            startedPlayingURL = urlString
        }
        let seekedBack = lastNoteTime > 0 && t < lastNoteTime - 2
        let healthy = danmakuPlaying && !seekedBack && lastNoteTime > 0
            && t > lastNoteTime && t - lastNoteTime <= 5
            && (lastNoteWall.map { now.timeIntervalSince($0) <= 4 } ?? false)
        if seekedBack || t > lastNoteTime || lastNoteTime < 0 {
            lastNoteTime = t
            lastNoteWall = now
        }
        // 会话续播位单源（四内核统一）：本集身份内更新，切集清零
        if !isLiveStream {
            sessionResumeAt = t
            sessionResumeKey = progressKey
        }
        if let lt = lastSuccessSampleTime, let lw = lastSuccessSampleWall {
            let wall = now.timeIntervalSince(lw)
            if t < lt || t - lt > max(3, wall * 3.5 + 1) { resetSuccessTracking() }
        }
        lastSuccessSampleTime = t; lastSuccessSampleWall = now
        let key = urlString + "|" + actualKernel + "|" + episode.id
        if successKey != key {
            successKey = key
            successBaselineTime = t
            successBaselineWall = now
        } else if recordedSuccessKey != key, danmakuPlaying,
                  t - successBaselineTime >= 2,
                  // 墙钟也须真播 ≥1.5 秒：seek 跳 +10 秒不算成功起播证据
                  (successBaselineWall.map { now.timeIntervalSince($0) >= 1.5 } ?? false),
                  !isLiveStream, !stickinessSuppressed {
            recordedSuccessKey = key
            // 身份路由成功不钉粘性（同 Views2）：HDR 进 FS 成功钉 fsplayer
            // 会带进下一 SDR 集、杜比进 Aether 钉 aether 同理；显性手动才记
            if explicitManualSelection
                || !(hdrRoutedFS || dolbyRoutedAether || hdrOriginalRoutedAether) {
                KernelStickiness.recordGood(line: stickyLine, kernel: actualKernel,
                                            manual: userManuallyChoseKernel && kernel == actualKernel)
            }
            // 自动清粘性：本内核已实证能播，清掉它的卡顿坏记忆，
            // 不再靠手动切回才清（旧版成功不清除，30 天内一直被跳过）
            StallMemory.clear(line: stallLine, ifBadKernel: actualKernel)
        }
        startDurationProbeIfNeeded(urlString: urlString)
        maybePreloadNext(time: t, healthy: healthy)
    }

    // MARK: 下一集预加载（只预 resolve + 预探路由，不下字节抢带宽）
    private var nextEpisodePreloadEnabled: Bool {
        // continuousPlay=false 不预载下一集（连播准备一并关）
        if continuousPlayDeclaredFalse { return false }
        return UserDefaults.standard.object(forKey: "settings.nextEpisodePreload") as? Bool ?? true
    }
    private var nextEpisode: DetailResult.Episode? {
        guard episodeIndex + 1 < source.episodes.count else { return nil }
        return source.episodes[episodeIndex + 1]
    }
    // 预载身份认下标+id+name，同 id 多集不串预结果
    private func episodeIdentity(_ idx: Int) -> String {
        guard source.episodes.indices.contains(idx) else { return "" }
        let ep = source.episodes[idx]
        return "\(idx)|\(ep.id)|\(ep.name)"
    }
    private var nextEpisodeIdentity: String? {
        nextEpisode == nil ? nil : episodeIdentity(episodeIndex + 1)
    }
    private func cancelPreload() {
        preloadTask?.cancel(); preloadTask = nil
        durationTask?.cancel(); durationTask = nil
        // 退页/切集无条件清探测位（旧版 currentDuration 非 nil 时残留旧 URL，
        // 回来同集被 durationProbeURL 挡住不再探测）；时长本身保留供复用
        durationProbeURL = nil
        durationProbeFailedAt = nil
    }
    // 功耗门：低电量/严重发热不预加载、不探时长（正片优先，省射频与 CPU）
    private var powerSaverBlocksPreload: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled
            || info.thermalState == .serious || info.thermalState == .critical
            || PreloadNetworkGate.blocksPreload
    }
    // App 层无时长回调：HLS 清单 EXTINF 求和自取时长（fetchHead 限量取头
    // 确认 #EXTM3U 后才整拉清单，复用 StreamProbe 的限长拉取，不整文件下载）。
    // 非 HLS（MP4/FLV 直链等）探不到时长不预载，切集走正常 resolve（边界）。
    private func startDurationProbeIfNeeded(urlString: String) {
        guard nextEpisodePreloadEnabled, !powerSaverBlocksPreload,
              !isLiveStream, nextEpisode != nil,
              currentDuration == nil, durationProbeURL != urlString,
              // 失败退避 60 秒再探（旧版失败不清除探测位，同集永不再探死路）
              (durationProbeFailedAt.map { Date().timeIntervalSince($0) >= 60 } ?? true),
              let url = currentURL else { return }
        durationProbeURL = urlString
        let headers = currentHeaders
        durationTask = Task {
            let dur = await Self.fetchHLSDuration(url: url, headers: headers)
            guard !Task.isCancelled, currentURL?.absoluteString == urlString else { return }
            if let dur {
                currentDuration = dur
                durationProbeFailedAt = nil
            } else {
                durationProbeURL = nil
                durationProbeFailedAt = Date()
            }
        }
    }
    static func fetchHLSDuration(url: URL, headers: [String: String]) async -> Double? {
        await StreamProbe.hlsDuration(url: url, headers: headers)
    }
    private func maybePreloadNext(time t: Double, healthy: Bool) {
        // 回拖出预载窗（退修片4二轮）：清尝试节流与已过期预结果，
        // 旧版节流/过期结果残留，拖回窗内 240 秒内不再预载；
        // 在途任务不取消（结果仍可复用），只清节流账
        if let duration = currentDuration, duration > 60,
           duration - t > 300, t / duration < 0.85 {
            if preloadTask == nil { preloadAttemptAt = nil }
            if let at = preloadedAt, Date().timeIntervalSince(at) > 300 {
                preloadedEpisodeID = nil; preloadedResult = nil
                preloadedAt = nil
            }
        }
        guard nextEpisodePreloadEnabled, !powerSaverBlocksPreload, healthy, !isLiveStream,
              let duration = currentDuration, duration > 60,
              duration - t <= 180 || t / duration >= 0.9
                || (Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)) > 0
                    && Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)) < duration - 30
                    && t >= duration - Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)) - 60),
              let next = nextEpisode,
              let nextIdentity = nextEpisodeIdentity else { return }
        // 已有未过期预结果/在途任务不重复铸链；失败或过期后 4 分钟节流重试
        // （暂停很久再播时旧预结果过期，靠节流到期后重新预 resolve）
        if preloadedEpisodeID == nextIdentity, preloadedResult != nil,
           let at = preloadedAt, Date().timeIntervalSince(at) <= 300 { return }
        if preloadTask != nil, preloadAttemptEpisodeID == nextIdentity { return }
        if preloadAttemptEpisodeID == nextIdentity, let at = preloadAttemptAt,
           Date().timeIntervalSince(at) < 240 { return }
        // 换目标集先取消旧预载任务（旧版只同集防重，不同集覆盖 preloadTask
        // 旧任务仍跑、回写靠 episode 校验兜底但白拉流抢带宽）
        if preloadAttemptEpisodeID != nextIdentity { preloadTask?.cancel() }
        preloadAttemptEpisodeID = nextIdentity
        let attemptAt = Date()
        preloadAttemptAt = attemptAt
        let currentIdentity = episodeIdentity(episodeIndex)
        preloadTask = Task {
            defer {
                if preloadAttemptEpisodeID == nextIdentity, preloadAttemptAt == attemptAt {
                    preloadTask = nil
                }
            }
            do {
                let r = try await fetchResolve(for: next)
                guard !Task.isCancelled,
                      episodeIdentity(episodeIndex) == currentIdentity,
                      preloadAttemptAt == attemptAt else { return }
                preloadedEpisodeID = nextIdentity
                preloadedResult = r
                preloadedAt = Date()
                NSLog("[Preload] module ep=%@ resolved in %.1fs", next.id,
                      Date().timeIntervalSince(attemptAt))
                // 预探暖 StreamProbe 缓存（不下字节）：身份预探不被粘性/
                // 手动/模块钉关死（下一集杜比/HDR 身份压粘性，缓存命中
                // probePending 快速解除）；只跳网页嗅探与已判直播形态。
                guard r.type != "web",
                      !LiveClassifier.classify(explicit: r.isLive, type: r.type,
                                               url: r.url, duration: r.duration),
                      !LiveClassifier.nameIndicatesLive(next.name) else { return }
                let idx = Self.bestVariantIndex(r)
                let urlString = (r.variants?.indices.contains(idx) ?? false)
                    ? r.variants![idx].url : r.url
                let probeHeaders = effectiveHeaders(
                    variantHeaders: (r.variants?.indices.contains(idx) ?? false)
                        ? r.variants![idx].headers : nil,
                    resolveHeaders: r.headers)
                if let probeURL = Self.playURL(urlString) {
                    _ = await StreamProbe.probe(url: probeURL, headers: probeHeaders, isLive: false)
                }
            } catch {
                // 预载失败不打扰正片，但不锁死本集：节流回拨到 60 秒后可重试
                // （旧版失败后 240 秒不重试，触发窗只剩 180 秒等于本集放弃）
                NSLog("[Preload] module ep=%@ failed %@ retryIn=60s", next.id,
                      String(describing: error))
                if preloadAttemptAt == attemptAt {
                    preloadAttemptAt = Date().addingTimeInterval(-180)
                }
            }
        }
    }

    // MARK: resolve（预结果复用 + 粘性应用）
    // Rex 资源入口判定：契约声明 loadResource（WidgetMetadata
    // modules stream 入口）或 capabilities 声明；Hamo resolve 不算
    private var declaresLoadResource: Bool {
        if module.capabilities?.contains("loadResource") == true { return true }
        return RexContract.contract(for: module)?
            .declaredFunctionNames.contains("loadResource") == true
    }
    // direct 直达兜底单源：集/线路/详情/条目 videoUrl 首个有效
    // 直链（验 URL，不只非空）；resolve 抛错与回包全坏共用
    private func directFallback(for ep: DetailResult.Episode)
        -> (url: String, hint: PlayerTypeHint?)? {
        let direct = [ep.videoUrl, source.url, detail.videoUrl,
                      sourceItem?.videoUrl]
            .compactMap { $0 }
            .first { Self.playURL($0) != nil }
        guard let direct else { return nil }
        let hint = [ep.playerType, source.playerType, detail.playerType,
                    sourceItem?.playerType]
            .compactMap { $0 }.first { $0 != .auto }
        return (direct.trimmingCharacters(in: .whitespacesAndNewlines), hint)
    }
    private func fetchResolve(for ep: DetailResult.Episode) async throws -> ResolveResult {
        // 1.2.4 AVDB 点磁力：磁力集直走本地 libtorrent 引擎，
        // 不调模块 loadResource（不走 115）；ed2k 明示不支持。
        if let route = ep.magnetRoute {
            switch route {
            case .magnet(let uri, _):
                let pb = try await MagnetPlaybackService.shared
                    .prepare(link: uri)
                var r = ResolveResult(url: pb.url.absoluteString)
                r.isLive = false
                r.type = "vod"
                NSLog("[Magnet] AVDB local play file=%@ url=%@",
                      pb.file.fileName, pb.url.absoluteString)
                return r
            case .ed2kUnsupported:
                throw NSError(domain: "MerlinMagnet", code: 1,
                    userInfo: [NSLocalizedDescriptionKey:
                        "ed2k 链接不支持，请选磁力线路"])
            }
        }
        var params: [String: Any] = [
            "itemId": detail.id, "sourceId": source.id, "episodeId": ep.id,
            "mediaTitle": detail.title, "episodeName": ep.name, "extra": [:]]
        params["ref"] = ep.ref?.foundation ?? [:]
        // Rex 播放上下文全表（资源入口不带 title、无 videoUrl、全字符串）
        let ctx = playbackContext(for: ep)
        logPlaybackContext(ctx, entry: "resolve", includeTitle: false)
        for (k, v) in ctx.params(includeTitle: false) { params[k] = v }
        do {
            var r: ResolveResult = try await JSModuleHost(module: module)
                .call("resolve", params: params)
            // loadResource 数组归一（Models）后顶层 playerType/headers
            // 是首档派生值：Rex 入口以 variants 逐条为准，清顶层
            // 派生不让首档声明/头遮蔽切档后的当前档（监工 F2/F6）；
            // Hamo 对象形态顶层是全局声明，保留走兜底链
            if declaresLoadResource, let vs = r.variants, !vs.isEmpty {
                r.playerType = nil
                r.headers = nil
                NSLog("[Resolve] loadResource variants=%d per-variant playerType/headers kept",
                      vs.count)
            }
            return r
        } catch {
            // 数组形态解码兜底（监工 F2）：ResolveResult 归一未覆盖
            // 的数组回包按 [Variant] 再解一次，逐条保留
            // playerType/headers 进 variants，顶层不派生首档值。
            // 只在格式错时重试，网络/模块抛错不重复调用拖直达兜底。
            if error.localizedDescription.contains("返回格式不对"),
               let variants: [ResolveResult.Variant] = try? await JSModuleHost(
                   module: module).call("resolve", params: params) {
                let playable = variants.filter {
                    Self.playURL($0.url) != nil
                }
                if let first = playable.first {
                    var r = ResolveResult(url: first.url)
                    r.variants = playable
                    r.url = playable[Self.bestVariantIndex(r)].url
                    NSLog("[Resolve] loadResource array fallback variants=%d",
                          playable.count)
                    return r
                }
            }
            // 集/线路/详情/条目 videoUrl 直达兜底：resolve 失败不
            // 硬报错，有直链就播并记日志；无直链原样抛人话错误
            guard let fallback = directFallback(for: ep) else {
                throw error
            }
            NSLog("[Resolve] resolve failed, direct videoUrl fallback module=%@ err=%@",
                  module.id, String(describing: error))
            return ResolveResult(
                url: fallback.url,
                headers: effectiveHeaders(variantHeaders: nil,
                                          resolveHeaders: nil),
                playerType: fallback.hint)
        }
    }
    // loadSubtitle 入口（Rex 固定 id）：认契约入口声明不只
    // capabilities 门（监工 F4）——WidgetMetadata modules 里
    // type=subtitle/loadSubtitle 入口、capabilities 任一声明才调；
    // 上下文带 title，失败不挡播放但记诊断日志不静默吞。
    private func fetchModuleSubtitles(for ep: DetailResult.Episode, gen: Int) async {
        let caps = module.capabilities ?? []
        let contract = RexContract.contract(for: module)
        let contractDeclares = contract?.entries.contains {
            $0.type == "subtitle" || $0.functionName == "loadSubtitle"
                || $0.id == "loadSubtitle"
        } == true
            || contract?.declaredFunctionNames.contains("loadSubtitle") == true
        guard contractDeclares || caps.contains("loadSubtitle")
                || caps.contains("subtitle") else {
            return
        }
        var params: [String: Any] = [
            "itemId": detail.id, "sourceId": source.id, "episodeId": ep.id,
            "extra": [:]]
        params["ref"] = ep.ref?.foundation ?? [:]
        let ctx = playbackContext(for: ep)
        logPlaybackContext(ctx, entry: "loadSubtitle", includeTitle: true)
        for (k, v) in ctx.params(includeTitle: true) { params[k] = v }
        do {
            let subs: [RexExternalSubtitle] = try await JSModuleHost(module: module)
                .call("loadSubtitle", params: params)
            guard gen == resolveGen else { return }
            moduleSubtitles = subs.compactMap { sub in
                guard let url = Self.playURL(sub.url)?.absoluteString
                else { return nil }
                return ResolveResult.Subtitle(label: sub.title, url: url,
                                              headers: sub.headers, lang: sub.lang)
            }
            NSLog("[Subtitle] loadSubtitle module=%@ count=%d",
                  module.id, moduleSubtitles.count)
        } catch {
            NSLog("[Subtitle] loadSubtitle failed module=%@ err=%@",
                  module.id, String(describing: error))
        }
    }
    // 档位画质序（只含 URL 有效档）：选档逐档试与自动选档共用
    private static func variantOrder(_ r: ResolveResult) -> [Int] {
        guard let variants = r.variants else { return [] }
        return variants.indices
            .filter { playURL(variants[$0].url) != nil }
            .sorted {
                // 数值 height/bandwidth 优先于 label 猜档：高档
                // label 只有「原画」/无数字时不被低档压过
                func s(_ v: ResolveResult.Variant) -> Int {
                    max(variantScore(v.label), (v.height ?? 0) * 10)
                        + min((v.bandwidth ?? 0) / 100_000, 9)
                }
                return s(variants[$0]) > s(variants[$1])
            }
    }
    private static func variantScore(_ label: String) -> Int {
        func score(_ label: String) -> Int {
            let s = label.lowercased()
            if s.contains("原画") { return 4320 }
            if s.contains("4k") || s.contains("2160") || s.contains("uhd") { return 2160 }
            if s.contains("2k") || s.contains("1440") { return 1440 }
            if s.contains("1080") || s.contains("蓝光") || s.contains("原盘") { return 1080 }
            if s.contains("超高清") || s.contains("超清") { return 1080 }
            if s.contains("720") || s.contains("高清") { return 720 }
            if s.contains("480") { return 480 }
            return 0
        }
        return score(label) * 10 + (3 - QualityBucket.formatRank(label))
    }
    // 画质优先选最高档 variant（旧版固定第 0 档，点 4K 线路播 1080）；
    // 只在 URL 有效档里选（退修片4二轮：最高档坏链不遮蔽次档）
    private static func bestVariantIndex(_ r: ResolveResult) -> Int {
        guard let variants = r.variants, variants.count > 1 else { return 0 }
        if let best = variantOrder(r).first { return best }
        return 0
    }
    private func applyResolved(_ r: ResolveResult, gen: Int) async {
        // 切集原子代次守卫：旧集 resolve 回包不进新集状态
        guard gen == resolveGen else { return }
        resolved = r
        hlsVariantLabels = []; hlsVariantURLs = []; hlsVariantMaster = nil
        // 新一轮 resolve（切集/重试）：上集显性手动选择不带入本集，
        // 杜比守卫对粘性/模块钉 FS 重新生效。入口 userManually
        // 为真只可能是 resolve preserveLiveManual 保住的直播手动
        // （其余路 resolve 已清），粘性手动在下方才置位不冒充。
        let preservedLiveManual = userManuallyChoseKernel
        manualKernelChosenURL = nil
        // 同剧同线路粘性优先：已验证能播的内核挡模块自报 kernel 与预探
        // 直达 FS（kernelManuallySet 置位后 autoRouteEligible 为 false，
        // 除非粘性本身不存在）。直播不应用粘性，守卫优先。粘性为
        // avplayer 且分离音轨时仍走既有强制/notice 口径（useRemux 例外）。
        // 自动粘性 AV/重封装（降档成功记的）不压默认 Aether 起始：
        // 每集先 AE/预探识别 FS、失败会话内降档；手动粘性照旧尊重
        if !isLiveStream, let pref = KernelStickiness.preferred(line: stickyLine),
           pref.manual || (pref.kernel != "avplayer" && pref.kernel != "remux") {
            kernel = pref.kernel
            kernelManuallySet = pref.manual
            userManuallyChoseKernel = pref.manual
            if pref.manual { stickinessSuppressed = false }
            autoFSURL = nil
            probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
        } else if !kernelManuallySet, let k = r.kernel?.lowercased().trimmingCharacters(in: .whitespaces) {
            // 模块自报 kernel 生效：旧模块钉的 ffmpeg 软解档映射 auto（Aether 本就是
            // FFmpeg 拆流+硬解，先 Aether、预探只拦 HEVC-in-TS/伪装分片、失败降重封装），
            // 不再映射重封装——真机好多 Aether 能播的被顶进重封装又卡（2026-12-19）。
            // 模块明钉 remux/avplayer/aether/auto 照单。
            if isLiveStream && (k == "ffmpeg" || k == "remux") {
                // 直播模块钉的旧软解档不映射重封装：FLV 直播走重封装本地 EVENT
                // 清单只有几秒产出、贴直播边缘播一下就停且控制无反应；Aether 直开
                // 低延迟。用户仍可在内核菜单手动切重封装。
                kernel = "aether"
            } else if k == "avplayer" {
                // 默认 Aether：模块钉 avplayer 不起始 AV（同 system
                // 声明口径），失败回退/手动仍可进 AV
                NSLog("[Kernel] module pin avplayer overriddenBy=defaultAether")
                kernel = "aether"
            } else if k == "remux" {
                // 默认 AE/FS 识别：模块钉 remux 不起始重封装（同
                // avplayer 钉口径），预探怪流直达 FS、AE 失败降
                // FS、再失败会话内落重封装；分离音轨仍强制合流
                NSLog("[Kernel] module pin remux overriddenBy=autoIdentify")
                kernel = "auto"
            } else if k == "aether" || k == "auto" || k == "fsplayer" { kernel = k }
            else if k == "ffmpeg" {
                // 看剧AI海外线（wikjdd.cn）模块钉 ffmpeg：Aether 黑屏有声、重封装卡，
                // FSPlayer 真机已验可播（2026-12-19），直达 FS 不再预探/降档绕圈。
                // 其余模块钉 ffmpeg 维持 auto（先 Aether、怪流预探、失败降重封装）。
                kernel = (r.url.lowercased().contains("wikjdd.cn") || source.name.contains("海外"))
                    ? "fsplayer" : "auto"
            }
        }
        // 卡顿记忆在模块钉/粘性定案后判：选定内核坏过才跳替代路，
        // 选定没坏过不换、不压模块钉；用户手动选的不跳（切回清记忆）。
        if !userManuallyChoseKernel,
           let pref = StallMemory.preferredKernel(line: stallLine, selected: kernel,
               avoiding: stallAvoiding) {
            kernel = pref
        }
        // playerType 声明优先、宿主兜底（Rex）：与切档同一单源
        // 判定 applyDeclaredPlayerType（监工 F6），先定当前档位
        // 再判，档位逐条声明不被顶层派生遮蔽
        currentVariant = Self.bestVariantIndex(r)
        applyDeclaredPlayerType()
        if let continuous = declaredContinuousPlay {
            NSLog("[ContinuousPlay] declared=%@ basis=%@",
                  continuous.value ? "true" : "false", continuous.basis)
        }
        let resolveDiag = r.contractDiagnostics
            .map { "\($0.field):\($0.issue)" }.joined(separator: ",")
        NSLog("[ResolveContract] module=%@ diag=%@", module.id,
              resolveDiag.isEmpty ? "ok" : resolveDiag)
        // 不预下载：整文件下载与播放抢带宽且播放器不用该缓存（PreloadCache 已下线）
        if r.type == "web" {
            // 嗅探是第二个 await：期间切集/重试会 bump resolveGen，旧嗅探结果不得覆盖新一轮状态
            let found: String?
            if let pageURL = URL(string: r.url) {
                found = await WebSniffer().sniff(url: pageURL, headers: r.headers ?? [:])
            } else { found = nil }
            guard gen == resolveGen else { return }
            if let found, let url = Self.playURL(found) {
                currentURL = url
                currentHeaders = effectiveHeaders(variantHeaders: nil,
                                                  resolveHeaders: r.headers)
            } else if let fallback = directFallback(for: episode),
                      let url = Self.playURL(fallback.url) {
                NSLog("[Resolve] web sniff empty, direct fallback ep=%@",
                      episode.id)
                currentURL = url
                currentHeaders = effectiveHeaders(variantHeaders: nil,
                                                  resolveHeaders: r.headers)
            } else {
                NSLog("[Resolve] web sniff empty module=%@ ep=%@", module.id, episode.id)
                error = "没找到能播的地址，换一条线路试试"
            }
        } else if let variants = r.variants,
                  let chosen = Self.variantOrder(r).first,
                  let url = Self.playURL(variants[chosen].url) {
            // 选档验 URL 逐档试：画质序首个有效档（currentVariant
            // 已由 bestVariantIndex 同口径定，此处复核防坏链遮蔽）
            currentVariant = chosen
            currentURL = url
            currentHeaders = effectiveHeaders(
                variantHeaders: variants[chosen].headers,
                resolveHeaders: r.headers)
        } else if let url = Self.playURL(r.url) {
            currentURL = url
            currentHeaders = effectiveHeaders(variantHeaders: nil,
                                              resolveHeaders: r.headers)
        } else if let fallback = directFallback(for: episode),
                  let url = Self.playURL(fallback.url) {
            // 回包全坏 direct 兜底（旧版只 resolve 抛错才兜底，
            // 回包坏链直接报错困死）
            NSLog("[Resolve] invalid resolve url, direct fallback ep=%@",
                  episode.id)
            currentURL = url
            currentHeaders = effectiveHeaders(variantHeaders: nil,
                                              resolveHeaders: r.headers)
        } else {
            NSLog("[Resolve] invalid url module=%@ ep=%@ type=%@", module.id,
                  episode.id, r.type ?? "nil")
            error = "这个地址播不了，换一条线路试试"
        }
        // 直播显性手动跨重取保留（同 Views2 reResolve 更新手动
        // 作用域到新 URL）：resolve preserveLiveManual 保住 kernel
        // 与 userManuallyChoseKernel，此处恢复显性作用域，起始/
        // 看门狗不抢手动；双坏/失败清手动后重试不经此路。
        if isLiveStream && preservedLiveManual {
            manualKernelChosenURL = currentURL?.absoluteString
        }
        // 直播 FLV 默认 FS 起始（半糖连接中 App 镜像，共享单源
        // startKernel）：压粘性/模块钉/卡顿/playerType/设置默认
        // 选的 Aether/AV/重封装，只让显性手动与杜比；FS 已失败
        // 本 URL 才 Aether 起始。currentURL 定案后判，档位/嗅探
        // 选出的真 URL 与 isLiveStream 同口径，不拿 r.url 猜。
        if let liveStart = LiveFLVRoute.startKernel(
            isLive: isLiveStream, url: currentURL?.absoluteString ?? "",
            fsFailed: fsFailedURL == currentURL?.absoluteString,
            explicitManual: explicitManualSelection, dolby: isDolbyContent) {
            if kernel != liveStart {
                NSLog("[LiveFLV] start kernel %@ -> %@", kernel, liveStart)
            }
            kernel = liveStart
            kernelManuallySet = true
        }
    }
    private func resolve(expiredRefetch: Bool = false) async {
        resolveGen += 1; let gen = resolveGen
        // 直播判定要在清 resolved/currentURL 前捕获：显式 isLive
        // 只在旧 resolve 里，清完只剩名称兜底会误重置直播手动选择
        let preserveLiveManual = isLiveStream && userManuallyChoseKernel
        loading = true; error = nil; currentURL = nil; resolved = nil
        // 同集重试/过期重取链保留会话位（四内核续播统一）；
        // 切集已在 switchEpisode 清零，此处不二次清
        aetherTime = sessionResumeKey == progressKey ? sessionResumeAt : 0
        moduleSubtitles = []
        // 切集清旧集HLS档位(监工FAIL:只清resolved,HLS档位跨集残留成假档可选)
        hlsVariantLabels = []; hlsVariantURLs = []; hlsVariantMaster = nil; currentVariant = 0
        // 切集/切线路/重试清旧 URL 绑定的预探残留（P1-6）：防同 URL 复用
        // 时误命中旧 autoFS/probeDone，手动切内核另在 manualKernelChosen 清
        // 过期重取不清 remuxFailedURL/计数（半糖录屏：清了降档
        // 与重取双循环）；切集/手动重试（非过期路）才清
        if !expiredRefetch { expiredRefetchCount = 0 }
        autoFSURL = nil; probeDoneURL = nil; probeGeneration += 1; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; detectedLiveURL = nil; detectedVODURL = nil; fsFailedURL = nil; if !expiredRefetch { remuxFailedURL = nil }; nativeFallbackURL = nil; aetherFailedURL = nil; currentDuration = nil; durationProbeURL = nil; resetSuccessTracking(); resetAutoFallbackRound()
        // 重取/重试清账强制重挂（半糖连接中 App 镜像）：上方已清
        // fs/aether/native 失败账，此处清首帧账并 bump 代次进
        // FS/Aether 分支 .id，重取同址也重挂新内核实例；手动
        // 重试（错误页/等待页 resolve）与过期重取同走此单入口，
        // 非过期路另清过期计数（上方），回 FS 起始不残留双坏账。
        liveFrameURL = nil; liveRetryGeneration += 1
        // 回退/模块钉残留不带入下一集：旧版 kernel+kernelManuallySet
        // 跨集残留，无粘性时上集回退落的 AV/重封装、模块钉的 FS
        // 直接成下一集起始且挡新模块钉。手动粘性由 applyResolved
        // 从粘性表恢复；直播手动与手动「自动」保留不重置
        if !preserveLiveManual
            && !(stickinessSuppressed && kernel == "auto") {
            let d = UserDefaults.standard.string(forKey: "settings.defaultKernel") ?? "auto"
            kernel = d == "auto" ? "aether" : d
            kernelManuallySet = false
            userManuallyChoseKernel = false
        }
        manualKernelChosenURL = nil
        playerTypeKernelApplied = false
        currentDuration = nil; durationProbeURL = nil; durationProbeFailedAt = nil
        durationTask?.cancel(); durationTask = nil
        lastNoteTime = -1; lastNoteWall = nil
        resetSuccessTracking()
        // 预加载复用：目标集一致且未过期（5 分钟 TTL，令牌短命）直接用；
        // 不一致/过期丢弃并取消在途预载，走正常 resolve。预结果仍经
        // applyResolved 走粘性/选档/嗅探与 resolveGen 代次守卫，不绕过。
        NSLog("[Preload] module select ep=%@ hit=%@", episode.id,
              preloadedEpisodeID == episodeIdentity(episodeIndex) && preloadedResult != nil
                ? ((preloadedAt.map { Date().timeIntervalSince($0) <= 300 } ?? false)
                    ? "yes" : "expired") : "no")
        if preloadedEpisodeID == episodeIdentity(episodeIndex), let cached = preloadedResult,
           let at = preloadedAt, Date().timeIntervalSince(at) <= 300 {
            preloadedEpisodeID = nil; preloadedResult = nil; preloadedAt = nil
            await applyResolved(cached, gen: gen)
            if gen == resolveGen {
                loading = false
                Task { await fetchModuleSubtitles(for: episode, gen: gen) }
            }
            return
        }
        // 同集重试（签名过期重取链）时下一集预结果仍有效，保留不取消；
        // 切到别的集且预载目标不再是其下一集才丢弃
        let keepPreload = nextEpisode != nil
            && (preloadedEpisodeID == nextEpisodeIdentity
                || preloadAttemptEpisodeID == nextEpisodeIdentity)
        if !keepPreload {
            preloadTask?.cancel(); preloadTask = nil
            preloadedEpisodeID = nil; preloadedResult = nil; preloadedAt = nil
        }
        do {
            let r = try await fetchResolve(for: episode)
            guard gen == resolveGen else { return }
            await applyResolved(r, gen: gen)
            if gen == resolveGen, self.error == nil {
                Task { await fetchModuleSubtitles(for: episode, gen: gen) }
            }
        } catch {
            if gen == resolveGen {
                NSLog("[Resolve] failed module=%@ ep=%@ err=%@", module.id,
                      episode.id, String(describing: error))
                self.error = error.localizedDescription
            }
        }
        if gen == resolveGen { loading = false }
    }
}


struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    @Environment(\.dismiss) var dismiss
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPicker
        init(_ parent: DocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { parent.onPick(url) }
            parent.dismiss()
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}
