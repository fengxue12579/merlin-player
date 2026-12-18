@_implementationOnly import AetherEngine
import AVKit
import SwiftUI
import UIKit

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
    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        engine?.pictureInPictureActive = true
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        engine?.pictureInPictureActive = false
        if !viewAlive { engine?.stop(); controller = nil; engine = nil; sourceID = nil }
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        engine?.pictureInPictureActive = false
    }
    func teardown() {
        pendingStart?.cancel(); pendingStart = nil
        controller?.stopPictureInPicture()
        engine?.pictureInPictureActive = false
        controller = nil; engine = nil; sourceID = nil
    }
}

// 按压反馈：缩放 + 轻触觉（与主模块 PressableButtonStyle 同规格，framework 独立一份）
struct AetherPressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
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
    var onTime: ((Double) -> Void)? = nil
    var startAt: Double = 0
    // 片头/片尾按剧标记：标记入口在控制层，落盘由宿主（App）按剧名存 UserDefaults
    var onMarkIntro: ((Double) -> Void)? = nil
    var onMarkOutro: ((Double) -> Void)? = nil  // 参数为距结尾秒数
    var onResetSkip: (() -> Void)? = nil
    var skipOutro: Double = 0  // >0 时播到距结尾该秒数自动下一集（无下一集 seek 到尾）
    var isLive: Bool = false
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
    @State private var pos: Double = 0
    @State private var dur: Double = 0
    @State private var scrubbing = false
    @State private var loadStart = Date()
    @State private var sawPlaying = false
    @State private var fellBack = false
    @State private var stalledSince: Date? = nil
    @State private var closedExplicitly = false
    @State private var pipReady = false
    @State private var myGeneration = 0
    // URL 代次：切集/切档复用同一视图时，旧 load 回包与旧引擎状态不得污染新 URL。
    @State private var loadGeneration = 0
    @State private var loadingURL: URL? = nil
    @State private var readyURL: URL? = nil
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
                    .contentShape(Rectangle())
                    // 手势只挂画面层：控制层按钮在上层拦截点按，不再误触发显隐；
                    // 双击优先于单击（exclusively），单击不再闪烁。
                    .gesture(TapGesture(count: 2).onEnded { togglePlay() }
                        .exclusively(before: TapGesture().onEnded {
                            withAnimation(.easeInOut(duration: 0.25)) { showControls.toggle() }
                            if showControls { scheduleHide() } else { hideTask?.cancel() }
                        }))
                    .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { v in
                        guard !isLive, abs(v.translation.width) > abs(v.translation.height) else { return }
                        let target = max(pos + Double(v.translation.width) / 5, 0)
                        Task { await engine.seek(to: target) }
                        pokeControls()
                    })
                    .task(id: url) {
                        let gen = resetForLoad(url)
                        do {
                            let bufSec = UserDefaults.standard.object(forKey: "settings.bufferSeconds") as? Double ?? 60
                            try await engine.load(url: url, options: .init(httpHeaders: headers, forwardBufferSegments: max(1, Int(bufSec / 4))))
                            guard !Task.isCancelled, gen == loadGeneration, loadingURL == url else { return }
                            readyURL = url
                            engine.setRate(rate)
                        } catch is CancellationError {
                        } catch {
                            guard !Task.isCancelled, gen == loadGeneration, loadingURL == url else { return }
                            playing = false
                            failed = true
                            failMsg = String(describing: error)
                        }
                    }
            }
            if failed {
                VStack(spacing: 12) {
                    Text("Aether 加载失败").foregroundStyle(.white)
                    Text(failMsg).font(.caption).foregroundStyle(.gray).multilineTextAlignment(.center).padding(.horizontal)
                    Button("切 FFmpeg 播放") { switchKernel("ffmpeg") }.foregroundStyle(.white)
                }
            } else if !sawPlaying && pos == 0 {
                ProgressView().tint(.white).scaleEffect(1.5)
            }
            if showControls {
                VStack {
                    HStack {
                        Button { close() } label: {
                            Image(systemName: "xmark").font(.title3.bold()).foregroundStyle(.white)
                                .padding(10).background(.ultraThinMaterial, in: Circle())
                        }
                        Text(title).foregroundStyle(.white).lineLimit(1).truncationMode(.tail).frame(maxWidth: 180, alignment: .leading)
                        Spacer()
                        if !episodeNames.isEmpty {
                            Menu {
                                ForEach(Array(episodeNames.enumerated()), id: \.offset) { i, n in
                                    Button((i == currentEpisode ? "✓ " : "") + n) { onSelectEpisode?(i) }
                                }
                            } label: { Image(systemName: "list.bullet").foregroundStyle(.white) }
                        }
                        if variantLabels.count > 1 {
                            Menu {
                                ForEach(Array(variantLabels.enumerated()), id: \.offset) { i, n in
                                    Button((i == currentVariant ? "✓ " : "") + n) { onSelectVariant?(i) }
                                }
                            } label: { Text("清晰度").foregroundStyle(.white).fixedSize() }
                        }
                        Menu {
                            Button("自动") { onKernel?("aether") }
                            Button("✓ Aether") {}
                            Button("FFmpeg") { switchKernel("ffmpeg") }
                            Button("AVPlayer") { switchKernel("avplayer") }
                        } label: { Text("内核").foregroundStyle(.white).fixedSize() }
                        if !isLive && onMarkIntro != nil {
                            Menu {
                                Button("片头（记当前帧）") { onMarkIntro?(pos) }
                                Button("片尾（记当前帧）") { onMarkOutro?(max(dur - pos, 0)) }
                                Button("重置") { onResetSkip?() }
                            } label: { Text("跳过").foregroundStyle(.white).fixedSize() }
                        }
                        if !isLive { Menu(String(format: "%.2gx", rate)) {
                            ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { r in
                                Button(String(format: "%.2gx", r)) { rate = r; UserDefaults.standard.set(Double(r), forKey: "aether.rate"); engine?.setRate(r); pokeControls() }
                            }
                        }.foregroundStyle(.white) }
                        if let onNext {
                            Button { onNext() } label: { Image(systemName: "forward.end.fill").foregroundStyle(.white) }
                        }
                        if pipReady {
                            Button { AetherPiPSession.shared.controller?.startPictureInPicture() } label: {
                                Image(systemName: "pip.enter").foregroundStyle(.white)
                            }
                        }
                        Button {
                            aspectFill.toggle()
                            UserDefaults.standard.set(aspectFill, forKey: "settings.aspectFill")
                            applyGravity(); pokeControls()
                        } label: { Text(aspectFill ? "填充" : "适应").foregroundStyle(.white).fixedSize() }
                        Button {
                            onFullscreen()
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right").foregroundStyle(.white)
                                .padding(10).background(.ultraThinMaterial, in: Circle())
                        }
                    }
                    .simultaneousGesture(TapGesture().onEnded { pokeControls() })
                    Spacer()
                    HStack(spacing: 16) {
                        Button { togglePlay(); pokeControls() } label: {
                            Image(systemName: playing ? "pause.fill" : "play.fill")
                                .font(.title2).foregroundStyle(.white)
                        }
                        if !isLive { Button { if let engine { let target = max(pos - 15, 0); Task { await engine.seek(to: target) } } } label: { Image(systemName: "gobackward.15").foregroundStyle(.white) }
                        Button { if let engine { let target = pos + 15; Task { await engine.seek(to: target) } } } label: { Image(systemName: "goforward.15").foregroundStyle(.white) }
                        Text(fmt(pos)).font(.caption).foregroundStyle(.white)
                        Slider(value: $pos, in: 0...max(dur, 1)) { editing in
                            scrubbing = editing
                            if editing { hideTask?.cancel() } else {
                                if let engine { let target = pos; Task { await engine.seek(to: target) } }
                                scheduleHide()
                            }
                        }
                        Text(fmt(dur)).font(.caption).foregroundStyle(.white) } else { Text("LIVE").font(.caption.bold()).foregroundStyle(.red); Spacer() }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .simultaneousGesture(TapGesture().onEnded { pokeControls() })
                }
                .padding(.top, max(12, geo.safeAreaInsets.top + 4))
                .padding(.bottom, max(12, geo.safeAreaInsets.bottom + 4))
                .padding(.leading, max(12, geo.safeAreaInsets.leading + 4))
                .padding(.trailing, max(12, geo.safeAreaInsets.trailing + 4))
                .buttonStyle(AetherPressableButtonStyle())
                .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                        removal: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showControls)
        .ignoresSafeArea()
        }
        .onAppear {
            loadStart = Date()
            if engine == nil { do { engine = try AetherEngine() } catch { failed = true; failMsg = String(describing: error) } }
            applyGravity()
            // 切集重建的新视图出现即取消上一视图退场待启动的 PiP
            AetherPiPSession.shared.pendingStart?.cancel()
            AetherPiPSession.shared.pendingStart = nil
            AetherPiPSession.shared.viewAlive = true
            AetherPiPSession.shared.generation += 1
            myGeneration = AetherPiPSession.shared.generation
            scheduleHide()
        }
        .onDisappear {
            hideTask?.cancel()
            let session = AetherPiPSession.shared
            if myGeneration == session.generation { session.viewAlive = false }
            let gen = myGeneration
            if closedExplicitly || failed {
                engine?.stop()
            } else if session.controller?.isPictureInPictureActive == true {
                // 已在小窗：不 stop，session 持有 engine/controller 继续播
            } else if pipReady && playing && autoPiPEnabled {
                // 退到首页自动小窗；延迟 0.8s，切集/切档新视图出现会取消
                let work = DispatchWorkItem {
                    // 只被派到 DispatchQueue.main（下行），assumeIsolated 保留同步与取消语义
                    MainActor.assumeIsolated {
                        guard session.generation == gen, !session.viewAlive, let c = session.controller,
                              !c.isPictureInPictureActive else { return }
                        c.startPictureInPicture()
                    }
                }
                session.pendingStart = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            } else {
                engine?.stop()
            }
        }
        .task(id: url) {
            while !Task.isCancelled {
                if let engine, loadingURL == url {
                    let isReady = readyURL == url
                    if isReady && !scrubbing {
                        pos = engine.currentTime
                        dur = engine.duration
                        onTime?(pos)
                        if !didStart && dur > 0 {
                            didStart = true
                            if startAt > 5 && startAt < dur - 10 { await engine.seek(to: startAt) }
                        }
                        if !didSkipOutro && !didEnd && skipOutro > 0 && dur > skipOutro + 30 && pos > 5 && pos >= dur - skipOutro {
                            didSkipOutro = true
                            didEnd = true
                            if let onNext { onNext() } else { await engine.seek(to: dur) }
                        }
                        if !didEnd && dur > 0 && pos >= dur - 1 {
                            didEnd = true
                            onNext?()
                        }
                        dur = engine.duration
                    }
                    // 回退链（映匣式）：首帧超时/源耗尽/引擎报错自动降 FFmpeg，只降一次防环。
                    // 边界：黑屏有声时 phase=playing，本信号抓不到，靠手动切内核。
                    // 未 ready 时只认本 URL 的零进展超时；旧 URL 的 phase/pos 不得触发新 URL 回退或下一集。
                    if isReady {
                        if engine.playbackPhase == .playing { sawPlaying = true }
                        // playing 以引擎 phase 为准同步（缓冲/卡顿仍算播放意图，暂停/结束/出错才 false）
                        switch engine.playbackPhase {
                        case .playing, .loading, .seeking, .rebuffering, .stalled:
                            if !playing { playing = true }
                        case .paused, .ended, .idle, .error:
                            if playing { playing = false }
                        }
                        ensurePiP(engine)
                    }
                    if !fellBack {
                        let phase = engine.playbackPhase
                        // 超时只认零进展（dur/pos 皆0）且非用户暂停，30秒；慢网有进展不误降
                        let timedOut = playing && !sawPlaying && dur == 0 && pos == 0
                            && Date().timeIntervalSince(loadStart) > 30
                        // stalled(false) 是引擎 reopen 自愈中，连续8秒仍如此才降；只认当前 URL 已 ready 的 phase
                        if isReady && phase == .stalled(reconnecting: false) {
                            if stalledSince == nil { stalledSince = Date() }
                        } else { stalledSince = nil }
                        let dead = stalledSince.map { Date().timeIntervalSince($0) > 8 } ?? false
                        var isError = false
                        if isReady, case .error = phase { isError = true }
                        if timedOut || dead || isError {
                            fellBack = true
                            invalidateLoad()
                            closedExplicitly = true
                            AetherPiPSession.shared.teardown()
                            engine.stop()
                            onKernel?("ffmpeg")
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
    @MainActor private func applyGravity() {
        engine?.nativePlayerLayer?.videoGravity = aspectFill ? .resizeAspectFill : .resizeAspect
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
        showControls = true
        pos = 0
        dur = 0
        scrubbing = false
        loadStart = Date()
        sawPlaying = false
        fellBack = false
        stalledSince = nil
        closedExplicitly = false
        pipReady = false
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
        if playing { engine?.pause(); playing = false }
        else { engine?.play(); playing = true; scheduleHide() }
    }
    @MainActor private func switchKernel(_ k: String) {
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
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            // 暂停/拖动中不自动隐藏
            if !Task.isCancelled && playing && !scrubbing { withAnimation(.easeInOut(duration: 0.25)) { showControls = false } }
        }
    }
    // PiP 双路：软件路径用 softwarePiPSource 造 controller，native 路径用 nativePlayerLayer。
    // source/layer 换了（切集重载）就重建；canStartAutomatically 覆盖切后台自动小窗。
    @MainActor private func ensurePiP(_ engine: AetherEngine) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { pipReady = false; return }
        let session = AetherPiPSession.shared
        if session.controller?.isPictureInPictureActive == true { pipReady = true; return }
        if let source = engine.softwarePiPSource {
            let id = ObjectIdentifier(source)
            if session.sourceID != id || session.controller == nil {
                session.controller = source.makePictureInPictureController()
                session.sourceID = id
                session.engine = engine
                session.controller?.delegate = session
                session.controller?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            }
        } else if let layer = engine.nativePlayerLayer {
            let id = ObjectIdentifier(layer)
            if session.sourceID != id || session.controller == nil {
                session.controller = AVPictureInPictureController(playerLayer: layer)
                session.sourceID = id
                session.engine = engine
                session.controller?.delegate = session
                session.controller?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            }
        }
        pipReady = session.controller != nil
        applyGravity()  // nativePlayerLayer 可能 load 后才出现，轮询 ensurePiP 时补设
    }
    private func fmt(_ s: Double) -> String {
        let t = Int(s.isFinite ? max(s, 0) : 0)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

public func makeAetherTrialView(url: URL, headers: [String: String], onClose: @escaping () -> Void = {}, onFullscreen: @escaping () -> Void = {},
                                title: String = "", episodeNames: [String] = [], currentEpisode: Int = 0,
                                onSelectEpisode: ((Int) -> Void)? = nil, variantLabels: [String] = [],
                                currentVariant: Int = 0, onSelectVariant: ((Int) -> Void)? = nil,
                                onNext: (() -> Void)? = nil, isLive: Bool = false, onKernel: ((String) -> Void)? = nil, onTime: ((Double) -> Void)? = nil, startAt: Double = 0,
                                onMarkIntro: ((Double) -> Void)? = nil, onMarkOutro: ((Double) -> Void)? = nil, onResetSkip: (() -> Void)? = nil, skipOutro: Double = 0) -> AnyView {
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
    v.onKernel = onKernel
    v.onTime = onTime
    v.startAt = startAt
    v.onMarkIntro = onMarkIntro
    v.onMarkOutro = onMarkOutro
    v.onResetSkip = onResetSkip
    v.skipOutro = skipOutro
    return AnyView(v)
}
