import SwiftUI
import AVFoundation
import AVKit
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
    @Published var isPaused = true
    @Published var aspectFill = false {
        didSet { playerLayer?.videoGravity = aspectFill ? .resizeAspectFill : .resizeAspect }
    }
    @Published var naturalSize = CGSize.zero
    @Published var videoBitrate: Double = 0
    @Published var errorText: String?
    @Published var rate: Float = 1 {
        didSet { if !isPaused { player.rate = rate } }
    }
    @Published var volume: Float = 1 {
        didSet { player.volume = volume }
    }

    let player = AVPlayer()
    private(set) var playerLayer: AVPlayerLayer?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var pipController: AVPictureInPictureController?
    private var loadedURL: URL?
    private var loadedHeaders: [String: String] = [:]
    var onFailure: (() -> Void)?
    private var failureFired = false
    private var pendingStartAt: Double = 0
    private var updateTick = 0

    var pipSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    private weak var pipLayer: AVPlayerLayer?

    func attach(layer: AVPlayerLayer) {
        playerLayer = layer
        layer.videoGravity = aspectFill ? .resizeAspectFill : .resizeAspect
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

    func load(url: URL, headers: [String: String], startAt: Double, bufferSeconds: Double) {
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
        loadedURL = url
        loadedHeaders = headers
        failureFired = false
        pendingStartAt = startAt
        errorText = nil
        currentTime = 0
        totalTime = 0
        naturalSize = .zero
        let asset: AVURLAsset
        if headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = max(0, min(bufferSeconds, 120))
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        // PiP/后台音频前提：playback 类别（Info.plist 已有 UIBackgroundModes audio）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.replaceCurrentItem(with: item)
        player.volume = volume
        player.automaticallyWaitsToMinimizeStalling = true

        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.updateTimes()
                    self.applyPendingStartAt()
                case .failed:
                    self.errorText = item.error?.localizedDescription ?? "播放失败"
                    self.isPaused = true
                    if !self.failureFired {
                        self.failureFired = true
                        self.onFailure?()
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
            Task { @MainActor in self?.isPaused = true }
        }
        if timeObserver == nil {
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
                Task { @MainActor in self?.updateTimes() }
            }
        }
        play()
    }

    // 重封装 EVENT 清单时长随产出增长：续播等产出超过目标再 seek，不落空
    private func applyPendingStartAt() {
        guard pendingStartAt > 5, let item = player.currentItem else { return }
        let total = item.duration.seconds
        if !total.isFinite || pendingStartAt < total - 10 {
            let target = pendingStartAt
            pendingStartAt = 0
            seek(time: target)
        }
    }

    private func updateTimes() {
        guard let item = player.currentItem else { return }
        // 节流：0.5 秒周期回调只在值真变时写 @Published，免控制层 2fps 空转重绘；
        // accessLog 较贵，降到约 4 秒查一次码率
        let cur = player.currentTime().seconds
        if cur.isFinite, max(0, Int(cur)) != currentTime { currentTime = max(0, Int(cur)) }
        let total = item.duration.seconds
        let newTotal = total.isFinite && total > 0 ? Int(total) : 0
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
    }

    func play() {
        isPaused = false
        player.playImmediately(atRate: rate)
    }

    func pause() {
        isPaused = true
        player.pause()
    }

    func seek(time: TimeInterval) {
        let target = CMTime(seconds: max(0, time), preferredTimescale: 600)
        // 容差 0.5 秒:零容差在 HLS 上要等关键帧精确落点,拖动/快进明显卡顿;0.5 秒内误差无感
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
        currentTime = max(0, Int(time))
    }

    func startPictureInPicture() {
        guard let pipController, pipController.isPictureInPicturePossible else { return }
        pipController.startPictureInPicture()
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        // 页内开小窗即登记 owner，新页接管时才停得掉（不必等退页 teardown）
        NativePiPSession.shared.activeCoordinator = self
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        // 小窗关掉且播放页已退场（被 session 持有）才真正拆；页内关小窗不拆播放
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
            forceTeardown()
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
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
        }
        pause()
        pipController?.delegate = nil
        pipController = nil
        pipLayer = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation?.invalidate(); statusObservation = nil
        sizeObservation?.invalidate(); sizeObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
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
        view.playerLayer.player = coordinator.player
        view.playerLayer.videoGravity = coordinator.aspectFill ? .resizeAspectFill : .resizeAspect
        coordinator.attach(layer: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerHostView, context: Context) {
        uiView.playerLayer.videoGravity = coordinator.aspectFill ? .resizeAspectFill : .resizeAspect
    }
}

final class PlayerLayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
