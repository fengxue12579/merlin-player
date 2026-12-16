import SwiftUI
import KSPlayer

struct RexOverlay: View {
    @ObservedObject var coordinator: KSVideoPlayer.Coordinator
    // timemodel 是 Coordinator 里的嵌套 ObservableObject，非 @Published，
    // 只观察 coordinator 时时间变化不触发刷新（进度条不动的根因），必须单独观察。
    @ObservedObject var timemodel: ControllerTimeModel
    let title: String
    @Binding var kernel: String
    var onClose: () -> Void
    var onFullscreen: () -> Void
    var onInteract: () -> Void = {}
    // Rex 式面板入口：episodes / variants / danmaku / tracks
    var onPanel: (String) -> Void = { _ in }
    var hasEpisodes = false
    var hasVariants = false
    var variantLabel = "清晰度"
    var onNext: (() -> Void)? = nil
    @State private var rate: Float = 1.0
    // 拖动进度条时只更新本地预览值，松手才 seek 一次。
    // 旧写法 Binding.set 里直接 seek，拖动中每变一次就触发一次
    // avformat_seek_file+flush+重新拉分片，长跳时反复重拉、转很久。
    @State private var scrubTime: Double? = nil
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("seekSeconds") private var seekSeconds = 15

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                glassButton("xmark") { onClose() }
                Text(title).font(.headline).foregroundStyle(.white).lineLimit(1)
                Spacer()
                if let info = infoText {
                    Text(info).font(.caption2.monospacedDigit())
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .foregroundStyle(.white)
                }
                glassButton("text.bubble") { onInteract(); onPanel("danmaku") }
                glassButton("captions.bubble") { onInteract(); onPanel("tracks") }
                Text(clockText).font(.subheadline.monospacedDigit()).foregroundStyle(.white)
            }
            .padding(.horizontal, 16).padding(.top, 12)
            Spacer()
            HStack(spacing: 36) {
                if showShortcuts {
                    glassButton("gobackward") {
                        onInteract()
                        coordinator.seek(time: TimeInterval(max(0, timemodel.currentTime - seekSeconds)))
                    }
                }
                Button {
                    onInteract()
                    if coordinator.state == .paused { coordinator.playerLayer?.play() }
                    else { coordinator.playerLayer?.pause() }
                } label: {
                    Image(systemName: coordinator.state == .paused ? "play.fill" : "pause.fill")
                        .font(.largeTitle).foregroundStyle(.white)
                        .frame(width: 72, height: 72)
                        .background(.ultraThinMaterial, in: Circle())
                }
                if showShortcuts {
                    glassButton("goforward") {
                        onInteract()
                        coordinator.seek(time: TimeInterval(timemodel.currentTime + seekSeconds))
                    }
                }
            }
            Spacer()
            VStack(spacing: 8) {
                Slider(value: Binding(
                    get: { scrubTime ?? Double(timemodel.currentTime) },
                    set: { scrubTime = $0 }),
                       in: 0...max(1, Double(timemodel.totalTime)),
                       onEditingChanged: { editing in
                           onInteract()
                           if !editing, let target = scrubTime {
                               coordinator.seek(time: target)
                               scrubTime = nil
                           }
                       })
                .tint(.white)
                HStack {
                    Text(fmt(Int(scrubTime ?? Double(timemodel.currentTime)))).font(.caption.monospacedDigit())
                    Spacer()
                    Text(fmt(timemodel.totalTime)).font(.caption.monospacedDigit())
                }.foregroundStyle(.white)
            }.padding(.horizontal, 16)
            HStack(spacing: 10) {
                Menu {
                    Button("自动") { onInteract(); kernel = "auto" }
                    Button("AVPlayer") { onInteract(); kernel = "avplayer" }
                    Button("FFmpeg") { onInteract(); kernel = "ffmpeg" }
                } label: { pill(kernel == "auto" ? "自动" : kernel == "avplayer" ? "AV" : "FF") }
                Menu {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0], id: \.self) { r in
                        Button("\(r == 1.0 ? "1" : String(r))×") {
                            onInteract()
                            rate = Float(r)
                            coordinator.playbackRate = Float(r)
                        }
                    }
                } label: { pill(rate == 1 ? "倍速" : "\(rate)×") }
                Button { onInteract(); coordinator.isScaleAspectFill.toggle() } label: {
                    pill(coordinator.isScaleAspectFill ? "填充" : "适应")
                }
                if hasVariants {
                    Button { onInteract(); onPanel("variants") } label: { pill(variantLabel) }
                }
                if hasEpisodes {
                    Button { onInteract(); onPanel("episodes") } label: { pill("选集") }
                }
                if let onNext {
                    Button { onInteract(); onNext() } label: { pill("下一集") }
                }
                Spacer()
                glassButton("arrow.up.left.and.arrow.down.right") { onInteract(); onFullscreen() }
            }
            .padding(.horizontal, 16).padding(.bottom, 14)
        }
        .background(
            LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.45)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
    }

    private var clockText: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }
    // Rex 信息胶囊：分辨率档位 + 实时视频码率（拿不到就不显示，不编）
    private var infoText: String? {
        guard let player = coordinator.playerLayer?.player else { return nil }
        var parts: [String] = []
        let size = player.naturalSize
        if size.height >= 2000 { parts.append("4K") }
        else if size.height >= 1000 { parts.append("1080P") }
        else if size.height >= 700 { parts.append("720P") }
        else if size.height > 0 { parts.append("\(Int(size.width))×\(Int(size.height))") }
        if let br = player.dynamicInfo?.videoBitrate, br > 0 {
            parts.append(String(format: "%.1f Mbps", Double(br) / 1_000_000))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func fmt(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }
    private func pill(_ text: String) -> some View {
        Text(text).font(.subheadline.bold()).foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 0.5))
    }

    private func glassButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.headline).foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
        }
    }
}
