import Foundation
import SwiftUI

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var poster: String?
    var date: Date
    var progressKey: String?
    var moduleId: String?
    var itemId: String?
    var itemRef: JSONValue?
}

@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()
    @Published var entries: [HistoryEntry] = []
    private let key = "history.entries.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            entries = list
        }
    }
    func record(id: String, title: String, poster: String?, progressKey: String?, moduleId: String? = nil, itemId: String? = nil, itemRef: JSONValue? = nil) {
        entries.removeAll { $0.id == id }
        entries.insert(HistoryEntry(id: id, title: title, poster: poster,
                                   date: Date(), progressKey: progressKey, moduleId: moduleId, itemId: itemId, itemRef: itemRef), at: 0)
        entries = Array(entries.prefix(100))
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    func progressSeconds(_ e: HistoryEntry) -> Int? {
        guard let k = e.progressKey,
              let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int]
        else { return nil }
        return dict[k]
    }
}

struct HistoryView: View {
    @ObservedObject var store = HistoryStore.shared
    @EnvironmentObject var modules: ModuleStore
    var body: some View {
        List(store.entries) { e in
            if let mid = e.moduleId, let iid = e.itemId,
               let m = modules.modules.first(where: { $0.id == mid }) {
                NavigationLink { DetailView(module: m, item: { var it = Item(id: iid, title: e.title, poster: e.poster); it.ref = e.itemRef; return it }()) } label: { row(e) }
            } else { row(e) }
        }
        .overlay {
            if store.entries.isEmpty {
                Text("还没有观看记录").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("历史记录")
        .navigationBarTitleDisplayMode(.inline)
    }
    @ViewBuilder private func row(_ e: HistoryEntry) -> some View {
        HStack(spacing: 12) {
            PosterImage(urlString: e.poster).frame(width: 46, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(e.title).font(.subheadline.bold()).lineLimit(2)
                Text(e.date, style: .relative).font(.caption).foregroundStyle(.secondary)
                if let s = store.progressSeconds(e), s > 0 {
                    Text("看到 \(s / 60):\(String(format: "%02d", s % 60))")
                        .font(.caption).foregroundStyle(Theme.accent)
                }
            }
        }
    }
}
