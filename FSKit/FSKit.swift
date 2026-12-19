import AVKit
import Network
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
    progressKey: String = ""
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

private struct FSTrack: Identifiable {
    var id: Int          // stream_idx，exchangeSelectedStream 入参
    var type: String     // audio / timedtext / video
    var label: String
}

private final class FSPlayerHolder {
    var player: FSPlayer?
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
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("settings.autoSkip") private var autoSkip = true
    @AppStorage("settings.nextEpisodePreload") private var preloadNext = true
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
    private func validNeedles(total: Double) -> (intro: Double?, outroStart: Double?) {
        guard total > 60, !isLive else { return (nil, nil) }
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
            FSPiPSession.progressIsLive = isLive
            FSPiPSession.startProgressSaving()
        }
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
                else if !sawPlaying && pos == 0 { loadingLayer }
                if let seekHintText { seekHintLayer(seekHintText) }
                if showControls && !failed { controlsLayer(geo: geo) }
                if let panel { panelView(panel, width: geo.size.width) }
                if showSpeed && showControls { speedLayer(geo: geo) }
            }
            .animation(FSTheme.Motion.base, value: showControls)
        .onChange(of: pos) { t in
            if skipIntroMark > 0, t >= skipIntroMark { sawPastIntro = true }
        }
            .animation(FSTheme.Motion.base, value: showSpeed)
            .animation(FSTheme.Motion.drawer, value: panel)
            .animation(FSTheme.Motion.fast, value: seekHintText)
            .ignoresSafeArea()
        }
        .onAppear {
            networkMonitor.start()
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
            FSPiPSession.progressIsLive = isLive
        }
        .onDisappear {
            networkMonitor.stop()
            hideTask?.cancel()
            if holder.player?.isPictureInPictureActive == true && !closedExplicitly {
                FSPiPSession.holder = holder
                // P1-播4：退页小窗续播，session 每 5 秒落盘+关窗存最后位置
                FSPiPSession.progressKey = progressKey
                FSPiPSession.progressIsLive = isLive
                FSPiPSession.startProgressSaving()
            } else if autoPiPEnabled && sawPlaying && wantsPlayback && playing
                        && !closedExplicitly && !failed {
                // 自动 PiP（P1-6）：延迟 0.8s 起窗，切集/切档新视图出现（代次变化）
                // 即作废并停旧播放器；起窗后 1.2s 复查未活跃则停，防后台出声
                FSPiPSession.holder = holder
                // P1-播4：自动小窗同样周期落盘（起窗失败时首 tick 存后自停）
                FSPiPSession.progressKey = progressKey
                FSPiPSession.progressIsLive = isLive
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

    private func surfaceLayer(width: CGFloat, height: CGFloat) -> some View {
        FSPlayerSurface(holder: holder, url: url, headers: headers, isLive: isLive)
            .id(reloadTick)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded { togglePlay() }
                .exclusively(before: TapGesture().onEnded {
                    if showControls { showSpeed = false }
                    withAnimation(FSTheme.Motion.base) { showControls.toggle() }
                    if showControls { scheduleHide() }
                }))
            .simultaneousGesture(DragGesture(minimumDistance: 30)
                .onChanged { v in
                    guard v.startLocation.y <= height - 150, !isLive, dur > 0 else { return }
                    let target = min(max(pos + v.translation.width / 5, 0), dur)
                    let delta = Int(target - pos)
                    seekHintText = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(fmt(dur))"
                }
                .onEnded { v in
                    guard v.startLocation.y <= height - 150, !isLive, dur > 0 else {
                        seekHintText = nil; return
                    }
                    seek(to: min(max(pos + v.translation.width / 5, 0), dur))
                    Task { try? await Task.sleep(nanoseconds: 600_000_000); seekHintText = nil }
                })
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
        VStack(spacing: 10) {
            ProgressView().tint(.white)
            Text(isLive ? "直播加载中" : "连接源站 · 缓冲中…")
                .font(.footnote).foregroundStyle(.white.opacity(0.9))
            if loadElapsed > 15 {
                Text("已等待 \(loadElapsed) 秒仍无首帧：源站慢或流形态异常，可切内核或关闭")
                    .font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        }
        .allowsHitTesting(false)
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
            centerControls
            Spacer()
            skipFloatingButton
            if !isLive { progressBar } else { Color.clear.frame(height: 44) }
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
                    .frame(width: 44, height: 22)
                    .background(FSTheme.live, in: Capsule())
                    .opacity(isLive ? 1 : 0)
                    .accessibilityHidden(isLive == false)
                if true { // 窄屏也保留档位胶囊+时钟（定版），槽位常驻不跳位
                    Text(infoText ?? " ").font(.caption2.monospacedDigit()).lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: geo.size.width >= 700 ? 110 : 0, height: 24)
                        .background(.ultraThinMaterial, in: Capsule())
                        .foregroundStyle(.white)
                        .opacity(geo.size.width >= 700 && infoText != nil ? 1 : 0)
                    Text(clockText).font(.subheadline.monospacedDigit())
                        .foregroundStyle(.white).lineLimit(1)
                        .frame(width: 48)
                }
                if geo.size.width >= 700 {
                    Text(statusText).font(.caption2.monospacedDigit()).lineLimit(1)
                        .frame(width: 104, height: 24)
                        .background(.ultraThinMaterial, in: Capsule()).foregroundStyle(.white)
                    glassButton("captions.bubble") { pokeControls(); refreshTracks(); openPanel("tracks") }
                        .accessibilityLabel("字幕音轨")
                    glassButton("arrow.up.left.and.arrow.down.right") { pokeControls(); onFullscreen() }
                        .accessibilityLabel("全屏旋转")
                    glassButton("pip.enter") { pokeControls(); startPiP() }
                        .opacity(pipSupported ? 1 : 0.35).disabled(pipSupported == false)
                        .accessibilityLabel("画中画")
                }
                KernelAirPlayButton().frame(width: 44, height: 44)
                    .accessibilityLabel("AirPlay 投屏")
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
                    .disabled(onOpenDanmakuPanel == nil && onToggleDanmaku == nil)
                    .opacity(onOpenDanmakuPanel == nil && onToggleDanmaku == nil ? 0.35 : 1)
                Menu {
                    Button { pokeControls(); openPanel("kernel") } label: {
                        Label("内核：\("FSPlayer")", systemImage: "cpu")
                    }
                    Button {
                        aspectFill.toggle()
                        UserDefaults.standard.set(aspectFill, forKey: "settings.aspectFill")
                        applyScaling(); pokeControls()
                    } label: {
                        Label(aspectFill ? "画面：填充" : "画面：适应", systemImage: "aspectratio")
                    }
                    Button { pokeControls(); openPanel("skip") } label: {
                        Label("跳过片头 / 片尾", systemImage: "forward.end")
                    }
                    Toggle(isOn: $autoSkip) { Label("自动跳过片头片尾", systemImage: "wand.and.stars") }
                    Toggle(isOn: $preloadNext) { Label("下一集预加载", systemImage: "arrow.down.circle") }
                    Button { pokeControls(); onFullscreen() } label: {
                        Label("全屏 / 旋转", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    Button { pokeControls(); refreshTracks(); openPanel("tracks") } label: {
                        Label("字幕 / 音轨", systemImage: "captions.bubble")
                    }
                    Button { pokeControls(); openPanel("info") } label: {
                        Label("播放信息", systemImage: "info.circle")
                    }
                    if pipSupported {
                        Button { pokeControls(); startPiP() } label: {
                            Label("画中画", systemImage: "pip.enter")
                        }
                    }
                } label: {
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
                .opacity(showShortcuts && isLive == false ? 1 : 0)
                .disabled(showShortcuts == false || isLive)
                .accessibilityHidden(showShortcuts == false || isLive)
            Button { togglePlay(); pokeControls() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(playing ? "暂停" : "播放")
            .buttonStyle(FSPressableButtonStyle())
            glassButton("goforward") {
                    pokeControls()
                    seek(to: dur > 0 ? min(pos + Double(seekSeconds), dur) : pos + Double(seekSeconds))
                }
                .opacity(showShortcuts && isLive == false ? 1 : 0)
                .disabled(showShortcuts == false || isLive)
                .accessibilityHidden(showShortcuts == false || isLive)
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
                        Text("\(fmt(s)) / \(dur > 0 ? fmt(dur) : \"--:--\")")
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
            Button { pokeControls(); onNext?() } label: {
                Image(systemName: "forward.end.fill").font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .opacity(onNext != nil && !isLive ? 1 : 0.35)
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            }
            .buttonStyle(FSPressableButtonStyle())
            .disabled(onNext == nil || isLive)
            .accessibilityLabel("下一集")
            Spacer(minLength: 8)
            Button { pokeControls(); openPanel("variants") } label: {
                textButton(variantLabels.indices.contains(currentVariant) ? variantLabels[currentVariant] : "清晰度", width: 72, selected: panel == "variants",
                           enabled: variantLabels.count > 1)
            }
            .buttonStyle(FSPressableButtonStyle())
            .disabled(variantLabels.count <= 1)
            Button { pokeControls(); openPanel("episodes") } label: {
                textButton("选集", width: 52, selected: panel == "episodes",
                           enabled: !episodeNames.isEmpty && !isLive)
            }
            .buttonStyle(FSPressableButtonStyle())
            .disabled(episodeNames.isEmpty || isLive)
            Button { pokeControls(); setSpeed(!showSpeed) } label: {
                textButton(rate == 1 ? "倍速" : String(format: "%.2gx", rate), width: 60,
                           selected: showSpeed || rate != 1, enabled: !isLive)
            }
            .buttonStyle(FSPressableButtonStyle())
            .disabled(isLive)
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
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }

    // MARK: - 面板（SidePanel 同规格）

    private func panelTitle(_ kind: String) -> String {
        switch kind {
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
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    @ViewBuilder
    private func panelContent(_ kind: String) -> some View {
        switch kind {
        case "episodes":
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
            if !episodeNames.isEmpty {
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
            infoRow("形态", isLive ? "直播" : "点播")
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
        guard !isLive else { return }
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
        holder.shutdown()
        failed = false
        failMsg = ""
        sawPlaying = false
        sawFirstFrame = false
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
        } else if reason == 0 && !isLive {   // 播完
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
        p.playbackRate = rate
        onRateChange?(Double(rate))
        applyScaling()
        pipSupported = p.isPictureInPictureSupported()
        mountExternalSubtitles()
        refreshTracks()
        seekStartIfNeeded()
    }

    private func seekStartIfNeeded() {
        let resumeAt = retryResumeAt ?? startAt
        guard !didSeekStart, !isLive, resumeAt > 5, let p = holder.player else { return }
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
        holder.player?.scalingMode = aspectFill ? .aspectFill : .aspectFit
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
        withAnimation(FSTheme.Motion.base) { showSpeed = open }
        if !open { scheduleHide() }
    }

    private func openPanel(_ kind: String) {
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
            if p.naturalSize.width > 0 && p.naturalSize.height > 0 { sawFirstFrame = true }
            onTime(pos)
            let size = p.naturalSize
            if size.width > 0 && size != videoSize {
                videoSize = size
                onVideoSize?(size)
            }
            if tick % 4 == 0 && tracks.isEmpty { refreshTracks() }
            seekStartIfNeeded()
            // 片尾自动下一集（与 Aether 同口径）
            if autoSkip, !isLive, effectiveSkipOutro > 0, dur > effectiveSkipOutro + 30, pos > 5, pos >= dur - effectiveSkipOutro, !didSkipOutro {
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
                    } else if Date().timeIntervalSince(lastPosAdvance) > (isLive ? 8 : 15) {
                        autoFail(isLive ? "FSPlayer 直播冻结，可重试或切内核"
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

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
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
        // HDR 转 SDR（设置 settings.hdrToSDR 默认开）：FSPlayer 头文件
        // FSVideoRenderingProtocol.allowHDRDirectDisplay，置 false 强制
        // Metal 渲染器 HDR→SDR 色调映射（官方文档口径）；关设置恢复直出。
        // 杜比视界免费版不支持 P5、走 Aether 路由，不在此处理。
        let hdrToSDR = UserDefaults.standard.object(forKey: "settings.hdrToSDR") as? Bool ?? true
        let hdrView = player.view as? FSVideoRenderingProtocol
        hdrView?.allowHDRDirectDisplay = !hdrToSDR
        // 退修6 路由日志：设置开关/协议遵从/实际置值三值，SDR 片置 false 无副作用不误触发
        NSLog("[HDR] hdrToSDR=%@ conforms=%@ allowDirect=%@",
              hdrToSDR ? "on" : "off", hdrView != nil ? "yes" : "NO",
              hdrView.map { $0.allowHDRDirectDisplay ? "yes" : "no" } ?? "n/a")
        if let videoView = player.view {
            videoView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(videoView)
            NSLayoutConstraint.activate([
                videoView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                videoView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                videoView.topAnchor.constraint(equalTo: container.topAnchor),
                videoView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
        }
        player.shouldAutoplay = true
        // autoResumeOnForeground 头文件协议有声明但 Swift 导入不存在（CI 实锤），删之；回前台续播走宿主中断恢复链
        player.prepareToPlay()
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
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
