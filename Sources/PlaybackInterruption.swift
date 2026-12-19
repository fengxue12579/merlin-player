import AVFoundation
import Foundation
import Network
import UIKit

// MARK: - 外界干扰监听（BUG-21）
//
// 切后台/锁屏/来电中断/耳机拔插/网络切换此前零接线：系统暂停或断流后
// 没人恢复，表现为「干扰后无法续播」。本监听器只负责把干扰事件翻成
// began/resume 两类回调，位置快照与恢复动作由各播放器自己做
// （Native/Remux 共用 NativePlayerCoordinator，Aether 在 AetherKit 内同口径实现）。
//
// 语义：
// - interruption began（来电/Siri/闹钟）：began，播放器快照+暂停（不动用户意图）
// - interruption ended + shouldResume：resume；ended 无 shouldResume 不自动播
//   （系统明确说不要恢复时尊重系统，边界明说）
// - routeChange oldDeviceUnavailable（耳机拔出）：began；newDeviceAvailable
//   且此前因拔耳机暂停：resume
// - willResignActive/didEnterBackground：began（只快照，不强制暂停——
//   PiP/后台音频可能正播，强制暂停会杀小窗；恢复时查真实状态再补播）
// - didBecomeActive：只清 appBackground 一笔；来电/拔耳机/断网账未清完
//   不报 resume（pending），全清才报（P1-播9 原因分开记账）
// - NWPathMonitor 断网：networkDown=true 并 began；恢复：resume（播放器退避重建）

enum PlaybackInterruptionReason: Hashable {
    case audioInterruption
    case routeChange
    case appBackground
    case networkLost
}

// 不标 @MainActor：调用方 NativePlayerCoordinator/Remux 视图均为非隔离上下文
// （run #277 实锤 init/onBegan/start/stop/suppressesWatchdog 全报隔离错误）。
// 线程口径：通知观察者 queue=.main 且处理统一 hop @MainActor，NWPath 回调
// 同样 hop，start/stop 只在主线程 UI 上下文调用；activeReasons/isNetworkDown
// 另加锁，因为看门狗在非主线程读 suppressesWatchdog。
final class PlaybackInterruptionMonitor: @unchecked Sendable {
    // P1-播9：中断原因分开记账。旧版来电/拔耳机/切后台共用一旗，
    // 来电中回前台 didBecomeActive 直接清旗并报 appBackground 恢复，
    // 把来电中断误清、抢播。现每种原因独立入账，全部清完才报恢复；
    // 某原因先清但还有别的在账，恢复先记 pending，等最后一笔清完再报
    // （pending 与最后一笔原因都报，消费方按原因过滤/幂等）。
    private let flagLock = NSLock()
    private var _activeReasons: Set<PlaybackInterruptionReason> = []
    private var _isNetworkDown = false
    private var _pendingResume: PlaybackInterruptionReason?
    var activeReasons: Set<PlaybackInterruptionReason> {
        flagLock.lock(); defer { flagLock.unlock() }; return _activeReasons
    }
    private var isNetworkDown: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _isNetworkDown }
        set { flagLock.lock(); _isNetworkDown = newValue; flagLock.unlock() }
    }
    var onBegan: ((PlaybackInterruptionReason) -> Void)?
    var onResume: ((PlaybackInterruptionReason) -> Void)?
    // 系统明确不让自动恢复（interruption ended 无 shouldResume）：
    // 消费方清掉续播快照，免得之后回前台/网络恢复拿旧快照抢播。
    var onResumeVetoed: (() -> Void)?

    private var pausedByRouteChange = false
    private var observers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var started = false

    // 看门狗抑制：干扰/断网期间进度冻结是预期行为，不许误判卡死切内核
    var suppressesWatchdog: Bool { !activeReasons.isEmpty || isNetworkDown }

    // 入账并报 began（重复入账不重报：willResignActive+didEnterBackground 连发）
    private func begin(_ reason: PlaybackInterruptionReason) {
        flagLock.lock()
        let inserted = _activeReasons.insert(reason).inserted
        flagLock.unlock()
        if inserted { onBegan?(reason) }
    }

    // 清一笔账。wantsResume=false 是系统否决自动恢复：取消 pending 并通知
    // 消费方清快照。还有别的账/断网未清时只记 pending，不报恢复。
    private func clear(_ reason: PlaybackInterruptionReason, wantsResume: Bool = true) {
        flagLock.lock()
        _activeReasons.remove(reason)
        if !wantsResume {
            _pendingResume = nil
            flagLock.unlock()
            onResumeVetoed?()
            return
        }
        let blocked = !_activeReasons.isEmpty || _isNetworkDown
        if blocked {
            if _pendingResume == nil { _pendingResume = reason }
            flagLock.unlock()
            return
        }
        let pending = _pendingResume
        _pendingResume = nil
        flagLock.unlock()
        if let pending, pending != reason { onResume?(pending) }
        onResume?(reason)
    }

    // scenePhase 与通知同口径入口（Native 页 onChange 驱动时也走记账，
    // 不许绕过 monitor 直接报恢复把来电账误清）
    func noteBackground() { handleBackground() }
    func noteActive() {
        if activeReasons.contains(.appBackground) { clear(.appBackground) }
    }

    func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleBackground() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleBackground() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // 只清 appBackground 这一笔；来电/拔耳机账还在时恢复记 pending，
            // 不抢播（P1-播9）
            Task { @MainActor in self?.noteActive() }
        })
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let down = path.status != .satisfied
            Task { @MainActor in
                guard let self, down != self.isNetworkDown else { return }
                if down {
                    self.isNetworkDown = true
                    self.begin(.networkLost)
                } else {
                    self.isNetworkDown = false
                    self.clear(.networkLost)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "merlin.playback.pathmonitor"))
    }

    func stop() {
        started = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        pathMonitor?.cancel()
        pathMonitor = nil
        flagLock.lock()
        _activeReasons = []
        _isNetworkDown = false
        _pendingResume = nil
        flagLock.unlock()
        pausedByRouteChange = false
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            begin(.audioInterruption)
        case .ended:
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            // 无 shouldResume：系统不让自动恢复，保持暂停等用户点播（边界）；
            // 只清来电这一笔并否决 pending/快照，后台账清时不许顺带抢播
            clear(.audioInterruption, wantsResume: options.contains(.shouldResume))
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        switch reason {
        case .oldDeviceUnavailable:
            // 耳机拔出：系统会暂停输出，快照+暂停，插回再续
            pausedByRouteChange = true
            begin(.routeChange)
        case .newDeviceAvailable:
            if pausedByRouteChange {
                pausedByRouteChange = false
                clear(.routeChange)
            }
        default:
            break
        }
    }

    private func handleBackground() {
        // 只快照不强制暂停：PiP/后台音频正播时不能杀；回前台 resume 时
        // 播放器自查真实状态，停了才补播。重复通知（resign+background）
        // 由 begin 入账去重只报一次；来电账在时后台账照常独立入账。
        begin(.appBackground)
    }
}
