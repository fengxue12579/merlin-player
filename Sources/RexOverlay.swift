import SwiftUI
import AVKit
import AVFoundation
import UIKit

// 1.1.27 单源收口：本文件是三内核唯一播放控制层。project.yml 把
// 同一文件编入 MerlinPlayer/AetherKit/FSKit 三 target；Aether/FS
// 自家 controlsOverlay/controlsLayer/topBar/bottomBar 已删，禁止
// 复刻第二套 UI（negative-gate G56 旧符号清零断言）。
// 状态经 RexChromeState 注入，动作经闭包回各内核，UI 只此一份。
enum RexChromeTheme {
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)
    static let accentSoft = Color(red: 0.45, green: 0.35, blue: 0.95).opacity(0.12)
    static let live = Color(red: 1, green: 0.23, blue: 0.19)
    enum Radius { static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 20 }
    enum Motion {
        static let base = Animation.spring(response: 0.34, dampingFraction: 0.86)
    }
}
struct RexPressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(RexChromeTheme.Motion.base, value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
    }
}
/// 三内核共用控制层状态：宿主/内核把播放状态同步进来，动作闭包
/// 回内核执行。rate/aspectFill 写入即回调，UI 不直连任一引擎。
final class RexChromeState: ObservableObject {
    @Published var currentTime = 0
    @Published var totalTime = 0
    @Published var isPaused = true
    @Published var naturalSize = CGSize.zero
    @Published var videoBitrate: Double = 0
    @Published var seekableEnd: Double = 0
    // 重封装 EVENT 未产完（原生路 duration indefinite 且非直播）：
    // 总长未知时 totalTime 只是已产出兜底，进度条允许拖出右缘
    // 外推越已产出；Aether/FS 不传恒 false，规矩 VOD 仍钳总长。
    @Published var canSeekBeyondProduced = false
    @Published var hasItem = false
    @Published var pipSupported = false
    @Published var sawFirstFrame = false
    @Published var rate: Float = 1 { didSet { if rate != oldValue { onRate?(rate) } } }
    @Published var aspectFill = false { didSet { if aspectFill != oldValue { onAspectFill?(aspectFill) } } }
    var onPlay: (() -> Void)? = nil
    var onPause: (() -> Void)? = nil
    var onSeek: ((Double) -> Void)? = nil
    var onRate: ((Float) -> Void)? = nil
    var onAspectFill: ((Bool) -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onPiP: (() -> Void)? = nil
    func play() { onPlay?() }
    func pause() { onPause?() }
    func seek(time: Double) { onSeek?(time) }
    func retryPlayback() { onRetry?() }
    func startPictureInPicture() { onPiP?() }
    /// 内核同步状态时用：绕过 rate/aspectFill 回调防回环。
    func sync(currentTime: Int, totalTime: Int, isPaused: Bool,
              naturalSize: CGSize, rate: Float, aspectFill: Bool,
              videoBitrate: Double = 0, seekableEnd: Double = 0,
              hasItem: Bool = true, pipSupported: Bool = false,
              sawFirstFrame: Bool = false,
              canSeekBeyondProduced: Bool = false) {
        if self.currentTime != currentTime { self.currentTime = currentTime }
        if self.totalTime != totalTime { self.totalTime = totalTime }
        if self.isPaused != isPaused { self.isPaused = isPaused }
        if self.naturalSize != naturalSize { self.naturalSize = naturalSize }
        if self.videoBitrate != videoBitrate { self.videoBitrate = videoBitrate }
        if self.seekableEnd != seekableEnd { self.seekableEnd = seekableEnd }
        if self.canSeekBeyondProduced != canSeekBeyondProduced {
            self.canSeekBeyondProduced = canSeekBeyondProduced
        }
        if self.hasItem != hasItem { self.hasItem = hasItem }
        if self.pipSupported != pipSupported { self.pipSupported = pipSupported }
        let ff = sawFirstFrame || naturalSize.width > 0
        if self.sawFirstFrame != ff { self.sawFirstFrame = ff }
        if self.rate != rate { let cb = onRate; onRate = nil; self.rate = rate; onRate = cb }
        if self.aspectFill != aspectFill { let cb = onAspectFill; onAspectFill = nil; self.aspectFill = aspectFill; onAspectFill = cb }
    }
}
struct RexOverlay: View {
    @ObservedObject var coordinator: RexChromeState
    let title: String
    @Binding var kernel: String
    var onClose: () -> Void
    var onFullscreen: () -> Void
    var onRotate: () -> Void = {}
    var onInteract: () -> Void = {}
    // 面板入口：episodes / variants / danmaku / tracks / info / kernel / skip
    var onPanel: (String) -> Void = { _ in }
    var hasEpisodes = false
    var hasVariants = false
    var variantLabel = "线路"
    // 真机：底栏钮显「代理」看不懂，显示层统一改「线路」
    // （底层 variantLabel 原样，宿主按 label 匹配/排序不受影响）
    private var displayVariantLabel: String {
        var s = variantLabel.replacingOccurrences(of: "代理", with: "线路")
        while s.contains("线路线路") {
            s = s.replacingOccurrences(of: "线路线路", with: "线路")
        }
        return s.isEmpty ? "线路" : s
    }
    var onNext: (() -> Void)? = nil
    // isLive 宿主判定传入（LiveClassifier 显式/type + StreamProbe
    // 清单实探）。本层再按流形态兜底无自报直播（监工 FAIL：只认
    // isLive 时裸 m3u8/.flv 直播漏判，倍速/选集/进度全显）：
    // rtmp/rtsp 恒直播；.flv/.m3u8 形态先按直播呈现，总时长实锤
    // >0 即点播纠回（.flv 点播纠回含宿主按形态误报直播的情形；
    // 宿主实锤直播的 m3u8 DVR 窗口时长不纠回）。集数不参与。
    // 纯时长未知不推直播（无形态证据时 totalTime=0 不锁，旧时长
    // 兜底误锁点播已删勿恢复）——形态+已出画面/位置推进才成立，
    // 点播 m3u8 元数据到手（totalTime>0）即翻回并恢复倍速/填充。
    var isLive = false
    var streamURL: String? = nil // 宿主可选透传；缺省读 coordinator 当前 item 的 asset URL
    private var streamForm: (definite: Bool, flv: Bool, ambiguous: Bool) {
        let raw = streamURL
            ?? ""
        let lower = raw.lowercased()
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
        let vodEvidence = coordinator.totalTime > 0
        if form.flv && vodEvidence { return false }
        if isLive { return true }
        return form.ambiguous && !vodEvidence
            && (coordinator.currentTime > 0 || coordinator.naturalSize.width > 0)
    }
    // 直播锁存的点播偏好：锁定时存、翻回点播时恢复（不写 UD）。
    // 旧版只锁不恢复，探针误翻一次直播即把本页倍速/填充清掉。
    @State private var rateBeforeLive: Float? = nil
    @State private var aspectFillBeforeLive: Bool? = nil
    // 倍速浮层开合上报宿主：自动隐藏守卫纳入 showSpeed，浮层开时不关控制层
    var onSpeedChange: (Bool) -> Void = { _ in }
    @State private var showSpeed = false
    @State private var openPanelKind: String? = nil
    // 拖动进度条时只更新本地预览值，松手才 seek 一次。
    @State private var scrubTime: Double? = nil
    @AppStorage("chrome.showCast") private var showCastBtn = true
    @AppStorage("chrome.showDanmaku") private var showDanmakuBtn = true
    @AppStorage("chrome.showPiP") private var showPiPBtn = true
    @AppStorage("chrome.showTracks") private var showTracksBtn = true
    // 靠齐3 底栏按钮可配（Extras DeepSettingsView 同 key，默认开）：
    // 关=底栏真移除该钮，功能保留在更多面板（宿主 Views2 面板）。
    @AppStorage("chrome.showQuality") private var showQualityBtn = true
    @AppStorage("chrome.showEpisodes") private var showEpisodesBtn = true
    @AppStorage("chrome.showSpeed") private var showSpeedBtn = true
    @AppStorage("chrome.showNext") private var showNextBtn = true
    @AppStorage("chrome.showFullscreen") private var showFullscreenBtn = true
    // 补-08 长按倍速（Extras 深层设置同 key，默认开 2x）
    @AppStorage("gesture.longPress") private var gestureLongPress = true
    @AppStorage("gesture.longPressRate") private var gestureLongPressRate = 2.0
    @State private var longPressRestoreRate: Float? = nil
    @State private var externalPanelOpen = false
    // 宿主弹幕面板开:控制层整撤,底栏右钮不被面板压住截断
    // (2026-12-22真机底栏裁切);只认danmaku来源,内核面板
    // 本就chromeVisible=false不重复门控
    @State private var danmakuPanelOpen = false
    // 补-17 等待阶段拆分：当前段 + 本段起点，段切换 NSLog elapsed
    @State private var waitStage = ""
    @State private var waitStageSince = Date()
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("danmakuOn") private var danmakuOnStored = true
    var danmakuOnOverride: Bool? = nil
    // 常驻挂载：控制层隐藏时只撤顶/底/中央钮，等待层同一份不换套
    // （旧版控制层显=本层等待卡、隐藏=宿主另一套等待文案，来回切）
    var chromeVisible = true
    // 选集集数宿主可选透传（真机：选集面板标题截断看不出集数，
    // 底栏钮先显 当前/总集数）；0/-1=未知只显「选集」，旧调用点不传不破
    var episodeCount = 0
    var currentEpisode = -1
    private var episodesButtonLabel: String {
        guard episodeCount > 0 else { return "选集" }
        return currentEpisode >= 0
            ? "选集 \(currentEpisode + 1)/\(episodeCount)"
            : "选集 · 共\(episodeCount)集"
    }
    private var danmakuOn: Bool { danmakuOnOverride ?? danmakuOnStored }
    @AppStorage("settings.autoSkip") private var autoSkip = true
    @AppStorage("settings.nextEpisodePreload") private var preloadNext = true
    // 跳过针：标记按剧存 UserDefaults（与宿主同 key），无标记不画针不弹钮
    // 黑屏/loading（片C）：Native 路此前无任何加载层，起播/直播
    // 解析后黑屏无阶段文案。信号只用 coordinator 已有三项：
    // naturalSize=0 未出画面、currentTime 整秒推进、isPaused 意图。
    @State private var loadStartAt = Date()
    @State private var lastPosSecond = 0
    @State private var lastAdvanceAt = Date()
    @State private var dismissedIntro = false
    @State private var dismissedOutro = false
    @State private var sawPastIntro = false
    private var showKey: String {
        title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
    }
    private var skipIntroMark: Double {
        Double(UserDefaults.standard.integer(forKey: "skipIntro." + showKey))
    }
    private var skipOutroMark: Double {
        Double(UserDefaults.standard.integer(forKey: "skipOutro." + showKey))
    }
    // 针位校验：时长已知、标记在片内且留 30 秒余量、片头针在片尾针之前
    private func validNeedles(total: Double) -> (intro: Double?, outroStart: Double?) {
        guard total > 60, !effectiveLive else { return (nil, nil) }
        let intro = (skipIntroMark > 0 && skipIntroMark < total - 30) ? skipIntroMark : nil
        let outro = (skipOutroMark > 0 && skipOutroMark < total - 30) ? total - skipOutroMark : nil
        if let intro, let outro, intro >= outro { return (intro, nil) }
        return (intro, outro)
    }

    // 补-17 当前等待段（真实信号分段，不按秒数假分）：无 item=
    // 解析，item 在但时长/位置皆 0=连接，已有时长或位置推进仍无
    // 画面=首帧，已出画面进度冻结=缓冲。非等待/暂停返回空。
    private var currentWaitStage: String {
        let noFrame = !coordinator.sawFirstFrame && coordinator.naturalSize.width <= 0
        let frozen = Date().timeIntervalSince(lastAdvanceAt)
        let atEnd = !effectiveLive && coordinator.totalTime > 0
            && Double(coordinator.currentTime) >= Double(coordinator.totalTime) - 2
        if coordinator.isPaused { return "" }
        if !noFrame && frozen >= 5 && scrubTime == nil && !atEnd { return "缓冲" }
        guard noFrame else { return "" }
        if !coordinator.hasItem { return "解析" }
        if coordinator.totalTime <= 0 && coordinator.currentTime <= 0 { return "连接" }
        return "首帧"
    }
    private func noteWaitStage(_ stage: String) {
        guard stage != waitStage else { return }
        if !waitStage.isEmpty {
            NSLog("[WaitStage] AV %@ elapsed=%.1fs -> %@", waitStage,
                  Date().timeIntervalSince(waitStageSince),
                  stage.isEmpty ? "done" : stage)
        }
        waitStage = stage
        waitStageSince = Date()
        if !stage.isEmpty { NSLog("[WaitStage] AV %@ start", stage) }
    }
    // 补-08 长按临时倍速：存原倍速只改 coordinator.rate（不写 UD），
    // 松手/直播成立/视图消失恢复；直播不生效。
    private func beginLongPressRate() {
        guard gestureLongPress, !effectiveLive, longPressRestoreRate == nil,
              !showSpeed, !externalPanelOpen else { return }
        longPressRestoreRate = coordinator.rate
        coordinator.rate = Float(gestureLongPressRate)
        onInteract()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    private func endLongPressRate() {
        guard let restore = longPressRestoreRate else { return }
        longPressRestoreRate = nil
        coordinator.rate = effectiveLive ? 1 : restore
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if chromeVisible && !danmakuPanelOpen {
            VStack(spacing: 0) {
                topBar
                // Spacer 不吃点按：中部空白落回画面层手势，不挡单击显隐/双击暂停
                Spacer().allowsHitTesting(false)
                // 缓冲/未首帧等待卡居中时撤中央钮留槽（录屏实锤：
                // 暂停钮压住等待卡、文案被遮）；底栏播放键仍可暂停。
                // TimelineView 秒 tick 让冻结满 5 秒的 stall 态也能
                // 当帧撤钮（冻结期无 published 变化驱动重绘）
                TimelineView(.periodic(from: loadStartAt, by: 1)) { ctx in
                    let noFrame = !coordinator.sawFirstFrame && coordinator.naturalSize.width <= 0
                    let frozen = ctx.date.timeIntervalSince(lastAdvanceAt)
                    let waitCard = coordinator.isPaused == false
                        && (noFrame || frozen >= 5)
                    // 真机：中央暂停钮常驻遮画面。只暂停时显播放钮；
                    // 播放中整排撤下（留槽不跳位），缓冲时等待卡占中央
                    let showCenter = coordinator.isPaused && !waitCard
                    centerControls
                        .opacity(showCenter ? 1 : 0)
                        .disabled(!showCenter)
                        .accessibilityHidden(!showCenter)
                        .animation(.easeOut(duration: 0.18), value: showCenter)
                }
                Spacer().allowsHitTesting(false)
                skipFloatingButton
                if !effectiveLive { progressBar } else { Color.clear.frame(height: 44) }
                bottomBar
            }
            .background(
                LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.45)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            )
            }
            loadingLayer
            // 补-08 AV 长按探针：本层仅控制层显时挂载、画面手势在宿主
            // Views2 表面层（不在本文件），故用窗口级 UILongPress 探针
            // （不吃触摸、与单击/双击/横滑同时识别，见文件尾探针注释）。
            RexLongPressRateProbe(
                enabled: chromeVisible && gestureLongPress && !effectiveLive && !showSpeed && !externalPanelOpen,
                onBegin: { beginLongPressRate() },
                onEnd: { endLongPressRate() })
                .frame(width: 1, height: 1).allowsHitTesting(false)
            if longPressRestoreRate != nil {
                Text("\(String(format: "%.2gx", gestureLongPressRate)) 长按倍速")
                    .font(.headline.monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, topInset + 64)
                    .allowsHitTesting(false)
            }
            if chromeVisible && showSpeed && !effectiveLive {
                // 点外关闭层避开顶栏区：浮层开着时叉仍可点（旧版全屏层先吃掉叉的点按）
                VStack(spacing: 0) {
                    Color.clear.frame(height: topInset + 64).allowsHitTesting(false)
                    Color.black.opacity(0.001)
                        .onTapGesture { setSpeed(false) }
                }
                .ignoresSafeArea()
                speedPopover
                    .padding(.trailing, 16)
                    .padding(.bottom, 96)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(RexChromeTheme.Motion.base, value: showSpeed)
        // 真机：控制层消失慢。显隐只走 0.18s 淡入淡出，不等弹簧滑出；
        // 自动隐藏的秒数由宿主 scheduleHide 定（不在本文件）
        .animation(.easeOut(duration: 0.18), value: chromeVisible)
        // 锁钮跟 chromeVisible：本层统一发控制层显隐信号，宿主
        // PlayerLockOverlay 据此撤/显锁钮（已锁定时解锁钮例外在宿主）。
        // 字面通知名不引宿主符号，三 target 同一份可编；宿主同值
        // 重发无害。消失不发 false，防切内核旧层盖掉新层状态。
        .onChange(of: chromeVisible) { visible in
            NotificationCenter.default.post(
                name: Notification.Name("MerlinPlayerControlsVisible"),
                object: nil, userInfo: ["visible": visible])
        }
        .onChange(of: showSpeed) { onSpeedChange($0) }
        .onChange(of: effectiveLive) { live in
            if live { endLongPressRate(); lockForLive() } else { unlockFromLive() }
        }
        .onChange(of: currentWaitStage) { noteWaitStage($0) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MerlinPlayerPanelOpen"))) { note in
            // 宿主面板（更多/选集/弹幕等）开时禁长按，防面板上长按改速
            guard let open = note.userInfo?["open"] as? Bool else { return }
            externalPanelOpen = open
            if let source = note.userInfo?["source"] as? String,
               source.hasPrefix("danmaku") { danmakuPanelOpen = open }
            if open { endLongPressRate() }
        }
        .onDisappear { endLongPressRate(); noteWaitStage("") }
        .onAppear {
            NotificationCenter.default.post(
                name: Notification.Name("MerlinPlayerControlsVisible"),
                object: nil, userInfo: ["visible": chromeVisible])
            // 初始即直播（宿主进页已判直播）onChange 不触发，旧版
            // 保存的 2x/填充全程作用在直播流上、只藏按钮。进页补锁。
            if effectiveLive { lockForLive() }
        }
        .onChange(of: coordinator.currentTime) { t in
            if skipIntroMark > 0, Double(t) >= skipIntroMark { sawPastIntro = true }
            if abs(t - lastPosSecond) >= 1 {
                lastPosSecond = t
                lastAdvanceAt = Date()
            }
        }
        .onChange(of: coordinator.isPaused) { paused in
            // 恢复播放重新给宽限：暂停时长不算缓冲/黑屏等待
            if paused == false {
                lastAdvanceAt = Date()
                if coordinator.naturalSize.width <= 0 { loadStartAt = Date() }
            }
        }
    }

    // 等待小卡（真机：等待卡与连接/出口卡两张叠、已等待计时上屏）：
    // 合并成一张小卡——像素条+阶段文案（无秒数计时），疑似黑屏/
    // 缓冲冻结/久等时重试·切内核·返回三钮进同一张卡，不再另起
    // 一张胶囊卡叠在下面。阶段秒数只进 NSLog（noteWaitStage），
    // 不上屏。信号口径不变：未出画面=解析/连接/首帧，已出画面
    // 进度冻结≥5 秒=缓冲，进度走>5 秒仍无尺寸=疑似黑屏只诊断。
    // 边界：进度照走但画面冻黑，本层无渲染帧信号、抓不到。
    private var loadingLayer: some View {
        TimelineView(.periodic(from: loadStartAt, by: 1)) { ctx in
            let noFrame = !coordinator.sawFirstFrame && coordinator.naturalSize.width <= 0
            let elapsed = Int(ctx.date.timeIntervalSince(loadStartAt))
            let frozen = Int(ctx.date.timeIntervalSince(lastAdvanceAt))
            let atEnd = effectiveLive == false && coordinator.totalTime > 0
                && Double(coordinator.currentTime) >= Double(coordinator.totalTime) - 2
            let stalled = noFrame == false && frozen >= 5 && scrubTime == nil && atEnd == false
            let suspect = noFrame && coordinator.currentTime > 5
            if coordinator.isPaused == false && (noFrame || stalled) {
                VStack(spacing: 8) {
                    PixelWaitBar()
                    if suspect {
                        Text("疑似黑屏：进度在走但无画面，可切内核或关闭")
                            .font(.footnote).foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    } else {
                        WaitStageText(stage: currentWaitStage, since: waitStageSince)
                    }
                    // 出口钮进同一张卡：久等/疑似黑屏/缓冲冻结才出，
                    // 正常连接不摆一排钮吓人
                    if suspect || stalled || elapsed > 8 {
                        HStack(spacing: 16) {
                            Button("重试") {
                                onInteract()
                                loadStartAt = Date(); lastAdvanceAt = Date()
                                coordinator.retryPlayback()
                            }
                            if kernel != "fsplayer" {
                                Button("切 FSPlayer") { onInteract(); kernel = "fsplayer" }
                            }
                            Button("返回") { onClose() }
                        }
                        .font(.subheadline.bold()).foregroundStyle(.white)
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
                .frame(maxWidth: 300)
                .background(.regularMaterial,
                            in: RoundedRectangle(cornerRadius: RexChromeTheme.Radius.l))
                .overlay(RoundedRectangle(cornerRadius: RexChromeTheme.Radius.l)
                    .stroke(.white.opacity(0.12), lineWidth: 0.5))
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
            // 纯时间推进的段切换（冻结满 5 秒进缓冲）无 published
            // 变化驱动根 onChange，借 TimelineView 秒 tick 记段
            Color.clear.frame(width: 0, height: 0)
                .onChange(of: ctx.date) { _ in noteWaitStage(currentWaitStage) }
        }
    }

    // 顶栏一行：叉44+标题+LIVE+弹44+更多44，与 Aether 页同位同序。
    // 信息胶囊/时钟仅宽≥700 显示，旋转/字幕音轨/信息/PiP 收进更多菜单。
    private var topBar: some View {
        GeometryReader { geo in
            HStack(spacing: 10) {
                glassButton("xmark") { onClose() }
                    .accessibilityLabel("关闭")
                Text(title).font(.headline).foregroundStyle(.white)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                Text("LIVE").font(.caption.bold()).foregroundStyle(.white).lineLimit(1)
                    .frame(width: effectiveLive ? 44 : 0, height: 22)
                    .background(RexChromeTheme.live, in: Capsule())
                    .opacity(effectiveLive ? 1 : 0)
                    .accessibilityHidden(effectiveLive == false)
                if true { // 窄屏也保留档位胶囊+时钟（定版），槽位常驻不跳位
                    Text(infoText ?? " ").font(.caption2.monospacedDigit()).lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(.ultraThinMaterial, in: Capsule())
                        .foregroundStyle(.white)
                        .opacity(infoText != nil ? 1 : 0)
                    // 窄屏收时钟：顶栏钮多挤标题（横屏竖排拥挤同族），宽屏照显
                    Text(clockText).font(.subheadline.monospacedDigit())
                        .foregroundStyle(.white).lineLimit(1)
                        .frame(width: geo.size.width >= 900 ? 48 : 0)
                        .opacity(geo.size.width >= 900 ? 1 : 0)
                }
                if geo.size.width >= 900 {
                    // Rex 顶右图标排（退修1）：高频项从更多菜单提升，窄屏收回更多不挤标题
                    Text(statusText).font(.caption2.monospacedDigit()).lineLimit(1)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(.ultraThinMaterial, in: Capsule()).foregroundStyle(.white)
                    if showTracksBtn { glassButton("captions.bubble") { onInteract(); onPanel("tracks") }
                        .accessibilityLabel("字幕音轨") }
                    if showFullscreenBtn { glassButton("arrow.up.left.and.arrow.down.right") { onInteract(); onFullscreen() }
                        .accessibilityLabel("全屏旋转") }
                    if showPiPBtn { glassButton("pip.enter") { onInteract(); coordinator.startPictureInPicture() }
                        .opacity(coordinator.pipSupported ? 1 : 0.35)
                        .disabled(coordinator.pipSupported == false)
                        .accessibilityLabel("画中画") }
                }
                if showCastBtn { KernelAirPlayButton().frame(width: 44, height: 44).accessibilityLabel("AirPlay 投屏") }
                Button { onInteract(); onPanel("danmaku") } label: {
                    // 真机：紫色大圆突兀。去填色，与顶栏同套 38 小毛玻璃圆，
                    // 开只 accent 字+描边（44 热区不变）
                    Text("弹").font(.subheadline.bold())
                        .foregroundStyle(danmakuOn ? RexChromeTheme.accent : .white)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(danmakuOn ? RexChromeTheme.accent : .white.opacity(0.25),
                                                 lineWidth: danmakuOn ? 1 : 0.5))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RexPressableButtonStyle())
                .accessibilityLabel("弹幕")
                .accessibilityAddTraits(danmakuOn ? .isSelected : [])
                .frame(width: showDanmakuBtn ? 44 : 0, height: 44).clipped().opacity(showDanmakuBtn ? 1 : 0).disabled(!showDanmakuBtn).accessibilityHidden(!showDanmakuBtn)
                // 更多菜单转毛玻璃面板（扩围退修）：系统 Menu 浅色白卡
                // 无法 regularMaterial，与播放面板割裂；改走宿主
                // panelView("more") 深色 regularMaterial，三内核同口径
                Button { onInteract(); onPanel("more") } label: {
                    Image(systemName: "ellipsis").font(.subheadline.bold()).foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RexPressableButtonStyle())
                .accessibilityLabel("更多")
            }
        }
        .frame(height: 44)
        // 横向安全区与 Aether 页同公式 max(12, safeArea+4)，横屏刘海侧不贴边
        .padding(.leading, max(12, windowSafeArea.left + 4))
        .padding(.trailing, max(12, windowSafeArea.right + 4))
        .padding(.top, topInset)
        .transition(.opacity)
    }

    private var centerControls: some View {
        HStack(spacing: 36) {
            glassButton("gobackward") {
                    onInteract()
                    coordinator.seek(time: Double(max(0, coordinator.currentTime - seekSeconds)))
                }
                .opacity(showShortcuts && effectiveLive == false ? 1 : 0)
                .disabled(showShortcuts == false || effectiveLive)
                .accessibilityHidden(showShortcuts == false || effectiveLive)
            Button {
                onInteract()
                if coordinator.isPaused { coordinator.play() }
                else { coordinator.pause() }
            } label: {
                Image(systemName: coordinator.isPaused ? "play.fill" : "pause.fill")
                    .font(.title2).foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(coordinator.isPaused ? "播放" : "暂停")
            .buttonStyle(RexPressableButtonStyle())
            glassButton("goforward") {
                    onInteract()
                    coordinator.seek(time: Double(coordinator.currentTime + seekSeconds))
                }
                .opacity(showShortcuts && effectiveLive == false ? 1 : 0)
                .disabled(showShortcuts == false || effectiveLive)
                .accessibilityHidden(showShortcuts == false || effectiveLive)
        }
        .transition(.opacity)
    }

    // Rex 跳过浮钮：片头/片尾区间内右下毛玻璃胶囊+独立圆叉。
    // 自动跳开时起播已跳过不弹；手动拖回区间（sawPastIntro）才弹，不与自动打架。
    @ViewBuilder private var skipFloatingButton: some View {
        let total = Double(coordinator.totalTime)
        let cur = Double(coordinator.currentTime)
        let needles = validNeedles(total: total)
        let inIntro = needles.intro.map { cur < $0 } ?? false
        let inOutro = needles.outroStart.map { cur >= $0 } ?? false
        if inIntro, !dismissedIntro, !autoSkip || sawPastIntro, let target = needles.intro {
            skipCapsule("跳过片头", dismiss: { dismissedIntro = true }) {
                onInteract(); coordinator.seek(time: target)
            }
        } else if inOutro, !dismissedOutro, !autoSkip {
            skipCapsule("跳过片尾", dismiss: { dismissedOutro = true }) {
                onInteract()
                if let onNext { onNext() } else { coordinator.seek(time: total) }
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
            .buttonStyle(RexPressableButtonStyle())
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(RexPressableButtonStyle())
            .accessibilityLabel("本集不再提示")
        }
        .padding(.horizontal, 16).padding(.bottom, 4)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
    // Rex 底右文字钮：粗体白字无胶囊底（真机：灰胶囊钮非 Rex 式），
    // 选中 accent 字色，禁用变暗不移位；毛玻璃在整条底栏薄栏上
    private func textButton(_ label: String, width: CGFloat, selected: Bool = false,
                            enabled: Bool = true) -> some View {
        Text(label).font(.headline.bold())
            .foregroundStyle(selected ? RexChromeTheme.accent : .white)
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: width, height: 44)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
    }

    // 进度条：44 热区，拖动气泡定宽 140 跟随圆点并按实测宽钳制不出界，松手才 seek
    private var progressBar: some View {
        HStack(spacing: 10) {
            Text(fmt(Int(scrubTime ?? Double(coordinator.currentTime))))
                .font(.caption.monospacedDigit()).foregroundStyle(.white)
                .lineLimit(1).frame(width: 56, alignment: .trailing)
            GeometryReader { geo in
                // 总时长未知（demuxer 也没探到）不许拉满冒充播完：比例 0、
                // 右侧显 --:-- 明说拿不到；已知时按真实总时长算比例
                let knownTotal = Double(coordinator.totalTime)
                // 总时长未知（重封装 EVENT 清单/demuxer duration=0）
                // 时以已产出可 seek 末端作分母：旧版 frac 恒 0、
                // 右侧 --:--、拖动守卫挡死，看着像没进度条。注意此
                // 时 knownTotal 本身就是已产出兜底（宿主同步
                // max(duration, produced)），与 seekableEnd 同量级，
                // 不是真总长——分母仍用已产出不冒充总长，拖越靠
                // scrubCap 外推表达（见下），不靠改分母。
                let displayTotal = max(knownTotal, coordinator.seekableEnd)
                let total = max(1, displayTotal)
                // 拖动上限：真总长明显领先已产出时上限=真总长，条内
                // 即可拖越已产出；总长未知且未产完时上限=已产出+600，
                // 拖出右缘按同比例外推，松手 seek 挂 pending 等产出
                // 追上。旧版上限=total≈已产出，拖越永远钳死在边缘、
                // pending 不可达。规矩 VOD/已产完上限=total 不外推。
                let scrubCap = knownTotal > coordinator.seekableEnd + 2
                    ? knownTotal
                    : (coordinator.canSeekBeyondProduced ? total + 600 : total)
                let frac = displayTotal > 0
                    ? min(1, max(0, (scrubTime ?? Double(coordinator.currentTime)) / total))
                    : 0
                let knobX = min(max(geo.size.width * frac, 6), max(6, geo.size.width - 6))
                let needles = validNeedles(total: knownTotal)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.35)).frame(height: 3)
                    Capsule().fill(.white).frame(width: geo.size.width * frac, height: 3)
                    // 跳过针：片头结束/片尾开始小竖针，高出进度线，无标记不画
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
                        onInteract()
                        guard displayTotal > 0 else { return }
                        // 预览落点=松手 seek 目标（含拖越已产出段）：
                        // 气泡显真实目标，松手挂 pending 等产出追上，
                        // 不预览已产出边缘冒充落点。
                        scrubTime = min(scrubCap, max(0, Double(v.location.x / max(geo.size.width, 1)) * total))
                    }
                    .onEnded { _ in
                        if let target = scrubTime {
                            coordinator.seek(time: target)
                            scrubTime = nil
                        }
                    })
                .overlay(alignment: .topLeading) {
                    if let s = scrubTime {
                        Text("\(fmt(Int(s))) / \(displayTotal > 0 ? fmt(Int(displayTotal)) : "--:--")")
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
            Text(max(Double(coordinator.totalTime), coordinator.seekableEnd) > 0
                 ? fmt(Int(max(Double(coordinator.totalTime), coordinator.seekableEnd))) : "--:--")
                .font(.caption.monospacedDigit()).foregroundStyle(.white)
                .lineLimit(1).frame(width: 56, alignment: .leading)
        }
        .padding(.leading, max(16, windowSafeArea.left + 4))
        .padding(.trailing, max(16, windowSafeArea.right + 4))
        .transition(.opacity)
    }

    // 底栏照 Rex（用户拍板）：左播放/暂停+下一集图标，右 4K/选集/倍速文字钮；
    // 内核/适应/跳过/全屏/投屏归顶栏图标排与更多面板，功能不丢。
    // 槽位定宽常驻：直播/无数据禁用变暗不移位，三内核同位。
    private var bottomBar: some View {
        HStack(spacing: 6) {
            Button {
                onInteract()
                if coordinator.isPaused { coordinator.play() } else { coordinator.pause() }
            } label: {
                Image(systemName: coordinator.isPaused ? "play.fill" : "pause.fill")
                    .font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            }
            .buttonStyle(RexPressableButtonStyle())
            .accessibilityLabel(coordinator.isPaused ? "播放" : "暂停")
            if showNextBtn { Button { onInteract(); onNext?() } label: {
                Image(systemName: "forward.end.fill").font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .opacity(effectiveLive ? 0 : (onNext != nil ? 1 : 0.35)) // 直播不显下一集，留槽不移位
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            }
            .buttonStyle(RexPressableButtonStyle())
            .disabled(onNext == nil || effectiveLive)
            .accessibilityLabel("下一集")
            .accessibilityHidden(effectiveLive) // 与选集/倍速同口径，VO 不停在隐形钮
            }
            Spacer(minLength: 8)
            // 无真档位整钮不显（用户真机:灰钮点不动像假的）；
            // hasVariants 只认标签>1 且有切换回调（各内核传参守卫）
            if showQualityBtn && hasVariants { Button { onInteract(); openPanelKind = openPanelKind == "variants" ? nil : "variants"; onPanel("variants") } label: {
                textButton(displayVariantLabel, width: 76, selected: openPanelKind == "variants", enabled: true)
            }
            .buttonStyle(RexPressableButtonStyle())
            }
            if showEpisodesBtn { Button { guard !effectiveLive else { return }; onInteract(); openPanelKind = openPanelKind == "episodes" ? nil : "episodes"; onPanel("episodes") } label: {
                textButton(episodesButtonLabel, width: episodeCount > 0 ? 108 : 52, selected: openPanelKind == "episodes", enabled: hasEpisodes && !effectiveLive)
            }
            .buttonStyle(RexPressableButtonStyle())
            .disabled(hasEpisodes == false || effectiveLive)
            .opacity(effectiveLive ? 0 : 1) // 直播底栏不显选集（新视频实锤），留槽不移位
            .accessibilityHidden(effectiveLive)
            }
            if showSpeedBtn { Button { onInteract(); setSpeed(!showSpeed) } label: {
                textButton(coordinator.rate == 1 ? "倍速" : String(format: "%.2gx", coordinator.rate),
                           width: 60, selected: showSpeed || coordinator.rate != 1, enabled: !effectiveLive)
            }
            .buttonStyle(RexPressableButtonStyle())
            .disabled(effectiveLive)
            .opacity(effectiveLive ? 0 : 1) // 直播不显倍速死钮，留槽不移位（监工04:19）
            .accessibilityHidden(effectiveLive)
            }
            if showFullscreenBtn {
                Button { onInteract(); onFullscreen() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.title3).foregroundStyle(.white)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                        .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                }
                .buttonStyle(RexPressableButtonStyle())
                .accessibilityLabel("全屏")
            }
        }
        .padding(.horizontal, 6)
        // 薄栏毛玻璃：整条底栏一层 ultraThinMaterial 圆角薄栏，
        // 钮本身纯图标/纯文字（Rex 式），恒深色不随系统浅色变白
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: RexChromeTheme.Radius.l))
        .overlay(RoundedRectangle(cornerRadius: RexChromeTheme.Radius.l)
            .stroke(.white.opacity(0.12), lineWidth: 0.5))
        .environment(\.colorScheme, .dark)
        .padding(.leading, max(12, windowSafeArea.left + 4))
        .padding(.trailing, max(12, windowSafeArea.right + 4))
        .padding(.bottom, max(10, windowSafeArea.bottom + 4))
        .transition(.opacity)
    }

    // 倍速面板照 Rex：右侧竖列贴边毛玻璃（弃居中网格），选中 accent+勾
    private var speedPopover: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 2) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { r in
                    Button {
                        guard !effectiveLive else { setSpeed(false); return }
                        onInteract()
                        coordinator.rate = r
                        UserDefaults.standard.set(Double(r), forKey: "aether.rate")
                        UserDefaults.standard.set(Double(r), forKey: "settings.defaultRate")
                        setSpeed(false)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark").font(.caption.bold())
                                .opacity(coordinator.rate == r ? 1 : 0)
                            Text(String(format: "%.2gx", r)).monospacedDigit()
                            Spacer(minLength: 0)
                        }
                        .font(.subheadline.bold())
                        .foregroundStyle(coordinator.rate == r ? RexChromeTheme.accent : .white)
                        .padding(.horizontal, 14).frame(width: 116, height: 38)
                        .background(coordinator.rate == r ? Color.white.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: RexChromeTheme.Radius.m))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RexPressableButtonStyle())
                }
            }
            .padding(8)
        }
        .frame(width: 124)
        .frame(maxHeight: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: RexChromeTheme.Radius.l))
        .overlay(RoundedRectangle(cornerRadius: RexChromeTheme.Radius.l)
            .stroke(.white.opacity(0.12), lineWidth: 0.5))
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }

    // 直播成立即锁：关倍速浮层、倍速回 1、画面恒适应防竖屏填充
    // 裁切（BUG-41），均不写 UD；锁前偏好存 state，翻回点播恢复。
    private func lockForLive() {
        if showSpeed { setSpeed(false) }
        if rateBeforeLive == nil { rateBeforeLive = coordinator.rate }
        if aspectFillBeforeLive == nil { aspectFillBeforeLive = coordinator.aspectFill }
        if coordinator.rate != 1 { coordinator.rate = 1 }
        if coordinator.aspectFill { coordinator.aspectFill = false }
    }
    private func unlockFromLive() {
        if let r = rateBeforeLive { coordinator.rate = r; rateBeforeLive = nil }
        if let f = aspectFillBeforeLive { coordinator.aspectFill = f; aspectFillBeforeLive = nil }
    }

    private func setSpeed(_ open: Bool) {
        // 直播倍速菜单死控件封口：入口隐藏之外，打开动作本身也守卫
        withAnimation(RexChromeTheme.Motion.base) { showSpeed = open && !effectiveLive }
    }

    private var windowSafeArea: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.first { $0.isKeyWindow }?.safeAreaInsets ?? .zero
    }
    private var topInset: CGFloat { max(12, windowSafeArea.top + 4) }
    // 状态胶囊只显真实电量：indicatedBitrate 是内容码率不是网速，不冒充 MB/s
    // （码率已在信息胶囊以 Mbps 显示；FS 有真下载速度才显 MB/s）
    private var statusText: String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let lvl = UIDevice.current.batteryLevel
        return lvl >= 0 ? "电量 \(Int((lvl * 100).rounded()))%" : "电量 --%"
    }
    private var clockText: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }
    // 信息胶囊：分辨率档位 + 实时视频码率（拿不到就不显示，不编）
    private var infoText: String? {
        let size = coordinator.naturalSize
        guard size.width > 0 else { return nil }
        var parts: [String] = []
        // 按宽判档：4K 宽银幕 3840×1608 高只有 1608，按高会误标 1080P
        if size.width >= 3500 || size.height >= 2000 { parts.append("4K") }
        else if size.width >= 1900 || size.height >= 1000 { parts.append("1080P") }
        else if size.width >= 1200 || size.height >= 700 { parts.append("720P") }
        else { parts.append("\(Int(size.width))×\(Int(size.height))") }
        if coordinator.videoBitrate > 0 {
            parts.append(String(format: "%.1f Mbps", coordinator.videoBitrate / 1_000_000))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func fmt(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }
    private func glassButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.subheadline).foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(RexPressableButtonStyle())
    }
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

// MARK: - 等待屏小组件（与 RexOverlay 同文件三 target 共用一份）

/// 像素条：7 个小方块依次点亮（accent），未亮 accentSoft 底衬，
/// TimelineView 驱动不占状态；替菊花 ProgressView。
struct PixelWaitBar: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.18)) { ctx in
            let lit = Int(ctx.date.timeIntervalSinceReferenceDate / 0.18) % 8
            HStack(spacing: 5) {
                ForEach(0..<7, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(i < lit ? RexChromeTheme.accent : RexChromeTheme.accentSoft)
                        .frame(width: 9, height: 9)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RexChromeTheme.accentSoft, in: Capsule())
        }
        .accessibilityLabel("加载中")
    }
}

/// 当前等待段文案（真机：已等待计时不上屏，秒数只进 NSLog）。
/// since 保留入参兼容调用点，不再显示本段秒数。
struct WaitStageText: View {
    let stage: String
    let since: Date
    var body: some View {
        if !stage.isEmpty {
            Text(stage == "首帧" ? "等待首帧" : stage + "中")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.9))
        }
    }
}

// MARK: - AV 长按倍速探针（补-08）
// RexOverlay 仅控制层显时挂载、画面单击/双击/横滑在宿主 Views2
// 表面层：透明层会挡宿主手势，故探针视图 hitTest 恒 nil、把
// UILongPress 挂到 window，cancelsTouchesInView=false + delegate
// 允许同时识别，不抢单击显隐/双击暂停/横滑 seek。触点过滤：
// 顶栏/底栏/左右边缘条区不触发（防长按按钮/进度条/亮度条改速）。
// 边界：控制层隐藏时本层不存在，长按不生效（宿主表面层不在
// 本文件，见交付报告未做项）。
private struct RexLongPressRateProbe: UIViewRepresentable {
    var enabled: Bool
    var onBegin: () -> Void
    var onEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.coordinator = context.coordinator
        context.coordinator.enabled = enabled
        context.coordinator.onBegin = onBegin
        context.coordinator.onEnd = onEnd
        return view
    }
    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.enabled = enabled
        context.coordinator.onBegin = onBegin
        context.coordinator.onEnd = onEnd
        context.coordinator.attach(to: uiView)
    }
    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        weak var coordinator: Coordinator?
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { coordinator?.attach(to: self) }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var enabled = false
        var onBegin: () -> Void = {}
        var onEnd: () -> Void = {}
        private var recognizer: UILongPressGestureRecognizer?
        private var began = false

        func attach(to view: UIView) {
            guard let window = view.window else { return }
            if recognizer?.view === window { return }
            detachRecognizer()
            let r = UILongPressGestureRecognizer(target: self, action: #selector(handle(_:)))
            r.minimumPressDuration = 0.45
            r.allowableMovement = 20
            r.cancelsTouchesInView = false
            r.delegate = self
            window.addGestureRecognizer(r)
            recognizer = r
        }
        func detach() {
            detachRecognizer()
            if began { began = false; onEnd() }
        }
        private func detachRecognizer() {
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizer = nil
        }
        @objc private func handle(_ r: UILongPressGestureRecognizer) {
            switch r.state {
            case .began:
                guard enabled else { return }
                began = true
                onBegin()
            case .ended, .cancelled, .failed:
                if began { began = false; onEnd() }
            default:
                break
            }
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard enabled, let window = gestureRecognizer.view else { return false }
            let p = touch.location(in: window)
            // 避顶栏/底栏+进度/左右亮度音量边缘条
            return p.y > 110 && p.y < window.bounds.height - 170
                && p.x > 36 && p.x < window.bounds.width - 36
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
