
import SwiftUI
import KSPlayer

struct RexOverlay: View {
    @ObservedObject var coordinator: KSVideoPlayer.Coordinator
    let title: String
    @Binding var kernel: String
    var onClose: () -> Void
    var onFullscreen: () -> Void
    @State private var showRate = false
    @State private var rate: Float = 1.0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                glassButton("xmark") { onClose() }
                Text(title).font(.headline).foregroundStyle(.white).lineLimit(1)
                Spacer()
                glassButton("house") { onClose() }
            }
            .padding(.horizontal, 16).padding(.top, 12)
            Spacer()
            Button {
                if coordinator.state == .paused { coordinator.playerLayer?.play() }
                else { coordinator.playerLayer?.pause() }
            } label: {
                Image(systemName: coordinator.state == .paused ? "play.fill" : "pause.fill")
                    .font(.largeTitle).foregroundStyle(.white)
                    .frame(width: 72, height: 72)
                    .background(.ultraThinMaterial, in: Circle())
            }
            Spacer()
            VStack(spacing: 8) {
                Slider(value: Binding(
                    get: { Double(coordinator.timemodel.currentTime) },
                    set: { coordinator.seek(time: $0) }),
                       in: 0...max(1, Double(coordinator.timemodel.totalTime)))
                .tint(.white)
                HStack {
                    Text(fmt(coordinator.timemodel.currentTime)).font(.caption.monospacedDigit())
                    Spacer()
                    Text(fmt(coordinator.timemodel.totalTime)).font(.caption.monospacedDigit())
                }.foregroundStyle(.white)
            }.padding(.horizontal, 16)
            HStack(spacing: 10) {
                Menu {
                    Button("自动") { kernel = "auto" }
                    Button("AVPlayer") { kernel = "avplayer" }
                    Button("FFmpeg") { kernel = "ffmpeg" }
                } label: { pill(kernel == "auto" ? "自动" : kernel == "avplayer" ? "AV" : "FF") }
                Menu {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0], id: \.self) { r in
                        Button("\(r == 1.0 ? "1" : String(r))×") {
                            rate = Float(r)
                            coordinator.playbackRate = Float(r)
                        }
                    }
                } label: { pill(rate == 1 ? "倍速" : "\(rate)×") }
                Button { coordinator.isScaleAspectFill.toggle() } label: {
                    pill(coordinator.isScaleAspectFill ? "填充" : "适应")
                }
                Spacer()
                glassButton("arrow.up.left.and.arrow.down.right") { onFullscreen() }
            }
            .padding(.horizontal, 16).padding(.bottom, 14)
        }
        .background(
            LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.45)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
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
