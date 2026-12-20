@_implementationOnly import AetherEngine
import AVFoundation
import AVKit
import Network
import SwiftUI
import UIKit

// BUG-21 网络切换监听（AetherKit 独立 target，不能引主模块监听器，同口径实现）：
// 断网置 networkDown 抑制回退看门狗，恢复 tick+1 触发视图退避重连/重建。
// 不标 @MainActor：@StateObject 初始化在非隔离上下文，Swift 6 会报
// main actor-isolated initializer 错误（主模块同类 run #277 实锤）。
// @Published 只在 pathUpdateHandler 的 @MainActor hop 里改，start/stop
// 只在视图 onAppear/onDisappear（主线程）调用。
final class AetherNetworkMonitor: ObservableObject, @unchecked Sendable {
    @Published private(set) var isDown = false
    @Published private(set) var restoredTick = 0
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
                if !down { self.restoredTick += 1 }
            }
        }
        m.start(queue: DispatchQueue(label: "merlin.aether.pathmonitor"))
    }
    func stop() { monitor?.cancel(); monitor = nil }
}

// PiP 会话持有者：退到首页后视图销毁，controller/engine 必须有人留住小窗才活。
// 只在 PiP 活跃/待启动时持有，didStop/显式关闭时清空并停引擎。
@MainActor
final class AetherPiPSession: NSObject, @preconcurrency AVPictureInPictureControllerDelegate {
    static let shared = AetherPiPSession()
    var controller: AVPictureInPictureController?
    var engine: AetherEngine?
    var sourceID: ObjectIdentifier?
    var pendingStart: DispatchWorkItem?
    var viewAlive = false
    var generation = 0
    // P1-播4 PiP 进度落盘：退页后视图 pollLoop 已停、宿主 onTime 不再
    // 回调，小窗位置只能由持有 engine 的 session 自己周期落盘。
    // key 由宿主按与 onTime 落盘相同的口径下传（ensurePiP 时登记）。
    var progressKey: String = ""
    var progressIsLive = false
    private var progressTask: Task<Void, Never>?
    // 直播小窗画面卡住有声音：Aether 软件路每次 load/reconnect 都新建
    // display layer（官方 host guide 明示：Each software load builds a new
    // display layer, any load ends PiP on that route and the old controller
    // points at nothing）。直播断流重连发生在小窗后台期间时，视图 pollLoop
    // 已挂起、ensurePiP 不再跑，旧 controller 绑死已死的 layer 只剩最后一帧，
    // 音频在新 load 上照播——概率性冻结。修法：session 自持 1 秒源监测
    // （后台音频模式下进程存活），源换了就停旧窗→didStop 里重建 controller
    // 并自动重开小窗；另堵启动过渡竞态：start 后 isPictureInPictureActive
    // 变 true 前 ensurePiP 换掉 controller 会释放正在启动的那个，同样冻帧。
    private var pipStarting = false
    private var restartAfterStop = false
    private var startTimeout: DispatchWorkItem?

    private var autoPiPEnabled: Bool {
        UserDefaults.standard.object(forKey: "settings.autoPiP") as? Bool ?? true
    }
    // 当前源身份：软件路 source、native 路 layer，二者只居其一
    private func currentSourceID() -> ObjectIdentifier? {
        if let source = engine?.softwarePiPSource { return ObjectIdentifier(source) }
        if let layer = engine?.nativePlayerLayer { return ObjectIdentifier(layer) }
        return nil
    }
    // 源换了才重建 controller；返回是否已有可用 controller
    @discardableResult
    func rebuildControllerIfNeeded() -> Bool {
        guard let engine else { return false }
        if let source = engine.softwarePiPSource {
            let id = ObjectIdentifier(source)
            if sourceID != id || controller == nil {
                controller = source.makePictureInPictureController()
                sourceID = id
                controller?.delegate = self
            }
        } else if let layer = engine.nativePlayerLayer {
            let id = ObjectIdentifier(layer)
            if sourceID != id || controller == nil {
                controller = AVPictureInPictureController(playerLayer: layer)
                sourceID = id
                controller?.delegate = self
            }
        } else {
            return false
        }
        controller?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
        return controller != nil
    }
    // 统一启动入口：置 pipStarting 堵 ensurePiP 在过渡期换 controller；
    // 3 秒未 willStart（启动被系统拒/无回调）自动清标志防永久堵死重建。
    func startPiP() {
        guard let controller, !controller.isPictureInPictureActive else { return }
        pipStarting = true
        startTimeout?.cancel()
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                let session = AetherPiPSession.shared
                guard session.controller?.isPictureInPictureActive != true else { return }
                session.pipStarting = false
            }
        }
        startTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        controller.startPictureInPicture()
    }
    var isStartingOrActive: Bool {
        pipStarting || controller?.isPictureInPictureActive == true
    }
    // 小窗活跃/启动中源被换（直播 reconnect/切集 load）：旧窗画面已死，
    // 停旧窗后在 didStop 重建+重开；启动中直接重建并对新 controller 启动。
    private func retryRestartPiP(attemptsLeft: Int) {
        guard attemptsLeft > 0, engine != nil else {
            stopProgressSaving(save: true)
            if !viewAlive { engine?.stop(); controller = nil; engine = nil; sourceID = nil }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                let session = AetherPiPSession.shared
                guard session.engine != nil else { return }
                if session.rebuildControllerIfNeeded() {
                    session.startPiP()
                    session.startProgressSaving()
                } else {
                    session.retryRestartPiP(attemptsLeft: attemptsLeft - 1)
                }
            }
        }
    }
    private func checkSourceChange() {
        guard engine != nil, isStartingOrActive else { return }
        guard let current = currentSourceID(), current != sourceID else { return }
        if controller?.isPictureInPictureActive == true {
            restartAfterStop = true
            controller?.stopPictureInPicture()
        } else if rebuildControllerIfNeeded() {
            pipStarting = false
            startPiP()
        }
    }

    func saveProgressSnapshot() {
        guard !progressIsLive, !progressKey.isEmpty, let engine,
              UserDefaults.standard.object(forKey: "settings.rememberProgress") as? Bool ?? true
        else { return }
        let pos = engine.currentTime
        guard pos.isFinite, pos > 5 else { return }
        var dict = UserDefaults.standard.dictionary(forKey: "progress.v1") as? [String: Int] ?? [:]
        dict[progressKey] = Int(pos)
        UserDefaults.standard.set(dict, forKey: "progress.v1")
        if engine.duration.isFinite, engine.duration > 0 {
            var dd = UserDefaults.standard.dictionary(forKey: "progressDuration.v1") as? [String: Int] ?? [:]
            dd[progressKey] = Int(engine.duration)
            UserDefaults.standard.set(dd, forKey: "progressDuration.v1")
        }
    }
    private func startProgressSaving() {
        progressTask?.cancel()
        progressTask = Task { @MainActor [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                tick += 1
                // 直播小窗冻帧自愈：每秒查源身份，reconnect 换 layer 即重启小窗
                self.checkSourceChange()
                if tick % 5 == 0 { self.saveProgressSnapshot() }
            }
        }
    }
    private func stopProgressSaving(save: Bool) {
        if save { saveProgressSnapshot() }
        progressTask?.cancel(); progressTask = nil
    }
    // delegate 回调在主线程（AVKit 约定）；nonisolated + assumeIsolated 是 Swift 6 下
    // @MainActor 类满足非隔离协议要求且不跨隔离访问状态的写法。
    // delegate 只认当前 owner 的 controller：旧小窗被新页接管停掉后 didStop/failed
    // 迟到回调若不核身份，会误停新页 engine 或误清新会话。
    // 身份核对只带 ObjectIdentifier（Sendable）进 assumeIsolated 闭包，不捕获
    // 非 Sendable 的 controller 本体——Swift 6 判 sending 'c' risks data races。
    // 回调期间 c 被参数持有、session 的 controller 若已换新也强持有，地址不会复用误判。
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        let cid = ObjectIdentifier(c)
        MainActor.assumeIsolated {
            if let controller, ObjectIdentifier(controller) == cid {
                pipStarting = false
                startTimeout?.cancel(); startTimeout = nil
                engine?.pictureInPictureActive = true
                startProgressSaving()   // P1-播4：小窗期间每 5 秒落盘+每秒查源
            }
        }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        let cid = ObjectIdentifier(c)
        MainActor.assumeIsolated {
            // 绑定名不用 controller：同名 let 会遮蔽属性，令下方 controller = nil 赋给 let 常量编译不过
            guard let current = controller, ObjectIdentifier(current) == cid else { return }
            pipStarting = false
            startTimeout?.cancel(); startTimeout = nil
            // 直播 reconnect 换源触发的停窗：不算用户关窗，重建 controller
            // 自动重开小窗，engine 不停（音频一直在播，画面接新 layer）
            if restartAfterStop {
                restartAfterStop = false
                engine?.pictureInPictureActive = false
                if rebuildControllerIfNeeded() {
                    startPiP()
                    startProgressSaving()
                    return
                }
                // 新 load 的 source 尚未就绪：退避重试重开，不停 engine
                // （音频一直在播，停了就从冻帧变全灭）；5 次仍无源才放弃，
                // 落回下方正常关窗清理
                retryRestartPiP(attemptsLeft: 5)
                return
            }
            // P1-播4：关小窗存最后位置再停周期落盘（页内关窗后 pollLoop 接管）
            stopProgressSaving(save: true)
            engine?.pictureInPictureActive = false
            if !viewAlive { engine?.stop(); controller = nil; engine = nil; sourceID = nil }
        }
    }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        let cid = ObjectIdentifier(c)
        MainActor.assumeIsolated {
            // 绑定名不用 controller：同名 let 会遮蔽属性，令下方 controller = nil 赋给 let 常量编译不过
            guard let current = controller, ObjectIdentifier(current) == cid else { return }
            pipStarting = false
            restartAfterStop = false
            startTimeout?.cancel(); startTimeout = nil
            stopProgressSaving(save: !viewAlive)   // P1-播4：退页失败停引擎前存位置
            engine?.pictureInPictureActive = false
            // 退页后自动小窗启动失败：没人看的 engine 不能留后台播，必须停并清 owner；
            // 页内手动启动失败 viewAlive=true，只清标志，页内播放照常。
            if !viewAlive {
                pendingStart?.cancel(); pendingStart = nil
                engine?.stop(); controller = nil; engine = nil; sourceID = nil
            }
        }
    }
    func teardown() {
        pipStarting = false
        restartAfterStop = false
        startTimeout?.cancel(); startTimeout = nil
        // P1-播4：接管/显式关闭停引擎前存最后位置（didStop 迟到时 engine 已清）
        stopProgressSaving(save: true)
        pendingStart?.cancel(); pendingStart = nil
        controller?.stopPictureInPicture()
        engine?.pictureInPictureActive = false
        engine?.stop()
        controller = nil; engine = nil; sourceID = nil
    }
    // 新播放页接管：旧小窗（owner 不是本页 engine）先停再清，防旧小窗与新页双播。
    // 本页 engine 同一对象重现（页内重现/切集同 engine）不误杀自己的小窗。
    func takeover(currentEngine: AetherEngine?) {
        pendingStart?.cancel(); pendingStart = nil
        if let old = engine, old !== currentEngine {
            teardown()
        } else if engine == nil, controller != nil {
            teardown()
        }
    }
}

// Token 镜像：AetherKit 独立 target 不能引主模块 Theme，镜像同名同值，
// 改值两处同改（grep 门禁核对 Color(red: 只许出现在 token 定义处）。
enum AetherTheme {
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)
    static let accentSoft = Color(red: 0.45, green: 0.35, blue: 0.95).opacity(0.12)
    static let live = Color(red: 1, green: 0.23, blue: 0.19)
    enum Radius { static let s: CGFloat = 8; static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 20 }
    enum Space { static let xs: CGFloat = 4; static let s: CGFloat = 8; static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 24 }
    enum Motion {
        static let fast = Animation.easeOut(duration: 0.16)
        static let base = Animation.spring(response: 0.34, dampingFraction: 0.86)
        static let drawer = Animation.easeOut(duration: 0.28)
    }
    // 直播模糊加载占位渐变（功能性占位，非选中态渐变）
    static let liveBackdrop = LinearGradient(
        colors: [.black, Color(red: 0.16, green: 0.14, blue: 0.28), .black],
        startPoint: .topLeading, endPoint: .bottomTrailing)
}

// 按压反馈：缩放 0.96 + 轻触觉，与主模块 PressableButtonStyle 同参数
struct AetherPressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(AetherTheme.Motion.base, value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
    }
}

// 等待屏小组件（补-06+13/17）：独立 target 不能引主模块
// PixelWaitBar/WaitStageText，此处复制同规格小视图。
/// 像素条：7 个小方块依次点亮（accent），未亮 accentSoft，替菊花。
struct AetherPixelWaitBar: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.18)) { ctx in
            let lit = Int(ctx.date.timeIntervalSinceReferenceDate / 0.18) % 8
            HStack(spacing: 5) {
                ForEach(0..<7, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(i < lit ? AetherTheme.accent : AetherTheme.accentSoft)
                        .frame(width: 9, height: 9)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(AetherTheme.accentSoft, in: Capsule())
        }
        .accessibilityLabel("加载中")
    }
}
/// 当前等待段 + 本段已等待秒（补-17）。
struct AetherWaitStageText: View {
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

public struct AetherExternalSubtitle: Equatable {
    public var url: URL
    public var label: String?
    public var headers: [String: String]?
    public init(url: URL, label: String? = nil, headers: [String: String]? = nil) {
        self.url = url; self.label = label; self.headers = headers
    }
}

struct AetherTrialView: View {
    let url: URL
    let headers: [String: String]
    var onClose: () -> Void = {}
    var onFullscreen: () -> Void = {}
    var title: String = ""
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var onKernel: ((String) -> Void)? = nil
    // 自动失败出口（黑屏/超时/stalled/error）：宿主接 FS 自动切换；nil 时旧路降重封装
    var onAutoFailure: (() -> Void)? = nil
    // 黑屏自动切资格（宿主判：自动路由且非杜比/手动）：false 只诊断不切
    var autoBlackScreenSwitch: Bool = false
    var onRateChange: ((Double) -> Void)? = nil
    var onTime: ((Double) -> Void)? = nil
    var onPlayingChange: ((Bool) -> Void)? = nil
    // native 路径 presentationSize 探针：AetherEngine 无公开尺寸 API，宿主据此自动旋转
    var onVideoSize: ((CGSize) -> Void)? = nil
    var startAt: Double = 0
    // 片头/片尾按剧标记：标记入口在控制层，落盘由宿主（App）按剧名存 UserDefaults
    var onMarkIntro: ((Double) -> Void)? = nil
    var onMarkOutro: ((Double) -> Void)? = nil  // 参数为距结尾秒数
    var onResetSkip: (() -> Void)? = nil
    var skipOutro: Double = 0  // >0 时播到距结尾该秒数自动下一集（无下一集 seek 到尾）
    var isLive: Bool = false
    // 当前内核（宿主传入）：菜单勾选与 pill 标签以真实值为准，不硬编码勾 Aether
    var currentKernel: String = "aether"
    // 弹幕由宿主 overlay 呈现，状态下传供顶栏「弹」入口与面板开关（同 Native 位）
    var danmakuOn: Bool = true
    var danmakuCount: Int = 0
    var onToggleDanmaku: ((Bool) -> Void)? = nil
    // 弹幕面板收宿主一份（与 Native 同规格）：顶栏「弹」只回调，状态/匹配在宿主 controller
    var onOpenDanmakuPanel: (() -> Void)? = nil
    var externalSubtitles: [AetherExternalSubtitle] = []
    // P1-播4：与宿主 onTime 落盘同 key，登记给 PiP session 退页后落盘
    var progressKey: String = ""
    @State private var didStart = false
    @State private var didEnd = false
    @State private var didSkipOutro = false
    @State private var hideTask: Task<Void, Never>? = nil
    @State private var rate: Float = 1
    // 画面填充/适应：AetherEngine 7.83.1 无公开 gravity API（AetherPlayerSurface 只收 engine），
    // 只能设 nativePlayerLayer.videoGravity——native 路径生效，软件渲染路径不保证（诚实边界）。
    @State private var aspectFill = false
    @State private var engine: AetherEngine?
    @State private var failed = false
    @State private var failMsg = ""
    @State private var playing = true
    @State private var showControls = true
    @State private var showSpeed = false
    @State private var panel: String? = nil
    @State private var scrubTime: Double? = nil
    @AppStorage("chrome.showCast") private var showCastBtn = true
    @AppStorage("chrome.showDanmaku") private var showDanmakuBtn = true
    @AppStorage("chrome.showPiP") private var showPiPBtn = true
    @AppStorage("chrome.showTracks") private var showTracksBtn = true
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("settings.autoSkip") private var autoSkip = true
    @AppStorage("settings.nextEpisodePreload") private var preloadNext = true
    // 手势开关与设置页/AV 路同 key（Extras DeepSettingsView、Views2
    // MerlinPlayerView）：关掉后本内层双击/横滑不再动作，单击显隐
    // 与按钮/快捷键不受影响。旧版内层未接，设置关了 Aether 仍生效。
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
    // 靠齐2 字幕字体与弹幕共用 danmakuFontName（字体库选中即生效）
    @AppStorage("danmakuFontName") private var subtitleFontName = ""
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
    // 直播形态兜底（与 RexOverlay/FSKit 同口径，AetherKit 独立
    // target 不能引 Models.LiveClassifier，此处同规则复刻）：宿主
    // isLive 之外再认流形态——rtmp/rtsp 恒直播；.flv/.m3u8 先按
    // 直播呈现、总时长实锤 >0 点播纠回（.flv 纠回含宿主按形态
    // 误报；宿主实锤 m3u8 DVR 窗口时长不纠回）。集数不参与；纯
    // 时长未知无形态证据不推直播（旧时长兜底误锁点播勿恢复）——
    // 形态+已出画面/位置推进才成立，点播 m3u8 元数据到手
    // （dur>0）即翻回并恢复倍速/填充。旧版 effectiveLive=isLive，
    // 无自报 m3u8/.flv 直播漏判，倍速/选集/进度全显（同族 FAIL）。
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
        return form.ambiguous && !vodEvidence
            && (pos > 0 || videoSize.width > 0)
    }
    // 直播锁存的点播倍速：锁定时存、翻回点播恢复（不写 UD）
    @State private var rateBeforeLive: Float? = nil
    // 直播恒适应：填充把竖屏 9:16 放大裁上下（BUG-41）；设置值保留，
    // 只在本页直播形态下不生效，more 面板同步锁（不写 UD）。
    private var effectiveAspectFill: Bool { effectiveLive ? false : aspectFill }
    private func validNeedles(total: Double) -> (intro: Double?, outroStart: Double?) {
        guard total > 60, !effectiveLive else { return (nil, nil) }
        let intro = (skipIntroMark > 0 && skipIntroMark < total - 30) ? skipIntroMark : nil
        let outro = (effectiveSkipOutro > 0 && effectiveSkipOutro < total - 30) ? total - effectiveSkipOutro : nil
        if let intro, let outro, intro >= outro { return (intro, nil) }
        return (intro, outro)
    }
    @State private var seekHintText: String? = nil
    @State private var pos: Double = 0
    @State private var dur: Double = 0
    @State private var scrubbing = false
    @State private var loadStart = Date()
    @State private var loadElapsed = 0
    @State private var sawPlaying = false
    @State private var fellBack = false
    @State private var stalledSince: Date? = nil
    @State private var lastWatchPos: Double = 0
    @State private var lastPosAdvance = Date()
    @State private var reportedVideoSize = false
    @State private var videoSize: CGSize = .zero
    // 绿紫边诊断（根因未证实）：surface 尺寸/呈现层状态变化才记
    // 一条 NSLog（去重+1 秒节流），供真机同片三内核对照定根因
    @State private var lastSurfaceSize: CGSize = .zero
    @State private var lastSurfaceDiag = ""
    @State private var lastSurfaceDiagAt = Date.distantPast
    // P1-10 黑屏诊断（只记不降档）：native 路 playing 且位置推进满 10 秒
    // 仍无 presentationSize 记疑似黑屏进信息面板。软件渲染路无尺寸信号、
    // 音频-only 源尺寸恒零、尺寸已知也可能黑屏，三者都使该信号不足以
    // 自动降档（误杀风险），故只作诊断，自动切换仍靠预探/手动切内核。
    @State private var firstPlayingAt: Date? = nil
    @State private var blackScreenSuspect = false
    // 片C 中途缓冲文案：首播后 phase 落 loading/rebuffering/stalled
    // 时显缓冲层（poll 写、变化才写），填看门狗回退前黑屏空白
    @State private var phaseBuffering = false
    @State private var lastSentSecond = -1
    @State private var pollTick = 0
    @State private var closedExplicitly = false
    @State private var pipReady = false
    @State private var myGeneration = 0
    // URL 代次：切集/切档复用同一视图时，旧 load 回包与旧引擎状态不得污染新 URL。
    @State private var loadGeneration = 0
    @State private var loadAttempt = 0
    @State private var loadingURL: URL? = nil
    @State private var readyURL: URL? = nil
    // BUG-21 外界干扰续播：意图与系统暂停分离，快照位置，恢复退避补播/重建
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var networkMonitor = AetherNetworkMonitor()
    @State private var wantsPlayback = true
    // P1-播9：中断原因分开记账（与主模块 PlaybackInterruptionMonitor 同口径；
    // AetherKit 独立 target 不能引主模块）。旧版共用 interrupted 一旗，
    // 来电中回前台 scenePhase .active 直接清旗抢播。
    private enum InterruptReason: Hashable {
        case audio, route, background, network
    }
    @State private var interruptReasons: Set<InterruptReason> = []
    private var interrupted: Bool { !interruptReasons.isEmpty || networkMonitor.isDown }
    @State private var pausedByRouteChange = false
    // 用户在小窗里暂停（系统直停 engine、不走 togglePlay）：关窗不续播
    @State private var pipUserPaused = false
    @State private var resumeSnapshot: (position: Double, wasPlaying: Bool)? = nil
    @State private var resumeStartAt: Double = 0
    @State private var resumeURL: URL? = nil
    @State private var resumeTask: Task<Void, Never>? = nil
    @State private var wasPiPActive = false
    // FEAT-06 字幕 cue 时钟：cue 是源 PTS，须对 engine.sourceTime 绘制（guide 明示），
    // poll 500ms 更新，与进度条同粒度。
    @State private var cueTime: Double = 0
    // FEAT-06/07 选中态本地镜像：engine 是 @State 非 ObservedObject，其 @Published
    // 变化不触发本视图重绘，播放中靠 pos 变化顺带刷新、暂停时勾选不刷新。
    // 点选先写镜像立即重绘，再调 engine；镜像未设时以 engine 真值为准。
    // 切集/切档 resetForLoad 清镜像，防旧集选中串到新集。
    @State private var subtitleMirror: Int? = nil
    @State private var subtitleMirrorSet = false
    @State private var audioMirror: Int? = nil
    @State private var audioMirrorSet = false
    // 补-17 当前等待段（真实信号分段）：引擎/加载未起=解析，
    // 已起加载但时长/位置皆 0=连接，已有时长或位置仍未首播=
    // 首帧，首播后 phase 落 loading/rebuffering/stalled=缓冲。
    private var currentWaitStage: String {
        if failed { return "" }
        if phaseBuffering { return "缓冲" }
        if blackScreenSuspect && !reportedVideoSize { return "首帧" }
        guard !sawPlaying else { return "" }
        if engine == nil || loadingURL == nil { return "解析" }
        if dur <= 0 && pos <= 0 { return "连接" }
        return "首帧"
    }
    private func noteWaitStage(_ stage: String) {
        guard stage != waitStage else { return }
        if !waitStage.isEmpty {
            NSLog("[WaitStage] Aether %@ elapsed=%.1fs -> %@", waitStage,
                  Date().timeIntervalSince(waitStageSince),
                  stage.isEmpty ? "done" : stage)
        }
        waitStage = stage
        waitStageSince = Date()
        if !stage.isEmpty { NSLog("[WaitStage] Aether %@ start", stage) }
    }
    // 补-08 长按临时倍速：只改引擎倍速+上报宿主（弹幕同步），
    // 不写 rate 偏好状态/UD，松手恢复 rate；直播/面板/倍速浮层不生效。
    private func beginLongPressRate() {
        guard gestureLongPress, !effectiveLive, !longPressActive,
              panel == nil, !showSpeed, !failed else { return }
        longPressActive = true
        engine?.setRate(Float(gestureLongPressRate))
        onRateChange?(gestureLongPressRate)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    private func endLongPressRate() {
        guard longPressActive else { return }
        longPressActive = false
        longPressEndedAt = Date()
        let restore: Float = effectiveLive ? 1 : rate
        engine?.setRate(restore)
        onRateChange?(Double(restore))
    }

    init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
        // 设置页默认倍速优先（改设置即生效）；未设过才用上次手动倍速
        let saved = UserDefaults.standard.object(forKey: "settings.defaultRate") as? Double
            ?? UserDefaults.standard.object(forKey: "aether.rate") as? Double ?? 1
        _rate = State(initialValue: Float(saved))
        _aspectFill = State(initialValue: UserDefaults.standard.bool(forKey: "settings.aspectFill"))
    }
    var body: some View {
        GeometryReader { geo in
        ZStack {
            Color.black
            if let engine {
                AetherPlayerSurface(engine: engine)
                    // 绿紫边硬化（片C，未证实根因）：黑底+clipped，
                    // 渲染边缘半透明/越界像素只露黑；gravity 口径
                    // 不动（applyGravity 照用户适应/填充设置）。
                    // 像素对齐：旧版 surface 无显式 frame、靠 ZStack
                    // 撑满，geo 分数尺寸（分屏/嵌入/旋转过渡）时
                    // 底边落分数像素、末行重采样可露色边。现宽高
                    // 向下取整到像素网格、左上对齐（居中会把余量
                    // 分到两侧、原点仍分数），余量 <1px 露黑底。
                    .frame(width: pixelSnapped(geo.size.width),
                           height: pixelSnapped(geo.size.height))
                    .background(Color.black)
                    .clipped()
                    .contentShape(Rectangle())
                    // 手势只挂画面层：控制层按钮在上层拦截点按，不再误触发显隐；
                    // 双击优先于单击（exclusively），单击不再闪烁。
                    .gesture(TapGesture(count: 2).onEnded {
                            guard gestureDoubleTap else { return }
                            togglePlay()
                        }
                        .exclusively(before: TapGesture().onEnded {
                            // 长按松手不触发单击显隐（tap/drag onEnded 顺序不定双守卫）
                            guard !longPressActive,
                                  Date().timeIntervalSince(longPressEndedAt) > 0.35 else { return }
                            if showControls { showSpeed = false }
                            withAnimation(AetherTheme.Motion.base) { showControls.toggle() }
                            if showControls { scheduleHide() }
                        }))
                    .simultaneousGesture(DragGesture(minimumDistance: 30)
                        .onChanged { v in
                            // 进度条/底栏区域让行：外层横滑不在底部 150pt 内抢 seek（双 seek/底栏误 seek）
                            guard v.startLocation.y <= geo.size.height - 150 else { return }
                            if abs(v.translation.width) > 30 { endLongPressRate() }
                            guard gestureHorizontalSeek, !effectiveLive, dur > 0 else { return }
                            let target = min(max(pos + v.translation.width / 5, 0), dur)
                            let delta = Int(target - pos)
                            seekHintText = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(fmt(dur))"
                        }
                        .onEnded { v in
                            guard v.startLocation.y <= geo.size.height - 150 else { seekHintText = nil; return }
                            guard gestureHorizontalSeek, !effectiveLive, dur > 0 else { seekHintText = nil; return }
                            let target = min(max(pos + v.translation.width / 5, 0), dur)
                            Task { await engine.seek(to: target) }
                            Task { try? await Task.sleep(nanoseconds: 600_000_000); seekHintText = nil }
                        })
                    // 补-08 长按倍速：simultaneous 不抢单击/双击/横滑；
                    // 横滑位移超阈值时在上方 Drag onChanged 取消（见下注），
                    // 松手由 minDistance=0 Drag onEnded 恢复。直播守卫在
                    // beginLongPressRate 内。
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.45, maximumDistance: 20)
                        .onEnded { _ in beginLongPressRate() })
                    .simultaneousGesture(DragGesture(minimumDistance: 0)
                        .onEnded { _ in endLongPressRate() })
                    .frame(width: geo.size.width, height: geo.size.height,
                           alignment: .topLeading)
            }
            subtitleOverlay(width: geo.size.width, height: geo.size.height)
            failedOverlay
            if let seekHintText {
                HStack(spacing: 8) {
                    Image(systemName: "forward.fill")
                    Text(seekHintText).font(.headline.monospacedDigit())
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: AetherTheme.Radius.l))
                .foregroundStyle(.white)
                .offset(y: -110)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if longPressActive {
                Text("\(String(format: "%.2gx", gestureLongPressRate)) 长按倍速")
                    .font(.headline.monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .offset(y: -110).allowsHitTesting(false)
            }
            controlsOverlay(geo)
            if let panel {
                panelView(panel, width: geo.size.width)
            }
            speedOverlay(geo)
        }
        .animation(AetherTheme.Motion.base, value: showControls)
        .onAppear {
            lastSurfaceSize = geo.size
            applyGravity()
        }
        .onChange(of: geo.size) { size in
            // 旋转/分屏尺寸变：重申硬化+记诊断，防旧 frame/contentsScale 残留
            if size != lastSurfaceSize {
                lastSurfaceSize = size
                applyGravity()
            }
        }
        .onChange(of: pos) { t in
            if skipIntroMark > 0, t >= skipIntroMark { sawPastIntro = true }
        }
        .animation(AetherTheme.Motion.base, value: showSpeed)
        .onChange(of: effectiveLive) { live in
            if live { endLongPressRate(); lockForLive() } else { unlockFromLive() }
        }
        .onChange(of: currentWaitStage) { noteWaitStage($0) }
        .animation(AetherTheme.Motion.drawer, value: panel)
        // 面板/倍速开合信号给宿主 PlayerLockOverlay（Extras）：面板开时
        // 宿主边缘条/锁定钮撤下，不压右抽屉面板。AetherKit 独立 target
        // 不能引主模块常量，通知名与 Extras.PlayerPanelSignal 同字面
        // （同 FSKit 口径，source="aether" 独立来源防误清 fs/av/danmaku/danmaku-app）。
        .onChange(of: panel) { _ in postPanelSignal() }
        .onChange(of: showSpeed) { _ in postPanelSignal() }
        .onChange(of: showControls) { _ in postControlsSignal() }
        .animation(AetherTheme.Motion.fast, value: seekHintText)
        .ignoresSafeArea()
        }
        .onAppear {
            // 补发当前面板/倍速态（同宿主弹幕面板口径）：overlay 条件
            // 重挂时 onChange 不触发，不补发边缘条/锁定钮压回面板
            postPanelSignal()
            postControlsSignal()
            networkMonitor.start()
            loadStart = Date()
            if engine == nil { do { engine = try AetherEngine() } catch { failed = true; failMsg = String(describing: error) } }
            applyGravity()
            // 新页接管：取消上一视图退场待启动的 PiP，且旧小窗活跃时先停旧
            // engine/controller 再清 owner，防退页小窗与新页双播
            AetherPiPSession.shared.takeover(currentEngine: engine)
            AetherPiPSession.shared.viewAlive = true
            AetherPiPSession.shared.generation += 1
            myGeneration = AetherPiPSession.shared.generation
            scheduleHide()
            // 初始即直播 onChange 不触发：进页补锁（同 RexOverlay），
            // 否则 rate 状态仍是保存的 2x、与引擎实际 1x 不一致
            if effectiveLive { lockForLive() }
        }
        .onDisappear {
            endLongPressRate()
            noteWaitStage("")
            postPanelSignal(open: false)
            resumeTask?.cancel(); resumeTask = nil
            networkMonitor.stop()
            hideTask?.cancel()
            let session = AetherPiPSession.shared
            // P1-播4：退页前再登记一次进度身份，防 ensurePiP 后切集 key 已变
            if myGeneration == session.generation {
                session.viewAlive = false
                session.progressKey = progressKey
                session.progressIsLive = isLive
            }
            let gen = myGeneration
            if closedExplicitly || failed {
                engine?.stop()
            } else if session.controller?.isPictureInPictureActive == true {
                // 已在小窗：不 stop，session 持有 engine/controller 继续播
            } else if pipReady && playing && autoPiPEnabled {
                // 退到首页自动小窗；延迟 0.8s，切集/切档新视图出现会取消
                // 闭包只捕获 Sendable 的 gen，session 在 assumeIsolated 内取：
                // Swift 6 下 @Sendable 闭包捕获 @MainActor 类实例会报并发错误
                let work = DispatchWorkItem {
                    MainActor.assumeIsolated {
                        let session = AetherPiPSession.shared
                        guard session.generation == gen, !session.viewAlive,
                              session.controller != nil,
                              !session.isStartingOrActive else { return }
                        session.startPiP()
                    }
                }
                session.pendingStart = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            } else {
                engine?.stop()
            }
        }
        .task(id: url.absoluteString + "|\(loadAttempt)") { await loadCurrent() }
        .task(id: url) { await pollLoop() }
        .onChange(of: scenePhase) { phase in
            // BUG-21：切后台/锁屏快照，回前台按意图续播原位置
            switch phase {
            case .background, .inactive: handleInterruptionBegan(.background, pauseNow: false)
            case .active: attemptResume(clearing: .background)
            @unknown default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.interruptionNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                handleInterruptionBegan(.audio, pauseNow: true)
            case .ended:
                let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                if AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume) {
                    attemptResume(clearing: .audio)
                } else {
                    // 无 shouldResume 不自动播（系统口径，边界）：只清来电账
                    // 并清快照，之后回前台不拿旧位置抢播
                    interruptReasons.remove(.audio)
                    resumeSnapshot = nil
                    resumeTask?.cancel(); resumeTask = nil
                }
            @unknown default:
                break
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            switch reason {
            case .oldDeviceUnavailable:
                pausedByRouteChange = true
                handleInterruptionBegan(.route, pauseNow: true)
            case .newDeviceAvailable:
                if pausedByRouteChange {
                    pausedByRouteChange = false
                    attemptResume(clearing: .route)
                }
            default:
                break
            }
        }
        .onChange(of: networkMonitor.isDown) { down in
            if down { handleInterruptionBegan(.network, pauseNow: false) }
            else { attemptResume(clearing: .network) }   // 与 restoredTick 双触发幂等，防 onChange 顺序丢恢复
        }
        .onChange(of: networkMonitor.restoredTick) { _ in
            attemptResume(clearing: .network)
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
            userInfo: ["source": "aether", "open": open ?? (panel != nil || showSpeed)])
    }

    // 轮询整段 @MainActor：Swift 6 下 .task 闭包非隔离，直接在里面写 @State/调
    // @MainActor 辅助（ensurePiP/fallbackToRemux）会报并发错误，抽函数收口。
    @MainActor private func pollLoop() async {
            while !Task.isCancelled {
                if !sawPlaying {
                    let e = Int(Date().timeIntervalSince(loadStart))
                    if e != loadElapsed { loadElapsed = e }
                }
                if let engine, loadingURL == url {
                    // P1-播9 小窗暂停同步：小窗活跃且 phase=paused、非来电/
                    // 拔耳机/断网所致，即用户在小窗暂停，同步意图关窗不续播；
                    // 小窗里再播则恢复意图。切后台账不排除（小窗正播时
                    // App 本就在后台）。
                    let pipActive = AetherPiPSession.shared.controller?.isPictureInPictureActive == true
                    if pipActive && engine.playbackPhase == .paused && wantsPlayback
                        && !interruptReasons.contains(.audio)
                        && !interruptReasons.contains(.route)
                        && !interruptReasons.contains(.network) {
                        wantsPlayback = false
                        pipUserPaused = true
                        playing = false
                        resumeTask?.cancel(); resumeTask = nil
                        resumeSnapshot = nil
                    }
                    if pipActive && engine.playbackPhase == .playing {
                        pipUserPaused = false
                        wantsPlayback = true
                    }
                    // BUG-21 小窗进出：页内关小窗系统可能顺手暂停，按意图续播；
                    // 用户已在小窗暂停（pipUserPaused/wantsPlayback=false）不续
                    if wasPiPActive && !pipActive && wantsPlayback && !pipUserPaused
                        && engine.playbackPhase == .paused && !interrupted {
                        resumeSnapshot = (position: pos, wasPlaying: true)
                        attemptResume()
                    }
                    if wasPiPActive && !pipActive { pipUserPaused = false }
                    wasPiPActive = pipActive
                    let isReady = readyURL == url
                    if isReady && !scrubbing {
                        // 节流：值没变不写 @State（暂停/缓冲时免 2fps 空转重绘）；
                        // onTime 只在整秒变化时回调（宿主弹幕/进度本就按秒用）
                        if abs(engine.currentTime - pos) > 0.01 { pos = engine.currentTime }
                        if abs(engine.sourceTime - cueTime) > 0.01 { cueTime = engine.sourceTime }
                        if abs(engine.duration - dur) > 0.01 { dur = engine.duration }
                        if Int(pos) != lastSentSecond { lastSentSecond = Int(pos); onTime?(pos) }
                        if !reportedVideoSize,
                           let size = engine.nativePlayerLayer?.player?.currentItem?.presentationSize,
                           size.width > 0, size.height > 0 {
                            reportedVideoSize = true
                            videoSize = size
                            onVideoSize?(size)
                            // 首帧尺寸到手即重申硬化+诊断（load 时
                            // native 层/尺寸常未就绪，旧版只等 ensurePiP 补）
                            applyGravity()
                        }
                        if !didStart && dur > 0 {
                            didStart = true
                            // 干扰重建续播位置优先于初始 startAt（同 URL 才认，防切集串位）
                            let effectiveStart = (resumeURL == url && resumeStartAt > 5)
                                ? resumeStartAt : startAt
                            // P1-播10 近尾续播：旧版 effectiveStart<dur-10 才
                            // seek，片尾 10 秒内续播点被丢弃从头播。现钳到
                            // dur-10 重播最后一段，播完走片尾/下一集。
                            if effectiveStart > 5 {
                                let target = dur > 15 ? min(effectiveStart, dur - 10)
                                    : min(effectiveStart, max(0, dur - 1))
                                await engine.seek(to: target)
                            }
                            resumeStartAt = 0
                            resumeURL = nil
                        }
                        if !effectiveLive && autoSkip && !didSkipOutro && !didEnd && effectiveSkipOutro > 0 && dur > effectiveSkipOutro + 30 && pos > 5 && pos >= dur - effectiveSkipOutro {
                            didSkipOutro = true
                            didEnd = true
                            if let onNext { onNext() } else { await engine.seek(to: dur) }
                        }
                        if !didEnd && dur > 0 && pos >= dur - 1 {
                            didEnd = true
                            onNext?()
                        }
                    }
                    // 回退链（映匣式）：首帧超时/源耗尽/引擎报错自动降重封装，只降一次防环。
                    // 边界：黑屏有声时 phase=playing，本信号抓不到，靠手动切内核。
                    // 未 ready 时只认本 URL 的零进展超时；旧 URL 的 phase/pos 不得触发新 URL 回退或下一集。
                    if isReady {
                        if engine.playbackPhase == .playing {
                            sawPlaying = true
                            if firstPlayingAt == nil { firstPlayingAt = Date() }
                            // P1-10 疑似黑屏诊断：仅 native 路（有 layer 可读
                            // presentationSize）判；软件路 layer 为 nil 不判，
                            // 免正常软件渲染被记成疑似。只记诊断不降档。
                            if !reportedVideoSize, engine.nativePlayerLayer != nil,
                               let t0 = firstPlayingAt,
                               Date().timeIntervalSince(t0) > 10, pos > 5 {
                                blackScreenSuspect = true
                                // 黑屏自动切 FS 一次（fellBack 防环）：门槛齐才切——
                                // 有视频轨（纯音频不误切）+playing>10s+pos>5+无
                                // presentationSize+非 PiP/后台/断网/中断/AirPlay+
                                // 宿主 autoBlackScreenSwitch（手动/杜比不切）。
                                // 无渲染帧 API，videoSize 单信号不够，故叠视频轨
                                // 与外放排除；软件路 layer nil 不判（边界明示）。
                                let player = engine.nativePlayerLayer?.player
                                let hasVideoTrack = player?.currentItem?.tracks
                                    .contains { $0.assetTrack?.mediaType == .video } ?? false
                                let suppressed = AetherPiPSession.shared.controller?
                                        .isPictureInPictureActive == true
                                    || interrupted || networkMonitor.isDown
                                    || UIApplication.shared.applicationState != .active
                                    || player?.isExternalPlaybackActive == true
                                if autoBlackScreenSwitch, !fellBack, hasVideoTrack,
                                   !suppressed, onAutoFailure != nil {
                                    NSLog("[BlackScreen] auto-switch FS pos=%.1f hasVideoTrack=yes", pos)
                                    fallbackToRemux()
                                }
                            }
                            if reportedVideoSize { blackScreenSuspect = false }
                        } else if engine.playbackPhase == .paused {
                            firstPlayingAt = nil   // 暂停不计入 10 秒诊断窗
                        }
                        // playing 以引擎 phase 为准同步（缓冲/卡顿仍算播放意图，暂停/结束/出错才 false）
                        switch engine.playbackPhase {
                        case .playing, .loading, .seeking, .rebuffering, .stalled:
                            if !playing { playing = true; onPlayingChange?(true) }
                        case .paused, .ended, .idle, .error:
                            if playing { playing = false; onPlayingChange?(false) }
                        }
                        // 片C 缓冲文案接线：seeking 有 seek 提示不叠加，
                        // 只认 loading/rebuffering/stalled 且已首播过
                        let bufferingNow: Bool = {
                            guard sawPlaying, wantsPlayback else { return false }
                            switch engine.playbackPhase {
                            case .loading, .rebuffering, .stalled: return true
                            default: return false
                            }
                        }()
                        if bufferingNow != phaseBuffering { phaseBuffering = bufferingNow }
                        // PiP 探查节流：未就绪每轮查，就绪后每 4 秒复查 source 是否更换
                        pollTick += 1
                        if !pipReady || pollTick % 8 == 0 { ensurePiP(engine) }
                        applyRemoteBuffer(engine)
                    }
                    if !fellBack {
                        let phase = engine.playbackPhase
                        // 小窗活跃/App 非活跃时不自动降重封装：后台 pos/phase 信号不可靠
                        // （小窗暂停、系统挂起渲染都像冻结），误降会 teardown 杀掉小窗，
                        // 且重封装供字节层在后台拉不到流、mr_open 直接 open_input 失败。
                        // 期间每轮重置看门狗计时，回前台/关小窗后重新给满宽限再判。
                        let suppressFallback = AetherPiPSession.shared.controller?.isPictureInPictureActive == true
                            || interrupted || networkMonitor.isDown
                            || UIApplication.shared.applicationState != .active
                        if suppressFallback {
                            stalledSince = nil
                            lastWatchPos = pos; lastPosAdvance = Date()
                            if !sawPlaying { loadStart = Date() }
                        }
                        // P1-播6 首帧看门狗：未 sawPlaying 超 30 秒即降，不再要求
                        // dur/pos 皆 0——拿到 metadata（dur>0）但首帧不出、phase
                        // 停 loading 的形态旧判据永远不触发。只认播放意图
                        // wantsPlayback（用户暂停置 false；中断/拔耳机走
                        // interrupted suppress 并重置 loadStart），不认 playing——
                        // phase 异常停 paused 时 playing=false 会把看门狗堵死。
                        // PiP/后台/断网 suppress 期间上面已重置 loadStart，
                        // 回前台重新给满 30 秒。
                        let timedOut = wantsPlayback && !sawPlaying
                            && Date().timeIntervalSince(loadStart) > 30
                        // stalled(false) 是引擎 reopen 自愈中，连续8秒仍如此才降；只认当前 URL 已 ready 的 phase
                        if !suppressFallback && isReady && phase == .stalled(reconnecting: false) {
                            if stalledSince == nil { stalledSince = Date() }
                        } else { stalledSince = nil }
                        let dead = stalledSince.map { Date().timeIntervalSince($0) > 8 } ?? false
                        var isError = false
                        if isReady, case .error = phase { isError = true }
                        // pos 看门狗：已起播后进度冻结 15 秒（phase=playing/rebuffering/
                        // stalled(reconnecting:true) 旧链全抓不到）自动降重封装。
                        // 暂停/seek/片尾不计；黑屏有声 pos 照常推进仍抓不到（边界，靠预探/手动切）。
                        var posFrozen = false
                        // 直播 dur 是已产出量、pos 常贴 dur-2 内，片尾排除会让直播看门狗永不触发
                        if isReady && sawPlaying && playing && !scrubbing && (isLive || !(dur > 0 && pos >= dur - 2)) {
                            switch phase {
                            case .paused, .ended, .idle, .seeking:
                                lastWatchPos = pos; lastPosAdvance = Date()
                            default:
                                if abs(pos - lastWatchPos) > 0.1 {
                                    lastWatchPos = pos; lastPosAdvance = Date()
                                } else if Date().timeIntervalSince(lastPosAdvance) > (isLive ? 8 : 15) {
                                    posFrozen = true
                                }
                            }
                        } else {
                            lastWatchPos = pos; lastPosAdvance = Date()
                        }
                        if !suppressFallback && (timedOut || dead || isError || posFrozen) {
                            fallbackToRemux()
                        }
                    }
                }
                // 功耗：前台播放 500ms 保进度/看门狗粒度；前台暂停降到
                // 1s（只剩状态同步）；后台无小窗降到 2s（看门狗本就
                // suppress、进度落盘归 PiP session）；后台小窗活跃保
                // 500ms，小窗暂停同步不能迟钝（P1-播9 关窗竞态）。
                let pipNow = AetherPiPSession.shared.controller?.isPictureInPictureActive == true
                let interval: UInt64 = pipNow || (scenePhase == .active && wantsPlayback)
                    ? 500_000_000
                    : (scenePhase == .active ? 1_000_000_000 : 2_000_000_000)
                try? await Task.sleep(nanoseconds: interval)
            }
    }
    // MARK: - 控制层（与 Native 页像素/行为对齐：顶栏一行、中央 56、底栏 pill 固定顺序）
    // 顶栏：叉44+标题+LIVE(直播，只此一处)+弹44+更多44；第二行菜单已取消，
    // 选集/清晰度/内核/跳过/倍速/下一集/PiP/填充全部进底栏或更多，与 Native 同位同序。
    // FEAT-06/07：AetherEngine 7.83.1 有 audioTracks/subtitleTracks/select*/clearSubtitle
    // 公开 API（源码实锤），字幕/音轨进更多菜单 tracks 面板；旋转画面仍无 API 不加假按钮。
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
                .background(AetherTheme.live, in: Capsule())
                .opacity(effectiveLive ? 1 : 0)
                .accessibilityHidden(effectiveLive == false)
            if true { // 窄屏也保留档位胶囊+时钟（定版），槽位常驻不跳位
                Text(infoText ?? " ").font(.caption2.monospacedDigit()).lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: geo.size.width >= 700 ? 110 : 0, height: 24)
                    .background(.ultraThinMaterial, in: Capsule())
                    .foregroundStyle(.white)
                    .opacity(geo.size.width >= 700 && infoText != nil ? 1 : 0)
                Text(clockText).font(.subheadline.monospacedDigit())
                    .foregroundStyle(.white).lineLimit(1)
                    .frame(width: geo.size.width >= 700 ? 48 : 0)
                    .opacity(geo.size.width >= 700 ? 1 : 0)
            }
            if geo.size.width >= 700 {
                Text(statusText).font(.caption2.monospacedDigit()).lineLimit(1)
                    .frame(width: 104, height: 24)
                    .background(.ultraThinMaterial, in: Capsule()).foregroundStyle(.white)
                if showTracksBtn { glassButton("captions.bubble") { pokeControls(); openPanel("tracks") }
                    .accessibilityLabel("字幕音轨") }
                if showFullscreenBtn { glassButton("arrow.up.left.and.arrow.down.right") { pokeControls(); onFullscreen() }
                    .accessibilityLabel("全屏旋转") }
                if showPiPBtn { glassButton("pip.enter") { pokeControls(); AetherPiPSession.shared.startPiP() }
                    .opacity(pipReady ? 1 : 0.35).disabled(pipReady == false)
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
                        .overlay(Circle().fill(AetherTheme.accent.opacity(danmakuOn ? 0.85 : 0)))
                        .overlay(Circle().stroke(danmakuOn ? AetherTheme.accent : .white.opacity(0.25),
                                                 lineWidth: danmakuOn ? 1.5 : 0.5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(AetherPressableButtonStyle())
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
            .buttonStyle(AetherPressableButtonStyle())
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
                    if let engine { let target = max(pos - Double(seekSeconds), 0); Task { await engine.seek(to: target) } }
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
            .buttonStyle(AetherPressableButtonStyle())
            glassButton("goforward") {
                    pokeControls()
                    if let engine { let target = pos + Double(seekSeconds); Task { await engine.seek(to: target) } }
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
                pokeControls(); if let engine { Task { await engine.seek(to: target) } }
            }
        } else if inOutro, !dismissedOutro, !autoSkip {
            skipCapsule("跳过片尾", dismiss: { dismissedOutro = true }) {
                pokeControls()
                if let onNext { onNext() } else { if let engine { Task { await engine.seek(to: dur) } } }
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
            .buttonStyle(AetherPressableButtonStyle())
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(AetherPressableButtonStyle())
            .accessibilityLabel("本集不再提示")
        }
        .padding(.horizontal, 16).padding(.bottom, 4)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
    private func textButton(_ label: String, width: CGFloat, selected: Bool = false,
                            enabled: Bool = true) -> some View {
        Text(label).font(.headline.bold())
            .foregroundStyle(selected ? AetherTheme.accent : .white)
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: width, height: 36)
            .background(.ultraThinMaterial, in: Capsule()) // 底栏文字钮毛玻璃胶囊三内核统一（退修）
            .frame(width: width, height: 44)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
    }

    // 进度条：44 热区自绘（替 Slider 紫轨），拖动气泡定宽 140 跟圆点比例钳制，松手才 seek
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
                        if let target = scrubTime, let engine {
                            Task { await engine.seek(to: target) }
                        }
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
            .buttonStyle(AetherPressableButtonStyle())
            .accessibilityLabel(playing ? "暂停" : "播放")
            if showNextBtn { Button { pokeControls(); onNext?() } label: {
                Image(systemName: "forward.end.fill").font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .opacity(effectiveLive ? 0 : (onNext != nil ? 1 : 0.35)) // 直播不显下一集，留槽不移位
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            }
            .buttonStyle(AetherPressableButtonStyle())
            .disabled(onNext == nil || effectiveLive)
            .accessibilityLabel("下一集")
            .accessibilityHidden(effectiveLive) // 与选集/倍速同口径，VO 不停在隐形钮
            }
            Spacer(minLength: 8)
            if showQualityBtn { Button { pokeControls(); openPanel("variants") } label: {
                textButton(variantLabels.indices.contains(currentVariant) ? variantLabels[currentVariant] : "清晰度", width: 72, selected: panel == "variants",
                           enabled: variantLabels.count > 1)
            }
            .buttonStyle(AetherPressableButtonStyle())
            .disabled(variantLabels.count <= 1)
            }
            if showEpisodesBtn { Button { pokeControls(); openPanel("episodes") } label: {
                textButton("选集", width: 52, selected: panel == "episodes",
                           enabled: !episodeNames.isEmpty && !effectiveLive)
            }
            .buttonStyle(AetherPressableButtonStyle())
            .disabled(episodeNames.isEmpty || effectiveLive)
            .opacity(effectiveLive ? 0 : 1) // 直播底栏不显选集（新视频实锤），留槽不移位
            .accessibilityHidden(effectiveLive)
            }
            if showSpeedBtn { Button { pokeControls(); setSpeed(!showSpeed) } label: {
                textButton(rate == 1 ? "倍速" : String(format: "%.2gx", rate), width: 60,
                           selected: showSpeed || rate != 1, enabled: !effectiveLive)
            }
            .buttonStyle(AetherPressableButtonStyle())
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
                .buttonStyle(AetherPressableButtonStyle())
                .accessibilityLabel("全屏")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    // Aether 无码率公开 API：只显真实电量，不编网速（Native/FS 有码率才显 MB/s）
    private var statusText: String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let lvl = UIDevice.current.batteryLevel
        return lvl >= 0 ? "电量 \(Int((lvl * 100).rounded()))%" : "电量 --%"
    }
    private var clockText: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }
    // 信息胶囊：分辨率档位（探针尺寸，拿不到就不显示，不编；码率 Aether 无公开 API 不显）
    private var infoText: String? {
        guard videoSize.width > 0 else { return nil }
        if videoSize.width >= 3500 || videoSize.height >= 2000 { return "4K" }
        if videoSize.width >= 1900 || videoSize.height >= 1000 { return "1080P" }
        if videoSize.width >= 1200 || videoSize.height >= 700 { return "720P" }
        return "\(Int(videoSize.width))×\(Int(videoSize.height))"
    }

    private var kernelLabel: String {
        switch currentKernel {
        case "auto": return "自动"
        case "aether": return "Aether"
        case "fsplayer": return "FSPlayer"
        case "remux": return "重封装"
        case "avplayer": return "AVPlayer"
        case "": return "内核"
        default: return currentKernel
        }
    }

    // 倍速面板照 Rex：右侧竖列贴边毛玻璃，选中 accent+勾
    private var speedPopover: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 2) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { r in
                    Button {
                        guard !effectiveLive else { setSpeed(false); return }
                        rate = r
                        onRateChange?(Double(r))
                        UserDefaults.standard.set(Double(r), forKey: "aether.rate")
                        UserDefaults.standard.set(Double(r), forKey: "settings.defaultRate")
                        engine?.setRate(r)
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
                        .foregroundStyle(rate == r ? AetherTheme.accent : .white)
                        .padding(.horizontal, 14).frame(width: 116, height: 38)
                        .background(rate == r ? Color.white.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AetherPressableButtonStyle())
                }
            }
            .padding(8)
        }
        .frame(width: 132)
        .frame(maxHeight: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: AetherTheme.Radius.l))
        .environment(\.colorScheme, .dark) // 倍速面板恒深色玻璃：旧版漏此行，浅色模式白卡+白字割裂（Rex/FS 面板同口径）
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }


    // run340: body:458 type-check 超时拆分——失败/控制/倍速三层抽独立 builder，
    // 各自单独 type-check，body 只剩组装。行为与拆前逐行一致。
    // 起播/黑屏出口真接线（扩围退修）：等待>8 秒出重试（真重建
    // 续原位置，同失败页）/切 FSPlayer/返回；文案「可切或关闭」
    // 此前无按钮、控制层隐藏后困黑屏。毛玻璃胶囊恒深色。
    @ViewBuilder private var loadingActions: some View {
        if loadElapsed > 8 {
            HStack(spacing: 12) {
                Button("重试") {
                    resumeStartAt = isLive ? 0 : pos
                    resumeURL = url
                    wantsPlayback = true
                    failed = false; loadAttempt += 1
                    loadStart = Date(); loadElapsed = 0
                }
                Button("切 FSPlayer") { switchKernel("fsplayer") }
                Button("返回") { close() }
            }
            .font(.subheadline.bold()).foregroundStyle(.white)
            .padding(.horizontal, 18).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .environment(\.colorScheme, .dark)
        }
    }
    @ViewBuilder private var failedOverlay: some View {
            if failed {
                // 错误页压过控制层（控制层已隐藏）：按钮不被中央键/pill 压住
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
                        Button("重试") {
                            // 真重建续原位置，不从头（BUG-21）
                            resumeStartAt = isLive ? 0 : pos
                            resumeURL = url
                            wantsPlayback = true
                            failed = false; loadAttempt += 1
                        }
                        Button("切 FSPlayer") { switchKernel("fsplayer") }
                        Button("切重封装") { switchKernel("remux") }
                        Button("关闭") { close() }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                }
                .zIndex(2)
            } else if !sawPlaying {
                // 片C：旧判据带 pos==0，续播 pos>0 未首播时黑屏无文案，
                // 去掉 pos 条件只认首播信号。直播/点播阶段文案同口径：
                // 已等待秒数 + >15 秒诊断（控制层叉始终可点退出）。
                if effectiveLive {
                    // 直播模糊加载：海报未下传到本层，用模糊 material 占位不黑屏等首帧
                    ZStack {
                        // 底图不拦点按：出口钮可点、画面手势照常
                        AetherTheme.liveBackdrop
                            .blur(radius: 24)
                            .allowsHitTesting(false)
                        Rectangle().fill(.ultraThinMaterial)
                            .allowsHitTesting(false)
                        VStack(spacing: 10) {
                            AetherPixelWaitBar()
                            AetherWaitStageText(stage: currentWaitStage, since: waitStageSince)
                            Text("直播加载中").font(.footnote).foregroundStyle(.white.opacity(0.9))
                            if loadElapsed > 15 {
                                Text("已等待 \(loadElapsed) 秒仍无首帧：源站慢或流形态异常，可切重封装或关闭")
                                    .font(.footnote).foregroundStyle(.orange)
                                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                            } else if loadElapsed > 3 {
                                Text("已等待 \(loadElapsed) 秒")
                                    .font(.footnote).foregroundStyle(.white.opacity(0.7))
                            }
                            loadingActions
                        }
                        .padding(.horizontal, 22).padding(.vertical, 18)
                        .background(.regularMaterial,
                                    in: RoundedRectangle(cornerRadius: AetherTheme.Radius.xl))
                        .overlay(RoundedRectangle(cornerRadius: AetherTheme.Radius.xl)
                            .stroke(AetherTheme.accentSoft, lineWidth: 1))
                        .environment(\.colorScheme, .dark)
                    }
                    .ignoresSafeArea()
                    .transition(.opacity)
                } else {
                    VStack(spacing: 10) {
                        AetherPixelWaitBar()
                        AetherWaitStageText(stage: currentWaitStage, since: waitStageSince)
                        Text("连接源站 · 缓冲中…").font(.footnote).foregroundStyle(.white.opacity(0.9))
                        if loadElapsed > 15 {
                            Text("已等待 \(loadElapsed) 秒仍无首帧：源站慢或流形态异常，可切重封装或关闭")
                                .font(.footnote).foregroundStyle(.orange)
                                .multilineTextAlignment(.center).padding(.horizontal, 32)
                        } else if loadElapsed > 3 {
                            Text("已等待 \(loadElapsed) 秒")
                                .font(.footnote).foregroundStyle(.white.opacity(0.7))
                        }
                        loadingActions
                    }
                    .padding(.horizontal, 22).padding(.vertical, 18)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: AetherTheme.Radius.xl))
                    .overlay(RoundedRectangle(cornerRadius: AetherTheme.Radius.xl)
                        .stroke(AetherTheme.accentSoft, lineWidth: 1))
                    .environment(\.colorScheme, .dark)
                    .transition(.opacity)
                }
            } else if blackScreenSuspect && !reportedVideoSize {
                // 片C 黑屏诊断接线真缺口：疑似黑屏此前只进信息面板，
                // 黑屏当下无任何提示。现当屏出诊断文案（不拦点按，
                // 自动切 FS 资格/门槛不变；纯音频源同形态只诊断）。
                VStack(spacing: 10) {
                    AetherWaitStageText(stage: currentWaitStage, since: waitStageSince)
                    Text("疑似黑屏：进度在走但无画面，可切内核或关闭")
                        .font(.footnote).foregroundStyle(.orange)
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                    HStack(spacing: 12) {
                        Button("切 FSPlayer") { switchKernel("fsplayer") }
                        Button("切重封装") { switchKernel("remux") }
                        Button("返回") { close() }
                    }
                    .font(.subheadline.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .environment(\.colorScheme, .dark)
                }
                .transition(.opacity)
            } else if phaseBuffering {
                VStack(spacing: 10) {
                    AetherPixelWaitBar()
                    AetherWaitStageText(stage: currentWaitStage, since: waitStageSince)
                    Text("缓冲中…").font(.footnote).foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 22).padding(.vertical, 18)
                .background(.regularMaterial,
                            in: RoundedRectangle(cornerRadius: AetherTheme.Radius.xl))
                .overlay(RoundedRectangle(cornerRadius: AetherTheme.Radius.xl)
                    .stroke(AetherTheme.accentSoft, lineWidth: 1))
                .environment(\.colorScheme, .dark)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
    }
    @ViewBuilder private func controlsOverlay(_ geo: GeometryProxy) -> some View {
            if showControls && !failed {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    // 等待卡居中时撤中央钮留槽防压卡遮文案（同 Rex/FS）；
                    // 底栏播放键仍可暂停
                    centerControls
                        .opacity(wantsPlayback && (!sawPlaying || phaseBuffering
                                 || (blackScreenSuspect && !reportedVideoSize)) ? 0 : 1)
                        .disabled(wantsPlayback && (!sawPlaying || phaseBuffering
                                  || (blackScreenSuspect && !reportedVideoSize)))
                        .accessibilityHidden(wantsPlayback && (!sawPlaying || phaseBuffering
                                             || (blackScreenSuspect && !reportedVideoSize)))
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
                .buttonStyle(AetherPressableButtonStyle())
                .simultaneousGesture(TapGesture().onEnded { pokeControls() })
            }
    }
    @ViewBuilder private func speedOverlay(_ geo: GeometryProxy) -> some View {
            if showSpeed && showControls && !effectiveLive {
                // 点外关闭层避开顶栏区：浮层开着时叉仍可点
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
    // 直播成立即锁（同 RexOverlay）：关倍速/选集/跳过面板，倍速
    // 状态与引擎同回 1（旧版只 setRate(1) 不写 rate 状态，钮面/
    // 后续 load 的 isLive?1:rate 与状态不一致）、画面回适应
    // （effectiveAspectFill），均不写 UD；翻回点播恢复锁前倍速。
    @MainActor private func lockForLive() {
        if showSpeed { setSpeed(false) }
        if panel == "episodes" || panel == "skip" { panel = nil }
        if rateBeforeLive == nil { rateBeforeLive = rate }
        rate = 1
        engine?.setRate(1)
        onRateChange?(1)
        applyGravity()
    }
    @MainActor private func unlockFromLive() {
        if let r = rateBeforeLive {
            rate = r; rateBeforeLive = nil
            engine?.setRate(r)
            onRateChange?(Double(r))
        }
        applyGravity()
    }

    // run340: 三内核同构缺口——RexOverlay/FSKit 均有 setSpeed，Aether 漏定义致
    // cannot find in scope。语义照 FS：动画切换，关闭后恢复自动隐藏计时。
    @MainActor private func setSpeed(_ open: Bool) {
        withAnimation(AetherTheme.Motion.base) { showSpeed = open && !effectiveLive }
        if !open { scheduleHide() }
    }

    @MainActor private func openPanel(_ kind: String) {
        if effectiveLive, kind == "episodes" || kind == "skip" { return }
        hideTask?.cancel()
        withAnimation(AetherTheme.Motion.drawer) { panel = kind }
    }

    @MainActor private func closePanel() {
        withAnimation(AetherTheme.Motion.drawer) { panel = nil }
        scheduleHide()
    }

    // SidePanel：宽 min(320, 屏宽-48)，与 Native 面板同规格同动画（drawer）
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
                        switch kind {
                        case "more":
                            moreRow("内核：\(kernelLabel)", icon: "cpu") { panel = "kernel" }
                            moreRow(effectiveLive ? "画面：适应（直播锁定）"
                                    : (aspectFill ? "画面：填充" : "画面：适应"), icon: "aspectratio") {
                                guard !effectiveLive else { return }
                                aspectFill.toggle()
                                UserDefaults.standard.set(aspectFill, forKey: "settings.aspectFill")
                                applyGravity()
                            }
                            if !effectiveLive {
                                moreRow("跳过片头 / 片尾", icon: "forward.end") { panel = "skip" }
                                Toggle(isOn: $autoSkip) { Label("自动跳过片头片尾", systemImage: "wand.and.stars") }
                                    .foregroundStyle(.white).padding(12)
                                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
                                Toggle(isOn: $preloadNext) { Label("下一集预加载", systemImage: "arrow.down.circle") }
                                    .foregroundStyle(.white).padding(12)
                                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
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
                            moreRow("字幕 / 音轨", icon: "captions.bubble") { panel = "tracks" }
                            moreRow("播放信息", icon: "info.circle") { panel = "info" }
                            if pipReady {
                                moreRow("画中画", icon: "pip.enter") { closePanel(); AetherPiPSession.shared.startPiP() }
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
                                                ? AnyShapeStyle(AetherTheme.accent)
                                                : AnyShapeStyle(Color.white.opacity(0.15)),
                                                in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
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
                            ForEach([("auto", "自动"), ("aether", "Aether"), ("fsplayer", "FSPlayer"), ("remux", "重封装"), ("avplayer", "AVPlayer")], id: \.0) { value, label in
                                panelRow(label, selected: currentKernel == value) {
                                    closePanel()
                                    // 同值不上报不 stop：宿主 kernel 不变视图不重建，停引擎画面死住；
                                    // auto 态 currentKernel=="auto"，点 Aether 非同值仍上报钉回
                                    if value != currentKernel { switchKernel(value) }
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
                        default: // info
                            infoRow("标题", title)
                            infoRow("内核", kernelLabel == "AV" ? "AVPlayer" : kernelLabel)
                            if variantLabels.count > 1 {
                                infoRow("清晰度", variantLabels.indices.contains(currentVariant) ? variantLabels[currentVariant] : "-")
                            }
                            if !effectiveLive, !episodeNames.isEmpty {
                                infoRow("选集", "\(currentEpisode + 1) / \(episodeNames.count)")
                            }
                            infoRow("弹幕", danmakuOn ? "开（\(danmakuCount) 条）" : "关")
                            infoRow("形态", effectiveLive ? "直播" : "点播")
                            // P1-10 黑屏诊断行：尺寸已报=有画面信号；疑似=
                            // native 路播放推进 10 秒仍无尺寸（只诊断不降档，
                            // 音频源也会如此）；未报=软件路无尺寸信号可判
                            infoRow("画面", reportedVideoSize
                                ? "\(Int(videoSize.width))×\(Int(videoSize.height))"
                                : (blackScreenSuspect ? "疑似黑屏（无视频尺寸）" : "未报尺寸"))
                        }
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


    // FEAT-06/07 tracks 面板：与 Native TracksPanel 同规格（SidePanel 内列表+勾选）。
    // 轨列表直读 engine 公开属性；勾选读本地镜像（暂停时也立即刷新，见镜像声明处），
    // 选中调 select*/clearSubtitle 真生效。
    // remoteBypass（远程 HLS 直开）音轨由 AVPlayer 持有、selectAudioTrack 被引擎忽略，
    // 该形态音轨只列不选并明说，纯 Text 行不加假按钮；字幕在 bypass 走 media selection 照常可选。
    @ViewBuilder
    private var tracksPanel: some View {
        if let engine {
            let activeSubtitle = subtitleMirrorSet ? subtitleMirror : engine.activeSubtitleTrackIndex
            let activeAudio = audioMirrorSet ? audioMirror : engine.activeAudioTrackIndex
            Text("字幕").font(.subheadline.bold()).foregroundStyle(.white)
            if engine.subtitleTracks.isEmpty {
                Text(externalSubtitles.isEmpty
                     ? "源文件无内嵌字幕轨，模块也未提供外挂字幕"
                     : "外挂字幕已提供 \(externalSubtitles.count) 条，引擎尚未列出（加载中或地址不可达）")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            panelRow("关闭字幕", selected: activeSubtitle == nil
                     && (subtitleMirrorSet || !engine.isSubtitleActive)) {
                subtitleMirror = nil
                subtitleMirrorSet = true
                engine.clearSubtitle()
            }
            ForEach(engine.subtitleTracks, id: \.id) { track in
                panelRow(trackLabel(track), selected: activeSubtitle == track.id) {
                    subtitleMirror = track.id
                    subtitleMirrorSet = true
                    engine.selectSubtitleTrack(index: track.id)
                }
            }
            if engine.isLoadingSubtitles {
                Text("字幕加载中…").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            Text("音轨").font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.top, 8)
            if engine.audioTracks.isEmpty {
                Text("无可选音轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            if engine.videoRoute == .remoteBypass {
                ForEach(engine.audioTracks, id: \.id) { track in
                    panelInfoRow(trackLabel(track), selected: activeAudio == track.id)
                }
                Text("远程 HLS 直开形态音轨由系统选择，此处仅显示。")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            } else {
                ForEach(engine.audioTracks, id: \.id) { track in
                    panelRow(trackLabel(track), selected: activeAudio == track.id) {
                        audioMirror = track.id
                        audioMirrorSet = true
                        engine.selectAudioTrack(index: track.id)
                    }
                }
            }
        } else {
            Text("引擎未就绪").font(.caption).foregroundStyle(.white.opacity(0.6))
        }
    }

    // 只读行（remoteBypass 音轨）：纯 Text 无 Button，不冒充可点。
    private func panelInfoRow(_ label: String, selected: Bool) -> some View {
        HStack {
            Text(label).foregroundStyle(.white.opacity(0.75))
            Spacer()
            if selected {
                Image(systemName: "checkmark").foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(12)
        .background(selected ? AetherTheme.accent.opacity(0.55) : Color.white.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
    }

    private func trackLabel(_ track: TrackInfo) -> String {
        var parts = [track.name]
        if let language = track.language, !language.isEmpty,
           !track.name.localizedCaseInsensitiveContains(language) {
            parts.append(language)
        }
        if !track.codec.isEmpty { parts.append(track.codec) }
        if track.channels > 0 { parts.append("\(track.channels)ch") }
        if track.isForced { parts.append("强制") }
        if track.isExternal { parts.append("外挂") }
        return parts.joined(separator: " · ")
    }

    // FEAT-06 cue overlay：宿主绘制责任（Examples/README 明示 host paints）。
    // 文本 cue 底部居中黑底白字；位图 cue 按 position 归一化坐标贴图。
    // isNativelyRenderedSubtitle 轨由 AVPlayer 自己画，cue 不进 subtitleCues，不会双画。
    @ViewBuilder
    private func subtitleOverlay(width: CGFloat, height: CGFloat) -> some View {
        if let engine, engine.isSubtitleActive {
            let active = engine.subtitleCues.filter { cueTime >= $0.startTime && cueTime < $0.endTime }
            ZStack {
                ForEach(active) { cue in
                    switch cue.body {
                    case .text, .richText:
                        if let text = cue.text, !text.isEmpty {
                            VStack {
                                Spacer()
                                Text(text)
                                    // 靠齐2：字幕读 danmakuFontName 同 key
                                    // 应用字体库字体（空=系统 semibold）；
                                    // native 渲染轨由 AVPlayer 自画不在此层
                                    .font(subtitleFontName.isEmpty
                                          ? .system(size: 17, weight: .semibold)
                                          : .custom(subtitleFontName, size: 17))
                                    // HDR/EDR 下纯白字幕被显示管线顶到超亮
                                    // （真机字幕贼亮）：压到 82% 灰白保 SDR
                                    // 白位，黑底加深保对比。
                                    .foregroundStyle(Color(white: 0.82))
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(Color.black.opacity(0.62),
                                                in: RoundedRectangle(cornerRadius: AetherTheme.Radius.s))
                                    .padding(.horizontal, 24)
                                    .padding(.bottom, showControls ? 118 : 36)
                            }
                        }
                    case .image(let image):
                        Image(decorative: image.cgImage, scale: 1)
                            .resizable()
                            // 位图cue(PGS)同压亮度（自审P1）：文本已压
                            // 82%灰白，位图原图直贴HDR下仍贼亮
                            .opacity(0.82)
                            .frame(width: max(1, image.position.width * width),
                                   height: max(1, image.position.height * height))
                            .position(x: image.position.midX * width,
                                      y: image.position.midY * height)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }

    private func panelRow(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).foregroundStyle(.white)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.white)
                }
            }
            .padding(12)
            .background(selected ? AetherTheme.accent : Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
        }
    }

    private func infoRow(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name).font(.subheadline).foregroundStyle(.white.opacity(0.65))
                .frame(width: 56, alignment: .leading)
            Text(value).font(.subheadline).foregroundStyle(.white)
            Spacer()
        }
        .padding(12)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
    }

    private func moreRow(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 22)
                Text(label).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(12)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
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
        case "danmaku": return "弹幕"
        case "tracks": return "字幕 / 音轨"
        default: return "播放信息"
        }
    }

    private func glassButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.headline).foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(AetherPressableButtonStyle())
    }

    // HLS TARGETDURATION 探针：master 先取首个 variant 再读 media 清单；
    // 3 秒超时/256KB 封顶，失败回 nil 走 /4 回退，不挡起播（load 前 await
    // 有界；清单本就要拉，CDN 缓存命中时近零增耗）。
    private static func hlsTargetDuration(url: URL, headers: [String: String]) async -> Double? {
        guard url.pathExtension.lowercased() == "m3u8" else { return nil }
        func fetch(_ u: URL) async -> String? {
            var req = URLRequest(url: u, timeoutInterval: 3)
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
                  data.count <= 262_144 else { return nil }
            return String(data: data, encoding: .utf8)
        }
        func parseTD(_ text: String) -> Double? {
            for line in text.components(separatedBy: .newlines)
            where line.hasPrefix("#EXT-X-TARGETDURATION:") {
                if let v = Double(line.dropFirst("#EXT-X-TARGETDURATION:".count)
                    .trimmingCharacters(in: .whitespaces)), v > 0, v <= 60 { return v }
            }
            return nil
        }
        guard let text = await fetch(url), text.contains("#EXTM3U") else { return nil }
        if let td = parseTD(text) { return td }
        // master：下一行非 # 即 variant URI（相对按 master 解析）
        let lines = text.components(separatedBy: .newlines)
        for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
            guard i + 1 < lines.count else { break }
            let uri = lines[i + 1].trimmingCharacters(in: .whitespaces)
            guard !uri.isEmpty, !uri.hasPrefix("#"),
                  let variant = URL(string: uri, relativeTo: url)?.absoluteURL,
                  let media = await fetch(variant) else { return nil }
            return parseTD(media)
        }
        return nil
    }
    @MainActor private func loadCurrent() async {
        let gen = resetForLoad(url)
        if engine == nil {
            do { engine = try AetherEngine() } catch {
                // 引擎 init 失败与 phase error 同口径：自动降重封装，不困死失败页
                if onKernel != nil { fallbackToRemux() }
                else { failed = true; failMsg = String(describing: error) }
                return
            }
        }
        guard let engine else { return }
        let bufSec = UserDefaults.standard.object(forKey: "settings.bufferSeconds") as? Double ?? 60
        // PiP/后台音频前提：playback 类别（Info.plist 已有 UIBackgroundModes audio）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        do {
            let extSubs = externalSubtitles.map { sub in
                ExternalSubtitleTrack(url: sub.url, name: sub.label,
                                      httpHeaders: sub.headers,
                                      formatHint: ["srt", "ass", "ssa", "vtt"].contains(sub.url.pathExtension.lowercased())
                                          ? sub.url.pathExtension.lowercased() : nil)
            }
            // 缓冲段数按清单 TARGETDURATION 换算（旧硬除 4：2s 分片只给
            // 一半秒数、10s 分片给 2.5 倍）；拿不到才回退 /4。直播钳 12 秒
            // 再换算（旧固定 3 段，10s 分片即 30s 追边缘积延迟）。
            // bypass 路 forwardBufferSegments 被上游忽略，靠 applyRemoteBuffer
            // 设 preferredForwardBufferDuration（设置文案已明示边界）。
            let td = await Self.hlsTargetDuration(url: url, headers: headers)
            guard gen == loadGeneration, loadingURL == url else { return }
            let wantSec = isLive ? min(max(bufSec, 0), 12) : max(bufSec, 0)
            let segments = td.map { min(max(Int((wantSec / $0).rounded(.up)), 1), 60) }
                ?? (isLive ? 3 : max(1, Int(bufSec / 4)))
            NSLog("[Buffer] aether live=%@ bufSec=%.0f targetDuration=%@ segments=%d",
                  isLive ? "yes" : "no", bufSec,
                  td.map { String(format: "%.1f", $0) } ?? "unknown", segments)
            try await engine.load(url: url, options: .init(httpHeaders: headers, isLive: isLive,
                                                            externalSubtitles: extSubs,
                                                            forwardBufferSegments: segments))
            guard gen == loadGeneration, loadingURL == url else { return }
            readyURL = url
            engine.setRate(isLive ? 1 : rate)
            onRateChange?(Double(isLive ? 1 : rate))
            engine.play()
            applyGravity()
            applyRemoteBuffer(engine)
        } catch {
            guard gen == loadGeneration else { return }
            // load 抛错与 phase error 同口径：自动降重封装（只降一次），无回调才显失败页
            if onKernel != nil && !fellBack { fallbackToRemux() }
            else { failed = true; failMsg = String(describing: error) }
        }
    }
    // 自动回退统一入口：超时/stalled/error/load 抛错/init 失败都走这里，只降一次防环
    // 自动回退：Aether 黑屏/失败直达 FSPlayer（怪封装真机已验，含直播 FLV）；
    // 宿主 onAutoFailure 按 URL 防环（FS 已失败过则改降重封装/AV），
    // 未接宿主时旧路降重封装、直播落错误页（片A P0 不自动进重封装）。
    @MainActor private func fallbackToRemux() {
        guard !fellBack else { return }
        fellBack = true
        if let onAutoFailure {
            invalidateLoad()
            closedExplicitly = true
            AetherPiPSession.shared.teardown()
            engine?.stop()
            onAutoFailure()
            return
        }
        if isLive {
            invalidateLoad()
            engine?.stop()
            failed = true
            failMsg = "直播播放中断，可重试或手动切 FSPlayer/重封装"
            return
        }
        invalidateLoad()
        closedExplicitly = true
        AetherPiPSession.shared.teardown()
        engine?.stop()
        onKernel?("remux")
    }
    // 缓冲替代路（BUG-12，上游 7.83.1 源码核实）：远程 HLS 点播被引擎 reroute 到
    // nativeRemoteHLS bypass（PlayerState.swift nativeRemoteHLS 注释 AE#154），
    // forwardBufferSegments 在该路被忽略（同文件 forwardBufferSegments 注释明说），
    // LoadOptions 也没有映射 preferredForwardBufferDuration 的字段（bypass 内部传 0
    // 系统自适应，AetherEngine+Loading.swift）。替代路：videoRoute 公开可判，
    // 只在 .remoteBypass 时经公开 nativePlayerLayer 给当前 AVPlayerItem 设
    // preferredForwardBufferDuration=设置秒数；loopback 路不动上游 4 秒 cadence
    // （其缓冲由 forwardBufferSegments 管），直播不动（大缓冲会追直播边缘，见上游注释）。
    @MainActor private func applyRemoteBuffer(_ engine: AetherEngine) {
        guard !isLive, engine.videoRoute == .remoteBypass,
              let item = engine.nativePlayerLayer?.player?.currentItem else { return }
        let bufSec = UserDefaults.standard.object(forKey: "settings.bufferSeconds") as? Double ?? 60
        let target = max(0, min(bufSec, 120))
        if item.preferredForwardBufferDuration != target {
            item.preferredForwardBufferDuration = target
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        }
    }
    private func pixelSnapped(_ v: CGFloat) -> CGFloat {
        let scale = UIScreen.main.scale
        guard v > 0, scale > 0 else { return v }
        return (v * scale).rounded(.down) / scale
    }
    private func diagSize(_ s: CGSize) -> String {
        String(format: "%.2fx%.2f", s.width, s.height)
    }
    @MainActor private func applyGravity() {
        // 绿紫边硬化（片C，未证实根因）：native 层黑底+裁剪+不透明
        // +contentsGravity 与 videoGravity 同口径+contentsScale 钉
        // 屏幕倍率，边缘像素只露黑。软件渲染路无公开呈现层
        // （engine 只暴露 nativePlayerLayer/softwarePiPSource，
        // display layer 在引擎内部），靠 surface 像素对齐+黑底
        // +clipped 兜，边界明示。EDR/contentsRect 只读记日志、
        // 不置值：Aether 路从未置 wantsExtendedDynamicRange
        // Content（全文件无此写），强关会伤杜比/HDR 直出，
        // contentsRect 内缩裁边无证据不做（任务明令）。
        // 值未变不写：ensurePiP 每 4 秒补调本函数，旧版无条件
        // 写 videoGravity/contentsScale，setter 若触发层重排
        // 即周期扰动（同 FS hardenSurface 口径）。
        let gravity: AVLayerVideoGravity = effectiveAspectFill
            ? .resizeAspectFill : .resizeAspect
        let layer = engine?.nativePlayerLayer
        if let layer {
            if layer.videoGravity != gravity { layer.videoGravity = gravity }
            if layer.backgroundColor.map({ UIColor(cgColor: $0) != .black })
                ?? true {
                layer.backgroundColor = UIColor.black.cgColor
            }
            if !layer.masksToBounds { layer.masksToBounds = true }
            if !layer.isOpaque { layer.isOpaque = true }
            let contentsGravity: CALayerContentsGravity = effectiveAspectFill
                ? .resizeAspectFill : .resizeAspect
            if layer.contentsGravity != contentsGravity {
                layer.contentsGravity = contentsGravity
            }
            let scale = UIScreen.main.scale
            if layer.contentsScale != scale { layer.contentsScale = scale }
        }
        logSurfaceDiag(layer: layer)
    }
    // 绿紫边诊断日志（接现有 NSLog 通道，同 [Buffer]/[HDR]）：
    // 状态串变化且距上条 >=1 秒才记，旋转动画中间尺寸不刷屏，
    // 被节流的末态由 ensurePiP 周期补调在 1 秒后补记。
    @MainActor private func logSurfaceDiag(layer: AVPlayerLayer?) {
        guard lastSurfaceSize.width > 0 || (layer?.bounds.width ?? 0) > 0
        else { return }
        let natural = layer?.player?.currentItem?.presentationSize ?? videoSize
        let route = engine.map { String(describing: $0.videoRoute) } ?? "none"
        var state = "route=\(route) native=\(layer != nil ? "yes" : "no")"
            + " gravity=\(effectiveAspectFill ? "fill" : "fit")"
            + " surface=\(diagSize(lastSurfaceSize))"
            + " natural=\(diagSize(natural))"
            + " screenScale=\(UIScreen.main.scale)"
        if let layer {
            let win = layer.convert(layer.bounds, to: nil)
            let rect = layer.contentsRect
            state += " layerBounds=\(diagSize(layer.bounds.size))"
                + " winFrame=\(String(format: "%.2f,%.2f %@", win.origin.x, win.origin.y, diagSize(win.size)))"
                + " videoGravity=\(layer.videoGravity.rawValue)"
                + " contentsGravity=\(layer.contentsGravity.rawValue)"
                + " contentsRect=\(String(format: "%.3f,%.3f,%.3f,%.3f", rect.origin.x, rect.origin.y, rect.size.width, rect.size.height))"
                + " contentsScale=\(layer.contentsScale)"
                + " edr=\(layer.wantsExtendedDynamicRangeContent ? "on" : "off")"
                + " opaque=\(layer.isOpaque ? "yes" : "no")"
                + " masks=\(layer.masksToBounds ? "yes" : "no")"
        }
        guard state != lastSurfaceDiag,
              Date().timeIntervalSince(lastSurfaceDiagAt) >= 1 else { return }
        lastSurfaceDiag = state
        lastSurfaceDiagAt = Date()
        NSLog("[SurfaceDiag] Aether %@", state)
    }
    private var autoPiPEnabled: Bool {
        UserDefaults.standard.object(forKey: "settings.autoPiP") as? Bool ?? true
    }
    // 每个 URL 一套播放状态；倍速是用户偏好，不随 URL 重置。
    @MainActor private func resetForLoad(_ target: URL) -> Int {
        loadGeneration += 1
        loadingURL = target
        readyURL = nil
        didStart = false
        didEnd = false
        didSkipOutro = false
        failed = false
        failMsg = ""
        playing = true
        wantsPlayback = true
        pipUserPaused = false
        interruptReasons = []
        resumeSnapshot = nil
        showControls = true
        showSpeed = false
        panel = nil
        scrubTime = nil
        pos = 0
        dur = 0
        scrubbing = false
        loadStart = Date()
        sawPlaying = false
        fellBack = false
        stalledSince = nil
        lastWatchPos = 0
        lastPosAdvance = Date()
        reportedVideoSize = false
        videoSize = .zero
        firstPlayingAt = nil
        blackScreenSuspect = false
        phaseBuffering = false
        lastSentSecond = -1
        pollTick = 0
        closedExplicitly = false
        pipReady = false
        subtitleMirror = nil
        subtitleMirrorSet = false
        audioMirror = nil
        audioMirrorSet = false
        scheduleHide()
        return loadGeneration
    }
    @MainActor private func invalidateLoad() {
        loadGeneration += 1
        loadingURL = nil
        readyURL = nil
    }
    @MainActor private func close() {
        invalidateLoad()
        closedExplicitly = true
        AetherPiPSession.shared.teardown()
        engine?.stop()
        onClose()
    }
    @MainActor private func togglePlay() {
        if playing {
            wantsPlayback = false; pipUserPaused = false
            resumeTask?.cancel(); resumeTask = nil; resumeSnapshot = nil
            engine?.pause(); playing = false
        } else { wantsPlayback = true; pipUserPaused = false; engine?.play(); playing = true; scheduleHide() }
    }
    // MARK: 外界干扰恢复（BUG-21）
    @MainActor private func handleInterruptionBegan(_ reason: InterruptReason, pauseNow: Bool) {
        interruptReasons.insert(reason)
        if resumeSnapshot == nil {
            resumeSnapshot = (position: pos, wasPlaying: wantsPlayback && playing)
        }
        // 来电/拔耳机真暂停；切后台/断网不强制停（PiP/后台音频不能杀）
        if pauseNow { engine?.pause(); playing = false }
    }
    // clearing 为本次清掉的一笔账（nil=小窗关闭等非中断恢复）；
    // 还有别的账/断网未清时保留快照等全清，不抢播（P1-播9）
    @MainActor private func attemptResume(clearing reason: InterruptReason? = nil) {
        if let reason { interruptReasons.remove(reason) }
        if interrupted { return }
        guard wantsPlayback, let snapshot = resumeSnapshot, snapshot.wasPlaying else {
            resumeSnapshot = nil
            return
        }
        resumeSnapshot = nil
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            // 退避：立刻/1s/2s/4s，每轮查 phase，播起来停；
            // 引擎已死/error 走 loadAttempt 真重建（同 URL 同头，位置续快照）。
            // 现铸新 URL 需宿主 resolve 回调，现行接线没有——令牌真过期重建
            // 仍失败时错误页重试/切重封装兜底，不假装能现铸（边界）。
            for delay in [0.0, 1.0, 2.0, 4.0] {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                if Task.isCancelled || !wantsPlayback { return }
                guard let engine else { return }
                if engine.playbackPhase == .playing { playing = true; return }
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                var isError = false
                if case .error = engine.playbackPhase { isError = true }
                if isError || failed {
                    failed = false
                    resumeStartAt = isLive ? 0 : snapshot.position
                    resumeURL = url
                    loadAttempt += 1
                } else {
                    if !isLive && pos < snapshot.position - 2 {
                        await engine.seek(to: snapshot.position)
                    }
                    engine.play()
                    playing = true
                }
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if Task.isCancelled { return }
                switch engine.playbackPhase {
                case .playing, .loading, .rebuffering, .stalled:
                    return
                default:
                    continue
                }
            }
            if wantsPlayback && engine?.playbackPhase != .playing {
                failed = true
                failMsg = "恢复播放失败，可重试或切重封装"
                playing = false
            }
        }
    }
    @MainActor private func switchKernel(_ k: String) {
        guard k != currentKernel else { return }
        invalidateLoad()
        closedExplicitly = true
        AetherPiPSession.shared.teardown()
        engine?.stop()
        onKernel?(k)
    }
    @MainActor private func pokeControls() {
        if showControls { scheduleHide() }
    }
    @MainActor private func scheduleHide() {
        hideTask?.cancel()
        // 自动隐藏秒数读设置 controlHide（与 Native 同 key 同默认 5，旧版写死 4 秒）
        let seconds = UserDefaults.standard.object(forKey: "controlHide") as? Int ?? 5
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(2, seconds)) * 1_000_000_000)
            // 暂停/拖动/面板/倍速浮层打开时不自动隐藏（两页同守卫）
            if !Task.isCancelled && playing && !scrubbing && panel == nil && !showSpeed {
                withAnimation(AetherTheme.Motion.base) { showControls = false }
            }
        }
    }
    // PiP 双路：软件路径用 softwarePiPSource 造 controller，native 路径用 nativePlayerLayer。
    // source/layer 换了（切集重载）就重建；canStartAutomatically 覆盖切后台自动小窗。
    @MainActor private func ensurePiP(_ engine: AetherEngine) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { pipReady = false; return }
        let session = AetherPiPSession.shared
        // 活跃小窗属于别的 engine（旧页）不能当本页 PiP 就绪直接返回：先接管停旧，
        // 再为本页 engine 重建 controller；同 engine 活跃小窗照常保留。
        if let owner = session.engine, owner !== engine { session.teardown() }
        // P1-播4：登记进度身份（teardown 旧 owner 已按旧 key 存完再覆盖）
        session.progressKey = progressKey
        session.progressIsLive = isLive
        // 小窗活跃/启动过渡期绝不换 controller：释放正在启动/活跃的那个
        // 会让小窗绑死已死 layer 冻帧（直播 reconnect 换源由 session
        // 自持监测走停旧窗→重建→重开，不在此处硬换）
        if session.isStartingOrActive { pipReady = true; return }
        session.engine = engine
        // source/layer 都没了时旧 controller 是死的，不显 PiP 入口（不加假按钮）
        pipReady = session.rebuildControllerIfNeeded()
        applyGravity()  // nativePlayerLayer 可能 load 后才出现，轮询 ensurePiP 时补设
    }
    private func fmt(_ s: Double) -> String {
        let t = Int(s.isFinite ? max(s, 0) : 0)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

// 跨内核接管：Native/重封装新页开播前停 Aether 旧小窗，防两内核双播。
// 调用方在主线程（播放页 onAppear/load）同步停；非主线程转主队列异步停。
public func stopAetherPiPSession() {
    if Thread.isMainThread {
        MainActor.assumeIsolated { AetherPiPSession.shared.teardown() }
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated { AetherPiPSession.shared.teardown() } }
    }
}

@MainActor public func makeAetherTrialView(url: URL, headers: [String: String], onClose: @escaping () -> Void = {}, onFullscreen: @escaping () -> Void = {},
                                title: String = "", episodeNames: [String] = [], currentEpisode: Int = 0,
                                onSelectEpisode: ((Int) -> Void)? = nil, variantLabels: [String] = [],
                                currentVariant: Int = 0, onSelectVariant: ((Int) -> Void)? = nil,
                                onNext: (() -> Void)? = nil, isLive: Bool = false, currentKernel: String = "aether",
                                danmakuOn: Bool = true, danmakuCount: Int = 0, onToggleDanmaku: ((Bool) -> Void)? = nil,
                                onOpenDanmakuPanel: (() -> Void)? = nil,
                                externalSubtitles: [AetherExternalSubtitle] = [],
                                onKernel: ((String) -> Void)? = nil, onAutoFailure: (() -> Void)? = nil, autoBlackScreenSwitch: Bool = false, onRateChange: ((Double) -> Void)? = nil, onTime: ((Double) -> Void)? = nil, onPlayingChange: ((Bool) -> Void)? = nil, onVideoSize: ((CGSize) -> Void)? = nil, startAt: Double = 0,
                                onMarkIntro: ((Double) -> Void)? = nil, onMarkOutro: ((Double) -> Void)? = nil, onResetSkip: (() -> Void)? = nil, skipOutro: Double = 0,
                                progressKey: String = "") -> AnyView {
    var v = AetherTrialView(url: url, headers: headers)
    v.onClose = onClose
    v.onFullscreen = onFullscreen
    v.title = title
    v.episodeNames = episodeNames
    v.currentEpisode = currentEpisode
    v.onSelectEpisode = onSelectEpisode
    v.variantLabels = variantLabels
    v.currentVariant = currentVariant
    v.onSelectVariant = onSelectVariant
    v.onNext = onNext
    v.isLive = isLive
    v.currentKernel = currentKernel
    v.danmakuOn = danmakuOn
    v.danmakuCount = danmakuCount
    v.onToggleDanmaku = onToggleDanmaku
    v.onOpenDanmakuPanel = onOpenDanmakuPanel
    v.externalSubtitles = externalSubtitles
    v.onKernel = onKernel
    v.onAutoFailure = onAutoFailure
    v.autoBlackScreenSwitch = autoBlackScreenSwitch
    v.onRateChange = onRateChange
    v.onTime = onTime
    v.onPlayingChange = onPlayingChange
    v.onVideoSize = onVideoSize
    v.startAt = startAt
    v.onMarkIntro = onMarkIntro
    v.onMarkOutro = onMarkOutro
    v.onResetSkip = onResetSkip
    v.skipOutro = skipOutro
    v.progressKey = progressKey
    return AnyView(v)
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
