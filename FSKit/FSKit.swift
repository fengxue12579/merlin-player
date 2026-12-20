import AVKit
import Network
import QuartzCore
import SwiftUI
import UIKit
@_implementationOnly import FSPlayer

// P1-8 断网监听（FSKit 独立 target 不能引主模块/AetherKit，同
// AetherNetworkMonitor 口径）：断网置 isDown 抑制看门狗误判降档，
// 恢复后看门狗重新计时。不标 @MainActor 免 @StateObject 初始化并发错。
private final class FSNetworkMonitor: ObservableObject, @unchecked Sendable {
    @Published private(set) var isDown = false
    private var monitor: NWPathMonitor?
    func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        monitor = m
        m.pathUpdateHandler = { [weak self] path in
            let down = path.status != .satisfied
            Task { @MainActor in
                guard let self, down != self.isDown else { return }
                self.isDown = down
            }
        }
        m.start(queue: DispatchQueue(label: "merlin.fs.pathmonitor"))
    }
    func stop() { monitor?.cancel(); monitor = nil }
}

// FSPlayer 隔离层（同 AetherKit 形态）：App 侧只见工厂函数，
// FSPlayer 的 FFmpeg 与 Aether 改名库分 framework 共存。真机已验看剧AI海外线可播（2026-12-19）。
// 控制层与 Aether 同规格：顶栏一行/中央56/底栏进度+pill固定顺序/五面板同 SidePanel/
// 手势同阈值/自动隐藏同守卫。API 全部对照 FSPlayer 1.1.5 头文件
// （FSMediaPlayback.h/FSPlayer.h/FSMonitor.h，IPA 内 Headers 实查）：
// playbackRate/scalingMode/naturalSize/loadThenActiveSubtitle/loadSubtitlesOnly/
// exchangeSelectedStream/closeCurrentStream/monitor.mediaMeta/PiP 五件套/通知。
public struct FSExternalSubtitle {
    public var url: URL
    public var label: String?
    public var headers: [String: String]?
    public init(url: URL, label: String? = nil, headers: [String: String]? = nil) {
        self.url = url; self.label = label; self.headers = headers
    }
}

@MainActor public func makeFSPlayerTrialView(
    url: URL, headers: [String: String],
    onClose: @escaping () -> Void = {},
    onFullscreen: @escaping () -> Void = {},
    title: String = "",
    episodeNames: [String] = [], currentEpisode: Int = 0,
    onSelectEpisode: ((Int) -> Void)? = nil,
    variantLabels: [String] = [], currentVariant: Int = 0,
    onSelectVariant: ((Int) -> Void)? = nil,
    onNext: (() -> Void)? = nil,
    isLive: Bool = false, currentKernel: String = "fsplayer",
    danmakuOn: Bool = true, danmakuCount: Int = 0,
    onToggleDanmaku: ((Bool) -> Void)? = nil,
    onOpenDanmakuPanel: (() -> Void)? = nil,
    externalSubtitles: [FSExternalSubtitle] = [],
    onKernel: @escaping (String) -> Void,
    onTime: @escaping (Double) -> Void,
    onPlayingChange: @escaping (Bool) -> Void = { _ in },
    onRateChange: ((Double) -> Void)? = nil,
    onVideoSize: ((CGSize) -> Void)? = nil,
    startAt: Double = 0,
    onMarkIntro: ((Double) -> Void)? = nil,
    onMarkOutro: ((Double) -> Void)? = nil,
    onResetSkip: (() -> Void)? = nil,
    skipOutro: Double = 0,
    // 自动回退出口：宿主按 URL 防环后才传入；nil 时失败落错误页手动选，不静默换内核
    onFailure: ((String) -> Void)? = nil,
    // P1-播4：与宿主 onTime 落盘同 key，PiP session 退页后周期落盘
    progressKey: String = "",
    // 杜比视界进 FS 的唯一放行：宿主本集显性手动选 FS。自动/粘性/
    // 回退误入时 FS 内检出杜比视频轨即 autoFail 回宿主落 AV/Aether
    allowDolbyVision: Bool = false
) -> AnyView {
    var v = FSPlayerTrialView(url: url, headers: headers, title: title, isLive: isLive,
                              startAt: startAt, onClose: onClose, onKernel: onKernel, onTime: onTime,
                              onPlayingChange: onPlayingChange)
    v.onFullscreen = onFullscreen
    v.episodeNames = episodeNames; v.currentEpisode = currentEpisode
    v.onSelectEpisode = onSelectEpisode
    v.variantLabels = variantLabels; v.currentVariant = currentVariant
    v.onSelectVariant = onSelectVariant
    v.onNext = onNext; v.currentKernel = currentKernel
    v.danmakuOn = danmakuOn; v.danmakuCount = danmakuCount
    v.onToggleDanmaku = onToggleDanmaku; v.onOpenDanmakuPanel = onOpenDanmakuPanel
    v.externalSubtitles = externalSubtitles
    v.onVideoSize = onVideoSize
    v.onRateChange = onRateChange
    v.onMarkIntro = onMarkIntro; v.onMarkOutro = onMarkOutro; v.onResetSkip = onResetSkip
    v.skipOutro = skipOutro; v.onFailure = onFailure
    v.progressKey = progressKey
    v.allowDolbyVision = allowDolbyVision
    return AnyView(v)
}

private enum FSTheme {
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)
    static let accentSoft = Color(red: 0.45, green: 0.35, blue: 0.95).opacity(0.12)
    static let live = Color(red: 1, green: 0.23, blue: 0.19)
    enum Radius { static let m: CGFloat = 12; static let l: CGFloat = 16 }
    enum Space { static let s: CGFloat = 8; static let m: CGFloat = 16 }
    enum Motion {
        static let fast = Animation.easeOut(duration: 0.16)
        static let base = Animation.spring(response: 0.34, dampingFraction: 0.86)
        static let drawer = Animation.easeOut(duration: 0.28)
    }
}

private struct FSPressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(FSTheme.Motion.base, value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
    }
}

// 等待屏小组件（补-06+13/17）：独立 target 不能引主模块
// PixelWaitBar/WaitStageText，此处复制同规格小视图。
/// 像素条：7 个小方块依次点亮（accent），未亮 accentSoft，替菊花。
private struct FSPixelWaitBar: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.18)) { ctx in
            let lit = Int(ctx.date.timeIntervalSinceReferenceDate / 0.18) % 8
            HStack(spacing: 5) {
                ForEach(0..<7, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(i < lit ? FSTheme.accent : FSTheme.accentSoft)
                        .frame(width: 9, height: 9)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(FSTheme.accentSoft, in: Capsule())
        }
        .accessibilityLabel("加载中")
    }
}
/// 当前等待段 + 本段已等待秒（补-17）。
private struct FSWaitStageText: View {
    let stage: String
    let since: Date
    var body: some View {
        if !stage.isEmpty {
            TimelineView(.periodic(from: since, by: 1)) { ctx in
                Text("\(stage) · 本段 \(max(0, Int(ctx.date.timeIntervalSince(since)))) 秒")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }
}

private struct FSTrack: Identifiable {
    var id: Int          // stream_idx，exchangeSelectedStream 入参
    var type: String     // audio / timedtext / video
    var label: String
}

private final class FSPlayerHolder {
    var player: FSPlayer?
    var hdrLogState: String? = nil  // HDR 映射置值日志去重（重申不刷屏）
    var surfaceDiagState: String? = nil  // 绿紫边诊断去重（同上）
    var surfaceDiagAt = Date.distantPast
    // 绿紫边硬化去重节流：签名（容器/尺寸/videoView/挂载点/
    // player/倍率/填充）不变时全树递归硬化至多 1 秒一次；
    // 签名变（晚建/重建 videoView、旋转改尺寸、切填充）立即
    // 硬化不被节流吞。FS 内部同 videoView 下换 metal 子层/
    // 重置属性签名不变，靠 1 秒周期重申兜（同诊断节流口径）。
    var surfaceHardenSignature: String? = nil
    var surfaceHardenAt = Date.distantPast
    // Metal colorspace 上次置值口径：只在开关变化/首帧强制时写，
    // 不每 poll 与 FS 内部逐帧置值互抢（改 colorspace 可触发
    // drawable 重分配，高频写即周期卡顿源）
    var hdrColorspaceApplied: Bool? = nil
    // HDR 转 SDR（设置 settings.hdrToSDR 默认开）：FSPlayer 头文件
    // FSVideoRenderingProtocol.allowHDRDirectDisplay，置 false 强制
    // Metal 渲染器 HDR→SDR 色调映射（官方文档口径）；关设置恢复直出。
    // 杜比视界免费版不支持 P5、走 Aether 路由；误入 FS 由
    // refreshTracks 杜比内检回宿主（allowDolbyVision 放行除外）。
    // prepare 后+updateUIView+pollLoop 周期重申：切集/重建渲染
    // 视图/FS 每帧重置后置值不丢，播放中改设置也即时生效；
    // 日志只在状态变化时打。
    func applyHDRMapping(forceColorspace: Bool = false) {
        guard let player else { return }
        let hdrToSDR = UserDefaults.standard.object(forKey: "settings.hdrToSDR") as? Bool ?? true
        // 自审P0：只认顶层view/layer，FS若是容器(渲染子视图在内)
        // 两处cast同时失败转SDR整体静默no-op。递归遍历子视图/子层
        // 找全部conforming view与CAMetalLayer逐个置值；值未变不写
        // （updateUIView高频重申，setter若重构管线即周期卡顿源）。
        var hdrViews: [FSVideoRenderingProtocol] = []
        var metalLayers: [CAMetalLayer] = []
        func walkView(_ v: UIView) {
            if let h = v as? FSVideoRenderingProtocol { hdrViews.append(h) }
            v.subviews.forEach(walkView)
        }
        func walkLayer(_ l: CALayer) {
            if let m = l as? CAMetalLayer { metalLayers.append(m) }
            l.sublayers?.forEach(walkLayer)
        }
        if let root = player.view { walkView(root); walkLayer(root.layer) }
        for h in hdrViews where h.allowHDRDirectDisplay != !hdrToSDR {
            h.allowHDRDirectDisplay = !hdrToSDR
        }
        let hdrView = hdrViews.first
        // FS 内嵌字幕由 FSPlayer 在其渲染视图内绘制，无字幕样式 API
        // 可调亮度（头文件实查无此接口，不编造）。宿主侧真杠杆是
        // CAMetalLayer EDR 呈现：转 SDR 时关 wantsExtendedDynamicRange
        // Content，整层按 SDR 呈现，字幕白位不再被 EDR 顶到超亮；
        // 关转 SDR 恢复 EDR 直出。FS 是否每帧重置此旗未证实，
        // updateUIView 每次重申，真机看日志 edr 值+字幕亮度对照。
        var edrState = "n/a"
        var colorspaceState = "n/a"
        if !metalLayers.isEmpty {
            for metal in metalLayers
            where metal.wantsExtendedDynamicRangeContent != !hdrToSDR {
                metal.wantsExtendedDynamicRangeContent = !hdrToSDR
            }
            edrState = metalLayers[0].wantsExtendedDynamicRangeContent ? "on" : "off"
            // 呈现色域与 EDR 同口径（2026-12-21 无变化根查补杠杆）：
            // 只关 EDR、层仍标 extendedLinearSRGB 时，系统仍按扩展
            // 范围合成，FS 色调映射后的 SDR 值被再抬亮、观感近无
            // 变化。转 SDR 标 sRGB、原样标 extendedLinearSRGB；
            // 只在开关变化/首帧强制时写（见 hdrColorspaceApplied）。
            // 边界：colorspace 只是呈现标签、不是色调映射本身，
            // FS shader 是否真映射仍须真机日志 conforms/allowDirect
            // +画面对照，未证实不报修好。
            if forceColorspace || hdrColorspaceApplied != hdrToSDR {
                let target = CGColorSpace(
                    name: hdrToSDR ? CGColorSpace.sRGB
                                   : CGColorSpace.extendedLinearSRGB)
                for metal in metalLayers
                where metal.colorspace?.name != target?.name {
                    metal.colorspace = target
                }
                hdrColorspaceApplied = hdrToSDR
            }
            colorspaceState = metalLayers[0].colorspace?.name as String? ?? "nil"
        }
        let state = "hdrToSDR=\(hdrToSDR ? "on" : "off") conforms=\(hdrView != nil ? "yes" : "NO")"
            + " allowDirect=\(hdrView.map { $0.allowHDRDirectDisplay ? "yes" : "no" } ?? "n/a")"
            + " edr=\(edrState) cs=\(colorspaceState)"
            + " view=\(player.view.map { NSStringFromClass($0.classForCoder) } ?? "nil")"
            + " hdrViews=\(hdrViews.count) metal=\(metalLayers.count)"
            + " player=\(ObjectIdentifier(player).hashValue)"
        if hdrLogState != state {
            hdrLogState = state
            NSLog("[HDR] %@", state)
        }
    }

    func shutdown() {
        player?.stop()
        player?.shutdown()
        player = nil
    }
}

// PiP 期间视图消失不杀播放器：静态持有，退出 PiP/关闭时释放
private enum FSPiPSession {
    static var holder: FSPlayerHolder?
    // 代次：切集/切档新视图出现即递增，旧视图退场待起的小窗作废，防双播
    static var generation = 0
    // P1-播4 PiP 进度落盘：退页后视图 pollLoop 已停、宿主 onTime 不再
    // 回调（Emby 默认 FS，小窗续播同样丢进度），由 session 周期落盘。
    // FS 无 PiP delegate 出口：周期任务查 isPictureInPictureActive，
    // 关窗后存最后位置自停（不 shutdown 播放器，保持既有持有行为）。
    static var progressKey: String = ""
    static var progressIsLive = false
    private static var progressTask: Task<Void, Never>?

    static func saveProgressSnapshot() {
        guard !progressIsLive, !progressKey.isEmpty, let p = holder?.player,
              UserDefaults.standard.object(forKey: "settings.rememberProgress") as? Bool ?? true
        else { return }
        let pos = p.currentPlaybackTime
        guard pos.isFinite, pos > 5 else { return }
        var dict = UserDefaults.standard.dictionary(forKey: "progress.v1") as? [String: Int] ?? [:]
        dict[progressKey] = Int(pos)
        UserDefaults.standard.set(dict, forKey: "progress.v1")
        var total = p.duration
        if total > 36_000 { total /= 1000 }
        if total.isFinite, total > 0 {
            var dd = UserDefaults.standard.dictionary(forKey: "progressDuration.v1") as? [String: Int] ?? [:]
            dd[progressKey] = Int(total)
            UserDefaults.standard.set(dd, forKey: "progressDuration.v1")
        }
    }
    static func startProgressSaving() {
        progressTask?.cancel()
        progressTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                saveProgressSnapshot()
                if holder?.player?.isPictureInPictureActive != true {
                    progressTask = nil   // 关小窗：已存最后位置，自停
                    return
                }
            }
        }
    }
    static func stopProgressSaving(save: Bool) {
        if save { saveProgressSnapshot() }
        progressTask?.cancel(); progressTask = nil
    }
}

private struct FSPlayerTrialView: View {
    let url: URL
    let headers: [String: String]
    let title: String
    let isLive: Bool
    let startAt: Double
    let onClose: () -> Void
    let onKernel: (String) -> Void
    let onTime: (Double) -> Void
    let onPlayingChange: (Bool) -> Void
    var onFullscreen: () -> Void = {}
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var currentKernel: String = "fsplayer"
    var danmakuOn: Bool = true
    var danmakuCount: Int = 0
    var onToggleDanmaku: ((Bool) -> Void)? = nil
    var onOpenDanmakuPanel: (() -> Void)? = nil
    var externalSubtitles: [FSExternalSubtitle] = []
    var onVideoSize: ((CGSize) -> Void)? = nil
    var onRateChange: ((Double) -> Void)? = nil
    var onMarkIntro: ((Double) -> Void)? = nil
    var onMarkOutro: ((Double) -> Void)? = nil
    var onResetSkip: (() -> Void)? = nil
    var skipOutro: Double = 0
    var onFailure: ((String) -> Void)? = nil
    var progressKey: String = ""   // P1-播4 PiP 落盘身份（同宿主 onTime key）
    var allowDolbyVision = false   // 仅宿主本集显性手动选 FS 时为 true

    @State private var holder = FSPlayerHolder()
    @State private var playing = true
    @State private var wantsPlayback = true
    // P1-播9 同款：用户在小窗暂停系统直停播放器、不走 togglePlay，
    // 不同步意图看门狗会把小窗暂停误判冻结自动回退杀小窗
    @State private var pipUserPaused = false
    @State private var pos: Double = 0
    @State private var dur: Double = 0
    @State private var showControls = true
    @State private var showSpeed = false
    @State private var panel: String? = nil
    @State private var scrubTime: Double? = nil
    @State private var scrubbing = false
    @State private var seekHintText: String? = nil
    @State private var rate: Float = 1
    @State private var aspectFill = false
    @State private var failed = false
    @State private var failMsg = ""
    @State private var sawPlaying = false
    @State private var sawFirstFrame = false
    @State private var retryResumeAt: Double? = nil
    @State private var loadElapsed = 0
    // 片C 中途停滞文案：首帧后进度冻结秒数（poll 写、≥4 显示缓冲层，
    // 看门狗点播15/直播8秒自动回退不变，文案只填回退前黑屏空白）
    @State private var stallElapsed = 0
    @State private var reloadTick = 0
    @State private var didSeekStart = false
    @State private var didSkipOutro = false
    @State private var didEnd = false
    @State private var fellBack = false
    @State private var closedExplicitly = false
    @State private var hideTask: Task<Void, Never>? = nil
    @StateObject private var networkMonitor = FSNetworkMonitor()
    // P1-8 首帧等待只累计未抑制的轮询 tick（0.5s/ tick）：PiP/后台/
    // 断网期间不累计，回前台/恢复后重新给满 30 秒宽限
    @State private var loadWaitSeconds = 0.0
    // P1-8 seek 合并：快速连 seek 只执行最后一次（代次作废旧任务）
    @State private var seekTask: Task<Void, Never>? = nil
    @State private var seekGeneration = 0
    @State private var seekPending = false
    // P0-3 续播等时长：prepared 后 dur 仍未知时的等待起点（超时兜底用）
    @State private var seekStartWaitSince: Date? = nil
    @State private var lastPosAdvance = Date()
    @State private var lastWatchPos: Double = 0
    @State private var videoSize: CGSize = .zero
    @State private var pipSupported = false
    @State private var tracks: [FSTrack] = []
    @State private var selectedAudio: Int? = nil
    @State private var selectedSubtitle: Int? = nil
    @State private var selectedExternal: Int? = nil
    @State private var mountedExternal = false
    @AppStorage("chrome.showCast") private var showCastBtn = true
    @AppStorage("chrome.showDanmaku") private var showDanmakuBtn = true
    @AppStorage("chrome.showPiP") private var showPiPBtn = true
    @AppStorage("chrome.showTracks") private var showTracksBtn = true
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("settings.autoSkip") private var autoSkip = true
    @AppStorage("settings.nextEpisodePreload") private var preloadNext = true
    // 手势开关与设置页/AetherKit/AV 路同 key（Extras DeepSettingsView）：
    // 关掉后本内层双击/横滑不再动作，单击显隐与按钮不受影响。
    // 旧版 FS 内层未接，设置关了 FS 仍双击暂停/横滑 seek（监工 FAIL）。
    @AppStorage("gesture.doubleTap") private var gestureDoubleTap = true
    @AppStorage("gesture.horizontalSeek") private var gestureHorizontalSeek = true
    // 靠齐3 底栏按钮可配 + 补-08 长按倍速（Extras 设置同 key，默认开/2x）
    @AppStorage("chrome.showQuality") private var showQualityBtn = true
    @AppStorage("chrome.showEpisodes") private var showEpisodesBtn = true
    @AppStorage("chrome.showSpeed") private var showSpeedBtn = true
    @AppStorage("chrome.showNext") private var showNextBtn = true
    @AppStorage("chrome.showFullscreen") private var showFullscreenBtn = true
    @AppStorage("gesture.longPress") private var gestureLongPress = true
    @AppStorage("gesture.longPressRate") private var gestureLongPressRate = 2.0
    @State private var longPressActive = false
    @State private var longPressEndedAt = Date.distantPast
    @State private var waitStage = ""
    @State private var waitStageSince = Date()
    @State private var dismissedIntro = false
    @State private var dismissedOutro = false
    @State private var introOverride: Double? = nil // 本页新标片头当场生效（宿主 UD key 与 showKey 可能不一）
    @State private var outroOverride: Double? = nil // 本页新标/重置片尾当场生效，不等父视图重建
    @State private var sawPastIntro = false
    private var showKey: String {
        title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
    }
    private var skipIntroMark: Double {
        introOverride ?? Double(UserDefaults.standard.integer(forKey: "skipIntro." + showKey))
    }
    private var effectiveSkipOutro: Double { outroOverride ?? skipOutro }
    // 直播形态兜底（与 RexOverlay 同口径，FSKit 独立 target 不能引
    // Models.LiveClassifier，此处同规则复刻）：宿主 isLive 之外再认
    // 流形态——rtmp/rtsp 恒直播；.flv/.m3u8 先按直播呈现、总时长
    // 实锤 >0 点播纠回（.flv 纠回含宿主按形态误报；宿主实锤 m3u8
    // DVR 窗口时长不纠回）。集数不参与；纯时长未知无形态证据不推
    // 直播。旧版 effectiveLive=isLive，无自报 m3u8/.flv 直播漏判，
    // 倍速钮可点真改速、选集/进度全显（监工 FAIL）。
    private var streamForm: (definite: Bool, flv: Bool, ambiguous: Bool) {
        let lower = url.absoluteString.lowercased()
        if lower.hasPrefix("rtmp://") || lower.hasPrefix("rtmps://")
            || lower.hasPrefix("rtsp://") { return (true, false, false) }
        let path = lower.split(whereSeparator: { $0 == "?" || $0 == "#" })
            .first.map(String.init) ?? lower
        if path.hasSuffix(".flv") { return (false, true, true) }
        if path.hasSuffix(".m3u8") { return (false, false, true) }
        return (false, false, false)
    }
    private var effectiveLive: Bool {
        let form = streamForm
        if form.definite { return true }
        let vodEvidence = dur > 0 && dur.isFinite
        if form.flv && vodEvidence { return false }
        if isLive { return true }
        return form.ambiguous && !vodEvidence && (pos > 0 || sawFirstFrame)
    }
    @State private var rateBeforeLive: Float? = nil // 直播锁存点播倍速，纠回点播恢复（不写 UD）
    // 直播恒适应防竖屏填充裁切（BUG-41），设置值保留不写 UD
    private var effectiveAspectFill: Bool { effectiveLive ? false : aspectFill }
    private func validNeedles(total: Double) -> (intro: Double?, outroStart: Double?) {
        guard total > 60, !effectiveLive else { return (nil, nil) }
        let intro = (skipIntroMark > 0 && skipIntroMark < total - 30) ? skipIntroMark : nil
        let outro = (effectiveSkipOutro > 0 && effectiveSkipOutro < total - 30) ? total - effectiveSkipOutro : nil
        if let intro, let outro, intro >= outro { return (intro, nil) }
        return (intro, outro)
    }
    @Environment(\.scenePhase) private var scenePhase
    @State private var myGeneration = 0
    // 自动画中画（P1-6）：与 Native/Aether 同开关 settings.autoPiP，默认开
    private var autoPiPEnabled: Bool {
        UserDefaults.standard.object(forKey: "settings.autoPiP") as? Bool ?? true
    }
    private func tryAutoPiP() {
        guard autoPiPEnabled, !closedExplicitly, !failed, sawPlaying,
              wantsPlayback, playing,
              let p = holder.player, !p.isPictureInPictureActive,
              p.isPictureInPictureSupported() else { return }
        _ = p.preparePictureInPictureController()
        if p.startPictureInPicture() {
            // P1-播4：切后台小窗期间 pollLoop 可能被挂起，session 周期落盘
            FSPiPSession.holder = holder
            FSPiPSession.progressKey = progressKey
            FSPiPSession.progressIsLive = effectiveLive
            FSPiPSession.startProgressSaving()
        }
    }

    // 补-17 当前等待段（真实信号分段）：播放器未建=解析，已建但
    // 时长/位置皆 0=连接，已有时长或位置仍无首帧=首帧，首帧后
    // 进度冻结=缓冲。FS 字幕由 FSPlayer 内绘、无样式 API（见
    // holder.applyHDRMapping 注释），靠齐2 字体在此层无接线点。
    private var currentWaitStage: String {
        if failed { return "" }
        if stallElapsed >= 4 { return "缓冲" }
        guard !sawFirstFrame else { return "" }
        if holder.player == nil { return "解析" }
        if dur <= 0 && pos <= 0 { return "连接" }
        return "首帧"
    }
    private func noteWaitStage(_ stage: String) {
        guard stage != waitStage else { return }
        if !waitStage.isEmpty {
            NSLog("[WaitStage] FS %@ elapsed=%.1fs -> %@", waitStage,
                  Date().timeIntervalSince(waitStageSince),
                  stage.isEmpty ? "done" : stage)
        }
        waitStage = stage
        waitStageSince = Date()
        if !stage.isEmpty { NSLog("[WaitStage] FS %@ start", stage) }
    }
    // 补-08 长按临时倍速：只改播放器倍速+上报宿主，不写 rate
    // 偏好/UD，松手恢复 rate；直播/面板/倍速浮层不生效。
    private func beginLongPressRate() {
        guard gestureLongPress, !effectiveLive, !longPressActive,
              panel == nil, !showSpeed, !failed else { return }
        longPressActive = true
        holder.player?.playbackRate = Float(gestureLongPressRate)
        onRateChange?(gestureLongPressRate)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    private func endLongPressRate() {
        guard longPressActive else { return }
        longPressActive = false
        longPressEndedAt = Date()
        let restore: Float = effectiveLive ? 1 : rate
        holder.player?.playbackRate = restore
        onRateChange?(Double(restore))
    }

    init(url: URL, headers: [String: String], title: String, isLive: Bool, startAt: Double,
         onClose: @escaping () -> Void, onKernel: @escaping (String) -> Void,
         onTime: @escaping (Double) -> Void, onPlayingChange: @escaping (Bool) -> Void) {
        self.url = url; self.headers = headers; self.title = title
        self.isLive = isLive; self.startAt = startAt
        self.onClose = onClose; self.onKernel = onKernel
        self.onTime = onTime; self.onPlayingChange = onPlayingChange
        let saved = UserDefaults.standard.object(forKey: "settings.defaultRate") as? Double
            ?? UserDefaults.standard.object(forKey: "aether.rate") as? Double ?? 1
        _rate = State(initialValue: Float(saved))
        _aspectFill = State(initialValue: UserDefaults.standard.bool(forKey: "settings.aspectFill"))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                surfaceLayer(width: geo.size.width, height: geo.size.height)
                if failed { errorLayer }
                // 片C：旧判据 !sawPlaying&&pos==0 有两漏——续播 pos>0
                // 未出首帧、进度先走（有声黑屏）sawPlaying 先真，两种
                // 都黑屏无文案。改认首帧信号 sawFirstFrame 本身；
                // 首帧后冻结走 stallElapsed 缓冲层。
                else if !sawFirstFrame { loadingLayer }
                else if stallElapsed >= 4 { stallLayer }
                if let seekHintText { seekHintLayer(seekHintText) }
                if longPressActive {
                    Text("\(String(format: "%.2gx", gestureLongPressRate)) 长按倍速")
                        .font(.headline.monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .offset(y: -110).allowsHitTesting(false)
                }
                if showControls && !failed { controlsLayer(geo: geo) }
                if let panel { panelView(panel, width: geo.size.width) }
                if showSpeed && showControls && !effectiveLive { speedLayer(geo: geo) }
            }
            .animation(FSTheme.Motion.base, value: showControls)
        .onChange(of: pos) { t in
            if skipIntroMark > 0, t >= skipIntroMark { sawPastIntro = true }
        }
            .animation(FSTheme.Motion.base, value: showSpeed)
        .onChange(of: effectiveLive) { live in
            // 直播成立即锁（同 RexOverlay）：关倍速/选集/跳过面板，
            // 倍速回 1、画面回适应，锁前倍速存 state 不写 UD；
            // .flv/m3u8 点播纠回时恢复倍速（旧版只锁不恢复）。
            FSPiPSession.progressIsLive = live
            if live { endLongPressRate() }
            if live {
                if showSpeed { setSpeed(false) }
                if panel == "episodes" || panel == "skip" { panel = nil }
                if rateBeforeLive == nil { rateBeforeLive = rate }
                holder.player?.playbackRate = 1
                onRateChange?(1)
            } else if let r = rateBeforeLive {
                rate = r; rateBeforeLive = nil
                holder.player?.playbackRate = r
                onRateChange?(Double(r))
            }
            applyScaling()
        }
            .onChange(of: currentWaitStage) { noteWaitStage($0) }
            .animation(FSTheme.Motion.drawer, value: panel)
            // 面板/倍速开合信号给宿主 PlayerLockOverlay（Extras）：面板开时
            // 宿主边缘条/锁定钮撤下，不压右抽屉面板。FSKit 独立 target
            // 不能引主模块常量，通知名与 Extras.PlayerPanelSignal 同字面。
            .onChange(of: panel) { _ in postPanelSignal() }
            .onChange(of: showSpeed) { _ in postPanelSignal() }
            .onChange(of: showControls) { _ in postControlsSignal() }
            .animation(FSTheme.Motion.fast, value: seekHintText)
            .ignoresSafeArea()
        }
        .onAppear {
            networkMonitor.start()
            postControlsSignal()
            scheduleHide()
            FSPiPSession.generation += 1
            myGeneration = FSPiPSession.generation
            // 新页接管：旧小窗/待起小窗先停，防跨集双播
            if let old = FSPiPSession.holder, old !== holder {
                // P1-播4：停旧窗前按旧 key 存最后位置，再登记本页 key
                FSPiPSession.stopProgressSaving(save: true)
                if old.player?.isPictureInPictureActive == true {
                    old.player?.stopPictureInPicture()
                }
                old.shutdown()
                FSPiPSession.holder = nil
            }
            FSPiPSession.progressKey = progressKey
            FSPiPSession.progressIsLive = effectiveLive
        }
        .onDisappear {
            endLongPressRate()
            noteWaitStage("")
            postPanelSignal(open: false)
            networkMonitor.stop()
            hideTask?.cancel()
            if holder.player?.isPictureInPictureActive == true && !closedExplicitly {
                FSPiPSession.holder = holder
                // P1-播4：退页小窗续播，session 每 5 秒落盘+关窗存最后位置
                FSPiPSession.progressKey = progressKey
                FSPiPSession.progressIsLive = effectiveLive
                FSPiPSession.startProgressSaving()
            } else if autoPiPEnabled && sawPlaying && wantsPlayback && playing
                        && !closedExplicitly && !failed {
                // 自动 PiP（P1-6）：延迟 0.8s 起窗，切集/切档新视图出现（代次变化）
                // 即作废并停旧播放器；起窗后 1.2s 复查未活跃则停，防后台出声
                FSPiPSession.holder = holder
                // P1-播4：自动小窗同样周期落盘（起窗失败时首 tick 存后自停）
                FSPiPSession.progressKey = progressKey
                FSPiPSession.progressIsLive = effectiveLive
                FSPiPSession.startProgressSaving()
                let held = holder
                let gen = myGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    guard FSPiPSession.holder === held else { return }
                    if FSPiPSession.generation != gen {
                        held.shutdown(); FSPiPSession.holder = nil; return
                    }
                    if let p = held.player, p.isPictureInPictureSupported() {
                        _ = p.preparePictureInPictureController()
                        _ = p.startPictureInPicture()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        if FSPiPSession.holder === held,
                           held.player?.isPictureInPictureActive != true {
                            held.shutdown()
                            FSPiPSession.holder = nil
                        }
                    }
                }
            } else {
                holder.shutdown()
                if FSPiPSession.holder === holder { FSPiPSession.holder = nil }
            }
        }
        .onChange(of: scenePhase) { phase in
            // 切后台/锁屏自动小窗（与 Native canStartAutomatically 同口径）
            if phase == .background { tryAutoPiP() }
        }
        .task { await pollLoop() }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name(rawValue: NSNotification.Name.FSPlayerDidFinish.rawValue))) { note in
            handleFinish(note)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name(rawValue: NSNotification.Name.FSPlayerIsPreparedToPlay.rawValue))) { note in
            guard let obj = note.object as? FSPlayer, obj === holder.player else { return }
            onPrepared()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name(rawValue: NSNotification.Name.FSPlayerFirstVideoFrameRendered.rawValue))) { note in
            guard let obj = note.object as? FSPlayer, obj === holder.player else { return }
            sawPlaying = true
            sawFirstFrame = true
            preparePiP()
            refreshTracks()
        }
    }

    // 锁定钮跟随控制层显隐：通知名与 Extras.PlayerControlsSignal 同字面
    private func postControlsSignal() {
        NotificationCenter.default.post(
            name: Notification.Name("MerlinPlayerControlsVisible"), object: nil,
            userInfo: ["visible": showControls])
    }
    private func postPanelSignal(open: Bool? = nil) {
        NotificationCenter.default.post(
            name: Notification.Name("MerlinPlayerPanelOpen"), object: nil,
            userInfo: ["source": "fs", "open": open ?? (panel != nil || showSpeed)])
    }

    private func pixelSnapped(_ v: CGFloat) -> CGFloat {
        let scale = UIScreen.main.scale
        guard v > 0, scale > 0 else { return v }
        return (v * scale).rounded(.down) / scale
    }

    private func surfaceLayer(width: CGFloat, height: CGFloat) -> some View {
        FSPlayerSurface(holder: holder, url: url, headers: headers,
                        isLive: isLive, aspectFill: effectiveAspectFill)
            .id(reloadTick)
            // 绿紫边（片C，未证实根因）：画面层黑底+clipped，渲染
            // 视图边缘若有半透明/越界像素只露黑不露异色；不改
            // scalingMode/gravity 口径（适应/填充用户设置照旧）。
            // 像素对齐：旧版 width/height 参数根本没用于定尺寸、
            // 靠 ZStack 撑满，geo 分数尺寸时容器/videoView/
            // CAMetalLayer bounds 全分数、底边末行重采样可露
            // 色边。现宽高向下取整到像素网格+左上对齐（居中
            // 余量分两侧原点仍分数），余量 <1px 露黑底。
            .frame(width: pixelSnapped(width), height: pixelSnapped(height))
            .background(Color.black)
            .clipped()
            .frame(width: width, height: height, alignment: .topLeading)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded {
                    guard gestureDoubleTap else { return }
                    togglePlay()
                }
                .exclusively(before: TapGesture().onEnded {
                    // 长按松手不触发单击显隐（tap/drag onEnded 顺序不定双守卫）
                    guard !longPressActive,
                          Date().timeIntervalSince(longPressEndedAt) > 0.35 else { return }
                    if showControls { showSpeed = false }
                    withAnimation(FSTheme.Motion.base) { showControls.toggle() }
                    if showControls { scheduleHide() }
                }))
            .simultaneousGesture(DragGesture(minimumDistance: 30)
                .onChanged { v in
                    if abs(v.translation.width) > 30 { endLongPressRate() }
                    guard v.startLocation.y <= height - 150,
                          gestureHorizontalSeek, !effectiveLive, dur > 0 else { return }
                    let target = min(max(pos + v.translation.width / 5, 0), dur)
                    let delta = Int(target - pos)
                    seekHintText = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(fmt(dur))"
                }
                .onEnded { v in
                    guard v.startLocation.y <= height - 150,
                          gestureHorizontalSeek, !effectiveLive, dur > 0 else {
                        seekHintText = nil; return
                    }
                    seek(to: min(max(pos + v.translation.width / 5, 0), dur))
                    Task { try? await Task.sleep(nanoseconds: 600_000_000); seekHintText = nil }
                })
            // 补-08 长按倍速：simultaneous 不抢单击/双击/横滑，横滑
            // 位移超阈值取消（上方 Drag onChanged），松手恢复。
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.45, maximumDistance: 20)
                .onEnded { _ in beginLongPressRate() })
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .onEnded { _ in endLongPressRate() })
    }

    private var errorLayer: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                Text("播放失败").font(.headline).foregroundStyle(.white)
                if !failMsg.isEmpty {
                    Text(failMsg).font(.footnote).foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                }
                HStack(spacing: 14) {
                    Button("重试") { retry() }
                    Button("切 Aether") { switchKernel("aether") }
                    Button("切重封装") { switchKernel("remux") }
                    Button("关闭") { close() }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .zIndex(2)
    }

    private var loadingLayer: some View {
        // 阶段文案三内核同口径：直播也带已等待秒数；进度已走>5 秒
        // 仍无首帧=疑似黑屏诊断（纯音频源同形态，只诊断、30 秒
        // 看门狗照旧），不再假装还在连接。
        VStack(spacing: 10) {
            if pos <= 5 { FSPixelWaitBar() }
            FSWaitStageText(stage: currentWaitStage, since: waitStageSince)
            Text(pos > 5
                 ? "疑似黑屏：进度在走但无画面，可切内核或关闭"
                 : (effectiveLive ? "直播加载中" : "连接源站 · 缓冲中…"))
                .font(.footnote)
                .foregroundStyle(pos > 5 ? .orange : .white.opacity(0.9))
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            if loadElapsed > 15 {
                Text("已等待 \(loadElapsed) 秒仍无首帧：源站慢或流形态异常，可切内核或关闭")
                    .font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            } else if loadElapsed > 3 && pos <= 5 {
                Text("已等待 \(loadElapsed) 秒")
                    .font(.footnote).foregroundStyle(.white.opacity(0.7))
            }
            // 起播/黑屏出口真接线（扩围退修）：等待>8 秒或疑似黑屏
            // 出重试（retry 真重建）/切 Aether/返回，毛玻璃恒深色；
            // 旧版只有文案、控制层隐藏后困黑屏
            if loadElapsed > 8 || pos > 5 {
                HStack(spacing: 12) {
                    Button("重试") { retry() }
                    Button("切 Aether") { switchKernel("aether") }
                    Button("返回") { close() }
                }
                .font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .environment(\.colorScheme, .dark)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .background(.regularMaterial,
                    in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20)
            .stroke(FSTheme.accentSoft, lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .transition(.opacity)
    }

    private var stallLayer: some View {
        VStack(spacing: 10) {
            FSPixelWaitBar()
            FSWaitStageText(stage: currentWaitStage, since: waitStageSince)
            Text("缓冲中…画面已停 \(stallElapsed) 秒")
                .font(.footnote).foregroundStyle(.white.opacity(0.9))
            if stallElapsed >= 15 {
                HStack(spacing: 12) {
                    Button("重试") { retry() }
                    Button("返回") { close() }
                }
                .font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .environment(\.colorScheme, .dark)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .background(.regularMaterial,
                    in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20)
            .stroke(FSTheme.accentSoft, lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .transition(.opacity)
    }

    private func seekHintLayer(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "forward.fill")
            Text(text).font(.headline.monospacedDigit())
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: FSTheme.Radius.l))
        .foregroundStyle(.white)
        .offset(y: -110)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func controlsLayer(geo: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            topBar
            Spacer()
            // 等待/stall 卡居中时撤中央钮留槽防压卡遮文案（同 Rex/Aether）
            centerControls
                .opacity(wantsPlayback && (!sawFirstFrame || stallElapsed >= 4) ? 0 : 1)
                .disabled(wantsPlayback && (!sawFirstFrame || stallElapsed >= 4))
                .accessibilityHidden(wantsPlayback && (!sawFirstFrame || stallElapsed >= 4))
            Spacer()
            skipFloatingButton
            if !effectiveLive { progressBar } else { Color.clear.frame(height: 44) }
            bottomBar
        }
        .padding(.top, max(12, geo.safeAreaInsets.top + 4))
        .padding(.bottom, max(12, geo.safeAreaInsets.bottom + 4))
        .padding(.leading, max(12, geo.safeAreaInsets.leading + 4))
        .padding(.trailing, max(12, geo.safeAreaInsets.trailing + 4))
        .background(
            LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.45)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
        .buttonStyle(FSPressableButtonStyle())
        .simultaneousGesture(TapGesture().onEnded { pokeControls() })
    }

    private func speedLayer(geo: GeometryProxy) -> some View {
        ZStack {
            VStack(spacing: 0) {
                Color.clear.frame(height: max(12, geo.safeAreaInsets.top + 4) + 64)
                    .allowsHitTesting(false)
                Color.black.opacity(0.001)
                    .onTapGesture { setSpeed(false) }
            }
            .ignoresSafeArea()
            speedPopover
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 16)
                .padding(.bottom, 96)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - 顶栏/中央/进度/底栏（与 Aether 同位同序）

    private var topBar: some View {
        GeometryReader { geo in
            HStack(spacing: 10) {
                glassButton("xmark") { close() }
                    .accessibilityLabel("关闭")
                Text(title).font(.headline).foregroundStyle(.white)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(-1)
                Text("LIVE").font(.caption.bold()).foregroundStyle(.white).lineLimit(1)
                    .frame(width: effectiveLive ? 44 : 0, height: 22)
                    .background(FSTheme.live, in: Capsule())
                    .opacity(effectiveLive ? 1 : 0)
                    .accessibilityHidden(effectiveLive == false)
                if true { // 窄屏也保留档位胶囊+时钟（定版），槽位常驻不跳位
                    Text(infoText ?? " ").font(.caption2.monospacedDigit()).lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: geo.size.width >= 700 ? 110 : 0, height: 24)
                        .background(.ultraThinMaterial, in: Capsule())
                        .foregroundStyle(.white)
                        .opacity(geo.size.width >= 700 && infoText != nil ? 1 : 0)
                    // 窄屏收时钟：顶栏钮多挤标题，宽屏照显
                    Text(clockText).font(.subheadline.monospacedDigit())
                        .foregroundStyle(.white).lineLimit(1)
                        .frame(width: geo.size.width >= 700 ? 48 : 0)
                        .opacity(geo.size.width >= 700 ? 1 : 0)
                }
                if geo.size.width >= 700 {
                    Text(statusText).font(.caption2.monospacedDigit()).lineLimit(1)
                        .frame(width: 104, height: 24)
                        .background(.ultraThinMaterial, in: Capsule()).foregroundStyle(.white)
                    if showTracksBtn { glassButton("captions.bubble") { pokeControls(); refreshTracks(); openPanel("tracks") }
                        .accessibilityLabel("字幕音轨") }
                    if showFullscreenBtn { glassButton("arrow.up.left.and.arrow.down.right") { pokeControls(); onFullscreen() }
                        .accessibilityLabel("全屏旋转") }
                    if showPiPBtn { glassButton("pip.enter") { pokeControls(); startPiP() }
                        .opacity(pipSupported ? 1 : 0.35).disabled(pipSupported == false)
                        .accessibilityLabel("画中画") }
                }
                if showCastBtn { KernelAirPlayButton().frame(width: 44, height: 44).accessibilityLabel("AirPlay 投屏") }
                Button {
                        pokeControls()
                        if let onOpenDanmakuPanel { onOpenDanmakuPanel() } else { openPanel("danmaku") }
                    } label: {
                        Text("弹").font(.headline.bold()).foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().fill(FSTheme.accent.opacity(danmakuOn ? 0.85 : 0)))
                            .overlay(Circle().stroke(danmakuOn ? FSTheme.accent : .white.opacity(0.25),
                                                     lineWidth: danmakuOn ? 1.5 : 0.5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(FSPressableButtonStyle())
                    .accessibilityLabel("弹幕")
                    .accessibilityAddTraits(danmakuOn ? .isSelected : [])
                .frame(width: showDanmakuBtn ? 44 : 0, height: 44).clipped().opacity(showDanmakuBtn ? 1 : 0).disabled(!showDanmakuBtn).accessibilityHidden(!showDanmakuBtn)
                    .disabled(onOpenDanmakuPanel == nil && onToggleDanmaku == nil)
                    .opacity(onOpenDanmakuPanel == nil && onToggleDanmaku == nil ? 0.35 : 1)
                // 更多菜单转毛玻璃面板（扩围退修）：系统 Menu 浅色白卡
                // 无法 regularMaterial；改走 panelView("more") 深色
                // regularMaterial，三内核同口径，项一一对应真接线
                Button { pokeControls(); openPanel("more") } label: {
                    Image(systemName: "ellipsis").font(.headline.bold()).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(FSPressableButtonStyle())
                .accessibilityLabel("更多")
            }
            .frame(width: geo.size.width, height: 44)
        }
        .frame(height: 44)
        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                removal: .move(edge: .top).combined(with: .opacity)))
    }

    private var centerControls: some View {
        HStack(spacing: 36) {
            glassButton("gobackward") {
                    pokeControls()
                    seek(to: max(pos - Double(seekSeconds), 0))
                }
                .opacity(showShortcuts && effectiveLive == false ? 1 : 0)
                .disabled(showShortcuts == false || effectiveLive)
                .accessibilityHidden(showShortcuts == false || effectiveLive)
            Button { togglePlay(); pokeControls() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.title2).foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(playing ? "暂停" : "播放")
            .buttonStyle(FSPressableButtonStyle())
            glassButton("goforward") {
                    pokeControls()
                    seek(to: dur > 0 ? min(pos + Double(seekSeconds), dur) : pos + Double(seekSeconds))
                }
                .opacity(showShortcuts && effectiveLive == false ? 1 : 0)
                .disabled(showShortcuts == false || effectiveLive)
                .accessibilityHidden(showShortcuts == false || effectiveLive)
        }
        .transition(.opacity)
    }

    // Rex 跳过浮钮：区间内右下毛玻璃胶囊+圆叉；自动跳开起播已跳不弹，拖回才弹
    @ViewBuilder private var skipFloatingButton: some View {
        let needles = validNeedles(total: dur)
        let inIntro = needles.intro.map { pos < $0 } ?? false
        let inOutro = needles.outroStart.map { pos >= $0 } ?? false
        if inIntro, !dismissedIntro, !autoSkip || sawPastIntro, let target = needles.intro {
            skipCapsule("跳过片头", dismiss: { dismissedIntro = true }) {
                pokeControls(); seek(to: target)
            }
        } else if inOutro, !dismissedOutro, !autoSkip {
            skipCapsule("跳过片尾", dismiss: { dismissedOutro = true }) {
                pokeControls()
                if let onNext { onNext() } else { seek(to: dur) }
            }
        }
    }
    private func skipCapsule(_ label: String, dismiss: @escaping () -> Void,
                             action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Spacer()
            Button(action: action) {
                Text(label).font(.subheadline.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 16).frame(height: 40)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 0.5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(FSPressableButtonStyle())
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(FSPressableButtonStyle())
            .accessibilityLabel("本集不再提示")
        }
        .padding(.horizontal, 16).padding(.bottom, 4)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
    private func textButton(_ label: String, width: CGFloat, selected: Bool = false,
                            enabled: Bool = true) -> some View {
        Text(label).font(.headline.bold())
            .foregroundStyle(selected ? FSTheme.accent : .white)
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: width, height: 36)
            .background(.ultraThinMaterial, in: Capsule()) // 底栏文字钮毛玻璃胶囊三内核统一（退修）
            .frame(width: width, height: 44)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
    }

    private var progressBar: some View {
        HStack(spacing: 10) {
            Text(fmt(scrubTime ?? pos)).font(.caption.monospacedDigit()).foregroundStyle(.white)
                .lineLimit(1).frame(width: 56, alignment: .trailing)
            GeometryReader { geo in
                let total = max(1, dur)
                // 时长未知不冒充播满：比例 0、右显 --:--、禁拖（照 Rex 路）
                let frac = dur > 0 ? min(1, max(0, (scrubTime ?? pos) / total)) : 0
                let knobX = min(max(geo.size.width * frac, 6), max(6, geo.size.width - 6))
                let needles = validNeedles(total: dur)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.35)).frame(height: 3)
                    Capsule().fill(.white).frame(width: geo.size.width * frac, height: 3)
                    if let intro = needles.intro {
                        Capsule().fill(.white.opacity(0.9)).frame(width: 2, height: 10)
                            .offset(x: geo.size.width * intro / total - 1)
                    }
                    if let outro = needles.outroStart {
                        Capsule().fill(.white.opacity(0.9)).frame(width: 2, height: 10)
                            .offset(x: geo.size.width * outro / total - 1)
                    }
                    Circle().fill(.white).frame(width: 10, height: 10)
                        .offset(x: knobX - 5)
                }
                .frame(height: 44)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard dur > 0 else { return }
                        scrubbing = true
                        hideTask?.cancel()
                        scrubTime = min(total, max(0, Double(v.location.x / max(geo.size.width, 1)) * total))
                    }
                    .onEnded { _ in
                        if let target = scrubTime { seek(to: target) }
                        scrubTime = nil
                        scrubbing = false
                        scheduleHide()
                    })
                .overlay(alignment: .topLeading) {
                    if let s = scrubTime {
                        Text("\(fmt(s)) / \(dur > 0 ? fmt(dur) : "--:--")")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .frame(width: 140)
                            .background(.regularMaterial, in: Capsule())
                            .offset(x: min(max(knobX - 70, 0), max(0, geo.size.width - 140)), y: -30)
                    }
                }
            }
            .frame(height: 44)
            Text(dur > 0 ? fmt(dur) : "--:--").font(.caption.monospacedDigit()).foregroundStyle(.white)
                .lineLimit(1).frame(width: 56, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    // 底栏照 Rex：左播放/暂停+下一集，右清晰度/选集/倍速文字钮；
    // 内核/适应/跳过/全屏归顶栏与更多，槽位定宽禁用变暗不移位
    private var bottomBar: some View {
        HStack(spacing: 6) {
            Button { togglePlay(); pokeControls() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            }
            .buttonStyle(FSPressableButtonStyle())
            .accessibilityLabel(playing ? "暂停" : "播放")
            if showNextBtn { Button { pokeControls(); onNext?() } label: {
                Image(systemName: "forward.end.fill").font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .opacity(effectiveLive ? 0 : (onNext != nil ? 1 : 0.35)) // 直播不显下一集，留槽不移位
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            }
            .buttonStyle(FSPressableButtonStyle())
            .disabled(onNext == nil || effectiveLive)
            .accessibilityLabel("下一集")
            .accessibilityHidden(effectiveLive)
            }
            Spacer(minLength: 8)
            if showQualityBtn { Button { pokeControls(); openPanel("variants") } label: {
                textButton(variantLabels.indices.contains(currentVariant) ? variantLabels[currentVariant] : "清晰度", width: 72, selected: panel == "variants",
                           enabled: variantLabels.count > 1)
            }
            .buttonStyle(FSPressableButtonStyle())
            .disabled(variantLabels.count <= 1)
            }
            if showEpisodesBtn { Button { pokeControls(); openPanel("episodes") } label: {
                textButton("选集", width: 52, selected: panel == "episodes",
                           enabled: !episodeNames.isEmpty && !effectiveLive)
            }
            .buttonStyle(FSPressableButtonStyle())
            .disabled(episodeNames.isEmpty || effectiveLive)
            .opacity(effectiveLive ? 0 : 1) // 直播底栏不显选集（新视频实锤），留槽不移位
            .accessibilityHidden(effectiveLive)
            }
            if showSpeedBtn { Button { pokeControls(); setSpeed(!showSpeed) } label: {
                textButton(rate == 1 ? "倍速" : String(format: "%.2gx", rate), width: 60,
                           selected: showSpeed || rate != 1, enabled: !effectiveLive)
            }
            .buttonStyle(FSPressableButtonStyle())
            .disabled(effectiveLive)
            .opacity(effectiveLive ? 0 : 1) // 直播不显倍速死钮，留槽不移位（监工04:19）
            .accessibilityHidden(effectiveLive)
            }
            if showFullscreenBtn {
                Button { pokeControls(); onFullscreen() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.title3).foregroundStyle(.white)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                        .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                }
                .buttonStyle(FSPressableButtonStyle())
                .accessibilityLabel("全屏")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    private var statusText: String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let lvl = UIDevice.current.batteryLevel
        let bat = lvl >= 0 ? "\(Int((lvl * 100).rounded()))%" : "--%"
        if let p = holder.player, p.currentDownloadSpeed() > 0 {
            return String(format: "%.1fMB/s · %@", Double(p.currentDownloadSpeed()) / 1_048_576, bat)
        }
        return "电量 \(bat)"
    }
    private var clockText: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }

    private var infoText: String? {
        guard videoSize.width > 0 else { return nil }
        if videoSize.width >= 3500 || videoSize.height >= 2000 { return "4K" }
        if videoSize.width >= 1900 || videoSize.height >= 1000 { return "1080P" }
        if videoSize.width >= 1200 || videoSize.height >= 700 { return "720P" }
        return "\(Int(videoSize.width))×\(Int(videoSize.height))"
    }

    // 倍速面板照 Rex：右侧竖列贴边毛玻璃，选中 accent+勾
    private var speedPopover: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 2) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { r in
                    Button {
                        guard !effectiveLive else { setSpeed(false); return } // 倍速死控件封口：选档动作本身守卫
                        rate = r
                        onRateChange?(Double(r))
                        UserDefaults.standard.set(Double(r), forKey: "aether.rate")
                        UserDefaults.standard.set(Double(r), forKey: "settings.defaultRate")
                        holder.player?.playbackRate = r
                        setSpeed(false)
                        pokeControls()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark").font(.caption.bold())
                                .opacity(rate == r ? 1 : 0)
                            Text(String(format: "%.2gx", r)).monospacedDigit()
                            Spacer(minLength: 0)
                        }
                        .font(.subheadline.bold())
                        .foregroundStyle(rate == r ? FSTheme.accent : .white)
                        .padding(.horizontal, 14).frame(width: 116, height: 38)
                        .background(rate == r ? Color.white.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(FSPressableButtonStyle())
                }
            }
            .padding(8)
        }
        .frame(width: 132)
        .frame(maxHeight: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: FSTheme.Radius.l))
        .environment(\.colorScheme, .dark) // 倍速面板恒深色玻璃：旧版漏此行，浅色模式白卡+白字割裂（Rex 面板同口径）
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }

    // MARK: - 面板（SidePanel 同规格）

    private func moreRow(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 22)
                Text(label).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(12)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
            .contentShape(Rectangle())
        }
    }

    private func panelTitle(_ kind: String) -> String {
        switch kind {
        case "more": return "更多"
        case "episodes": return "选集"
        case "variants": return "清晰度"
        case "kernel": return "内核"
        case "skip": return "跳过片头 / 片尾"
        case "tracks": return "字幕 / 音轨"
        case "danmaku": return "弹幕"
        default: return "播放信息"
        }
    }

    @ViewBuilder
    private func panelView(_ kind: String, width: CGFloat) -> some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.35).ignoresSafeArea()
                .onTapGesture { closePanel() }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(panelTitle(kind)).font(.headline).foregroundStyle(.white)
                    Spacer()
                    Button { closePanel() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8))
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        panelContent(kind)
                    }
                }
            }
            .padding(18)
            .frame(width: min(320, width - 48))
            .frame(maxHeight: .infinity)
            .background(.regularMaterial)
        }
        .environment(\.colorScheme, .dark) // 面板恒深色玻璃，浅色模式不白卡割裂
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    @ViewBuilder
    private func panelContent(_ kind: String) -> some View {
        switch kind {
        case "more":
            moreRow("内核：FSPlayer", icon: "cpu") { panel = "kernel" }
            moreRow(effectiveLive ? "画面：适应（直播锁定）"
                    : (aspectFill ? "画面：填充" : "画面：适应"), icon: "aspectratio") {
                guard !effectiveLive else { return }
                aspectFill.toggle()
                UserDefaults.standard.set(aspectFill, forKey: "settings.aspectFill")
                applyScaling()
            }
            if !effectiveLive {
                moreRow("跳过片头 / 片尾", icon: "forward.end") { panel = "skip" }
                Toggle(isOn: $autoSkip) { Label("自动跳过片头片尾", systemImage: "wand.and.stars") }
                    .foregroundStyle(.white).padding(12)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
                Toggle(isOn: $preloadNext) { Label("下一集预加载", systemImage: "arrow.down.circle") }
                    .foregroundStyle(.white).padding(12)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
            }
            // 靠齐3：底栏钮关掉后功能保留在更多面板
            if variantLabels.count > 1 {
                moreRow("清晰度", icon: "4k.tv") { panel = "variants" }
            }
            if !effectiveLive && !episodeNames.isEmpty {
                moreRow("选集", icon: "list.bullet.rectangle") { panel = "episodes" }
            }
            if !effectiveLive {
                moreRow("倍速", icon: "gauge.with.dots.needle.67percent") {
                    closePanel(); pokeControls(); setSpeed(true)
                }
            }
            if !effectiveLive && onNext != nil {
                moreRow("下一集", icon: "forward.end.fill") { closePanel(); onNext?() }
            }
            moreRow("全屏 / 旋转", icon: "arrow.up.left.and.arrow.down.right") { closePanel(); onFullscreen() }
            moreRow("字幕 / 音轨", icon: "captions.bubble") { refreshTracks(); panel = "tracks" }
            moreRow("播放信息", icon: "info.circle") { panel = "info" }
            if pipSupported {
                moreRow("画中画", icon: "pip.enter") { closePanel(); startPiP() }
            }
        case "episodes":
            if effectiveLive {
                Text("直播无选集").foregroundStyle(.white.opacity(0.7))
            } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
                ForEach(Array(episodeNames.enumerated()), id: \.offset) { idx, name in
                    Button(name) {
                        closePanel()
                        onSelectEpisode?(idx)
                    }
                    .font(.subheadline).lineLimit(1)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(idx == currentEpisode
                                ? AnyShapeStyle(FSTheme.accent)
                                : AnyShapeStyle(Color.white.opacity(0.15)),
                                in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
                    .foregroundStyle(.white)
                }
            }
            }
        case "variants":
            ForEach(Array(variantLabels.enumerated()), id: \.offset) { idx, label in
                panelRow(label, selected: idx == currentVariant) {
                    closePanel()
                    onSelectVariant?(idx)
                }
            }
        case "kernel":
            ForEach([("auto", "自动"), ("aether", "Aether"), ("fsplayer", "FSPlayer"),
                     ("remux", "重封装"), ("avplayer", "AVPlayer")], id: \.0) { value, label in
                panelRow(label, selected: value == "fsplayer") {
                    closePanel()
                    if value != "fsplayer" { switchKernel(value) }
                }
            }
        case "skip":
            if effectiveLive {
                Text("直播无片头片尾").foregroundStyle(.white.opacity(0.7))
            } else {
            Button("片头（记当前帧）") { introOverride = pos; dismissedIntro = false; onMarkIntro?(pos); closePanel() }
                .foregroundStyle(.white)
            Button("片尾（记当前帧）") { outroOverride = max(dur - pos, 0); dismissedOutro = false; onMarkOutro?(max(dur - pos, 0)); closePanel() }
                .foregroundStyle(.white)
            Toggle("自动跳过（关则显示跳过按钮）", isOn: $autoSkip).foregroundStyle(.white)
            Toggle("下一集预加载", isOn: $preloadNext).foregroundStyle(.white)
            Text("标记后进度条显示小针；自动跳开直接跳，关则区间内弹跳过按钮。")
                .font(.caption).foregroundStyle(.white.opacity(0.65))
            Button("重置") { introOverride = 0; outroOverride = 0; onResetSkip?(); closePanel() }
                .foregroundStyle(.white)
            }
        case "tracks":
            tracksPanel
        case "danmaku":
            Toggle("弹幕开关", isOn: Binding(get: { danmakuOn },
                                            set: { onToggleDanmaku?($0) }))
                .foregroundStyle(.white)
            Text("当前弹幕 \(danmakuCount) 条").font(.caption)
                .foregroundStyle(.white.opacity(0.7))
            Text("字号/搜索/导入在宿主弹幕面板；本页开关与宿主同状态。")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        default:
            infoPanel
        }
    }

    @ViewBuilder
    private var tracksPanel: some View {
        let subs = tracks.filter { $0.type == "timedtext" }
        let audios = tracks.filter { $0.type == "audio" }
        Text("字幕").font(.subheadline.bold()).foregroundStyle(.white)
        if subs.isEmpty && externalSubtitles.isEmpty {
            Text("源文件无内嵌字幕轨，模块也未提供外挂字幕")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        }
        panelRow("关闭字幕", selected: selectedSubtitle == nil && selectedExternal == nil) {
            selectedSubtitle = nil
            selectedExternal = nil
            holder.player?.closeCurrentStream("timedtext")
        }
        ForEach(subs) { track in
            panelRow(track.label, selected: selectedSubtitle == track.id) {
                selectedSubtitle = track.id
                selectedExternal = nil
                holder.player?.exchangeSelectedStream(Int32(track.id))
            }
        }
        ForEach(Array(externalSubtitles.enumerated()), id: \.offset) { idx, sub in
            panelRow((sub.label ?? "外挂字幕") + " · 外挂", selected: selectedExternal == idx) {
                if holder.player?.loadThenActiveSubtitle(sub.url) == true {
                    selectedExternal = idx
                    selectedSubtitle = nil
                }
            }
        }
        if externalSubtitles.contains(where: { !($0.headers ?? [:]).isEmpty }) {
            Text("外挂字幕带请求头时 FSPlayer 无法透传，地址需可直达。")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        }
        Text("音轨").font(.subheadline.bold()).foregroundStyle(.white)
            .padding(.top, 8)
        if audios.isEmpty {
            Text(tracks.isEmpty ? "轨信息加载中…" : "无可选音轨")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        }
        ForEach(audios) { track in
            panelRow(track.label, selected: selectedAudio == track.id) {
                selectedAudio = track.id
                holder.player?.exchangeSelectedStream(Int32(track.id))
            }
        }
    }

    private var infoPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            infoRow("标题", title)
            infoRow("内核", "FSPlayer")
            if variantLabels.count > 1 {
                infoRow("清晰度", variantLabels.indices.contains(currentVariant) ? variantLabels[currentVariant] : "-")
            }
            if !effectiveLive, !episodeNames.isEmpty {
                infoRow("选集", "\(currentEpisode + 1) / \(episodeNames.count)")
            }
            if videoSize.width > 0 {
                infoRow("分辨率", "\(Int(videoSize.width))×\(Int(videoSize.height))")
            }
            if let m = holder.player?.monitor {
                if let v = m.vcodec, !v.isEmpty { infoRow("视频编码", v) }
                if let a = m.acodec, !a.isEmpty { infoRow("音频编码", a) }
                if m.bitrate > 0 { infoRow("码率", String(format: "%.1f Mbps", Double(m.bitrate) / 1_000_000)) }
            }
            if let p = holder.player, p.currentDownloadSpeed() > 0 {
                infoRow("下载速度", String(format: "%.1f MB/s", Double(p.currentDownloadSpeed()) / 1_048_576))
            }
            infoRow("弹幕", danmakuOn ? "开（\(danmakuCount) 条）" : "关")
            infoRow("形态", effectiveLive ? "直播" : "点播")
        }
    }

    private func panelRow(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).foregroundStyle(.white).lineLimit(2)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.white)
                }
            }
            .padding(12)
            .background(selected ? FSTheme.accent : Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
            .contentShape(Rectangle())
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(.white.opacity(0.6))
            Spacer()
            Text(value).foregroundStyle(.white).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func glassButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.headline).foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(FSPressableButtonStyle())
    }

    private func fmt(_ t: Double) -> String {
        guard t.isFinite, t > 0 else { return "0:00" }
        let s = Int(t)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - 播放控制/回退/轮询

    private func togglePlay() {
        guard let p = holder.player else { return }
        if p.isPlaying() {
            wantsPlayback = false
            p.pause()
            playing = false
        } else {
            wantsPlayback = true
            p.play()
            playing = true
        }
        onPlayingChange(playing)
    }

    // P1-8 seek 合并/在途保护：旧版直调 currentPlaybackTime，快速连点
    // 快进/连拖时多次 seek 在途互相打架（accurate-seek 更慢）。现只
    // 乐观更新 pos（连点按新 pos 累加），250ms 内新 seek 作废旧任务，
    // 只执行最后一次；执行时再刷看门狗基线。关页/切内核/重试取消在途。
    private func seek(to target: Double) {
        guard !effectiveLive else { return }
        let clamped = max(0, target)
        pos = clamped
        lastWatchPos = pos
        lastPosAdvance = Date()
        seekGeneration += 1
        let gen = seekGeneration
        seekPending = true
        seekTask?.cancel()
        seekTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, gen == seekGeneration,
                  !closedExplicitly, !failed else { return }
            seekPending = false
            holder.player?.currentPlaybackTime = clamped
            lastWatchPos = clamped
            lastPosAdvance = Date()
        }
    }

    private func cancelPendingSeek() {
        seekGeneration += 1
        seekTask?.cancel()
        seekTask = nil
        seekPending = false
    }

    private func close() {
        cancelPendingSeek()
        closedExplicitly = true
        if holder.player?.isPictureInPictureActive == true {
            holder.player?.stopPictureInPicture()
        }
        holder.shutdown()
        if FSPiPSession.holder === holder { FSPiPSession.holder = nil }
        onClose()
    }

    private func switchKernel(_ k: String) {
        cancelPendingSeek()
        closedExplicitly = true
        if holder.player?.isPictureInPictureActive == true {
            holder.player?.stopPictureInPicture()
        }
        holder.shutdown()
        if FSPiPSession.holder === holder { FSPiPSession.holder = nil }
        onKernel(k)
    }

    private func retry() {
        cancelPendingSeek()
        if pos > 5 { retryResumeAt = pos }
        dur = 0; pos = 0 // 旧时长残留会把重试的直播形态误纠回点播
        holder.shutdown()
        failed = false
        failMsg = ""
        sawPlaying = false
        sawFirstFrame = false
        stallElapsed = 0
        lastPosAdvance = Date()
        loadElapsed = 0
        loadWaitSeconds = 0
        seekStartWaitSince = nil
        didSeekStart = false
        didEnd = false
        didSkipOutro = false
        mountedExternal = false
        tracks = []
        wantsPlayback = true
        reloadTick += 1
    }

    // 自动回退只走一次：宿主传 onFailure 才自动换，防 Aether↔FS 互踢成环
    private func autoFail(_ reason: String) {
        guard !fellBack, !closedExplicitly else { return }
        if let onFailure {
            fellBack = true
            closedExplicitly = true
            holder.shutdown()
            onFailure(reason)
        } else {
            failed = true
            failMsg = reason
            playing = false
            onPlayingChange(false)
        }
    }

    private func handleFinish(_ note: Notification) {
        // 只认本播放器的通知，旧实例退场通知不误伤新页
        guard let obj = note.object as? FSPlayer, obj === holder.player else { return }
        let reason = (note.userInfo?[FSPlayerDidFinishReasonUserInfoKey] as? NSNumber)?.intValue ?? 0
        if reason == 1 {   // FSFinishReasonPlaybackError
            // P1-8 PiP/后台/断网期间的播放错误不立刻降档杀小窗：
            // 抑制解除后 pollLoop 看门狗（首帧/冻结）重新计时判死，
            // 有界退出不困死；前台正常错误照旧立刻 autoFail
            if watchdogSuppressed { return }
            autoFail("FSPlayer 播放出错，可重试或切内核")
        } else if reason == 0 && !effectiveLive {   // 播完（形态兜底直播不自动下一集）
            if let onNext, !didEnd {
                didEnd = true
                onNext()
            } else {
                playing = false
                wantsPlayback = false
                onPlayingChange(false)
                withAnimation(FSTheme.Motion.base) { showControls = true }
            }
        }
    }

    private func onPrepared() {
        guard let p = holder.player else { return }
        p.playbackRate = effectiveLive ? 1 : rate
        onRateChange?(Double(effectiveLive ? 1 : rate))
        applyScaling()
        pipSupported = p.isPictureInPictureSupported()
        mountExternalSubtitles()
        refreshTracks()
        seekStartIfNeeded()
    }

    private func seekStartIfNeeded() {
        let resumeAt = retryResumeAt ?? startAt
        guard !didSeekStart, !effectiveLive, resumeAt > 5, let p = holder.player else { return }
        // P0-3 时长未知不 seek：旧版 isPreparedToPlay 即 seek 并置
        // didSeekStart，dur=0 时无从钳制、seek 可能被未就绪播放器吞掉
        // 且永不重试，续播回开头。现等轮询拿到 dur>0 再钳制 seek；
        // prepared 后 8 秒 dur 仍未知（无时长源）才兜底按原点 seek
        // 一次，且位置已越过续播点就不往回跳。
        if dur > 0 {
            didSeekStart = true
            seekStartWaitSince = nil
            // P1-播10 近尾续播钳到 dur-10，不丢弃续播点从头播
            let target = dur > 15 ? min(resumeAt, dur - 10)
                : min(resumeAt, max(0, dur - 1))
            p.currentPlaybackTime = target
            pos = target
            lastWatchPos = target
            lastPosAdvance = Date()
        } else if p.isPreparedToPlay {
            if seekStartWaitSince == nil { seekStartWaitSince = Date() }
            if let since = seekStartWaitSince,
               Date().timeIntervalSince(since) > 8 {
                didSeekStart = true
                seekStartWaitSince = nil
                if pos < resumeAt - 2 {
                    p.currentPlaybackTime = resumeAt
                    pos = resumeAt
                    lastWatchPos = resumeAt
                    lastPosAdvance = Date()
                }
            }
        }
    }

    // P1-8 看门狗抑制：PiP 活跃/ App 非活跃/断网时进度与首帧信号
    // 不可靠（小窗暂停、系统挂起、断流都像冻结），误判 autoFail 会
    // shutdown 杀小窗/误降档。与 Aether suppressFallback 同口径。
    private var watchdogSuppressed: Bool {
        holder.player?.isPictureInPictureActive == true
            || networkMonitor.isDown
            || UIApplication.shared.applicationState != .active
    }

    private func mountExternalSubtitles() {
        guard !mountedExternal, !externalSubtitles.isEmpty, let p = holder.player else { return }
        mountedExternal = true
        _ = p.loadSubtitlesOnly(externalSubtitles.map { $0.url })
    }

    private func applyScaling() {
        holder.player?.scalingMode = effectiveAspectFill ? .aspectFill : .aspectFit
    }

    private func preparePiP() {
        guard let p = holder.player else { return }
        pipSupported = p.isPictureInPictureSupported()
        if pipSupported { _ = p.preparePictureInPictureController() }
    }

    private func startPiP() {
        guard let p = holder.player else { return }
        if !p.startPictureInPicture() {
            failMsg = "画中画启动失败"
        }
    }

    // 轨列表：monitor.mediaMeta["streams"]（FS_KEY_STREAMS），字段 type/stream_idx/
    // codec_name/title/language/describe；选中态读 audioMeta/subtitleMeta 的 stream_idx，
    // 读不到时音频默认首轨、字幕默认未选（面板点选后本地镜像为准）
    private func refreshTracks() {
        guard let m = holder.player?.monitor,
              let streams = m.mediaMeta?["streams"] as? [[String: Any]], !streams.isEmpty else { return }
        // 杜比最后一道闸：身份未知/服务端漏报时自动或粘性误入 FS，
        // 视频轨 codec/describe/title 带杜比标记即回宿主（reason 前缀
        // dolby-vision-in-fs，宿主补记身份落 AV）。本集显性手动选 FS
        // 由 allowDolbyVision 放行。codec_name 是否暴露 DV 标记未真机
        // 证实，检不出时仍靠宿主身份路由（边界明示，不冒充已拦）
        if !allowDolbyVision {
            for st in streams
            where ((st["type"] as? String)?.lowercased() ?? "") == "video" {
                // 字段补全（审计残留）：DV 标记可能只在 codec_tag/
                // profile 等字段，旧版只扫 codec_name/describe/title
                // 检不出；缺失字段 compactMap 自然跳过不编造
                let tag = [st["codec_name"], st["describe"], st["title"],
                           st["codec_tag_string"], st["codec_tag"],
                           st["profile"], st["codec_long_name"]]
                    .compactMap { $0 as? String }.joined(separator: " ").lowercased()
                if ["dvh1", "dvhe", "dvc1", "dav1", "dvav", "dva1", "dvh.",
                    "dvcc", "dvvc", "dolby vision", "dolbyvision",
                    "dolby-vision", "dovi"].contains(where: { tag.contains($0) }) {
                    NSLog("[HDR] FS dolby track detected tag=%@", tag)
                    autoFail("dolby-vision-in-fs: \(tag)")
                    return
                }
            }
        }
        var parsed: [FSTrack] = []
        for s in streams {
            guard let type = s["type"] as? String, type == "audio" || type == "timedtext" else { continue }
            let idx = (s["stream_idx"] as? NSNumber)?.intValue ?? parsed.count
            let title = (s["title"] as? String) ?? ""
            let lang = (s["language"] as? String) ?? ""
            let codec = (s["codec_name"] as? String) ?? ""
            let desc = (s["describe"] as? String) ?? ""
            let parts = [title, lang, desc, codec].filter { !$0.isEmpty }
            let fallback = type == "audio" ? "音轨 \(idx)" : "字幕 \(idx)"
            parsed.append(FSTrack(id: idx, type: type,
                                  label: parts.isEmpty ? fallback : parts.joined(separator: " · ")))
        }
        guard !parsed.isEmpty else { return }
        tracks = parsed
        if selectedAudio == nil {
            selectedAudio = (m.audioMeta?["stream_idx"] as? NSNumber)?.intValue
                ?? parsed.first { $0.type == "audio" }?.id
        }
        if selectedSubtitle == nil && selectedExternal == nil {
            selectedSubtitle = (m.subtitleMeta?["stream_idx"] as? NSNumber)?.intValue
        }
    }

    private func setSpeed(_ open: Bool) {
        withAnimation(FSTheme.Motion.base) { showSpeed = open && !effectiveLive }
        if !open { scheduleHide() }
    }

    private func openPanel(_ kind: String) {
        if effectiveLive && (kind == "episodes" || kind == "skip") { return }
        hideTask?.cancel()
        withAnimation(FSTheme.Motion.drawer) { panel = kind }
    }

    private func closePanel() {
        withAnimation(FSTheme.Motion.drawer) { panel = nil }
        scheduleHide()
    }

    private func pokeControls() {
        if showControls { scheduleHide() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        let seconds = UserDefaults.standard.object(forKey: "controlHide") as? Int ?? 5
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(2, seconds)) * 1_000_000_000)
            if !Task.isCancelled && playing && !scrubbing && panel == nil && !showSpeed {
                withAnimation(FSTheme.Motion.base) { showControls = false }
            }
        }
    }

    @MainActor private func pollLoop() async {
        var tick = 0
        while !Task.isCancelled {
            // 功耗分档（与 Aether 同口径）：前台播放/PiP 500ms 保看门狗粒度；
            // 前台暂停 1s；后台无 PiP 2s（看门狗本就 suppress）
            let pipNow = holder.player?.isPictureInPictureActive == true
            let interval: UInt64 = pipNow || (scenePhase == .active && wantsPlayback)
                ? 500_000_000
                : (scenePhase == .active ? 1_000_000_000 : 2_000_000_000)
            try? await Task.sleep(nanoseconds: interval)
            if Task.isCancelled { return }
            tick += 1
            guard let p = holder.player, !failed, !closedExplicitly else { continue }
            // P1-8 首帧等待只累计未抑制 tick；抑制期冻结计数，
            // 解除后继续累计（不把后台/断网时间算进 30 秒宽限）
            if !sawFirstFrame && !watchdogSuppressed {
                loadWaitSeconds += Double(interval) / 1_000_000_000
                loadElapsed = Int(loadWaitSeconds)
            }
            // duration 头文件注释单位 ms、playableDuration 为 s；真机形态未定版，
            // 超 10 小时秒数按 ms 归一，正常片长两种口径都落对
            var d = p.duration
            if d > 36_000 { d /= 1000 }
            if d > 0 { dur = d }
            // seek 合并窗口内 pos 是乐观目标，不被旧播放位置覆盖回退
            if !scrubbing && !seekPending { pos = p.currentPlaybackTime }
            let nowPlaying = p.isPlaying()
            // P1-播9 小窗暂停同步意图：小窗活跃且停播且已起播过，
            // 即用户在小窗暂停（缓冲停播 isPlaying 同样 false，靠
            // sawPlaying+小窗活跃收窄；误同步时小窗再播即恢复意图）
            if p.isPictureInPictureActive {
                if !nowPlaying && wantsPlayback && sawPlaying {
                    wantsPlayback = false
                    pipUserPaused = true
                } else if nowPlaying {
                    pipUserPaused = false
                    wantsPlayback = true
                }
            }
            if nowPlaying != playing {
                playing = nowPlaying
                onPlayingChange(nowPlaying)
            }
            if nowPlaying && pos > 0 { sawPlaying = true }
            let wasFirstFrame = sawFirstFrame
            if p.naturalSize.width > 0 && p.naturalSize.height > 0 { sawFirstFrame = true }
            // 首帧到才有真渲染层：prepare/update 时置的 HDR 映射可能
            // 落在占位层上，首帧当 tick 强制重申（含 colorspace），
            // 不等 tick%4 周期（旧版首帧后最长约 2 秒仍直出过亮）
            if sawFirstFrame && !wasFirstFrame {
                holder.applyHDRMapping(forceColorspace: true)
            }
            // 片C 停滞文案接线：冻结秒数取看门狗同基线 lastPosAdvance
            // （下方看门狗分支在 pos 推进时刷新、抑制/暂停时重置）；
            // 只在整数变化时写 @State，冻结期 pos 不变也能驱动重绘。
            let frozenSecs = (sawFirstFrame && wantsPlayback && !pipUserPaused
                              && !scrubbing && !seekPending && !watchdogSuppressed
                              && (effectiveLive || dur <= 0 || pos < dur - 2))
                ? Int(Date().timeIntervalSince(lastPosAdvance)) : 0
            let stall = frozenSecs >= 4 ? frozenSecs : 0
            if stall != stallElapsed { stallElapsed = stall }
            onTime(pos)
            let size = p.naturalSize
            if size.width > 0 && size != videoSize {
                videoSize = size
                onVideoSize?(size)
            }
            // 周期重申 HDR 映射（FS 可能在首帧/切轨时重置渲染视图，
            // updateUIView 不保证被调）+ 刷新轨表做杜比内检
            if tick % 4 == 0 {
                holder.applyHDRMapping()
                refreshTracks()
            }
            seekStartIfNeeded()
            // 片尾自动下一集（与 Aether 同口径）
            if autoSkip, !effectiveLive, effectiveSkipOutro > 0, dur > effectiveSkipOutro + 30, pos > 5, pos >= dur - effectiveSkipOutro, !didSkipOutro {
                didSkipOutro = true
                if let onNext { onNext() } else { seek(to: dur) }
            }
            // 看门狗：首帧 30 秒零进展 / 起播后进度冻结（点播 15 秒、直播 8 秒）自动回退。
            // P1-8 PiP/后台/断网抑制：期间重置冻结基线，解除后重新给满宽限
            if watchdogSuppressed {
                lastWatchPos = pos
                lastPosAdvance = Date()
            } else if wantsPlayback && !pipUserPaused && !scrubbing {
                if !sawFirstFrame && loadElapsed > 30 {
                    autoFail("FSPlayer 30 秒无首帧，可重试或切内核")
                    return
                }
                if sawPlaying {
                    if abs(pos - lastWatchPos) > 0.5 {
                        lastWatchPos = pos
                        lastPosAdvance = Date()
                    } else if Date().timeIntervalSince(lastPosAdvance) > (effectiveLive ? 8 : 15) {
                        autoFail(effectiveLive ? "FSPlayer 直播冻结，可重试或切内核"
                                        : "FSPlayer 进度冻结，可重试或切内核")
                        return
                    }
                }
            } else {
                lastWatchPos = pos
                lastPosAdvance = Date()
            }
        }
    }
}

private struct FSPlayerSurface: UIViewRepresentable {
    let holder: FSPlayerHolder
    let url: URL
    let headers: [String: String]
    let isLive: Bool
    let aspectFill: Bool  // 只供诊断日志标 scaling 口径，不驱动置值

    // 绿紫边硬化（未证实根因，只做可证边界）：容器与渲染视图
    // 全黑底+裁剪+不透明，边缘采样/越界像素不透出异色；
    // contentsScale 钉屏幕倍率防分数倍率重采样。make force 与
    // updateUIView 重申（监工 13:19 FAIL：旧版只 make 硬化，
    // videoView 晚建/重建、FS 内部换渲染子层后新视图/CAMetalLayer
    // 子层未硬化；现签名变立即、签名不变 1 秒节流周期重申，
    // 子树 visited 去重）；只重申属性不重构管线，值未变不写
    // （updateUIView 高频，setter 若重构管线即周期卡顿源，
    // 同 applyHDRMapping 口径）。只硬化容器+videoView 本体与
    // 递归 CAMetalLayer 子层，不碰其它子视图底色（字幕等覆盖层
    // 透明底涂黑会遮画面）。
    private func diagSize(_ s: CGSize) -> String {
        String(format: "%.2fx%.2f", s.width, s.height)
    }

    private func hardenSurface(container: UIView, force: Bool = false) {
        let scale = UIScreen.main.scale
        // 去重节流（见 holder 字段注）：updateUIView 随 pos 500ms
        // tick 高频进来，旧版每次全树递归两遍（videoView 子树
        // +容器子树重叠）+拼诊断串。签名不变且距上次 <1 秒直接
        // 返回；make 三处 force（prepare 后渲染视图可能才建，
        // 签名未必变，不许被节流吞）。
        let videoView0 = holder.player?.view
        let signature = "\(ObjectIdentifier(container).hashValue)"
            + "|\(diagSize(container.bounds.size))"
            + "|\(videoView0.map { ObjectIdentifier($0).hashValue } ?? 0)"
            + "|\(videoView0?.superview.map { ObjectIdentifier($0).hashValue } ?? 0)"
            + "|\(holder.player.map { ObjectIdentifier($0).hashValue } ?? 0)"
            + "|\(scale)|\(aspectFill ? "fill" : "fit")"
        if !force, holder.surfaceHardenSignature == signature,
           Date().timeIntervalSince(holder.surfaceHardenAt) < 1 {
            return
        }
        holder.surfaceHardenSignature = signature
        holder.surfaceHardenAt = Date()
        var metalLayers: [CAMetalLayer] = []
        // 子树去重：videoView 在容器内时两遍 walk 重叠，旧版
        // 同一 metal 层硬化两遍、诊断 metal= 计数翻倍。visited
        // 按层身份去重，append 与硬化各只一次；子层仍递归
        // （首遍已覆盖其全部子层，次遍跳过不漏）。
        var seenMetalLayers = Set<ObjectIdentifier>()
        var hardenedLayers = Set<ObjectIdentifier>()
        func hardenLayer(_ layer: CALayer) {
            guard hardenedLayers.insert(ObjectIdentifier(layer)).inserted
            else { return }
            if layer.backgroundColor.map({ UIColor(cgColor: $0) != .black })
                ?? true {
                layer.backgroundColor = UIColor.black.cgColor
            }
            if !layer.masksToBounds { layer.masksToBounds = true }
            if !layer.isOpaque { layer.isOpaque = true }
            if layer.contentsScale != scale { layer.contentsScale = scale }
            // drawableSize 同步（有界）：旧版只改 contentsScale
            // 不动 drawableSize，FS 若按旧倍率/分数 bounds 算过
            // drawable，底边差 1px 时末行被拉伸采样可露色边。
            // 只纠零值与 <=2px 的取整差；大差可能是 FS 有意按
            // 视频分辨率渲染（性能口径），不强改、只记诊断
            // 日志供真机看 drawable 与 bounds*scale 实际差多少。
            if let metal = layer as? CAMetalLayer,
               metal.bounds.width > 0, metal.bounds.height > 0 {
                let want = CGSize(
                    width: (metal.bounds.width * scale).rounded(),
                    height: (metal.bounds.height * scale).rounded())
                let cur = metal.drawableSize
                let nearMiss = abs(cur.width - want.width) <= 2
                    && abs(cur.height - want.height) <= 2
                if cur != want && (cur == .zero || nearMiss) {
                    metal.drawableSize = want
                }
            }
        }
        func hardenView(_ view: UIView) {
            if view.backgroundColor != .black { view.backgroundColor = .black }
            if !view.clipsToBounds { view.clipsToBounds = true }
            if !view.isOpaque { view.isOpaque = true }
            hardenLayer(view.layer)
        }
        func walkLayers(_ layer: CALayer) {
            if let metal = layer as? CAMetalLayer {
                guard seenMetalLayers.insert(
                    ObjectIdentifier(metal)).inserted else { return }
                metalLayers.append(metal)
                hardenLayer(layer)
            }
            layer.sublayers?.forEach(walkLayers)
        }
        hardenView(container)
        if let videoView = holder.player?.view {
            // 晚建/重建的新 videoView 未挂载时硬化了也看不见：
            // 只在无 superview 时挂进容器并清掉旧渲染视图
            // （已挂在别处——如 PiP 窗口/新容器——不抢视图，
            // 只硬化；该形态下容器内旧视图残留为已知边界）。
            if videoView.superview == nil {
                container.subviews.forEach { $0.removeFromSuperview() }
                videoView.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(videoView)
                NSLayoutConstraint.activate([
                    videoView.leadingAnchor.constraint(
                        equalTo: container.leadingAnchor),
                    videoView.trailingAnchor.constraint(
                        equalTo: container.trailingAnchor),
                    videoView.topAnchor.constraint(
                        equalTo: container.topAnchor),
                    videoView.bottomAnchor.constraint(
                        equalTo: container.bottomAnchor)
                ])
            }
            hardenView(videoView)
            walkLayers(videoView.layer)
        }
        walkLayers(container.layer)
        logSurfaceDiag(container: container, metalLayers: metalLayers)
    }

    // 绿紫边诊断日志（接现有 NSLog 通道，同 [HDR]/[Buffer]）：
    // 状态串变化且距上条 >=1 秒才记，updateUIView 高频重申
    // 不刷屏；被节流的末态由后续 updateUIView 补记。
    // pixelFormat/colorspace/contentsGravity/contentsRect/EDR
    // 只读记录不置值：改 FS 的 Metal 管线格式/色域无证据、
    // 可能破其渲染，contentsGravity 强设 aspect 可能与
    // scalingMode 双重 letterbox，均等真机日志定根因再议。
    private func logSurfaceDiag(container: UIView,
                                metalLayers: [CAMetalLayer]) {
        guard container.bounds.width > 0, container.bounds.height > 0,
              let player = holder.player else { return }
        // 节流前置：旧版先拼完整状态串（format/convert）再判
        // 1 秒节流，被节流的调用白拼。先判时间再拼串；末态
        // 由后续 >=1 秒的 updateUIView 补记（口径不变）。
        guard Date().timeIntervalSince(holder.surfaceDiagAt) >= 1
        else { return }
        let scale = UIScreen.main.scale
        let win = container.convert(container.bounds, to: nil)
        var state = "scaling=\(aspectFill ? "fill" : "fit")"
            + " natural=\(diagSize(player.naturalSize))"
            + " container=\(diagSize(container.bounds.size))"
            + " winFrame=\(String(format: "%.2f,%.2f %@", win.origin.x, win.origin.y, diagSize(win.size)))"
            + " videoView=\(player.view.map { diagSize($0.bounds.size) } ?? "nil")"
            + " screenScale=\(scale) metal=\(metalLayers.count)"
        if let metal = metalLayers.first {
            let want = CGSize(
                width: (metal.bounds.width * scale).rounded(),
                height: (metal.bounds.height * scale).rounded())
            let rect = metal.contentsRect
            state += " metalBounds=\(diagSize(metal.bounds.size))"
                + " drawable=\(diagSize(metal.drawableSize))"
                + " wantDrawable=\(diagSize(want))"
                + " contentsScale=\(metal.contentsScale)"
                + " contentsGravity=\(metal.contentsGravity.rawValue)"
                + " contentsRect=\(String(format: "%.3f,%.3f,%.3f,%.3f", rect.origin.x, rect.origin.y, rect.size.width, rect.size.height))"
                + " pixelFormat=\(metal.pixelFormat.rawValue)"
                + " colorspace=\(metal.colorspace.map { String(describing: $0) } ?? "nil")"
                + " edr=\(metal.wantsExtendedDynamicRangeContent ? "on" : "off")"
                + " opaque=\(metal.isOpaque ? "yes" : "no")"
                + " masks=\(metal.masksToBounds ? "yes" : "no")"
        }
        guard holder.surfaceDiagState != state else { return }
        holder.surfaceDiagState = state
        holder.surfaceDiagAt = Date()
        NSLog("[SurfaceDiag] FS %@", state)
    }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        hardenSurface(container: container, force: true)
        let options = FSOptions.byDefault()
        // 伪装分片（.png 等）放行：研究实锤默认不支持，必须三项全开
        options.setFormatOptionValue("ALL", forKey: "allowed_extensions")
        options.setFormatOptionValue("ALL", forKey: "allowed_segment_extensions")
        options.setFormatOptionIntValue(0, forKey: "extension_picky")
        options.setPlayerOptionIntValue(1, forKey: "videotoolbox_hwaccel")
        options.setPlayerOptionIntValue(1, forKey: "enable-accurate-seek")
        // P1-7 infbuf 有界：旧版直播 infbuf=1 输入缓冲无界（长播内存/
        // 延迟只增不减）。现直播/点播都显式 infbuf=0 走引擎默认有界。
        options.setPlayerOptionIntValue(0, forKey: "infbuf")
        // max-buffer-size 试接（实证片2：key 名在 1.1.5 二进制 strings
        // 实锤存在，语义/单位头文件未文档化）：按 ijk 字节口径试，
        // bufferSeconds×假定 16Mbps/8 钳 16...64MB、直播钳 8...16MB。
        // 未证实真生效——验收看 playableDuration/内存峰值随设置变化，
        // 无变化须撤此接线不留假生效（日志带置值供真机对照）。
        let bufSec = UserDefaults.standard.object(forKey: "settings.bufferSeconds") as? Double ?? 60
        let wantBytes = bufSec * 16_000_000 / 8
        let capBytes = isLive ? min(max(wantBytes, 8_388_608), 16_777_216)
                              : min(max(wantBytes, 16_777_216), 67_108_864)
        options.setPlayerOptionIntValue(Int64(capBytes), forKey: "max-buffer-size")
        NSLog("[Buffer] fs live=%@ bufSec=%.0f max-buffer-size=%lld (trial, unverified)",
              isLive ? "yes" : "no", bufSec, Int64(capBytes))
        // PiP 接口开关须创建播放器前设置（FSOptions.h 明示，默认 NO 时 prepare/start 均 NO）
        options.pictureInPictureEnabled = true
        if !headers.isEmpty {
            let joined = headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n") + "\r\n"
            options.setFormatOptionValue(joined, forKey: "headers")
            if let ua = headers.first(where: { $0.key.lowercased() == "user-agent" })?.value {
                options.setFormatOptionValue(ua, forKey: "user_agent")
            }
            if let cookie = headers.first(where: { $0.key.lowercased() == "cookie" })?.value {
                options.setFormatOptionValue(cookie, forKey: "cookies")
            }
        }
        let player = FSPlayer(content: url.absoluteString, options: options)
        holder.player = player
        hardenSurface(container: container, force: true)
        player.shouldAutoplay = true
        // autoResumeOnForeground 头文件协议有声明但 Swift 导入不存在（CI 实锤），删之；回前台续播走宿主中断恢复链
        player.prepareToPlay()
        // 渲染视图/CAMetalLayer 可能 prepare 时才建/重置，prepare
        // 后再硬化一次（同 HDR 置值时机，force 不被节流吞）；
        // updateUIView 签名变立即/签名不变 1 秒周期重申兜晚建/
        // 重建，幂等不重构管线。
        hardenSurface(container: container, force: true)
        // HDR 转 SDR 必须 prepare 后再置：旧版 prepare 前置
        // allowHDRDirectDisplay，渲染视图在 prepare 时才建/重置，
        // 置值被冲掉等于没接（真机 HDR 一点没转、字幕贼亮）。
        applyHDRMapping()
        return container
    }

    private func applyHDRMapping() { holder.applyHDRMapping() }

    func updateUIView(_ uiView: UIView, context: Context) {
        hardenSurface(container: uiView)
        applyHDRMapping()
    }
    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {}
}

// 真投屏选择器（系统 AVRoutePickerView）：三内核同槽同位，不做假图标占位
private struct KernelAirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = .systemPurple
        v.prioritizesVideoDevices = true
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
