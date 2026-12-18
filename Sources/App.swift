import SwiftUI
import UIKit
import AetherKit
import UniformTypeIdentifiers
import KSPlayer
import WebKit

// MARK: - 主题
enum Theme {
    static let bg = Color(red: 0.96, green: 0.96, blue: 0.98)
    static let card = Color.white
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)
    static let gradient = LinearGradient(
        colors: [Color(red: 0.55, green: 0.35, blue: 0.98),
                 Color(red: 0.25, green: 0.55, blue: 0.98)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
}

// 按压反馈：缩放 + 轻触觉。卡片/chip/播放按钮/控制层共用，替代 .plain 无反馈。
struct PressableButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.96
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
    }
}

// 简介展开：3 行截断 + 展开/收起，高度动画。TMDB/Emby/猫源/Hamo 详情共用。
struct ExpandableText: View {
    let text: String
    var color: Color = .primary
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.subheadline).foregroundStyle(color)
                .lineLimit(expanded ? nil : 3)
            if text.count > 90 {
                Button(expanded ? "收起" : "展开") {
                    withAnimation(.easeInOut(duration: 0.25)) { expanded.toggle() }
                }
                .font(.subheadline.bold())
                .buttonStyle(PressableButtonStyle())
            }
        }
    }
}

@main
struct MerlinPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = ModuleStore()
    @StateObject private var embyStore = EmbyStore()
    init() {
        KSOptions.firstPlayerType = KSMEPlayer.self
        KSOptions.secondPlayerType = KSAVPlayer.self
    }
    var body: some Scene {
        WindowGroup {
            RootView()
                .task { CatNode.shared.startIfDownloaded() }
                .environmentObject(store)
                .environmentObject(embyStore)
                .preferredColorScheme(.light)
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @State private var showImport = false
    @State private var showAddEmby = false
    @State private var showAddCat = false
    @State private var showGlobalSearch = false
    @State private var configModule: JSModule?
    @AppStorage("catBase") private var catBase = ""

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if store.modules.isEmpty && embyStore.servers.isEmpty && catBase.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                            GridItem(.flexible(), spacing: 14)],
                                  spacing: 14) {
                            ForEach(store.modules) { m in
                                NavigationLink(value: m) { ModuleCard(module: m) }
                                    .buttonStyle(PressableButtonStyle())
                                    .contextMenu {
                                        if m.configSchemaJSON != nil {
                                            Button { configModule = m } label: {
                                                Label("模块配置", systemImage: "slider.horizontal.3")
                                            }
                                        }
                                        Button(role: .destructive) { store.remove(m) } label: {
                                            Label("删除模块", systemImage: "trash")
                                        }
                                    }
                            }
                            if !catBase.isEmpty {
                                NavigationLink { CatHomeView(base: catBase) } label: {
                                    VStack(alignment: .leading, spacing: 10) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 14)
                                                .fill(Theme.gradient.opacity(0.85))
                                                .frame(height: 72)
                                            Image(systemName: "cat.fill")
                                                .font(.title).foregroundStyle(.white.opacity(0.9))
                                        }
                                        Text("猫源").font(.headline).lineLimit(1)
                                        Text(catBase).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    .padding(12)
                                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button(role: .destructive) { catBase = "" } label: {
                                        Label("删除猫源", systemImage: "trash")
                                    }
                                }
                            }
                            ForEach(embyStore.servers) { server in
                                NavigationLink(value: server) { EmbyCard(server: server) }
                                    .buttonStyle(PressableButtonStyle())
                                    .contextMenu {
                                        Button(role: .destructive) { embyStore.remove(server) } label: {
                                            Label("删除服务器", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .navigationTitle("媒体库")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { showImport = true } label: { Label("添加模块", systemImage: "puzzlepiece.extension") }
                        Button { showAddEmby = true } label: { Label("添加 Emby", systemImage: "server.rack") }
                        Button { showAddCat = true } label: { Label("添加猫源", systemImage: "cat") }
                        Button { showGlobalSearch = true } label: { Label("全局搜索", systemImage: "magnifyingglass") }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Theme.gradient)
                    }
                }
            }
            .navigationDestination(for: JSModule.self) { m in
                ModuleHomeView(module: m)
            }
            .navigationDestination(for: EmbyServer.self) { server in
                EmbyHomeView(server: server)
            }
            .sheet(isPresented: $showImport) { ImportView() }
            .sheet(isPresented: $showAddEmby) { AddEmbyView() }
            .sheet(isPresented: $showAddCat) { AddCatView() }
            .sheet(isPresented: $showGlobalSearch) { GlobalSearchView() }
            .sheet(item: $configModule) { m in ModuleConfigView(module: m) }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "play.rectangle.on.rectangle.fill")
                .font(.system(size: 56))
                .foregroundStyle(Theme.gradient)
            Text("媒体库是空的").font(.title3.bold())
            Text("添加 Hamo 协议 JS 模块或 Emby 服务器，\n用 KSPlayer 内核播放")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button { showImport = true } label: {
                Text("导入模块")
                    .font(.headline)
                    .padding(.horizontal, 28).padding(.vertical, 12)
                    .background(Theme.gradient, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .padding()
    }
}

struct ModuleCard: View {
    let module: JSModule
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Theme.gradient.opacity(0.85))
                    .frame(height: 72)
                if let icon = module.icon, let url = URL(string: icon) {
                    AsyncImage(url: url, transaction: Transaction(animation: .easeIn(duration: 0.3))) { phase in
                        if let img = phase.image {
                            img.resizable().scaledToFill().transition(.opacity)
                        } else { Color.clear }
                    }
                    .frame(height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    Image(systemName: "film.fill")
                        .font(.title)
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            Text(module.name).font(.headline).lineLimit(1)
            Text("v\(module.version)").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.08)))
    }
}

struct ImportView: View {
    @EnvironmentObject var store: ModuleStore
    @Environment(\.dismiss) var dismiss
    @State private var urlText = ""
    @State private var busy = false
    @State private var error: String?
    @State private var showFile = false
    @State private var pasteText = ""

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 18) {
                    Text("从直链导入").font(.headline)
                    TextField("https://…/module.js", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(14)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
                    Button {
                        Task { await importURL() }
                    } label: {
                        HStack {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? "导入中…" : "导入")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                    }
                    .disabled(busy || urlText.isEmpty)
                    Button { showFile = true } label: {
                        Label("从文件导入", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
                    }
                    Text("粘贴代码导入").font(.headline)
                    TextEditor(text: $pasteText)
                        .frame(height: 90)
                        .padding(8)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
                        .scrollContentBackground(.hidden)
                    Button {
                        Task { await importPaste() }
                    } label: {
                        Text("导入粘贴的代码").font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .disabled(busy || pasteText.isEmpty)
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                    Spacer()
                }
                .padding(20)
            }
            .navigationTitle("导入模块")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .sheet(isPresented: $showFile) {
                DocumentPicker { url in
                    Task { await importFile(url) }
                }
            }
        }
    }

    private func importURL() async {
        busy = true; error = nil
        do {
            _ = try await store.importURL(urlText)
            dismiss()
        } catch { self.error = error.localizedDescription }
        busy = false
    }
    private func importPaste() async {
        busy = true; error = nil
        do {
            _ = try await store.importCode(pasteText, sourceURL: nil)
            dismiss()
        } catch { self.error = error.localizedDescription }
        busy = false
    }
    private func importFile(_ url: URL) async {
        busy = true; error = nil
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let code = try String(contentsOf: url, encoding: .utf8)
            _ = try await store.importCode(code, sourceURL: nil)
            dismiss()
        } catch { self.error = error.localizedDescription }
        busy = false
    }
}

// MARK: - 模块首页
struct ModuleHomeView: View {
    let module: JSModule
    var initialKeyword: String = ""
    @State private var categories: [Category] = []
    @State private var selected: Category?
    @State private var items: [Item] = []
    @State private var page = 1
    @State private var filters: [String: String] = [:]
    @State private var loading = false
    @State private var error: String?
    @State private var keyword = ""
    @State private var searching = false
    @State private var hasMore = true
    @State private var generation = 0
    @State private var homeMode = true
    @Namespace private var chipNS

    private var host: JSModuleHost { JSModuleHost(module: module) }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                if !categories.isEmpty && !searching {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(categories) { c in
                                chip(c.name, active: selected?.id == c.id, slideId: "chip-cat") {
                                    selected = c
                                    filters = [:]
                                    Task { await loadCategory(reset: true) }
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                    }
                    if let f = selected?.filters, !f.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(f) { filter in
                                HStack(alignment: .center, spacing: 8) {
                                    Text(filter.name).font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 44, alignment: .leading)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(filter.options) { opt in
                                                chip(opt.name, active: (filters[filter.key] ?? "") == opt.value, slideId: "chip-\(filter.key)") {
                                                    filters[filter.key] = opt.value
                                                    Task { await loadCategory(reset: true) }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 10)
                    }
                }
                if loading && items.isEmpty {
                    Spacer(); ProgressView().controlSize(.large); Spacer()
                } else if let error, items.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal)
                        Button("重试") { Task { await loadHome() } }
                    }
                    Spacer()
                } else {
                    ScrollViewReader { proxy in
                    ScrollView {
                        Color.clear.frame(height: 1).id("top")
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                            GridItem(.flexible(), spacing: 12),
                                            GridItem(.flexible(), spacing: 12)],
                                  spacing: 16) {
                            ForEach(items) { item in
                                NavigationLink {
                                    DetailView(module: module, item: item)
                                } label: { ItemCard(item: item, module: module) }
                                .buttonStyle(PressableButtonStyle())
                                .onAppear {
                                    if item.id == items.last?.id { Task { await loadMore() } }
                                }
                            }
                        }
                        .padding(16)
                        if loading { ProgressView().padding(.bottom, 20) }
                    }
                    .refreshable { await loadHome() }
                    .onChange(of: selected?.id) { _ in
                        withAnimation { proxy.scrollTo("top", anchor: .top) }
                    }
                    }
                }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: items.count)
        .navigationTitle(module.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $keyword, prompt: "搜索")
        .onChange(of: keyword) { newValue in
            if newValue.isEmpty && searching {
                searching = false
                Task { await loadHome() }
            }
        }
        .onSubmit(of: .search) {
            if keyword.isEmpty {
                searching = false
                Task { await loadHome() }
            } else {
                searching = true
                Task { await loadSearch(reset: true) }
            }
        }
                .task {
            if !initialKeyword.isEmpty && items.isEmpty {
                keyword = initialKeyword
                searching = true
                await loadSearch(reset: true)
            } else if items.isEmpty { await loadHome() }
        }
    }

    private func chip(_ title: String, active: Bool, slideId: String, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { action() }
        } label: {
            Text(title)
                .font(.subheadline.weight(active ? .bold : .regular))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background {
                    // 选中高亮在 chip 间滑动（matchedGeometry），同行共用 slideId、行间隔离防串
                    if active {
                        Capsule().fill(Theme.gradient)
                            .matchedGeometryEffect(id: slideId, in: chipNS)
                    } else {
                        Capsule().fill(Color.white.opacity(0.15))
                    }
                }
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(PressableButtonStyle())
    }

    private func loadHome() async {
        generation += 1; let gen = generation
        loading = true; error = nil; searching = false; homeMode = true
        do {
            let r: HomeResult = try await host.call("home", params: ["extra": [:]])
            guard gen == generation else { return }
            categories = r.categories
            items = dedupe(r.items)
            page = 1; hasMore = false
            if selected == nil { selected = r.categories.first }
        } catch { if gen == generation { self.error = error.localizedDescription } }
        if gen == generation { loading = false }
    }
    private func dedupe(_ list: [Item]) -> [Item] {
        var seen = Set<String>(); return list.filter { seen.insert($0.id).inserted }
    }
    private func loadCategory(reset: Bool) async {
        guard let c = selected else { return }
        if reset { page = 1; generation += 1; homeMode = false }
        let gen = generation
        loading = true; error = nil
        do {
            let r: ListResult = try await host.call("category", params: [
                "categoryId": c.id, "page": page, "filters": filters, "extra": [:]])
            guard gen == generation else { return }
            if reset { items = dedupe(r.items); hasMore = !r.items.isEmpty } else {
                let known = Set(items.map { $0.id })
                items += dedupe(r.items).filter { !known.contains($0.id) }
                if r.items.isEmpty { hasMore = false }
            }
            if let cats = r.categories, !cats.isEmpty { categories = cats }
        } catch {
            if gen == generation {
                self.error = error.localizedDescription
                if !reset { page = max(1, page - 1) }
            }
        }
        if gen == generation { loading = false }
    }
    private func loadSearch(reset: Bool) async {
        if reset { page = 1; generation += 1; homeMode = false }
        let gen = generation
        loading = true; error = nil
        do {
            let r: ListResult = try await host.call("search", params: [
                "keyword": keyword, "page": page, "extra": [:]])
            guard gen == generation else { return }
            if reset { items = dedupe(r.items); hasMore = !r.items.isEmpty } else {
                let known = Set(items.map { $0.id })
                items += dedupe(r.items).filter { !known.contains($0.id) }
                if r.items.isEmpty { hasMore = false }
            }
        } catch {
            if gen == generation {
                self.error = error.localizedDescription
                if !reset { page = max(1, page - 1) }
            }
        }
        if gen == generation { loading = false }
    }
    private func loadMore() async {
        if loading || !hasMore { return }
        page += 1
        if searching { await loadSearch(reset: false) }
        else if !homeMode, selected != nil { await loadCategory(reset: false) }
    }
}

struct ItemCard: View {
    let item: Item
    var module: JSModule? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                Color.clear
                    .aspectRatio(min(max(item.aspectRatio ?? 0.72, 0.3), 3.0), contentMode: .fit)
                    .overlay { PosterImage(urlString: item.poster, module: module) }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
                if let status = item.status, !status.isEmpty {
                    Text(status)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            Text(item.title).font(.footnote.weight(.medium)).lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct PosterImage: View {
    static let lazyCache = NSCache<NSString, NSData>()
    static let imageCache = NSCache<NSString, UIImage>()
    static func clearCaches() {
        lazyCache.removeAllObjects()
        imageCache.removeAllObjects()
    }
    let urlString: String?
    var module: JSModule? = nil
    // 图与 URL 绑定存放：cell 复用换 URL 时旧图不串显（只靠 task 里清 nil 会先闪一帧旧图）
    @State private var lazyData: (url: String, data: Data)?
    @State private var decodedImage: (url: String, image: UIImage)?
    var body: some View {
        if let s = urlString, s.hasPrefix("image://"), let module {
            Group {
                if let lazyData, lazyData.url == s, let ui = UIImage(data: lazyData.data) {
                    Image(uiImage: ui).resizable().scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                        .contentShape(Rectangle())
                        .transition(.opacity)
                } else { placeholder }
            }
            .task(id: s) {
                if lazyData?.url != s { lazyData = nil }
                if let cached = Self.lazyCache.object(forKey: s as NSString) {
                    lazyData = (s, cached as Data)
                    return
                }
                struct LazyResult: Codable { var mimeType: String?; var base64: String }
                if let r: LazyResult = try? await JSModuleHost(module: module)
                    .call("lazyImage", params: ["address": s]),
                   let data = Data(base64Encoded: r.base64) {
                    Self.lazyCache.setObject(data as NSData, forKey: s as NSString)
                    // 旧任务迟到回写校验：url 已变或任务已取消不写
                    if !Task.isCancelled, urlString == s { withAnimation(.easeIn(duration: 0.3)) { lazyData = (s, data) } }
                }
            }
        } else if let s = urlString, let parsed = Self.parse(s) {
            // 带防盗链头请求 + 内存缓存。旧版 AsyncImage 剥头直拉，防盗链封面 403，
            // 且无缓存滚动重复解码掉帧。
            Group {
                if let decodedImage, decodedImage.url == s {
                    let ui = decodedImage.image
                    Image(uiImage: ui).resizable().scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                        .contentShape(Rectangle())
                        .transition(.opacity)
                } else { placeholder }
            }
            .task(id: s) {
                if decodedImage?.url != s { decodedImage = nil }
                if let cached = Self.imageCache.object(forKey: s as NSString) {
                    decodedImage = (s, cached)
                    return
                }
                var req = URLRequest(url: parsed.url)
                parsed.headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   (resp as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true,
                   let ui = UIImage(data: data) {
                    Self.imageCache.setObject(ui, forKey: s as NSString)
                    if !Task.isCancelled, urlString == s { withAnimation(.easeIn(duration: 0.3)) { decodedImage = (s, ui) } }
                }
            }
        } else {
            placeholder
        }
    }
    private var placeholder: some View {
        ZStack {
            Theme.card
            Image(systemName: "photo").foregroundStyle(.secondary)
        }
    }
    /// Hamo 防盗链后缀 <url>@Referer=..&User-Agent=..，解析出头带上请求
    static func parse(_ s: String) -> (url: URL, headers: [String: String])? {
        if s.hasPrefix("image://") { return nil }
        // 取最早出现的标记（UA 在 Referer 前也认）；只按已知键名切分，
        // 头值里含 & 不被拆坏（& 后不是已知键名= 就归当前值）
        let markers = ["@Referer=", "@User-Agent=", "@Cookie=", "@Origin="]
        let found = markers.compactMap { s.range(of: $0) }.min { $0.lowerBound < $1.lowerBound }
        if let at = found {
            let base = String(s[..<at.lowerBound])
            guard let url = URL(string: base) else { return nil }
            var headers: [String: String] = [:]
            var rest = String(s[at.lowerBound...].dropFirst()) // Referer=..&User-Agent=..
            while !rest.isEmpty {
                guard let eq = rest.firstIndex(of: "=") else { break }
                let key = String(rest[..<eq])
                var value = String(rest[rest.index(after: eq)...])
                var nextRest = ""
                // 找下一个 &已知键= 的位置作为值边界
                var searchFrom = value.startIndex
                while let amp = value.range(of: "&", range: searchFrom..<value.endIndex) {
                    let after = String(value[amp.upperBound...])
                    if markers.contains(where: { after.hasPrefix(String($0.dropFirst())) }) {
                        nextRest = after
                        value = String(value[..<amp.lowerBound])
                        break
                    }
                    searchFrom = amp.upperBound
                }
                headers[key] = value.removingPercentEncoding ?? value
                rest = nextRest
            }
            return (url, headers)
        }
        if let url = URL(string: s) { return (url, [:]) }
        return nil
    }
}

// MARK: - 详情（Hamo 形态）
struct DetailView: View {
    let module: JSModule
    let item: Item
    @State private var detail: DetailResult?
    @State private var error: String?
    @State private var loading = false
    @State private var sourceIndex = 0
    @State private var episodeIndex = 0
    @ObservedObject var watchlist = WatchlistStore.shared

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading {
                VStack(alignment: .leading, spacing: 16) {
                    Color.gray.opacity(0.18).aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    ForEach(0..<4, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.gray.opacity(0.18))
                            .frame(width: i == 0 ? 180 : nil, height: 16)
                    }
                    Text("正在加载…").font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(20)
                .frame(maxHeight: .infinity, alignment: .top)
            } else if let detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        header(detail)
                        VStack(alignment: .leading, spacing: 20) {
                            playRow(detail)
                            if let summary = detail.summary, !summary.isEmpty {
                                ExpandableText(text: summary)
                            }
                            episodesSection(detail)
                            castSection(detail)
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 32)
                    }
                }
                .ignoresSafeArea(edges: .top)
            } else if let error {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .edgeSwipeBack()
        .task { if detail == nil { await load() } }
    }

    private func header(_ d: DetailResult) -> some View {
        ZStack(alignment: .bottom) {
            Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    PosterImage(urlString: item.backdrop ?? d.poster ?? item.poster, module: module)
                }
                .clipped()
            LinearGradient(colors: [.clear, Theme.bg.opacity(0.55), Theme.bg],
                           startPoint: .top, endPoint: .bottom)
            VStack(spacing: 10) {
                Text(d.title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 28)
                Text(metaLine(d))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.bottom, 8)
        }
    }

    private func metaLine(_ d: DetailResult) -> String {
        var parts: [String] = []
        if let year = d.year, !year.isEmpty { parts.append(year) }
        if let genres = d.genres, !genres.isEmpty { parts.append(genres.prefix(3).joined(separator: " / ")) }
        if let status = d.status, !status.isEmpty { parts.append(status) }
        return parts.joined(separator: " · ")
    }

    private func playRow(_ d: DetailResult) -> some View {
        // 大播放键播当前选中的集（默认恢复上次看到的集），不再恒播第 1 集
        let source = d.sources.indices.contains(sourceIndex) ? d.sources[sourceIndex] : d.sources.first
        let episode = source.flatMap {
            $0.episodes.indices.contains(episodeIndex) ? $0.episodes[episodeIndex] : $0.episodes.first
        }
        let epCount = d.sources.map { $0.episodes.count }.max() ?? 0
        let progressDict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let resumeKey = (source != nil && episode != nil) ? "\(module.id)|\(d.id)|\(source!.id)|\(episode!.id)|\(episode!.name)" : ""
        let resume = progressDict[resumeKey] ?? 0
        return HStack(spacing: 12) {
            if let source, let episode {
                NavigationLink {
                    PlayerPage(module: module, detail: d,
                               source: source, episode: episode, sourceItem: item)
                } label: {
                    Label(resume > 0 ? "继续播放" : (epCount > 1 ? "播放第 \(episodeIndex + 1) 集" : "播放"),
                          systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                        .background(Color.black, in: RoundedRectangle(cornerRadius: 18))
                        .foregroundStyle(.white)
                }
            }
            Button { watchlist.toggleModule(moduleId: module.id, item: item) } label: {
                Image(systemName: watchlist.containsModule(moduleId: module.id, item: item) || watchlist.contains(d.title) ? "bookmark.fill" : "bookmark")
                    .font(.title3)
                    .frame(width: 58, height: 54)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
        }
    }

    private func episodesSection(_ d: DetailResult) -> some View {
        // Rex 模子：上面一整排集数点选，下面挂该集的播放资源（线路）再选
        let epCount = d.sources.map { $0.episodes.count }.max() ?? 0
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("选集").font(.title3.bold())
                Spacer()
                Text("\(d.sources.count) 条线路").font(.subheadline).foregroundStyle(.secondary)
            }
            if epCount > 0 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(0..<epCount, id: \.self) { i in
                            let name = d.sources.first { $0.episodes.indices.contains(i) }?.episodes[i].name ?? "第\(i + 1)集"
                            Button { episodeIndex = i } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                                        .frame(width: 168)
                                        .overlay {
                                            PosterImage(urlString: d.poster ?? item.poster, module: module)
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 14))
                                        .overlay(RoundedRectangle(cornerRadius: 14)
                                            .stroke(i == episodeIndex ? Theme.accent : .clear, lineWidth: 3))
                                    Text(name).font(.subheadline.weight(.medium)).lineLimit(1)
                                        .foregroundStyle(i == episodeIndex ? Theme.accent : .primary)
                                }
                                .frame(width: 168, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Text("播放资源").font(.headline)
                VStack(spacing: 10) {
                    ForEach(Array(d.sources.enumerated()), id: \.offset) { idx, source in
                        if source.episodes.indices.contains(episodeIndex) {
                            NavigationLink {
                                PlayerPage(module: module, detail: d, source: source,
                                           episode: source.episodes[episodeIndex], sourceItem: item)
                            } label: {
                                HStack {
                                    Text(source.name).font(.subheadline.weight(.medium))
                                    Spacer()
                                    Image(systemName: "play.circle.fill").foregroundStyle(Theme.accent)
                                }
                                .padding(.horizontal, 16).padding(.vertical, 14)
                                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if d.sources.isEmpty || epCount == 0 {
                Text("无播放资源（站方未返回集数）").foregroundStyle(.secondary)
            }
        }
    }

    private func castSection(_ d: DetailResult) -> some View {
        Group {
            let names = (d.cast?.isEmpty == false) ? d.cast!.map { $0.name } : (d.actors ?? [])
            if !names.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("演职人员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 18) {
                            ForEach(Array(names.enumerated()), id: \.offset) { idx, name in
                                NavigationLink {
                                    if module.capabilities?.contains("person") == true,
                                       let cast = d.cast, idx < cast.count {
                                        ModulePersonView(module: module, cast: cast[idx])
                                    } else {
                                        PersonView(name: name)
                                    }
                                } label: {
                                VStack(spacing: 8) {
                                    ZStack {
                                        Circle().fill(Color.gray.opacity(0.15))
                                            .frame(width: 76, height: 76)
                                        if let cast = d.cast, idx < cast.count, let avatar = cast[idx].avatar {
                                            PosterImage(urlString: avatar, module: module)
                                                .frame(width: 76, height: 76)
                                                .clipShape(Circle())
                                        } else {
                                            Image(systemName: "person.fill")
                                                .font(.title2).foregroundStyle(.gray.opacity(0.5))
                                        }
                                    }
                                    Text(name).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).frame(width: 84)
                                }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        loading = true; error = nil
        do {
            let host = JSModuleHost(module: module)
            var params: [String: Any] = ["itemId": item.id, "extra": [:]]
            params["ref"] = item.ref?.foundation ?? [:]
            do {
                detail = try await host.call("detail", params: params)
            } catch {
                // 旧历史记录没存 ref（聚合模块靠 ref.pluginId 路由，会报 undefined）：
                // 按标题搜回原条目，带 ref 重试详情
                guard item.ref == nil else { throw error }
                let keyword = item.title.components(separatedBy: " · ").first ?? item.title
                let r: ListResult = try await host.call("search", params: ["keyword": keyword, "page": 1, "extra": [:]])
                guard let hit = r.items.first(where: { $0.id == item.id })
                        ?? r.items.first(where: { $0.title == keyword })
                        ?? r.items.first else { throw error }
                var p2: [String: Any] = ["itemId": hit.id, "extra": [:]]
                p2["ref"] = hit.ref?.foundation ?? [:]
                detail = try await host.call("detail", params: p2)
            }
        } catch { self.error = error.localizedDescription }
        if let detail { restoreSelection(detail) }
        loading = false
    }

    // 恢复上次看到的线路/集，大播放键与选集高亮都对准它
    private func restoreSelection(_ d: DetailResult) {
        guard let entry = HistoryStore.shared.entries.first(where: { $0.id == "\(module.id)|\(d.id)" }),
              let key = entry.progressKey else { return }
        let parts = key.split(separator: "|", maxSplits: 4).map(String.init)
        guard parts.count == 5,
              let si = d.sources.firstIndex(where: { $0.id == parts[2] }),
              let ei = d.sources[si].episodes.firstIndex(where: { $0.id == parts[3] })
        else { return }
        sourceIndex = si
        episodeIndex = ei
    }
}

// MARK: - 播放页
struct PlayerPage: View {
    let module: JSModule
    let detail: DetailResult
    let source: DetailResult.Source
    @State var episode: DetailResult.Episode
    var sourceItem: Item? = nil
    @State private var resolved: ResolveResult?
    @State private var error: String?
    @State private var loading = false
    @State private var currentURL: URL?
    @State private var currentHeaders: [String: String] = [:]
    @State private var kernel: String = "aether"
    @State private var resolveGen = 0
    @State private var showFullscreen = false
    @State private var didAutoFullscreen = false
    @State private var currentVariant = 0
    @Environment(\.dismiss) private var dismissPage
    @StateObject private var videoCoordinator = KSVideoPlayer.Coordinator()
    @StateObject private var audioCoordinator = KSVideoPlayer.Coordinator()
    @State private var syncTask: Task<Void, Never>?
    @State private var aetherTime: Double = 0
    @State private var danmakuItems: [DanmakuItem] = []

    // 与 KS 路径同一进度 key / 同一按剧标记 key，两内核互通续播与片头片尾
    private var progressKey: String { "\(module.id)|\(detail.id)|\(source.id)|\(episode.id)|\(episode.name)" }
    private var isLiveStream: Bool {
        resolved?.type == "live" || detail.title.contains("直播") || episode.name.contains("直播")
    }
    private var aetherStartAt: Double {
        guard !isLiveStream else { return 0 }
        let defaults = UserDefaults.standard
        let saved = (defaults.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true)
            ? Double((defaults.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:])[progressKey] ?? 0) : 0
        // 只按本剧标记跳片头，不用全局默认秒数（用户定版）；续播位置更靠后时以续播为准
        return max(saved, Double(defaults.integer(forKey: "skipIntro." + detail.title)))
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                // 不再放内嵌播放器：旧版退出全屏落回内嵌自动出声。播放只在全屏层，
                // 这里是选集页，点播放重新进全屏。
                if currentURL != nil && !showFullscreen {
                    ZStack {
                        Color.black.aspectRatio(16 / 9, contentMode: .fit)
                            .overlay { PosterImage(urlString: detail.poster, module: module).opacity(0.55) }
                            .clipped()
                        Button {
                            var t = Transaction(); t.disablesAnimations = true
                            withTransaction(t) { showFullscreen = true }
                        } label: {
                            Label("继续播放", systemImage: "play.fill")
                                .font(.headline)
                                .padding(.horizontal, 28).padding(.vertical, 14)
                                .background(.ultraThinMaterial, in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                } else {
                    ZStack {
                        Color.black
                        if loading { ProgressView().tint(.white).controlSize(.large) }
                        else if let error {
                            VStack(spacing: 10) {
                                Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                                Text(error).font(.footnote).foregroundStyle(.white.opacity(0.8))
                                    .multilineTextAlignment(.center).padding(.horizontal)
                                Button("重试") { Task { await resolve() } }
                            }
                        }
                    }
                    .aspectRatio(16 / 9, contentMode: .fit)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(detail.title).font(.headline)
                        Text("\(source.name) · \(episode.name)")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if let variants = resolved?.variants, variants.count > 1 {
                            Text("清晰度").font(.subheadline.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(Array(variants.enumerated()), id: \.offset) { idx, v in
                                        Button(v.label) {
                                            currentVariant = idx
                                            currentURL = Self.playURL(v.url)
                                            currentHeaders = v.headers ?? [:]
                                        }
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(currentURL?.absoluteString == v.url
                                                    ? AnyShapeStyle(Theme.gradient)
                                                    : AnyShapeStyle(Theme.card), in: Capsule())
                                        .foregroundStyle(currentURL?.absoluteString == v.url ? .white : .primary)
                                    }
                                }
                            }
                        }
                        Text("选集").font(.subheadline.bold())
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                            ForEach(source.episodes) { ep in
                                Button(ep.name) {
                                    episode = ep
                                    Task { await resolve() }
                                }
                                .font(.subheadline)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(ep.id == episode.id
                                            ? AnyShapeStyle(Theme.gradient)
                                             : AnyShapeStyle(Theme.card),
                                            in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(ep.id == episode.id ? .white : .primary)
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .navigationTitle(episode.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbarBackground(Theme.bg, for: .navigationBar)
        .task {
            HistoryStore.shared.record(id: "\(module.id)|\(detail.id)",
                                       title: "\(detail.title) · \(episode.name)",
                                       poster: detail.poster,
                                       progressKey: "\(module.id)|\(detail.id)|\(source.id)|\(episode.id)|\(episode.name)", moduleId: module.id, itemId: sourceItem?.id ?? detail.id, itemRef: sourceItem?.ref)
            await resolve()
        }
        .onAppear {
            syncTask?.cancel()
            syncTask = Task { @MainActor in
                // split 分离音轨同步：音轨跟随视频的播放/暂停/倍速，偏差 >0.35s 拉回
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard resolved?.audio != nil else { continue }
                    let v = videoCoordinator, a = audioCoordinator
                    if v.state == .paused {
                        if a.state != .paused { a.playerLayer?.pause() }
                    } else if a.state == .paused || a.state == .readyToPlay {
                        a.playerLayer?.play()
                    }
                    a.playbackRate = v.playbackRate
                    let diff = Double(a.timemodel.currentTime - v.timemodel.currentTime)
                    if v.timemodel.currentTime > 0, abs(diff) > 0.35 {
                        a.seek(time: TimeInterval(v.timemodel.currentTime))
                    }
                }
            }
            if !didAutoFullscreen {
                didAutoFullscreen = true
                // 无动画呈现全屏，避免 push＋cover 两段过渡叠着
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { showFullscreen = true }
            }
        }
        .onDisappear { syncTask?.cancel() }
        .onChange(of: showFullscreen) { shown in
            // 退出全屏直接回详情，不落回海报选集页
            if !shown && didAutoFullscreen { dismissPage() }
        }
        .opacity(didAutoFullscreen && !showFullscreen ? 0 : 1)
        .fullScreenCover(isPresented: $showFullscreen) {
            ZStack {
                Color.black.ignoresSafeArea()
                if let url = currentURL {
                    if kernel == "aether" && resolved?.audio == nil {
                        makeAetherTrialView(url: url, headers: currentHeaders,
                                            onClose: { OrientationResolver.exitPlayer(); showFullscreen = false },
                                            onFullscreen: { OrientationResolver.toggleFullscreen() },
                                            title: "\(detail.title) · \(episode.name)",
                                            episodeNames: source.episodes.map { $0.name },
                                            currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                                            onSelectEpisode: { idx in
                                                guard source.episodes.indices.contains(idx) else { return }
                                                episode = source.episodes[idx]
                                                Task { await resolve() }
                                            },
                                            variantLabels: (resolved?.variants ?? []).map { $0.label },
                                            currentVariant: currentVariant,
                                            onSelectVariant: { idx in
                                                guard let v = resolved?.variants, v.indices.contains(idx) else { return }
                                                currentVariant = idx
                                                currentURL = Self.playURL(v[idx].url)
                                                currentHeaders = v[idx].headers ?? resolved?.headers ?? [:]
                                            },
                                            onNext: nextEpisodeAction,
                                            isLive: isLiveStream,
                                            onKernel: { k in kernel = k },
                                            onTime: { [key = progressKey, live = isLiveStream] t in
                                                if abs(t - aetherTime) >= 1 {
                                                    aetherTime = t
                                                    // 直播不记进度；点播按设置节流落盘（key 按值捕获，切集不串写）
                                                    if !live && t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                                                        var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                                                        dict[key] = Int(t)
                                                        UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
                                                    }
                                                }
                                            },
                                            startAt: aetherStartAt,
                                            onMarkIntro: { [show = detail.title] t in
                                                UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                                            },
                                            onMarkOutro: { [show = detail.title] remain in
                                                UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                                            },
                                            onResetSkip: { [show = detail.title] in
                                                UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                                                UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                                            },
                                            skipOutro: isLiveStream ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)))
                            .ignoresSafeArea()
                            .id("aether" + url.absoluteString + episode.id)
                            .playerOrientation(isLive: isLiveStream)
                            .overlay { if !danmakuItems.isEmpty && (UserDefaults.standard.object(forKey: "danmakuOn") as? Bool ?? true) { DanmakuOverlay(items: danmakuItems, currentTime: Int(aetherTime)) } }
                            .task(id: resolved?.danmaku) {
                                danmakuItems = []
                                if let u = resolved?.danmaku { danmakuItems = await DanmakuLoader.load(urlString: u) }
                            }
                    } else {
                    MerlinPlayerView(url: url,
                                      options: PlayerOptions.make(kernel: kernel, headers: currentHeaders,
                                                                  resolvedKernel: resolved?.kernel,
                                                                  urlString: url.absoluteString),
                                      title: "\(detail.title) · \(episode.name)",
                                      danmakuURL: resolved?.danmaku,
                                      kernel: $kernel,
                                      liftCycleBlock: { [key = "\(module.id)|\(detail.id)|\(source.id)|\(episode.id)|\(episode.name)"] coordinator, isDisappear in
                                          // key 按值捕获：切集后旧视图消失保存不能写进新集 key
                                          PlayerSettings.apply(coordinator: coordinator,
                                                               progressKey: key,
                                                               isDisappear: isDisappear)
                                      },
                                      episodeNames: source.episodes.map { $0.name },
                                      currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                                      onSelectEpisode: { idx in
                                          guard source.episodes.indices.contains(idx) else { return }
                                          episode = source.episodes[idx]
                                          Task { await resolve() }
                                      },
                                      variantLabels: (resolved?.variants ?? []).map { $0.label },
                                      currentVariant: currentVariant,
                                      onSelectVariant: { idx in
                                          guard let v = resolved?.variants, v.indices.contains(idx) else { return }
                                          currentVariant = idx
                                          currentURL = Self.playURL(v[idx].url)
                                          currentHeaders = v[idx].headers ?? resolved?.headers ?? [:]
                                      },
                                      onNext: nextEpisodeAction,
                                      externalCoordinator: videoCoordinator, isLive: isLiveStream)
                        .ignoresSafeArea()
                        .id("fs" + url.absoluteString + kernel + episode.id)
                    }
                    if let audio = resolved?.audio, let audioURL = URL(string: audio.url) {
                        MerlinPlayerView(url: audioURL,
                                          options: PlayerOptions.make(kernel: "ffmpeg", headers: audio.headers ?? [:]),
                                          title: "音轨", kernel: .constant("ffmpeg"),
                                          externalCoordinator: audioCoordinator, audioOnly: true)
                            .frame(width: 1, height: 1).opacity(0.01)
                            .id("audio" + audio.url)
                    }
                } else if let error {
                    VStack(spacing: 16) {
                        Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                        Text(error).font(.footnote).foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        HStack(spacing: 14) {
                            Button("重试") { Task { await resolve() } }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                            Button("取消") { showFullscreen = false }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                } else {
                    VStack(spacing: 16) {
                        ProgressView().tint(.white).controlSize(.large)
                        Button("取消") { showFullscreen = false }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
            }
            .statusBarHidden(true)
        }
    }


    private var nextEpisodeAction: (() -> Void)? {
        guard let idx = source.episodes.firstIndex(where: { $0.id == episode.id }),
              idx + 1 < source.episodes.count else { return nil }
        return {
            episode = source.episodes[idx + 1]
            Task { await resolve() }
        }
    }

    // 只认 http/https 绝对地址：相对串/垃圾串 URL(string:) 也非 nil，进播放器就是黑屏困死
    static func playURL(_ s: String) -> URL? {
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              u.host != nil else { return nil }
        return u
    }
    private func resolve() async {
        resolveGen += 1; let gen = resolveGen
        loading = true; error = nil; currentURL = nil; resolved = nil; aetherTime = 0; danmakuItems = []
        do {
            var params: [String: Any] = [
                "itemId": detail.id, "sourceId": source.id, "episodeId": episode.id,
                "mediaTitle": detail.title, "episodeName": episode.name, "extra": [:]]
            params["ref"] = episode.ref?.foundation ?? [:]
            let r: ResolveResult = try await JSModuleHost(module: module).call("resolve", params: params)
            guard gen == resolveGen else { return }
            resolved = r
            // 画质优先：默认选最高档 variant（旧版固定第 0 档，点 4K 线路播 1080）
            if let variants = r.variants, variants.count > 1 {
                func score(_ label: String) -> Int {
                    let s = label.lowercased()
                    if s.contains("原画") || s.contains("原盘") || s.contains("uhd") || s.contains("蓝光") { return 4320 }
                    if s.contains("4k") || s.contains("2160") { return 2160 }
                    if s.contains("2k") || s.contains("1440") { return 1440 }
                    if s.contains("1080") { return 1080 }
                    if s.contains("超高清") || s.contains("超清") { return 1080 }
                    if s.contains("720") || s.contains("高清") { return 720 }
                    if s.contains("480") { return 480 }
                    return 0
                }
                currentVariant = variants.indices.max { score(variants[$0].label) < score(variants[$1].label) } ?? 0
            } else {
                currentVariant = 0
            }
            // 不预下载：整文件下载与播放抢带宽且播放器不用该缓存（PreloadCache 已下线）
            if r.type == "web" {
                // 嗅探是第二个 await：期间切集/重试会 bump resolveGen，旧嗅探结果不得覆盖新一轮状态
                let found: String?
                if let pageURL = URL(string: r.url) {
                    found = await WebSniffer().sniff(url: pageURL, headers: r.headers ?? [:])
                } else { found = nil }
                guard gen == resolveGen else { return }
                if let found, let url = Self.playURL(found) {
                    currentURL = url
                    currentHeaders = r.headers ?? [:]
                } else {
                    error = "网页嗅探未找到播放地址"
                }
            } else if let variants = r.variants, variants.indices.contains(currentVariant),
                      let url = Self.playURL(variants[currentVariant].url) {
                currentURL = url
                currentHeaders = variants[currentVariant].headers ?? r.headers ?? [:]
            } else if let url = Self.playURL(r.url) {
                currentURL = url
                currentHeaders = r.headers ?? [:]
            } else {
                error = "播放地址无效"
            }
        } catch { if gen == resolveGen { self.error = error.localizedDescription } }
        if gen == resolveGen { loading = false }
    }
}


struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    @Environment(\.dismiss) var dismiss
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPicker
        init(_ parent: DocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { parent.onPick(url) }
            parent.dismiss()
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}
