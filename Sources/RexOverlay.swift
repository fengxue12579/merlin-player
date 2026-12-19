import SwiftUI
import AVKit

// 退修2 指证：三板块播放宿主只有两个——模块 App 全屏页、Emby/猫源共用
// DirectPlayerPage（Cat.swift:1029 / Views2 Emby 两处）；两宿主内三内核分支
// 同构：Native/重封装走 MerlinPlayerView+RexOverlay（本文件，唯一调用点
// Views2:4327），Aether/FS 因独立 target 隔离各有一份同规格控制层
// （AetherKit/FSKit topBar/bottomBar 逐项对齐本文件），改一处须三处同改。
struct RexOverlay: View {
    @ObservedObject var coordinator: NativePlayerCoordinator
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
    var variantLabel = "清晰度"
    var onNext: (() -> Void)? = nil
    // isLive 单一口径：宿主判定传入，不再用 totalTime==0 自判（点播加载期也为 0 会误判直播）
    var isLive = false
    // 倍速浮层开合上报宿主：自动隐藏守卫纳入 showSpeed，浮层开时不关控制层
    var onSpeedChange: (Bool) -> Void = { _ in }
    @State private var showSpeed = false
    @State private var openPanelKind: String? = nil
    // 拖动进度条时只更新本地预览值，松手才 seek 一次。
    @State private var scrubTime: Double? = nil
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage("settings.autoSkip") private var autoSkip = true
    @AppStorage("settings.nextEpisodePreload") private var preloadNext = true
    // 跳过针：标记按剧存 UserDefaults（与宿主同 key），无标记不画针不弹钮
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
        guard total > 60, !isLive else { return (nil, nil) }
        let intro = (skipIntroMark > 0 && skipIntroMark < total - 30) ? skipIntroMark : nil
        let outro = (skipOutroMark > 0 && skipOutroMark < total - 30) ? total - skipOutroMark : nil
        if let intro, let outro, intro >= outro { return (intro, nil) }
        return (intro, outro)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                topBar
                // Spacer 不吃点按：中部空白落回画面层手势，不挡单击显隐/双击暂停
                Spacer().allowsHitTesting(false)
                centerControls
                Spacer().allowsHitTesting(false)
                skipFloatingButton
                if !isLive { progressBar } else { Color.clear.frame(height: 44) }
                bottomBar
            }
            .background(
                LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.45)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            )
            if showSpeed {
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
        .animation(Theme.Motion.base, value: showSpeed)
        .onChange(of: showSpeed) { onSpeedChange($0) }
        .onChange(of: coordinator.currentTime) { t in
            if skipIntroMark > 0, Double(t) >= skipIntroMark { sawPastIntro = true }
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
                    .layoutPriority(-1)
                Text("LIVE").font(.caption.bold()).foregroundStyle(.white).lineLimit(1)
                    .frame(width: 44, height: 22)
                    .background(Theme.live, in: Capsule())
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
                    // Rex 顶右图标排（退修1）：高频项从更多菜单提升，窄屏收回更多不挤标题
                    Text(statusText).font(.caption2.monospacedDigit()).lineLimit(1)
                        .frame(width: 104, height: 24)
                        .background(.ultraThinMaterial, in: Capsule()).foregroundStyle(.white)
                    glassButton("captions.bubble") { onInteract(); onPanel("tracks") }
                        .accessibilityLabel("字幕音轨")
                    glassButton("arrow.up.left.and.arrow.down.right") { onInteract(); onFullscreen() }
                        .accessibilityLabel("全屏旋转")
                    glassButton("pip.enter") { onInteract(); coordinator.startPictureInPicture() }
                        .opacity(coordinator.pipSupported ? 1 : 0.35)
                        .disabled(coordinator.pipSupported == false)
                        .accessibilityLabel("画中画")
                }
                KernelAirPlayButton().frame(width: 44, height: 44)
                    .accessibilityLabel("AirPlay 投屏")
                Button { onInteract(); onPanel("danmaku") } label: {
                    Text("弹").font(.headline.bold()).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().fill(Theme.accent.opacity(danmakuOn ? 0.85 : 0)))
                        .overlay(Circle().stroke(danmakuOn ? Theme.accent : .white.opacity(0.25),
                                                 lineWidth: danmakuOn ? 1.5 : 0.5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("弹幕")
                .accessibilityAddTraits(danmakuOn ? .isSelected : [])
                Menu {
                    Button { onInteract(); onPanel("kernel") } label: {
                        Label("内核：\(kernel == "auto" ? "自动" : kernel == "aether" ? "Aether" : kernel == "fsplayer" ? "FSPlayer" : kernel == "remux" ? "重封装" : kernel == "avplayer" ? "AVPlayer" : kernel)", systemImage: "cpu")
                    }
                    Button { onInteract(); coordinator.aspectFill.toggle(); UserDefaults.standard.set(coordinator.aspectFill, forKey: SettingsKey.aspectFill) } label: {
                        Label(coordinator.aspectFill ? "画面：填充" : "画面：适应", systemImage: "aspectratio")
                    }
                    Button { onInteract(); onPanel("skip") } label: {
                        Label("跳过片头 / 片尾", systemImage: "forward.end")
                    }
                    Toggle(isOn: $autoSkip) { Label("自动跳过片头片尾", systemImage: "wand.and.stars") }
                    Toggle(isOn: $preloadNext) { Label("下一集预加载", systemImage: "arrow.down.circle") }
                    Button { onInteract(); onFullscreen() } label: {
                        Label("全屏 / 旋转", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    Button { onInteract(); onRotate() } label: {
                        Label("旋转画面", systemImage: "rotate.right")
                    }
                    Button { onInteract(); onPanel("tracks") } label: {
                        Label("字幕 / 音轨", systemImage: "captions.bubble")
                    }
                    Button { onInteract(); onPanel("info") } label: {
                        Label("播放信息", systemImage: "info.circle")
                    }
                    if coordinator.pipSupported {
                        Button { onInteract(); coordinator.startPictureInPicture() } label: {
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
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("更多")
            }
        }
        .frame(height: 44)
        // 横向安全区与 Aether 页同公式 max(12, safeArea+4)，横屏刘海侧不贴边
        .padding(.leading, max(12, windowSafeArea.left + 4))
        .padding(.trailing, max(12, windowSafeArea.right + 4))
        .padding(.top, topInset)
        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                removal: .move(edge: .top).combined(with: .opacity)))
    }

    private var centerControls: some View {
        HStack(spacing: 36) {
            glassButton("gobackward") {
                    onInteract()
                    coordinator.seek(time: TimeInterval(max(0, coordinator.currentTime - seekSeconds)))
                }
                .opacity(showShortcuts && isLive == false ? 1 : 0)
                .disabled(showShortcuts == false || isLive)
                .accessibilityHidden(showShortcuts == false || isLive)
            Button {
                onInteract()
                if coordinator.isPaused { coordinator.play() }
                else { coordinator.pause() }
            } label: {
                Image(systemName: coordinator.isPaused ? "play.fill" : "pause.fill")
                    .font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(coordinator.isPaused ? "播放" : "暂停")
            .buttonStyle(PressableButtonStyle())
            glassButton("goforward") {
                    onInteract()
                    coordinator.seek(time: TimeInterval(coordinator.currentTime + seekSeconds))
                }
                .opacity(showShortcuts && isLive == false ? 1 : 0)
                .disabled(showShortcuts == false || isLive)
                .accessibilityHidden(showShortcuts == false || isLive)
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
            .buttonStyle(PressableButtonStyle())
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("本集不再提示")
        }
        .padding(.horizontal, 16).padding(.bottom, 4)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
    // Rex 底右文字钮：粗体白字无胶囊底，选中 accent 字色，禁用变暗不移位
    private func textButton(_ label: String, width: CGFloat, selected: Bool = false,
                            enabled: Bool = true) -> some View {
        Text(label).font(.headline.bold())
            .foregroundStyle(selected ? Theme.accent : .white)
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: width, height: 36)
            .background(.ultraThinMaterial, in: Capsule()) // 底栏文字钮毛玻璃胶囊三内核统一（退修）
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
                let total = max(1, knownTotal)
                let frac = knownTotal > 0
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
                        guard knownTotal > 0 else { return }
                        // 预览与松手落点同钳已产出范围：旧版预览可拖到
                        // totalTime、松手被 seek 钳回已产出边缘，预览骗人
                        let end = coordinator.seekableEnd
                        let cap = end > 0 ? min(total, max(0, end - 1)) : total
                        scrubTime = min(cap, max(0, Double(v.location.x / max(geo.size.width, 1)) * total))
                    }
                    .onEnded { _ in
                        if let target = scrubTime {
                            coordinator.seek(time: target)
                            scrubTime = nil
                        }
                    })
                .overlay(alignment: .topLeading) {
                    if let s = scrubTime {
                        Text("\(fmt(Int(s))) / \(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")")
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
            Text(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")
                .font(.caption.monospacedDigit()).foregroundStyle(.white)
                .lineLimit(1).frame(width: 56, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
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
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(coordinator.isPaused ? "播放" : "暂停")
            Button { onInteract(); onNext?() } label: {
                Image(systemName: "forward.end.fill").font(.title3).foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .opacity(onNext != nil && !isLive ? 1 : 0.35)
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(onNext == nil || isLive)
            .accessibilityLabel("下一集")
            Spacer(minLength: 8)
            Button { onInteract(); openPanelKind = openPanelKind == "variants" ? nil : "variants"; onPanel("variants") } label: {
                textButton(hasVariants ? variantLabel : "清晰度", width: 72, selected: openPanelKind == "variants", enabled: hasVariants)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(hasVariants == false)
            Button { onInteract(); openPanelKind = openPanelKind == "episodes" ? nil : "episodes"; onPanel("episodes") } label: {
                textButton("选集", width: 52, selected: openPanelKind == "episodes", enabled: hasEpisodes && !isLive)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(hasEpisodes == false || isLive)
            Button { onInteract(); setSpeed(!showSpeed) } label: {
                textButton(coordinator.rate == 1 ? "倍速" : String(format: "%.2gx", coordinator.rate),
                           width: 60, selected: showSpeed || coordinator.rate != 1, enabled: !isLive)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(isLive)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    // 倍速面板照 Rex：右侧竖列贴边毛玻璃（弃居中网格），选中 accent+勾
    private var speedPopover: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 2) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { r in
                    Button {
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
                        .foregroundStyle(coordinator.rate == r ? Theme.accent : .white)
                        .padding(.horizontal, 14).frame(width: 116, height: 38)
                        .background(coordinator.rate == r ? Color.white.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
            .padding(8)
        }
        .frame(width: 132)
        .frame(maxHeight: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }

    private func setSpeed(_ open: Bool) {
        withAnimation(Theme.Motion.base) { showSpeed = open }
    }

    private var windowSafeArea: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first?.windows.first?.safeAreaInsets ?? .zero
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
            Image(systemName: icon).font(.headline).foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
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
