import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer
import AetherKit

// MARK: - 原生 AVPlayer 协调器（替代旧软解内核的 AVPlayer 档与重封装本地 HLS 呈现）
//
// 只做系统硬解呈现：规矩 HLS/MP4 直开、重封装产出的本地 fMP4 HLS、杜比流。
// 怪容器/怪 codec 由上层路由到 Aether 或 RemuxKit，不在这里猜。

// PiP 活跃时持有 coordinator：播放页退场后视图/coordinator 本会被释放，
/// AVPlayer 随之销毁小窗即死（Aether 路已有 AetherPiPSession 同款持有）。
final class NativePiPSession {
    static let shared = NativePiPSession()
    // 退页后强持有（小窗续播靠它）；activeCoordinator 弱引用记当前小窗 owner，
    // 页内手动开小窗、还没退页时也算 owner，新页接管才停得掉。
    var coordinator: NativePlayerCoordinator?
    weak var activeCoordinator: NativePlayerCoordinator?

    // 新播放页/coordinator 接管：旧小窗 owner 不是接管者就先停小窗+拆旧
    // coordinator+清 owner，防旧小窗与新页双播。except=nil 表示 Aether 页接管。
    func takeover(except new: NativePlayerCoordinator?) {
        var olds: [NativePlayerCoordinator] = []
        if let active = activeCoordinator, active !== new { olds.append(active) }
        if let held = coordinator, held !== new, !olds.contains(where: { $0 === held }) {
            olds.append(held)
        }
        if activeCoordinator !== new { activeCoordinator = nil }
        if coordinator !== new { coordinator = nil }
        olds.forEach { $0.stopPiPSession() }
    }
}

final class NativePlayerCoordinator: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var currentTime = 0
    @Published var totalTime = 0
    // 宿主已知的真实总时长（重封装 demuxer 探到）：本地 EVENT 清单无 ENDLIST，
    // AVPlayerItem.duration 为 indefinite，UI 只读它总时长恒 0、进度条拉满
    // （真机 0:13/0:00 实锤）。knownDuration > 0 时 totalTime 取两者最大。
    var knownDuration: Double = 0 {
        // 同步 chromeState：旧版只刷 totalTime，RexOverlay 读的
        // chromeState.totalTime 要等下一次 updateTimes 才更新，
        // 重封装时长晚到时进度条先空转一截。
        didSet { refreshTotalTime(); syncChrome() }
    }
    @Published var isPaused = true
    // AVPlayer 等数据（贴直播边缘/断流）与用户暂停区分：看门狗靠它判卡死，
    // 只看 isPaused 时 waiting 状态永不触发回退，UI 像冻住。
    @Published var isWaiting = false
    @Published var aspectFill = false {
        didSet { playerLayer?.hardenVideoEdge(aspectFill: aspectFill) }
    }
    @Published var naturalSize = CGSize.zero
    @Published var videoBitrate: Double = 0
    @Published var errorText: String?
    @Published var rate: Float = 1 {
        // Rex1.3靠齐片2 倍速切换不暂停：旧门 !isPaused 在 waiting/
        // 系统顺手暂停时 isPaused 已翻 true，切速不下发、且切速
        // 本身把 player 停住后无人重申（冻结看门狗以 !isPaused
        // 为门同步被堵）。改认播放意图：意图在播且未被中断/小窗
        // 暂停抑制即下发新 rate（rate>0 即保持/恢复播放）；用户
        // 已暂停/来电/小窗暂停不借切速抢播，play() 时以新 rate 起。
        didSet {
            if PlaybackRecoveryLogic.rateChangeShouldResume(
                wantsPlayback: wantsPlayback,
                suppressed: interruptionMonitor.suppressesWatchdog
                    || pipUserPaused) {
                player.rate = rate
            }
        }
    }
    @Published var volume: Float = 1 {
        didSet { player.volume = volume }
    }

    let player = AVPlayer()
    // 1.1.27 单源控制层状态（RexOverlay 共用一份，AV 路同步进来）
    let chromeState = RexChromeState()
    func syncChrome() {
        if chromeState.onPlay == nil {
            chromeState.onPlay = { [weak self] in self?.play() }
            chromeState.onPause = { [weak self] in self?.pause() }
            chromeState.onSeek = { [weak self] t in self?.seek(time: t) }
            chromeState.onRate = { [weak self] r in self?.rate = r }
            chromeState.onAspectFill = { [weak self] f in self?.aspectFill = f }
            chromeState.onRetry = { [weak self] in self?.retryPlayback() }
            chromeState.onPiP = { [weak self] in self?.startPictureInPicture() }
        }
        chromeState.sync(currentTime: currentTime, totalTime: totalTime,
                         isPaused: isPaused, naturalSize: naturalSize,
                         rate: rate, aspectFill: aspectFill,
                         videoBitrate: videoBitrate, seekableEnd: seekableEnd,
                         hasItem: player.currentItem != nil,
                         pipSupported: pipSupported,
                         canSeekBeyondProduced: canSeekBeyondProduced)
    }
    private(set) var playerLayer: AVPlayerLayer?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var pipController: AVPictureInPictureController?
    private var loadedURL: URL?
    private var loadedHeaders: [String: String] = [:]
    var onFailure: (() -> Void)?
    // P1-播4 PiP 进度落盘身份：宿主视图 onAppear 下传。退页小窗续播时
    // 视图已消失、宿主 onTime/skipTask 全停，只剩本 coordinator 的周期
    // 观察器还在跑——落盘必须挂在这里，不能挂视图闭包。
    var progressKey: String = ""
    var progressIsLive = false
    private var failureFired = false
    private var pendingStartAt: Double = 0
    // P0-3 续播等时长起点：总长与可 seek 范围都未知时保留 pending
    // 的起始时刻，超时兜底 seek 一次（无时长源不无限等）
    private var pendingStartSince: Date? = nil
    // Rex1.3靠齐片2 seek 落点防回退：seek 后落点前轮询旧位置
    // 不得覆盖乐观 currentTime（拖动松手进度先回退再跳、连拖
    // 累加基线被旧位拽回）；落点/宽限耗尽才认轮询真值。
    private var pendingSeekTarget: Double? = nil
    private var pendingSeekFrom: Double = 0
    private var pendingSeekAt: Date? = nil
    // Rex1.3靠齐片2 提前结束重连账：同 URL 封顶 2 次原地重连
    // 续位，推进 >30s 清零；换 URL/手动重试清零。重建走 load()
    // 不得清账（否则每次重连都重置封顶无限重连）。
    private var reconnectAttempts = 0
    private var lastReconnectPosition: Double? = nil
    private var reconnectURL: URL? = nil
    private var updateTick = 0
    // BUG-21 外界干扰续播：用户意图与系统暂停分离。play()/pause() 改意图；
    // 系统中断/切后台只改真实状态，恢复时按意图+快照补播，不从头不报错。
    private(set) var wantsPlayback = false
    private var isLivePlayback = false
    private var lastBufferSeconds: Double = 60
    private let interruptionMonitor = PlaybackInterruptionMonitor()
    private var resumeSnapshot: (position: Double, wasPlaying: Bool)?
    private var resumeAttempts = 0
    private var resumeTask: Task<Void, Never>?
    // 断网/中断期间 item.failed 不立刻触发回退降档：等恢复先重建，
    // 重建仍失败才走 onFailure。否则切个网就被降内核/错误页困死。
    private var pendingFailureDuringInterruption = false
    var isInterruptionSuppressed: Bool { interruptionMonitor.suppressesWatchdog }
    // P1-播9 小窗暂停同步：用户在 PiP 里暂停是系统直停 player、不走 pause()，
    // wantsPlayback 仍 true，关窗 didStop 见 paused 就按意图续播（暂停被推翻）。
    // pipUserPaused 记「关窗前已在小窗里被暂停」，didStop 据此不续播；
    // pipClosing 后系统顺手暂停不算用户暂停（页内关窗仍按意图续，BUG-21）。
    private var pipUserPaused = false
    private var pipClosing = false
    private var timeControlObservation: NSKeyValueObservation?

    var pipSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    // 看门狗抑制判据：小窗活跃时进度冻结多半是小窗里暂停/系统挂起，不许误判卡死切内核
    var isPictureInPictureActive: Bool { pipController?.isPictureInPictureActive == true }
    private weak var pipLayer: AVPlayerLayer?

    func attach(layer: AVPlayerLayer) {
        playerLayer = layer
        layer.hardenVideoEdge(aspectFill: aspectFill)
        guard pipSupported else { return }
        // layer 换了（视图重建）必须重绑，旧 controller 绑死旧 layer 是假入口
        if pipController == nil || pipLayer !== layer {
            pipController = AVPictureInPictureController(playerLayer: layer)
            pipController?.delegate = self
            pipLayer = layer
        }
        pipController?.canStartPictureInPictureAutomaticallyFromInline =
            UserDefaults.standard.object(forKey: SettingsKey.autoPiP) as? Bool ?? true
    }

    // AV 系统字幕样式：前景压 82% 灰白（alpha 1、RGB 各 0.82，
    // 与 Aether subtitleOverlay Color(white: 0.82) 同口径；
    // kCMTextMarkupAttribute_ForegroundColorARGB 值须为
    // [alpha, red, green, blue] 四元数组、sRGB）。字体接
    // danmakuFontName（与弹幕/Aether 字幕共用）：该 key 存的是
    // PostScript 名或家族名混杂，而 FontFamilyName 属性要求已
    // 安装字体的家族名，故先经 UIFont(name:) 解析取 familyName
    // 再下发；解析不到（导入字体未注册/已删）不下发该属性、
    // 回落系统字幕字体，不拿无效名赌系统行为。init 可失败
    // （属性非法回 nil），失败回 nil 即不设规则、字幕照常显示，
    // 不强解包。只下发前景色+字体两项，不动字号/背景/描边，
    // 不覆盖系统字幕尺寸口径。
    private static func subtitleTextStyleRules() -> [AVTextStyleRule]? {
        var attributes: [String: Any] = [
            kCMTextMarkupAttribute_ForegroundColorARGB as String: [1.0, 0.82, 0.82, 0.82],
        ]
        let fontName = UserDefaults.standard.string(forKey: "danmakuFontName") ?? ""
        if !fontName.isEmpty,
           let familyName = UIFont(name: fontName, size: 17)?.familyName,
           !familyName.isEmpty {
            attributes[kCMTextMarkupAttribute_FontFamilyName as String] = familyName
        }
        guard let rule = AVTextStyleRule(textMarkupAttributes: attributes) else {
            return nil
        }
        return [rule]
    }

    func load(url: URL, headers: [String: String], startAt: Double, bufferSeconds: Double, isLive: Bool = false, knownDuration: Double = 0) {
        self.knownDuration = knownDuration
        isLivePlayback = isLive
        lastBufferSeconds = bufferSeconds
        wantsPlayback = true
        startInterruptionMonitor()
        // 新页接管：先停旧 Native 小窗与旧 Aether 小窗，再开播，防跨页/跨内核双播。
        // 同 coordinator 切集 except=self 不误杀自己的小窗。
        NativePiPSession.shared.takeover(except: self)
        // 回到播放页 load 说明视图已接管 coordinator，回收退页时 session 的强持有：
        // 否则页内关小窗 didStop 会误判「页已退场」forceTeardown 杀掉页内播放。
        // activeCoordinator 弱引用保留（小窗仍活跃时 owner 不丢）；退页 teardown
        // 若小窗还活跃会重新强持有。
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
        }
        stopAetherPiPSession()
        // 同 URL 换 headers（令牌续期/Cookie 变更）必须重载,旧版只比 URL 会拿旧头播到失败
        guard loadedURL != url || loadedHeaders != headers else { return }
        if reconnectURL != url {
            reconnectURL = url
            reconnectAttempts = 0
            lastReconnectPosition = nil
        }
        pendingSeekTarget = nil
        pendingSeekAt = nil
        loadedURL = url
        loadedHeaders = headers
        failureFired = false
        pendingStartAt = startAt
        pendingStartSince = nil
        errorText = nil
        currentTime = 0
        totalTime = knownDuration > 0 ? Int(knownDuration) : 0
        naturalSize = .zero
        let asset: AVURLAsset
        if headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        let item = AVPlayerItem(asset: asset)
        // HDR 字幕压亮（AV 回退路补齐：Aether 自绘已压 82% 灰白、
        // FS 靠关 EDR 整层 SDR，AV 系统绘制此前无压亮，HDR/杜比
        // 下纯白字幕被 EDR 顶到贼亮）。全仓 AVPlayerItem 唯一创建
        // 点在此，rebuildCurrentItem/retryPlayback/中断恢复都回
        // load() 重建，不漏。无条件压、不以 hdrToSDR 为门：该设置
        // 不是本流 HDR 信号，关它（HDR 原样）时 EDR 最亮、门控它
        // 正好反了；杜比保留原样也不受它管；且 Aether 82% 本就
        // 无条件（含 SDR 片），AV 同口径保三内核字幕观感一致，
        // SDR 略灰与 Aether 现行一致、真机对照不发灰过头。
        // 边界（Apple 文档）：textStyleRules 只对 WebVTT 字幕轨
        // 生效，且媒体自带等价样式/用户系统字幕偏好优先于本规则；
        // TX3G/CEA/PGS 图形字幕等非 WebVTT 形态压不到，不假装
        // 全覆盖（图形字幕 AV 路无样式 API）。设置/字体中途切换
        // 下次 load 生效（规则随 item 创建时定版）。
        item.textStyleRules = Self.subtitleTextStyleRules()
        // P2-8 直播缓冲封顶 10 秒防延迟越积越大；点播才用设置秒数（上限 120）
        // 首帧前缓冲封顶10秒：切内核冷启动等60秒缓冲积累黑屏
        // （真机切AV黑屏数秒）；出帧后由updateTimes恢复设置值
        item.preferredForwardBufferDuration = min(max(bufferSeconds, 0), 10)
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = !isLive
        // PiP/后台音频前提：playback 类别（Info.plist 已有 UIBackgroundModes audio）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.replaceCurrentItem(with: item)
        player.volume = volume
        player.automaticallyWaitsToMinimizeStalling = false // 首帧优先，切内核不等缓冲积累

        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.resumeAttempts = 0
                    self.pendingFailureDuringInterruption = false
                    self.updateTimes()
                    self.applyPendingStartAt()
                case .failed:
                    self.isPaused = true
                    if self.interruptionMonitor.suppressesWatchdog {
                        // 干扰/断网中失败先记账，恢复时退避重建，不立刻降档/困死
                        self.pendingFailureDuringInterruption = true
                    } else {
                        self.errorText = item.error?.localizedDescription ?? "播放失败"
                        if !self.failureFired {
                            self.failureFired = true
                            self.onFailure?()
                        }
                    }
                default:
                    break
                }
            }
        }
        sizeObservation?.invalidate()
        sizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if item.presentationSize.width > 0 {
                    self.naturalSize = item.presentationSize
                }
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.handlePlayToEnd(item: item)
            }
        }
        if timeControlObservation == nil {
            // 小窗暂停即时同步意图：0.5 秒轮询有「暂停后立刻关窗」竞态，KVO 补齐
            timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.syncPiPPauseIntent() }
            }
        }
        if timeObserver == nil {
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
                Task { @MainActor in self?.updateTimes() }
            }
        }
        play()
    }

    // 已产出末端只认 seekableTimeRanges（EVENT 清单随产出增长）：
    // duration 有限时 seekableEnd 回总长会掩盖未产完段，pending
    // 判定/跳片头必须用本值，不许用 seekableEnd 代替。
    private var producedEnd: Double {
        guard let last = player.currentItem?.seekableTimeRanges.last?.timeRangeValue else { return 0 }
        let end = (last.start + last.duration).seconds
        return end.isFinite && end > 0 ? end : 0
    }

    // 重封装 EVENT 未产完：duration indefinite 且非直播。进度条
    // 据此允许拖越已产出；产完（ENDLIST 后 duration 有限）自动关。
    private var canSeekBeyondProduced: Bool {
        guard !isLivePlayback, let item = player.currentItem else { return false }
        return !item.duration.seconds.isFinite
    }

    // UI 分母用可 seek 末端：规矩 VOD/已产完回总时长，EVENT 未
    // 产完回已产出末端，探不到回 0。
    var seekableEnd: Double {
        guard let item = player.currentItem else { return 0 }
        let total = item.duration.seconds
        if total.isFinite && total > 0 { return total }
        return producedEnd
    }

    // 目标是否已在已产出范围内（范围未知时不拦，seek 会挂 pending）
    func canSeek(to target: Double) -> Bool {
        let end = producedEnd
        return end <= 0 || target <= max(0, end - 1)
    }

    // 重封装 EVENT 清单时长随产出增长：续播等产出超过目标再 seek，不落空。
    // 旧版 item.duration 非有限就立即 seek 并清 pendingStartAt，seek 被钳到
    // 已产出边缘后永不重试，续播落在边缘。现产出未追上目标就保留 pending，
    // updateTimes 每 0.5 秒重试，追上才 seek 并清。
    private func applyPendingStartAt() {
        // 守卫只认 >0：旧版 >5 是续播落盘口径，拖越已产出的小目标
        // （片头段产出未追上）与小续播点会被直接丢弃、pending 不可达。
        guard pendingStartAt > 0, player.currentItem != nil else { return }
        var target = pendingStartAt
        let itemDur = player.currentItem?.duration.seconds ?? 0
        let produced = producedEnd
        // knownDuration 可能是已产出兜底（宿主同步 max(duration,
        // produced)），与 produced 同量级时不是真总长。只有真总长
        // （明显领先已产出）或 duration 有限（产完/VOD）才做
        // P1-播10 近尾钳（钳到 dur-10 重播最后一段）；旧版拿兜底
        // 值当总长，target 被改写回 produced-10，拖越/续播目标
        // 在产出追上前就被吞掉。
        let trueTotal = max(itemDur.isFinite ? itemDur : 0,
                            knownDuration > produced + 2 ? knownDuration : 0)
        if trueTotal > 15 {
            target = min(target, trueTotal - 10)
        } else if trueTotal > 0 {
            target = min(target, max(0, trueTotal - 1))
        }
        if produced > 0 && target > max(0, produced - 1)
            && !(itemDur.isFinite && produced >= itemDur - 1) {
            // 产出未追上：保留（近尾钳后的）目标等产出，updateTimes
            // 每 0.5 秒重试；已产完（produced 追平有限 duration）
            // 不在此等，落到下面直接 seek，防等永远不来的产出。
            if target != pendingStartAt { pendingStartAt = target }
            return
        }
        // seekableRanges 未到且 duration indefinite（EVENT 刚起播/
        // 总长已知但范围未出）：保留 pending 等范围出现，旧版真
        // 总长已知时直接清 pending 硬 seek，被钳边缘后永不重试。
        // 15 秒仍无范围才兜底按原点 seek 一次，不无限等。
        if produced <= 0 && !itemDur.isFinite {
            if pendingStartSince == nil { pendingStartSince = Date() }
            if let since = pendingStartSince,
               Date().timeIntervalSince(since) <= 15 {
                return
            }
        }
        pendingStartAt = 0
        pendingStartSince = nil
        seek(time: target, fromPending: true)
    }

    private func refreshTotalTime() {
        let itemTotal: Int = {
            guard let item = player.currentItem else { return 0 }
            let total = item.duration.seconds
            return total.isFinite && total > 0 ? Int(total) : 0
        }()
        let newTotal = max(itemTotal, knownDuration > 0 ? Int(knownDuration) : 0)
        if newTotal != totalTime { totalTime = newTotal }
    }

    private func updateTimes() {
        guard let item = player.currentItem else { return }
        // 首帧/就绪后恢复设置缓冲（load 时封顶10秒保首帧速度）
        if item.status == .readyToPlay {
            let want = isLivePlayback ? min(max(lastBufferSeconds, 0), 10)
                              : max(0, min(lastBufferSeconds, 120))
            if item.preferredForwardBufferDuration != want {
                item.preferredForwardBufferDuration = want
            }
            if !player.automaticallyWaitsToMinimizeStalling {
                player.automaticallyWaitsToMinimizeStalling = true
            }
        }
        // 节流：0.5 秒周期回调只在值真变时写 @Published，免控制层 2fps 空转重绘；
        // accessLog 较贵，降到约 4 秒查一次码率
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if waiting != isWaiting { isWaiting = waiting }
        // isPaused 以播放器真实状态为准同步：小窗里系统暂停只改 timeControlStatus，
        // 不走本类 pause()，旧版 isPaused 恒 false，看门狗把小窗暂停误判冻结切内核
        let paused = player.timeControlStatus == .paused
        if paused != isPaused { isPaused = paused }
        syncPiPPauseIntent()
        let cur = player.currentTime().seconds
        if cur.isFinite {
            // seek 未落点保乐观目标（见 pendingSeekTarget 注）；
            // 落点/宽限耗尽清 pending 并认轮询真值。
            var acceptPolled = true
            if let target = pendingSeekTarget, let at = pendingSeekAt {
                let verdict = PlaybackRecoveryLogic.seekPollVerdict(
                    polled: cur, target: target, seekFrom: pendingSeekFrom,
                    elapsed: Date().timeIntervalSince(at))
                if verdict == .holdOptimistic {
                    acceptPolled = false
                } else {
                    pendingSeekTarget = nil
                    pendingSeekAt = nil
                }
            }
            if acceptPolled, max(0, Int(cur)) != currentTime {
                currentTime = max(0, Int(cur))
            }
            if PlaybackRecoveryLogic.shouldResetReconnectAttempts(
                position: cur, lastReconnectPosition: lastReconnectPosition) {
                reconnectAttempts = 0
                lastReconnectPosition = nil
            }
        }
        let total = item.duration.seconds
        let itemTotal = total.isFinite && total > 0 ? Int(total) : 0
        // EVENT 清单 itemTotal 为 0，靠 demuxer knownDuration 显示真实总时长；
        // 产出完成 ENDLIST 后 itemTotal 追平，取最大不回退
        let newTotal = max(itemTotal, knownDuration > 0 ? Int(knownDuration) : 0)
        if newTotal != totalTime { totalTime = newTotal }
        if item.presentationSize.width > 0, item.presentationSize != naturalSize {
            naturalSize = item.presentationSize
        }
        updateTick += 1
        if updateTick % 8 == 0,
           let event = item.accessLog()?.events.last, event.indicatedBitrate > 0,
           event.indicatedBitrate != videoBitrate {
            videoBitrate = event.indicatedBitrate
        }
        applyPendingStartAt()
        syncChrome()
        // P1-播4：小窗活跃时每约 5 秒（0.5s 观察器×10）落盘一次。
        // 只在 PiP 时写：页内进度由宿主 skipTask/onDisappear 既有逻辑管，
        // 不双写；小窗看 20 分钟杀 App，续播误差 ≤5 秒。
        if updateTick % 10 == 0, isPictureInPictureActive {
            saveProgressSnapshot()
        }
    }

    // 进度落盘（与宿主同口径：直播不记、>5s 才记、遵 rememberProgress）。
    // 近片尾不清除：重封装 EVENT 清单 total 是产出量/knownDuration，
    // 播完清除只认宿主 onDisappear 的 remuxDone 判定，这里只存位置。
    func saveProgressSnapshot() {
        guard !progressIsLive, !progressKey.isEmpty,
              UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true
        else { return }
        let cur = player.currentTime().seconds
        let pos = cur.isFinite && cur > 0 ? Int(cur) : currentTime
        guard pos > 5 else { return }
        var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        dict[progressKey] = pos
        UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
        let total = player.currentItem?.duration.seconds ?? 0
        if total.isFinite, total > 0 {
            var dd = UserDefaults.standard.dictionary(forKey: SettingsKey.progressDuration) as? [String: Int] ?? [:]
            dd[progressKey] = Int(total)
            UserDefaults.standard.set(dd, forKey: SettingsKey.progressDuration)
        }
    }

    // P2-3 锁屏信息+远程控制：当前 coordinator 弱引用供 MPRemoteCommandCenter 回调
    private static weak var remoteTarget: NativePlayerCoordinator?
    var nowPlayingTitle: String = "" {
        didSet { updateNowPlaying() }
    }
    func updateNowPlaying() {
        guard !nowPlayingTitle.isEmpty else { return }
        Self.remoteTarget = self
        Self.registerRemoteCommands()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlayingTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(currentTime),
            MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0 : Double(rate),
            MPNowPlayingInfoPropertyIsLiveStream: progressIsLive,
        ]
        if totalTime > 0 { info[MPMediaItemPropertyPlaybackDuration] = Double(totalTime) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPaused ? .paused : .playing
    }
    private static var remoteRegistered = false
    private static func registerRemoteCommands() {
        guard !remoteRegistered else { return }
        remoteRegistered = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { _ in remoteTarget?.play(); return .success }
        center.pauseCommand.addTarget { _ in remoteTarget?.pause(); return .success }
        center.togglePlayPauseCommand.addTarget { _ in
            guard let t = remoteTarget else { return .commandFailed }
            if t.isPaused { t.play() } else { t.pause() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { _ in
            guard let t = remoteTarget else { return .commandFailed }
            t.seek(time: Double(t.currentTime) + 15); return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { _ in
            guard let t = remoteTarget else { return .commandFailed }
            t.seek(time: Double(t.currentTime) - 15); return .success
        }
        center.changePlaybackPositionCommand.addTarget { event in
            guard let t = remoteTarget,
                  let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            t.seek(time: e.positionTime); return .success
        }
    }
    func play() {
        wantsPlayback = true
        pipUserPaused = false
        isPaused = false
        player.playImmediately(atRate: rate)
        updateNowPlaying()
    }

    func pause() {
        wantsPlayback = false
        pipUserPaused = false
        resumeTask?.cancel(); resumeTask = nil
        resumeSnapshot = nil   // 用户明确暂停：旧中断快照作废，不许之后抢播
        isPaused = true
        isWaiting = false
        player.pause()
        updateNowPlaying()
    }

    // P1-播9：小窗活跃期间 player 被停（非来电/拔耳机/断网所致、非关窗
    // 过程）即用户在小窗里暂停，同步意图 wantsPlayback=false，关窗不续播；
    // 小窗里再点播放则恢复意图。切后台账不暂停 player，不在此排除之列
    // （小窗正播时 App 本就在后台，排除它就永远同步不到用户暂停）。
    private func syncPiPPauseIntent() {
        guard isPictureInPictureActive, !pipClosing else { return }
        let reasons = interruptionMonitor.activeReasons
        if reasons.contains(.audioInterruption) || reasons.contains(.routeChange)
            || reasons.contains(.networkLost) { return }
        switch player.timeControlStatus {
        case .paused:
            if wantsPlayback {
                wantsPlayback = false
                pipUserPaused = true
                resumeTask?.cancel(); resumeTask = nil
                resumeSnapshot = nil
            }
        case .playing:
            // 小窗里在播即意图在播（含页内暂停后进小窗再点播放）
            pipUserPaused = false
            wantsPlayback = true
        default:
            break   // waiting 是等数据，不是用户暂停
        }
    }

    // MARK: 外界干扰恢复（BUG-21）

    private func startInterruptionMonitor() {
        interruptionMonitor.onBegan = { [weak self] reason in
            self?.handleInterruptionBegan(reason)
        }
        interruptionMonitor.onResume = { [weak self] reason in
            self?.handleInterruptionResume(reason)
        }
        interruptionMonitor.onResumeVetoed = { [weak self] in
            // 系统说不自动恢复：清快照，之后回前台/网络恢复不拿旧位置抢播
            self?.resumeSnapshot = nil
            self?.resumeTask?.cancel(); self?.resumeTask = nil
        }
        interruptionMonitor.start()
    }

    private func handleInterruptionBegan(_ reason: PlaybackInterruptionReason) {
        // 快照只记第一次：resign+background+中断连发不许把位置覆盖成暂停后读数
        if resumeSnapshot == nil {
            let pos = player.currentTime().seconds
            resumeSnapshot = (position: pos.isFinite ? max(0, pos) : Double(currentTime),
                              wasPlaying: wantsPlayback && player.timeControlStatus != .paused)
        }
        // 来电/拔耳机真暂停（系统也会停，显式停保位置）；切后台/断网不强制停：
        // PiP/后台音频正播不能杀，断网让 AVPlayer 自己等数据，恢复时自查补播。
        if reason == .audioInterruption || reason == .routeChange {
            player.pause()
            isPaused = true
        }
    }

    private func handleInterruptionResume(_ reason: PlaybackInterruptionReason) {
        attemptResume(reason: reason)
    }

    // scenePhase 驱动（Views2 .onChange）：走 monitor 记账与通知同口径，
    // 回前台只清 appBackground 一笔，来电账未清不抢播（P1-播9）
    func handleScenePhaseBackground() { interruptionMonitor.noteBackground() }
    func handleScenePhaseActive() { interruptionMonitor.noteActive() }

    private func attemptResume(reason: PlaybackInterruptionReason) {
        // 还有别的账未清（来电中关小窗/回前台等）：保留快照等全清时
        // monitor 再报恢复，不抢播也不丢位置
        if interruptionMonitor.suppressesWatchdog { return }
        guard wantsPlayback, let snapshot = resumeSnapshot, snapshot.wasPlaying else {
            resumeSnapshot = nil
            return
        }
        resumeSnapshot = nil
        resumeTask?.cancel()
        resumeTask = Task { @MainActor [weak self] in
            // 退避重连：立刻/1s/2s/4s 共 4 轮，每轮查真实状态，
            // 播起来就停；全失败显错误+重试按钮（真重建），不静默困死。
            for delay in [0.0, 1.0, 2.0, 4.0] {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                guard let self, !Task.isCancelled, self.wantsPlayback else { return }
                if self.player.timeControlStatus == .playing { return }
                self.resumeAttempts += 1
                self.performResume(snapshot: snapshot)
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                if self.player.timeControlStatus == .playing
                    || self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                    return
                }
            }
            guard let self, self.wantsPlayback else { return }
            if self.player.timeControlStatus != .playing {
                self.errorText = "恢复播放失败，可重试或切内核"
                self.isPaused = true
                if !self.failureFired {
                    self.failureFired = true
                    self.onFailure?()
                }
            }
        }
    }

    private func performResume(snapshot: (position: Double, wasPlaying: Bool)) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let item = player.currentItem
        let itemDead = item == nil || item?.status == .failed || pendingFailureDuringInterruption
        if itemDead {
            // 会话已死/URL 可能过期：真重建（同 URL 同头重新 load）。
            // 现铸新 URL 需宿主 resolve 回调，现行接线没有——边界：令牌真过期
            // 时重建仍会失败，错误页重试/切内核兜底，不假装能现铸。
            rebuildCurrentItem(startAt: isLivePlayback ? 0 : snapshot.position)
            return
        }
        if !isLivePlayback {
            let cur = player.currentTime().seconds
            // 位置被系统重置/倒退才 seek 回快照；正常推进中不打断
            if !cur.isFinite || cur < snapshot.position - 2 {
                // 内部恢复 seek 不算用户改主意：seek 会清 pending，
                // 用户拖越已产出的目标仍领先快照时恢复后还原。
                let savedPending = pendingStartAt
                seek(time: snapshot.position)
                if savedPending > snapshot.position + 1 {
                    pendingStartAt = savedPending
                }
            }
        }
        errorText = nil
        isPaused = false
        player.playImmediately(atRate: rate)
    }

    // Rex1.3靠齐片2 提前结束自愈（MKV/不稳定网络形态在 AV 路
    // 的对应面：截断 MP4/HLS 提前 DidPlayToEnd）：旧版只置
    // isPaused，意图仍在播但宿主冻结看门狗以 !isPaused||waiting
    // 为门永不触发，画面停在中途像暂停。现判提前结束即原地
    // 重连续位（封顶 2 次），耗尽明示错误+onFailure 换路；
    // 重封装本地清单（127.0.0.1）不自重建——产出/重建归
    // RemuxRoute watchPump，提前结束直接 onFailure 交宿主重建，
    // 防两层同时重建互抢。直播结束（主播下线/断流）同理明示
    // 换路，不停在假暂停。真片尾保持旧行为（宿主 autoNext）。
    private func handlePlayToEnd(item: AVPlayerItem) {
        isPaused = true
        let pos = player.currentTime().seconds
        let position = pos.isFinite ? max(0, pos) : Double(currentTime)
        let suppressed = interruptionMonitor.suppressesWatchdog
            || pipUserPaused || isPictureInPictureActive
        if isLivePlayback {
            guard wantsPlayback, !suppressed, !failureFired else { return }
            failureFired = true
            errorText = "直播已结束或连接中断，可重试或切内核"
            onFailure?()
            return
        }
        let itemDur = item.duration.seconds
        let duration = itemDur.isFinite && itemDur > 0 ? itemDur : 0
        guard PlaybackRecoveryLogic.isPrematureEnd(
            position: position, duration: duration, isLive: false,
            wantsPlayback: wantsPlayback, suppressed: suppressed)
        else { return }
        let isLocalRemux = loadedURL?.host == "127.0.0.1"
        if !isLocalRemux,
           PlaybackRecoveryLogic.reconnectVerdict(
               attempts: reconnectAttempts) == .reconnect {
            reconnectAttempts += 1
            lastReconnectPosition = position
            NSLog("[Recovery] AV premature end pos=%.1f dur=%.1f reconnect %d/%d",
                  position, duration, reconnectAttempts,
                  PlaybackRecoveryLogic.maxReconnectAttempts)
            rebuildCurrentItem(startAt: position)
            return
        }
        guard !failureFired else { return }
        failureFired = true
        errorText = "播放提前结束（网络不稳定），可重试或切内核"
        onFailure?()
    }

    // 错误页「重试」真重建：同 URL 强制重载，位置取快照/当前进度，不从头
    func retryPlayback() {
        let pos = resumeSnapshot?.position ?? Double(currentTime)
        resumeSnapshot = nil
        wantsPlayback = true
        failureFired = false
        reconnectAttempts = 0
        lastReconnectPosition = nil
        rebuildCurrentItem(startAt: isLivePlayback ? 0 : pos)
    }

    private func rebuildCurrentItem(startAt: Double) {
        guard let url = loadedURL else { return }
        let headers = loadedHeaders
        loadedURL = nil
        loadedHeaders = [:]
        pendingFailureDuringInterruption = false
        load(url: url, headers: headers, startAt: startAt,
             bufferSeconds: lastBufferSeconds, isLive: isLivePlayback,
             knownDuration: knownDuration)
    }

    func seek(time: TimeInterval, fromPending: Bool = false) {
        var clamped = max(0, time)
        let produced = producedEnd
        let itemDur = player.currentItem?.duration.seconds ?? 0
        if itemDur.isFinite && itemDur > 0 { clamped = min(clamped, itemDur) }
        // knownDuration 与已产出同量级时只是已产出兜底（宿主同步
        // max(duration, produced)），不许当真总长上限——旧版先钳到
        // 它，拖越目标在 pending 判定前已被钳回已产出边缘，pending
        // 只剩 1 秒缝隙可达。只有明显领先已产出（真总长）才钳。
        if knownDuration > produced + 2 { clamped = min(clamped, knownDuration) }
        if !fromPending {
            // 拖越已产出：挂 pending 等产出追上自动跳
            // （applyPendingStartAt），先落已产出边缘不冻住。不再以
            // duration indefinite 为门：duration 有限但 ranges 未
            // 追平（未产完段）同样挂；已产完（produced 追平有限
            // duration）与直播不挂，防等永远不来的产出/直播边缘。
            // ranges 未到（produced=0 且 indefinite）也挂，范围
            // 出现后由 applyPendingStartAt 落点。
            let beyondProduced = produced > 0 && clamped > max(0, produced - 1)
                && !(itemDur.isFinite && produced >= itemDur - 1)
            let rangesUnknown = produced <= 0 && !itemDur.isFinite && clamped > 0
            if !isLivePlayback && (beyondProduced || rangesUnknown) {
                pendingStartAt = clamped
                pendingStartSince = nil
                if beyondProduced { clamped = max(0, produced - 1) }
            } else {
                // 新 seek 即改主意：清旧 pending，防产出追上后被
                // 旧拖越目标拽回（applyPending 自身 seek 走
                // fromPending 不进此分支，不会自清自挂循环）。
                pendingStartAt = 0
                pendingStartSince = nil
            }
        }
        // 落点 latch：方向认 seek 前轮询真位（连拖时乐观位已是
        // 上一目标，拿它判方向会把前拖未落点误判后跳已落点）。
        let polledNow = player.currentTime().seconds
        pendingSeekFrom = polledNow.isFinite ? polledNow : Double(currentTime)
        pendingSeekTarget = clamped
        pendingSeekAt = Date()
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        // 容差 0.5 秒:零容差在 HLS 上要等关键帧精确落点,拖动/快进明显卡顿;0.5 秒内误差无感
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
        currentTime = max(0, Int(clamped))
    }

    func startPictureInPicture() {
        guard let pipController, pipController.isPictureInPicturePossible else { return }
        pipController.startPictureInPicture()
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        // 页内开小窗即登记 owner，新页接管时才停得掉（不必等退页 teardown）
        NativePiPSession.shared.activeCoordinator = self
        pipUserPaused = false
        pipClosing = false
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        // 关窗过程开始：此后系统顺手暂停不算用户小窗暂停；
        // 关窗前已同步到的 pipUserPaused 保留，didStop 据此不续播
        pipClosing = true
        syncPiPPauseIntentBeforeClose()
    }

    // willStop 时刻 player 已 paused 且非中断所致：用户先在小窗暂停又关窗
    // （KVO/轮询可能还没跑到），在此补同步一次。系统关窗顺手暂停发生在
    // willStop 之后，不会误记。
    private func syncPiPPauseIntentBeforeClose() {
        let reasons = interruptionMonitor.activeReasons
        if reasons.contains(.audioInterruption) || reasons.contains(.routeChange)
            || reasons.contains(.networkLost) { return }
        if player.timeControlStatus == .paused, wantsPlayback {
            wantsPlayback = false
            pipUserPaused = true
            resumeSnapshot = nil
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        // P1-播4：关小窗再存一次（周期落盘之外的最后位置）
        saveProgressSnapshot()
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        // 小窗关掉且播放页已退场（被 session 持有）才真正拆；页内关小窗不拆播放
        let userPausedInPiP = pipUserPaused
        pipUserPaused = false
        pipClosing = false
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
            forceTeardown()
        } else if userPausedInPiP {
            // P1-播9：用户在小窗里暂停后关窗，保持暂停不自动续播
            wantsPlayback = false
            isPaused = true
        } else if wantsPlayback && player.timeControlStatus == .paused {
            // 页内关小窗系统可能顺手暂停：按意图续播原位置（BUG-21 小窗进出）
            let pos = player.currentTime().seconds
            resumeSnapshot = (position: pos.isFinite ? max(0, pos) : Double(currentTime),
                              wasPlaying: true)
            attemptResume(reason: .appBackground)
        }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                     failedToStartPictureInPictureWithError error: Error) {
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        // 退页后小窗启动失败：session 强持有的 coordinator 没人看，不能后台续播；
        // 页内手动启动失败 session 未持有，不拆页内播放。
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
            forceTeardown()
        }
    }

    // 被新页接管时停本会话：停小窗+拆播放；先清 session owner 再拆，
    // 迟到的 didStop 回调核不到 owner 不会误拆新页。
    func stopPiPSession() {
        // P1-播4：接管停窗前存最后位置（清 owner 后 forceTeardown 不再存）
        saveProgressSnapshot()
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
        }
        pipController?.stopPictureInPicture()
        forceTeardown()
    }

    func teardown() {
        // PiP 活跃时退页不杀小窗：session 持有 coordinator 继续播，didStop 再拆
        if pipController?.isPictureInPictureActive == true {
            NativePiPSession.shared.coordinator = self
            NativePiPSession.shared.activeCoordinator = self
            return
        }
        forceTeardown()
    }

    private func forceTeardown() {
        // P1-播4：仅小窗 owner/退页被 session 持有时存最后位置。普通退页
        // 宿主 onDisappear 已落盘（含近片尾清除），这里再写会把清掉的
        // 进度写回。被新页接管走 stopPiPSession，那边清 owner 前先存。
        if NativePiPSession.shared.coordinator === self
            || NativePiPSession.shared.activeCoordinator === self {
            saveProgressSnapshot()
        }
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
        }
        pause()
        resumeTask?.cancel(); resumeTask = nil
        resumeSnapshot = nil
        interruptionMonitor.stop()
        pipController?.delegate = nil
        pipController = nil
        pipLayer = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        timeControlObservation?.invalidate(); timeControlObservation = nil
        pipUserPaused = false
        pipClosing = false
        statusObservation?.invalidate(); statusObservation = nil
        sizeObservation?.invalidate(); sizeObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        pendingSeekTarget = nil
        pendingSeekAt = nil
        player.replaceCurrentItem(with: nil)
        loadedURL = nil
        loadedHeaders = [:]
    }

    // MARK: 字幕 / 音轨（AVMediaSelectionGroup）

    func selectionGroup(_ characteristic: AVMediaCharacteristic) -> AVMediaSelectionGroup? {
        player.currentItem?.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic)
    }

    func selectedOption(_ characteristic: AVMediaCharacteristic) -> AVMediaSelectionOption? {
        guard let item = player.currentItem, let group = selectionGroup(characteristic) else { return nil }
        return item.currentMediaSelection.selectedMediaOption(in: group)
    }

    func select(option: AVMediaSelectionOption?, characteristic: AVMediaCharacteristic) {
        guard let item = player.currentItem, let group = selectionGroup(characteristic) else { return }
        item.select(option, in: group)
        objectWillChange.send()
    }
}

struct NativePlayerLayerView: UIViewRepresentable {
    @ObservedObject var coordinator: NativePlayerCoordinator

    func makeUIView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.hardenVideoEdge(aspectFill: coordinator.aspectFill)
        view.playerLayer.player = coordinator.player
        coordinator.attach(layer: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerHostView, context: Context) {
        // 重硬化：SwiftUI 复用视图/旋转改 frame/切适应填充后，
        // makeUIView 的置值可能被系统或宿主改写，每次 update 重申
        // （与 Aether applyGravity、FS updateUIView 重申同口径）。
        uiView.hardenVideoEdge(aspectFill: coordinator.aspectFill)
        // coordinator 换人而视图被复用时重绑 player+PiP，防旧画面残留
        if uiView.playerLayer.player !== coordinator.player
            || coordinator.playerLayer !== uiView.playerLayer {
            uiView.playerLayer.player = coordinator.player
            coordinator.attach(layer: uiView.playerLayer)
        }
    }
}

final class PlayerLayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        hardenVideoEdge(aspectFill: false)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        hardenVideoEdge(aspectFill: false)
    }

    // 绿紫边硬化（根因未证实，只做可证边界，与 Aether native 层/
    // FS 容器同口径）：宿主与 playerLayer 全黑底+裁剪+不透明，
    // 边缘半透明/越界像素只露黑不透异色；contentsScale 钉屏幕
    // 倍率防分数倍率重采样。不改 videoGravity 适应/填充口径，
    // 不编造色域/EDR 根因，真机对照才算关闭。
    func hardenVideoEdge(aspectFill: Bool) {
        backgroundColor = .black
        clipsToBounds = true
        isOpaque = true
        playerLayer.hardenVideoEdge(aspectFill: aspectFill)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // 显示倍率变化（外接屏/缩放）后重钉，防旧倍率残留重采样
        if traitCollection.displayScale > 0 {
            playerLayer.contentsScale = traitCollection.displayScale
        }
    }
}

fileprivate extension AVPlayerLayer {
    // EDR 核查结论（2026-12-20，不置 wantsExtendedDynamicRange
    // Content）：该旗是 CALayer 属性（iOS 17+，部署 17.4 可用、
    // 默认 NO），但 AVPlayerLayer 由系统自动 EDR 呈现（WWDC22
    // 口径：无需额外配置）——默认 NO 仍出 EDR 已证明它不是
    // AVPlayerLayer 的杠杆，置 false 强压 SDR 无文档依据，且
    // 杜比保留原样须 EDR、误压即伤杜比。故 AV 路不写此旗：
    // HDR 转 SDR 靠上层路由 FS，AV 只承杜比/回退/重封装呈现，
    // 字幕亮度靠 item.textStyleRules 压（见 load）。真机若证
    // AV 回退 HDR10 仍整层 EDR 贼亮，再凭实测另议，不先猜。
    func hardenVideoEdge(aspectFill: Bool) {
        videoGravity = aspectFill ? .resizeAspectFill : .resizeAspect
        contentsGravity = aspectFill ? .resizeAspectFill : .resizeAspect
        backgroundColor = UIColor.black.cgColor
        masksToBounds = true
        isOpaque = true
        contentsScale = UIScreen.main.scale
    }
}
