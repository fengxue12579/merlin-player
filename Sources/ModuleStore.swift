import Foundation
import Combine

@MainActor
final class ModuleStore: ObservableObject {
    @Published var modules: [JSModule] = []
    private let key = "modules.v1"

    init() { load() }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([JSModule].self, from: data) else { return }
        modules = list
    }
    private func save() {
        if let data = try? JSONEncoder().encode(modules) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    func upsert(_ m: JSModule) {
        if let i = modules.firstIndex(where: { $0.id == m.id }) {
            modules[i] = m
        } else {
            modules.append(m)
        }
        save()
    }
    func remove(_ m: JSModule) {
        modules.removeAll { $0.id == m.id }
        save()
    }

    func importCode(_ code: String, sourceURL: String?) async throws -> JSModule {
        let probe = JSModule(id: "probe", name: "probe", version: "0", icon: nil, code: code, sourceURL: sourceURL)
        let meta = try await JSModuleHost(module: probe).meta()
        let m = JSModule(id: meta.id, name: meta.name, version: meta.version,
                         icon: meta.icon, code: code, sourceURL: sourceURL)
        upsert(m)
        return m
    }
    func importURL(_ urlString: String) async throws -> JSModule {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw JSError.message("链接无效")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let code = String(data: data, encoding: .utf8), !code.isEmpty else {
            throw JSError.message("下载内容为空")
        }
        return try await importCode(code, sourceURL: urlString)
    }
}
