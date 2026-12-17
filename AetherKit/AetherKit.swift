@_implementationOnly import AetherEngine
import SwiftUI

public struct AetherTrialView: View {
    let url: URL
    let headers: [String: String]
    @State private var engine: AetherEngine?
    @State private var failed = false
    public init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }
    public var body: some View {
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
            if failed {
                Text("Aether 加载失败").foregroundStyle(.white)
            }
        }
        .onAppear { if engine == nil { engine = try? AetherEngine() } }
        .onDisappear { engine?.stop() }
    }
}
