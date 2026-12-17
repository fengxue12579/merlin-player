@_implementationOnly import AetherEngine
import SwiftUI
import UIKit

struct AetherTrialView: View {
    let url: URL
    let headers: [String: String]
    @Environment(\.dismiss) private var dismiss
    @State private var engine: AetherEngine?
    @State private var failed = false
    @State private var playing = true
    @State private var showControls = true
    @State private var pos: Double = 0
    @State private var dur: Double = 0
    @State private var scrubbing = false
    init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }
    var body: some View {
        ZStack {
            Color.black
            if let engine {
                AetherPlayerSurface(engine: engine)
                    .task(id: url) {
                        do {
                            try await engine.load(url: url, options: .init(httpHeaders: headers))
                        } catch is CancellationError {
                        } catch {
                            failed = true
                        }
                    }
            }
            Color.clear.contentShape(Rectangle())
                .onTapGesture { showControls.toggle() }
            if failed {
                Text("Aether 加载失败").foregroundStyle(.white)
            }
            if showControls {
                VStack {
                    HStack {
                        Button { engine?.stop(); dismiss() } label: {
                            Image(systemName: "xmark").font(.title3.bold()).foregroundStyle(.white)
                                .padding(10).background(.black.opacity(0.45), in: Circle())
                        }
                        Spacer()
                        Button {
                            let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
                            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right").foregroundStyle(.white)
                                .padding(10).background(.black.opacity(0.45), in: Circle())
                        }
                    }
                    Spacer()
                    HStack(spacing: 16) {
                        Button {
                            if playing { engine?.pause() } else { engine?.play() }
                            playing.toggle()
                        } label: {
                            Image(systemName: playing ? "pause.fill" : "play.fill")
                                .font(.title2).foregroundStyle(.white)
                        }
                        Text(fmt(pos)).font(.caption).foregroundStyle(.white)
                        Slider(value: $pos, in: 0...max(dur, 1)) { editing in
                            scrubbing = editing
                            if !editing, let engine {
                                let target = pos; Task { await engine.seek(to: target) }
                            }
                        }
                        Text(fmt(dur)).font(.caption).foregroundStyle(.white)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
                }
                .padding()
            }
        }
        .onAppear { if engine == nil { engine = try? AetherEngine() } }
        .onDisappear { engine?.stop() }
        .task {
            while !Task.isCancelled {
                if let engine, !scrubbing {
                    pos = engine.currentTime
                    dur = engine.duration
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
    private func fmt(_ s: Double) -> String {
        let t = Int(s.isFinite ? max(s, 0) : 0)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

public func makeAetherTrialView(url: URL, headers: [String: String]) -> AnyView {
    AnyView(AetherTrialView(url: url, headers: headers))
}
