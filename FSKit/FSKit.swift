import SwiftUI
import UIKit
@_implementationOnly import FSPlayer

// FSPlayer spike 隔离层（同 AetherKit 形态）：App 侧只见工厂函数，
// FSPlayer 的 FFmpeg 与 Aether 改名库分 framework 共存，spike 验链接/起播。
@MainActor public func makeFSPlayerTrialView(url: URL, headers: [String: String],
                                             title: String,
                                             isLive: Bool,
                                             startAt: Double,
                                             onClose: @escaping () -> Void,
                                             onKernel: @escaping (String) -> Void,
                                             onTime: @escaping (Double) -> Void) -> AnyView {
    AnyView(FSPlayerTrialView(url: url, headers: headers, title: title, isLive: isLive,
                              startAt: startAt, onClose: onClose, onKernel: onKernel, onTime: onTime))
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
    @State private var playing = true
    @State private var pos: Double = 0
    @State private var dur: Double = 0
    @State private var showKernel = false
    @State private var holder = FSPlayerHolder()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            FSPlayerSurface(holder: holder, url: url, headers: headers, isLive: isLive, startAt: startAt)
                .ignoresSafeArea()
            VStack {
                HStack(spacing: 12) {
                    Button { holder.shutdown(); onClose() } label: {
                        Image(systemName: "xmark").font(.headline).foregroundStyle(.white)
                            .padding(10).background(.ultraThinMaterial, in: Circle())
                    }
                    Text(title).font(.subheadline.bold()).foregroundStyle(.white).lineLimit(1)
                    Spacer()
                    Text("FSPlayer").font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(.horizontal, 16).padding(.top, 12)
                Spacer()
                HStack(spacing: 14) {
                    Button {
                        playing.toggle()
                        if playing { holder.player?.play() } else { holder.player?.pause() }
                    } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .foregroundStyle(.white).padding(12)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    Text(isLive ? "直播" : "\(fmt(pos)) / \(fmt(dur))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.white)
                    Spacer()
                    Button("内核") { showKernel = true }
                        .font(.subheadline.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(.horizontal, 16).padding(.bottom, 20)
            }
        }
        .confirmationDialog("切换内核", isPresented: $showKernel, titleVisibility: .visible) {
            Button("Aether") { holder.shutdown(); onKernel("aether") }
            Button("重封装") { holder.shutdown(); onKernel("remux") }
            Button("AVPlayer") { holder.shutdown(); onKernel("avplayer") }
            Button("取消", role: .cancel) {}
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if let p = holder.player {
                    pos = p.currentPlaybackTime
                    dur = p.duration
                    playing = p.isPlaying()
                    onTime(pos)
                }
            }
        }
        .onDisappear { holder.shutdown() }
    }

    private func fmt(_ t: Double) -> String {
        guard t.isFinite, t > 0 else { return "0:00" }
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

private final class FSPlayerHolder {
    var player: FSPlayer?
    func shutdown() {
        player?.stop()
        player?.shutdown()
        player = nil
    }
}

private struct FSPlayerSurface: UIViewRepresentable {
    let holder: FSPlayerHolder
    let url: URL
    let headers: [String: String]
    let isLive: Bool
    let startAt: Double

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
        if isLive {
            options.setPlayerOptionIntValue(1, forKey: "infbuf")
        }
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
        player.prepareToPlay()
        if startAt > 5, !isLive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak player] in
                player?.currentPlaybackTime = startAt
            }
        }
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {}
}
