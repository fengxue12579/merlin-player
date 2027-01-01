import SwiftUI
import UIKit
import MediaPlayer
import AVFoundation
import CoreText
import UniformTypeIdentifiers

// MARK: - 字体库（Rex 靠齐：系统字体 + 导入 ttf/otf，弹幕/字幕共用 danmakuFontName）

struct ImportedFont: Codable, Identifiable, Hashable {
    var fileName: String
    var postScriptName: String
    var displayName: String
    var id: String { postScriptName }
}

@MainActor
final class FontLibraryStore: ObservableObject {
    static let shared = FontLibraryStore()
    @Published private(set) var imported: [ImportedFont] = []
    @Published var lastError: String?

    private var fontsDir: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Fonts", isDirectory: true)
    }
    private let storeKey = "fontLibrary.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let decoded = try? JSONDecoder().decode([ImportedFont].self, from: data) {
            imported = decoded
        }
        registerAll()
    }

    /// 注册单个字体文件：成功/已注册(105)返回 nil，其余失败返回
    /// 错误文案（补-16：旧版传 nil error 吞掉失败，库里躺不可用
    /// 字体、弹幕/字幕选了也不生效且无任何提示）。
    private func registerFont(at url: URL) -> String? {
        var unmanagedError: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &unmanagedError) {
            return nil
        }
        guard let error = unmanagedError?.takeRetainedValue() else {
            return "字体注册失败（无错误详情）：\(url.lastPathComponent)"
        }
        // kCTFontManagerErrorAlreadyRegistered=105：重复注册属正常
        if CFErrorGetCode(error) == 105 { return nil }
        return "字体注册失败：\(CFErrorCopyDescription(error) as String)"
    }

    /// 启动/进播放前注册全部导入字体；真失败回显 lastError 不吞。
    func registerAll() {
        for font in imported {
            let url = fontsDir.appendingPathComponent(font.fileName)
            guard FileManager.default.fileExists(atPath: url.path) else {
                lastError = "导入字体文件丢失：\(font.displayName)"
                continue
            }
            if let message = registerFont(at: url) {
                lastError = message
                NSLog("[FontLibrary] %@", message)
            }
        }
    }

    /// 弹幕面板/字体库共用候选：系统预置 + 导入字体（去重保首条）。
    var allChoices: [(String, String)] {
        var seen = Set<String>()
        var out: [(String, String)] = []
        for choice in DanmakuController.fontChoices + imported.map({ ($0.postScriptName, $0.displayName) }) {
            if seen.insert(choice.0).inserted { out.append(choice) }
        }
        return out
    }

    func importFont(from picked: URL) {
        lastError = nil
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.createDirectory(at: fontsDir, withIntermediateDirectories: true)
            let ext = picked.pathExtension.lowercased()
            guard ["ttf", "otf", "ttc"].contains(ext) else {
                lastError = "只支持 ttf / otf / ttc 字体文件"
                return
            }
            // 先解析 PostScript 名，解析不出不落盘，避免库里躺不可用文件
            guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(picked as CFURL) as? [CTFontDescriptor],
                  let first = descriptors.first,
                  let psName = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String,
                  !psName.isEmpty else {
                lastError = "无法解析该字体文件，未导入"
                return
            }
            let display = (CTFontDescriptorCopyAttribute(first, kCTFontDisplayNameAttribute) as? String)
                ?? picked.deletingPathExtension().lastPathComponent
            let destName = psName.replacingOccurrences(of: "/", with: "_") + "." + ext
            let dest = fontsDir.appendingPathComponent(destName)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: picked, to: dest)
            // 注册失败不入库不选中（补-16）：旧版吞 error 照样入库
            // 并选中 danmakuFontName，弹幕/字幕静默回落系统字体。
            if let message = registerFont(at: dest) {
                try? FileManager.default.removeItem(at: dest)
                lastError = message
                NSLog("[FontLibrary] %@", message)
                return
            }
            imported.removeAll { $0.postScriptName == psName }
            imported.insert(ImportedFont(fileName: destName, postScriptName: psName,
                                         displayName: display), at: 0)
            persist()
            // 导入即选中（与 Rex 字体库行为一致），弹幕面板同步生效
            UserDefaults.standard.set(psName, forKey: "danmakuFontName")
        } catch {
            lastError = "导入失败：\(error.localizedDescription)"
        }
    }

    func delete(_ font: ImportedFont) {
        let url = fontsDir.appendingPathComponent(font.fileName)
        CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
        try? FileManager.default.removeItem(at: url)
        imported.removeAll { $0.postScriptName == font.postScriptName }
        persist()
        // 删的是当前选中字体则回系统，避免弹幕引用已删字体
        if UserDefaults.standard.string(forKey: "danmakuFontName") == font.postScriptName {
            UserDefaults.standard.set("", forKey: "danmakuFontName")
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(imported) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
    }
}

struct FontLibraryView: View {
    @ObservedObject private var store = FontLibraryStore.shared
    @AppStorage("danmakuFontName") private var selected = ""
    @State private var importing = false

    var body: some View {
        List {
            if let err = store.lastError {
                Section { Text(err).font(.footnote).foregroundStyle(.red) }
            }
            Section("系统字体") {
                ForEach(DanmakuController.fontChoices, id: \.0) { choice in
                    fontRow(name: choice.0, label: choice.1)
                }
            }
            Section("导入字体") {
                if store.imported.isEmpty {
                    Text("还没有导入字体。导入 ttf/otf 后弹幕与字幕可选用。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(store.imported) { font in
                    fontRow(name: font.postScriptName, label: font.displayName)
                        .swipeActions {
                            Button("删除", role: .destructive) { store.delete(font) }
                        }
                }
                Button {
                    importing = true
                } label: {
                    Label("导入字体文件", systemImage: "plus.circle")
                }
            }
        }
        .navigationTitle("字体库")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.font] + ["ttf", "otf", "ttc"].compactMap {
                          UTType(filenameExtension: $0)
                      }) { result in
            if case .success(let url) = result { store.importFont(from: url) }
        }
        .onAppear { store.registerAll() }
    }

    private func fontRow(name: String, label: String) -> some View {
        Button {
            selected = name
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).foregroundStyle(.primary)
                    Text("弹幕字幕预览 Aa 123")
                        .font(name.isEmpty ? .body : .custom(name, size: 17))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if selected == name {
                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                }
            }
        }
    }
}

// MARK: - 播放锁定钮（Rex：左中毛玻璃，锁后只留解锁，吞全部触摸）

/// 内核面板/倍速开合信号：FSKit/AetherKit（独立 target，字面同名）、
/// AV 面（Views2 MerlinPlayerView）与 Views2 宿主弹幕面板开面板时
/// 发，宿主 PlayerLockOverlay 收到后撤下边缘条/锁定钮，不压右抽屉
/// 面板（监工 FAIL：锁定钮/音量边缘条压面板、面板右缘竖滑被音量
/// 条抢）。App.swift 路弹幕面板同法发信号（source="danmaku-app"
/// 独立来源防与 Views2 宿主互相覆盖，13:19 残留收口）。
/// 控制层显隐信号：三内核 showControls 变化时发，宿主锁定钮跟随
/// 控制层显隐（2026-12-21 真机：控制层隐藏后锁钮独自常驻画面，
/// 直播截图+录屏 119s 实锤）。已锁定例外：解锁钮必须留。
enum PlayerControlsSignal {
    static let name = Notification.Name("MerlinPlayerControlsVisible")
    static func post(visible: Bool) {
        NotificationCenter.default.post(name: name, object: nil,
                                        userInfo: ["visible": visible])
    }
}

enum PlayerPanelSignal {
    static let name = Notification.Name("MerlinPlayerPanelOpen")
    static func post(source: String, open: Bool) {
        NotificationCenter.default.post(name: name, object: nil,
                                        userInfo: ["source": source, "open": open])
    }
}

struct PlayerLockOverlay: View {
    /// false=只挂系统音量桥（取流/探测/报错/退出期）：锁钮、边缘条、
    /// 锁定吞触摸全撤，但桥整页常驻，实体音量键不触发灵动岛 HUD
    /// （监工 FAIL F2：旧版宿主整 overlay 门控，取流/探测期桥未挂）。
    /// 宿主须常挂本视图只翻此位，勿条件挂载——条件挂载会换桥实例。
    var interactive: Bool = true
    init(interactive: Bool = true) { self.interactive = interactive }
    @AppStorage("gesture.lockButton") private var lockEnabled = true
    @AppStorage("gesture.brightnessVolume") private var brightnessVolume = true
    @State private var locked = false
    // 宿主层亮度/音量边缘条状态（Aether/FS 内层无竖滑手势，见下）
    @State private var stripHint: String?
    @State private var stripStartBrightness: CGFloat?
    // 补-16：本页首次亮度拖动前的系统亮度，退出播放页恢复；
    // 面板开/锁定/开关关只清拖动态不清此值（仍在页内不恢复）。
    @State private var brightnessBeforeStrip: CGFloat?
    @State private var stripStartVolume: Float?
    // 面板开合来源集（fs/av/aether/danmaku/danmaku-app）：任一来源开着就撤边缘条/锁定钮；
    // 切内核旧面消失发 open=false 只清自己来源，不误清新面。
    @State private var panelSources: Set<String> = []
    // 控制层显隐（内核信号）：默认显，进页内核 onAppear 补发当前态
    @State private var controlsVisible = true
    // 边缘条提示代次：旧拖动结束的延时清提示不得清掉新拖动的提示
    @State private var stripHintGen = 0
    private var panelOpen: Bool { !panelSources.isEmpty }

    private var effectivelyLocked: Bool { locked && lockEnabled }

    var body: some View {
        ZStack {
            // 亮度/音量宿主门控：AetherKit/FSKit 内层只有双击+横滑，
            // 无竖滑亮度/音量（AV 路在 Views2 内层已接）。宿主覆盖层
            // 左右边缘条补同等效果：左条竖滑亮度、右条竖滑系统音量，
            // 开关关/锁定时整条撤下不挡触摸。条宽 30、上避顶栏
            // 110、下避底栏 190，中间区域手势仍归内层（横滑/双击/
            // 单击显隐不受影响）。AV 路边缘条与内层左/右半屏竖滑
            // 同效（亮度同值；音量边缘条改系统音量、内层改播放器
            // 音量，两者叠加关系未真机验，见交付报告残留）。
            if interactive && brightnessVolume && !effectivelyLocked && !panelOpen {
                HStack(spacing: 0) {
                    brightnessStrip
                    Spacer()
                    volumeStrip
                }
                .padding(.top, 110)
                .padding(.bottom, 190)
            }
            // 系统音量桥常驻挂载（真机：旧版只在边缘条显时挂，面板开/
            // 锁定/开关关时桥被撤，实体音量键触发灵动岛系统音量条）。
            // MPVolumeView 在层级内即抑制系统 HUD，整页播放期间不撤。
            SystemVolumeBridge()
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
            if interactive && effectivelyLocked {
                // 锁定时整屏吞触摸：控制层/手势/底栏全不可点，只留解锁钮；
                // 非交互期（取流/报错）不吞，等待页取消/重试须可点
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { }
                    .gesture(DragGesture(minimumDistance: 0).onChanged { _ in })
            }
            if interactive, let stripHint {
                Text(stripHint)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                    .offset(y: -110)
                    .allowsHitTesting(false)
            }
            // 面板开时锁定钮撤下不压面板；已锁定时面板本就打不开，
            // 若开面板后被锁，解锁钮必须留（effectivelyLocked 例外）
            if interactive && lockEnabled && (!panelOpen || effectivelyLocked)
                && (controlsVisible || effectivelyLocked) {
                VStack {
                    Spacer()
                    HStack {
                        Button {
                            locked.toggle()
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        } label: {
                            Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .accessibilityLabel(locked ? "解锁" : "锁定")
                        Spacer()
                    }
                    .padding(.leading, max(14, (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.first { $0.isKeyWindow }?.safeAreaInsets.left ?? 0) + 14))
                    Spacer()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PlayerControlsSignal.name)) { note in
            if let visible = note.userInfo?["visible"] as? Bool {
                withAnimation(Theme.Motion.base) { controlsVisible = visible }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PlayerPanelSignal.name)) { note in
            guard let source = note.userInfo?["source"] as? String,
                  let open = note.userInfo?["open"] as? Bool else { return }
            if open { panelSources.insert(source) } else { panelSources.remove(source) }
            if panelOpen { resetStrips() }
        }
        // 开关关/锁定/面板开时边缘条整条撤下：拖动中被撤 onEnded 可能
        // 不回调，起点残留会让下次拖动从旧值跳变，清起点与提示
        .onChange(of: interactive) { on in if !on { resetStrips() } }
        .onChange(of: brightnessVolume) { on in if !on { resetStrips() } }
        .onChange(of: effectivelyLocked) { lockedNow in if lockedNow { resetStrips() } }
        .onDisappear {
            // 退出恢复拖动前亮度（补-16）：旧版改了系统亮度不还原，
            // 出播放器整个系统都停在拖动值。
            if let original = brightnessBeforeStrip {
                UIScreen.main.brightness = original
                brightnessBeforeStrip = nil
            }
            resetStrips()
        }
    }

    private func resetStrips() {
        stripStartBrightness = nil
        stripStartVolume = nil
        stripHint = nil
        stripHintGen += 1
    }

    private func scheduleStripHintClear() {
        stripHintGen += 1
        let gen = stripHintGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if stripHintGen == gen { stripHint = nil }
        }
    }

    private var brightnessStrip: some View {
        Color.clear
            .frame(width: 30)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 8)
                .onChanged { value in
                    if brightnessBeforeStrip == nil {
                        brightnessBeforeStrip = UIScreen.main.brightness
                    }
                    if stripStartBrightness == nil {
                        stripStartBrightness = UIScreen.main.brightness
                    }
                    let start = stripStartBrightness ?? UIScreen.main.brightness
                    UIScreen.main.brightness = min(1, max(0, start - value.translation.height / 300))
                    stripHint = "亮度 \(Int(UIScreen.main.brightness * 100))%"
                }
                .onEnded { _ in
                    stripStartBrightness = nil
                    scheduleStripHintClear()
                })
            .accessibilityLabel("亮度调节区，上下滑动")
    }

    private var volumeStrip: some View {
        ZStack {
            // 小窗/竖屏矮高：胶囊顶灵动岛区，隐藏视觉只留手势
            if UIScreen.main.bounds.height >= 480 && stripHint != nil {
            Capsule().fill(.white.opacity(0.18)).frame(width: 5, height: 120)
            Capsule().fill(.white.opacity(0.85))
                .frame(width: 5, height: 120 * CGFloat(AVAudioSession.sharedInstance().outputVolume))
                .frame(height: 120, alignment: .bottom)
            }
        }
            .frame(width: 30)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 8)
                .onChanged { value in
                    if stripStartVolume == nil {
                        stripStartVolume = AVAudioSession.sharedInstance().outputVolume
                    }
                    let start = stripStartVolume ?? AVAudioSession.sharedInstance().outputVolume
                    let target = min(1, max(0, start - Float(value.translation.height) / 300))
                    // 桥 slider 未挂上时写值是 no-op：不报假音量百分比
                    stripHint = SystemVolumeBridge.setVolume(target)
                        ? "音量 \(Int(target * 100))%" : "音量调节暂不可用"
                }
                .onEnded { _ in
                    stripStartVolume = nil
                    scheduleStripHintClear()
                })
            .accessibilityLabel("音量调节区，上下滑动")
    }
}

/// 系统音量写入桥：iOS 无公开 API 直接设系统音量，标准做法是
/// MPVolumeView 内的 UISlider 写值（同时抑制系统音量 HUD）。
/// 桥视图 1x1 近透明挂在覆盖层内，slider 弱引用存静态槽。
struct SystemVolumeBridge: UIViewRepresentable {
    // 多桥并存（播放页桥+根层小窗桥）按实例登记栈：后挂载
    // 优先，卸载交还上一实例（监工① FAIL-3：静态单槽被根桥
    // 覆盖后退小窗变 nil，播放页音量写值 no-op）
    private static var sliders: [WeakSlider] = []
    private final class WeakSlider {
        weak var slider: UISlider?
        init(_ s: UISlider?) { slider = s }
    }
    private static func register(_ s: UISlider?) {
        guard let s else { return }
        sliders.removeAll { $0.slider == nil || $0.slider === s }
        sliders.append(WeakSlider(s))
    }
    private static func unregister(_ view: MPVolumeView) {
        let mine = view.subviews.compactMap { $0 as? UISlider }.first
        sliders.removeAll { $0.slider == nil || $0.slider === mine }
    }

    @discardableResult
    static func setVolume(_ value: Float) -> Bool {
        sliders.removeAll { $0.slider == nil }
        guard let slider = sliders.last?.slider else { return false }
        slider.value = value
        return true
    }

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.showsRouteButton = false
        Self.register(view.subviews.compactMap { $0 as? UISlider }.first)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            Self.register(view.subviews.compactMap { $0 as? UISlider }.first)
        }
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        Self.register(uiView.subviews.compactMap { $0 as? UISlider }.first)
    }

    static func dismantleUIView(_ uiView: MPVolumeView,
                                coordinator: ()) {
        unregister(uiView)
    }
}

// MARK: - 小组件页（继续观看/待看/历史活数据卡片，靠齐 Rex 小组件页形态）

struct WidgetsView: View {
    @ObservedObject private var history = HistoryStore.shared
    @ObservedObject private var watchlist = WatchlistStore.shared

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                widgetCard(title: "继续观看", icon: "play.circle.fill",
                           empty: history.entries.isEmpty ? "暂无观看记录" : nil) {
                    ForEach(history.entries.prefix(5)) { e in
                        HStack(spacing: 12) {
                            PosterImage(urlString: e.poster)
                                .frame(width: 40, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(e.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                if let f = history.progressFraction(e) {
                                    Capsule().fill(Theme.accentSoft)
                                        .frame(height: 4)
                                        .overlay(alignment: .leading) {
                                            GeometryReader { geo in
                                                Capsule().fill(Theme.accent)
                                                    .frame(width: max(4, geo.size.width * f), height: 4)
                                            }
                                        }
                                }
                            }
                        }
                    }
                }
                widgetCard(title: "待看", icon: "bookmark.fill",
                           empty: (watchlist.items.isEmpty && watchlist.titles.isEmpty)
                               ? "待看是空的" : nil) {
                    ForEach(watchlist.items.prefix(5)) { item in
                        NavigationLink { TMDBDetailView(item: item) } label: {
                            HStack(spacing: 12) {
                                PosterImage(urlString: item.posterURL)
                                    .frame(width: 40, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.displayTitle)
                                        .font(.subheadline.weight(.medium)).lineLimit(2)
                                        .foregroundStyle(.primary)
                                    Text(item.year).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(watchlist.titles.prefix(5), id: \.self) { t in
                        Text(t).font(.subheadline).lineLimit(1)
                    }
                }
                Text("桌面小组件需系统扩展签名，当前为应用内小组件页，数据与首页/待看同源实时更新。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("小组件")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func widgetCard<Content: View>(title: String, icon: String, empty: String?,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon).font(.headline)
            if let empty {
                Text(empty).font(.subheadline).foregroundStyle(.secondary)
            } else {
                content()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
    }
}

// MARK: - 榜单（TMDB 趋势/高分，编号排行行）

struct RankingView: View {
    @State private var tab = 0
    @State private var items: [TMDBItem] = []
    @State private var loading = false
    @State private var error: String?
    @State private var loadGen = 0

    private let tabs: [(String, String)] = [
        ("今日趋势", "trending/all/day?"),
        ("本周趋势", "trending/all/week?"),
        ("电影高分", "movie/top_rated?"),
        ("剧集高分", "tv/top_rated?"),
        ("热门电影", "movie/popular?"),
        ("热门剧集", "tv/popular?"),
    ]

    var body: some View {
        // 宿主统一：榜单旧版自写背景/标题、内层无钉宽，tab 横滚+
        // List 行宽子视图可居中溢出整页裁；迁 DetailHost 非沉浸
        // 变体，父提案定宽/detailPageWidth/硬裁与四详情同一单源
        DetailHost(backdropURL: nil, title: "榜单", immersive: false) {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(tabs.enumerated()), id: \.offset) { idx, t in
                        Button(t.0) { tab = idx }
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(tab == idx ? AnyShapeStyle(Theme.accent)
                                        : AnyShapeStyle(Theme.accentSoft), in: Capsule())
                            .foregroundStyle(tab == idx ? .white : .primary)
                    }
                }
                .padding(.vertical, 10)
                .horizontalScrollSnapLayout()
            }
            .horizontalScrollSnap(inset: 16)
            if loading && items.isEmpty {
                Spacer()
                ProgressView().controlSize(.large)
                Spacer()
            } else if let error, items.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
                Spacer()
            } else {
                List(Array(items.enumerated()), id: \.element.id) { idx, item in
                    NavigationLink { TMDBDetailView(item: item) } label: {
                        HStack(spacing: 12) {
                            Text("\(idx + 1)")
                                .font(.title3.bold().monospacedDigit())
                                .foregroundStyle(idx < 3 ? Theme.accent : .secondary)
                                .frame(width: 34)
                            PosterImage(urlString: item.posterURL)
                                .frame(width: 44, height: 62)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.displayTitle).font(.headline).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                HStack(spacing: 8) {
                                    if let v = item.vote_average, v > 0 {
                                        Text(String(format: "★ %.1f", v))
                                    }
                                    if !item.year.isEmpty { Text(item.year) }
                                    if let p = item.popularity, p > 0 {
                                        Text(String(format: "热度 %.0f", p))
                                    }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.tail)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .refreshable { await load() }
            }
        }
        .detailPageWidth()
        }
        .task(id: tab) { await load() }
    }

    private func load() async {
        let key = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
        guard !key.isEmpty else {
            error = "榜单需要 TMDB API Key（设置 → TMDB）"
            items = []
            return
        }
        loadGen += 1
        let gen = loadGen
        loading = true
        error = nil
        do {
            var comps = URLComponents(string: "https://api.themoviedb.org/3/" + tabs[tab].1)!
            comps.queryItems = (comps.queryItems ?? []) + [
                URLQueryItem(name: "api_key", value: key),
                URLQueryItem(name: "language", value: "zh-CN"),
            ]
            guard let url = comps.url else { throw JSError.message("榜单地址无效") }
            let (data, resp) = try await URLSession.shared.data(from: url)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                throw JSError.message("TMDB 请求失败 HTTP \(http.statusCode)，检查 Key")
            }
            let decoded = try JSONDecoder().decode(TMDBResponse.self, from: data)
            guard gen == loadGen else { return }
            items = decoded.results
        } catch {
            guard gen == loadGen else { return }
            self.error = error.localizedDescription
        }
        if gen == loadGen { loading = false }
    }
}

// MARK: - 设置深层（画面/HDR/预缓冲/操控手势，全部接真 key 不做死开关）

struct DeepSettingsView: View {
    @AppStorage(SettingsKey.hdrToSDR) private var hdrToSDR = true
    @AppStorage(SettingsKey.aspectFill) private var aspectFill = false
    @AppStorage(SettingsKey.bufferSeconds) private var bufferSeconds = 60.0
    @AppStorage(SettingsKey.nextEpisodePreload) private var nextPreload = true
    @AppStorage("gesture.lockButton") private var lockButton = true
    @AppStorage("gesture.doubleTap") private var doubleTap = true
    @AppStorage("gesture.brightnessVolume") private var brightnessVolume = true
    @AppStorage("gesture.horizontalSeek") private var horizontalSeek = true
    @AppStorage("gesture.longPress") private var longPress = true
    @AppStorage("gesture.longPressRate") private var longPressRate = 2.0
    @AppStorage("chrome.showQuality") private var showQuality = true
    @AppStorage("chrome.showEpisodes") private var showEpisodes = true
    @AppStorage("chrome.showSpeed") private var showSpeedBtn = true
    @AppStorage("chrome.showNext") private var showNext = true
    @AppStorage("chrome.showFullscreen") private var showFullscreen = true
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("controlHide") private var controlHide = 5

    var body: some View {
        Form {
            Section("画面与 HDR") {
                Picker("HDR 动态映射", selection: $hdrToSDR) {
                    Text("映射转 SDR").tag(true)
                    Text("原样直出").tag(false)
                }
                Text("HDR10 走 FSPlayer 正规色调+色域映射转 SDR，杜比视界保留原样走 Aether；播放中切换即时重路由（短暂重新起播）。")
                    .font(.footnote).foregroundStyle(.secondary)
                Picker("默认画面模式", selection: $aspectFill) {
                    Text("适应").tag(false)
                    Text("填充").tag(true)
                }
            }
            Section("预缓冲") {
                HStack {
                    Text("预缓冲时长")
                    Spacer()
                    Text("\(Int(bufferSeconds)) 秒").foregroundStyle(.secondary)
                }
                Slider(value: $bufferSeconds, in: 5...120, step: 5)
                Toggle("下一集预加载", isOn: $nextPreload)
                Text("预缓冲作用于 Aether/AVPlayer 前向缓冲与 FSPlayer 字节上限试接；下一集预加载低电量/严重发热自动停。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("操控手势") {
                Toggle("锁定按钮", isOn: $lockButton)
                Toggle("双击暂停/播放", isOn: $doubleTap)
                Toggle("上下滑亮度/音量", isOn: $brightnessVolume)
                Toggle("横滑进度", isOn: $horizontalSeek)
                Toggle("长按倍速", isOn: $longPress)
                Picker("长按倍速档", selection: $longPressRate) {
                    Text("1.5x").tag(1.5)
                    Text("2x").tag(2.0)
                    Text("2.5x").tag(2.5)
                    Text("3x").tag(3.0)
                }
                .disabled(!longPress)
                Stepper("快进/快退 \(seekSeconds) 秒", value: $seekSeconds, in: 5...60, step: 5)
                Stepper("控制栏自动隐藏 \(controlHide) 秒", value: $controlHide, in: 2...15)
                Text("锁定后整屏触摸被吞，只留左中解锁钮，防误触。亮度/音量在 Aether/FS 为左右边缘竖滑区，FS/AV/Aether/弹幕面板打开时边缘条与锁定钮自动撤下。双击/横滑/长按倍速开关作用于 AV/Aether/FS 三内核内层，长按期间临时倍速、松手恢复，直播不生效。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("底栏按钮") {
                Toggle("线路", isOn: $showQuality)
                Toggle("选集", isOn: $showEpisodes)
                Toggle("倍速", isOn: $showSpeedBtn)
                Toggle("下一集", isOn: $showNext)
                Toggle("全屏", isOn: $showFullscreen)
                Text("关掉只藏底栏（全屏含顶栏宽屏钮），功能保留在播放页「更多」面板；直播下选集/倍速/下一集照旧隐藏。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("字体与组件") {
                NavigationLink("字体库") { FontLibraryView() }
                NavigationLink("小组件") { WidgetsView() }
                NavigationLink("榜单") { RankingView() }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("播放与画面")
        .navigationBarTitleDisplayMode(.inline)
    }
}
