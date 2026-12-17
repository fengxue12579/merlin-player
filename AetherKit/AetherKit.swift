@_implementationOnly import AetherEngine
import SwiftUI
import UIKit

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
    @State private var didStart = false
    @State private var didEnd = false
    @State private var hideTask: Task<Void, Never>? = nil
    @State private var rate: Float = 1
    @State private var engine: AetherEngine?
    @State private var failed = false
    @State private var failMsg = ""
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
                            failMsg = String(describing: error)
                        }
                    }
            }
            if failed {
                VStack(spacing: 12) {
                    Text("Aether 加载失败").foregroundStyle(.white)
                    Text(failMsg).font(.caption).foregroundStyle(.gray).multilineTextAlignment(.center).padding(.horizontal)
                    Button("切 FFmpeg 播放") { onKernel?("ffmpeg") }.foregroundStyle(.white)
                }
            } else if dur == 0 {
                ProgressView().tint(.white).scaleEffect(1.5)
            }
            if showControls {
                VStack {
                    HStack {
                        Button { engine?.stop(); onClose() } label: {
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
                            Button("✓ Aether") {}
                            Button("FFmpeg") { onKernel?("ffmpeg") }
                            Button("AVPlayer") { onKernel?("avplayer") }
                        } label: { Text("内核").foregroundStyle(.white).fixedSize() }
                        Menu(String(format: "%.2gx", rate)) {
                            ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { r in
                                Button(String(format: "%.2gx", r)) { rate = r; engine?.setRate(r) }
                            }
                        }.foregroundStyle(.white)
                        if let onNext {
                            Button { onNext() } label: { Image(systemName: "forward.end.fill").foregroundStyle(.white) }
                        }
                        Button {
                            onFullscreen()
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right").foregroundStyle(.white)
                                .padding(10).background(.ultraThinMaterial, in: Circle())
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
                        Button { if let engine { let target = max(pos - 15, 0); Task { await engine.seek(to: target) } } } label: { Image(systemName: "gobackward.15").foregroundStyle(.white) }
                        Button { if let engine { let target = pos + 15; Task { await engine.seek(to: target) } } } label: { Image(systemName: "goforward.15").foregroundStyle(.white) }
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
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .padding()
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showControls)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { v in
            if abs(v.translation.width) > abs(v.translation.height), let engine {
                let target = max(pos + Double(v.translation.width) / 5, 0)
                Task { await engine.seek(to: target) }
            }
        })
        .simultaneousGesture(TapGesture(count: 2).onEnded { if playing { engine?.pause() } else { engine?.play() }; playing.toggle() })
        .simultaneousGesture(TapGesture().onEnded { showControls.toggle(); scheduleHide() })
        .onAppear { if engine == nil { engine = try? AetherEngine() } }
        .onDisappear { engine?.stop() }
        .task {
            while !Task.isCancelled {
                if let engine, !scrubbing {
                    pos = engine.currentTime
                    dur = engine.duration
                    onTime?(pos)
                    if !didStart && dur > 0 {
                        didStart = true
                        if startAt > 5 && startAt < dur - 10 { await engine.seek(to: startAt) }
                    }
                    if !didEnd && dur > 0 && pos >= dur - 1 {
                        didEnd = true
                        onNext?()
                    }
                    dur = engine.duration
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { showControls = false }
        }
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
                                onNext: (() -> Void)? = nil, onKernel: ((String) -> Void)? = nil, onTime: ((Double) -> Void)? = nil, startAt: Double = 0) -> AnyView {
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
    v.onKernel = onKernel
    v.onTime = onTime
    v.startAt = startAt
    return AnyView(v)
}
