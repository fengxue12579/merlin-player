import SwiftUI
import AetherKit
import FSKit
import WebKit
import MediaPlayer
import AVFoundation
import AuthenticationServices

// MARK: - 动效令牌表（P3 单源，1.2.0 片C）
// Theme.Motion 本体在 DesignTokens.swift（fast/base/drawer 三档）
// 该文件，故语义令牌以 extension 收口在此：新代码只认语义名
// （fade/panel/control/toast；scroll/detailEnter/hero/shimmer
// 令牌本体在 DesignTokens.swift，此处不重复定义），不再散写
// withAnimation{} 裸默认动画或自创时长。令牌值全部复用现行三档
// （Merlin 自有口径），Rex 动效时长/曲线无公开证据，不编造对齐。
extension Theme.Motion {
    /// 淡入淡出：toast、取色背景、骨架→内容替换
    static var fade: Animation { fast }
    /// 面板侧滑：播放面板/抽屉/筛选展开
    static var panel: Animation { drawer }
    /// 控制层显隐（播放页顶/底栏）
    static var control: Animation { base }
    /// 轻提示进出
    static var toast: Animation { base }
}

// 详情页右滑返回兜底：系统边缘手势会被 ScrollView 吃掉时，左边缘右滑手动 dismiss
struct EdgeSwipeBack: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if value.startLocation.x < 28,
                       value.translation.width > 80,
                       abs(value.translation.height) < 60 {
                        dismiss()
                    }
                }
        )
    }
}
extension View {
    func edgeSwipeBack() -> some View { modifier(EdgeSwipeBack()) }
}

// MARK: - 设置键
enum SettingsKey {
    static let tmdbKey = "settings.tmdbKey"
    static let defaultRate = "settings.defaultRate"
    static let aspectFill = "settings.aspectFill"
    static let rememberProgress = "settings.rememberProgress"
    static let autoRotate = "settings.autoRotate"
    static let bufferSeconds = "settings.bufferSeconds"
    static let autoPiP = "settings.autoPiP"
    static let defaultKernel = "settings.defaultKernel"
    static let watchlist = "watchlist.v1"
    static let progress = "progress.v1"
    static let progressDuration = "progressDuration.v1" // 同key总时长，继续观看进度条分母
    static let danmakuBase = "settings.danmakuBase"
    static let remuxMaxBitrate = "settings.remuxMaxBitrate" // Mbps，0=不限（P2-8 省流档）
    static let hdrToSDR = "settings.hdrToSDR" // Bool 默认 true：HDR10 转 SDR，杜比视界保留
    static let nextEpisodePreload = "settings.nextEpisodePreload" // Bool 默认 true（App 路读此 key）
    static let autoSkip = "settings.autoSkip" // Bool 默认 true：开自动跳片头尾，关显示 Rex 跳过按钮
}

// MARK: - 根标签栏
struct RootView: View {
    @EnvironmentObject var store: ModuleStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var toast: String?
    @State private var toastToken = UUID()
    @State private var toastWork: DispatchWorkItem?
    var body: some View {
        TabView {
            // 补-09：各 Tab 底部 safeAreaInset 避让，末行内容不贴
            // TabBar 上缘（滚动到底留 12pt 呼吸位，四 Tab 同口径）
            TMDBHomeView()
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 12) }
                .tabItem { Label("首页", systemImage: "house.fill") }
            LibraryView()
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 12) }
                .tabItem { Label("媒体库", systemImage: "externaldrive.fill") }
            WatchlistView()
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 12) }
                .tabItem { Label("待看", systemImage: "bookmark.fill") }
            SettingsView()
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 12) }
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
        .tint(Theme.accent)
        // 根层黑底：Tab/导航容器缝隙与旋转间隙不露白（播放白边）
        .background(Color.black.ignoresSafeArea())
        .onAppear { FontLibraryStore.shared.registerAll() }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast).font(.subheadline.bold())
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.black.opacity(0.8), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.top, 60)
                    .transition(reduceMotion ? .opacity
                        : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? Theme.Motion.fade : Theme.Motion.base,
                   value: toast)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MerlinToast"))) { note in
            // token + 取消旧 timer 双保险：连续 toast 旧计时器不误清新 toast
            let token = UUID(); toastToken = token
            toastWork?.cancel()
            withAnimation(Theme.Motion.base) { toast = note.object as? String }
            let work = DispatchWorkItem {
                if toastToken == token { withAnimation(Theme.Motion.base) { toast = nil } }
            }
            toastWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        }
        // Rex openWebView 呈现：运行时只发通知，宿主在此开网页；
        // 不走 SwiftUI .sheet（设置页等 sheet 已在前台时叠 sheet
        // 不呈现），改 topViewController 呈现（见 ModuleWebPresenter），
        // 回调内再 openWebView 也能叠在当前最上层。网页跳 merlin://
        // 回调在 webview 导航拦截与 onOpenURL 两路同处理。
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("MerlinOpenWebView"))) { note in
            guard let info = note.userInfo,
                  let url = info["url"] as? String,
                  let moduleId = info["moduleId"] as? String else { return }
            // authSession/ephemeral 宿主已下发（JSModuleHost 通知
            // userInfo），旧版 UI 丢弃恒 nonPersistent WKWebView：
            // authSession 须走 ASWebAuthenticationSession（系统
            // 授权会话），ephemeral 决定会话/数据仓是否持久。
            let sheet = ModuleWebSheet(
                moduleId: moduleId, url: url,
                title: info["title"] as? String ?? "",
                callbackUrl: info["callbackUrl"] as? String,
                callbackAction: info["callbackAction"] as? String,
                authSession: info["authSession"] as? Bool ?? false,
                ephemeral: info["ephemeral"] as? Bool ?? false)
            ModuleWebPresenter.present(sheet: sheet) { callback in
                handleModuleCallback(callback)
            }
        }
        .onOpenURL { url in
            if url.scheme?.lowercased() == "merlin" {
                handleModuleCallback(url)
            }
        }
    }
    private func handleModuleCallback(_ url: URL) {
        do {
            let outcome = try RexContract.handleCallbackURL(url)
            guard let fn = outcome.actionFunctionName,
                  let module = store.modules.first(where: {
                      $0.id == outcome.moduleId }) else {
                if !outcome.writtenGlobalParams.isEmpty
                    || !outcome.writtenStorageKeys.isEmpty {
                    // KV 回写（token 等）后清结果缓存+分区新鲜表失效
                    // +通知分区重拉，不留旧数据冒充已刷新
                    JSModuleHost.clearResultCache(
                        moduleId: outcome.moduleId)
                    ModuleHomeSectionView.invalidateFreshness(
                        moduleId: outcome.moduleId)
                    NotificationCenter.default.post(
                        name: RexActionRunner.refreshNotification,
                        object: nil,
                        userInfo: ["moduleId": outcome.moduleId])
                    NotificationCenter.default.post(
                        name: Notification.Name("MerlinToast"),
                        object: "模块参数已保存")
                }
                return
            }
            // 回调与三档按钮同 runner：params 补 moduleId/
            // callbackUrl/query 包装（query 键同时平铺兼容旧读法），
            // 返回的 message/openUrl/refresh/globalParams 同口径处理；
            // 回调内再 openWebView 由宿主门禁放行、呈现走
            // topViewController 叠最上层（本片呈现与 params）。
            Task {
                await RexActionRunner.runCallback(
                    module: module, functionName: fn,
                    query: outcome.query,
                    callbackUrl: RexContract.callbackURL(
                        moduleId: module.id, action: fn))
            }
        } catch {
            NotificationCenter.default.post(
                name: Notification.Name("MerlinToast"),
                object: "模块回调无效：\(error.localizedDescription)")
        }
    }
}

struct ModuleWebSheet: Identifiable {
    let id = UUID()
    let moduleId: String
    let url: String
    let title: String
    var callbackUrl: String? = nil
    var callbackAction: String? = nil
    /// Rex openWebView 标志：authSession 走系统授权会话
    /// （ASWebAuthenticationSession，merlin:// 回调由系统截获）；
    /// ephemeral=true 不留 Cookie/网站数据（授权会话
    /// prefersEphemeral / WK 非持久仓），false 才用持久仓
    /// 让网页登录态跨次保留。
    var authSession: Bool = false
    var ephemeral: Bool = false
}

/// openWebView 呈现器：从当前最上层 VC 呈现网页壳，设置页等
/// sheet 已在前台、或回调内再 openWebView 时都能叠上（SwiftUI
/// .sheet 挂根视图在已有 sheet 时不呈现，是假接线）。呈现目标
/// 正在 dismiss/present 动画中则短重试，超时 toast 明说不静默。
enum ModuleWebPresenter {
    private final class WeakBox { weak var vc: UIViewController? }
    static func present(sheet: ModuleWebSheet,
                        onCallback: @escaping (URL) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                presentOnMain(sheet: sheet, onCallback: onCallback,
                              attempt: 0)
            }
        }
    }
    @MainActor
    private static func presentOnMain(sheet: ModuleWebSheet,
                                      onCallback: @escaping (URL) -> Void,
                                      attempt: Int) {
        guard let top = JSModuleHost.topViewController(),
              !top.isBeingDismissed, !top.isBeingPresented else {
            if attempt < 10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    MainActor.assumeIsolated {
                        presentOnMain(sheet: sheet,
                                      onCallback: onCallback,
                                      attempt: attempt + 1)
                    }
                }
            } else {
                RexActionRunner.toast("模块网页打开失败：当前界面忙，请重试")
            }
            return
        }
        if sheet.authSession {
            presentAuthSession(sheet: sheet, top: top,
                               onCallback: onCallback)
            return
        }
        let box = WeakBox()
        let hosting = UIHostingController(rootView: ModuleWebView(
            sheet: sheet, onCallback: { url in
                // 先关网页壳再跑回调：回调内 openWebView 呈现时
                // 旧壳已在 dismiss，呈现器重试等动画结束再叠新壳
                box.vc?.dismiss(animated: true)
                onCallback(url)
            }))
        box.vc = hosting
        hosting.modalPresentationStyle = .pageSheet
        top.present(hosting, animated: true)
    }

    /// authSession：系统授权会话呈现，网页跳 merlin:// 由系统
    /// 截获回 callbackURL（不读 Cookie/DOM）；ephemeral 透传
    /// prefersEphemeralWebBrowserSession。用户取消不报错，
    /// 其余失败 toast 明说不静默。会话对象须强引用到回调。
    /// 队列按 moduleId（监工二轮片②-7）：同模块已有会话在跑
    /// 时后到请求排队、当前结束再起，不互相覆盖静态引用致
    /// 先到会话回调丢失/后到被先到完成清掉；不同模块互不堵。
    private struct PendingAuth {
        var sheet: ModuleWebSheet
        var window: UIWindow?
        var onCallback: (URL) -> Void
    }
    private static var authSessions:
        [String: ASWebAuthenticationSession] = [:]
    private static var authAnchors: [String: AuthAnchor] = [:]
    private static var authQueues: [String: [PendingAuth]] = [:]
    @MainActor
    private static func presentAuthSession(
            sheet: ModuleWebSheet, top: UIViewController,
            onCallback: @escaping (URL) -> Void) {
        if authSessions[sheet.moduleId] != nil {
            authQueues[sheet.moduleId, default: []].append(
                PendingAuth(sheet: sheet, window: top.view.window,
                            onCallback: onCallback))
            return
        }
        startAuthSession(sheet: sheet, window: top.view.window,
                         onCallback: onCallback)
    }
    @MainActor
    private static func finishAuthSession(moduleId: String) {
        authSessions[moduleId] = nil
        authAnchors[moduleId] = nil
        guard var queue = authQueues[moduleId], !queue.isEmpty
        else {
            authQueues[moduleId] = nil
            return
        }
        let next = queue.removeFirst()
        authQueues[moduleId] = queue.isEmpty ? nil : queue
        startAuthSession(sheet: next.sheet, window: next.window,
                         onCallback: next.onCallback)
    }
    @MainActor
    private static func startAuthSession(
            sheet: ModuleWebSheet, window: UIWindow?,
            onCallback: @escaping (URL) -> Void) {
        guard let url = URL(string: sheet.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else {
            RexActionRunner.toast("模块网页打开失败：地址不支持")
            finishAuthSession(moduleId: sheet.moduleId)
            return
        }
        let session = ASWebAuthenticationSession(
            url: url, callbackURLScheme: "merlin") { callback, error in
          DispatchQueue.main.async {
            MainActor.assumeIsolated {
                // 先摘本会话再起队列下一个，回调处理不被新会话覆盖
                finishAuthSession(moduleId: sheet.moduleId)
                if let callback {
                    // 与 WK 路同口径校验：只认本模块/本动作回调，
                    // 网页伪造他模块 callback 不放行
                    if ModuleWebRepresentable.isExpectedCallback(
                            callback, sheet: sheet) {
                        onCallback(callback)
                    } else {
                        RexActionRunner.toast(
                            "模块网页回调与请求不匹配，已拒绝")
                    }
                    return
                }
                if let error = error as? ASWebAuthenticationSessionError,
                   error.code == .canceledLogin {
                    return // 用户主动取消，不报错
                }
                if let error {
                    RexActionRunner.toast(
                        "模块网页授权失败：\(error.localizedDescription)")
                }
            }
          }
        }
        session.prefersEphemeralWebBrowserSession = sheet.ephemeral
        let anchor = AuthAnchor(window: window)
        authAnchors[sheet.moduleId] = anchor
        session.presentationContextProvider = anchor
        authSessions[sheet.moduleId] = session
        if !session.start() {
            RexActionRunner.toast("模块网页打开失败：授权会话启动失败")
            finishAuthSession(moduleId: sheet.moduleId)
        }
    }
    private final class AuthAnchor: NSObject,
            ASWebAuthenticationPresentationContextProviding {
        weak var window: UIWindow?
        init(window: UIWindow?) { self.window = window }
        func presentationAnchor(
                for session: ASWebAuthenticationSession)
                -> ASPresentationAnchor {
            window ?? ASPresentationAnchor()
        }
    }
}

/// Rex openWebView 网页壳：ephemeral 决定数据仓持久性，不读
/// Cookie/DOM；merlin:// 回调只认主框架且与本请求
/// moduleId/action 匹配（子框架伪造/他模块回调拒绝），
/// target=_blank 在本壳内打开，加载失败显错误+重试不白屏。
struct ModuleWebView: View {
    let sheet: ModuleWebSheet
    var onCallback: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var loadError: String?
    @State private var isLoading = true
    @State private var reloadToken = 0
    var body: some View {
        NavigationStack {
            ZStack {
                ModuleWebRepresentable(
                    sheet: sheet, onCallback: onCallback,
                    loadError: $loadError, isLoading: $isLoading,
                    reloadToken: reloadToken)
                if isLoading, loadError == nil {
                    ProgressView("加载中…")
                        .padding(16)
                        .background(.regularMaterial,
                                    in: RoundedRectangle(
                                        cornerRadius: Theme.Radius.m))
                        .transition(.opacity)
                }
                if let loadError {
                    VStack(spacing: 12) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("网页加载失败").font(.headline)
                        Text(loadError).font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") {
                            self.loadError = nil
                            isLoading = true
                            reloadToken += 1
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                    .transition(.opacity)
                }
            }
            .animation(Theme.Motion.fade, value: isLoading)
            .animation(Theme.Motion.fade, value: loadError)
            .navigationTitle(sheet.title.isEmpty ? "模块网页" : sheet.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

struct ModuleWebRepresentable: UIViewRepresentable {
    let sheet: ModuleWebSheet
    var onCallback: (URL) -> Void
    @Binding var loadError: String?
    @Binding var isLoading: Bool
    var reloadToken: Int

    /// 回调须与本请求匹配：moduleId 同本模块；声明
    /// callbackAction 时 host=module-callback 且 action 同值，
    /// 未声明时 host=module-kv。网页/子框架伪造他模块或
    /// 未声明动作的 merlin:// 一律拒绝。
    static func isExpectedCallback(_ url: URL,
                                   sheet: ModuleWebSheet) -> Bool {
        guard url.scheme?.lowercased() == "merlin",
              let host = url.host?.lowercased() else { return false }
        let items = URLComponents(url: url,
                                  resolvingAgainstBaseURL: false)?
            .queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { first, _ in first })
        guard query["moduleId"] == sheet.moduleId else { return false }
        if let action = sheet.callbackAction, !action.isEmpty {
            return host == "module-callback" && query["action"] == action
        }
        return host == "module-kv"
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // ephemeral 才非持久；非 ephemeral 用默认持久仓，
        // 网页登录态跨次保留（旧版恒 nonPersistent，
        // ephemeral=false 形同虚设）
        config.websiteDataStore = sheet.ephemeral
            ? .nonPersistent() : .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.load(sheet.url, in: webView)
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onCallback = onCallback
        context.coordinator.sheet = sheet
        if context.coordinator.reloadToken != reloadToken {
            context.coordinator.reloadToken = reloadToken
            context.coordinator.load(sheet.url, in: uiView)
        }
    }
    func makeCoordinator() -> Coordinator {
        Coordinator(sheet: sheet, onCallback: onCallback,
                    loadError: $loadError, isLoading: $isLoading)
    }
    final class Coordinator: NSObject, WKNavigationDelegate,
            WKUIDelegate {
        var sheet: ModuleWebSheet
        var onCallback: (URL) -> Void
        @Binding var loadError: String?
        @Binding var isLoading: Bool
        var reloadToken = 0
        init(sheet: ModuleWebSheet,
             onCallback: @escaping (URL) -> Void,
             loadError: Binding<String?>,
             isLoading: Binding<Bool>) {
            self.sheet = sheet
            self.onCallback = onCallback
            self._loadError = loadError
            self._isLoading = isLoading
        }
        func load(_ urlString: String, in webView: WKWebView) {
            guard let url = URL(string: urlString),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty else {
                // makeUIView/updateUIView 期间改 @State 会
                // 触发 SwiftUI 更新期警告，投递下一轮
                DispatchQueue.main.async { [self] in
                    loadError = "地址不支持（只许带 host 的 http/https）"
                    isLoading = false
                }
                return
            }
            DispatchQueue.main.async { [self] in
                loadError = nil
                isLoading = true
            }
            webView.load(URLRequest(url: url))
        }
        private func handleCallback(_ url: URL) {
            if ModuleWebRepresentable.isExpectedCallback(url,
                                                         sheet: sheet) {
                onCallback(url)
            } else {
                RexActionRunner.toast("模块网页回调与请求不匹配，已拒绝")
            }
        }
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "merlin" {
                decisionHandler(.cancel)
                // 子框架伪造：iframe 内 merlin:// 不许触发回调，
                // 只认主框架顶层跳转（targetFrame nil 为新窗，
                // 由 createWebViewWith 同口径处理，此处亦认主）
                let isMain = navigationAction.targetFrame?.isMainFrame
                    ?? true
                guard isMain else {
                    RexActionRunner.toast(
                        "已拦截子框架的模块回调跳转")
                    return
                }
                handleCallback(url)
                return
            }
            if scheme == "http" || scheme == "https"
                || scheme == "about" || scheme == "data"
                || scheme == "blob" {
                decisionHandler(.allow)
                return
            }
            // tel/mailto/第三方 scheme 不静默吞：明说不支持
            decisionHandler(.cancel)
            RexActionRunner.toast("模块网页不支持打开 \(scheme):// 链接")
        }
        /// target=_blank / window.open：WKWebView 默认不建新窗
        /// 直接丢弃（点链接无反应/白屏）；http(s) 在本壳内
        /// 加载，merlin:// 走回调校验，其余明说。
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard let url = navigationAction.request.url else {
                return nil
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "merlin" {
                handleCallback(url)
            } else if scheme == "http" || scheme == "https" {
                loadError = nil
                isLoading = true
                webView.load(URLRequest(url: url))
            } else {
                RexActionRunner.toast(
                    "模块网页不支持打开 \(scheme):// 链接")
            }
            return nil
        }
        func webView(_ webView: WKWebView,
                     didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading = true
        }
        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            isLoading = false
            loadError = nil
        }
        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            reportFailure(error)
        }
        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            reportFailure(error)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            isLoading = false
            loadError = "网页进程已终止，可重试加载"
        }
        private func reportFailure(_ error: Error) {
            // 主动取消（回调拦截/重试打断）不是失败，不显错误页
            if (error as NSError).code == NSURLErrorCancelled {
                isLoading = false
                return
            }
            isLoading = false
            loadError = error.localizedDescription
        }
    }
}

// MARK: - TMDB 首页
// P0-7：TMDB 电影/剧集数字 id 各自编号会撞号，身份用复合键
// movie:<id>/tv:<id>（Identifiable.id 即复合键，ForEach/待看全走它）；
// 数字 id 另存 tmdbId 供 API 路径/Emby 匹配，Codable 仍编 "id" 数字，
// 旧待看数据与 TMDB 回包格式不变
struct TMDBItem: Codable, Identifiable, Hashable {
    var tmdbId: Int
    var title: String?
    var name: String?
    var poster_path: String?
    var backdrop_path: String?
    var overview: String?
    var vote_average: Double?
    var vote_count: Int?
    var popularity: Double?
    var release_date: String?
    var first_air_date: String?
    var media_type: String?
    enum CodingKeys: String, CodingKey {
        case tmdbId = "id"
        case title, name, poster_path, backdrop_path, overview
        case vote_average, vote_count, popularity
        case release_date, first_air_date, media_type
    }
    var isTV: Bool { media_type == "tv" || (media_type == nil && name != nil && title == nil) }
    var id: String { (isTV ? "tv:" : "movie:") + String(tmdbId) }
    // 落盘前补全 media_type：discover 接口不回 media_type，只靠
    // title/name 推断，补全后身份不再依赖字段形态
    var canonicalized: TMDBItem {
        var copy = self
        if copy.media_type != "tv" && copy.media_type != "movie" {
            copy.media_type = isTV ? "tv" : "movie"
        }
        return copy
    }
    // 空串/纯空白不算有值：title=" " 旧版 ?? 不回落 name，详情头图
    // 标题空白；poster_path="" 拼出无路径 CDN 地址落破图占位
    var displayTitle: String {
        LiveClassifier.firstNonEmpty([title, name]) ?? ""
    }
    var year: String { String((release_date ?? first_air_date ?? "").prefix(4)) }
    var posterURL: String? { Self.imageURL(poster_path, size: "w500") }
    func backdropURL(_ size: String = "w780") -> String? {
        Self.imageURL(backdrop_path, size: size)
    }
    // TMDB 图片路径归一单源：海报/背景/选集剧照/演员头像/剧照行
    // 共用（空/空白回 nil、完整 URL 原样、缺前导斜杠补斜杠）；
    // 旧版头像/剧照行各自裸拼 w185+path，path 为完整 URL 或缺
    // 斜杠时拼出坏地址恒占位（选集剧照/演员头像不出同族）
    static func imageURL(_ path: String?, size: String) -> String? {
        let t = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return t }
        return "https://image.tmdb.org/t/p/\(size)" + (t.hasPrefix("/") ? t : "/" + t)
    }
}
struct TMDBResponse: Codable { var results: [TMDBItem]; var total_pages: Int? }

// 分区样式（2026-12-21 用户令）：每分区可选海报墙/横版卡/榜单/大图，
// 按分区 id 持久化 home.sectionStyles，编辑页逐行选、首页即时生效。
enum HomeSectionStyle: String, CaseIterable {
    case poster, landscape, ranking, large
    var label: String {
        switch self {
        case .poster: return "海报墙"
        case .landscape: return "横版卡"
        case .ranking: return "榜单"
        case .large: return "大图"
        }
    }
    static func load() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: "home.sectionStyles") as? [String: String] ?? [:]
    }
    static func save(_ styles: [String: String]) {
        UserDefaults.standard.set(styles, forKey: "home.sectionStyles")
    }
}

// 首页分区单源目录:TMDB 分区 id 只认 sectionDefs,首页与编辑页共用
// all/ordered/defaultHidden;旧编辑页自带 18 区表漏平台/趋势 6 区,
// 首页 allBlockIds 又只认已加载 sections,排序/显隐两边对不上。
enum HomeBlockCatalog {
    static var tmdbIds: [String] { TMDBHomeView.sectionDefs().map(\.0) }
    static func all(modules: [JSModule]) -> [String] {
        ["continue"] + tmdbIds + modules.map { "module:" + $0.id }
    }
    static func defaultHidden(modules: [JSModule]) -> Set<String> {
        Set(modules.dropFirst(6).map { "module:" + $0.id })
    }
    static func ordered(modules: [JSModule], order: [String],
                        hidden: Set<String>, edited: Bool) -> [String] {
        let visible = all(modules: modules).filter {
            !hidden.contains($0) && (edited || !defaultHidden(modules: modules).contains($0))
        }
        guard !order.isEmpty else { return visible }
        return visible.sorted {
            (order.firstIndex(of: $0) ?? 999) < (order.firstIndex(of: $1) ?? 999)
        }
    }
}

struct TMDBHomeView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject private var historyStore = HistoryStore.shared
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    @AppStorage("catBase") private var catBase = ""
    @State private var sections: [(String, [TMDBItem])] = []
    // Rex 分区模块化（2026-12-21 用户令）：首页=分区墙，继续观看/
    // TMDB 分区/每个模块入口各一分区，统一排序显隐；旧版只有 TMDB
    // 分区写死、编辑藏设置且读 UD 不刷新。模块分区默认开前 6 个
    // （懒加载滚到才拉 home），编辑过后以用户显隐为准。
    @State private var layoutOrder: [String] = UserDefaults.standard.stringArray(forKey: "home.sectionOrder") ?? []
    @State private var layoutHidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "home.hiddenSections") ?? [])
    @State private var layoutEdited = UserDefaults.standard.bool(forKey: "home.layoutEdited")
    @State private var showLayout = false
    @State private var sectionStyles: [String: String] = HomeSectionStyle.load()
    private func reloadLayout() {
        layoutOrder = UserDefaults.standard.stringArray(forKey: "home.sectionOrder") ?? []
        layoutHidden = Set(UserDefaults.standard.stringArray(forKey: "home.hiddenSections") ?? [])
        layoutEdited = UserDefaults.standard.bool(forKey: "home.layoutEdited")
        sectionStyles = HomeSectionStyle.load()
    }
    private var orderedBlocks: [String] {
        HomeBlockCatalog.ordered(modules: store.modules, order: layoutOrder,
                                 hidden: layoutHidden, edited: layoutEdited)
    }
    private var orderedSections: [(String, [TMDBItem])] {
        sections.filter { orderedBlocks.contains($0.0) }
    }
    @State private var loading = false
    @State private var error: String?
    @State private var loadGen = 0
    @State private var failedSections: [String] = []
    @State private var showSearch = false
    // 片3-5 播放/详情返回恢复可见内容：跟踪在屏分区，
    // 离开首页时快照最靠前可见分区，返回时滚回该分区
    // （NavigationStack 本身保滚动位，此为视图重建兜底）
    @State private var visibleBlocks: Set<String> = []
    @State private var restoreBlock: String? = nil

    // 继续观看只留点播：直播条目（ref 标 live/模块 contentType
    // 直播/标题段级直播）不混入；同模块同条目去重保最新
    private var continueEntries: [HistoryEntry] {
        var seen = Set<String>()
        return historyStore.entries.filter { e in
            if case .object(let obj)? = e.itemRef {
                if let v = obj["isLive"]?.stringValue,
                   LiveClassifier.boolValue(v) == true { return false }
                if let t = obj["type"]?.stringValue,
                   LiveClassifier.typeIndicatesLive(t) == true { return false }
                if let st = obj["status"]?.stringValue,
                   LiveClassifier.nameIndicatesLive(st) { return false }
            }
            if let mid = e.moduleId,
               let m = store.modules.first(where: { $0.id == mid }),
               let ct = m.contentType,
               LiveClassifier.typeIndicatesLive(ct) == true { return false }
            let key = (e.moduleId ?? "") + "|" + (e.itemId ?? e.title)
            return seen.insert(key).inserted
        }
    }
    // 继续观看分区（有/无 TMDB Key 共用，无 Key 首页不再是死页 P1-1）
    @ViewBuilder private var continueWatchingSection: some View {
        if !continueEntries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("继续观看").font(.title3.bold())
                    Spacer()
                    NavigationLink { HistoryView() } label: {
                        Text("历史").font(.subheadline)
                    }
                }.padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(continueEntries.prefix(16)) { e in
                            NavigationLink {
                                if let mid = e.moduleId, mid.hasPrefix("cat|"), let iid = e.itemId {
                                    if let rec = CatSite.fromHistory(moduleId: mid, currentBase: catBase) {
                                        CatDetailView(
                                            base: rec.base,
                                            site: rec.site,
                                            item: CatItem(vod_id: iid, vod_name: e.title, vod_pic: e.poster,
                                                          vod_remarks: nil, vod_year: nil, vod_content: nil,
                                                          vod_play_from: nil, vod_play_url: nil))
                                    } else {
                                        Text("旧记录无来源，重新播放一次即可续播").foregroundStyle(.secondary)
                                    }
                                } else if let mid = e.moduleId, mid.hasPrefix("emby|"), let iid = e.itemId,
                                          let server = embyStore.servers.first(where: { "emby|" + $0.id == mid }) {
                                    EmbyDetailView(server: server,
                                                   item: EmbyItem(Id: iid, Name: e.title,
                                                                  type: { if case .string(let t)? = e.itemRef { return t }; return nil }()))
                                } else if let mid = e.moduleId, let iid = e.itemId,
                                   let m = store.modules.first(where: { $0.id == mid }) {
                                    DetailView(module: m, item: { var it = Item(id: iid, title: e.title, poster: e.poster); it.ref = e.itemRef; return it }())
                                } else {
                                    Text("旧记录无来源，重新播放一次即可续播").foregroundStyle(.secondary)
                                }
                            } label: {
                            // 补-05 宽横卡：历史无 backdrop 字段，海报左
                            // (16:10 裁切) + 标题/看到/进度条右；点击
                            // 目的地逻辑不变，只换 label 形态
                            HStack(alignment: .top, spacing: 12) {
                                Theme.surfaceMuted.frame(width: 128, height: 80)
                                    .overlay { PosterImage(urlString: e.poster,
                                           module: e.moduleId.flatMap { mid in store.modules.first { $0.id == mid } },
                                           baseURL: (e.moduleId?.hasPrefix("cat|") == true) ? catBase : nil) }
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(e.title).font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Spacer(minLength: 0)
                                    // 片3-4 续播信息：看到/共/已看%（总时长
                                    // 无记录只显看到，不编造）；无进度显
                                    // 上次打开时间，不留空白行
                                    if let resume = historyStore.resumeInfoText(e) {
                                        Text(resume)
                                            .font(.caption).foregroundStyle(Theme.accent)
                                            .lineLimit(1)
                                        if let f = historyStore.progressFraction(e) {
                                            GeometryReader { bar in
                                                Capsule().fill(Theme.accentSoft)
                                                    .overlay(alignment: .leading) {
                                                        Capsule().fill(Theme.accent)
                                                            .frame(width: max(4, bar.size.width * f), height: 4)
                                                    }
                                            }.frame(height: 4)
                                        }
                                    } else {
                                        Text(e.date, style: .relative)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(height: 80)
                            }
                            .padding(10)
                            .frame(width: 320, alignment: .leading)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                                .stroke(Theme.separator, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            // 片3-4 继续观看长按菜单：续播信息+
                            // 添加到（待看/播放列表）+移除/清进度，
                            // 触感与菜单同开
                            .contextMenu {
                                if let resume = historyStore.resumeInfoText(e) {
                                    Button {} label: {
                                        Label(resume, systemImage: "play.circle")
                                    }.disabled(true)
                                }
                                if let mid = e.moduleId, let iid = e.itemId {
                                    AddToMenuItems(
                                        moduleId: mid,
                                        item: { var it = Item(id: iid, title: e.title, poster: e.poster); it.ref = e.itemRef; return it }())
                                }
                                Section {
                                    if historyStore.progressSeconds(e) != nil,
                                       e.progressKey != nil {
                                        Button {
                                            historyStore.clearProgress(e)
                                            AddToFeedback.confirm("已清除续播进度")
                                        } label: {
                                            Label("清除续播进度",
                                                  systemImage: "gobackward")
                                        }
                                    }
                                    Button(role: .destructive) {
                                        historyStore.remove(ids: [e.id])
                                        AddToFeedback.confirm("已从继续观看移除")
                                    } label: {
                                        Label("从继续观看移除",
                                              systemImage: "trash")
                                    }
                                }
                            }
                            .longPressHaptic()
                        }
                    }
                    .horizontalScrollSnapLayout()
                }
                .horizontalScrollSnap(inset: 16)
            }
        }
    }

    // 首页顶部沉浸头图轮播：首分区有 backdrop 的条目分页横滑
    // （旧版只取首条一张、划不动就一页，2026-12-21 真机实锤）；
    // 点进详情与分区卡同路，无 backdrop 不占位
    @State private var heroIndex = 0
    private var heroItems: [TMDBItem] {
        var seen = Set<String>()
        // 空串/纯空白 backdrop 不算有图（旧版 != nil 放行，
        // 头图拼 w780+"" 落空白页）；统一走 backdropURL() 判空
        return (orderedSections.first?.1 ?? [])
            .filter { $0.backdropURL() != nil
                && seen.insert($0.id).inserted }
            .prefix(8).map { $0 }
    }
    // 片3-4 轮播前景自适应不闪：只认已缓存 backdrop 的
    // 平均色亮度（cachedTint 不发网络请求），亮图切深字+
    // 白渐变、暗图/未缓存维持白字+黑渐变；颜色切换关
    // 动画，轮播换页不闪色。未缓存时不异步改色（图到齐
    // 后下轮轮到才生效），避免加载完成瞬间前景跳变。
    private func heroForeground(_ item: TMDBItem)
        -> (title: Color, sub: Color, gradient: Color) {
        if let tint = PosterImage.cachedTint(
            urlString: item.backdropURL(), module: nil, memoryOnly: true) {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            tint.getRed(&r, green: &g, blue: &b, alpha: &a)
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            if lum > 0.72 {
                return (.black, .black.opacity(0.75), .white.opacity(0.82))
            }
        }
        return (.white, .white.opacity(0.85), .black.opacity(0.75))
    }
    @ViewBuilder private var homeHero: some View {
        let items = heroItems
        if !items.isEmpty {
            VStack(spacing: 8) {
                TabView(selection: $heroIndex) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        NavigationLink(value: item) {
                            let fg = heroForeground(item)
                            ZStack(alignment: .bottomLeading) {
                                Color.clear.frame(height: 220)
                                    .overlay { PosterImage(urlString: item.backdropURL()) }
                                    .clipped()
                                LinearGradient(stops: [.init(color: .clear, location: 0.35),
                                                       .init(color: fg.gradient, location: 1)],
                                               startPoint: .top, endPoint: .bottom)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.displayTitle).font(.title3.bold())
                                        .foregroundStyle(fg.title).lineLimit(2)
                                    if let v = item.vote_average, v > 0 {
                                        Text(String(format: "★ %.1f  %@", v, item.year))
                                            .font(.caption).foregroundStyle(fg.sub)
                                    }
                                }.padding(16)
                                // 前景色不参与轮播动画，换页不闪
                                .animation(nil, value: heroIndex)
                            }
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.xl))
                            .clipped()
                        }
                        .buttonStyle(.plain)
                        .contextMenu { AddToMenuItems(tmdbItem: item) }
                        .longPressHaptic()
                        .tag(idx)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(height: 220)
                .clipped()
                if items.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(items.indices, id: \.self) { i in
                            Capsule()
                                .fill(i == heroIndex ? Theme.accent : Color.secondary.opacity(0.35))
                                .frame(width: i == heroIndex ? 16 : 6, height: 6)
                        }
                    }
                    .animation(Theme.Motion.base, value: heroIndex)
                }
            }
            .padding(.horizontal, 16)
            .onChange(of: items.map(\.id)) { _ in
                if heroIndex >= items.count { heroIndex = 0 }
            }
            // task 身份认条目 id 集（旧版只认 count，同数换批
            // 轮播不停/索引指旧批）；减动效不自动轮播
            .task(id: items.map(\.id).joined(separator: ",")) {
                guard items.count > 1, !reduceMotion else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if Task.isCancelled { break }
                    withAnimation(Theme.Motion.hero) { heroIndex = (heroIndex + 1) % items.count }
                }
            }
        }
    }

    @ViewBuilder private func homeBlock(_ block: String) -> some View {
        if block == "continue" {
            continueWatchingSection
        } else if block.hasPrefix("module:"),
                  let m = store.modules.first(where: { "module:" + $0.id == block }) {
            ModuleHomeSectionView(module: m, style: HomeSectionStyle(rawValue: sectionStyles[block] ?? "") ?? .poster)
        } else if let section = sections.first(where: { $0.0 == block }) {
            tmdbSection(section)
        }
    }
    @ViewBuilder private func tmdbSection(_ section: (String, [TMDBItem])) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink {
                TMDBGridView(title: section.0, initial: section.1, path: sectionPath(section.0))
            } label: {
                HStack {
                    Text(section.0).font(.title3.bold())
                    Image(systemName: "chevron.right").font(.subheadline.bold())
                        .foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal, 16)
            }.buttonStyle(.plain)
            tmdbSectionBody(section)
        }
    }

    @ViewBuilder private func tmdbSectionBody(_ section: (String, [TMDBItem])) -> some View {
        let style = HomeSectionStyle(rawValue: sectionStyles[section.0] ?? "") ?? .poster
        switch style {
        case .ranking:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(section.1.prefix(10).enumerated()), id: \.element.id) { idx, item in
                    NavigationLink(value: item) {
                        HStack(spacing: 12) {
                            Text("\(idx + 1)").font(.title3.bold())
                                .foregroundStyle(idx < 3 ? Theme.accent : .secondary)
                                .frame(width: 28)
                            Color.clear.frame(width: 44, height: 62)
                                .overlay { PosterImage(urlString: item.posterURL) }
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.displayTitle).font(.subheadline.weight(.medium)).lineLimit(1)
                                if let v = item.vote_average, v > 0 {
                                    Text(String(format: "★ %.1f  %@", v, item.year))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            }.padding(.horizontal, 16)
                    }.buttonStyle(.plain)
                    .contextMenu { AddToMenuItems(tmdbItem: item) }
                    .longPressHaptic()
                }
            }
        case .poster, .landscape, .large:
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(section.1) { item in
                        NavigationLink(value: item) {
                            VStack(alignment: .leading, spacing: 6) {
                                Color.clear
                                    .frame(width: style == .poster ? 118 : (style == .large ? 320 : 200),
                                           height: style == .poster ? 164 : (style == .large ? 180 : 112))
                                    .overlay { PosterImage(urlString: style == .poster ? item.posterURL : (item.backdropURL() ?? item.posterURL)) }
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                Text(item.displayTitle).font(.footnote.weight(.medium))
                                    .lineLimit(2)
                                    .frame(width: style == .poster ? 118 : (style == .large ? 320 : 200), alignment: .leading)
                                if let v = item.vote_average, v > 0 {
                                    Text(String(format: "★ %.1f  %@", v, item.year))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }.buttonStyle(.plain)
                        .contextMenu { AddToMenuItems(tmdbItem: item) }
                        .longPressHaptic()
                    }
                }
                .horizontalScrollSnapLayout()
            }
            .horizontalScrollSnap(inset: 16)
        }
    }

    // TMDB 状态只占内联一行:无 Key/加载/报错不许整页堵死
    // 继续观看与模块分区(半糖等贴首页照常出卡)。
    @ViewBuilder private var tmdbStatusRow: some View {
        if tmdbKey.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("快捷入口").font(.title3.bold())
                NavigationLink { LibraryView() } label: {
                    Label("媒体库（模块 / Emby / 猫源）", systemImage: "externaldrive.fill")
                }
                NavigationLink { WatchlistView() } label: {
                    Label("待看", systemImage: "bookmark.fill")
                }
                Button { showSearch = true } label: {
                    Label("全局搜索（模块 / Emby / 猫源）", systemImage: "magnifyingglass")
                }
                Text("填入 TMDB API Key 后，首页还会按电影 / 剧集 / 动漫分区展示热门（设置 → TMDB）。")
                    .font(.footnote).foregroundStyle(.secondary)
            }.padding(.horizontal, 16)
        } else if loading && sections.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                Text("TMDB 分区加载中…").font(.footnote).foregroundStyle(.secondary)
            }.padding(.horizontal, 16)
        } else if let error, sections.isEmpty {
            HStack(spacing: 10) {
                Text(error).font(.footnote).foregroundStyle(.secondary)
                Button("重试") { Task { await load(force: true) } }
                    .font(.footnote.bold())
            }.padding(.horizontal, 16)
        } else if !failedSections.isEmpty {
            HStack(spacing: 10) {
                Text("分区加载失败：\(failedSections.joined(separator: "、"))")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("重试") { Task { await load(force: true) } }
                    .font(.footnote.bold())
            }.padding(.horizontal, 16)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        homeHero.id("__hero")
                        ForEach(orderedBlocks, id: \.self) { block in
                            homeBlock(block)
                                .id(block)
                                .onAppear { visibleBlocks.insert(block) }
                                .onDisappear { visibleBlocks.remove(block) }
                        }
                        tmdbStatusRow
                    }
                    .padding(.vertical, 16)
                }
                // 下拉刷新全首页：TMDB 分区 + 全部模块分区 +
                // 编排/Key 重读（旧版只刷 TMDB，模块分区下拉
                // 纹丝不动是假刷新）
                .refreshable { await refreshHome() }
                .onDisappear {
                    // 快照最靠前可见分区（orderedBlocks 序）
                    restoreBlock = orderedBlocks
                        .first { visibleBlocks.contains($0) }
                }
                .onAppear {
                    guard let target = restoreBlock,
                          target != orderedBlocks.first,
                          orderedBlocks.contains(target) else { return }
                    restoreBlock = nil
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 60_000_000)
                        proxy.scrollTo(target, anchor: .top)
                    }
                }
                // 继续观看封面预热（播放返回后新条目海报先入缓存）
                .task(id: continueEntries.map(\.id).joined(separator: ",")) {
                    PosterImage.preheat(continueEntries.prefix(12).map { e in
                        PosterImage.PreheatTarget(
                            urlString: e.poster,
                            module: e.moduleId.flatMap { mid in
                                store.modules.first { $0.id == mid } },
                            baseURL: (e.moduleId?.hasPrefix("cat|") == true)
                                ? catBase : nil)
                    })
                }
                }
            }
            .navigationTitle("Merlin 播放器")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    NavigationLink { RankingView() } label: { Image(systemName: "chart.bar.fill") }
                    NavigationLink { WidgetsView() } label: { Image(systemName: "square.grid.2x2.fill") }
                    Button { showLayout = true } label: { Image(systemName: "slider.horizontal.3") }
                    Button { showSearch = true } label: { Image(systemName: "magnifyingglass") }
                }
            }
            .fullScreenCover(isPresented: $showSearch) { GlobalSearchView() }
            .sheet(isPresented: $showLayout, onDismiss: reloadLayout) {
                NavigationStack { HomeLayoutView(modules: store.modules) }
            }
            .onAppear {
                reloadLayout()
                // TMDB Key 回首页重读：设置页改 Key 后 Tab 切回
                // 须生效（旧版 @State 初值定死，改 Key 要杀 App）；
                // task(id: tmdbKey) 随值变自动重拉/清分区
                let key = (CredentialStore.get(SettingsKey.tmdbKey) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if key != tmdbKey { tmdbKey = key }
            }
            .navigationDestination(for: TMDBItem.self) { item in
                TMDBDetailView(item: item)
            }
            .task(id: tmdbKey) {
                if tmdbKey.isEmpty {
                    // Key 清空：旧分区一并清，不留无 Key 旧数据
                    loadGen += 1; loading = false
                    sections = []; error = nil; failedSections = []
                } else { await load() }
            }
        }
    }

    /// 下拉刷新：编排与 TMDB Key 重读、模块分区全量 force
    /// 重拉（通知 all 标志，在屏分区同口径）、TMDB 分区
    /// force 重拉并等其完成（refreshable 菊花与真拉同寿命）。
    private func refreshHome() async {
        reloadLayout()
        let key = (CredentialStore.get(SettingsKey.tmdbKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if key != tmdbKey { tmdbKey = key }
        NotificationCenter.default.post(
            name: RexActionRunner.refreshNotification, object: nil,
            userInfo: ["all": true])
        if !tmdbKey.isEmpty { await load(force: true) }
    }

    // 分区单份配置表（P1-1）：首页加载与网格翻页共用，日期动态生成不写死年份。
    // 每个分区必须有自己的 path，新增分区只加这一处。
    static func sectionDefs() -> [(String, String)] {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let today = f.string(from: Date())
        return [
            ("电影", "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(today)&vote_count.gte=10&with_original_language=zh"),
            ("剧集", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(today)&vote_count.gte=10&with_original_language=zh"),
            ("动漫", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(today)&vote_count.gte=10&with_genres=16&with_original_language=ja"),
            ("欧美剧", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(today)&vote_count.gte=10&with_original_language=en"),
            // 靠齐6 播出平台分区：discover tv with_networks，
            // 拼法与上方分区一致（fetch 统一补 api_key/language）
            ("Netflix", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=213"),
            ("Disney+", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=2737"),
            ("HBO", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=49"),
            ("Apple TV+", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=2552"),
            ("Prime Video", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=1024"),
            ("今日趋势榜", "trending/all/day?"), ("本周趋势榜", "trending/all/week?"),
            ("热门电影", "movie/popular?"), ("热门剧集", "tv/popular?"),
            ("高分电影", "movie/top_rated?"), ("高分剧集", "tv/top_rated?"),
            ("正在热映", "movie/now_playing?"), ("今日播出", "tv/airing_today?"),
            ("韩剧", "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_original_language=ko"),
            ("日剧", "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_original_language=ja"),
            ("动作电影", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=28"),
            ("喜剧电影", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=35"),
            ("爱情电影", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=10749"),
            ("科幻电影", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=878"),
            ("综艺", "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_genres=10764&with_original_language=zh"),
            ("纪录片", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=99"),
        ]
    }
    private func sectionPath(_ name: String) -> String {
        Self.sectionDefs().first { $0.0 == name }?.1
            ?? "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10"
    }

    private func fetch(_ path: String, key: String) async throws -> [TMDBItem] {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "api_key", value: key),
            URLQueryItem(name: "language", value: "zh-CN")]
        guard let url = comps.url else { throw JSError.message("TMDB 地址无效") }
        let (data, resp) = try await URLSession.shared.data(from: url)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("TMDB 请求失败 HTTP \(http.statusCode)，检查 Key")
        }
        // 重复 id 去重保首条：API 回包同 id 两条会让 ForEach
        // 身份冲突（卡片串位/警告），入列前统一去重
        var seen = Set<String>()
        return try JSONDecoder().decode(TMDBResponse.self, from: data)
            .results.filter { seen.insert($0.id).inserted }
    }

    private struct CachedSection: Codable { var name: String; var items: [TMDBItem] }
    // 片3-5 首页缓存预热：头图 backdrop + 前三分区海报
    // 提前入缓存，快滚到时直接命中；单批封顶在 preheat 内
    private func preheatHomeCovers() {
        var targets: [PosterImage.PreheatTarget] = []
        targets += heroItems.map {
            PosterImage.PreheatTarget(urlString: $0.backdropURL())
        }
        for section in orderedSections.prefix(3) {
            targets += section.1.prefix(6).map {
                PosterImage.PreheatTarget(urlString: $0.posterURL)
            }
        }
        PosterImage.preheat(targets)
    }
    private func load(force: Bool = false) async {
        // 短时缓存 + stale-while-revalidate（P1-1）：先显缓存，30 分钟内不重复拉 18 分区
        // v2：平台分区新增，旧缓存无此五区须重拉
        let cacheKey = "home.tmdbCache.v2", cacheDateKey = "home.tmdbCache.date"
        // 缓存绑 Key 指纹（只存哈希）：换 Key 不显旧 Key 的分区
        let fingerprint = String(HamoFile.sha256(tmdbKey).prefix(16))
        if UserDefaults.standard.string(forKey: "home.tmdbCache.fingerprint") != fingerprint {
            UserDefaults.standard.removeObject(forKey: cacheKey)
            UserDefaults.standard.removeObject(forKey: cacheDateKey)
            UserDefaults.standard.set(fingerprint, forKey: "home.tmdbCache.fingerprint")
            sections = []
        }
        if sections.isEmpty,
           let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode([CachedSection].self, from: data),
           !cached.isEmpty {
            sections = cached.map { ($0.name, $0.items) }
            preheatHomeCovers()
        }
        if !force, !sections.isEmpty,
           let at = UserDefaults.standard.object(forKey: cacheDateKey) as? Date,
           Date().timeIntervalSince(at) < 1800 { return }
        loadGen += 1; let gen = loadGen; let key = tmdbKey
        loading = true; error = nil
        let defs = Self.sectionDefs()
        var collected: [String: [TMDBItem]] = [:]
        var failed: [String] = []
        // 并发上限 6 分批（旧版 4+14 全并发），单分区失败记名可重试不吞成空
        for batchStart in stride(from: 0, to: defs.count, by: 6) {
            let batch = Array(defs[batchStart..<min(batchStart + 6, defs.count)])
            await withTaskGroup(of: (String, [TMDBItem]?).self) { group in
                for (name, path) in batch {
                    group.addTask { (name, try? await self.fetch(path, key: key)) }
                }
                for await (name, items) in group {
                    if let items { collected[name] = items } else { failed.append(name) }
                }
            }
            guard gen == loadGen else { return }
        }
        let result = defs.compactMap { d -> (String, [TMDBItem])? in
            guard let items = collected[d.0], !items.isEmpty else { return nil }
            return (d.0, items)
        }
        if result.isEmpty {
            if sections.isEmpty { error = "TMDB 分区全部加载失败，检查 Key 与网络后重试" }
        } else {
            sections = result
            preheatHomeCovers()
            if let data = try? JSONEncoder().encode(
                result.map { CachedSection(name: $0.0, items: $0.1) }) {
                UserDefaults.standard.set(data, forKey: cacheKey)
                UserDefaults.standard.set(Date(), forKey: cacheDateKey)
            }
        }
        failedSections = defs.map(\.0).filter { failed.contains($0) }
        if gen == loadGen { loading = false }
    }
}

struct TMDBGridView: View {
    let title: String
    let initial: [TMDBItem]
    let path: String
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    @State private var items: [TMDBItem] = []
    @State private var page = 1
    @State private var loading = false
    @State private var year = 0
    @State private var genre = 0
    @State private var loadGen = 0
    @State private var loadingGen = -1
    @State private var hasMore = true
    @State private var filterPicker: FilterPickerRequest? = nil
    private let genres: [(String, Int)] = [("全部",0),("动作",28),("喜剧",35),("爱情",10749),("科幻",878),("悬疑",9648),("恐怖",27),("剧情",18),("动画",16),("犯罪",80),("战争",10752)]
    // run351:430 type-check 超时拆分：body 只组装，筛选栏/网格/格子各单独 type-check，逻辑零改动
    // 片3-6 年份改长列表（全部+近 36 年）：旧版只给近 9 年，
    // 老片年份选不到；长列表走可滚动选择器跳选中项
    private var yearOptions: [Int] {
        [0] + (0...35).map { Calendar.current.component(.year, from: Date()) - $0 }
    }
    var body: some View {
        VStack(spacing: 0) {
            yearFilterBar
            genreFilterBar
            gridScroll
        }
        .filterPickerSheet($filterPicker)
    }
    @ViewBuilder private var yearFilterBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    FilterPickerButton(count: yearOptions.count) {
                        filterPicker = FilterPickerRequest(
                            title: "年份",
                            options: yearOptions.map {
                                (id: String($0),
                                 label: $0 == 0 ? "全部年份" : "\($0)") },
                            selectedId: String(year),
                            onSelect: { id in
                                guard let y = Int(id), y != year else { return }
                                year = y; Task { await reload() }
                            })
                    }
                    ForEach(yearOptions, id: \.self) { y in
                        filterChip(label: y == 0 ? "全部年份" : "\(y)", selected: year == y) {
                            year = y; Task { await reload() }
                        }
                        .id("year|\(y)")
                    }
                }.padding(.vertical, 8)
            }
            // chip 行不套吸附（横滚吸附口径），边距走 contentMargins
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .onChange(of: year) { _, newYear in
                if let idx = yearOptions.firstIndex(of: newYear), idx >= 4 {
                    withAnimation(Theme.Motion.scroll) {
                        proxy.scrollTo("year|\(newYear)", anchor: .center)
                    }
                }
            }
        }
    }
    @ViewBuilder private var genreFilterBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(genres, id: \.1) { g in
                        filterChip(label: g.0, selected: genre == g.1) {
                            genre = g.1; Task { await reload() }
                        }
                        .id("genre|\(g.1)")
                    }
                }.padding(.bottom, 8)
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .onChange(of: genre) { _, newGenre in
                if let idx = genres.firstIndex(where: { $0.1 == newGenre }),
                   idx >= 4 {
                    withAnimation(Theme.Motion.scroll) {
                        proxy.scrollTo("genre|\(newGenre)", anchor: .center)
                    }
                }
            }
        }
    }
    private func filterChip(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .font(.subheadline.bold())
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(selected ? Theme.accent : Theme.accentSoft, in: Capsule())
            .overlay(Capsule().stroke(selected ? Color.clear : Theme.chipBorder, lineWidth: 1))
            .foregroundStyle(selected ? .white : .primary)
            .buttonStyle(PressableButtonStyle())
    }
    @ViewBuilder private var gridScroll: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 16) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    gridCell(idx: idx, item: item)
                }
            }.padding(16)
            if loading { ProgressView().padding(.bottom, 20) }
            else if hasMore {
                Button("加载更多") { Task { await loadMore() } }.padding(.bottom, 20)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if items.isEmpty {
                items = initial
                if initial.isEmpty { await loadMore() }
            }
        }
    }
    private func gridCell(idx: Int, item: TMDBItem) -> some View {
        NavigationLink { TMDBDetailView(item: item) } label: {
            VStack(alignment: .leading, spacing: 6) {
                PosterImage(urlString: item.posterURL)
                    .aspectRatio(0.72, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                Text(item.displayTitle).font(.footnote.weight(.medium)).lineLimit(2)
                Text(item.year).font(.caption2).foregroundStyle(.secondary)
            }
        }.buttonStyle(PressableButtonStyle())
        .contextMenu { AddToMenuItems(tmdbItem: item) }
        .longPressHaptic()
        .onAppear { if idx >= items.count - 9 { Task { await loadMore() } } }
    }
    private func reload() async {
        loadGen += 1; let gen = loadGen
        page = 0; hasMore = true // 切筛选保留旧内容压暗替换，失败不整页空白
        await loadMore(gen: gen)
    }
    private func loadMore() async {
        await loadMore(gen: loadGen)
    }
    private func loadMore(gen: Int) async {
        guard gen == loadGen, hasMore, !(loading && loadingGen == gen) else { return }
        loading = true; loadingGen = gen; page += 1
        let reqPage = page; let reqYear = year; let reqGenre = genre; let reqKey = tmdbKey
        var fullPath = path
        if reqYear > 0 {
            fullPath += path.contains("movie") ? "&primary_release_year=\(reqYear)" : "&first_air_date_year=\(reqYear)"
        }
        if reqGenre > 0 {
            // 分区 path 里可能已有 with_genres，先剥掉再拼，避免重复参数
            if let r = fullPath.range(of: "&with_genres=") {
                let tail = fullPath[r.upperBound...]
                let rest = tail.firstIndex(of: "&").map { String(tail[$0...]) } ?? ""
                fullPath = String(fullPath[..<r.lowerBound]) + rest
            }
            fullPath += "&with_genres=\(reqGenre)"
        }
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + fullPath)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "api_key", value: reqKey),
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "page", value: String(reqPage))]
        var ok = false
        if let url = comps.url, let (data, _) = try? await URLSession.shared.data(from: url),
           let decoded = try? JSONDecoder().decode(TMDBResponse.self, from: data),
           gen == loadGen {
            ok = true
            let fresh = reqPage == 1 ? decoded.results
                : decoded.results.filter { r in !items.contains { $0.id == r.id } }
            if reqPage == 1 { items = fresh } else { items += fresh }
            hasMore = !fresh.isEmpty && (decoded.total_pages.map { reqPage < $0 } ?? true)
        }
        if gen == loadGen {
            if !ok { page = max(0, page - 1) } // 失败回滚，页脚重试不跳页
            loading = false
        }
    }
}

struct TMDBSeasonInfo: Codable, Identifiable, Hashable {
    var id: Int
    var season_number: Int
    var name: String?
    var episode_count: Int?
}
struct TMDBTVDetail: Codable { var seasons: [TMDBSeasonInfo]? }
struct TMDBEpisodeInfo: Codable, Identifiable, Hashable {
    var id: Int
    var episode_number: Int
    var name: String?
    var overview: String?
    var air_date: String?
    var runtime: Int?
    var still_path: String?
    // TMDB still_path 是相对路径（/xxx.jpg），拼 image CDN w300（still 合法尺寸
    // w92/w185/w300/original，无需鉴权）；容忍已是完整 URL / 缺前导斜杠 / 带空白
    var stillURL: String? {
        TMDBItem.imageURL(still_path, size: "w300")
    }
}
struct TMDBSeasonDetail: Codable { var episodes: [TMDBEpisodeInfo]? }


struct TMDBCastMember: Codable, Identifiable, Hashable {
    var id: Int
    var name: String
    var character: String?
    var profile_path: String?
    var order: Int?
}
struct TMDBCreditsResponse: Codable { var cast: [TMDBCastMember]? }
struct TMDBImagesResponse: Codable {
    struct Img: Codable, Hashable { var file_path: String? }
    var backdrops: [Img]?
    var posters: [Img]?
}
// 资源画质分组：只按线路名+集名里的画质标记分桶（模块名带 4K 字样会误桶，不参与），
// 顺序 4K→1080→720→其他（录屏排版）；4K 只认 4K/2160/UHD 实际标记，
// 蓝光/原盘多为 1080P 归 1080P（1080 原盘不再误桶 4K，带 4K 标记才进 4K）
enum QualityBucket {
    static func bucket(_ text: String) -> String {
        let t = text.lowercased()
        if t.contains("4k") || t.contains("2160") || t.contains("uhd") { return "4K" }
        if t.contains("1080") || t.contains("蓝光") || t.contains("原盘")
            || t.contains("超清") || t.contains("超高清") { return "1080P" }
        if t.contains("720") || t.contains("高清") { return "720P" }
        return "其他"
    }
    static let order = ["4K", "1080P", "720P", "其他"]
    // 画质优先排序键：4K 最小；播放行默认选最高画质变体用
    static func rank(_ bucket: String) -> Int { order.firstIndex(of: bucket) ?? order.count }
    // 格式徽标（用户令并入资源卡）：只认线路名+集名里的明确标记，
    // 无标记不编造。杜比全景声/Atmos 是音频标记，不冒充杜比视界；
    // 裸「杜比/Dolby」（非全景声语境）按站方简写认杜比档。
    // SDR 与杜比/HDR 互斥展示：同名带杜比/HDR 时不再挂 SDR
    static func badges(_ text: String) -> [String] {
        let t = text.lowercased()
        func token(_ pattern: String) -> Bool {
            RegexCache.matches("(?<![a-z0-9])" + pattern + "(?![a-z0-9])", in: t)
        }
        let atmos = token("atmos") || t.contains("全景声")
        // 剥掉全景声语境再判杜比视频档，防「杜比全景声」误升杜比视界
        var video = t
        // 杜比音频语境（全景声/Digital/音效）剥掉再判视频档：剥完剩的
        // 裸「杜比/Dolby」才是站方杜比视界简写，身份判据与徽标同源
        for phrase in ["dolby atmos", "dolbyatmos", "dolby digital",
                       "dolby audio", "杜比全景声", "全景声",
                       "杜比音效", "杜比数字", "杜比环绕"] {
            video = video.replacingOccurrences(of: phrase, with: " ")
        }
        let vision = video.contains("杜比视界") || video.contains("杜比影像")
            || video.contains("dolby vision") || video.contains("dolbyvision")
            || RegexCache.matches("(?<![a-z0-9])(dv|dovi)(?![a-z0-9])", in: video)
        let dolby = vision || video.contains("杜比")
            || RegexCache.matches("(?<![a-z0-9])dolby(?![a-z0-9])", in: video)
        // HDR 形态补全：HDR10Plus/HDR Vivid 旧版 token 边界全漏（hdr 后
        // 紧跟 10plus/vivid 非分隔），高动态范围中文标记同漏
        let hdr = token("hdr10\\+") || token("hdr10plus") || token("hdr10")
            || token("hdr") || token("hlg") || token("hdrvivid")
            || t.contains("hdr vivid") || t.contains("高动态范围")
        var out: [String] = []
        if vision { out.append("杜比视界") } else if dolby { out.append("杜比") }
        if hdr { out.append("HDR") }
        if atmos { out.append("Atmos") }
        if !dolby, !hdr, token("sdr") { out.append("SDR") }
        return out
    }
    // 编码徽标（线路列表行）：只认名称里明确标记，无标记不编造；
    // HEVC/H.265/x265 归一 HEVC，AVC/H.264/x264 归一 AVC
    static func codecBadges(_ text: String) -> [String] {
        let t = text.lowercased()
        var out: [String] = []
        if t.contains("hevc") || t.contains("h.265") || t.contains("h265") || t.contains("x265") {
            out.append("HEVC")
        } else if t.contains("avc") || t.contains("h.264") || t.contains("h264") || t.contains("x264") {
            out.append("AVC")
        }
        if t.contains("av1") { out.append("AV1") }
        if t.contains("vp9") { out.append("VP9") }
        out += badges(text)
        return out
    }
    // HDR10 路由判据（名称侧）：明确 HDR 标记且非杜比视界/杜比档；
    // 杜比保留 Aether（FS 免费版 P5 绿屏），设置关转 SDR 时不路由
    static func isHDR10Name(_ text: String) -> Bool {
        let found = badges(text)
        // 明确 SDR 与 HDR 同现（HDR转SDR/SDR版）实际是 SDR 或双版歧义：
        // 名称不路由，交流内预探定案，防 SDR 片误进 FS 转色
        let explicitSDR = RegexCache.matches(
            "(?<![a-z0-9])sdr(?![a-z0-9])", in: text.lowercased())
        return found.contains("HDR") && !explicitSDR
            && !found.contains("杜比视界") && !found.contains("杜比")
    }
    static func isDolbyVisionName(_ text: String) -> Bool {
        // 裸「杜比/Dolby」徽标与「杜比视界」同为杜比身份（音频语境已在
        // badges 剥掉）：旧版只认杜比视界，裸杜比集不进 HDR 路由也不受
        // 杜比守卫，粘性/回退/卡顿记忆可把杜比送进 FS（监工 FAIL）
        let found = badges(text)
        return found.contains("杜比视界") || found.contains("杜比")
    }
    // HDR 身份单一真源：名称/服务端(Emby)/流内预探三路证据只在此合并，
    // 优先级杜比 > HDR10 > SDR 实锤 > 未知。各宿主/回退/粘性只认此结论，
    // 不再各拼 isHDR10Name/embyHDR/probeHDR 布尔（旧拼法漏 probeDolby
    // 压 embyHDR、nameDolby 压 embyHDR 等组合，杜比被送进 FS）。
    enum HDRContentIdentity { case dolbyVision, hdr10, sdr, unknown }
    static func resolveHDRIdentity(name: String,
                                   serverDolby: Bool, serverHDR: Bool,
                                   probeDolby: Bool, probeHDR: Bool,
                                   nameRefuted: Bool) -> HDRContentIdentity {
        // 任一路杜比证据即杜比：DV P8 带 HDR10 基础层，服务端/预探可同时
        // 报 HDR，杜比必须压过 HDR10 进 Aether，不进 FS 转 SDR
        // 名称杜比与名称 HDR 同口径只临时起始：流内 SDR 实锤
        // (nameRefuted) 可纠回，防裸「杜比」音频简写误判把 SDR
        // 集永久钉 Aether；服务端/预探杜比实锤不被纠回推翻
        if serverDolby || probeDolby
            || (isDolbyVisionName(name) && !nameRefuted) {
            return .dolbyVision
        }
        // 服务端/流内 HDR 实锤不被名称纠回推翻；名称 HDR 只在未被流内
        // SDR 实锤纠回时算数（名称只临时起始）
        if serverHDR || probeHDR || (isHDR10Name(name) && !nameRefuted) {
            return .hdr10
        }
        return nameRefuted ? .sdr : .unknown
    }
    static var hdrRouteFSEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKey.hdrToSDR) as? Bool ?? true
    }
    // 同画质格式排序键：杜比 > HDR > SDR > 无标记；Atmos 只挂徽标不参与
    static func formatRank(_ text: String) -> Int {
        let found = badges(text)
        if found.contains("杜比视界") || found.contains("杜比") { return 0 }
        if found.contains("HDR") { return 1 }
        if found.contains("SDR") { return 2 }
        return 3
    }
    // 文件名里解析大小（2.0GB/800MB 等）作同画质码率代理；无大小回 0 不编造。
    // 收窄口径：数字须有左边界（前字非字母数字，不抓 EP12GB 这类尾巴数字；
    // 点号是文件名分隔符放行，HDR.18.5GB 要能抓）、单位只认
    // TB/GB/MB/KB 全称（单字母 G/M 会误抓 5G/60M，混写 Mb/Gb 是比特不认）、
    // 单位后跟字母或 /s 是码率（10Mbps/10MB/s）不抓
    static func parseSize(_ text: String) -> Double {
        let pattern = #"(?<![0-9A-Za-z])([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB|KB|tb|gb|mb|kb)(?![A-Za-z]|/s(?![A-Za-z]))"#
        guard let re = RegexCache.regex(pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numRange = Range(m.range(at: 1), in: text),
              let unitRange = Range(m.range(at: 2), in: text),
              let value = Double(text[numRange]) else { return 0 }
        switch text[unitRange].uppercased() {
        case "TB": return value * 1_099_511_627_776
        case "GB": return value * 1_073_741_824
        case "MB": return value * 1_048_576
        case "KB": return value * 1_024
        default: return 0
        }
    }
    // 大小单源展示：原样回文件名里的大小词（957MB/5.23GB），
    // 不再二进制解析后用十进制 ByteCountFormatter 重格式化
    // （真机 957MB→1GB、5.23GB→5.62GB、1.9GB→2.04GB 对不上）
    static func sizeText(_ text: String) -> String? {
        let pattern = #"(?<![0-9A-Za-z])([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB|KB|tb|gb|mb|kb)(?![A-Za-z]|/s(?![A-Za-z]))"#
        guard let re = RegexCache.regex(pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numRange = Range(m.range(at: 1), in: text),
              let unitRange = Range(m.range(at: 2), in: text)
        else { return nil }
        return String(text[numRange]) + text[unitRange].uppercased()
    }
    // 同集只留最优三个（用户定版）：画质优先，同画质先比格式（杜比>HDR>SDR）再比码率/大小，
    // 无速度数据按原顺序不编造；三个名额尽量不同档（一档一个最优），
    // 不足三档才同档补第二优。返回按综合排序（第一即播放默认）
    static func pickTop3<T>(_ items: [T], bucket: (T) -> String, size: (T) -> Double,
                            formatRank: (T) -> Int = { _ in 3 }) -> [T] {
        // 综合排序：画质档 > 同档格式（杜比>HDR>SDR>无标记）> 大小 > 原序。
        // 排序键每元素只算一次（旧版比较器里反复算徽标/大小，O(n log n) 次）
        typealias Keyed = (offset: Int, element: T, rank: Int, format: Int, size: Double)
        func precedes(_ a: Keyed, _ b: Keyed) -> Bool {
            if a.rank != b.rank { return a.rank < b.rank }
            if a.format != b.format { return a.format < b.format }
            if a.size != b.size { return a.size > b.size }
            return a.offset < b.offset
        }
        let sorted: [Keyed] = items.enumerated().map {
            (offset: $0.offset, element: $0.element,
             rank: rank(bucket($0.element)),
             format: formatRank($0.element), size: size($0.element))
        }.sorted(by: precedes)
        guard items.count > 3 else { return sorted.map(\.element) }
        var picked: [Keyed] = []
        var pickedBuckets = Set<String>()
        for entry in sorted where picked.count < 3 {
            if pickedBuckets.insert(bucket(entry.element)).inserted { picked.append(entry) }
        }
        if picked.count < 3 {
            let pickedOffsets = Set(picked.map(\.offset))
            for entry in sorted where picked.count < 3 && !pickedOffsets.contains(entry.offset) {
                picked.append(entry)
            }
        }
        return picked.sorted(by: precedes).map(\.element)
    }
}

// 档位/线路类型分组（用户追加）：百度/夸克/UC/115/阿里/迅雷/天翼/123/无限/直连
// 各成一组不跨组抢名额，每组内留最优三个；组序无测速数据按站方原序（首现顺序），
// 不编造速度。认不出的线路以线路名自成一组（等各成一组）
enum DriveGroup {
    // 大组：网盘类型。先认网盘名（夸克无限属夸克、UC无限属UC，不因「无限」
    // 误并百度）；「无限」只作兜底——无网盘名的裸「无限」是百度无限简写，归百度
    static func major(_ lineName: String) -> String {
        let t = lineName.lowercased()
        if t.contains("百度") { return "百度" }
        if t.contains("夸克") { return "夸克" }
        // UC/115/123 边界匹配，与 sub 同口径，防英文词/长数字误认
        if RegexCache.matches("(?<![a-z])uc(?![a-z])", in: t) { return "UC" }
        if RegexCache.matches("(?<![0-9])115(?![0-9])", in: t) { return "115" }
        if t.contains("阿里") { return "阿里" }
        if t.contains("迅雷") { return "迅雷" }
        if t.contains("天翼") { return "天翼" }
        if RegexCache.matches("(?<![0-9])123(?![0-9])", in: t) { return "123" }
        if t.contains("直连") { return "直连" }
        if t.contains("无限") { return "百度" }
        let name = lineName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "其他" : name
    }
    // 子组（档位池）：已知网盘一律归一化为规范池名（百度/百度无限/夸克/
    // 夸克无限/UC/UC无限/115/阿里/迅雷/天翼/123/直连，带「无限」加后缀），
    // 站方写法差异（百度网盘/阿里云盘/夸克网盘4K-2 等）不再各成一池；
    // 未知线路保留原名，只剥画质词与镜像后缀 -2/-3/-4
    static func sub(_ lineName: String) -> String {
        let t = lineName.lowercased()
        // 顺序与 major 一致；UC/115/123 用边界匹配防英文词/长数字误认
        let known: [(token: String, canonical: String)] = [
            ("百度", "百度"), ("夸克", "夸克"),
            ("(?<![a-z])uc(?![a-z])", "UC"),
            ("(?<![0-9])115(?![0-9])", "115"),
            ("阿里", "阿里"), ("迅雷", "迅雷"), ("天翼", "天翼"),
            ("(?<![0-9])123(?![0-9])", "123"), ("直连", "直连"),
        ]
        for entry in known
        where RegexCache.matches(entry.token, in: t) {
            // 直连无无限池；其余已知网盘带「无限」归无限池
            if entry.canonical != "直连", t.contains("无限") {
                return entry.canonical + "无限"
            }
            return entry.canonical
        }
        var name = lineName
        for token in ["2160P", "2160", "1080P", "1080", "720P", "720", "4K", "UHD",
                      "原盘", "蓝光", "超高清", "超清", "高清"] {
            name = name.replacingOccurrences(of: token, with: "", options: [.caseInsensitive])
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " \t-_|·/"))
        // 镜像后缀：尾部 -数字（-2/-3/-4…）剥掉归池；循环防 -2-3 连缀
        while let dash = name.lastIndex(of: "-") {
            let tail = name[name.index(after: dash)...]
            guard !tail.isEmpty, tail.allSatisfy({ $0.isNumber }) else { break }
            name = String(name[..<dash])
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t-_|·/"))
        }
        if name.isEmpty { return major(lineName) }
        // 裸「无限」=百度无限简写，与百度无限同池；未知线路带无限保留原名
        if name == "无限" { return "百度无限" }
        return name
    }
    // 组头去重判据：单子组且子组名与大组名相同/互为前缀（百度/百度精选、
    // 专享/专享4K）只留大组一行；多子组保留子组头区分档位池
    static func isRedundantSub(major: String, sub: String, subCount: Int) -> Bool {
        sub == major || (subCount == 1 && (sub.hasPrefix(major) || major.hasPrefix(sub)))
    }
    // 同卡去重键归一：集名剥大小/画质词、去标点空白、集号去前导零，
    // 「第01集 4K 656MB」与「第1集 2160P 656MB」同键；画质桶与
    // 大小由调用方另拼（同名不同档/不同大小变体保留，G55 口径）
    static func dedupeKey(name: String, bucket: String) -> String {
        var s = name.lowercased()
        s = s.replacingOccurrences(
            of: #"(?<![0-9a-z])[0-9]+(?:\.[0-9]+)?\s*(tb|gb|mb|kb)(?![a-z])"#,
            with: " ", options: .regularExpression)
        for token in ["2160p", "2160", "1080p", "1080", "720p", "720",
                      "4k", "uhd", "原盘", "蓝光", "超高清", "超清", "高清"] {
            s = s.replacingOccurrences(of: token, with: " ")
        }
        var out = "", digits = ""
        func flush() {
            guard !digits.isEmpty else { return }
            let t = digits.drop(while: { $0 == "0" })
            out += t.isEmpty ? "0" : String(t)
            digits = ""
        }
        for ch in s {
            if ch.isNumber { digits.append(ch) }
            else { flush(); if ch.isLetter { out.append(ch) } }
        }
        flush()
        return out + "|" + bucket
    }
    // 条目层大组内去重（无限池优先认领，幸存者保原序）：必须在
    // 计数/tab/将播目标/选中计算之前做。旧版只在 groupTwoLevel
    // 分组时去重，计数与将播目标认去重前条目——tab 数字对不上
    // 卡数、目标卡被去重掉时选中勾不在屏、播放键播隐藏副本
    static func dedupeWithinMajor<T>(_ items: [T], line: (T) -> String,
                                     key: (T) -> String) -> [T] {
        let claimOrder = items.indices.sorted { a, b in
            let ia = sub(line(items[a])).contains("无限") ? 0 : 1
            let ib = sub(line(items[b])).contains("无限") ? 0 : 1
            return ia != ib ? ia < ib : a < b
        }
        var claimed = Set<String>(), keep = Set<Int>()
        for i in claimOrder
        where claimed.insert(major(line(items[i])) + "|" + key(items[i])).inserted {
            keep.insert(i)
        }
        return items.indices.filter { keep.contains($0) }.map { items[$0] }
    }
    // 两层全量分组（同壳不同策的分组底座）：大组（首现顺序，无测速不编造
    // 速度）→ 档位子组（首现顺序）→ 组内全量，画质优先、同画质比大小、
    // 其余原序。模块精选与猫源全量共用此分组，只差展示策略
    static func groupTwoLevel<T>(_ items: [T], line: (T) -> String,
                                 bucket: (T) -> String, size: (T) -> Double,
                                 formatRank: (T) -> Int = { _ in 3 },
                                 dedupeKey: ((T) -> String)? = nil)
        -> [(major: String, subs: [(sub: String, entries: [T])])] {
        var majorOrder: [String] = []
        var subOrder: [String: [String]] = [:]
        var grouped: [String: [String: [T]]] = [:]
        for item in items {
            let lineName = line(item)
            let m = major(lineName), s = sub(lineName)
            if grouped[m] == nil { majorOrder.append(m) }
            if grouped[m]?[s] == nil { subOrder[m, default: []].append(s) }
            grouped[m, default: [:]][s, default: []].append(item)
        }
        // 大组内跨子组同卡去重：夸克/夸克无限同文件只留一张，
        // 无限池优先认领，被合并线路仍在详情其他入口不丢；
        // 旧版三层组头同卡重复（真机夸克×3）
        if let dedupeKey {
            for m in majorOrder {
                var claimed = Set<String>()
                let claimOrder = (subOrder[m] ?? []).sorted {
                    ($0.contains("无限") ? 0 : 1) < ($1.contains("无限") ? 0 : 1)
                }
                for s in claimOrder {
                    // 先拷本地再赋值：grouped[m]?[s] = grouped[m]?[s]…
                    // 是 overlapping access，swiftc 独占访问报错
                    let entries = grouped[m]?[s] ?? []
                    grouped[m]?[s] = entries.filter {
                        claimed.insert(dedupeKey($0)).inserted
                    }
                }
                let subs = subOrder[m] ?? []
                subOrder[m] = subs.filter { !(grouped[m]?[$0] ?? []).isEmpty }
            }
        }
        return majorOrder.map { m in
            (major: m, subs: (subOrder[m] ?? []).map { s in
                // 排序键每元素只算一次，不在比较器里反复算徽标/大小
                (sub: s, entries: (grouped[m]?[s] ?? []).enumerated().map {
                    (offset: $0.offset, element: $0.element,
                     rank: QualityBucket.rank(bucket($0.element)),
                     format: formatRank($0.element), size: size($0.element))
                }.sorted {
                    if $0.rank != $1.rank { return $0.rank < $1.rank }
                    if $0.format != $1.format { return $0.format < $1.format }
                    if $0.size != $1.size { return $0.size > $1.size }
                    return $0.offset < $1.offset
                }.map(\.element))
            })
        }
    }
}

// 选集资源对位：先按集名集号匹配（线路集数不足/起始集号偏移时不错位），
// 集名全无集号才按索引；对不上返回 nil，调用方跳过该线路，不展开全部集数刷屏
enum EpisodeMatcher {
    // 复数对位：同线路同集多清晰度变体（百度/夸克一集 4K/1080/720 多文件）全量返回，
    // 不再 first 截断只剩首个。去重只去完全相同条目（同 id+同名），
    // 不同清晰度/大小/后缀（名或 id 任一不同）一律保留
    static func matchAll(_ episodes: [DetailResult.Episode], number: Int) -> [DetailResult.Episode] {
        guard number > 0, !episodes.isEmpty else { return [] }
        let hits = episodes.filter { DanmakuTitle.episodeNumber(in: $0.name) == number }
        if !hits.isEmpty {
            var seen = Set<String>()
            return hits.filter { seen.insert($0.id + "|" + $0.name).inserted }
        }
        let anyNumbered = episodes.contains { DanmakuTitle.episodeNumber(in: $0.name) != nil }
        if anyNumbered { return [] }
        return episodes.indices.contains(number - 1) ? [episodes[number - 1]] : []
    }
    // 单数对位（播放行等）：同集变体里选最优，画质优先、同画质先比格式再比大小、
    // 再同则原序（旧版只比画质 rank，同画质恒取首项）
    static func match(_ episodes: [DetailResult.Episode], number: Int) -> DetailResult.Episode? {
        // 排序键每元素只算一次，不在比较器里反复算
        matchAll(episodes, number: number).enumerated().map {
            (offset: $0.offset, element: $0.element,
             rank: QualityBucket.rank(QualityBucket.bucket($0.element.name)),
             format: QualityBucket.formatRank($0.element.name),
             size: QualityBucket.parseSize($0.element.name))
        }.min {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.format != $1.format { return $0.format < $1.format }
            if $0.size != $1.size { return $0.size > $1.size }
            return $0.offset < $1.offset
        }?.element
    }
}

// 同壳不同策共享组头：模块精选 / 猫源全量共用同一组头与徽标，
// 策略差异只在条目截取与折叠，不另起一套排版。组题必标精选/全量
/// 首字多色图标：模块/来源/演员无图时按名哈希取色，
/// 不再全员同款主色（真机模块图标同款色、头像灰人头）
struct InitialIcon: View {
    var name: String
    var size: CGFloat = 28
    var circle: Bool = false
    static func color(for name: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.85, green: 0.35, blue: 0.30),
            Color(red: 0.95, green: 0.55, blue: 0.20),
            Color(red: 0.20, green: 0.65, blue: 0.45),
            Color(red: 0.15, green: 0.55, blue: 0.85),
            Color(red: 0.15, green: 0.45, blue: 0.80),
            Color(red: 0.90, green: 0.35, blue: 0.60),
            Color(red: 0.10, green: 0.65, blue: 0.70),
            Color(red: 0.60, green: 0.50, blue: 0.15),
        ]
        var hash = 5381
        for scalar in name.unicodeScalars { hash = hash &* 33 &+ Int(scalar.value) }
        return palette[(hash & Int.max) % palette.count]
    }
    var body: some View {
        let initial = name.trimmingCharacters(in: .whitespaces).first
            .map { String($0).uppercased() } ?? "?"
        ZStack {
            if circle { Circle().fill(Self.color(for: name)) }
            else {
                RoundedRectangle(cornerRadius: size * 0.28)
                    .fill(Self.color(for: name))
            }
            Text(initial).font(.system(size: size * 0.45, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
struct ResourceStrategyBadge: View {
    var label: String
    // 内部策略话（全量/精选）不上屏：共享组件层直接不渲染，
    // App/Cat 旧调用点同口径消失，不留标签
    var body: some View { EmptyView() }
}
struct ResourceGroupHeader: View {
    var title: String
    var strategy: String
    var shown: Int
    var total: Int
    var font: Font = .headline
    var body: some View {
        HStack(spacing: 8) {
            // 长服务器名/组名只截断标题本身：旧版无 lineLimit，
            // Emby 资源头标题理想宽可把徽标+计数推出页宽整行裁
            Text(title).font(font).lineLimit(1).truncationMode(.tail)
                .layoutPriority(-1)
            // 内部策略话（全量/精选）不上屏，只留计数
            Text(shown == total ? "\(total)" : "\(shown)/\(total)")
                .font(.caption).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
// Rex 画质 tab：全部/4K/1080P/720P/其他，只显实际有资源的档位+计数，
// 四详情共用同一组件；选中 accent 胶囊，未选卡色胶囊
struct QualityTabBar: View {
    @Binding var selected: String
    var counts: [String: Int]
    var body: some View {
        let tabs = ["全部"] + QualityBucket.order.filter { $0 != "其他" && (counts[$0] ?? 0) > 0 }
        if tabs.count > 2 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(tabs, id: \.self) { tab in
                        Button {
                            withAnimation(Theme.Motion.fast) { selected = tab }
                        } label: {
                            Text(tab == "全部" ? "全部 \(counts.values.reduce(0, +))"
                                               : "\(tab) \(counts[tab] ?? 0)")
                                .font(.subheadline.weight(selected == tab ? .bold : .regular))
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                // BUG-46 未选 chip 统一 accentSoft+chipBorder
                                //（与筛选 chip 同口径，旧 Theme.card 白底糊边）
                                .background(selected == tab ? AnyShapeStyle(Theme.accent)
                                                            : AnyShapeStyle(Theme.accentSoft),
                                            in: Capsule())
                                .overlay(Capsule().stroke(selected == tab ? Color.clear
                                                                          : Theme.chipBorder,
                                                          lineWidth: 1))
                                .foregroundStyle(selected == tab ? .white : .primary)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityAddTraits(selected == tab ? .isSelected : [])
                    }
                }
                .padding(.trailing, 4)
            }
            // chip 行不套吸附，bleed 边距保留
            .detailHorizontalBleed()
        }
    }
}

// 片3-7 选源按源筛选条：多来源才显（单来源不挂假筛选），
// 选中源过滤资源卡，计数与卡同源。TMDB 详情（按模块）与
// 模块详情（按线路）共用，selected="全部" 为不过滤。
struct SourceFilterBar: View {
    var sources: [String]
    var counts: [String: Int]
    @Binding var selected: String
    var body: some View {
        if sources.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip(label: "全部来源 \(counts.values.reduce(0, +))",
                         active: selected == "全部") { selected = "全部" }
                    ForEach(sources, id: \.self) { src in
                        chip(label: "\(src) \(counts[src] ?? 0)",
                             active: selected == src) { selected = src }
                    }
                }
                .padding(.trailing, 4)
            }
            .detailHorizontalBleed()
        }
    }
    private func chip(label: String, active: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline.weight(active ? .bold : .regular))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(active ? AnyShapeStyle(Theme.accent)
                                   : AnyShapeStyle(Theme.accentSoft),
                            in: Capsule())
                .overlay(Capsule().stroke(
                    active ? Color.clear : Theme.chipBorder, lineWidth: 1))
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

// 片3-7 选源本机状态：只报真实落盘状态（续播位置），
// 无分片缓存仓不编造「已缓存」；无记录回 nil 不显。
enum ResourceCacheNote {
    static func module(moduleId: String, detailId: String,
                       sourceId: String, episodeId: String,
                       episodeName: String) -> String? {
        let key = "\(moduleId)|\(detailId)|\(sourceId)|\(episodeId)|\(episodeName)"
        guard let dict = UserDefaults.standard
            .dictionary(forKey: SettingsKey.progress) as? [String: Int],
              let pos = dict[key], pos > 0 else { return nil }
        return "续播 \(pos / 60):\(String(format: "%02d", pos % 60))"
    }
    static func emby(_ item: EmbyItem) -> String? {
        if item.UserData?.Played == true { return "已看完" }
        let pos = Int(item.serverResumeSeconds)
        guard pos > 0 else { return nil }
        return "续播 \(pos / 60):\(String(format: "%02d", pos % 60))"
    }
}

// 四详情共用评分行：左卡数据源评分（TMDB/站方/Emby），右卡豆瓣。
// 无分数明说暂无评分/暂无数据源，不编造；四详情同壳同位（简介后）
struct DetailRatingRow: View {
    var primaryLabel: String
    var primaryValue: Double?
    var primarySuffix: String = ""
    var doubanValue: Double? = nil
    var body: some View {
        // 只显有分卡：双空不占位；单有分只显一张占满行。旧版
        // TMDB/Emby 无豆瓣数据源恒挂半行「暂无数据源」空卡
        let hasPrimary = (primaryValue ?? 0) > 0
        let hasDouban = (doubanValue ?? 0) > 0
        if hasPrimary || hasDouban {
        HStack(spacing: 12) {
            if hasPrimary {
                ratingCard(label: primaryLabel, value: primaryValue,
                           suffix: primarySuffix, emptyText: "暂无评分")
            }
            if hasDouban {
                ratingCard(label: "豆瓣", value: doubanValue,
                           suffix: "", emptyText: "暂无数据源")
            }
        }
        }
    }
    private func ratingCard(label: String, value: Double?,
                            suffix: String, emptyText: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.bold()).foregroundStyle(.secondary)
            if let v = value, v > 0 {
                Text(String(format: "★ %.1f", v) + suffix).font(.title3.bold())
            } else {
                Text(emptyText).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l).stroke(Theme.separator, lineWidth: 1))
    }
}

// 模块精选展开钮：精选 3 之外还有条目才出现，点开全量、再点收回精选
struct ShowAllResourcesButton: View {
    var total: Int
    var expanded: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(expanded ? "收起" : "查看全部 \(total)")
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
            }
            .font(.caption.bold()).foregroundStyle(Theme.accent)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.accent.opacity(0.12), in: Capsule())
        }
        .buttonStyle(PressableButtonStyle())
    }
}



// 详情简介清洗（四视频·重复简介/广告文）：站方 summary 常整段复述两遍、
// 尾巴挂公众号/网址/下载 APP 广告行，旧版原样上屏。只删强广告标记行与
// 归一后完全重复的段/句，剧情正文不改写；清完为空整段隐藏不占位。
// TMDB/Emby 详情与集简介走此口；Hamo/Cat 详情在 App/Cat 文件不在本片。
enum DetailIntroCleaner {
    static func clean(_ raw: String?, title: String = "") -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        text = text.replacingOccurrences(of: "<br\\s*/?>|</p>|</div>",
                                         with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "",
                                         options: .regularExpression)
        for (entity, ch) in [("&nbsp;", " "), ("&amp;", "&"), ("&quot;", "\""),
                             ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">")] {
            text = text.replacingOccurrences(of: entity, with: ch)
        }
        let chars = Array(text)
        if chars.count >= 40, chars.count % 2 == 0,
           Array(chars[..<(chars.count / 2)]) == Array(chars[(chars.count / 2)...]) {
            text = String(chars[..<(chars.count / 2)])
        }
        var seen = Set<String>()
        var kept: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || isAdLine(line) { continue }
            for label in ["剧情简介", "内容简介", "简介"] {
                if line.hasPrefix(label) {
                    let rest = line.dropFirst(label.count)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "：: 　"))
                    if !rest.isEmpty { line = rest }
                    break
                }
            }
            if !title.isEmpty, line == title { continue }
            let key = normalize(line)
            if key.count >= 8, !seen.insert(key).inserted { continue }
            if key.count >= 16, kept.contains(where: { normalize($0).contains(key) }) {
                continue
            }
            kept.append(line)
        }
        if kept.count == 1, kept[0].count > 60 {
            var sentenceSeen = Set<String>()
            kept = [kept[0].components(separatedBy: "。").filter { part in
                let key = normalize(part)
                return key.count < 8 || sentenceSeen.insert(key).inserted
            }.joined(separator: "。")]
        }
        let out = kept.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }
    private static func normalize(_ s: String) -> String {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }
    private static func isAdLine(_ line: String) -> Bool {
        let low = line.lowercased()
        let markers = ["http://", "https://", "www.", "微信公众号", "公众号：",
                       "公众号:", "扫码关注", "扫码下载", "下载app", "下载 app",
                       "收藏本站", "最新网址", "最新地址", "防失联", "地址发布",
                       "qq群", "微信群", "t.me/", "telegram", "官网：", "官网:",
                       "更多精彩请", "关注我们", "博彩", "赌场", "棋牌游戏",
                       "彩票投注", "【广告】", "[广告]"]
        if markers.contains(where: { low.contains($0) }) { return true }
        if low.hasPrefix("广告") || low.hasPrefix("推广") { return true }
        return low.range(of: "[a-z0-9-]+\\.(com|cn|cc|net|org|io|xyz|top|vip)\\b",
                         options: .regularExpression) != nil
    }
}

// Rex 背景随海报：海报平均色渐变铺全页（PosterImage.cachedTint 真取色，
// 退修·背景取色），模糊图层保留作质感；取色未命中先模糊层、海报入缓存后
// 淡入主色，不白闪。四详情共用；图失败回退 Theme.bg 不抢内容。
struct DetailBackdrop: View {
    var urlString: String?
    var module: JSModule? = nil
    var baseURL: String? = nil
    var headers: [String: String]? = nil
    // 背景备图链（AVDB 封面/演员图等待重试同链）：主图失败
    // 切备图不整屏等待，headers 同透传
    var fallbackURLStrings: [String] = []
    @State private var tint: Color? = nil
    @State private var tintURL: String? = nil // 取色与图绑定，旧图晚到不串色（监工04:19 backdrop）
    @State private var latestURL: String? = nil // 当前图代次：慢A取色晚到不覆盖快B
    var body: some View {
        // 纯空白地址等同无图：旧版 !isEmpty 放行，PosterImage
        // 占位灰层整屏模糊洗灰正文
        let effectiveURL = LiveClassifier.firstNonEmpty([urlString])
        ZStack {
            Theme.bg
            if let tint, tintURL == effectiveURL {
                // 背景随海报取色长渐变：顶部主色浓、向下逐级溶入
                // Theme.bg，与头图底部同终点色，整页无分界线
                LinearGradient(stops: [.init(color: tint.opacity(0.62), location: 0),
                                       .init(color: tint.opacity(0.34), location: 0.38),
                                       .init(color: tint.opacity(0.14), location: 0.72),
                                       .init(color: Theme.bg, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .transition(.opacity)
            }
            // 无图不渲染占位层：榜单/人物未加载/猫源骨架期 backdrop
            // 为 nil，旧版整屏 surfaceMuted 占位+图标模糊透底，
            // 非沉浸页底色被洗灰；无图只留 Theme.bg+渐变
            if let effectiveURL {
            PosterImage(urlString: effectiveURL, module: module, baseURL: baseURL,
                        headers: headers,
                        fallbackURLStrings: fallbackURLStrings,
                        onLoaded: { [effectiveURL] ui in
                            // 事件驱动取色：海报落位即算主色（后台采样），
                            // 不再轮询等缓存（慢网晚到同样命中）
                            Task.detached(priority: .utility) {
                                let hit = PosterImage.averageColor(of: ui)
                                await MainActor.run {
                                    if let hit, latestURL == effectiveURL {
                                        withAnimation(Theme.Motion.base) {
                                            tint = Color(uiColor: hit); tintURL = effectiveURL
                                        }
                                    }
                                }
                            }
                        })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .blur(radius: 60)
                .opacity(tint == nil || tintURL != effectiveURL ? 0.30 : 0.16)
                .scaleEffect(1.4)
                // 模糊海报层下半程淡出，只留取色渐变承接正文，
                // 不在正文区留一层糊图与头图抢边界
                .mask(LinearGradient(stops: [.init(color: .white, location: 0),
                                             .init(color: .white, location: 0.45),
                                             .init(color: .clear, location: 0.85)],
                                     startPoint: .top, endPoint: .bottom))
            }
            LinearGradient(stops: [.init(color: .clear, location: 0),
                                   .init(color: Theme.bg.opacity(0.28), location: 0.55),
                                   .init(color: Theme.bg.opacity(0.72), location: 0.82),
                                   .init(color: Theme.bg, location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .clipped()
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: (module?.id ?? baseURL ?? "") + "|" + (effectiveURL ?? "")
              + "|" + ImageHeaderPolicy.fingerprint(headers ?? [:])) {
            tint = nil; tintURL = nil; latestURL = effectiveURL
            // 首查缓存命中即上色；未命中等 PosterImage onLoaded 事件，
            // 不轮询、不为背景色单独发请求。换图 task 重启旧结果不串。
            let hit = await Task.detached(priority: .utility) {
                PosterImage.cachedTint(urlString: effectiveURL, module: module,
                                       baseURL: baseURL, headers: headers)
            }.value
            if let hit, !Task.isCancelled {
                withAnimation(Theme.Motion.base) { tint = Color(uiColor: hit); tintURL = effectiveURL }
            }
        }
    }
}

// MARK: - 补-18 详情统一宿主（四详情单源）+ BUG-35 进入过渡
// 四详情（App DetailView / Cat CatDetailView / 本文件 TMDBDetailView /
// EmbyDetailView）内容区仍各自独立（数据/资源形态不同，不强行合并），
// 宿主层只此一处：DetailBackdrop 背景、ignoresSafeArea(.top)、空标题
// inline、导航毛玻璃、藏 tabBar、edgeSwipeBack。改宿主口径只改这里，
// 四处同步；各详情根不得再手写同款修饰（grep 四处 DetailHost( 为证）。
// 宿主统一续：榜单（Extras RankingView）与人物页（PersonView /
// ModulePersonView，Emby 演员入口同路）旧版各自手写背景/标题/
// edgeSwipeBack 且内层无 detailPageWidth 钉宽，宽子视图在竖滚
// 不定宽 proposal 下居中溢出整页裁；现同迁本宿主，immersive=false
// 只关沉浸头图口径（不 ignoresSafeArea 顶、不缩放淡入、显标题），
// 父提案定宽/钉宽/裁切与四详情同一单源。
// BUG-35：部署 17.4 无 navigationTransition(.zoom)（iOS 18 才有）；真
// zoom 还需每张源卡片 matchedTransitionSource + 共享 namespace，入口
// 遍布多文件、本片不改全部源卡片，故不做 availability-gated 假 zoom
// （无 matched 源时该修饰不产生 zoom 效果，写了是假修）。替代过渡
// 只留淡入（旧 0.98→1 缩放 spring 可过冲>1，与整页放大裁切真机
// 现象同形，整页裁切未关闭前不保留任何宿主缩放），entered 闩锁
// 只首帧一次，accessibilityReduceMotion 直接落位无动画。
struct DetailHost<Content: View>: View {
    var backdropURL: String?
    var module: JSModule? = nil
    var baseURL: String? = nil
    var headers: [String: String]? = nil
    var backdropFallbackURLStrings: [String] = []
    var title: String = ""
    var immersive: Bool = true
    @ViewBuilder var content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entered = false
    var body: some View {
        // 宿主定宽单源（整页放大裁切真机回归，1.1.23 继续播放入口
        // 起、1.1.24 所有入口）：旧链三件叠加——GeometryReader 量宽
        // 经 environment 下发钉死、bleed 行 frame(宿主宽)+offset(-20)
        // +maxWidth 外扩、宿主 0.98→1 缩放。真机帧证据为内容按
        // 栏宽+40 居中排版、左右 padding 被溢出吃掉、选集行拉不动，
        // 首页/媒体库不走本宿主故正常。现全拆：宿主只认导航栈父
        // 提案（maxWidth/maxHeight infinity 左上锚+硬裁），不量宽、
        // 不下发宽度、不缩放；横滚行收回栏内宽（detailHorizontalBleed
        // 不再外扩），页内任何子视图理想宽超栏只在栏内截断/裁切，
        // 不推宽整页。Rex 横滚到屏边 bleed 暂让位于不裁切，待真机
        // 确认整页正常后再单独评估恢复。
        ZStack {
            DetailBackdrop(urlString: backdropURL, module: module, baseURL: baseURL,
                           headers: headers,
                           fallbackURLStrings: backdropFallbackURLStrings)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .topLeading)
                .clipped()
                .opacity(!immersive || entered || reduceMotion ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(edges: immersive ? .top : [])
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar) // 沉浸头图导航毛玻璃
        .toolbar(.hidden, for: .tabBar)
        .edgeSwipeBack()
        .onAppear {
            guard !entered else { return }
            if reduceMotion { entered = true }
            else { withAnimation(Theme.Motion.detailEnter) { entered = true } }
        }
    }
}

// MARK: - Rex 沉浸头图（四详情统一）：到顶沉浸、标题/元信息/评分压图底、
// 元信息毛玻璃胶囊、上滚视差（图慢移+放大防露边）、下拉放大
struct DetailHeroHeader<ImageContent: View>: View {
    let title: String
    let meta: String
    // Rex 同款：海报小图+标题+元信息压头图底左对齐；poster 缺失
    // 整块不占位，标题仍在（模块 detail 不回 poster 时退 item 海报，
    // 调用方已兜底）。module/baseURL 透传保相对图解析不丢。
    var posterURL: String? = nil
    // 海报备图链（Stripchat 快照过期：主图失败切列表新图，
    // 不与头图同图一起等待重试）
    var posterFallbackURLStrings: [String] = []
    var posterModule: JSModule? = nil
    var posterBaseURL: String? = nil
    var posterHeaders: [String: String]? = nil
    // 无头图（四详情 backdrop/poster 皆空）：不渲染 PosterImage
    // 灰占位大框，头图收高只留海报/标题/元信息压取色背景，
    // 旧版 0.46 屏高整块「暂无封面」空白
    var hasImage: Bool = true
    @ViewBuilder var image: () -> ImageContent
    // 头图入场形变（P3）：部署 17.4 无 navigationTransition(.zoom)，
    // 源卡片遍布多文件（App/LibraryGrid 不在本片）做不到全卡
    // matchedGeometry 卡→头图；退而做详情头图入场形变——头图在
    // 定高框内由 1.06 微缩落位、标题/海报上移淡入，形变全程
    // clipped 在头图框内，不缩放整页（整页缩放是放大裁切嫌疑源，
    // 不回退）。reduceMotion 直接落位。
    @Environment(\.accessibilityReduceMotion) private var heroReduceMotion
    @State private var heroEntered = false
    var body: some View {
        // 空串/纯空白标题、元信息、海报一律不占位：旧版空白
        // 标题占一行、海报位挂灰占位框、元信息空胶囊
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMeta = meta.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPoster = LiveClassifier.firstNonEmpty([posterURL])
        GeometryReader { geo in
            let minY = geo.frame(in: .global).minY
            ZStack(alignment: .bottomLeading) {
                if hasImage {
                image()
                    .frame(width: geo.size.width, height: geo.size.height)
                    // 静止不放大：旧版恒1.05过扫描，竖图/主播封面进16:9头图
                    // 本就 scaledToFill 大裁，再放大更切脸。只下拉放大；
                    // 上滚视差位移与过扫描同量配平（位移≤1.5%高、放大3%），
                    // scale/offset 后再 clipped，溢出不进下半页。
                    .scaleEffect((minY > 0 ? 1 + minY / 300 : (minY < 0 ? 1.03 : 1))
                                 * (heroEntered || heroReduceMotion ? 1 : 1.06))
                    .offset(y: minY < 0 ? min(-minY * 0.2, geo.size.height * 0.015) : 0)
                    .clipped()
                }
                // 头图→正文渐变融入（用户真机圈图：旧版止于黑0.88与
                // 下方浅色取色背景硬边分界、上下两截突兀）：顶部压暗
                // 保导航可读，中段透明露图，底部长程溶入 Theme.bg。
                // 末端只到 bg 0.90 不封死：头图底边在屏高 0.46 处，
                // 下方正文背景是 DetailBackdrop 取色渐变中段（仍带
                // tint），末端不透明 bg 会在头图底边留一条 bg 色带
                // 与下方 tint 阶跃；留 10% 透出 tint 两边同色承接。
                // 标题 primary 压底段，深浅模式都可读。
                LinearGradient(stops: [.init(color: .black.opacity(0.38), location: 0),
                                       .init(color: .clear, location: 0.30),
                                       .init(color: .clear, location: 0.52),
                                       .init(color: Theme.bg.opacity(0.55), location: 0.78),
                                       .init(color: Theme.bg.opacity(0.80), location: 0.93),
                                       .init(color: Theme.bg.opacity(0.90), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                HStack(alignment: .bottom, spacing: 14) {
                    if let cleanPoster {
                        PosterImage(urlString: cleanPoster, module: posterModule,
                                    baseURL: posterBaseURL,
                                    headers: posterHeaders,
                                    fallbackURLStrings: posterFallbackURLStrings)
                            .frame(width: 78, height: 112)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.m)
                                .stroke(.white.opacity(0.25), lineWidth: 1))
                            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        if !cleanTitle.isEmpty {
                            Text(cleanTitle).font(.title2.bold()).foregroundStyle(.primary)
                                .multilineTextAlignment(.leading).lineLimit(3)
                        }
                        if !cleanMeta.isEmpty {
                            // 元信息毛玻璃胶囊；长名只截断胶囊内文本，
                            // 不把胶囊撑出页宽（整页裁切同族）
                            Text(cleanMeta).font(.subheadline).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.tail)
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(Capsule().stroke(Theme.separator, lineWidth: 1))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
                .opacity(heroEntered || heroReduceMotion ? 1 : 0)
                .offset(y: heroEntered || heroReduceMotion ? 0 : 14)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .frame(height: hasImage ? UIScreen.main.bounds.height * 0.46
                                : max(240, UIScreen.main.bounds.height * 0.30))
        .onAppear {
            guard !heroEntered else { return }
            if heroReduceMotion { heroEntered = true }
            else { withAnimation(Theme.Motion.hero) { heroEntered = true } }
        }
    }
}

// Rex 毛玻璃胶囊操作区（四详情播放行同壳）：播放键+收藏钮收进
// 一条 ultraThinMaterial 胶囊，描边 separator；内层播放键仍白胶囊
// 黑字（主操作），收藏钮透明圆不再自带一层材质叠材质。
struct DetailGlassActionBar<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        HStack(spacing: 10) { content() }
            .padding(6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Theme.separator, lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 12, y: 4)
    }
}

// 详情页宽：只认父提案宽（宿主 maxWidth infinity 左锚），内容栈
// frame(maxWidth:.infinity, alignment:.leading) 报提案宽、宽子视图
// 左锚裁右，不居中溢出。旧实测宽 environment/containerRelativeFrame
// 两版均真机整页裁，已废弃不留回退分支。
private struct DetailPageWidthModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
    }
}
// 详情横滚行：收回栏内宽（父 padded 栈提案宽），首卡与栏左缘
// 对齐、滑动在栏内裁切。旧 bleed 外扩（frame 宿主宽+offset-20+
// contentMargins 20 / 更早负 padding）是整页按栏宽+40 排版居中
// 裁切与选集拉不动的嫌疑源，整页裁切关闭前不恢复到边 bleed。
private struct DetailHorizontalBleedModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .scrollClipDisabled(false)
    }
}
extension View {
    func detailHorizontalBleed() -> some View {
        modifier(DetailHorizontalBleedModifier())
    }
    // 横滚吸附共用（全量横滚行统一口径，勿再逐行手写
    // scrollTargetBehavior/scrollTargetLayout）：ScrollView 侧套
    // horizontalScrollSnap、内容栈侧套 horizontalScrollSnapLayout，
    // 两半缺一不吸附。inset=该行原首尾内边距：改走 contentMargins
    // 后吸附停位与首卡左缘对齐该边距；套用时须去掉内容栈同值
    // horizontal padding 防双倍边距。detailHorizontalBleed 行
    // inset 传 0（栏内宽口径，contentMargins 0）。
    func horizontalScrollSnap(inset: CGFloat = 0) -> some View {
        scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, inset, for: .scrollContent)
    }
    func horizontalScrollSnapLayout() -> some View {
        scrollTargetLayout()
    }
    func detailPageWidth() -> some View {
        modifier(DetailPageWidthModifier())
    }
}

// MARK: - 播放资源线路卡/列表（参考格式：卡横滚，点卡弹线路列表）
// 卡：线路名 + 展开标 / 路径（截断去 query 防 token 露出）/ 来源 + 选中勾。
// 列表 sheet：来源名 (n) + 关闭，行=完整线路名/说明/编码徽标/勾选，
// 点行即播（destination 导航或 action 回调，猫源走 action 关 sheet 后解析）。
struct ResourceLineOption: Identifiable {
    var id: String
    var title: String      // 线路完整名
    var path: String       // 路径/集名副行
    var source: String     // 来源（模块/站源/服务器名）
    var desc: String       // 说明（画质 · 集名等）
    var badgeText: String  // 编码徽标认字文本
    // 片3-7 本机状态（续播/已看完等真实落盘状态）：无分片
    // 缓存仓，不编造「已缓存」；调用方有真实状态才传
    var cacheNote: String? = nil
    // 路径展示：URL/路径只留尾部两段加省略号、剥 query/fragment；
    // 非路径形态（纯 id/集名）回退 fallback，不把令牌类 id 整串露出
    /// desc 上屏清洗：内部桶名/策略话（其他·/全量/精选）剥掉，
    /// 大小词原样保留与卡面单源
    static func displayDesc(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["其他 · ", "其他·", "全量 · ", "精选 · "] {
            if t.hasPrefix(prefix) { t = String(t.dropFirst(prefix.count)) }
        }
        return t
    }
    static func displayPath(_ raw: String, fallback: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.contains("/") else { return fallback }
        if let cut = t.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            t = String(t[..<cut])
        }
        let parts = t.split(separator: "/").map(String.init)
            .filter { !$0.isEmpty && !$0.contains(":") }
        guard parts.count >= 2 else { return fallback }
        return "…/" + parts.suffix(2).joined(separator: "/")
    }
}
struct ResourceLineCard: View {
    var option: ResourceLineOption
    var selected: Bool
    var icon: String = "puzzlepiece.extension.fill"
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                // 标题单行截断（与下方 150x70 小卡定版注释同口径）：
                // 旧 lineLimit(2) 在 134x54 固定框里长标题占两行，
                // 把 meta/来源行挤出框外；全名点开 sheet 看
                Text(option.title).font(.footnote.bold())
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            // 卡面内容靠齐Rex（监工04:19）：徽标(杜比/HDR/编码)+大小
            // 从badgeText认字上卡，旧版badgeText只进sheet、卡面只有
            // 画质·集名；无徽标无大小不编造，回退desc。
            // Rex 小卡 meta 顺序定版：画质 · 徽标(杜比/HDR/编码) · 大小，
            // 来源在第三行；画质只认 badgeText+desc 明确标记，无标记
            // （桶=其他）不编造。desc 已含画质桶时不重复拼（旧版
            // 「HDR · 4K · 第1集」顺序乱且集名挤掉大小）
            let cardBucket = QualityBucket.bucket(option.badgeText + " " + option.desc)
            let cardBadges = QualityBucket.codecBadges(option.badgeText)
            let cardSizeText = QualityBucket.sizeText(option.badgeText + " " + option.desc)
            let cardParts: [String] = (cardBucket != "其他" ? [cardBucket] : [])
                + cardBadges
                + (cardSizeText.map { [$0] } ?? [])
            let cardMeta = cardParts.joined(separator: " · ")
            // meta 全空不留空白行：desc/path/title 依次兜底，
            // 纯空白等同空（旧版 Text("") 在定高卡里占一行空）
                        let cardMetaBase = LiveClassifier.firstNonEmpty(
                [cardMeta, ResourceLineOption.displayDesc(option.desc),
                 ResourceLineOption.displayDesc(option.path), option.title]) ?? ""
            // 本机状态拼进 meta 行（卡定高 150×70 不加行挤爆）
            let cardMetaText = [cardMetaBase, option.cacheNote ?? ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            if !cardMetaText.isEmpty {
                Text(cardMetaText)
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            HStack(spacing: 6) {
                if let sourceText = LiveClassifier.firstNonEmpty([option.source]) {
                    InitialIcon(name: sourceText, size: 14)
                    Text(sourceText).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 0)
                // 绿勾保不被长来源挤压/截断
                // 选中态与选集卡同 accent（旧绿勾 vs 紫框两色打架）
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Theme.accent : Color.secondary.opacity(0.5))
                    .fixedSize().layoutPriority(1)
            }
        }
        // Rex 小卡 150×70：标题单行截断、点开 sheet 看全名；旧156×88
        // 大白卡多行与 Rex 小卡差距实锤。计数在组头，卡内不重复
        .frame(width: 134, height: 54, alignment: .leading)
        .padding(8) // 含内边距总尺寸 150×70
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
            .stroke(selected ? Theme.accent : Theme.separator,
                    lineWidth: selected ? 1.5 : 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel([option.title, option.path, option.source,
                             selected ? "已选" : ""].filter { !$0.isEmpty }
            .joined(separator: "，"))
    }
}
struct ResourceLineSheetData: Identifiable {
    let id = UUID()
    var title: String
    var options: [ResourceLineOption]
    var selectedId: String?
    var onSelect: (ResourceLineOption) -> Void = { _ in }
    var destination: ((ResourceLineOption) -> AnyView)? = nil
    var action: ((ResourceLineOption) -> Void)? = nil
}
struct ResourceLineListSheet: View {
    let data: ResourceLineSheetData
    // 点行即播的宿主回调：宿主先关小窗、onDismiss 后再全屏呈现播放页。
    // 旧版 destination 在 sheet 自己的 NavigationStack 里 push，
    // 播放页困在 detent 小窗内、再叠 showFullscreen 展开动画与
    // 等视频尺寸才转横屏，选清晰度点百度资源时序全乱（竖屏小窗
    // loading 停留久、转全屏转横屏分三段）。
    var onPlay: ((ResourceLineOption) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var selectedId: String?
    // 片3-7 按源筛选：多来源才显筛选行，单来源不挂假筛选
    @State private var sourceFilter: String? = nil
    init(data: ResourceLineSheetData,
         onPlay: ((ResourceLineOption) -> Void)? = nil) {
        self.data = data
        self.onPlay = onPlay
        _selectedId = State(initialValue: data.selectedId ?? data.options.first?.id)
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if distinctSources.count > 1 {
                        sourceFilterBar
                    }
                    ForEach(filteredOptions) { option in
                        Button {
                            selectedId = option.id
                            data.onSelect(option)
                            if let onPlay {
                                // 只登记待播并关小窗；全屏呈现/解析
                                // 触发都在宿主 sheet onDismiss 后，
                                // 不与退场动画同帧竞争呈现层
                                onPlay(option)
                            } else {
                                dismiss()
                                data.action?(option)
                            }
                        } label: { row(option) }
                        .buttonStyle(PressableButtonStyle())
                    }
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("\(data.title) (\(filteredOptions.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
        // 补-12 detents 按条目数自适应：少条目矮 sheet 不留大片
        // 空白，多条目近全屏；始终保留 .large 可手动拉满
        .presentationDetents(detents)
    }
    private var distinctSources: [String] {
        var seen = Set<String>()
        return dedupedOptions.map(\.source)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    private var filteredOptions: [ResourceLineOption] {
        guard let sourceFilter else { return dedupedOptions }
        return dedupedOptions.filter { $0.source == sourceFilter }
    }
    @ViewBuilder private var sourceFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                sourceChip(label: "全部来源 \(dedupedOptions.count)",
                           active: sourceFilter == nil) {
                    sourceFilter = nil
                }
                ForEach(distinctSources, id: \.self) { src in
                    sourceChip(
                        label: "\(src) \(dedupedOptions.filter { $0.source == src }.count)",
                        active: sourceFilter == src) {
                        sourceFilter = src
                    }
                }
            }
            .padding(.trailing, 4)
        }
        .detailHorizontalBleed()
    }
    private func sourceChip(label: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline.weight(active ? .bold : .regular))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(active ? AnyShapeStyle(Theme.accent)
                                   : AnyShapeStyle(Theme.accentSoft),
                            in: Capsule())
                .overlay(Capsule().stroke(
                    active ? Color.clear : Theme.chipBorder, lineWidth: 1))
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityAddTraits(active ? .isSelected : [])
    }
    // 面板去重：同标题+同说明+同来源只留一行（点资源弹重复面板）
    private var dedupedOptions: [ResourceLineOption] {
        var seen = Set<String>()
        return data.options.filter {
            seen.insert($0.title + "|" + $0.desc + "|" + $0.source).inserted
        }
    }
    private var detents: Set<PresentationDetent> {
        let f: CGFloat
        switch data.options.count {
        case ...2: f = 0.35
        case 3...4: f = 0.5
        case 5...7: f = 0.68
        case 8...11: f = 0.85
        default: return [.large]
        }
        return [.fraction(f), .large]
    }
    private func row(_ option: ResourceLineOption) -> some View {
        let badges = QualityBucket.codecBadges(option.badgeText)
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(option.title).font(.headline)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if !ResourceLineOption.displayDesc(option.desc).isEmpty {
                    Text(ResourceLineOption.displayDesc(option.desc))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !badges.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(badges, id: \.self) { badge in
                            Text(badge).font(.caption.bold().italic())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                // 片3-7 多行描述保留：路径/来源/本机状态各一行，
                // 有哪行显哪行（旧版 sheet 只显标题+desc，
                // path/source/cache 状态全丢）
                let pathText = ResourceLineOption.displayDesc(option.path)
                if !pathText.isEmpty, pathText != ResourceLineOption.displayDesc(option.desc) {
                    Text(pathText)
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    if let sourceText = LiveClassifier.firstNonEmpty([option.source]) {
                        InitialIcon(name: sourceText, size: 14)
                        Text(sourceText).font(.caption)
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let cacheNote = option.cacheNote, !cacheNote.isEmpty {
                        Label(cacheNote, systemImage: "internaldrive")
                            .font(.caption.bold()).foregroundStyle(Theme.accent)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
            // 选中态与资源卡/选集卡同 accent，未选空圆（旧版
            // sheet 绿勾+未选也带勾，与卡面两色打架残留）
            Image(systemName: selectedId == option.id
                  ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(selectedId == option.id
                                 ? Theme.accent : Color.secondary.opacity(0.6))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([option.title, option.desc, option.source,
                             option.cacheNote ?? "",
                             selectedId == option.id ? "已选" : ""]
            .filter { !$0.isEmpty }.joined(separator: "，"))
    }
}

// 资源小窗→全屏时序单一真源（四详情共用）：点行登记待播→关
// sheet→onDismiss 后宿主 fullScreenCover 真全屏呈现（destination
// 路）或再触发解析（猫源 action 路，旧版 dismiss+action 同 tick，
// fullScreenCover 与 sheet 退场同帧竞争、呈现被吞/延迟）。
struct ResourcePlayRequest: Identifiable {
    let id = UUID()
    let view: AnyView
}
struct ResourceLineSheetModifier: ViewModifier {
    @Binding var sheet: ResourceLineSheetData?
    @State private var pendingView: ResourcePlayRequest?
    @State private var pendingAction: (() -> Void)?
    @State private var playCover: ResourcePlayRequest?
    func body(content: Content) -> some View {
        content
            .sheet(item: $sheet, onDismiss: {
                if let pendingView {
                    self.pendingView = nil
                    playCover = pendingView
                } else if let pendingAction {
                    self.pendingAction = nil
                    pendingAction()
                }
            }) { data in
                ResourceLineListSheet(data: data, onPlay: { option in
                    if let destination = data.destination {
                        pendingView = ResourcePlayRequest(
                            view: destination(option))
                    } else if let action = data.action {
                        pendingAction = { action(option) }
                    }
                    sheet = nil
                })
            }
            .fullScreenCover(item: $playCover) {
                $0.view.presentationBackground(.black)
            }
    }
}
extension View {
    func resourceLineSheet(
        _ sheet: Binding<ResourceLineSheetData?>
    ) -> some View {
        modifier(ResourceLineSheetModifier(sheet: sheet))
    }
}

// MARK: - 选集剧照卡（共用组件）
// 四详情选集横滚同壳：168x94 剧照+集号角标+选中描边+集名
// （一行起、两行封顶）+元信息行（日期/时长）+简介两行+观看
// 进度条；meta/overview 有哪行显哪行，缺行不预留空白（旧版
// 单缺一行仍挂 " " 占位行撑高整行卡）。四详情
// （TMDB/Emby/模块/猫源）共用本组件；模块传 module、猫源传
// baseURL 保相对图/image:// 解析与身份键不丢（旧手写卡同传）。
struct EpisodeStillCard: View {
    let imageURL: String?
    var module: JSModule? = nil
    var baseURL: String? = nil
    var headers: [String: String]? = nil
    var fallbackURLStrings: [String] = []
    var fallbackEpisode: Int? = nil
    var primaryReason: String? = nil
    let badge: String
    let title: String
    var titleLineLimit: Int = 2
    var meta: String? = nil
    var overview: String? = nil
    /// 观看进度 0...1（Emby PlayedPercentage/续播占比）；nil 不显进度条
    var progress: Double? = nil
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 无剧照中性占位（旧版紫大块+中央第N集与角标重复）：
            // 不传 fallbackEpisode/primaryReason，失败走灰占位，
            // 集号只认左上角标一处；图到交叉淡入不硬切
            ZStack {
                Theme.surfaceMuted
                Image(systemName: "play.rectangle")
                    .font(.title3).foregroundStyle(.secondary.opacity(0.6))
                // 基址兜底：模块详情调用方只传 module 不传 baseURL
                // （App episodesSection），相对 still（/pic/…、pic/…）
                // 无基址解析必失败恒占位；卡内回落模块声明基址，
                // 调用方显式 baseURL（猫源）优先不覆盖
                PosterImage(urlString: imageURL, module: module,
                            baseURL: baseURL ?? module?.imageBaseURL,
                            headers: headers,
                            fallbackURLStrings: fallbackURLStrings)
                    .frame(width: 168, height: 94)
                    .transition(.opacity)
            }
                .frame(width: 168, height: 94)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                .animation(Theme.Motion.fade, value: imageURL)
                .overlay(alignment: .topLeading) {
                    Text(badge)
                        .font(.caption2.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(6)
                }
                .overlay(alignment: .bottom) {
                    if let progress, progress > 0 {
                        GeometryReader { geo in
                            Capsule().fill(.black.opacity(0.45))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(Theme.accent)
                                        .frame(width: geo.size.width
                                               * min(1, max(0, progress)))
                                }
                        }
                        .frame(height: 4)
                        .padding(.horizontal, 6).padding(.bottom, 4)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                    .stroke(selected ? Theme.accent : Theme.separator,
                            lineWidth: selected ? 3 : 1))
            // 集名空/纯空白退角标集号，不留 40pt 空标题区；
            // 单行集名只占一行高，两行才长到两行（旧版恒 40，
            // 模块/猫源「第1集」单行卡下半截空白）
            let displayTitle = LiveClassifier.firstNonEmpty([title]) ?? badge
            Text(displayTitle)
                .font(.subheadline.weight(.medium)).lineLimit(titleLineLimit)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .foregroundStyle(selected ? Theme.accent : .primary)
                .frame(width: 168, alignment: .topLeading)
                .frame(minHeight: 20, alignment: .topLeading)
            // meta/overview 有哪行显哪行：旧版单缺一行仍以 " "
            // 预留 16/30 空行（TMDB 有简介无日期、Emby 有时长
            // 无简介时整行卡被空白撑高）；皆空（模块/猫源）全收起
            if let cleanMeta = LiveClassifier.firstNonEmpty([meta]) {
                Text(cleanMeta)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .frame(height: 16, alignment: .topLeading)
            }
            if let cleanOverview = LiveClassifier.firstNonEmpty([overview]) {
                Text(cleanOverview)
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(2).multilineTextAlignment(.leading)
                    .frame(height: 30, alignment: .topLeading)
            }
        }
        .frame(width: 168, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([badge,
                             LiveClassifier.firstNonEmpty([title]) ?? badge,
                             LiveClassifier.firstNonEmpty([meta])]
            .compactMap { $0 }.joined(separator: "，"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 选集骨架（与 EpisodeStillCard 同形同尺寸）：168x94 剧照位+
/// 集名 40；detailed（TMDB/Emby 有 meta/overview）再加 16+30，
/// 模块/猫源真卡收起空行，骨架同收起，骨架→内容不跳版。
/// 旧版恒预留三行，模块/猫源到齐整段上跳 62pt。
struct EpisodeStillCardSkeleton: View {
    var count: Int = 4
    var detailed: Bool = false
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(0..<count, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(height: 94, radius: Theme.Radius.l)
                            .frame(width: 168)
                        // 标题块高同真卡：detailed（TMDB/Emby 集名
                        // 常两行）40，模块/猫源单行集名 20
                        SkeletonBlock(height: detailed ? 40 : 20,
                                      radius: Theme.Radius.s)
                            .frame(width: 150)
                        if detailed {
                            SkeletonBlock(height: 16, radius: Theme.Radius.s)
                                .frame(width: 96)
                            SkeletonBlock(height: 30, radius: Theme.Radius.s)
                                .frame(width: 170)
                        }
                    }
                    .frame(width: 168, alignment: .leading)
                }
            }
            .padding(.trailing, 4)
            .horizontalScrollSnapLayout()
        }
        .horizontalScrollSnap()
        .detailHorizontalBleed()
        .scrollDisabled(true)
        .accessibilityLabel("正在加载选集")
    }
}

/// 资源卡骨架（与 ResourceLineCard 同形同尺寸 150x70、行距 10）：
/// 资源匹配/切季加载期用，旧版误用选集骨架与到齐的
/// 资源小卡异形、整段跳版（片②骨架同形残留）。
struct ResourceLineCardSkeleton: View {
    var count: Int = 3
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 10) {
                ForEach(0..<count, id: \.self) { _ in
                    SkeletonBlock(height: 70, radius: Theme.Radius.l)
                        .frame(width: 150)
                }
            }
            .padding(.trailing, 4)
            .horizontalScrollSnapLayout()
        }
        .horizontalScrollSnap()
        .detailHorizontalBleed()
        .scrollDisabled(true)
        .accessibilityLabel("正在加载资源")
    }
}

struct TMDBDetailView: View {
    let item: TMDBItem
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject var watchlist = WatchlistStore.shared
    @State private var matches: [(JSModule, DetailResult, Item)] = []
    @State private var embyMatches: [(EmbyServer, EmbyItem)] = []
    // 初始即匹配中：转场首帧骨架/匹配文案，不闪「暂无资源」（BUG-22）
    @State private var matching = true
    @State private var searchedModules = 0
    @State private var enabledModuleCount = 0
    @State private var seasons: [TMDBSeasonInfo] = []
    @State private var selectedSeason = 1
    @State private var episodes: [TMDBEpisodeInfo] = []
    @State private var episodesLoaded = false
    @State private var selectedEpisode: TMDBEpisodeInfo?
    @State private var embyDiag = ""
    @State private var matchGen = 0
    @State private var seasonGen = 0
    // 模块精选展开态：key=大组|档位子组，展开后该组全量、其余仍精选 3
    @State private var expandedResourceGroups: Set<String> = []
    @State private var lineSheet: ResourceLineSheetData?
    @State private var selectedResourceId: String?
    @State private var qualityTab = "全部"
    @State private var sourceFilter = "全部"
    @State private var filterPicker: FilterPickerRequest? = nil
    @State private var cast: [TMDBCastMember] = []
    @State private var stills: [String] = []
    @State private var similar: [TMDBItem] = []
    @State private var tmdbGenres: [String] = []
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    // 切季/首载集数加载期：selectedEpisode 已清、episodes 未到，
    // 资源区只显骨架，不按未选集展开全部集数刷屏
    private var episodesLoading: Bool { item.isTV && !episodesLoaded }

    var body: some View {
        DetailHost(backdropURL: item.backdropURL() ?? item.posterURL) {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                DetailHeroHeader(title: item.displayTitle, meta: metaLine,
                                 posterURL: item.posterURL,
                                 hasImage: item.backdropURL() != nil
                                     || item.posterURL != nil) {
                    PosterImage(urlString: item.backdropURL("w1280") ?? item.posterURL)
                }
                VStack(alignment: .leading, spacing: 20) {
                    DetailGlassActionBar {
                        if let target = playTargetEntry {
                            NavigationLink {
                                PlayerPage(module: target.module, detail: target.detail, source: target.source, episode: target.episode, sourceItem: target.item)
                            } label: {
                                Label(selectedEpisode.map { "播放第\($0.episode_number)集" } ?? "播放", systemImage: "play.fill")
                                    .font(.headline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 13)
                                    .background(Color.white, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                            .buttonStyle(PressableButtonStyle())
                        } else if !episodesLoading, let em = embyMatches.first {
                            NavigationLink {
                                EmbyDetailView(server: em.0, item: em.1, focusSeason: selectedSeason, focusEpisode: selectedEpisode?.episode_number)
                            } label: {
                                Label("播放（Emby）", systemImage: "play.fill")
                                    .font(.headline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 13)
                                    .background(Color.white, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                            .buttonStyle(PressableButtonStyle())
                        } else {
                            Label(episodesLoading ? "加载集数中…" : (matching ? "匹配资源中…" : (selectedEpisode != nil && !matches.isEmpty ? "该集暂无资源" : "暂无资源")), systemImage: "play.fill")
                                .font(.headline).lineLimit(1)
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(Color.gray.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                .foregroundStyle(.white)
                        }
                        // 片3-7 待看/播放列表拆开双钮带确认
                        AddToGlassButtons(tmdbItem: item)
                    }
                    if let overview = DetailIntroCleaner.clean(item.overview, title: item.displayTitle) {
                        ExpandableText(text: overview)
                    }
                    ratingRow
                    if item.isTV {
                        HStack {
                            Text("选集").font(.title3.bold())
                            Spacer()
                            if let sel = selectedEpisode {
                                Text("已选第\(sel.episode_number)集").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if !seasons.isEmpty {
                            ScrollViewReader { seasonProxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 8) {
                                    if seasons.count > 8 {
                                        FilterPickerButton(count: seasons.count) {
                                            filterPicker = FilterPickerRequest(
                                                title: "选季",
                                                options: seasons.map {
                                                    (id: String($0.season_number),
                                                     label: $0.name ?? "第\($0.season_number)季") },
                                                selectedId: String(selectedSeason),
                                                onSelect: { id in
                                                    guard let n = Int(id),
                                                          n != selectedSeason
                                                    else { return }
                                                    selectedSeason = n
                                                    selectedEpisode = nil
                                                    qualityTab = "全部"
                                                    sourceFilter = "全部"
                                                    selectedResourceId = nil
                                                    episodes = []
                                                    episodesLoaded = false
                                                    Task { await loadEpisodes() }
                                                })
                                        }
                                    }
                                    ForEach(seasons) { s in
                                        Button(s.name ?? "第\(s.season_number)季") {
                                            guard selectedSeason != s.season_number else { return }
                                            selectedSeason = s.season_number
                                            selectedEpisode = nil
                                            // 切季真重置：旧 tab 档位/旧选中在新季
                                            // 可能不存在，残留会空列表/绿勾分叉
                                            qualityTab = "全部"; sourceFilter = "全部"; selectedResourceId = nil
                                            episodes = []; episodesLoaded = false
                                            Task { await loadEpisodes() }
                                        }
                                        .font(.subheadline.weight(selectedSeason == s.season_number ? .bold : .regular))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(selectedSeason == s.season_number ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.accentSoft), in: Capsule())
                                        .foregroundStyle(selectedSeason == s.season_number ? .white : .primary)
                                        .overlay(Capsule().stroke(selectedSeason == s.season_number ? Color.clear : Theme.chipBorder, lineWidth: 1))
                                        .buttonStyle(PressableButtonStyle())
                                        .id("season|\(s.season_number)")
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .detailHorizontalBleed()
                            .onAppear {
                                if let idx = seasons.firstIndex(
                                    where: { $0.season_number == selectedSeason }),
                                   idx >= 4 {
                                    seasonProxy.scrollTo(
                                        "season|\(selectedSeason)", anchor: .center)
                                }
                            }
                            .onChange(of: selectedSeason) { _, newSeason in
                                if let idx = seasons.firstIndex(
                                    where: { $0.season_number == newSeason }),
                                   idx >= 4 {
                                    withAnimation(Theme.Motion.scroll) {
                                        seasonProxy.scrollTo(
                                            "season|\(newSeason)", anchor: .center)
                                    }
                                }
                            }
                            }
                        }
                        if episodes.isEmpty {
                            if episodesLoaded {
                                Text("暂无集数").font(.subheadline).foregroundStyle(.secondary)
                            } else {
                                // 集数骨架与 EpisodeStillCard 同形同尺寸
                                // （168x94+detailed 行），内容到齐原位替换
                                EpisodeStillCardSkeleton(count: 4, detailed: true)
                            }
                        }
                        if !episodes.isEmpty {
                            ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(episodes) { ep in
                                        Button { selectEpisode(ep) } label: {
                                            EpisodeStillCard(
                                                imageURL: ep.stillURL,
                                                fallbackURLStrings: [item.backdropURL("w300"),
                                                                     item.posterURL].compactMap { $0 },
                                                fallbackEpisode: ep.episode_number,
                                                primaryReason: ep.stillURL == nil ? "无单集剧照" : nil,
                                                badge: "\(ep.episode_number)",
                                                title: ep.name ?? "第\(ep.episode_number)集",
                                                meta: {
                                                    let parts = [ep.air_date,
                                                                 ep.runtime.map { "\($0) 分钟" }]
                                                        .compactMap { $0 }
                                                        .filter { !$0.isEmpty }
                                                    return parts.isEmpty ? nil
                                                        : parts.joined(separator: " · ")
                                                }(),
                                                overview: DetailIntroCleaner.clean(ep.overview),
                                                selected: selectedEpisode?.id == ep.id)
                                        }
                                        .buttonStyle(PressableButtonStyle())
                                        .id(ep.id)
                                    }
                                }
                                .padding(.trailing, 4)
                                .horizontalScrollSnapLayout()
                            }
                            .defaultScrollAnchor(.leading)
                            .horizontalScrollSnap()
                            .detailHorizontalBleed()
                            // 初始定位：首屏内（第 1/2 集）不滚、停首集
                            // 左对齐；选中在首屏外才滚入且锚 leading
                            // 与吸附停位同口径。旧 onAppear/onChange
                            // 无条件 scrollTo(.center)：集数异步到齐
                            // 默认选中第 1 集也触发居中滚，viewAligned
                            // 吸附再 settle 到邻卡，初始停第 4/5 集
                            // 邻卡半裁（1.1.24 真机）。
                            .onAppear {
                                if let sel = selectedEpisode,
                                   let idx = episodes.firstIndex(where: { $0.id == sel.id }),
                                   idx >= 2 {
                                    proxy.scrollTo(sel.id, anchor: .leading)
                                }
                            }
                            .onChange(of: selectedEpisode?.id) { _, newId in
                                guard let newId,
                                      let idx = episodes.firstIndex(where: { $0.id == newId }),
                                      idx >= 2 else { return }
                                withAnimation(Theme.Motion.scroll) { proxy.scrollTo(newId, anchor: .leading) }
                            }
                            }
                        }
                    }
                    HStack {
                        Text("资源").font(.title3.bold())
                        if matching { ProgressView().controlSize(.small) }
                        Spacer()
                        Text("已搜 \(searchedModules)/\(enabledModuleCount) 个模块")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !embyDiag.isEmpty {
                        Text(embyDiag).font(.caption).foregroundStyle(.secondary)
                    }
                    if matching && matches.isEmpty && embyMatches.isEmpty && !episodesLoading {
                        // 资源匹配骨架与资源小卡同形，不用选集骨架
                        ResourceLineCardSkeleton()
                    }
                    if store.modules.isEmpty {
                        Text("媒体库还没有模块，先去添加").font(.subheadline).foregroundStyle(.secondary)
                    } else if matches.isEmpty && embyMatches.isEmpty && !matching {
                        HStack(spacing: 12) {
                            Text("没有模块匹配到《\(item.displayTitle)》")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("重试匹配") {
                                matchGen += 1; searchedModules = 0; matching = true
                                Task {
                                    async let a: Void = matchEmby()
                                    async let b: Void = matchModules()
                                    _ = await (a, b)
                                }
                            }
                            .font(.subheadline.bold())
                        }
                    }
                    resourceSection
                    castSection
                    stillsSection
                    similarSection
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .detailPageWidth()
        }
        }
        .filterPickerSheet($filterPicker)
        .task {
            // 进页即匹配（Emby 与模块并行），点集只定位不再重搜
            async let c: Void = loadExtras()
            if item.isTV { await loadSeasons() }
            _ = await c
            async let a: Void = matchEmby()
            async let b: Void = matchModules()
            _ = await (a, b)
        }
    }


    private func selectEpisode(_ ep: TMDBEpisodeInfo) {
        guard selectedEpisode?.id != ep.id else { return }
        // 点集只过滤已匹配资源，不清空不全量重搜（旧版每点一集重搜全部模块，慢且闪空）
        selectedEpisode = ep
        expandedResourceGroups = []
        // 切集真重置 tab/选中（同模块/猫源口径）：旧档位在本集
        // 消失时旧版高亮旧档、列表按旧档过滤成空，绿勾与播放键分叉
        qualityTab = "全部"; sourceFilter = "全部"; selectedResourceId = nil
        UserDefaults.standard.set(ep.episode_number,
                                  forKey: "tmdb.selectedEp.\(item.tmdbId).\(selectedSeason)")
    }

    // tab 生效值单一真源（同模块/猫源口径）：旧档位在当前资源里
    // 消失回落全部，高亮/过滤/播放目标都认它，不再高亮旧档、
    // 列表却按旧档过滤成空
    private func resolvedQualityTab(entries: [ResourceEntry]) -> String {
        if qualityTab == "全部" { return qualityTab }
        return entries.contains { $0.bucket == qualityTab } ? qualityTab : "全部"
    }
    // 大播放键将播目标（绿勾只认此一张）：显式选中（须在生效 tab
    // 内）> 生效 tab 内画质优先（同档比格式/大小）。旧版播放键认
    // 全区最优（不认 tab/选中）、绿勾每子组首卡各一张，必分叉。
    // 电视剧未选集时候选只认各线路首集（旧 firstPlayable 口径，
    // 不跳播中间集）；该池在生效 tab 内为空（如首集无 720、后面
    // 集有）才回落生效 tab 全池最优，不让有资源却无播放键。
    private var playTargetEntry: ResourceEntry? {
        if episodesLoading { return nil }
        let entries = resourceEntries
        let tab = resolvedQualityTab(entries: entries)
        let tabPool = tab == "全部" ? entries : entries.filter { $0.bucket == tab }
        if let id = selectedResourceId,
           let hit = tabPool.first(where: { $0.id == id }) {
            return hit
        }
        let firstEpPool = (selectedEpisode != nil || !item.isTV) ? tabPool
            : tabPool.filter { entry in
                guard let first = entry.source.episodes.first else { return false }
                return entry.episode.id == first.id && entry.episode.name == first.name
            }
        let pool = firstEpPool.isEmpty ? tabPool : firstEpPool
        var best: ResourceEntry?
        var bestRank = Int.max, bestFormat = Int.max, bestSize = -1.0
        for entry in pool {
            let rank = QualityBucket.rank(entry.bucket)
            let format = QualityBucket.formatRank(entry.source.name + " " + entry.episode.name)
            let size = QualityBucket.parseSize(entry.episode.name)
            if best == nil || rank < bestRank
                || (rank == bestRank && format < bestFormat)
                || (rank == bestRank && format == bestFormat && size > bestSize) {
                bestRank = rank; bestFormat = format; bestSize = size; best = entry
            }
        }
        return best
    }

    // 续播/上次选中集号：本页记住的优先，其次历史记录同名条目集名解析/集序
    private var resumeEpisodeNumber: Int? {
        let saved = UserDefaults.standard.integer(forKey: "tmdb.selectedEp.\(item.tmdbId).\(selectedSeason)")
        if saved > 0 { return saved }
        guard let entry = HistoryStore.shared.entries.first(where: { $0.title == item.displayTitle }),
              let key = entry.progressKey else { return nil }
        let parts = key.split(separator: "|").map(String.init)
        guard let last = parts.last else { return nil }
        if let n = DanmakuTitle.episodeNumber(in: last) { return n }
        if (key.hasPrefix("emby|") || key.hasPrefix("cat|")), let idx = Int(last) {
            return idx + 1
        }
        return nil
    }

    private var ratingRow: some View {
        DetailRatingRow(primaryLabel: "TMDB", primaryValue: item.vote_average,
                        primarySuffix: item.vote_count.map { " · \($0) 票" } ?? "")
    }

    // 选集后的资源按画质分组（4K/1080P/720P/其他），每组横滚全量可见，不截断
    private struct ResourceEntry: Identifiable {
        var id: String
        var module: JSModule
        var detail: DetailResult
        var item: Item
        var source: DetailResult.Source
        var episode: DetailResult.Episode
        var bucket: String
    }
    private var resourceEntries: [ResourceEntry] {
        if episodesLoading { return [] }
        var out: [ResourceEntry] = []
        var seen = Set<String>()
        for match in matches {
            for source in match.1.sources {
                let eps: [DetailResult.Episode]
                if let sel = selectedEpisode {
                    // 复数对位：同集多清晰度变体全量进资源区，各按自己名称分画质桶；
                    // 集数不足/对不上跳过该线路，不展开全部集数错位刷屏
                    eps = EpisodeMatcher.matchAll(source.episodes, number: sel.episode_number)
                } else {
                    eps = source.episodes
                }
                for ep in eps {
                    // 带 match 条目 id+详情 id+集名：同模块多条目/同集多变体 id 不撞；
                    // 去重只去完全相同条目（同线路同 id 同名），不同清晰度保留
                    let entryId = "\(match.0.id)|\(match.2.id)|\(match.1.id)|\(source.id)|\(ep.id)|\(ep.name)"
                    // 资源重复：同模块同线路名同集名只留一张
                    // （同模块多匹配条目回同资源不再重复出卡）
                    let visualKey = match.0.id + "|" + source.name + "|" + ep.name
                    guard seen.insert(entryId).inserted,
                          seen.insert(visualKey).inserted else { continue }
                    out.append(ResourceEntry(
                        id: entryId,
                        module: match.0, detail: match.1, item: match.2,
                        source: source, episode: ep,
                        bucket: QualityBucket.bucket(source.name + " " + ep.name)))
                }
            }
        }
        // 大组内同卡去重在条目层先行：tab 计数/将播目标/选中
        // 勾与分组卡同认去重后条目（旧版只分组时去重，目标卡
        // 可被去重掉、计数对不上）。全量变体收集，分组择优在
        // resourceSection 按档位组内做
        return DriveGroup.dedupeWithinMajor(out,
            line: { $0.source.name },
            key: { DriveGroup.dedupeKey(name: $0.episode.name, bucket: $0.bucket)
                + "|\(QualityBucket.parseSize($0.episode.name))" })
    }
    private var resourceSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if episodesLoading {
                // 切季加载期只骨架：旧季资源不展开、全部集数不刷屏，集数到齐按选中集过滤；
                // 骨架与资源小卡同形（150x70），不用选集骨架
                ResourceLineCardSkeleton()
            } else if !embyMatches.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Emby · \(embyMatches.count)").font(.headline)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 10) {
                            ForEach(Array(embyMatches.enumerated()), id: \.offset) { pair in
                                let em = pair.element
                                NavigationLink {
                                    EmbyDetailView(server: em.0, item: em.1, focusSeason: selectedSeason, focusEpisode: selectedEpisode?.episode_number)
                                } label: {
                                    // 与三板块资源卡同一套 156×88 小卡（旧
                                    // 小卡，不再高度不限）
                                    ResourceLineCard(
                                        option: ResourceLineOption(
                                            id: "\(em.0.id)|\(em.1.Id)",
                                            title: em.1.Name,
                                            path: em.0.name,
                                            source: em.0.name,
                                            desc: em.1.Name,
                                            badgeText: em.1.Name,
                                            cacheNote: ResourceCacheNote.emby(em.1)),
                                        selected: false,
                                        icon: "server.rack")
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
            // 同壳不同策·模块精选：网盘大组→档位子组全量分组，每子组默认
            // 精选最优 3，查看全部展开该组全量；电视剧未选集为全量不截断
            let pickedStrategy = selectedEpisode != nil || !item.isTV
            // 高亮认生效值不认旧 state；切 tab 清显式选中，绿勾/
            // 播放键改认新 tab 最优（同模块/猫源口径）
            // 片3-7 按源（模块）筛选：生效值认现存来源，源消失
            // 回全部不空列表；切源清显式选中同切 tab 口径
            let sourceNames = Array(Set(resourceEntries.map { $0.module.name })).sorted()
            let effectiveSource = sourceNames.contains(sourceFilter)
                ? sourceFilter : "全部"
            let sourceEntries = effectiveSource == "全部" ? resourceEntries
                : resourceEntries.filter { $0.module.name == effectiveSource }
            SourceFilterBar(
                sources: sourceNames,
                counts: Dictionary(grouping: resourceEntries,
                                   by: { $0.module.name }).mapValues(\.count),
                selected: Binding(
                    get: { effectiveSource },
                    set: { sourceFilter = $0; selectedResourceId = nil }))
            let effectiveQualityTab = resolvedQualityTab(entries: sourceEntries)
            QualityTabBar(selected: Binding(
                get: { effectiveQualityTab },
                set: { qualityTab = $0; selectedResourceId = nil }),
                          counts: Dictionary(grouping: sourceEntries, by: \.bucket)
                              .mapValues(\.count))
            let tabEntries = effectiveQualityTab == "全部" ? sourceEntries
                : sourceEntries.filter { $0.bucket == effectiveQualityTab }
            // 绿勾只认大播放键将播目标一张（旧版每子组首卡各一张）
            let effectiveSelectedResourceId = playTargetEntry?.id
            let driveGroups: [(major: String, subs: [(sub: String, entries: [ResourceEntry])])] =
                pickedStrategy
                ? DriveGroup.groupTwoLevel(tabEntries,
                      line: { $0.source.name },
                      bucket: { $0.bucket },
                      size: { QualityBucket.parseSize($0.episode.name) },
                      formatRank: { QualityBucket.formatRank($0.source.name + " " + $0.episode.name) },
                      dedupeKey: { DriveGroup.dedupeKey(name: $0.episode.name, bucket: $0.bucket)
                          + "|\(QualityBucket.parseSize($0.episode.name))" })
                : [(major: "全部", subs: [(sub: "全部", entries: tabEntries)])]
            ForEach(driveGroups, id: \.major) { drive in
                let driveTotal = drive.subs.reduce(0) { $0 + $1.entries.count }
                let driveShown = pickedStrategy
                    ? drive.subs.reduce(0) { sum, subGroup in
                        sum + (expandedResourceGroups.contains("\(drive.major)|\(subGroup.sub)")
                               ? subGroup.entries.count : min(3, subGroup.entries.count))
                      }
                    : driveTotal
                VStack(alignment: .leading, spacing: 10) {
                    // 通用名去重同 App 详情：单组通用组头抑制
                    if ResourceLabelPolicy.showsGroupHeader(
                        sectionTitle: "播放资源", major: drive.major,
                        groupCount: driveGroups.count) {
                    ResourceGroupHeader(
                        title: drive.major,
                        strategy: pickedStrategy ? "精选" : "全量",
                        shown: driveShown, total: driveTotal)
                    }
                    ForEach(drive.subs, id: \.sub) { subGroup in
                        if !subGroup.entries.isEmpty {
                            let groupKey = "\(drive.major)|\(subGroup.sub)"
                            let expanded = expandedResourceGroups.contains(groupKey)
                            let baseShownEntries = (pickedStrategy && !expanded)
                                ? QualityBucket.pickTop3(subGroup.entries,
                                      bucket: { $0.bucket },
                                      size: { QualityBucket.parseSize($0.episode.name) },
                                      formatRank: { QualityBucket.formatRank($0.source.name + " " + $0.episode.name) })
                                : subGroup.entries
                            // 将播目标不在精选 3 内（sheet 选了第 4+ 条）：
                            // 顶替末位进屏，绿勾不许只存在于未渲染条目里
                            let shownEntries: [ResourceEntry] = {
                                guard pickedStrategy, !expanded,
                                      let selId = effectiveSelectedResourceId,
                                      let sel = subGroup.entries.first(where: { $0.id == selId }),
                                      !baseShownEntries.contains(where: { $0.id == selId }),
                                      !baseShownEntries.isEmpty else { return baseShownEntries }
                                return Array(baseShownEntries.dropLast()) + [sel]
                            }()
                            // 组头去重：单子组且子组名=大组名（如百度/百度）
                            // 只留大组一行；多子组保留子组头区分档位池
                            let showSubHeader = drive.major != "全部"
                                && !DriveGroup.isRedundantSub(major: drive.major, sub: subGroup.sub, subCount: drive.subs.count)
                            VStack(alignment: .leading, spacing: 8) {
                                if showSubHeader || (pickedStrategy && subGroup.entries.count > 3) {
                                HStack(spacing: 8) {
                                    if showSubHeader {
                                        ResourceGroupHeader(
                                            title: subGroup.sub,
                                            strategy: pickedStrategy ? "精选" : "全量",
                                            shown: shownEntries.count,
                                            total: subGroup.entries.count,
                                            font: .subheadline.bold())
                                    }
                                    if pickedStrategy && subGroup.entries.count > 3 {
                                        ShowAllResourcesButton(
                                            total: subGroup.entries.count,
                                            expanded: expanded) {
                                            if expanded {
                                                expandedResourceGroups.remove(groupKey)
                                            } else {
                                                expandedResourceGroups.insert(groupKey)
                                            }
                                        }
                                    }
                                }
                                }
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(spacing: 10) {
                                        ForEach(shownEntries) { entry in
                                            let option = ResourceLineOption(
                                                id: entry.id,
                                                title: ResourceLabelPolicy.cardTitle(
                                                    sourceName: entry.source.name,
                                                    episodeName: entry.episode.name,
                                                    index: 0),
                                                path: ResourceLineOption.displayPath(
                                                    entry.episode.id,
                                                    fallback: "\(entry.bucket) · \(entry.episode.name)"),
                                                source: entry.module.name,
                                                desc: "\(entry.bucket) · \(entry.episode.name)",
                                                badgeText: entry.source.name + " " + entry.episode.name,
                                                cacheNote: ResourceCacheNote.module(
                                                    moduleId: entry.module.id,
                                                    detailId: entry.detail.id,
                                                    sourceId: entry.source.id,
                                                    episodeId: entry.episode.id,
                                                    episodeName: entry.episode.name))
                                            Button {
                                                selectedResourceId = entry.id
                                                let all = subGroup.entries
                                                lineSheet = ResourceLineSheetData(
                                                    title: entry.module.name,
                                                    options: all.map { e in
                                                        ResourceLineOption(
                                                            id: e.id,
                                                            title: ResourceLabelPolicy.cardTitle(
                                                                sourceName: e.source.name,
                                                                episodeName: e.episode.name,
                                                                index: 0),
                                                            path: ResourceLineOption.displayPath(
                                                                e.episode.id,
                                                                fallback: "\(e.bucket) · \(e.episode.name)"),
                                                            source: e.module.name,
                                                            desc: "\(e.bucket) · \(e.episode.name)",
                                                            badgeText: e.source.name + " " + e.episode.name,
                                                            cacheNote: ResourceCacheNote.module(
                                                                moduleId: e.module.id,
                                                                detailId: e.detail.id,
                                                                sourceId: e.source.id,
                                                                episodeId: e.episode.id,
                                                                episodeName: e.episode.name))
                                                    },
                                                    selectedId: entry.id,
                                                    onSelect: { selectedResourceId = $0.id },
                                                    destination: { opt in
                                                        let hit = all.first { $0.id == opt.id } ?? entry
                                                        return AnyView(PlayerPage(
                                                            module: hit.module, detail: hit.detail,
                                                            source: hit.source, episode: hit.episode,
                                                            sourceItem: hit.item))
                                                    })
                                            } label: {
                                                ResourceLineCard(
                                                    option: option,
                                                    selected: effectiveSelectedResourceId == entry.id)
                                            }
                                            .buttonStyle(PressableButtonStyle())
                                        }
                                    }
                                    .padding(.trailing, 4)
                                    .horizontalScrollSnapLayout()
                                }
                                .horizontalScrollSnap()
                                .detailHorizontalBleed()
                            }
                        }
                    }
                }
            }
        }
        .resourceLineSheet($lineSheet)
    }
    private var castSection: some View {
        Group {
            if !cast.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("演员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 18) {
                            ForEach(cast) { member in
                                NavigationLink { PersonView(name: member.name, personId: member.id) } label: {
                                    VStack(spacing: 8) {
                                        ZStack {
                                            Circle().fill(Color.gray.opacity(0.15)).frame(width: 76, height: 76)
                                            // 头像归一走 TMDBItem.imageURL 单源；
                                            // 首字垫底+透明占位，拉图失败显首字
                                            // 不显灰色破图图标冒充无头像
                                            InitialIcon(name: member.name, size: 76, circle: true)
                                            if let avatar = TMDBItem.imageURL(member.profile_path, size: "w185") {
                                                PosterImage(urlString: avatar,
                                                            transparentPlaceholder: true)
                                                    .frame(width: 76, height: 76)
                                                    .clipShape(Circle())
                                            }
                                        }
                                        Text(member.name).font(.caption).foregroundStyle(.primary)
                                            .lineLimit(2).frame(width: 84)
                                        if let ch = member.character, !ch.isEmpty {
                                            Text(ch).font(.caption2).foregroundStyle(.secondary)
                                                .lineLimit(1).frame(width: 84)
                                        }
                                    }
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var stillsSection: some View {
        Group {
            let urls = stills.isEmpty ? episodes.compactMap { $0.stillURL } : stills
            if !urls.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("剧照").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(Array(urls.enumerated()), id: \.offset) { _, url in
                                PosterImage(urlString: url)
                                    .frame(width: 240, height: 135)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var similarSection: some View {
        Group {
            if !similar.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("相似作品").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(similar) { sim in
                                NavigationLink { TMDBDetailView(item: sim) } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ZStack {
                                            InitialIcon(name: sim.displayTitle, size: 72)
                                            PosterImage(urlString: sim.posterURL,
                                                        transparentPlaceholder: true)
                                                .frame(width: 110, height: 165)
                                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                        }
                                        .frame(width: 110, height: 165)
                                        Text(sim.displayTitle)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2).multilineTextAlignment(.leading)
                                        if !sim.year.isEmpty {
                                            Text(sim.year).font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(width: 110, alignment: .leading)
                                }
                                .buttonStyle(PressableButtonStyle())
                                .contextMenu { AddToMenuItems(tmdbItem: sim) }
                                .longPressHaptic()
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private func loadExtras() async {
        let kind = item.isTV ? "tv" : "movie"
        async let credits: TMDBCreditsResponse? = tmdbGet("\(kind)/\(item.tmdbId)/credits")
        async let images: TMDBImagesResponse? = tmdbGet("\(kind)/\(item.tmdbId)/images")
        async let similarResp: TMDBResponse? = tmdbGet("\(kind)/\(item.tmdbId)/similar")
        async let recommendResp: TMDBResponse? = tmdbGet("\(kind)/\(item.tmdbId)/recommendations")
        // 类型名走详情接口 genres（列表条目只有 genre_ids 无名字，
        // 不硬编码 id→名映射表冒充数据）；无 Key/空整段不显
        struct TMDBGenreDetail: Decodable {
            struct Genre: Decodable { var name: String? }
            var genres: [Genre]?
        }
        async let genreResp: TMDBGenreDetail? = tmdbGet("\(kind)/\(item.tmdbId)")
        let c = await credits
        cast = (c?.cast ?? []).sorted { ($0.order ?? 999) < ($1.order ?? 999) }
        let im = await images
        stills = (im?.backdrops ?? [])
            .compactMap { TMDBItem.imageURL($0.file_path, size: "w780") }
        // 相似作品空白修：similar 接口对剧集/冷门片常回空，
        // recommendations 兜底合并；剔除自身/无标题空白卡/重复
        // 身份（重复 id 进 ForEach 出空白格），补 media_type
        let selfId = item.id
        var seenSim = Set<String>()
        similar = ((await similarResp)?.results ?? [])
            + ((await recommendResp)?.results ?? [])
        similar = similar
            .map { var it = $0; if it.media_type == nil { it.media_type = kind }; return it }
            .filter { $0.id != selfId
                && !$0.displayTitle.trimmingCharacters(in: .whitespaces).isEmpty
                && seenSim.insert($0.id).inserted }
        tmdbGenres = ((await genreResp)?.genres ?? [])
            .compactMap { LiveClassifier.firstNonEmpty([$0.name]) }
    }

    private func tmdbGet<T: Decodable>(_ path: String) async -> T? {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        comps.queryItems = [URLQueryItem(name: "api_key", value: tmdbKey),
                            URLQueryItem(name: "language", value: "zh-CN")]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private func loadSeasons() async {
        let d: TMDBTVDetail? = await tmdbGet("tv/\(item.tmdbId)")
        seasons = (d?.seasons ?? []).filter { $0.season_number > 0 }
        selectedSeason = seasons.first?.season_number ?? 1
        await loadEpisodes()
    }
    private func loadEpisodes() async {
        seasonGen += 1
        let gen = seasonGen
        episodesLoaded = false
        let d: TMDBSeasonDetail? = await tmdbGet("tv/\(item.tmdbId)/season/\(selectedSeason)")
        guard gen == seasonGen else { return }
        // 集 id 去重保序：重复集 id 进 ForEach 身份冲突、选集重复卡
        var seenEpIds = Set<Int>()
        episodes = (d?.episodes ?? []).filter { seenEpIds.insert($0.id).inserted }
        episodesLoaded = true
        // 默认选中续播/上次集，无则第 1 集：未选集时资源只显该集，不展开全部集数刷屏
        if selectedEpisode == nil || !episodes.contains(where: { $0.id == selectedEpisode?.id }) {
            selectedEpisode = resumeEpisodeNumber.flatMap { n in
                episodes.first { $0.episode_number == n }
            } ?? episodes.first
        }
    }

    private func matchEmby() async {
        let gen = matchGen
        guard UserDefaults.standard.object(forKey: "match.emby") as? Bool ?? true else { return }
        var found = 0, total = 0
        for server in embyStore.servers {
            let client = EmbyClient(server: server)
            // TMDB ID 精确匹配优先（Emby 刮削带 ProviderIds.Tmdb）
            var items = ((try? await client.byTmdbId(item.tmdbId)) ?? []).filter { ($0.type == "Series") == item.isTV }
            total += items.count
            if items.isEmpty {
                let searched = (try? await client.search(item.displayTitle)) ?? []
                total += searched.count
                let target = normalize(item.displayTitle)
                items = searched.filter {
                    let n = normalize($0.Name)
                    return n == target || n.hasPrefix(target) || target.hasPrefix(n)
                }
                if !item.year.isEmpty {
                    items = items.filter { $0.ProductionYear == nil || abs(($0.ProductionYear ?? 0) - (Int(item.year) ?? 0)) <= 1 }
                }
            }
            guard gen == matchGen else { return }
            for it in items where !embyMatches.contains(where: { $0.0.id == server.id && $0.1.Id == it.Id }) {
                embyMatches.append((server, it)); found += 1
            }
        }
        if gen == matchGen { embyDiag = "Emby 搜到 \(total) 条，对上 \(found) 条" }
    }

    private var metaLine: String {
        var parts: [String] = []
        if !item.year.isEmpty { parts.append(item.year) }
        if !tmdbGenres.isEmpty {
            parts.append(tmdbGenres.prefix(3).joined(separator: "/"))
        }
        if let v = item.vote_average, v > 0 { parts.append(String(format: "★ %.1f", v)) }
        return parts.joined(separator: " · ")
    }

    private func normalize(_ t: String) -> String {
        // 去标点/季后缀差异：Emby 名常带「第X季/Season X/:副标题」与 TMDB 名不一致致匹配不到
        var s = t.lowercased()
        for sep in ["：", ":", "·", "-", "—", "(", "（"] {
            if let r = s.range(of: sep) { s = String(s[..<r.lowerBound]) }
        }
        return s.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    private func matchModules() async {
        let enabled = store.modules.filter {
            UserDefaults.standard.object(forKey: "match.module.\($0.id)") as? Bool ?? true
        }
        enabledModuleCount = enabled.count
        guard !enabled.isEmpty else { matching = false; return }
        let gen = matchGen
        matching = true
        let title = item.displayTitle
        let year = item.year
        await withTaskGroup(of: (JSModule, DetailResult, Item)?.self) { group in
            for module in enabled {
                group.addTask {
                    let host = JSModuleHost(module: module)
                    guard let r: ListResult = try? await host.call(
                        "search", params: ["keyword": title, "page": 1, "extra": [:]])
                    else { return nil }
                    let exact = r.items.filter { self.normalize($0.title) == self.normalize(title) }
                    // 前缀命中须紧跟季/集/版等后缀标记，防续集同名前缀误认领
                    let loose = r.items.filter { it in
                        let nt = self.normalize(it.title), nq = self.normalize(title)
                        guard nt.hasPrefix(nq), nt.count > nq.count else { return false }
                        let rest = String(nt.dropFirst(nq.count))
                        return rest.hasPrefix("第") || rest.hasPrefix(":") || rest.hasPrefix("：")
                            || rest.hasPrefix("(") || rest.hasPrefix("（") || rest.hasPrefix(" ")
                    }
                    // 候选逐个试：精确优先，年份对不上试下一条，不整模块放弃
                    for hit in exact + loose {
                        var params: [String: Any] = ["itemId": hit.id, "extra": [:]]
                        params["ref"] = hit.ref?.foundation ?? [:]
                        guard let detail: DetailResult = try? await host.call("detail", params: params),
                              !detail.sources.isEmpty else { continue }
                        if !year.isEmpty, let dy = detail.year, !dy.isEmpty,
                           let a = Int(year.prefix(4)), let b = Int(dy.prefix(4)), abs(a - b) > 1 {
                            continue
                        }
                        return (module, detail, hit)
                    }
                    return nil
                }
            }
            for await result in group {
                guard gen == matchGen else { continue }
                searchedModules += 1
                if let result, !matches.contains(where: { $0.0.id == result.0.id && $0.2.id == result.2.id }) {
                    matches.append(result)
                }
            }
        }
        if gen == matchGen { matching = false }
    }
}

// MARK: - 待看
final class WatchlistStore: ObservableObject {
    static let shared = WatchlistStore()
    @Published var titles: [String] = []
    // TMDB 条目整存，待看页可点进详情；旧版只存标题字符串点不动
    @Published var items: [TMDBItem] = []
    struct ModuleEntry: Codable, Identifiable {
        var moduleId: String
        var item: Item
        var id: String { moduleId + "|" + item.id }
    }
    @Published var moduleEntries: [ModuleEntry] = []
    init() {
        titles = UserDefaults.standard.stringArray(forKey: SettingsKey.watchlist) ?? []
        if let data = UserDefaults.standard.data(forKey: "watchlist.items.v1"),
           let decoded = try? JSONDecoder().decode([TMDBItem].self, from: data) {
            // P0-7 旧数据迁移：按复合键 movie:/tv: 去重保首条（同号电影/剧集
            // 都保留），media_type 缺失的按 title/name 推断补全后回写；
            // 解码失败不回写、不覆盖原数据
            let migrated = decoded.map { $0.canonicalized }.dedupedById()
            items = migrated
            if migrated != decoded { saveItems() }
        }
        if let data = UserDefaults.standard.data(forKey: "watchlist.module.v1"),
           let decoded = try? JSONDecoder().decode([ModuleEntry].self, from: data) {
            moduleEntries = decoded
        }
    }
    // 标题不作身份（P0-7）：contains 只查旧版纯标题待看本身，
    // TMDB 条目一律走 containsItem 复合键，同名不同年互不影响
    func contains(_ t: String) -> Bool { titles.contains(t) }
    func containsItem(_ item: TMDBItem) -> Bool {
        items.contains { $0.id == item.id }
    }
    func toggle(_ t: String) {
        if titles.contains(t) { titles.removeAll { $0 == t } } else { titles.insert(t, at: 0) }
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    func toggleItem(_ item: TMDBItem) {
        // 只按复合键增删；不再顺手删同名旧标题条目（同名可能是另一部，
        // 删了即丢，旧标题行留待用户在待看页手动删）
        if containsItem(item) {
            items.removeAll { $0.id == item.id }
        } else {
            items.insert(item.canonicalized, at: 0)
        }
        saveItems()
    }
    private func saveItems() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: "watchlist.items.v1")
        }
    }
    func remove(at offsets: IndexSet) {
        titles.remove(atOffsets: offsets)
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    func containsModule(moduleId: String, item: Item) -> Bool {
        moduleEntries.contains { $0.moduleId == moduleId && $0.item.id == item.id }
    }
    func toggleModule(moduleId: String, item: Item) {
        if containsModule(moduleId: moduleId, item: item) {
            moduleEntries.removeAll { $0.moduleId == moduleId && $0.item.id == item.id }
        } else {
            moduleEntries.insert(ModuleEntry(moduleId: moduleId, item: item), at: 0)
        }
        // 同 toggleItem：标题不作身份，不顺手删同名旧标题条目
        saveModuleEntries()
    }
    func removeModuleEntries(at offsets: IndexSet) {
        moduleEntries.remove(atOffsets: offsets)
        saveModuleEntries()
    }
    private func saveModuleEntries() {
        if let data = try? JSONEncoder().encode(moduleEntries) {
            UserDefaults.standard.set(data, forKey: "watchlist.module.v1")
        }
    }
    func removeItems(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        saveItems()
    }
    /// 待看页批量删除（P1-14）：tag 前缀分三路 tmdb|/module|/title|
    func removeSelected(tags: Set<String>) {
        guard !tags.isEmpty else { return }
        items.removeAll { tags.contains("tmdb|" + $0.id) }
        moduleEntries.removeAll { tags.contains("module|" + $0.id) }
        titles.removeAll { tags.contains("title|" + $0) }
        saveItems()
        saveModuleEntries()
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    /// 备份导入合并（DataBackup）：三路并集去重，不清现有。
    func merge(titles newTitles: [String], items newItems: [TMDBItem],
               moduleEntries newEntries: [ModuleEntry]) {
        for t in newTitles where !titles.contains(t) { titles.append(t) }
        let knownItems = Set(items.map { $0.id })
        items += newItems.map { $0.canonicalized }.filter { !knownItems.contains($0.id) }
        let knownEntries = Set(moduleEntries.map { $0.id })
        moduleEntries += newEntries.filter { !knownEntries.contains($0.id) }
        saveItems()
        saveModuleEntries()
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
}


// MARK: - Rex1.3靠齐片3：添加到（待看/播放列表拆分）
// Watchlist=想看收藏（bookmark），Playlist=播放列表（list），
// 两仓独立落盘互不串：旧版只有待看一仓，详情/首页无「添加到」
// 菜单。增删一律触感+Toast 确认（MerlinToast 根层单源）。
enum AddToFeedback {
    static func confirm(_ text: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        NotificationCenter.default.post(
            name: Notification.Name("MerlinToast"), object: text)
    }
    static func tap() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}

/// 长按出菜单时的触感（contextMenu 无打开回调）：与菜单同
/// 时长量级的同时手势，只震不拦截点击/滚动。
struct LongPressHaptic: ViewModifier {
    func body(content: Content) -> some View {
        content.simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45)
                .onEnded { _ in AddToFeedback.tap() })
    }
}
extension View {
    func longPressHaptic() -> some View { modifier(LongPressHaptic()) }
}

/// 播放列表仓：与待看同形态（TMDB 整存+模块/Emby/猫源条目），
/// 独立 key playlist.*，删待看不动播放列表、反之亦然。
final class PlaylistStore: ObservableObject {
    static let shared = PlaylistStore()
    @Published var tmdbItems: [TMDBItem] = []
    struct Entry: Codable, Identifiable {
        var moduleId: String
        var item: Item
        var id: String { moduleId + "|" + item.id }
    }
    @Published var entries: [Entry] = []
    init() {
        if let data = UserDefaults.standard.data(forKey: "playlist.tmdb.v1"),
           let decoded = try? JSONDecoder().decode([TMDBItem].self, from: data) {
            tmdbItems = decoded.map { $0.canonicalized }.dedupedById()
        }
        if let data = UserDefaults.standard.data(forKey: "playlist.module.v1"),
           let decoded = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = decoded
        }
    }
    var isEmpty: Bool { tmdbItems.isEmpty && entries.isEmpty }
    var count: Int { tmdbItems.count + entries.count }
    func containsTMDB(_ item: TMDBItem) -> Bool {
        tmdbItems.contains { $0.id == item.id }
    }
    /// 返回 true=已加入，false=已移除
    @discardableResult
    func toggleTMDB(_ item: TMDBItem) -> Bool {
        let added = !containsTMDB(item)
        if added { tmdbItems.insert(item.canonicalized, at: 0) }
        else { tmdbItems.removeAll { $0.id == item.id } }
        if let data = try? JSONEncoder().encode(tmdbItems) {
            UserDefaults.standard.set(data, forKey: "playlist.tmdb.v1")
        }
        return added
    }
    func contains(moduleId: String, item: Item) -> Bool {
        entries.contains { $0.moduleId == moduleId && $0.item.id == item.id }
    }
    @discardableResult
    func toggle(moduleId: String, item: Item) -> Bool {
        let added = !contains(moduleId: moduleId, item: item)
        if added {
            entries.insert(Entry(moduleId: moduleId, item: item), at: 0)
        } else {
            entries.removeAll { $0.moduleId == moduleId && $0.item.id == item.id }
        }
        saveEntries()
        return added
    }
    func removeTMDB(at offsets: IndexSet) {
        tmdbItems.remove(atOffsets: offsets)
        if let data = try? JSONEncoder().encode(tmdbItems) {
            UserDefaults.standard.set(data, forKey: "playlist.tmdb.v1")
        }
    }
    func removeEntries(at offsets: IndexSet) {
        entries.remove(atOffsets: offsets)
        saveEntries()
    }
    func clearAll() {
        tmdbItems = []; entries = []
        UserDefaults.standard.removeObject(forKey: "playlist.tmdb.v1")
        UserDefaults.standard.removeObject(forKey: "playlist.module.v1")
    }
    private func saveEntries() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: "playlist.module.v1")
        }
    }
}

/// 「添加到」菜单内容单源：首页卡/详情/搜索/继续观看共用。
/// TMDB 条目走 tmdbItem，模块/Emby/猫源走 moduleId+item
/// （moduleId 口径与待看/历史一致：模块 id / emby|serverId /
/// cat|base|key|api|name，点回详情不丢来源）。
struct AddToMenuItems: View {
    var tmdbItem: TMDBItem? = nil
    var moduleId: String? = nil
    var item: Item? = nil
    @ObservedObject private var watchlist = WatchlistStore.shared
    @ObservedObject private var playlist = PlaylistStore.shared
    private var inWatchlist: Bool {
        if let tmdbItem { return watchlist.containsItem(tmdbItem) }
        if let moduleId, let item {
            return watchlist.containsModule(moduleId: moduleId, item: item)
        }
        return false
    }
    private var inPlaylist: Bool {
        if let tmdbItem { return playlist.containsTMDB(tmdbItem) }
        if let moduleId, let item {
            return playlist.contains(moduleId: moduleId, item: item)
        }
        return false
    }
    var body: some View {
        Section("添加到") {
            Button {
                let was = inWatchlist
                if let tmdbItem { watchlist.toggleItem(tmdbItem) }
                else if let moduleId, let item {
                    watchlist.toggleModule(moduleId: moduleId, item: item)
                }
                AddToFeedback.confirm(was ? "已从待看移除" : "已加入待看")
            } label: {
                Label(inWatchlist ? "待看（已加入）" : "待看",
                      systemImage: inWatchlist ? "bookmark.fill" : "bookmark")
            }
            Button {
                let added: Bool
                if let tmdbItem { added = playlist.toggleTMDB(tmdbItem) }
                else if let moduleId, let item {
                    added = playlist.toggle(moduleId: moduleId, item: item)
                } else { added = false }
                AddToFeedback.confirm(added ? "已加入播放列表" : "已从播放列表移除")
            } label: {
                Label(inPlaylist ? "播放列表（已加入）" : "播放列表",
                      systemImage: inPlaylist
                          ? "list.bullet.rectangle.fill" : "list.bullet.rectangle")
            }
        }
    }
}

/// 详情玻璃条双钮（待看+播放列表拆开、图标同族带确认）：
/// TMDB/模块详情共用；Emby 待看钮带服务端双写不走此组件的
/// 待看半边，只借播放列表钮（见 EmbyDetailView）。
struct AddToGlassButtons: View {
    var tmdbItem: TMDBItem? = nil
    var moduleId: String? = nil
    var item: Item? = nil
    @ObservedObject private var watchlist = WatchlistStore.shared
    @ObservedObject private var playlist = PlaylistStore.shared
    private var inWatchlist: Bool {
        if let tmdbItem { return watchlist.containsItem(tmdbItem) }
        if let moduleId, let item {
            return watchlist.containsModule(moduleId: moduleId, item: item)
        }
        return false
    }
    private var inPlaylist: Bool {
        if let tmdbItem { return playlist.containsTMDB(tmdbItem) }
        if let moduleId, let item {
            return playlist.contains(moduleId: moduleId, item: item)
        }
        return false
    }
    var body: some View {
        Button {
            let was = inWatchlist
            if let tmdbItem { watchlist.toggleItem(tmdbItem) }
            else if let moduleId, let item {
                watchlist.toggleModule(moduleId: moduleId, item: item)
            }
            AddToFeedback.confirm(was ? "已从待看移除" : "已加入待看")
        } label: {
            Image(systemName: inWatchlist ? "bookmark.fill" : "bookmark")
                .font(.title3).frame(width: 48, height: 48)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(inWatchlist ? "从待看移除" : "加入待看")
        Button {
            let added: Bool
            if let tmdbItem { added = playlist.toggleTMDB(tmdbItem) }
            else if let moduleId, let item {
                added = playlist.toggle(moduleId: moduleId, item: item)
            } else { added = false }
            AddToFeedback.confirm(added ? "已加入播放列表" : "已从播放列表移除")
        } label: {
            Image(systemName: inPlaylist
                  ? "list.bullet.rectangle.fill" : "list.bullet.rectangle")
                .font(.title3).frame(width: 48, height: 48)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(inPlaylist ? "从播放列表移除" : "加入播放列表")
    }
}

// 继续观看续播信息（片3-4）：总时长与进度同 key 查
// progressDuration，口径与 HistoryStore.progressFraction 一致
// （精确 key 优先、剧级 key 取集序最大下级）；清进度只清
// 本条 progressKey 前缀，不动历史条目本身。
extension HistoryStore {
    func progressDurationSeconds(_ e: HistoryEntry) -> Int? {
        guard let dict = UserDefaults.standard
            .dictionary(forKey: SettingsKey.progressDuration) as? [String: Int]
        else { return nil }
        if let k = e.progressKey {
            if let exact = dict[k], exact > 0 { return exact }
            return dict.filter { $0.key.hasPrefix(k + "|") }
                .max(by: { (Int($0.key.split(separator: "|").last ?? "") ?? -1)
                    < (Int($1.key.split(separator: "|").last ?? "") ?? -1) })?
                .value
        }
        return nil
    }
    /// 「看到 12:34 / 共 45:00 · 已看 28%」；无进度回 nil 不编造
    func resumeInfoText(_ e: HistoryEntry) -> String? {
        guard let pos = progressSeconds(e), pos > 0 else { return nil }
        func fmt(_ s: Int) -> String {
            s >= 3600
                ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                : String(format: "%d:%02d", s / 60, s % 60)
        }
        if let dur = progressDurationSeconds(e), dur > pos {
            let pct = Int((Double(pos) / Double(dur) * 100).rounded())
            return "看到 \(fmt(pos)) / 共 \(fmt(dur)) · 已看 \(pct)%"
        }
        return "看到 \(fmt(pos))"
    }
    /// 清本条续播进度（位置+时长同前缀），历史条目保留
    func clearProgress(_ e: HistoryEntry) {
        guard let k = e.progressKey, !k.isEmpty else { return }
        for key in [SettingsKey.progress, SettingsKey.progressDuration] {
            guard var dict = UserDefaults.standard
                .dictionary(forKey: key) as? [String: Int] else { continue }
            let before = dict.count
            dict = dict.filter { $0.key != k && !$0.key.hasPrefix(k + "|") }
            if dict.count != before {
                UserDefaults.standard.set(dict, forKey: key)
            }
        }
        objectWillChange.send()
    }
}

struct WatchlistView: View {
    @ObservedObject var watchlist = WatchlistStore.shared
    @ObservedObject var playlist = PlaylistStore.shared
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @State private var selection: Set<String> = []
    @State private var editMode: EditMode = .inactive
    @State private var confirmBatchDelete = false
    // 片3-7 Watchlist/Playlist 拆分：0=待看 1=播放列表，
    // 两仓独立列表/删除，互不影响
    @State private var segment = 0
    @State private var confirmClearPlaylist = false
    private var watchlistCount: Int {
        watchlist.items.count + watchlist.moduleEntries.count
            + watchlist.titles.count
    }
    private var allTags: Set<String> {
        Set(watchlist.items.map { "tmdb|" + $0.id }
            + watchlist.moduleEntries.map { "module|" + $0.id }
            + watchlist.titles.map { "title|" + $0 })
    }
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if segment == 1 {
                    playlistContent
                } else if watchlist.titles.isEmpty && watchlist.items.isEmpty && watchlist.moduleEntries.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bookmark").font(.system(size: 44))
                            .foregroundStyle(Theme.accent)
                        Text("待看是空的").font(.title3.bold())
                        Text("在首页详情里点「加入待看」").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    List(selection: $selection) {
                        ForEach(watchlist.items) { item in
                            NavigationLink { TMDBDetailView(item: item) } label: {
                                HStack(spacing: 12) {
                                    PosterImage(urlString: item.posterURL)
                                        .frame(width: 44, height: 62)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.displayTitle).font(.headline).lineLimit(2)
                                        Text(item.year).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .tag("tmdb|" + item.id)
                            .listRowBackground(Color.clear)
                        }
                        .onDelete { watchlist.removeItems(at: $0) }
                        ForEach(watchlist.moduleEntries) { entry in
                            if entry.moduleId.hasPrefix("emby|"),
                               let server = embyStore.servers.first(where: { "emby|" + $0.id == entry.moduleId }) {
                                // Emby 收藏：moduleId 存 emby|serverId，点回 Emby 详情；
                                // 海报地址现拼不落盘（不存带 token 的 URL）
                                NavigationLink {
                                    EmbyDetailView(server: server,
                                                   item: EmbyItem(Id: entry.item.id, Name: entry.item.title,
                                                                  type: { if case .string(let t)? = entry.item.ref { return t }; return nil }()))
                                } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: "\(EmbyClient(server: server).normalizedBase)/Items/\(entry.item.id)/Images/Primary?maxWidth=200")
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(server.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .tag("module|" + entry.id)
                                .listRowBackground(Color.clear)
                            } else if entry.moduleId.hasPrefix("cat|"),
                               let parsed = CatSite.fromHistory(moduleId: entry.moduleId, currentBase: "") {
                                // 猫源收藏：moduleId 存 cat 历史格式，点回猫源详情
                                NavigationLink {
                                    CatDetailView(base: parsed.base, site: parsed.site,
                                                  item: CatItem(vod_id: entry.item.id, vod_name: entry.item.title,
                                                                vod_pic: entry.item.poster, vod_remarks: nil,
                                                                vod_year: nil, vod_content: nil,
                                                                vod_play_from: nil, vod_play_url: nil))
                                } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: entry.item.poster, baseURL: parsed.base)
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(parsed.site.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .tag("module|" + entry.id)
                                .listRowBackground(Color.clear)
                            } else if let module = store.modules.first(where: { $0.id == entry.moduleId }) {
                                NavigationLink { ModuleItemDestination(module: module, item: entry.item) } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: entry.item.poster, module: module,
                                                    baseURL: PosterURLResolver.moduleBase(
                                                        module, itemTypes: [entry.item.type]),
                                                    headers: entry.item.customHeaders)
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(module.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .tag("module|" + entry.id)
                                .listRowBackground(Color.clear)
                            } else {
                                Text(entry.item.title)
                                    .tag("module|" + entry.id)
                                    .listRowBackground(Color.clear)
                            }
                        }
                        .onDelete { watchlist.removeModuleEntries(at: $0) }
                        ForEach(watchlist.titles, id: \.self) { t in
                            Text(t).tag("title|" + t).listRowBackground(Color.clear)
                        }
                        .onDelete { watchlist.remove(at: $0) }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle(segment == 1 ? "播放列表" : "待看")
            .safeAreaInset(edge: .top) {
                Picker("列表", selection: $segment) {
                    Text("待看 \(watchlistCount)").tag(0)
                    Text("播放列表 \(playlist.count)").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(Theme.bg)
                .onChange(of: segment) { _, _ in
                    editMode = .inactive; selection = []
                    AddToFeedback.tap()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if segment == 0, !allTags.isEmpty { EditButton() }
                    if segment == 1, !playlist.isEmpty {
                        Button("清空") { confirmClearPlaylist = true }
                    }
                }
                if segment == 0, editMode == .active {
                    ToolbarItem(placement: .bottomBar) {
                        HStack {
                            Button(selection == allTags && !allTags.isEmpty ? "取消全选" : "全选") {
                                selection = selection == allTags ? [] : allTags
                            }
                            Spacer()
                            Button(role: .destructive) { confirmBatchDelete = true } label: {
                                Text("删除所选（\(selection.count)）")
                            }
                            .disabled(selection.isEmpty)
                        }
                    }
                }
            }
            .confirmationDialog("删除所选 \(selection.count) 条待看？",
                                isPresented: $confirmBatchDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    watchlist.removeSelected(tags: selection); selection = []
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("清空播放列表 \(playlist.count) 条？待看不受影响",
                                isPresented: $confirmClearPlaylist, titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    playlist.clearAll()
                    AddToFeedback.confirm("播放列表已清空")
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    // 播放列表段：与待看同行形态（TMDB/Emby/猫源/模块点回
    // 详情），左滑删除只删播放列表仓
    @ViewBuilder private var playlistContent: some View {
        if playlist.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 44)).foregroundStyle(Theme.accent)
                Text("播放列表是空的").font(.title3.bold())
                Text("长按首页卡片或在详情点列表钮加入")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        } else {
            List {
                ForEach(playlist.tmdbItems) { item in
                    NavigationLink { TMDBDetailView(item: item) } label: {
                        HStack(spacing: 12) {
                            PosterImage(urlString: item.posterURL)
                                .frame(width: 44, height: 62)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.displayTitle).font(.headline).lineLimit(2)
                                Text(item.year).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowBackground(Color.clear)
                }
                .onDelete { playlist.removeTMDB(at: $0) }
                ForEach(playlist.entries) { entry in
                    playlistEntryRow(entry)
                }
                .onDelete { playlist.removeEntries(at: $0) }
            }
            .scrollContentBackground(.hidden)
        }
    }
    @ViewBuilder private func playlistEntryRow(
        _ entry: PlaylistStore.Entry) -> some View {
        if entry.moduleId.hasPrefix("emby|"),
           let server = embyStore.servers.first(
               where: { "emby|" + $0.id == entry.moduleId }) {
            NavigationLink {
                EmbyDetailView(
                    server: server,
                    item: EmbyItem(
                        Id: entry.item.id, Name: entry.item.title,
                        type: { if case .string(let t)? = entry.item.ref {
                            return t }; return nil }()))
            } label: {
                HStack(spacing: 12) {
                    PosterImage(urlString: "\(EmbyClient(server: server).normalizedBase)/Items/\(entry.item.id)/Images/Primary?maxWidth=200")
                        .frame(width: 44, height: 62)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.item.title).font(.headline).lineLimit(2)
                        Text(server.name).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .listRowBackground(Color.clear)
        } else if entry.moduleId.hasPrefix("cat|"),
                  let parsed = CatSite.fromHistory(
                      moduleId: entry.moduleId, currentBase: "") {
            NavigationLink {
                CatDetailView(
                    base: parsed.base, site: parsed.site,
                    item: CatItem(vod_id: entry.item.id,
                                  vod_name: entry.item.title,
                                  vod_pic: entry.item.poster,
                                  vod_remarks: nil, vod_year: nil,
                                  vod_content: nil, vod_play_from: nil,
                                  vod_play_url: nil))
            } label: {
                HStack(spacing: 12) {
                    PosterImage(urlString: entry.item.poster, baseURL: parsed.base)
                        .frame(width: 44, height: 62)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.item.title).font(.headline).lineLimit(2)
                        Text(parsed.site.name).font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listRowBackground(Color.clear)
        } else if let module = store.modules.first(
            where: { $0.id == entry.moduleId }) {
            NavigationLink {
                ModuleItemDestination(module: module, item: entry.item)
            } label: {
                HStack(spacing: 12) {
                    PosterImage(urlString: entry.item.poster, module: module,
                                baseURL: PosterURLResolver.moduleBase(
                                    module, itemTypes: [entry.item.type]),
                                headers: entry.item.customHeaders)
                        .frame(width: 44, height: 62)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.item.title).font(.headline).lineLimit(2)
                        Text(module.name).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .listRowBackground(Color.clear)
        } else {
            Text(entry.item.title).listRowBackground(Color.clear)
        }
    }
}

// MARK: - 设置
struct EnvValueRow: View {
    let envKey: String
    @State private var value = ""
    @State private var loaded = false
    @State private var saveTask: Task<Void, Never>?
    var body: some View {
        HStack {
            Text(envKey).font(.subheadline)
            SecureField("值（遮罩）", text: $value)
                .multilineTextAlignment(.trailing)
                .onAppear {
                    // 每次出现重读 Keychain（别处改过不显旧值）；
                    // loaded 门防 onChange 把重读值回写一遍
                    loaded = false
                    value = CredentialStore.get(
                        "env.custom.\(envKey)") ?? ""
                    loaded = true
                }
                .onChange(of: value) { newValue in
                    guard loaded else { return }
                    // Keychain 写防抖：逐字写钥匙串既重又把
                    // 半截值落盘，停笔 0.6 秒才写、离页补写
                    saveTask?.cancel()
                    saveTask = Task {
                        try? await Task.sleep(
                            nanoseconds: 600_000_000)
                        guard !Task.isCancelled else { return }
                        CredentialStore.set(
                            "env.custom.\(envKey)", newValue)
                        saveTask = nil
                    }
                }
                .onDisappear {
                    if saveTask != nil {
                        saveTask?.cancel()
                        saveTask = nil
                        if loaded {
                            CredentialStore.set(
                                "env.custom.\(envKey)", value)
                        }
                    }
                }
        }
    }
}

struct MatchToggleRow: View {
    let title: String
    let key: String
    @State private var on = true
    var body: some View {
        Toggle(title, isOn: $on)
            .onAppear { on = UserDefaults.standard.object(forKey: key) as? Bool ?? true }
            .onChange(of: on) { UserDefaults.standard.set($0, forKey: key) }
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: ModuleStore
    private var matchModulesList: [JSModule] { store.modules }
    private var customEnvKeys: [String] {
        Array(Set(store.modules.flatMap { $0.envPaths ?? [] }
            .filter { $0.hasPrefix("custom.") }
            .map { String($0.dropFirst(7)) })).sorted()
    }
    private func creditRow(_ name: String, _ desc: String, _ link: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                if let link { Text(link).font(.footnote).foregroundStyle(.secondary) }
            }
            Text(desc).font(.footnote).foregroundStyle(.secondary)
        }
    }
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    @AppStorage(SettingsKey.defaultRate) private var defaultRate = 1.0
    @AppStorage(SettingsKey.aspectFill) private var aspectFill = false
    @AppStorage(SettingsKey.rememberProgress) private var rememberProgress = true
    @AppStorage(SettingsKey.autoRotate) private var autoRotate = true
    @AppStorage(SettingsKey.bufferSeconds) private var bufferSeconds = 60.0
    @AppStorage(SettingsKey.autoPiP) private var autoPiP = true
    @AppStorage(SettingsKey.defaultKernel) private var defaultKernel = "auto"
    @AppStorage(SettingsKey.remuxMaxBitrate) private var remuxMaxBitrate = 0.0
    @AppStorage(SettingsKey.hdrToSDR) private var hdrToSDR = true
    @AppStorage(SettingsKey.nextEpisodePreload) private var nextEpisodePreload = true
    @AppStorage(SettingsKey.autoSkip) private var autoSkip = true
    @State private var cacheSizes: [String: Int64] = [:]
    private func fmtBytes(_ n: Int64?) -> String {
        guard let n else { return "统计中…" }
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
    private func refreshCacheSizes() {
        Task.detached(priority: .utility) {
            let sizes: [String: Int64] = [
                "poster": PosterImage.diskUsageBytes(),
                "hamo": HamoFile.usageBytes(),
                "url": Int64(URLCache.shared.currentDiskUsage + URLCache.shared.currentMemoryUsage),
                "preload": PreloadCache.usageBytes(),
            ]
            await MainActor.run { cacheSizes = sizes }
        }
    }
    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage(SettingsKey.danmakuBase) private var danmakuBase = ""
    @AppStorage("danmakuSize") private var danmakuSize = 15.5
    @AppStorage("danmakuOpacity") private var danmakuOpacity = 0.35 // 与 DanmakuController.defaultOpacity 一致（Rex两行低不透明）
    @State private var danmakuProbeResult: String?
    @State private var danmakuProbing = false
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("chrome.showCast") private var showCastBtn = true
    @AppStorage("chrome.showDanmaku") private var showDanmakuBtn = true
    @AppStorage("chrome.showPiP") private var showPiPBtn = true
    @AppStorage("chrome.showTracks") private var showTracksBtn = true
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("controlHide") private var controlHide = 5

    @State private var settingsQuery = ""
    @State private var tmdbSaveTask: Task<Void, Never>?
    /// 设置搜索：查询 trim 后按空白分词、全词命中才显
    /// （旧版整串 contains，多词/带空格查询整段落空）；
    /// 关键词表含 Keychain/密钥等同义入口（TMDB Key 与
    /// env 值都在钥匙串，搜 Keychain 须找得到）。
    private func matchSection(_ keywords: String) -> Bool {
        let tokens = settingsQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
        if tokens.isEmpty { return true }
        return tokens.allSatisfy {
            keywords.localizedCaseInsensitiveContains(String($0))
        }
    }
    private var anySectionMatches: Bool {
        Self.sectionKeywords.contains { matchSection($0) }
    }
    private static let sectionKeywords = [
        "播放 倍速 内核 缓冲 旋转 进度 画质 HDR 磁力 Python py 源 导入",
        "播放控制 快进 快退 手势 锁定 音量 亮度",
        "弹幕 字号 透明度 密度 基址",
        "缓存 清理 图片 预加载 存储 空间",
        "首页编排 分区 排序",
        "字体库 小组件 榜单 画面 HDR 预缓冲 手势 锁定",
        "环境变量 env Keychain 密钥 凭据 钥匙串",
        "自动匹配 弹幕匹配",
        "TMDB key 刮削 Keychain 密钥 API 钥匙串",
        "网盘 百度 夸克 115 登录",
        "备份 恢复 导出 导入 数据",
        "关于 版本", "鸣谢 开源",
    ]
    var body: some View {
        NavigationStack {
            Form {
                if matchSection("播放 倍速 内核 缓冲 旋转 进度 画质 HDR 磁力 Python py 源 导入") {
                Section("播放") {
                    NavigationLink { MagnetTrialView() } label: { Label("磁力播放", systemImage: "link") }
                    NavigationLink { PySpiderImportView() } label: { Label("Python 源", systemImage: "doc.badge.plus") }
                    Picker("默认播放倍速", selection: $defaultRate) {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                            Text(r == 1.0 ? "1×" : String(format: "%g×", r)).tag(r)
                        }
                    }
                    Picker("默认画面模式", selection: $aspectFill) {
                        Text("适应").tag(false)
                        Text("填充").tag(true)
                    }
                    Picker("默认内核", selection: $defaultKernel) {
                        Text("自动（推荐）").tag("auto")
                        Text("Aether").tag("aether")
                        Text("FSPlayer").tag("fsplayer")
                        Text("重封装 RemuxKit").tag("remux")
                        Text("AVPlayer").tag("avplayer")
                    }
                    Text("默认内核作用于猫源与 Hamo 模块起始播放；Emby 首集 FSPlayer 起始，同剧已验证能播或手动选的内核在后续集优先，播放失败自动降档不变。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("记忆播放进度", isOn: $rememberProgress)
                    Toggle("播放时自动旋转屏幕", isOn: $autoRotate)
                    HStack {
                        Text("播放缓冲")
                        Spacer()
                        Text("\(Int(bufferSeconds)) 秒").foregroundStyle(.secondary)
                    }
                    Slider(value: $bufferSeconds, in: 5...120, step: 5)
                    Text("缓冲秒数作用于 Aether（按分片时长换算段数；远程 HLS 系统路设转发缓冲）与 AVPlayer；FSPlayer 试接字节上限（未证实生效）；重封装不读此设置。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("HDR 处理", selection: $hdrToSDR) {
                        Text("转 SDR").tag(true)
                        Text("原样").tag(false)
                    }
                    Text("HDR10 默认转 SDR、杜比视界保留原样；播放中切换即时重路由。FSPlayer 已接正规色调映射（关 HDR 直出）；Aether/AVPlayer 为系统映射。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("下一集预加载", isOn: $nextEpisodePreload)
                    Text("剩余 3 分钟或到片尾标记附近时后台预备下一集（模块/Emby/猫源），切集更快起播；低电量/严重发热不预载。非 HLS 直链探不到时长时不预载。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("自动跳过片头片尾", isOn: $autoSkip)
                    Text("按剧标记后进度条显示小针。开：自动跳过；关：进入片头/片尾区间弹「跳过」按钮，点叉本集不再提示。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("重封装码率上限", selection: $remuxMaxBitrate) {
                        Text("不限（最高画质）").tag(0.0)
                        Text("省流 ≤4 Mbps").tag(4.0)
                        Text("均衡 ≤10 Mbps").tag(10.0)
                        Text("高清 ≤25 Mbps").tag(25.0)
                    }
                    Text("只作用于重封装选档：取不超上限的最高档，全超则取最低档。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                }
                if matchSection("播放控制 快进 快退 手势 锁定 音量 亮度") {
                Section("播放控制") {
                    Toggle("显示快捷按钮", isOn: $showShortcuts)
                    Toggle("顶栏投屏按钮", isOn: $showCastBtn)
                    Toggle("顶栏弹幕按钮", isOn: $showDanmakuBtn)
                    Toggle("顶栏画中画按钮", isOn: $showPiPBtn)
                    Toggle("顶栏字幕/音轨按钮", isOn: $showTracksBtn)
                    Text("播放器按钮逐钮开关（靠齐 Rex）：关掉的按钮顶栏不再显示，功能仍在「更多」面板里。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Stepper("快进/快退 \(seekSeconds) 秒", value: $seekSeconds, in: 5...60, step: 5)
                    Stepper("控制栏自动隐藏 \(controlHide) 秒", value: $controlHide, in: 2...15)
                    Toggle("自动画中画", isOn: $autoPiP)
                    Text("自动画中画作用于 Aether / FSPlayer / AVPlayer / 重封装四内核；改动下次进播放页生效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                }
                if matchSection("弹幕 字号 透明度 密度 基址") {
                Section("弹幕") {
                    Toggle("弹幕开关", isOn: $danmakuOn)
                    TextField("danmu_api 基址（留空走猫源）", text: $danmakuBase)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        danmakuProbing = true; danmakuProbeResult = nil
                        Task {
                            let bases = DanmakuSearch.userBases()
                            if bases.isEmpty {
                                danmakuProbeResult = "未填基址：将走猫源弹幕设置（/website/danmu/setting）"
                            } else {
                                var lines: [String] = []
                                for b in bases { lines.append(await DanmakuSearch.probe(base: b)) }
                                danmakuProbeResult = lines.joined(separator: "\n")
                            }
                            danmakuProbing = false
                        }
                    } label: {
                        HStack {
                            if danmakuProbing { ProgressView() }
                            Text(danmakuProbing ? "测试中…" : "测试弹幕基址连通")
                        }
                    }
                    .disabled(danmakuProbing)
                    if let danmakuProbeResult {
                        Text(danmakuProbeResult).font(.footnote).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("字号")
                        Spacer()
                        Text("\(Int(danmakuSize))").foregroundStyle(.secondary)
                    }
                    Slider(value: $danmakuSize, in: 10...24, step: 1)
                    HStack {
                        Text("不透明度")
                        Spacer()
                        Text("\(Int(danmakuOpacity * 100))%").foregroundStyle(.secondary)
                    }
                    Slider(value: $danmakuOpacity, in: 0.15...1.0, step: 0.05)
                    Text("填了基址只用手填的（不装猫源也能自动匹配，可填多个逗号分隔）；留空走猫源弹幕设置。更多显示设置（密度/速度/区域/描边）在播放页弹幕面板。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                }
                if matchSection("缓存 清理 图片 预加载 存储 空间") {
                Section("缓存") {
                    // 分项显示/清理（P1-7）：数字可核，不再一键名不副实
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("图片缓存（内存+磁盘）")
                            Text("磁盘 \(fmtBytes(cacheSizes["poster"]))，上限 200MB / 30 天过期")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("清内存") {
                            PosterImage.clearMemoryCaches(); refreshCacheSizes()
                        }
                        Button("清理", role: .destructive) {
                            PosterImage.clearCaches(); refreshCacheSizes()
                        }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("模块文件缓存（$file）")
                            Text("\(fmtBytes(cacheSizes["hamo"]))，上限 2GB")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("清理", role: .destructive) {
                            HamoFile.clearAll(); refreshCacheSizes()
                        }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("网络缓存（URLCache）")
                            Text(fmtBytes(cacheSizes["url"]))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("清理", role: .destructive) {
                            URLCache.shared.removeAllCachedResponses(); refreshCacheSizes()
                        }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("预加载缓存")
                            Text(fmtBytes(cacheSizes["preload"]))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("清理", role: .destructive) {
                            PreloadCache.clearAll(); refreshCacheSizes()
                        }
                    }
                    Button(role: .destructive) {
                        PosterImage.clearCaches()
                        HamoFile.clearAll()
                        PreloadCache.clearAll()
                        URLCache.shared.removeAllCachedResponses()
                        refreshCacheSizes()
                        NotificationCenter.default.post(name: Notification.Name("MerlinToast"),
                                                        object: "缓存已清理")
                    } label: {
                        Label("全部清理", systemImage: "trash")
                    }
                }
                }
                if matchSection("首页编排 分区 排序") {
                Section("首页编排") {
                    NavigationLink("分区排序与显隐") { HomeLayoutView(modules: store.modules) }
                }
                }
                if matchSection("字体库 小组件 榜单 画面 HDR 预缓冲 手势 锁定") {
                Section("画面 / 字体 / 组件") {
                    NavigationLink("播放与画面（HDR/预缓冲/手势）") { DeepSettingsView() }
                    NavigationLink("字体库") { FontLibraryView() }
                    NavigationLink("小组件") { WidgetsView() }
                    NavigationLink("榜单") { RankingView() }
                }
                }
                if matchSection("环境变量 env Keychain 密钥 凭据 钥匙串") {
                Section("环境变量") {
                    ForEach(customEnvKeys, id: \.self) { k in
                        EnvValueRow(envKey: k)
                    }
                    if customEnvKeys.isEmpty {
                        Text("没有模块声明 custom.* 环境变量").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                }
                if matchSection("自动匹配 弹幕匹配") {
                Section("自动匹配") {
                    MatchToggleRow(title: "Emby", key: "match.emby")
                    ForEach(matchModulesList) { m in
                        MatchToggleRow(title: m.name, key: "match.module.\(m.id)")
                    }
                }
                }
                tmdbSection
                if matchSection("网盘 百度 夸克 115 登录") {
                Section("网盘") {
                    NavigationLink("网盘账号（UC/迅雷/夸克/百度/阿里/115/123/天翼）") { NetdiskView() }
                }
                }
                if matchSection("备份 恢复 导出 导入 数据") {
                BackupSettingsSection(modules: store.modules)
                }
                if !settingsQuery.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty,
                   !anySectionMatches {
                    Text("没有匹配「\(settingsQuery)」的设置")
                        .foregroundStyle(.secondary)
                }
                if matchSection("关于 版本") {
                Section("关于") {
                    HStack { Text("版本"); Spacer(); Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "").foregroundStyle(.secondary) }
                    HStack { Text("内核"); Spacer(); Text("自动路由（Aether/FSPlayer/重封装/AVPlayer，按流形态与失败降档）").foregroundStyle(.secondary) }
                }
                }
                if matchSection("鸣谢 开源") {
                Section("鸣谢") {
                    creditRow("AetherEngine", "播放内核", "github.com/superuser404notfound/AetherEngine")
                    creditRow("RemuxKit", "自编译重封装（拆流换 fMP4 硬解）", nil)
                    creditRow("Hamo", "JS 模块协议参考（apiVersion 3）", nil)
                    creditRow("TMDB", "影视元数据", "themoviedb.org")
                    creditRow("Emby", "媒体服务器接口", "emby.media")
                    Text("本应用为个人自用工具，模块与媒体内容由用户自行添加。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("设置")
            .searchable(text: $settingsQuery, prompt: "搜索设置")
            .onAppear { settingsOnAppear() }
            .onDisappear { flushTMDBKey() }
        }
    }
}

extension SettingsView {
    @ViewBuilder private var tmdbSection: some View {
        if matchSection("TMDB key 刮削 Keychain 密钥 API 钥匙串") {
            Section("TMDB") {
                SecureField("TMDB API Key", text: $tmdbKey)
                    .onChange(of: tmdbKey) { scheduleTMDBSave($0) }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        }
    }
    /// Keychain 防抖+trim 落盘：逐字写钥匙串且带空格
    /// Key 回首页用不了，停笔 0.6 秒才写
    private func scheduleTMDBSave(_ newValue: String) {
        tmdbSaveTask?.cancel()
        tmdbSaveTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            CredentialStore.set(
                SettingsKey.tmdbKey,
                newValue.trimmingCharacters(
                    in: .whitespacesAndNewlines))
            tmdbSaveTask = nil
        }
    }
    private func flushTMDBKey() {
        // 离页补写防抖中的 TMDB Key，不丢最后输入
        guard tmdbSaveTask != nil else { return }
        tmdbSaveTask?.cancel()
        tmdbSaveTask = nil
        CredentialStore.set(
            SettingsKey.tmdbKey,
            tmdbKey.trimmingCharacters(
                in: .whitespacesAndNewlines))
    }
    private func clampStored(_ value: Binding<Int>,
                             _ range: ClosedRange<Int>) {
        value.wrappedValue = min(max(value.wrappedValue,
                                     range.lowerBound),
                                 range.upperBound)
    }
    private func clampStored(_ value: Binding<Double>,
                             _ range: ClosedRange<Double>) {
        value.wrappedValue = min(max(value.wrappedValue,
                                     range.lowerBound),
                                 range.upperBound)
    }
    private func settingsOnAppear() {
        refreshCacheSizes()
        // TMDB Key 重读 Keychain（备份恢复/别处改过不显
        // 旧值）；防抖在飞时不冲正在编辑的值
        if tmdbSaveTask == nil {
            tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
        }
        // 存量值钳回控件 range：旧版/备份导入的越界值喂
        // Stepper/Slider 会断言崩/跳变，进页先钳
        clampStored($seekSeconds, 5...60)
        clampStored($controlHide, 2...15)
        clampStored($bufferSeconds, 5...120)
        clampStored($danmakuSize, 10...24)
        clampStored($danmakuOpacity, 0.15...1.0)
        if ![0.5, 0.75, 1.0, 1.25, 1.5, 2.0].contains(defaultRate) {
            defaultRate = 1.0
        }
    }
}

// MARK: - Emby 视图
struct EmbyCard: View {
    let server: EmbyServer
    var body: some View {
        SourceRowCard(title: server.name, subtitle: "Emby · \(server.username)") {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.l)
                    .fill(Theme.embyGradient)
                Image(systemName: "server.rack").font(.title2).foregroundStyle(.white)
            }
        }
    }
}

struct AddEmbyView: View {
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.dismiss) var dismiss
    @State private var urlText = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    TextField("http://地址:8096", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码", text: $password)
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                Button {
                    Task { await add() }
                } label: {
                    HStack {
                        if busy { ProgressView() }
                        Text(busy ? "登录中…" : "登录并添加")
                    }
                }
                .disabled(busy || urlText.isEmpty || username.isEmpty)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("添加 Emby")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func add() async {
        busy = true; error = nil
        do {
            let server = try await EmbyClient.login(baseURL: urlText, username: username, password: password)
            embyStore.add(server)
            dismiss()
        } catch { self.error = error.localizedDescription }
        busy = false
    }
}

struct EmbyHomeView: View {
    let server: EmbyServer
    @State private var sections: [(EmbyItem, [EmbyItem])] = []
    @State private var loading = false
    @State private var error: String?
    @State private var loadGen = 0
    @State private var showArrange = false
    // 三区编排（片12走查缺口）：分区顺序/显隐按服务器持久化，
    // 旧版继续观看/最新/收藏+各库固定序不可调
    @AppStorage("emby.sectionOrder") private var orderRaw = ""
    @AppStorage("emby.sectionHidden") private var hiddenRaw = ""
    private var client: EmbyClient { EmbyClient(server: server) }
    private var orderKey: String { server.id + ":" }
    private var arrangedIds: [String] {
        orderRaw.split(separator: ";").first { $0.hasPrefix(orderKey) }
            .map { String($0.dropFirst(orderKey.count)).split(separator: ",").map(String.init) } ?? []
    }
    private var hiddenIds: Set<String> {
        Set(hiddenRaw.split(separator: ";").first { $0.hasPrefix(orderKey) }
            .map { String($0.dropFirst(orderKey.count)).split(separator: ",").map(String.init) } ?? [])
    }
    private func saveArrange(order: [String], hidden: Set<String>) {
        func merge(_ raw: String, _ ids: [String]) -> String {
            var parts = raw.split(separator: ";").map(String.init)
                .filter { !$0.hasPrefix(orderKey) }
            parts.append(orderKey + ids.joined(separator: ","))
            return parts.joined(separator: ";")
        }
        orderRaw = merge(orderRaw, order)
        hiddenRaw = merge(hiddenRaw, Array(hidden))
    }
    private var displayedSections: [(EmbyItem, [EmbyItem])] {
        let order = arrangedIds
        let sorted = sections.sorted { a, b in
            let ia = order.firstIndex(of: a.0.Id) ?? Int.max
            let ib = order.firstIndex(of: b.0.Id) ?? Int.max
            return ia < ib
        }
        return sorted.filter { !hiddenIds.contains($0.0.Id) }
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading && sections.isEmpty {
                // 骨架占位不白屏转圈：分区标题+海报卡同形，
                // 数据渐进到齐交叉淡入替换
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(0..<2, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 10) {
                                SkeletonBlock(height: 22, radius: Theme.Radius.s)
                                    .frame(width: 140).padding(.horizontal, 16)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(spacing: 12) {
                                        ForEach(0..<4, id: \.self) { _ in
                                            VStack(alignment: .leading, spacing: 6) {
                                                SkeletonBlock(height: 144, radius: Theme.Radius.m)
                                                    .frame(width: 104)
                                                SkeletonBlock(height: 14, radius: Theme.Radius.s)
                                                    .frame(width: 88)
                                            }
                                        }
                                    }.padding(.horizontal, 16)
                                }
                                .scrollDisabled(true)
                            }
                        }
                    }.padding(.vertical, 16)
                }
                .overlay(alignment: .bottom) { SlowLoadingOverlay(onRetry: { Task { await load() } }) }
                .transition(.opacity)
            } else if let error, sections.isEmpty {
                VStack(spacing: 12) {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(displayedSections, id: \.0.Id) { section in
                            VStack(alignment: .leading, spacing: 10) {
                                NavigationLink {
                                    EmbyGridView(server: server, section: section.0, initial: section.1)
                                } label: {
                                    HStack {
                                        Text(section.0.Name).font(.title3.bold())
                                        Image(systemName: "chevron.right").font(.subheadline.bold())
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 16)
                                }
                                .buttonStyle(.plain)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 12) {
                                        ForEach(section.1) { item in
                                            // 不用 NavigationLink(value:)：同一条目在继续观看/最新/收藏/媒体库
                                            // 多分区重复出现时 value identity 撞车，push 后立刻弹回上一页
                                            NavigationLink { EmbyDetailView(server: server, item: item) } label: {
                                                VStack(alignment: .leading, spacing: 6) {
                                                    ZStack {
                                                        Theme.surfaceMuted
                                                        InitialIcon(name: item.Name, size: 36)
                                                        PosterImage(urlString: client.imageURL(item: item))
                                                    }
                                                        .aspectRatio(0.72, contentMode: .fit)
                                                        .frame(width: 104)
                                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                                    Text(item.Name).font(.footnote.weight(.medium))
                                                        .lineLimit(2).frame(width: 104, alignment: .leading)
                                                    if let y = item.ProductionYear {
                                                        Text(String(y)).font(.caption2).foregroundStyle(.secondary)
                                                    }
                                                }
                                            }
                                            .buttonStyle(.plain)
                                            .contextMenu {
                                                AddToMenuItems(
                                                    moduleId: "emby|\(server.id)",
                                                    item: { var it = Item(id: item.SeriesId ?? item.Id, title: item.SeriesName ?? item.Name); it.ref = .string(item.type ?? "Movie"); return it }())
                                            }
                                            .longPressHaptic()
                                        }
                                    }
                                    .horizontalScrollSnapLayout()
                                }
                                .horizontalScrollSnap(inset: 16)
                            }
                        }
                    }
                    .padding(.vertical, 16)
                }
                .refreshable { await load() }
            }
        }
        .navigationTitle(server.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showArrange = true } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }.accessibilityLabel("编排分区")
            }
        }
        .sheet(isPresented: $showArrange) { arrangeSheet }
        .task { if sections.isEmpty { await load() } }
    }

    private var arrangeSheet: some View {
        NavigationStack {
            List {
                ForEach(displayedSections.map { $0.0.Id }
                        + sections.map { $0.0.Id }.filter { hiddenIds.contains($0) },
                        id: \.self) { sid in
                    if let sec = sections.first(where: { $0.0.Id == sid }) {
                        HStack {
                            Text(sec.0.Name)
                            Spacer()
                            Button {
                                moveSection(sid, -1)
                            } label: { Image(systemName: "chevron.up") }
                            .buttonStyle(.borderless)
                            Button {
                                moveSection(sid, 1)
                            } label: { Image(systemName: "chevron.down") }
                            .buttonStyle(.borderless)
                            Button(hiddenIds.contains(sid) ? "显示" : "隐藏") {
                                var h = hiddenIds
                                if h.contains(sid) { h.remove(sid) } else { h.insert(sid) }
                                saveArrange(order: currentOrderIds, hidden: h)
                            }.font(.caption.bold())
                        }
                    }
                }
            }
            .navigationTitle("编排分区")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showArrange = false }
                }
            }
        }
    }
    private var currentOrderIds: [String] {
        let known = arrangedIds.filter { id in sections.contains { $0.0.Id == id } }
        return known + sections.map { $0.0.Id }.filter { !known.contains($0) }
    }
    private func moveSection(_ sid: String, _ delta: Int) {
        var ids = currentOrderIds
        guard let i = ids.firstIndex(of: sid) else { return }
        let j = i + delta
        guard ids.indices.contains(j) else { return }
        ids.swapAt(i, j)
        saveArrange(order: ids, hidden: hiddenIds)
    }
    private func load() async {
        loadGen += 1; let gen = loadGen
        loading = true; error = nil
        do {
            var result: [(EmbyItem, [EmbyItem])] = []
            // 渐进上屏：每区到齐即发布，不等全部库拉完才显
            // （旧版串行全拉完才赋值，首页白屏转圈到最后）
            func publish() {
                sections = result.map { section in
                    var seen = Set<String>()
                    return (section.0, section.1.filter { seen.insert($0.Id).inserted })
                }
                // 片3-5 Emby 分区海报预热（前两区各 8 张）
                PosterImage.preheat(sections.prefix(2).flatMap { section in
                    section.1.prefix(8).map {
                        PosterImage.PreheatTarget(
                            urlString: client.imageURL(item: $0))
                    }
                })
            }
            if let resume = try? await client.resume(), !resume.isEmpty {
                result.append((EmbyItem(Id: "__resume", Name: "继续观看", type: "Section"), resume))
                publish()
            }
            guard gen == loadGen else { return }
            if let latest = try? await client.latest(), !latest.isEmpty {
                result.append((EmbyItem(Id: "__latest", Name: "最新添加", type: "Section"), latest))
                publish()
            }
            guard gen == loadGen else { return }
            if let favs = try? await client.favorites(), !favs.isEmpty {
                result.append((EmbyItem(Id: "__fav", Name: "收藏", type: "Section"), favs))
                publish()
            }
            guard gen == loadGen else { return }
            let views = try await client.views()
            guard gen == loadGen else { return }
            for view in views {
                let items = (try? await client.items(parentId: view.Id, limit: 30)) ?? []
                guard gen == loadGen else { return }
                if !items.isEmpty { result.append((view, items)); publish() }
            }
            guard gen == loadGen else { return }
            sections = result.map { section in
                var seen = Set<String>()
                return (section.0, section.1.filter { seen.insert($0.Id).inserted })
            }
            if result.isEmpty { error = "没有找到媒体" }
        } catch {
            guard gen == loadGen else { return }
            self.error = error.localizedDescription
        }
        if gen == loadGen { loading = false }
    }
}

struct EmbyGridView: View {
    let server: EmbyServer
    let section: EmbyItem
    let initial: [EmbyItem]
    @State private var items: [EmbyItem] = []
    @State private var loading = false
    @State private var hasMore = true
    @State private var filterText = ""
    @State private var typeFilter = "全部"
    private var client: EmbyClient { EmbyClient(server: server) }
    // 库内筛选（片12走查缺口）：已加载条目按名/年份/类型即时过滤，
    // 类型 chips 只列本库实际有的类型，不摆空选项
    private var typeOptions: [String] {
        ["全部"] + Array(Set(items.compactMap { $0.type })).sorted()
    }
    private var filtered: [EmbyItem] {
        items.filter { item in
            (typeFilter == "全部" || item.type == typeFilter)
            && (filterText.isEmpty
                || item.Name.localizedCaseInsensitiveContains(filterText)
                || (item.ProductionYear.map { String($0).contains(filterText) } ?? false))
        }
    }
    var body: some View {
        ScrollView {
            if typeOptions.count > 2 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(typeOptions, id: \.self) { t in
                            Button(t) { typeFilter = t }
                                .font(.caption.bold())
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(typeFilter == t ? Theme.accent : Theme.accentSoft,
                                            in: Capsule())
                                .overlay(Capsule().stroke(typeFilter == t ? Color.clear : Theme.chipBorder, lineWidth: 1))
                                .foregroundStyle(typeFilter == t ? .white : .primary)
                        }
                    }
                }
                .contentMargins(.horizontal, 16, for: .scrollContent) // chip 行不套吸附
                .padding(.top, 10)
            }
            if filtered.isEmpty && !items.isEmpty {
                Text("本库已加载 \(items.count) 条中无匹配，加载更多后范围扩大")
                    .font(.footnote).foregroundStyle(.secondary).padding(24)
            }
            // 卡密度：104→88 一行多一列（片12：卡密度低）
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 10)], spacing: 14) {
                ForEach(Array(filtered.enumerated()), id: \.element.id) { idx, item in
                    NavigationLink { EmbyDetailView(server: server, item: item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterImage(urlString: client.imageURL(item: item))
                                .aspectRatio(0.72, contentMode: .fit)
                                .frame(maxWidth: .infinity)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                            Text(item.Name).font(.footnote.weight(.medium)).lineLimit(2)
                            if let y = item.ProductionYear {
                                Text(String(y)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        AddToMenuItems(
                            moduleId: "emby|\(server.id)",
                            item: { var it = Item(id: item.SeriesId ?? item.Id, title: item.SeriesName ?? item.Name); it.ref = .string(item.type ?? "Movie"); return it }())
                    }
                    .longPressHaptic()
                    .onAppear { if filterText.isEmpty && typeFilter == "全部"
                                    && idx >= items.count - 9 { Task { await loadMore() } } }
                }
            }
            .padding(16)
            if loading { ProgressView().padding(.bottom, 20) }
            else if hasMore {
                Button("加载更多") { Task { await loadMore() } }.padding(.bottom, 20)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(section.Name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $filterText, prompt: "库内筛选：片名 / 年份")
        .task { if items.isEmpty { items = initial } }
    }
    private func loadMore() async {
        // 旧版 __ 开头分区（继续观看/最新添加/收藏）直接 return，只剩首页拉的那一页
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        do {
            let more: [EmbyItem]
            switch section.Id {
            case "__resume":
                more = try await client.resume(startIndex: items.count, limit: 60)
            case "__fav":
                more = try await client.favorites(startIndex: items.count, limit: 60)
            case "__latest":
                more = try await client.latest(limit: items.count + 60)
            default:
                // 首页只拉 30 条，下一页必须从已有条数续拉，写死 page*60 会漏掉 31-60 条
                more = try await client.items(parentId: section.Id, startIndex: items.count, limit: 60)
            }
            let fresh = more.filter { m in !items.contains { $0.Id == m.Id } }
            items += fresh
            if fresh.isEmpty { hasMore = false }
        } catch {
            // 失败保留 hasMore，页脚按钮可重试，不误判到底
        }
    }
}

struct EmbyDetailView: View {
    let server: EmbyServer
    let item: EmbyItem
    var focusSeason: Int? = nil
    var focusEpisode: Int? = nil
    @State private var episodes: [EmbyItem] = []
    @State private var loading = true
    @State private var selectedSeason: Int? = nil
    @State private var selectedEpisodeId: String? = nil
    // 同集多版本（MediaSources）全量展示不截断（范围更正：归池留三
    // 只模块 Hamo / TMDB 匹配资源）；仅按画质/大小排序，播放默认第一
    @State private var variants: [EmbyMediaSource] = []
    @State private var variantsForId: String? = nil
    @State private var fetchedSeasonNumbers: [Int] = []
    @State private var favoriteOverride: Bool? = nil
    @State private var lineSheet: ResourceLineSheetData?
    @State private var selectedVariantId: String?
    @State private var variantsError: String? = nil
    @State private var qualityTab = "全部"
    // 演员/相似（Emby People/Similar 接口，本地解码；Emby.swift
    // 模型未含 People 字段，本片不改该文件故在此补最小结构）
    @State private var embyPeople: [EmbyPerson] = []
    @State private var embySimilar: [EmbyItem] = []
    // 演员/相似拉取诊断：空/失败明示一行（服务端未刮削≠壳没渲染），
    // 有数据整行不显；剧照只有头图一张时同行说明
    @State private var embyExtrasDiag: String? = nil
    @ObservedObject private var watchlist = WatchlistStore.shared
    private var client: EmbyClient { EmbyClient(server: server) }
    // 真实分辨率分档：有宽高字段按宽高判（裁切片高不足但宽达标仍算该档），
    // 文件名写 4K 实为 1080 的不再靠标签抢档；无宽高才回退标签分桶
    // 单一真源在 EmbyMediaSource.qualityRank：排序/Tab/筛选/卡面/切集共用
    private func variantRank(_ v: EmbyMediaSource) -> Int { v.qualityRank }
    // tab 生效值单一真源（同模块/猫源口径）：旧档位在当前版本里
    // 消失回落全部，高亮/过滤/播放目标都认它；切集旧 tab 残留
    // 旧版过滤成空列表、无高亮
    private var effectiveQualityTab: String {
        if qualityTab == "全部" { return qualityTab }
        return sortedVariants.contains { $0.qualityBucket == qualityTab }
            ? qualityTab : "全部"
    }
    /// 主播放钮将播目标（绿勾只认此一张）：显式选中（须在生效
    /// tab 内）> 生效 tab 内排序第一。旧版不认 tab：切到 720 tab
    /// 列表只剩 720，绿勾/播放键仍认 4K 首卡，绿勾不在屏必分叉
    private var chosenVariant: EmbyMediaSource? {
        let tab = effectiveQualityTab
        let pool = tab == "全部" ? sortedVariants
            : sortedVariants.filter { $0.qualityBucket == tab }
        return pool.first { $0.id == selectedVariantId } ?? pool.first
    }
    private var sortedVariants: [EmbyMediaSource] {
        variants.enumerated().sorted {
            let ra = variantRank($0.element), rb = variantRank($1.element)
            if ra != rb { return ra < rb }
            let fa = QualityBucket.formatRank($0.element.bucketText)
            let fb = QualityBucket.formatRank($1.element.bucketText)
            if fa != fb { return fa < fb }
            // 同档比码率/大小：两者都有码率比码率、都有大小比大小，
            // 不拿码率数值与文件字节数混比（sortSize 混比会让有大小的一方恒胜）
            let ba = $0.element.bitrate ?? 0, bb = $1.element.bitrate ?? 0
            if ba > 0, bb > 0, ba != bb { return ba > bb }
            let sa = $0.element.size ?? 0, sb = $1.element.size ?? 0
            if sa > 0, sb > 0, sa != sb { return sa > sb }
            return $0.offset < $1.offset
        }.map(\.element)
    }
    private var isSeries: Bool { item.type == "Series" || item.type == "Episode" }
    private var seasonNumbers: [Int] {
        let fromEpisodes = Array(Set(episodes.compactMap { $0.ParentIndexNumber })).sorted()
        if !fromEpisodes.isEmpty { return fromEpisodes }
        if !fetchedSeasonNumbers.isEmpty { return fetchedSeasonNumbers }
        // 单季/集无季号时也显选季行（第 1 季），不整段消失
        return isSeries ? [focusSeason ?? 1] : []
    }
    private var seasonEpisodes: [EmbyItem] {
        guard let selectedSeason else { return episodes }
        let filtered = episodes.filter { $0.ParentIndexNumber == selectedSeason }
        // 集全无季号（单季形态）过滤必空，退全量不误显暂无集数
        if filtered.isEmpty, episodes.allSatisfy({ $0.ParentIndexNumber == nil }) {
            return episodes
        }
        return filtered
    }
    // 收藏：本地待看 + Emby 服务端收藏双写，初始态认服务端 UserData
    private var favoriteModuleId: String { "emby|\(server.id)" }
    private var favoriteItemId: String { item.SeriesId ?? item.Id }
    private var favoriteItem: Item {
        var it = Item(id: favoriteItemId, title: item.SeriesName ?? item.Name)
        it.ref = .string(isSeries ? "Series" : (item.type ?? "Movie"))
        return it
    }
    private var isFavorite: Bool {
        favoriteOverride ?? item.UserData?.IsFavorite
            ?? watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem)
    }
    @ObservedObject private var playlist = PlaylistStore.shared
    private func toggleFavorite() {
        let target = !isFavorite
        favoriteOverride = target
        if watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem) != target {
            watchlist.toggleModule(moduleId: favoriteModuleId, item: favoriteItem)
        }
        Task {
            do {
                try await client.setFavorite(itemId: favoriteItemId, favorite: target)
                await MainActor.run {
                    AddToFeedback.confirm(target ? "已加入待看" : "已从待看移除")
                }
            } catch {
                // 服务端失败回滚双边，不留假收藏态
                await MainActor.run {
                    favoriteOverride = !target
                    if watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem) == target {
                        watchlist.toggleModule(moduleId: favoriteModuleId, item: favoriteItem)
                    }
                    AddToFeedback.confirm("待看同步失败，已回滚")
                }
            }
        }
    }
    private var selectedEpisode: EmbyItem? {
        episodes.first { $0.Id == selectedEpisodeId } ?? seasonEpisodes.first
    }

    var body: some View {
        DetailHost(backdropURL: client.imageURL(item: item, type: "Backdrop") ?? client.imageURL(item: item)) {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 段1 头图+标题+元信息；演员/剧照无数据整段隐藏不占位
                DetailHeroHeader(title: item.Name, meta: embyMetaLine,
                                 posterURL: client.imageURL(item: item),
                                 hasImage: client.imageURL(item: item, type: "Backdrop") != nil
                                     || client.imageURL(item: item) != nil) {
                    PosterImage(urlString: client.imageURL(item: item, type: "Backdrop") ?? client.imageURL(item: item))
                }
                VStack(alignment: .leading, spacing: 20) {
                    // 段2 播放行 + 收藏钮（四详情同壳）
                    DetailGlassActionBar {
                        Group {
                            if isSeries {
                                if let ep = selectedEpisode {
                                    playLink(ep: ep, label: "播放\(episodeLabel(ep))")
                                } else {
                                    Label(loading ? "加载集数中…" : "暂无集数", systemImage: "play.fill")
                                        .font(.headline).lineLimit(1).frame(maxWidth: .infinity).padding(.vertical, 13)
                                        .background(Color.gray.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                        .foregroundStyle(.white)
                                }
                            } else {
                                playLink(ep: item, label: "播放")
                            }
                        }
                        Button { toggleFavorite() } label: {
                            Image(systemName: isFavorite ? "bookmark.fill" : "bookmark")
                                .font(.title3)
                                .frame(width: 48, height: 48)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel(isFavorite ? "从待看移除" : "加入待看")
                        // 片3-7 播放列表独立钮（本地仓，不动
                        // Emby 服务端收藏双写口径）
                        Button {
                            let added = playlist.toggle(
                                moduleId: favoriteModuleId, item: favoriteItem)
                            AddToFeedback.confirm(
                                added ? "已加入播放列表" : "已从播放列表移除")
                        } label: {
                            Image(systemName: playlist.contains(
                                moduleId: favoriteModuleId, item: favoriteItem)
                                ? "list.bullet.rectangle.fill"
                                : "list.bullet.rectangle")
                                .font(.title3)
                                .frame(width: 48, height: 48)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("播放列表")
                    }
                    // 段3 简介
                    if let overview = DetailIntroCleaner.clean(item.Overview, title: item.Name) {
                        ExpandableText(text: overview)
                    }
                    // 段4 评分行（四详情同壳）
                    DetailRatingRow(primaryLabel: "Emby 评分", primaryValue: item.CommunityRating)
                    if isSeries {
                        HStack {
                            Text("选集").font(.title3.bold())
                            Spacer()
                            if let ep = selectedEpisode {
                                Text("已选\(episodeLabel(ep))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        // 段5 选季：单季也显
                        if !seasonNumbers.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 8) {
                                    ForEach(seasonNumbers, id: \.self) { n in
                                        Button("第\(n)季") {
                                            guard (selectedSeason ?? seasonNumbers.first) != n else { return }
                                            selectedSeason = n
                                            selectedEpisodeId = episodes.first { $0.ParentIndexNumber == n }?.Id
                                            // 切季真重置 tab/选中（同模块/猫源口径）
                                            qualityTab = "全部"; selectedVariantId = nil
                                        }
                                        .font(.subheadline.weight((selectedSeason ?? seasonNumbers.first) == n ? .bold : .regular))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background((selectedSeason ?? seasonNumbers.first) == n ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.accentSoft), in: Capsule())
                                        .foregroundStyle((selectedSeason ?? seasonNumbers.first) == n ? .white : .primary)
                                        .overlay(Capsule().stroke((selectedSeason ?? seasonNumbers.first) == n ? Color.clear : Theme.chipBorder, lineWidth: 1))
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .detailHorizontalBleed()
                        }
                        // 段6 集数横滚，选中滚入视野
                        if loading && episodes.isEmpty {
                            EpisodeStillCardSkeleton(detailed: true)
                        } else if seasonEpisodes.isEmpty {
                            Text("暂无集数").font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            ScrollViewReader { proxy in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 12) {
                                        ForEach(seasonEpisodes) { ep in
                                            Button {
                                                selectedEpisodeId = ep.Id
                                                // 切集真重置 tab/选中：旧档位在本集
                                                // 可能不存在，残留空列表/绿勾分叉
                                                qualityTab = "全部"; selectedVariantId = nil
                                            } label: {
                                                EpisodeStillCard(
                                                    imageURL: client.imageURL(item: ep),
                                                    // 集 ImageTags 缺失（Fields 未带/
                                                    // 服务端未下发）时 imageURL 为 nil，
                                                    // 先试无 tag 的集 Primary 图，
                                                    // 再退剧集背景/海报，不直接灰占位
                                                    fallbackURLStrings: [client.primaryImageURL(itemId: ep.Id),
                                                                         client.imageURL(item: item, type: "Backdrop"),
                                                                         client.imageURL(item: item)].compactMap { $0 },
                                                    fallbackEpisode: ep.IndexNumber,
                                                    badge: episodeLabel(ep),
                                                    title: ep.Name,
                                                    meta: embyEpisodeMeta(ep),
                                                    overview: DetailIntroCleaner.clean(ep.Overview, title: ep.Name),
                                                    progress: embyEpisodeProgress(ep),
                                                    selected: selectedEpisode?.Id == ep.Id)
                                            }
                                            .buttonStyle(PressableButtonStyle())
                                            .id(ep.Id)
                                        }
                                    }
                                    .padding(.trailing, 4)
                                    .horizontalScrollSnapLayout()
                                }
                                .defaultScrollAnchor(.leading)
                                .horizontalScrollSnap()
                                .detailHorizontalBleed()
                                // 初始定位同 TMDB 口径：首屏内不滚，
                                // 首屏外锚 leading 滚入，不居中推邻卡
                                .onAppear {
                                    if let id = selectedEpisode?.Id,
                                       let idx = seasonEpisodes.firstIndex(where: { $0.Id == id }),
                                       idx >= 2 {
                                        proxy.scrollTo(id, anchor: .leading)
                                    }
                                }
                                .onChange(of: selectedEpisodeId) { _, newId in
                                    guard let newId,
                                          let idx = seasonEpisodes.firstIndex(where: { $0.Id == newId }),
                                          idx >= 2 else { return }
                                    withAnimation(Theme.Motion.scroll) { proxy.scrollTo(newId, anchor: .leading) }
                                }
                                // 切季复位:旧季offset保留新季从中段开始
                                .onChange(of: selectedSeason) { _, _ in
                                    if let first = seasonEpisodes.first {
                                        proxy.scrollTo(first.Id, anchor: .leading)
                                    }
                                }
                            }
                        }
                    }
                    // 段7 资源：Emby 同集多版本全量横滚不截断，画质排序
                    // 画质从高到低横滚；版本未拉到/拉取失败退单卡默认版本
                    if let ep = isSeries ? selectedEpisode : item {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("资源").font(.title3.bold())
                            ResourceGroupHeader(
                                title: server.name, strategy: "全量",
                                shown: variantsForId == ep.Id && !sortedVariants.isEmpty ? sortedVariants.count : 1,
                                total: variantsForId == ep.Id && !sortedVariants.isEmpty ? sortedVariants.count : 1,
                                font: .subheadline.bold())
                            if variantsForId == ep.Id, !sortedVariants.isEmpty {
                                // 高亮认生效值；切 tab 清显式选中，绿勾/
                                // 播放键改认新 tab 排序第一
                                QualityTabBar(selected: Binding(
                                    get: { effectiveQualityTab },
                                    set: { qualityTab = $0; selectedVariantId = nil }),
                                              counts: Dictionary(grouping: sortedVariants,
                                                                 by: { $0.qualityBucket })
                                                  .mapValues(\.count))
                            }
                            if let variantsError {
                                HStack(spacing: 10) {
                                    Text("版本列表加载失败")
                                        .font(.caption).foregroundStyle(.orange)
                                        .lineLimit(2)
                                    Button("重试") {
                                        Task { await loadVariants(epId: ep.Id, force: true) }
                                    }
                                    .font(.caption.bold())
                                }
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 10) {
                                    if variantsForId == ep.Id && !sortedVariants.isEmpty {
                                        ForEach(sortedVariants.filter { effectiveQualityTab == "全部" || $0.qualityBucket == effectiveQualityTab }) { variant in
                                            playCardLink(ep: ep, variant: variant)
                                        }
                                    } else {
                                        playCardLink(ep: ep)
                                    }
                                }
                                .padding(.trailing, 4)
                                .horizontalScrollSnapLayout()
                            }
                            .horizontalScrollSnap()
                            .detailHorizontalBleed()
                        }
                        .task(id: ep.Id) { await loadVariants(epId: ep.Id) }
                        .resourceLineSheet($lineSheet)
                    }
                    // 段8/9/10 演员/剧照/相似横滚：无数据整段隐藏
                    embyCastSection
                    embyStillsSection
                    embySimilarSection
                    // 演员/相似拉取诊断是内部话，不上屏（无数据整段隐藏）
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .detailPageWidth()
        }
        }
        .task { await loadEpisodes() }
        .task { await loadEmbyExtras() }
    }

    // MARK: Emby 演员/剧照/相似（数据面：People/Similar/BackdropImageTags）

    private func embyEnc(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private func loadEmbyExtras() async {
        // 演员/相似走 EmbyClient 正规接口（Emby.swift people/similar）；
        // 失败与空分开记诊断，不静默整段消失让用户以为壳没做
        var notes: [String] = []
        do {
            embyPeople = try await client.people(itemId: item.Id)
            if embyPeople.isEmpty { notes.append("演员：服务端未返回（未刮削演职员）") }
        } catch {
            notes.append("演员拉取失败：\(JSModuleHost.sanitizeError(error.localizedDescription))")
        }
        do {
            embySimilar = try await client.similar(itemId: item.Id)
            if embySimilar.isEmpty { notes.append("相似作品：服务端未返回") }
        } catch {
            notes.append("相似作品拉取失败：\(JSModuleHost.sanitizeError(error.localizedDescription))")
        }
        if (item.BackdropImageTags ?? []).count < 2 {
            notes.append("剧照：服务端只有头图一张，不重复展示")
        }
        embyExtrasDiag = notes.isEmpty ? nil : notes.joined(separator: "；")
    }

    private var embyCastSection: some View {
        Group {
            if !embyPeople.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("演员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 18) {
                            ForEach(embyPeople) { person in
                                NavigationLink { PersonView(name: person.Name, knownForTitle: item.Name) } label: {
                                    VStack(spacing: 8) {
                                        ZStack {
                                            Circle().fill(Color.gray.opacity(0.15))
                                                .frame(width: 76, height: 76)
                                            // 首字垫底+透明占位：无 tag 也试
                                            // 无 tag 头像地址（personImageURL），
                                            // 真无图 404 落首字不显破图图标
                                            InitialIcon(name: person.Name, size: 76, circle: true)
                                            PosterImage(urlString: client.personImageURL(person),
                                                        transparentPlaceholder: true)
                                                .frame(width: 76, height: 76)
                                                .clipShape(Circle())
                                        }
                                        Text(person.Name).font(.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2).frame(width: 84)
                                        if let role = person.Role, !role.isEmpty {
                                            Text(role).font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1).frame(width: 84)
                                        }
                                    }
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var embyStillsSection: some View {
        Group {
            // 剧照=Backdrop 多图；只有 1 张即头图本身，整段隐藏不重复
            let tags = item.BackdropImageTags ?? []
            if tags.count >= 2 {
                VStack(alignment: .leading, spacing: 14) {
                    Text("剧照").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(Array(tags.enumerated()), id: \.offset) { idx, tag in
                                PosterImage(urlString: client.normalizedBase
                                    + "/Items/\(embyEnc(item.Id))/Images/Backdrop/\(idx)"
                                    + "?maxWidth=900&tag=\(embyEnc(tag))")
                                    .frame(width: 240, height: 135)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var embySimilarSection: some View {
        Group {
            if !embySimilar.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("相似作品").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(embySimilar) { sim in
                                NavigationLink {
                                    EmbyDetailView(server: server, item: sim)
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ZStack {
                                            InitialIcon(name: sim.Name, size: 72)
                                            PosterImage(urlString: client.imageURL(item: sim),
                                                        transparentPlaceholder: true)
                                                .frame(width: 110, height: 165)
                                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                        }
                                        .frame(width: 110, height: 165)
                                        Text(sim.Name)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2).multilineTextAlignment(.leading)
                                        if let y = sim.ProductionYear {
                                            Text(String(y)).font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(width: 110, alignment: .leading)
                                }
                                .buttonStyle(PressableButtonStyle())
                                .contextMenu {
                                    AddToMenuItems(
                                        moduleId: "emby|\(server.id)",
                                        item: { var it = Item(id: sim.SeriesId ?? sim.Id, title: sim.SeriesName ?? sim.Name); it.ref = .string(sim.type ?? "Movie"); return it }())
                                }
                                .longPressHaptic()
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var embyMetaLine: String {
        var parts: [String] = []
        if let y = item.ProductionYear { parts.append(String(y)) }
        // 类型/时长有才显（Genres/RunTimeTicks 服务端字段），无不占位
        if let g = item.Genres?.filter({ !$0.isEmpty }), !g.isEmpty {
            parts.append(g.prefix(3).joined(separator: "/"))
        }
        if !isSeries, item.runtimeSeconds > 0 {
            parts.append("\(max(1, Int(item.runtimeSeconds / 60))) 分钟")
        }
        if isSeries, !episodes.isEmpty { parts.append("共\(episodes.count)集") }
        if let r = item.CommunityRating, r > 0 { parts.append(String(format: "★ %.1f", r)) }
        parts.append(server.name)
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func playLink(ep: EmbyItem, label: String) -> some View {
        // 播放行默认排序第一（画质最高码率最优版本），版本未拉到走默认取流
        NavigationLink {
            playerPage(ep: ep, mediaSourceId: variantsForId == ep.Id ? chosenVariant?.id : nil)
        } label: {
            Label(label, systemImage: "play.fill")
                .font(.headline).lineLimit(1).frame(maxWidth: .infinity).padding(.vertical, 13)
                .background(Color.white, in: Capsule())
                .foregroundStyle(.black)
        }
        .buttonStyle(PressableButtonStyle())
    }

    @ViewBuilder
    private func playCardLink(ep: EmbyItem, variant: EmbyMediaSource? = nil) -> some View {
        let option = ResourceLineOption(
            id: variant?.id ?? "default",
            title: variant?.label ?? ep.Name,
            path: variant.map { "\($0.qualityBucket) · \(ep.Name)" }
                ?? episodeLabel(ep),
            source: server.name,
            desc: variant.map {
                $0.detailText
            } ?? episodeLabel(ep),
            badgeText: variant?.bucketText ?? ep.Name,
            cacheNote: ResourceCacheNote.emby(ep))
        Button {
            selectedVariantId = option.id
            let all = sortedVariants
            lineSheet = ResourceLineSheetData(
                title: server.name,
                options: all.isEmpty ? [option] : all.map { v in
                    ResourceLineOption(
                        id: v.id, title: v.label,
                        path: "\(v.qualityBucket) · \(ep.Name)",
                        source: server.name,
                        desc: v.detailText,
                        badgeText: v.bucketText,
                        cacheNote: ResourceCacheNote.emby(ep))
                },
                selectedId: option.id,
                // sheet 全量版本可跨 tab 选：选中后 tab 回全部，
                // 保绿勾=将播目标且在屏（不回全部则选中在 tab 外，
                // chosenVariant 回落 tab 首卡，绿勾与 sheet 选中分叉）
                onSelect: { selectedVariantId = $0.id; qualityTab = "全部" },
                destination: { opt in
                    AnyView(playerPage(ep: ep,
                                       mediaSourceId: opt.id == "default" ? nil : opt.id))
                })
        } label: {
            ResourceLineCard(option: option,
                             // 绿勾只认将播目标一张；默认单卡（版本未拉到）
                             // 即将播默认版本，恒绿勾不认旧集残留版本表
                             selected: variant == nil
                                 || chosenVariant?.id == option.id)
        }
        .buttonStyle(PressableButtonStyle())
    }

    private func loadVariants(epId: String, force: Bool = false) async {
        if !force, variantsForId == epId, !variants.isEmpty { return }
        do {
            let rawList = try await client.mediaSources(itemId: epId)
            // 切集竞态：回来时选中集已变不串版本
            guard (isSeries ? selectedEpisode : item)?.Id == epId else { return }
            // 版本 id 去重保序：聚合服务端同 MediaSource 重复
            // 下发时资源卡重复、ForEach 身份冲突（不同 id 的
            // 同规格版本是真变体，保留）
            var seenVariantIds = Set<String>()
            let list = rawList.filter { seenVariantIds.insert($0.id).inserted }
            variants = list
            variantsForId = epId
            variantsError = nil
            // 切集清旧集选中版本，不拿上一集 mediaSourceId 播这一集
            if let selectedVariantId, !list.contains(where: { $0.id == selectedVariantId }) {
                self.selectedVariantId = nil
            }
        } catch {
            // 失败可见+可重试（旧版 try? 吞错退单卡无诊断）；不置 variantsForId，
            // 资源区明示默认版本，错误行在上方
            guard (isSeries ? selectedEpisode : item)?.Id == epId else { return }
            variantsError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func playerPage(ep: EmbyItem, mediaSourceId: String? = nil) -> some View {
        // 首集选定档位（选中版本或排序第一）带给切集/下一集/预载同档择优
        let preferredRank = variantsForId == ep.Id
            ? (sortedVariants.first { $0.id == mediaSourceId } ?? chosenVariant)?.qualityRank
            : nil
        if isSeries {
            DirectPlayerPage(title: "\(item.Name) · \(ep.Name)",
                             urlString: client.streamURL(itemId: ep.Id),
                             episodeTitles: episodes.map { "\(item.Name) · \($0.Name)" },
                             episodeURLs: episodes.map { client.streamURL(itemId: $0.Id) },
                             startEpisode: episodes.firstIndex(of: ep) ?? 0,
                             headers: client.playbackHeaders, startKernel: "fsplayer", progressKey: "emby|\(server.id)|\(item.SeriesId ?? item.Id)",
                             historyId: "emby|\(server.id)|\(item.SeriesId ?? item.Id)", historyTitle: item.SeriesName ?? item.Name,
                             historyPoster: client.imageURL(item: item), historyModuleId: "emby|\(server.id)",
                             historyItemId: item.SeriesId ?? item.Id, historyItemRef: .string("Series"),
                             resolveEpisodeURL: { idx in
                                 guard episodes.indices.contains(idx) else { return nil }
                                 // 带同档策略、失败抛诊断上屏（旧版 try? 吞诊断回退同形态 streamURL 再 404）
                                 let r = try await client.playbackURL(
                                     itemId: episodes[idx].Id, preferredRank: preferredRank)
                                 return DirectResolvedURL(url: r.url, playSessionId: r.playSessionId,
                                                          mediaSourceId: r.mediaSourceId,
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", headers: r.headers,
                                                          playMethod: r.playMethod, isDolbyVision: r.isDolbyVision, isHDR10: r.isHDR10)
                             },
                             embyServer: server,
                             embyItemId: { idx in episodes.indices.contains(idx) ? episodes[idx].Id : nil },
                             serverResumeSeconds: Dictionary(uniqueKeysWithValues:
                                 episodes.enumerated().compactMap { i, e in
                                     e.serverResumeSeconds > 0 ? (i, e.serverResumeSeconds) : nil }),
                             serverDurationSeconds: Dictionary(uniqueKeysWithValues:
                                 episodes.enumerated().compactMap { i, e in
                                     e.runtimeSeconds > 0 ? (i, e.runtimeSeconds) : nil }),
                             resolveInitialURL: {
                                 let r = try await client.playbackURL(
                                     itemId: ep.Id, mediaSourceId: mediaSourceId,
                                     preferredRank: preferredRank)
                                 return DirectResolvedURL(url: r.url, playSessionId: r.playSessionId,
                                                          mediaSourceId: r.mediaSourceId,
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", headers: r.headers,
                                                          playMethod: r.playMethod, isDolbyVision: r.isDolbyVision, isHDR10: r.isHDR10)
                             })
        } else {
            DirectPlayerPage(title: item.Name, urlString: client.streamURL(itemId: item.Id), headers: client.playbackHeaders, startKernel: "fsplayer", progressKey: "emby|\(server.id)|\(item.Id)",
                             historyId: "emby|\(server.id)|\(item.Id)", historyTitle: item.Name,
                             historyPoster: client.imageURL(item: item), historyModuleId: "emby|\(server.id)",
                             historyItemId: item.Id, historyItemRef: .string(item.type ?? "Movie"),
                             embyServer: server, embyItemId: { _ in item.Id },
                             serverResumeSeconds: item.serverResumeSeconds > 0
                                 ? [0: item.serverResumeSeconds] : [:],
                             serverDurationSeconds: item.runtimeSeconds > 0
                                 ? [0: item.runtimeSeconds] : [:],
                             resolveInitialURL: {
                                 let r = try await client.playbackURL(
                                     itemId: item.Id, mediaSourceId: mediaSourceId,
                                     preferredRank: preferredRank)
                                 return DirectResolvedURL(url: r.url, playSessionId: r.playSessionId,
                                                          mediaSourceId: r.mediaSourceId,
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", headers: r.headers,
                                                          playMethod: r.playMethod, isDolbyVision: r.isDolbyVision, isHDR10: r.isHDR10)
                             })
        }
    }

    // 选集卡元信息：日期（PremiereDate）+ 时长（RunTimeTicks）+
    // 续播/已看完，与 TMDB 集卡同口径（日期 · 时长）；字段缺哪项
    // 少哪项，不编造。
    private func embyEpisodeMeta(_ ep: EmbyItem) -> String? {
        var parts: [String] = []
        if let day = ep.premiereDay { parts.append(day) }
        if let ticks = ep.RunTimeTicks, ticks > 0 {
            parts.append("\(max(1, Int(ticks / 600_000_000))) 分钟")
        }
        if ep.UserData?.Played == true {
            parts.append("已看完")
        } else if ep.serverResumeSeconds > 0 {
            parts.append("看到 \(max(1, Int(ep.serverResumeSeconds / 60))) 分钟")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func embyEpisodeProgress(_ ep: EmbyItem) -> Double? {
        if ep.UserData?.Played == true { return 1 }
        if let pct = ep.UserData?.PlayedPercentage, pct > 0 {
            return min(1, pct / 100)
        }
        if ep.serverResumeSeconds > 0, let ticks = ep.RunTimeTicks, ticks > 0 {
            return min(1, ep.serverResumeSeconds / (Double(ticks) / 10_000_000))
        }
        return nil
    }

    private func episodeLabel(_ ep: EmbyItem) -> String {
        if let s = ep.ParentIndexNumber, let e = ep.IndexNumber { return "S\(s)E\(e)" }
        return ep.Name
    }

    private func loadEpisodes() async {
        let seriesId = item.type == "Episode" ? item.SeriesId : item.Id
        guard isSeries, let seriesId else { loading = false; return }
        loading = true
        if let seasons = try? await client.seasons(seriesId: seriesId) {
            fetchedSeasonNumbers = seasons.compactMap { $0.IndexNumber }.sorted()
            var all: [EmbyItem] = []
            for season in seasons {
                all += (try? await client.episodes(seriesId: seriesId, seasonId: season.Id)) ?? []
            }
            // 集 Id 去重保序：季列表重叠时同集重复进选集横滚、
            // ForEach 身份冲突
            var seenEpIds = Set<String>()
            episodes = all.filter { seenEpIds.insert($0.Id).inserted }
        }
        // SeriesId 缺失/季集拉取失败但手里这集可播（服务端继续观看直达集）：
        // 不显暂无集数，退单集列表
        if episodes.isEmpty, item.type == "Episode" { episodes = [item] }
        loading = false
        // 默认选中：焦点集 > 本机最近观看集 > 服务端续播集 > 本机最远集 > 首集
        if let focusSeason, let focusEpisode,
           let hit = episodes.first(where: { $0.ParentIndexNumber == focusSeason && $0.IndexNumber == focusEpisode }) {
            selectedSeason = focusSeason
            selectedEpisodeId = hit.Id
        } else if let resume = resumeEpisode {
            selectedSeason = resume.ParentIndexNumber ?? seasonNumbers.first
            selectedEpisodeId = resume.Id
        } else {
            selectedSeason = seasonNumbers.first
            selectedEpisodeId = seasonEpisodes.first?.Id ?? episodes.first?.Id
        }
    }

    private var resumeEpisode: EmbyItem? {
        // 1) 本机最近观看集（历史条目 progressKey 带集序；旧版取最大集序，
        //    回看旧集后进详情仍跳最远集）
        let progressPrefix = "emby|\(server.id)|\(item.SeriesId ?? item.Id)|"
        if let entry = HistoryStore.shared.entries.first(where: {
            ($0.progressKey ?? "").hasPrefix(progressPrefix)
        }), let key = entry.progressKey,
           let idx = Int(key.dropFirst(progressPrefix.count)),
           episodes.indices.contains(idx) {
            return episodes[idx]
        }
        // 2) 服务端续播集（清本机/换设备后靠它）：直达集本身优先，
        //    否则未播完且有位置的集里 LastPlayedDate 最新者
        if item.type == "Episode", item.serverResumeSeconds > 0,
           let hit = episodes.first(where: { $0.Id == item.Id }) {
            return hit
        }
        let serverCandidates = episodes.filter { $0.serverResumeSeconds > 0 }
        if let hit = serverCandidates.max(by: {
            ($0.UserData?.LastPlayedDate ?? "") < ($1.UserData?.LastPlayedDate ?? "")
        }) { return hit }
        // 3) 本机最远集兜底
        let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let candidates = dict.keys.filter { $0.hasPrefix(progressPrefix) }
            .compactMap { Int($0.dropFirst(progressPrefix.count)) }
        guard let idx = candidates.max(), episodes.indices.contains(idx) else { return nil }
        return episodes[idx]
    }
}

// MARK: - 直连播放页（Emby 等）
/// 取流结果：URL+会话/版本（Emby 回写对账）+选中候选诊断
struct DirectResolvedURL {
    var url: String
    var playSessionId: String? = nil
    var mediaSourceId: String? = nil
    var diag: String = ""
    // 切集/预载新集自带请求头（猫源 play 回的 headers）：nil=沿用宿主 headers，
    // 非 nil 整体替换，防预载命中后拿旧集 headers 播新集链被防盗链拒
    var headers: [String: String]? = nil
    // 新集清晰度档位（猫源 play 回的 variants）：切集/预载命中后展示新集档位，
    // 不再切一集清晰度菜单就消失（旧版只回单 url、variantsStale 后无档可选）
    var variantLabels: [String] = []
    var variantURLs: [String] = []
    var playMethod: String? = nil   // Emby PlayMethod 真值随取流透传（R5）
    // Emby 选中版本流内 HDR 标记随取流透传路由（杜比回 Aether/HDR10 进 FS）
    var isDolbyVision = false
    var isHDR10 = false
}
struct DirectPlayerPage: View {
    @Environment(\.dismiss) private var dismiss
    @State private var kernel: String? = nil
    let title: String
    let urlString: String
    // 选集/清晰度/下一集（Emby 集列表、猫源集列表传入；无数据不显示对应按钮）
    var episodeTitles: [String] = []
    var episodeURLs: [String] = []
    var startEpisode: Int = 0
    var variantLabels: [String] = []
    var variantURLs: [String] = []
    var startVariant: Int = 0
    var headers: [String: String] = [:]
    var danmakuURL: String? = nil
    var externalSubtitles: [AetherExternalSubtitle] = []
    var isLiveInput = false // 入口显式直播（猫源按 URL 形态传）
    var startKernel: String = "aether"
    var progressKey: String = ""
    // 历史记录身份（猫源/Emby 传入）：记录的 progressKey 与保存 key 同为 progressKey|集序，切集同步更新
    var historyId: String? = nil
    var historyTitle: String? = nil
    var historyPoster: String? = nil
    var historyModuleId: String? = nil
    var historyItemId: String? = nil
    var historyItemRef: JSONValue? = nil
    var resolveEpisodeURL: ((Int) async throws -> DirectResolvedURL?)? = nil
    // Emby 进度回写身份（P1-4）：非 Emby 入口不传则不上报
    var embyServer: EmbyServer? = nil
    var embyItemId: ((Int) -> String?)? = nil
    // 服务端续播位置/时长（集序→秒，Emby 下传）：续播取 max(本机,服务端)，
    // 播完清进度靠时长判（非 HLS 探不到时长时唯一来源）
    var serverResumeSeconds: [Int: Double] = [:]
    var serverDurationSeconds: [Int: Double] = [:]
    @State private var embyPlaySessionId: String? = nil
    @State private var embyMediaSourceId: String?
    @State private var embyPlayMethod: String? = nil
    @State private var embyStartedEp: Int? = nil
    @State private var resolveError: String? = nil
    // 过期重取同集封顶 1 次（半糖录屏循环）：计数宿主保留，
    // 切集/手动重试清零；首帧 URL 供锁钮等待期撤下
    @State private var expiredRefetchCount = 0
    @State private var expiredRefetchEp: Int? = nil
    @State private var firstFrameURL: String? = nil
    // 直播 FLV 宿主首帧看门狗记账（半糖连接中）：真首帧 URL
    // （onVideoSize/位置推进实锤，不认 loading 期 playing=true）；
    // liveRetryGeneration 进分支 .id，重取同址/重试强制重挂内核，
    // 旧版同 URL 不重挂、内层 fellBack 已置连接中无限。
    @State private var liveFrameURL: String? = nil
    @State private var liveRetryGeneration = 0
    @State private var resolvingEpisode = false  // 切集取流中：旧 URL 不以新集号重建
    @State private var resolveErrorEp: Int? = nil
    @State private var initialRetryGeneration = 0
    @State private var lastEmbyReport: Date = .distantPast
    // 下一集预加载（直连页 Emby/猫源，与 App 模块路同口径）：HLS 时长探测+
    // 剩余≤180s/≥90%/片尾针前60s 触发，只预 resolve 不下字节，5 分钟 TTL
    @State private var directDuration: Double? = nil
    @State private var directDurationURL: String? = nil
    @State private var directDurationFailedAt: Date? = nil
    @State private var preloadedEp: Int? = nil
    @State private var preloadedURL: String? = nil
    @State private var preloadedSession: String? = nil
    @State private var preloadedMediaSource: String? = nil
    @State private var preloadedHeaders: [String: String]? = nil
    @State private var preloadedVariantLabels: [String] = []
    @State private var preloadedVariantURLs: [String] = []
    @State private var resolvedVariantLabels: [String] = []
    @State private var resolvedVariantURLs: [String] = []
    // 切集后新集 headers 覆盖宿主初始 headers（猫源每集 play 可回不同防盗链头）
    @State private var resolvedHeaders: [String: String]? = nil
    // Emby token 异源过滤：activeURL 与 Emby 基址不同源时剥
    // X-Emby-Token/X-Emby-Authorization（服务端原样 URL/Path 可
    // 指向第三方签名链，带 token 泄漏且可能破签）；只剥 Emby
    // 两头，猫源自带防盗链头原样保留。探活/四内核全认此单源。
    private var activeHeaders: [String: String] {
        let raw = resolvedHeaders ?? headers
        guard let embyServer,
              !EmbyClient.isSameOrigin(activeURL, EmbyClient(server: embyServer).normalizedBase)
        else { return raw }
        return raw.filter {
            !["x-emby-token", "x-emby-authorization"].contains($0.key.lowercased())
        }
    }
    @State private var preloadedAt: Date? = nil
    @State private var preloadTask: Task<Void, Never>? = nil
    @State private var preloadAttemptEp: Int? = nil
    @State private var preloadAttemptAt: Date? = nil
    // 初始集异步取流（Emby PlaybackInfo）：解析完才进播放器，失败显诊断并兜底 urlString
    var resolveInitialURL: (() async throws -> DirectResolvedURL)? = nil
    @State private var initialResolved = false
    @State private var initialDiag = ""
    @State private var epIndex: Int? = nil
    @State private var variantIndex: Int? = nil
    @State private var currentURL: String? = nil
    // 弹幕时钟：Aether onTime / Native·Remux onTime 回调共用，宿主构造注入各内核一份
    @State private var aetherTime: Double = 0
    @State private var danmakuPlaying = true
    @State private var playbackRate: Double = UserDefaults.standard.object(forKey: "settings.defaultRate") as? Double ?? 1
    @StateObject private var danmaku = DanmakuController()
    @State private var showDanmakuPanel = false
    // 竖屏限高限宽同更多/线路面板（70% 宽×72% 高）：
    // DanmakuPanel 本体在 Danmaku.swift（320×全高，非本片
    // 文件），宿主侧竖屏等比缩放整面板不裁切内容，横屏
    // 原样；自带压暗层补缩放后露出的边，点空白关闭。
    // App/Aether/FS 路同规格须并行片补。
    @ViewBuilder private var danmakuPanelOverlay: some View {
        let bounds = UIScreen.main.bounds
        if bounds.width <= bounds.height {
            ZStack(alignment: .trailing) {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .onTapGesture { showDanmakuPanel = false }
                DanmakuPanel(controller: danmaku) { showDanmakuPanel = false }
                    .scaleEffect(
                        x: min(272, bounds.width * 0.70)
                            / min(320, bounds.width - 48),
                        y: 0.72, anchor: .trailing)
            }
        } else {
            DanmakuPanel(controller: danmaku) { showDanmakuPanel = false }
        }
    }
    @State private var exitingPlayer = false
    // 退出时序与 App 路对齐：①先淡（+微缩）0.18s，方向仍锁横屏
    // 不动，旋转不落在播放画面上斜转；②淡完锁竖屏+同事务无动画
    // 退页。旧版转竖与缩放同帧、0.55s 后才 dismiss（观察项退修）
    private func closeDirect() {
        guard !exitingPlayer else { return }
        showDanmakuPanel = false
        withAnimation(.easeOut(duration: 0.18),
                      completionCriteria: .logicallyComplete) {
            exitingPlayer = true
        } completion: {
            OrientationResolver.exitPlayer()
            var tx = Transaction(); tx.disablesAnimations = true
            withTransaction(tx) { dismiss() }
        }
    }
    @State private var currentTitle: String? = nil
    // 切集后 variantLabels/variantURLs 仍是上一集的（resolve 只回单 url），标记失效不再展示/可选
    @State private var variantsStale = false
    // 自动路由预探结果（按 URL 记）：怪流预探直达 FS；Emby 直达 FS 不预探
    @State private var autoFSURL: String? = nil
    // 自动回退状态位（按 URL 记）：FS/重封装已失败过的 URL 不再自动进，防互踢成环
    @State private var fsFailedURL: String? = nil
    @State private var remuxFailedURL: String? = nil
    // Aether 已自动失败 URL：AV 失败回退认它防弹回 AE 互踢
    // （同 App 路 aetherFailedURL，旧版直连页缺此账）
    @State private var aetherFailedURL: String? = nil
    @State private var probeDoneURL: String? = nil
    // AV 直连失败自动降 Aether 只降一次（按 URL 记，防环）
    @State private var nativeFallbackURL: String? = nil
    // 内核粘性记账：manual 只认菜单手动选（kernel 也会被自动降档赋值，不能拿 kernel!=nil 当手动）；
    // recordedGoodKey 防暂停/恢复反复写 UserDefaults
    @State private var manualKernelSelected = false
    // 本集显性手动选择的作用域 URL：切集/切档即失效（粘性偏好仍跨集，
    // 但身份压粘性）。旧版 manualKernelSelected+kernel 跨集不失效，
    // SDR 集手动 FS 带进杜比集进 FS、手动 Aether 带进 HDR 集不转 SDR
    @State private var manualKernelScope: String? = nil
    @State private var stickinessSuppressed = false
    @State private var probeGeneration = 0
    @State private var resolveGeneration = 0
    @State private var probeDolbyURL: String? = nil
    @State private var probeHDRURL: String? = nil  // 流内 PQ 实锤身份（与怪流 autoFSURL 分开，失败回 Aether）
    // Emby 服务端流内标记身份（取流透传，按 URL 记）：杜比回 Aether、
    // HDR10 进 FS。旧版标记只进资源卡徽标，Emby 写死 FS 起始把
    // 杜比源也送进 FS（免费版 P5 不支持，监工 FAIL）。
    @State private var embyDolbyURL: String? = nil
    @State private var embyHDRURL: String? = nil
    // Emby 服务端身份已核 URL（两标记皆 false = 服务端判 SDR/无 HDR）：
    // 与猫源/直链「身份未知」区分，Emby 直达 FS 不被预探挡起播；
    // 后台预探仍跑，探到杜比/HDR 与服务端矛盾时以流内实锤纠正
    @State private var serverIdentityURL: String? = nil
    @State private var preloadedDolby = false
    @State private var preloadedHDR = false
    private func applyEmbyHDRFlags(url: String, dolby: Bool, hdr: Bool) {
        embyDolbyURL = dolby ? url : nil
        embyHDRURL = hdr && !dolby ? url : nil
        serverIdentityURL = embyServer != nil ? url : nil
        if dolby || hdr {
            NSLog("[HDR] emby stream dolby=%@ hdr10=%@", dolby ? "yes" : "no", hdr ? "yes" : "no")
        }
    }
    @State private var hdrNameRefutedURL: String? = nil  // 名称标 HDR 但流内实锤 SDR：纠回，名称只临时起始
    // 同 App 路：宿主观察 HDR 开关，切换即时重算身份路由，
    // 旧版直读 UserDefaults 不触发 body 重算、切开关无变化
    @AppStorage(SettingsKey.hdrToSDR) private var hdrToSDRSetting = true
    @State private var lastGoodSampleTime: Double? = nil
    @State private var lastGoodSampleWall: Date? = nil
    @State private var recordedGoodKey: String? = nil
    @State private var goodBaselineKey: String? = nil
    @State private var goodBaselineTime: Double = 0
    @State private var goodBaselineWall: Date? = nil
    // 直连页 isLive 不靠标题/集数猜（含「直播」二字的片名会误判）：
    // 入口显式 isLiveInput，或预探实锤 HLS 直播清单（无 ENDLIST，
    // StreamProbe.isLiveHLS）按 URL 记账翻直播；下方 onTime/startAt/
    // 四分支集表已按 !isLive 守卫，翻转即全链生效。
    @State private var detectedLiveURL: String? = nil
    // 卡顿记忆线路身份：progressKey（Emby 服务器+剧 / 猫源站源）+画质桶
    private var stallLine: String {
        StallMemory.lineKey(progressKey.isEmpty ? title : progressKey,
                            QualityBucket.bucket((variantLabels.indices.contains(variantIndex ?? startVariant)
                                ? variantLabels[variantIndex ?? startVariant] : "") + " " + title))
    }
    // 同剧内核粘性 key：progressKey（Emby 服务器+剧 / 猫源站源），空则标题
    private var stickinessLine: String { progressKey.isEmpty ? title : progressKey }
    // 起始内核优先序：粘性偏好（手动或已验证成功）> Emby 写死 FS 起始
    // > 卡顿记忆 > 设置默认 > startKernel。首集可 FS 起始，用户切 AE 成功后
    // 同季后续集 AE 起始，不再被写死 FS/预探顶回
    private var formatName: String {
        // 剥剧名只留集名段+档位：剧名含 HDR/杜比字样不是格式标记，
        // 旧版 activeTitle 全拼会误路由（HDR 名称缺口，与 App 路同口径）
        let epPart = activeTitle.hasPrefix(showName)
            ? String(activeTitle.dropFirst(showName.count)) : activeTitle
        // 猫源线路名（progressKey cat|站|id|线路）带格式标记时一并认：
        // 旧版只认集名+档位，线路标「杜比/HDR」而集名无标记整批漏判
        let linePart = progressKey.hasPrefix("cat|")
            ? progressKey.split(separator: "|", omittingEmptySubsequences: false)
                .dropFirst(3).joined(separator: "|") : ""
        return epPart + " " + linePart + " "
            + (activeVariantLabels.indices.contains(variantIndex ?? startVariant)
            ? activeVariantLabels[variantIndex ?? startVariant] : "")
    }
    // 内容身份（单一真源 QualityBucket.resolveHDRIdentity）：名称+
    // Emby 服务端+流内预探合并，杜比 > HDR10。路由/回退/粘性/卡顿
    // 记忆全部只认此结论，不再各拼布尔。
    private var hdrIdentity: QualityBucket.HDRContentIdentity {
        QualityBucket.resolveHDRIdentity(
            name: formatName,
            serverDolby: embyDolbyURL == activeURL,
            serverHDR: embyHDRURL == activeURL,
            probeDolby: probeDolbyURL == activeURL,
            probeHDR: probeHDRURL == activeURL,
            nameRefuted: hdrNameRefutedURL == activeURL)
    }
    // 杜比身份含直播（名称/服务端可判）：杜比永不自动进 FS/重封装，
    // 只让本集显性手动选择（explicitManualSelection）
    private var isDolbyContent: Bool { hdrIdentity == .dolbyVision }
    private var isHDR10Content: Bool { !isLive && hdrIdentity == .hdr10 }
    // 本集显性手动选择（菜单当场选、作用域=本 URL）：自动路由/身份
    // 路由/自动回退不覆盖；跨集带入的只是粘性，身份压粘性
    private var explicitManualSelection: Bool {
        manualKernelSelected && manualKernelScope == activeURL
    }
    // 起始内核优先序：身份（杜比 Aether / HDR10 FS 转 SDR）> 粘性
    // （手动或自动）> Emby 写死 FS 起始 > 设置默认 > 卡顿记忆。
    // 身份压手动粘性：SDR 集手动选过 FS/Aether，同剧杜比/HDR 集按
    // 身份走；本集显性手动由 kernel 状态+explicitManualSelection 守，
    // 不经此函数（kernel 非 nil 时 effectiveStartKernel 不被采用）。
    private var liveFLV: Bool {
        LiveFLVRoute.isLiveFLV(isLive: isLive, url: activeURL)
    }
    // 直播 FLV 宿主首帧看门狗触发：12 秒无首帧实锤（liveFrameURL
    // 未记本 URL）即记坏当前内核换另一路，双坏落错误页；不等内层
    // 30 秒看门狗（录屏连接中），也不落 AV/重封装。显性手动不抢。
    private func liveFLVFirstFrameTimeout(kernelAtStart: String, urlAtStart: String) {
        guard liveFLV, !explicitManualSelection, resolveError == nil,
              activeURL == urlAtStart, actualKernel == kernelAtStart,
              liveFrameURL != activeURL,
              kernelAtStart == "fsplayer" || kernelAtStart == "aether"
        else { return }
        NSLog("[LiveFLV] first-frame timeout %.0fs kernel=%@ -> switch",
              LiveFLVRoute.firstFrameTimeout, kernelAtStart)
        if kernelAtStart == "fsplayer" { fsFailedURL = activeURL }
        else { aetherFailedURL = activeURL }
        StallMemory.record(line: stallLine, badKernel: kernelAtStart)
        KernelStickiness.recordBad(line: stickinessLine, kernel: kernelAtStart)
        manualKernelSelected = false
        manualKernelScope = nil
        if let dest = LiveFLVRoute.afterFailure(
            from: kernelAtStart, isLive: isLive, url: activeURL,
            fsFailed: fsFailedURL == activeURL,
            aetherFailed: aetherFailedURL == activeURL) {
            kernel = dest
        } else {
            resolveError = "直播连接失败，FSPlayer 与 Aether 均无首帧，房间可能已下线或网络不通"
            resolveErrorEp = curEp
        }
    }
    private var effectiveStartKernel: String {
        if isDolbyContent { return "aether" }
        // 直播 FLV/RTMP 默认 FS 起始（半糖连接中）：压粘性/设置默认/
        // 卡顿记忆选的 Aether/AV/重封装，只让本集显性手动（kernel
        // 非 nil 不经此函数）与杜比（上方已定案）；FS 已失败本 URL
        // 才 Aether 起始，双失败由失败回调落错误页不落 AV。
        if let liveStart = LiveFLVRoute.startKernel(
            isLive: isLive, url: activeURL,
            fsFailed: fsFailedURL == activeURL,
            explicitManual: explicitManualSelection, dolby: isDolbyContent) {
            return liveStart
        }
        if isHDR10Content && hdrToSDRSetting
            && fsFailedURL != activeURL { return "fsplayer" }
        // 设置原样 HDR 全回 Aether（用户拍板）：身份同样压粘性与
        // Emby 写死 FS 起始，旧版原样仍落 FS（监工 FAIL）。怪流
        // HDR 原样由预探 autoFS 搭车 FS 直出（allowDirect=原样），
        // Aether 失败回退落 AV 原样路，均不经此起始分支
        if isHDR10Content { return "aether" }
        // 自动粘性 AV/重封装不压默认 Aether（同 App 路）；手动尊重
        if let sticky = KernelStickiness.preferred(line: stickinessLine),
           sticky.manual || (sticky.kernel != "avplayer" && sticky.kernel != "remux") {
            return sticky.kernel
        }
        // Emby 直达 FS（用户拍板不再猜取流形态）：卡顿记忆不压过 FS 起始，手动切走仍可
        if startKernel == "fsplayer" { return "fsplayer" }
        // 设置默认内核（P1-5）：auto=Aether 起始+预探路由，其余直达所选内核
        let userDefault = UserDefaults.standard.string(forKey: SettingsKey.defaultKernel) ?? "auto"
        let base = userDefault == "auto" ? startKernel : userDefault
        // 卡顿记忆只跳坏内核且不选身份禁区：杜比禁 FS/重封装、HDR10
        // 转 SDR 时禁非 FS（身份分支在上已定案，此处为防改序的兜底）
        let avoiding: Set<String> = isDolbyContent ? ["fsplayer", "remux"]
            : (isHDR10Content && hdrToSDRSetting
               ? ["aether", "avplayer", "remux"] : [])
        if let stall = StallMemory.preferredKernel(line: stallLine, selected: base,
                                                   avoiding: avoiding) {
            return stall
        }
        return base
    }
    private var autoRouteEligible: Bool {
        // 怪流自动路由资格：手动粘性/本集显性手动挡怪流直达 FS；
        // 身份路由与身份预探不看此资格（见 hdrRoutedFS/probe task）
        KernelStickiness.preferred(line: stickinessLine)?.manual != true
            && !explicitManualSelection
            && (kernel == "auto" || kernel == nil)
    }
    private var liveRemuxBlocked: Bool {
        LiveClassifier.remuxBlockedForLive(
            isLive: isLive, url: activeURL,
            explicitManual: explicitManualSelection)
    }
    private var useRemux: Bool {
        // 预探识别怪流直达 FS 压自动重封装（同 App 路）
        if !isLive && autoRouteEligible && autoFSURL == activeURL
            && fsFailedURL != activeURL && !explicitManualSelection {
            return false
        }
        if liveRemuxBlocked { return false }
        // 本 URL 重封装已失败过不再自动进（P0-1）；手动菜单再选 remux 时
        // 各 setter 清 remuxFailedURL，手动重试仍可进。杜比身份禁重封装
        // （DV 被拆流丢配置）、HDR10 转 SDR 时 FS 优先于重封装，
        // 均只让本集显性手动选择
        return (kernel ?? effectiveStartKernel) == "remux" && remuxFailedURL != activeURL
            && (explicitManualSelection
                || (!isDolbyContent && !hdrRoutedFS))
    }
    // 当前实际在播内核（成功记粘性用）：auto 归一 aether
    private var actualKernel: String {
        if useRemux { return "remux" }
        if useFS { return "fsplayer" }
        let k = kernel ?? effectiveStartKernel
        if dolbyRoutedAether { return "aether" }
        return (k == "aether" || k == "auto") ? "aether" : "avplayer"
    }
    // HDR10 身份直达 FS 转 SDR：压粘性/自动回退留下的 kernel 状态
    // （Aether/AV/重封装），只让本集显性手动、设置关、FS 已失败本 URL
    private var hdrRoutedFS: Bool {
        isHDR10Content && hdrToSDRSetting
            && !explicitManualSelection
            && fsFailedURL != activeURL
    }
    // 杜比身份路由 Aether：压粘性 FS/重封装与自动回退状态，只让本集
    // 显性手动；Aether 已自动失败降 AV 后 kernel=avplayer 不再弹回
    // Aether 成环（AV 杜比路为失败终点）
    private var dolbyRoutedAether: Bool {
        isDolbyContent && !explicitManualSelection && kernel != "avplayer"
    }
    private var useFS: Bool {
        // 杜比永不自动进 FS、FS 已失败本 URL 不再自动进，均只让本集
        // 显性手动选择（菜单当场选 FS 重试清 fsFailedURL）
        (explicitManualSelection || (!isDolbyContent && fsFailedURL != activeURL))
            && ((kernel ?? effectiveStartKernel) == "fsplayer" || hdrRoutedFS
            // 直播 FLV 自动链 FS 优先：kernel 残留 avplayer/remux
            // 自动降档值也不落 AV/重封装（AV 不认 FLV）；kernel=
            // aether 是 FS 失败后自动去向，不抢回 FS 成环
            || (liveFLV && !explicitManualSelection && kernel != "aether"
                && fsFailedURL != activeURL)
            || (!isLive && autoRouteEligible && autoFSURL != nil && autoFSURL == activeURL
                && fsFailedURL != activeURL))
    }
    private var probePending: Bool {
        // 身份未知且非 Emby 服务端已核：等预探定案再起播，防杜比先
        // 进 FS/重封装、HDR 先进 Aether/AV 过亮后才被预探纠正。
        // 名称/服务端身份已定、Emby 已核 SDR、本集显性手动、直播不挡；
        // 预探 8 秒封顶且有跳过出口。旧版只挡 Aether/auto 起始，
        // 粘性/卡顿/默认 FS·重封装·AV 起始身份未知直接起播（监工 FAIL）
        !isLive && !explicitManualSelection
            && hdrIdentity == .unknown
            && serverIdentityURL != activeURL
            && validURL != nil && probeDoneURL != activeURL
            // 先起播（监工FAIL:探测整段挡起播黑屏干等）：起始
            // Aether/auto 对杜比/HDR 均安全，先播、预探后台跑，
            // 身份回来再路由切 FS；只有起始 FS/重封装/AV（杜比
            // 进错内核风险）才等探测定案
            && ["fsplayer", "remux", "avplayer"].contains(kernel ?? effectiveStartKernel)
    }
    private var activeURL: String { currentURL ?? urlString }
    private var activeVariantLabels: [String] {
        !resolvedVariantLabels.isEmpty ? resolvedVariantLabels
            : (variantsStale ? [] : variantLabels)
    }
    private var activeVariantURLs: [String] {
        !resolvedVariantURLs.isEmpty ? resolvedVariantURLs
            : (variantsStale ? [] : variantURLs)
    }
    // resolve 回的新集档位落位：标签/地址等长非空才认，选中下标对齐当前 url
    private func applyResolvedVariants(labels: [String], urls: [String], url: String,
                                       selectedIndex: Int? = nil) {
        guard !labels.isEmpty, labels.count == urls.count else { return }
        resolvedVariantLabels = labels
        resolvedVariantURLs = urls
        variantsStale = false
        // HLS master 当前 URL 不在档位表内，认预探选定档下标
        variantIndex = urls.firstIndex(of: url) ?? selectedIndex
    }
    // 只认 http/https 绝对地址 + 自家内存清单 file（FC），
    // 垃圾串/任意本地 file 不进播放器黑屏
    private var validURL: URL? {
        guard let u = URL(string: activeURL.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        if MemoryPlaylist.isPlayableFile(u) { return u }
        guard let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              u.host != nil else { return nil }
        return u
    }
    private var activeTitle: String {
        // 切集后 currentTitle 只剩集名：拼回剧名，顶栏不丢剧名（首集同格式）
        guard let cur = currentTitle, !cur.isEmpty else { return title }
        return cur.contains(showName) ? cur : "\(showName) · \(cur)"
    }
    private var curEp: Int { epIndex ?? startEpisode }
    // 点播实锤（红果误判直播锁定）：点播 HLS 清单可无 ENDLIST
    // （服务端不下发尾标），无 ENDLIST 单信号不得压过集号集表/
    // 已知时长。带集号的多集表（第N集/EPn）或服务端/探得时长
    // >0 即点播；直播房间名无集号不受影响，显式 isLiveInput
    // 仍最高。锁钮/方向/选集全认 isLive，纠回一处全链生效。
    private var hasVODEvidence: Bool {
        if (serverDurationSeconds[curEp] ?? 0) > 0 { return true }
        if directDurationURL == activeURL, (directDuration ?? 0) > 0 {
            return true
        }
        let numbered = episodeTitles.filter {
            DanmakuTitle.episodeNumber(
                in: $0.components(separatedBy: "·").last ?? $0) != nil
        }
        return episodeTitles.count > 1 && numbered.count >= 2
    }
    private var isLive: Bool {
        isLiveInput || (detectedLiveURL == activeURL && !hasVODEvidence)
    }
    // 直播底栏误显选集：四内核分支统一在宿主边界清集表/下一集，
    // 不靠各内核 overlay 自觉隐藏（isLiveInput 接线后即生效）
    private var branchEpisodeTitles: [String] { isLive ? [] : episodeTitles }
    private var branchOnNext: (() -> Void)? {
        (!isLive && curEp + 1 < episodeTitles.count)
            ? { selectEpisode(curEp + 1) } : nil
    }
    // 剧名（去「· 集名」后缀）：片头/片尾标记 key 口径与 App 路一致
    private var showName: String {
        title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
    }
    // 集号只解析集名段（剧名本体含EP数字不冒充集号），
    // 解析不到用集序；季号从剧名解析供映射消歧
    private var danmakuEpisode: Int {
        let epTitle = episodeTitles.indices.contains(curEp)
            ? episodeTitles[curEp] : (currentTitle ?? "")
        let segment = epTitle.components(separatedBy: "·").last?
            .trimmingCharacters(in: .whitespaces) ?? epTitle
        return DanmakuTitle.episodeNumber(in: segment) ?? (curEp + 1)
    }
    private var danmakuSeason: Int? {
        DanmakuTitle.seasonNumber(in: showName)
    }
    private var danmakuKey: String {
        // 带 progressKey+集序唯一键：同名同集号不同剧/线路切过去必须重跑，不串弹幕
        "\(progressKey)|\(curEp)|\(showName)|\(danmakuEpisode)|\(curEp == startEpisode ? (danmakuURL ?? "") : "")"
    }
    private var danmakuInfoText: String {
        danmaku.isOn ? "开（\(danmaku.items.count) 条）" : "关"
    }
    // 弹幕层单源构造，注入四内核分支内部（画面上、控制下）；
    // 旧宿主 ZStack 后兄弟挂法把弹幕压在控制/等待/面板之上。
    // 切内核重挂走历史重建 epoch，controller 数据不重下。
    private var danmakuLayer: AnyView {
        AnyView(DanmakuOverlay(controller: danmaku, currentTime: aetherTime,
                               isPlaying: danmakuPlaying, playbackRate: playbackRate)
            .ignoresSafeArea())
    }
    // Aether 续播起点：直播不续播；点播取 max(记住进度, 本剧片头标记)
    private var aetherStartAt: Double {
        guard !isLive else { return 0 }
        let remember = UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true
        let key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"
        let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let local = remember ? Double(dict[key] ?? 0) : 0
        // 服务端续播接通：清本机/换设备后仍从服务端位置续（旧版只认本机）
        let saved = max(local, serverResumeSeconds[curEp] ?? 0)
        let autoSkip = UserDefaults.standard.object(forKey: "settings.autoSkip") as? Bool ?? true
        return autoSkip ? max(saved, Double(UserDefaults.standard.integer(forKey: "skipIntro." + showName))) : saved
    }
    private func manualKernelChosen(_ k: String) {
        autoFSURL = nil
        if k == "aether" || k == "auto" { aetherFailedURL = nil }
        // 身份是内容事实，手动选内核不清身份：旧版清 probeDolby/HDR，
        // 手动 Aether 失败后自动回退认不出杜比又送进 FS、手动 FS 失败
        // 认不出 HDR 降重封装。选「自动」才清身份重探（下方分支）
        goodBaselineKey = nil; recordedGoodKey = nil
        lastGoodSampleTime = nil; lastGoodSampleWall = nil
        if k == "auto" {
            KernelStickiness.clear(line: stickinessLine)
            manualKernelSelected = false
            manualKernelScope = nil
            stickinessSuppressed = true
            probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
            probeDoneURL = nil
            probeGeneration += 1
        } else {
            manualKernelSelected = true
            manualKernelScope = activeURL
            stickinessSuppressed = false
            if !isLive {
                KernelStickiness.recordGood(line: stickinessLine, kernel: k, manual: true)
            }
        }
        kernel = k
    }
    // 切集/切档：本集显性手动与自动回退 kernel 状态一并失效，下一集/
    // 下一档重新按身份>粘性定案（粘性偏好本身跨集保留）。直播不重置
    // 手动（直播无集身份路由，手动选择带到下一档）
    private func resetKernelForContentSwitch() {
        guard !isLive else { return }
        kernel = nil
        manualKernelSelected = false
        manualKernelScope = nil
        aetherFailedURL = nil
        nativeFallbackURL = nil
    }
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // 退出只淡出+微缩：旧版页内自锚 matchedGeometry（锚点在
            // 本页 ZStack 内、整页又绑同一 id）旋转退出时双份播放层
            // 并排（2026-12-21 录屏 79-80s 实锤），撤 matched 只留淡出
            if let resolveError {
                resolveErrorOverlay(resolveError)
            } else if resolvingEpisode {
                // 解析黑屏出口真接线：重试=同集重走 selectEpisode
                // （resolveGeneration 递增作废旧回包），返回=closeDirect
                PlayerLoadingView(title: activeTitle, stage: "切集取流中…",
                                  poster: historyPoster, timeout: 15, onCancel: { closeDirect() },
                                  onRetry: { selectEpisode(curEp) })
            } else if resolveInitialURL != nil && !initialResolved {
                PlayerLoadingView(title: activeTitle, stage: initialDiag.isEmpty ? "向服务器取流…" : initialDiag,
                                  poster: historyPoster, timeout: 15, onCancel: { closeDirect() },
                                  onRetry: { initialRetryGeneration += 1 })
            } else if let url = validURL {
                kernelBranch(url: url)
            } else {
                invalidURLOverlay
            }
            // 弹幕已注入各内核分支内部（画面上、控制/等待下），
            // 宿主只留面板（压弹幕）与锁钮（压面板、面板开时撤）
            if showDanmakuPanel {
                danmakuPanelOverlay
            }
            // overlay 整页常挂：探测/取流/报错/退出期只撤锁钮+边缘条
            // （interactive=false），系统音量桥不撤，实体音量键不触发
            // 灵动岛 HUD（监工 FAIL F2；旧版整 overlay 门控桥未挂）
            PlayerLockOverlay(interactive: validURL != nil && resolveError == nil
                              && !probePending && !resolvingEpisode && !exitingPlayer
                              && firstFrameURL == activeURL
                              && (initialResolved || resolveInitialURL == nil))
        }
        // 白边根治：宿主根层全屏+黑底，内核/弹幕不再被安全区收窄
        .background(Color.black.ignoresSafeArea())
        .presentationBackground(.black)
        .ignoresSafeArea()
        // 斜转修：退出只淡出不缩放/收圆角（同 App 路口径），
        // 缩放与随后转竖叠加即斜转拉伸
        .opacity(exitingPlayer ? 0 : 1)
        .animation(Theme.Motion.drawer, value: showDanmakuPanel)
        // 弹幕面板信号给 PlayerLockOverlay 撤边缘条/锁定钮；独立
        // source="danmaku" 不与 av 共用防互相覆盖。onAppear 补发当前态
        // （同 App 路）：overlay 条件重挂时 onChange 不触发（片②残留）
        .onAppear { PlayerPanelSignal.post(source: "danmaku", open: showDanmakuPanel) }
        .onChange(of: showDanmakuPanel) { open in
            PlayerPanelSignal.post(source: "danmaku", open: open)
        }
        // 方向宿主层：挂直连页外层，切集/切内核只换内层视图不触发方向退出
        .playerOrientation(isLive: isLive)
        .statusBarHidden(true) // 直连/猫源/Emby 同模块路藏状态栏（录屏浅灰条）
        .navigationTitle(activeTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { recordHistory(ep: curEp) }
        // 换 URL（切集 resolve 回包/切清晰度/重取链）清预探残留，旧集 autoFS 不串新集
        .onChange(of: activeURL) { _ in autoFSURL = nil; detectedLiveURL = nil }
        .onDisappear {
            PlayerPanelSignal.post(source: "danmaku", open: false)
            preloadTask?.cancel(); preloadTask = nil
            // 未成功取流/位置 0 不报 stopped，防清服务端续播
            if embyStartedEp == curEp, aetherTime > 0 {
                embyReport(.stopped, paused: true)
            }
        }
        .task(id: initialRetryGeneration) {
            guard let resolveInitialURL, !initialResolved else {
                // 无异步取流入口（猫源直链）进页即报 started（Emby 恒有取流入口）
                if resolveInitialURL == nil { reportStartedIfNeeded(ep: curEp) }
                return
            }
            do {
                let r = try await resolveInitialURL()
                applyEmbyHDRFlags(url: r.url, dolby: r.isDolbyVision, hdr: r.isHDR10)
                currentURL = r.url
                embyPlaySessionId = r.playSessionId
                embyMediaSourceId = r.mediaSourceId
                        embyPlayMethod = r.playMethod ?? embyPlayMethod
                if let h = r.headers { resolvedHeaders = h }
                if !r.diag.isEmpty {
                    initialDiag = r.diag
                    // R5：成功诊断可见（旧版只在加载页一闪、进播放即消失）：
                    // toast 2.5s + 日志留痕，真机截图/日志可对候选形态
                    NSLog("[Emby] resolved %@", r.diag)
                    NotificationCenter.default.post(
                        name: Notification.Name("MerlinToast"),
                        object: "Emby 取流：\(r.diag)")
                }
                initialResolved = true
                // 取流成功才报 started（旧版取流前就报，404 退页再报 0 位置 stopped）
                reportStartedIfNeeded(ep: curEp)
            } catch {
                resolveError = error.localizedDescription
                resolveErrorEp = curEp
            }
        }
        .task(id: danmakuKey) {
            // 自带弹幕只认首集那份：切集 resolveEpisodeURL 不回弹幕，旧 URL 是上一集的，
            // 切集后 provided 置 nil 走自动匹配（旧版切集串弹幕/恒 0 条）
            danmaku.prepare(title: showName,
                            episodeIndex: danmakuEpisode - 1,
                            isLive: isLive,
                            providedURL: curEp == startEpisode ? danmakuURL : nil,
                            identity: "\(progressKey)|\(curEp)",
                            season: danmakuSeason)
        }
        // 直播 FLV 首帧看门狗（半糖连接中）：按 URL+内核+重试代次
        // 起表，换内核/重取自动重起；首帧实锤后到期自检放行。
        .task(id: liveFLV && !explicitManualSelection && resolveError == nil
              ? "\(activeURL)|\(actualKernel)|\(liveRetryGeneration)"
              : "liveflv-off|\(liveRetryGeneration)") {
            guard liveFLV, !explicitManualSelection, resolveError == nil,
                  liveFrameURL != activeURL else { return }
            let kernelAtStart = actualKernel
            let urlAtStart = activeURL
            try? await Task.sleep(nanoseconds: UInt64(
                LiveFLVRoute.firstFrameTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            liveFLVFirstFrameTimeout(kernelAtStart: kernelAtStart,
                                     urlAtStart: urlAtStart)
        }
        // 身份预探不看自动路由资格：手动粘性/默认 FS·AV·重封装起始时
        // 旧版不预探，流内杜比/HDR 身份永远未知，粘性与自动回退把杜比
        // 送进 FS、HDR 留在 Aether 过亮（监工 FAIL）。本集显性手动时
        // 预探只记身份供失败回退，不覆盖手动选择（路由层守卫）
        .task(id: activeURL + "|probe|\(probeGeneration)") {
            guard !isLive, let url = validURL else { return }
            // 按进入时的原始串记账：activeURL 与 url.absoluteString 编码形态可能不同，
            // 旧版拿两者互比会把结果丢掉、probePending 永不解除
            let target = activeURL
            let gen = probeGeneration
            let hdrs = activeHeaders
            var r = await StreamProbe.probe(url: url, headers: hdrs, isLive: isLive)
            // 预探超时 inconclusive 隔 2 秒重探命中后台缓存补
            // 路由（同 App 路）；已播过 2 秒不中途换内核
            var probeRetries = 0
            while r.inconclusive, probeRetries < 2, !(aetherTime > 2) {
                probeRetries += 1
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard activeURL == target, gen == probeGeneration else { return }
                r = await StreamProbe.probe(url: url, headers: hdrs, isLive: isLive)
            }
            // 跳过探测（probeDoneURL 已置）后预探回来仍记身份，只是不再
            // 挡起播；代次/URL/headers 变了才丢弃
            guard activeURL == target,
                  gen == probeGeneration, activeHeaders == hdrs else { return }
            if let size = r.videoSize {
                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
            }
            // HLS master 真档位喂清晰度面板：已有 resolve 档位不覆盖；
            // 切档后 currentURL 变 media 清单、预探无档位，resolved 保留不丢
            if r.variantLabels.count > 1, activeVariantLabels.count <= 1 {
                applyResolvedVariants(labels: r.variantLabels, urls: r.variantURLs,
                                      url: target, selectedIndex: r.currentVariantIndex)
            }
            NSLog("[HDR] probe basis=%@ conclusive=%@ hdr=%@ dolby=%@ nameHDR=%@",
                  r.hdrBasis, r.hdrConclusive ? "yes" : "no",
                  r.isHDR10 ? "yes" : "no", r.isDolbyVision ? "yes" : "no",
                  QualityBucket.isHDR10Name(formatName) ? "yes" : "no")
            if r.hdrConclusive, !r.isHDR10, !r.isDolbyVision,
               embyHDRURL != target, embyDolbyURL != target {
                hdrNameRefutedURL = target
            }
            if r.isDolbyVision {
                probeDolbyURL = target
                probeHDRURL = nil
                autoFSURL = nil
            } else {
                // HDR 身份无条件记账（怪流 useRemux 也不丢）：设置原样
                // 时旧版不记，FS 失败 wasHDR=false 降重封装而非 Aether；
                // 路由才看设置与显性手动
                if r.isHDR10 { probeHDRURL = target }
                // 怪流搭车与 HDR 路由独立判定（旧 else-if 吞怪流：
                // HDR+怪流在设置原样时 autoFS 不置，怪容器
                // 留 Aether 黑屏）。转 SDR 走 hdrRoutedFS 已覆盖，
                // autoFS 只补怪流形态救场（原样时 FS 直出不转色）
                if r.useRemux, autoRouteEligible {
                    autoFSURL = target
                } else if r.isHDR10, QualityBucket.hdrRouteFSEnabled,
                          !explicitManualSelection {
                    autoFSURL = target
                }
            }
            // HLS 直播清单实锤（无 ENDLIST）：翻直播形态，四分支集表/
            // 下一集/进度/方向同帧按 isLive 守卫，不靠标题集数猜。
            // 例外：basis=no-endlist 且有点播实锤（集号集表/已知
            // 时长，红果点播清单不下发 ENDLIST）不翻直播；
            // PLAYLIST-TYPE:EVENT 是站方明示直播形态，不抑制。
            if r.isLiveHLS == true {
                if r.liveBasis == "no-endlist" && hasVODEvidence {
                    NSLog("[Live] direct no-endlist suppressed by VOD evidence eps=%d",
                          episodeTitles.count)
                } else {
                    detectedLiveURL = target
                    NSLog("[Live] direct detected basis=%@", r.liveBasis)
                }
            }
            probeDoneURL = target
        }
    }

    // run347 停线拆分：body 391 行整链 type-check 超时风险（run340 同类），
    // 以下分支为原 body 内联代码纯搬移，逻辑零改动，各层单独 type-check。
    @ViewBuilder private func resolveErrorOverlay(_ errorText: String) -> some View {
                // 取流全失败诊断常驻上屏可截图，不自动兜底同形态直链再 404 一遍
                // （旧版诊断显 1.2 秒后兜底 streamURL 同形态，定点信息一闪而过）
                VStack(spacing: 16) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("取流失败").font(.headline).foregroundStyle(.white)
                    ScrollView {
                        Text(errorText).font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.85))
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 260)
                    .padding(.horizontal, 32)
                    HStack(spacing: 12) {
                        Button("重试取流") { retryResolve() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                        if !initialResolved {
                            // 明示兜底：用户主动选才试同形态直链，不静默自动兜底
                            Button("兜底直链试播") {
                                resolveError = nil
                                initialResolved = true
                                // R1：兜底试播也报 started，否则 progress/stopped
                                // 全被 embyStartedEp guard 挡，服务端续播永不更新
                                reportStartedIfNeeded(ep: curEp)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                        }
                        Button("返回") { closeDirect() }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                    }
                }
    }

    @ViewBuilder private var invalidURLOverlay: some View {
                // 无效 URL 错误态：有退出路，不黑屏困死（导航栏已隐藏）
                VStack(spacing: 16) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("播放地址无效").font(.headline).foregroundStyle(.white)
                    Text(activeURL).font(.caption).foregroundStyle(.white.opacity(0.6))
                        .lineLimit(3).multilineTextAlignment(.center).padding(.horizontal, 32)
                    Button("返回") { closeDirect() }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                }
    }

    @ViewBuilder private func kernelBranch(url: URL) -> some View {
        if probePending {
                    PlayerLoadingView(title: activeTitle, stage: "探测流形态…",
                                      poster: historyPoster, timeout: 8,
                                      onCancel: { closeDirect() },
                                      onRetry: { probeGeneration += 1 },
                                      extraActionLabel: "跳过探测直接播",
                                      onExtraAction: { probeDoneURL = activeURL })
        } else if useRemux {
            remuxBranch(url: url)
        } else if useFS {
            fsBranch(url: url)
        } else if dolbyRoutedAether || liveRemuxBlocked || (kernel ?? effectiveStartKernel) == "aether" || (kernel ?? effectiveStartKernel) == "auto" {
            aetherBranch(url: url)
        } else {
            nativeBranch(url: url)
        }
    }

    @ViewBuilder private func remuxBranch(url: URL) -> some View {
                    RemuxPlayerView(url: url, headers: activeHeaders, title: activeTitle,
                                    // 宿主已知总时长固定进度分母（Emby runtime
                                    // 优先、直链探得次之），不随产出一段段涨
                                    knownTotalDuration: serverDurationSeconds[curEp]
                                        ?? (directDurationURL == activeURL
                                            ? (directDuration ?? 0) : 0),
                                    danmakuInfoText: danmakuInfoText,
                                    onOpenDanmakuPanel: { showDanmakuPanel = true },
                                    danmakuLayer: danmakuLayer,
                                    onTime: { handlePlayerTime($0) }, onPlayingChange: { handlePlayingChange($0) },
                                    onRateChange: { playbackRate = $0 },
                                    autoRouted: fsFailedURL == activeURL, isLive: isLive,
                                    onClose: { closeDirect() },
                                    onKernelChange: { k in
                                        StallMemory.clear(line: stallLine, ifBadKernel: k)
                                        if k == "fsplayer" { fsFailedURL = nil }
                                        if k == "remux" { remuxFailedURL = nil }
                                        manualKernelChosen(k)
                                    },
                                    onFallback: {
                                        // 不认位置守卫（同 AV 罢工修）：防环靠 remuxFailedURL
                                        remuxFailedURL = activeURL
                                        StallMemory.record(line: stallLine, badKernel: "remux")
                                        KernelStickiness.recordBad(line: stickinessLine, kernel: "remux")
                                        manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                                        manualKernelScope = nil
                                        // HDR10 身份重封装失败进 FS 转 SDR（FS 未失败时）；
                                        // 杜比回 Aether；其余自动链 FS 已失败过落 AV 防互踢
                                        kernel = hdrRoutedFS ? "fsplayer"
                                            : (fsFailedURL == activeURL && !isDolbyContent && !isHDR10Content
                                               ? "avplayer" : "aether")
                                    },
                                    // P1-播13 签名过期 403/410：有取流回调才
                                    // 重新取链，无回调走错误页明示过期
                                    onExpiredLink: (resolveEpisodeURL != nil
                                        || (resolveInitialURL != nil && curEp == startEpisode))
                                        ? { reResolveCurrentLink() } : nil,
                                    progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)",
                                    episodeNames: branchEpisodeTitles, currentEpisode: curEp,
                                    onSelectEpisode: branchEpisodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                    variantLabels: activeVariantLabels,
                                    currentVariant: variantIndex ?? startVariant,
                                    onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                                        resetKernelForContentSwitch()
                                        variantIndex = idx
                                        directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                                        goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                                        probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                                        if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                                    } : nil,
                                    onNext: branchOnNext,
                                    skipOutro: isLive ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName)))
                        .id(activeURL + "|remux|\(curEp)")
                        .ignoresSafeArea()
    }

    @ViewBuilder private func fsBranch(url: URL) -> some View {
                    makeFSPlayerTrialView(
                        url: url, headers: activeHeaders,
                        onClose: { closeDirect() },
                        onFullscreen: { OrientationResolver.toggleFullscreen() },
                        title: activeTitle, episodeNames: branchEpisodeTitles, currentEpisode: curEp,
                        onSelectEpisode: branchEpisodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                        variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant,
                        onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                            resetKernelForContentSwitch()
                            variantIndex = idx
                            directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                            goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                            probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                            if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                        } : nil,
                        onNext: branchOnNext,
                        isLive: isLive, currentKernel: "fsplayer",
                        danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                        onToggleDanmaku: { danmaku.isOn = $0 },
                        onOpenDanmakuPanel: { showDanmakuPanel = true },
                        danmakuLayer: danmakuLayer,
                        externalSubtitles: externalSubtitles.map {
                            FSExternalSubtitle(url: $0.url, label: $0.label, headers: $0.headers)
                        },
                        onKernel: { k in
                            StallMemory.clear(line: stallLine, ifBadKernel: k)
                            if k == "fsplayer" { fsFailedURL = nil }
                            if k == "remux" { remuxFailedURL = nil }
                            manualKernelChosen(k)
                        },
                        onTime: { handlePlayerTime($0) },
                        onPlayingChange: { handlePlayingChange($0) },
                        onRateChange: { playbackRate = $0 },
                        onVideoSize: { size in
                            if size.width > 0 { liveFrameURL = activeURL }
                            OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
                        },
                        startAt: aetherStartAt,
                        onMarkIntro: { [show = showName] t in
                            UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                        },
                        onMarkOutro: { [show = showName] remain in
                            UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                        },
                        onResetSkip: { [show = showName] in
                            UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                            UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                        },
                        skipOutro: isLive ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName)),
                        onFailure: fsFailedURL == activeURL ? nil : { reason in
                            // 不认位置守卫（同 AV 罢工修）：防环靠 fsFailedURL
                            // 先捕获身份再写失败位（写完 hdrRoutedFS 恒 false）；
                            // FS 内检出杜比（reason 前缀）补记身份，落 AV 杜比路
                            if reason.hasPrefix("dolby-vision-in-fs") {
                                probeDolbyURL = activeURL
                                probeHDRURL = nil
                            }
                            let wasHDR = isHDR10Content
                            let wasDolby = isDolbyContent
                            // 直播 FLV：FS 失败只去 Aether，Aether 也
                            // 失败过落错误页（dest=nil），不落 AV/重封装
                            let dest: String? = liveFLV && !explicitManualSelection
                                ? LiveFLVRoute.afterFailure(
                                    from: "fsplayer", isLive: isLive, url: activeURL,
                                    fsFailed: true,
                                    aetherFailed: aetherFailedURL == activeURL)
                                : (wasDolby ? "avplayer"
                                   : ((wasHDR || remuxFailedURL == activeURL
                                       || liveRemuxBlocked)
                                      ? "aether" : "remux"))
                            fsFailedURL = activeURL
                            StallMemory.record(line: stallLine, badKernel: "fsplayer")
                            KernelStickiness.recordBad(line: stickinessLine, kernel: "fsplayer")
                            manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                            manualKernelScope = nil
                            NSLog("[HDR] FS fail ep=%d hdr=%@ dolby=%@ reason=%@ -> %@",
                                  curEp, wasHDR ? "yes" : "no",
                                  wasDolby ? "yes" : "no", reason, dest ?? "error-page")
                            if let dest { kernel = dest } else {
                                resolveError = "直播连接失败，FSPlayer 与 Aether 均无首帧，房间可能已下线或网络不通"
                                resolveErrorEp = curEp
                            }
                        },
                        progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)",
                        allowDolbyVision: explicitManualSelection)
                        .id(activeURL + "|fsplayer|\(curEp)|\(liveRetryGeneration)")
                        .onAppear { NativePiPSession.shared.takeover(except: nil) }
                        .ignoresSafeArea()
    }

    @ViewBuilder private func aetherBranch(url: URL) -> some View {
                    makeAetherTrialView(
                        url: url, headers: activeHeaders,
                        onClose: { closeDirect() },
                        onFullscreen: { OrientationResolver.toggleFullscreen() },
                        title: activeTitle, episodeNames: branchEpisodeTitles, currentEpisode: curEp,
                        onSelectEpisode: branchEpisodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                        variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant,
                        onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                            resetKernelForContentSwitch()
                            variantIndex = idx
                            directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                            goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                            probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                            if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                        } : nil,
                        onNext: branchOnNext,
                        isLive: isLive, currentKernel: dolbyRoutedAether ? "aether" : (kernel ?? effectiveStartKernel),
                        danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                        onToggleDanmaku: { danmaku.isOn = $0 },
                        onOpenDanmakuPanel: { showDanmakuPanel = true },
                        danmakuLayer: danmakuLayer,
                        externalSubtitles: externalSubtitles,
                        onKernel: { k in
                            if k == "remux" || k == "fsplayer" {
                                StallMemory.record(line: stallLine, badKernel: "aether")
                                if k == "fsplayer" { fsFailedURL = nil }
                                if k == "remux" { remuxFailedURL = nil }
                            } else { StallMemory.clear(line: stallLine, ifBadKernel: k) }
                            manualKernelChosen(k)
                        },
                        onAutoFailure: {
                            // 不认位置守卫（2026-12-22 罢工同族）：续播位/
                            // 已播几秒后失败旧版恒挡自动换内核停黑屏；
                            // 防环靠各 FailedURL 一轮账
                            aetherFailedURL = activeURL
                            // Aether 黑屏/失败自动切 FS；FS 已失败过的 URL 改降重封装防环，
                            // 重封装也失败过则落 AV，不回已失败内核互踢
                            StallMemory.record(line: stallLine, badKernel: "aether")
                            KernelStickiness.recordBad(line: stickinessLine, kernel: "aether")
                            manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                            manualKernelScope = nil
                            // 杜比自动回退不进FS（监工FAIL）：Aether失败落AV杜比路；
                            // HDR 设置原样同样不进 FS（旧版回退不查设置，
                            // 原样集被送 FS），落 AV 原样路；转 SDR 才进 FS
                            // 直播 FLV：Aether 失败只去 FS，FS 也失败
                            // 过落错误页，绝不落 AV（旧链落 AV 又被
                            // liveRemuxBlocked 挡回 Aether 不重挂，
                            // fellBack 已置连接中无限，半糖录屏）
                            if liveFLV && !explicitManualSelection {
                                if let dest = LiveFLVRoute.afterFailure(
                                    from: "aether", isLive: isLive, url: activeURL,
                                    fsFailed: fsFailedURL == activeURL,
                                    aetherFailed: true) {
                                    kernel = dest
                                } else {
                                    resolveError = "直播连接失败，FSPlayer 与 Aether 均无首帧，房间可能已下线或网络不通"
                                    resolveErrorEp = curEp
                                }
                            } else {
                                kernel = isDolbyContent ? "avplayer"
                                    : (isHDR10Content && !QualityBucket.hdrRouteFSEnabled
                                       ? "avplayer"
                                       : (fsFailedURL != activeURL ? "fsplayer"
                                          : (isHDR10Content ? "avplayer"
                                             : (remuxFailedURL != activeURL && !liveRemuxBlocked ? "remux" : "avplayer"))))
                            }
                        },
                        autoBlackScreenSwitch: autoRouteEligible && !isDolbyContent && fsFailedURL != activeURL,
                        onRateChange: { playbackRate = $0 },
                        onTime: { handlePlayerTime($0) }, onPlayingChange: { handlePlayingChange($0) }, onVideoSize: { size in
                            if size.width > 0 { liveFrameURL = activeURL }
                            OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
                        }, startAt: aetherStartAt,
                        onMarkIntro: { [show = showName] t in
                            UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                        }, onMarkOutro: { [show = showName] remain in
                            UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                        }, onResetSkip: { [show = showName] in
                            UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                            UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                        }, skipOutro: isLive ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName)),
                        progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)")
                        .id(activeURL + "|aether|" + (kernel ?? effectiveStartKernel) + "|\(curEp)|\(liveRetryGeneration)")
                        // Aether 页接管：停旧 Native 小窗，防跨内核双播
                        .onAppear { NativePiPSession.shared.takeover(except: nil) }
                        .ignoresSafeArea()
    }

    @ViewBuilder private func nativeBranch(url: URL) -> some View {
                MerlinPlayerView(url: url, headers: activeHeaders,
                                 title: activeTitle,
                                 danmakuInfoText: danmakuInfoText,
                                 onOpenDanmakuPanel: { showDanmakuPanel = true },
                                 danmakuLayer: danmakuLayer,
                                 onTime: { handlePlayerTime($0) }, onPlayingChange: { handlePlayingChange($0) },
                                 onRateChange: { playbackRate = $0 },
                                 kernel: Binding(get: { kernel ?? effectiveStartKernel }, set: { k in
                                     StallMemory.clear(line: stallLine, ifBadKernel: k)
                                     if k == "fsplayer" { fsFailedURL = nil }
                                     if k == "remux" { remuxFailedURL = nil }
                                     manualKernelChosen(k)
                                 }),
                                 progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)",
                                 onPlaybackFailure: {
                                     // AV 失败自动换 AE/FS 不罢工（2026-12-22
                                     // 真机）：不认 aetherTime<=2 位置守卫——
                                     // 续播位>2/播几秒后失败旧版恒挡停错误
                                     // 页。防环靠 nativeFallbackURL 一次+
                                     // KernelFallbackRoute 只试未失败内核
                                     guard nativeFallbackURL != activeURL else { return }
                                     nativeFallbackURL = activeURL
                                     StallMemory.record(line: stallLine, badKernel: "avplayer")
                                     KernelStickiness.recordBad(line: stickinessLine, kernel: "avplayer")
                                        manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                                        manualKernelScope = nil
                                     if let dest = KernelFallbackRoute.afterAVFailure(
                                         isLive: isLive,
                                         hasSeparateAudio: false,
                                         hdrRoutedFS: hdrRoutedFS,
                                         aetherFailed: aetherFailedURL == activeURL,
                                         fsFailed: fsFailedURL == activeURL,
                                         remuxFailed: remuxFailedURL == activeURL) {
                                         NSLog("[Kernel] avplayer failure -> %@ pos=%.1f", dest, aetherTime)
                                         kernel = dest
                                     }
                                 },
                                 episodeNames: branchEpisodeTitles,
                                 currentEpisode: curEp,
                                 onSelectEpisode: branchEpisodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                 variantLabels: activeVariantLabels,
                                 currentVariant: variantIndex ?? startVariant,
                                 onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                                     resetKernelForContentSwitch()
                                     variantIndex = idx
                                     directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                                     goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                                     probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                                     if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                                 } : nil,
                                 onNext: branchOnNext,
                                 isLive: isLive,
                                 // 直连页无分离音轨，AV 失败手动出口与自动降档同路：切 Aether
                                 fallbackLabel: "切 Aether 播放",
                                 onErrorFallback: {
                                     StallMemory.clear(line: stallLine, ifBadKernel: "aether")
                                     manualKernelSelected = true
                                     manualKernelScope = activeURL
                                     KernelStickiness.recordGood(line: stickinessLine, kernel: "aether", manual: true)
                                     kernel = "aether"
                                 },
                                 onCloseHost: { closeDirect() }, resumeAt: aetherTime,
                                 skipOutro: isLive ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName)))
                    .id(activeURL + (kernel ?? effectiveStartKernel) + "|\(curEp)")
                    .ignoresSafeArea()
    }
    // Emby 回写：开始/周期(10s)/暂停变化/切集与退页停止（P1-4）
    func embyReport(_ event: EmbyClient.PlaybackEvent, ep: Int? = nil,
                    position: Double? = nil, paused: Bool? = nil) {
        let targetEp = ep ?? curEp
        // progress/stopped 只认已成功取流报过 started 的集；位置 0 的
        // stopped 不报（防服务端清续播）
        if event != .started {
            guard embyStartedEp == targetEp else { return }
            if event == .stopped, (position ?? aetherTime) <= 0 { return }
        }
        guard let embyServer, let itemId = embyItemId?(targetEp) else { return }
        EmbyClient(server: embyServer).reportPlayback(
            itemId: itemId, positionSeconds: position ?? aetherTime,
            isPaused: paused ?? !danmakuPlaying, event: event,
            playSessionId: embyPlaySessionId, mediaSourceId: embyMediaSourceId,
            playMethod: embyPlayMethod ?? "DirectStream")
        lastEmbyReport = Date()
    }
    func reportStartedIfNeeded(ep: Int) {
        guard embyServer != nil, embyStartedEp != ep else { return }
        embyStartedEp = ep
        embyReport(.started, ep: ep, position: aetherStartAt, paused: false)
    }
    func retryResolve() {
        let ep = resolveErrorEp ?? curEp
        expiredRefetchCount = 0; expiredRefetchEp = nil
        // 手动重试=新一轮：清双内核失败账+首帧账并强制重挂，
        // 旧版失败账残留重试仍落错误页/同址不重挂连接中
        fsFailedURL = nil; aetherFailedURL = nil; nativeFallbackURL = nil
        liveFrameURL = nil; liveRetryGeneration += 1
        if liveFLV { kernel = nil }
        resolveError = nil
        resolveErrorEp = nil
        if !initialResolved, ep == startEpisode {
            initialRetryGeneration += 1
        } else if ep == curEp, resolveEpisodeURL != nil {
            selectEpisode(ep)
        } else {
            reResolveCurrentLink()
        }
    }
    // 四内核 onTime 共用：弹幕时钟+本机进度+Emby 周期回写一处收口（P1-5 一致性小刀）
    func handlePlayerTime(_ t: Double) {
        if t > 0 { liveFrameURL = activeURL }  // 位置真推进=首帧实锤（直播看门狗）
        if resolvingEpisode { return }  // 切集取流中旧集回调不写新集时钟/进度
        guard abs(t - aetherTime) >= 1 else { return }
        aetherTime = t
        // 成功起播 2 秒门槛（与 App 路同口径）：位置真推进 ≥2 秒且墙钟
        // ≥1.5 秒才记粘性；旧版 playing 一变 true 立即记，起播即失败的
        // 内核也被钉成偏好、seek 跳跃也算成功
        if danmakuPlaying, !isLive, !stickinessSuppressed {
            let k = actualKernel
            let key = activeURL + "|" + k + "|\(curEp)"
            let now = Date()
            if let lt = lastGoodSampleTime, let lw = lastGoodSampleWall {
                let wall = now.timeIntervalSince(lw)
                if t < lt || t - lt > max(3, wall * 3.5 + 1) {
                    goodBaselineKey = nil; recordedGoodKey = nil
                }
            }
            lastGoodSampleTime = t; lastGoodSampleWall = now
            if goodBaselineKey != key {
                goodBaselineKey = key
                goodBaselineTime = t
                goodBaselineWall = Date()
            } else if recordedGoodKey != key, t - goodBaselineTime >= 2,
                      (goodBaselineWall.map { Date().timeIntervalSince($0) >= 1.5 } ?? false) {
                recordedGoodKey = key
                // 身份路由（HDR→FS/杜比→Aether）成功不记跨集粘性：
                // 旧版 HDR 集 FS 成功钉粘性，下一 SDR 集被带进 FS、
                // 杜比集 Aether 成功钉粘性压后续集（身份虽压粘性，
                // SDR 集无身份纠正）。本集显性手动成功仍记手动粘性
                if explicitManualSelection || !(hdrRoutedFS || dolbyRoutedAether) {
                    KernelStickiness.recordGood(line: stickinessLine, kernel: k,
                                                manual: explicitManualSelection && kernel == k)
                }
                // 自动清粘性：同 App 路，成功实证清本内核卡顿坏记忆
                StallMemory.clear(line: stallLine, ifBadKernel: k)
            }
        }
        if !isLive {
            let key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"
            // 播完清进度（旧版 FS/Aether 播完仍挂继续观看、续播点在片尾）：
            // 时长认服务端 RunTimeTicks 或 HLS 探测，距尾 ≤10 秒清
            let knownDuration = serverDurationSeconds[curEp] ?? directDuration ?? 0
            if knownDuration > 60, t >= knownDuration - 10 {
                ProgressStore.remove(key: key)
            } else if t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                ProgressStore.save(key: key, seconds: Int(t))
            }
        }
        maybePreloadDirect(time: t)
        if embyServer != nil && Date().timeIntervalSince(lastEmbyReport) >= 10 {
            embyReport(.progress, position: t, paused: false)
        }
    }
    func handlePlayingChange(_ playing: Bool) {
        if playing {
            OrientationResolver.reassertOnFirstFrame()
            firstFrameURL = activeURL
        }
        danmakuPlaying = playing
        if !playing { lastGoodSampleTime = nil; lastGoodSampleWall = nil }
        // 成功记粘性改走 handlePlayerTime 的 2 秒推进门槛，不在此立即记
        embyReport(.progress, paused: !playing)
    }
    // 与进度保存同 key：progressKey|集序，继续观看「看到 mm:ss」才查得到
    func recordHistory(ep: Int) {
        guard let historyId, !progressKey.isEmpty else { return }
        HistoryStore.shared.record(id: historyId, title: historyTitle ?? title,
                                   poster: historyPoster, progressKey: "\(progressKey)|\(ep)",
                                   moduleId: historyModuleId, itemId: historyItemId, itemRef: historyItemRef)
    }
}

// MARK: - 网页嗅探
final class WebSniffer: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<String?, Never>?
    private var timer: Timer?

    func sniff(url: URL, headers: [String: String]) async -> String? {
        await withCheckedContinuation { cont in
            continuation = cont
            DispatchQueue.main.async { [weak self] in
                guard let self else { cont.resume(returning: nil); return }
                let config = WKWebViewConfiguration()
                let script = WKUserScript(source: """
                (function(){
                  window.__found = [];
                  function push(u){ try{
                    if(!u) return;
                    u = new URL(String(u), location.href).href;
                    if(!/\\.(m3u8|mp4|flv|mpd)(\\?|$)/i.test(u)) return;
                    if(window.__found.some(function(f){return f.u===u;})) return;
                    window.__found.push({u:u, t:Date.now()});
                  }catch(e){} }
                  var of = window.fetch;
                  window.fetch = function(){ try{ push(arguments[0] && arguments[0].url || arguments[0]); }catch(e){} return of.apply(this, arguments); };
                  var oo = XMLHttpRequest.prototype.open;
                  XMLHttpRequest.prototype.open = function(m, u){ push(u); return oo.apply(this, arguments); };
                  setInterval(function(){
                    document.querySelectorAll('video,source').forEach(function(v){ push(v.src || v.currentSrc); });
                    try{ performance.getEntriesByType('resource').forEach(function(r){ push(r.name); }); }catch(e){}
                  }, 500);
                })();
                """, injectionTime: .atDocumentStart, forMainFrameOnly: false)
                config.userContentController.addUserScript(script)
                let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
                wv.navigationDelegate = self
                self.webView = wv
                var req = URLRequest(url: url)
                headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                wv.load(req)
                var ticks = 0
                self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
                    guard let self else { t.invalidate(); return }
                    ticks += 1
                    // m3u8 优先：先有非 m3u8 时多等约 1 秒看有没有 m3u8
                    let js = """
                    (function(){
                      var f = window.__found || [];
                      if (!f.length) return '';
                      var m = f.filter(function(x){ return /\\.m3u8(\\?|$)/i.test(x.u); });
                      if (m.length) return m[0].u;
                      if (Date.now() - f[0].t > 1000) return f[0].u;
                      return '';
                    })()
                    """
                    self.webView?.evaluateJavaScript(js) { value, _ in
                        if let s = value as? String, !s.isEmpty {
                            self.finish(s)
                        } else if ticks >= 25 {
                            self.finish(nil)
                        }
                    }
                }
            }
        }
    }

    private func finish(_ result: String?) {
        timer?.invalidate(); timer = nil
        webView?.stopLoading(); webView = nil
        continuation?.resume(returning: result)
        continuation = nil
    }
}


extension DirectPlayerPage {
    // P1-播13 过期链重新取流：同集现铸新 URL，不切集不清弹幕时钟；
    // 取不到保持旧链，Remux 侧同 URL 只触发一次后走错误页明示。
    func reResolveCurrentLink() {
        let ep = curEp
        if expiredRefetchEp != ep { expiredRefetchEp = ep; expiredRefetchCount = 0 }
        guard LiveClassifier.expiredRefetchAllowed(count: expiredRefetchCount) else {
            resolveError = "直播源拒绝访问，房间可能已下线"
            resolveErrorEp = ep
            return
        }
        expiredRefetchCount += 1
        resolveGeneration += 1
        let gen = resolveGeneration
        if let resolveEpisodeURL {
            Task { @MainActor in
                do {
                    if let r = try await resolveEpisodeURL(ep), curEp == ep, gen == resolveGeneration {
                        probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                        applyEmbyHDRFlags(url: r.url, dolby: r.isDolbyVision, hdr: r.isHDR10)
                        // 重取同址（半糖 sid 固定拼址恒同 URL）也要
                        // 清失败账+强制重挂，旧版同址不重挂仍卡连接中
                        fsFailedURL = nil; aetherFailedURL = nil; nativeFallbackURL = nil
                        liveFrameURL = nil; liveRetryGeneration += 1
                        currentURL = r.url
                        if manualKernelSelected { manualKernelScope = r.url }
                        embyPlaySessionId = r.playSessionId
                        embyMediaSourceId = r.mediaSourceId
                        embyPlayMethod = r.playMethod ?? embyPlayMethod
                        if let h = r.headers { resolvedHeaders = h }
                        applyResolvedVariants(labels: r.variantLabels, urls: r.variantURLs, url: r.url)
                    }
                } catch {
                    // 重取链失败诊断上屏（旧版静默保持过期链）
                    guard curEp == ep, gen == resolveGeneration else { return }
                    resolveError = error.localizedDescription
                    resolveErrorEp = ep
                }
            }
        } else if let resolveInitialURL, ep == startEpisode {
            Task { @MainActor in
                do {
                    let r = try await resolveInitialURL()
                    guard curEp == ep, gen == resolveGeneration else { return }
                    probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                    applyEmbyHDRFlags(url: r.url, dolby: r.isDolbyVision, hdr: r.isHDR10)
                    fsFailedURL = nil; aetherFailedURL = nil; nativeFallbackURL = nil
                    liveFrameURL = nil; liveRetryGeneration += 1
                    currentURL = r.url
                    if manualKernelSelected { manualKernelScope = r.url }
                    embyPlaySessionId = r.playSessionId
                    embyMediaSourceId = r.mediaSourceId
                        embyPlayMethod = r.playMethod ?? embyPlayMethod
                    if let h = r.headers { resolvedHeaders = h }
                } catch {
                    guard curEp == ep, gen == resolveGeneration else { return }
                    resolveError = error.localizedDescription
                    resolveErrorEp = ep
                }
            }
        }
    }

    // 预加载门：开关默认开、低电量/严重发热不预载、直播/无下一集不预载
    func maybePreloadDirect(time t: Double) {
        let enabled = UserDefaults.standard.object(forKey: SettingsKey.nextEpisodePreload) as? Bool ?? true
        let info = ProcessInfo.processInfo
        let powerBlocked = info.isLowPowerModeEnabled
            || info.thermalState == .serious || info.thermalState == .critical
            || PreloadNetworkGate.blocksPreload
        guard enabled, !powerBlocked, !isLive, danmakuPlaying,
              curEp + 1 < episodeTitles.count else { return }
        if directDuration == nil {
            // 服务端时长优先：Emby 非 HLS 直链探不到 EXTINF，旧版永不预载
            if let serverDur = serverDurationSeconds[curEp], serverDur > 60 {
                directDuration = serverDur
            } else {
                startDirectDurationProbe()
                return
            }
        }
        guard let duration = directDuration, duration > 60 else { return }
        let outroMark = Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName))
        let outroTrigger = outroMark > 0 && outroMark < duration - 30
            ? duration - outroMark - 60 : Double.greatestFiniteMagnitude
        guard duration - t <= 180 || t / duration >= 0.9 || t >= outroTrigger else { return }
        let next = curEp + 1
        if preloadedEp == next, preloadedURL != nil,
           let at = preloadedAt, Date().timeIntervalSince(at) <= 300 { return }
        if preloadTask != nil, preloadAttemptEp == next { return }
        if preloadAttemptEp == next, let at = preloadAttemptAt,
           Date().timeIntervalSince(at) < 240 { return }
        if preloadAttemptEp != next { preloadTask?.cancel() }
        preloadAttemptEp = next
        let attemptAt = Date()
        preloadAttemptAt = attemptAt
        let fromEp = curEp
        preloadTask = Task { @MainActor in
            defer {
                if preloadAttemptEp == next, preloadAttemptAt == attemptAt { preloadTask = nil }
            }
            var resolved: String? = nil
            var resolvedSession: String? = nil
            var resolvedMediaSource: String? = nil
            var resolvedHdrs: [String: String]? = nil
            var resolvedLabels: [String] = []
            var resolvedURLs: [String] = []
            var resolvedDolby = false
            var resolvedHDR = false
            if let resolveEpisodeURL {
                // 预载失败静默（不打断正片），切集时现取并诊断上屏
                if let r = try? await resolveEpisodeURL(next) {
                    resolved = r.url
                    resolvedSession = r.playSessionId
                    resolvedMediaSource = r.mediaSourceId
                    resolvedHdrs = r.headers
                    resolvedLabels = r.variantLabels
                    resolvedURLs = r.variantURLs
                    resolvedDolby = r.isDolbyVision
                    resolvedHDR = r.isHDR10
                }
            } else if episodeURLs.indices.contains(next), !episodeURLs[next].isEmpty {
                resolved = episodeURLs[next]
                // 已知直链只预探路由暖缓存，不下字节
                if let u = URL(string: episodeURLs[next]) {
                    _ = await StreamProbe.probe(url: u, headers: headers, isLive: false)
                }
            }
            guard !Task.isCancelled, curEp == fromEp,
                  preloadAttemptAt == attemptAt else { return }
            guard let resolved, !resolved.isEmpty else {
                // 预 resolve 失败不锁死本集：60 秒后可重试（旧 240 秒=放弃）
                NSLog("[Preload] direct ep=%d failed retryIn=60s", next)
                preloadAttemptAt = Date().addingTimeInterval(-180)
                return
            }
            NSLog("[Preload] direct ep=%d resolved in %.1fs via=%@", next,
                  Date().timeIntervalSince(attemptAt),
                  resolveEpisodeURL != nil ? "resolveEpisodeURL" : "knownURL")
            preloadedEp = next
            preloadedURL = resolved
            preloadedSession = resolvedSession
            preloadedMediaSource = resolvedMediaSource
            preloadedHeaders = resolvedHdrs
            preloadedVariantLabels = resolvedLabels
            preloadedVariantURLs = resolvedURLs
            preloadedDolby = resolvedDolby
            preloadedHDR = resolvedHDR
            preloadedAt = Date()
        }
    }
    func startDirectDurationProbe() {
        guard directDurationURL != activeURL,
              (directDurationFailedAt.map { Date().timeIntervalSince($0) >= 60 } ?? true),
              let url = validURL else { return }
        directDurationURL = activeURL
        let target = activeURL
        let hdrs = activeHeaders
        Task { @MainActor in
            var dur = await Self.fetchHLSDuration(url: url, headers: hdrs)
            if dur == nil {
                // 非 HLS 直链（网盘 MP4/MKV）无 EXTINF：AVAsset 探容器时长兜底，
                // 否则 directDuration 永 nil、预加载整链不触发（猫源 FAIL 死点）
                let asset = hdrs.isEmpty ? AVURLAsset(url: url)
                    : AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": hdrs])
                if let d = try? await asset.load(.duration) {
                    let sec = CMTimeGetSeconds(d)
                    if sec.isFinite, sec > 60 { dur = sec }
                }
            }
            guard activeURL == target else { return }
            if let dur {
                directDuration = dur
                directDurationFailedAt = nil
                NSLog("[Preload] direct duration=%.0fs ep=%d", dur, curEp)
            } else {
                directDurationURL = nil
                directDurationFailedAt = Date()
                NSLog("[Preload] direct duration probe failed ep=%d retryIn=60s", curEp)
            }
        }
    }
    static func fetchHLSDuration(url: URL, headers: [String: String]) async -> Double? {
        await StreamProbe.hlsDuration(url: url, headers: headers)
    }

    func selectEpisode(_ idx: Int) {
        guard episodeTitles.indices.contains(idx) else { return }
        // 预载命中（5 分钟内）直接用预 resolve 的链，不再现铸等待
        NSLog("[Preload] direct select ep=%d hit=%@", idx,
              preloadedEp == idx && preloadedURL != nil
                ? ((preloadedAt.map { Date().timeIntervalSince($0) <= 300 } ?? false)
                    ? "yes" : "expired") : "no")
        let cachedPreload: String? = (preloadedEp == idx
            && (preloadedAt.map { Date().timeIntervalSince($0) <= 300 } ?? false))
            ? preloadedURL : nil
        let cachedSession = cachedPreload != nil ? preloadedSession : nil
        let cachedMediaSource = cachedPreload != nil ? preloadedMediaSource : nil
        let cachedHeaders = cachedPreload != nil ? preloadedHeaders : nil
        let cachedLabels = cachedPreload != nil ? preloadedVariantLabels : []
        let cachedURLs = cachedPreload != nil ? preloadedVariantURLs : []
        let cachedDolby = cachedPreload != nil && preloadedDolby
        let cachedHDR = cachedPreload != nil && preloadedHDR
        preloadTask?.cancel(); preloadTask = nil
        preloadedEp = nil; preloadedURL = nil; preloadedAt = nil
        preloadedSession = nil; preloadedMediaSource = nil; preloadedHeaders = nil
        preloadedVariantLabels = []; preloadedVariantURLs = []
        resolvedVariantLabels = []; resolvedVariantURLs = []
        resolveError = nil; resolveErrorEp = nil
        expiredRefetchCount = 0; expiredRefetchEp = nil
        directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
        // 切集前给旧集报 stopped（此刻 aetherTime 还是旧集位置，归零后报 0 会清服务端续播）
        if idx != curEp { embyReport(.stopped, ep: curEp, paused: true) }
        resolveGeneration += 1
        let gen = resolveGeneration
        resetKernelForContentSwitch()
        goodBaselineKey = nil; recordedGoodKey = nil
        lastGoodSampleTime = nil; lastGoodSampleWall = nil
        probeDoneURL = nil; probeGeneration += 1; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
        embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
        epIndex = idx
        autoFSURL = nil
        aetherTime = 0   // 弹幕时钟随切集归零，旧集时刻不串新集窗口
        recordHistory(ep: idx)
        currentTitle = episodeTitles[idx]
        // 清晰度串台修复：旧集档位作废（标签/下标都不沿用），新集档位等 resolve 回填
        variantIndex = nil
        variantsStale = true
        // 切集清旧会话，取流成功再报新集 started；同集重试同样清，
        // 否则新 session 不报 started、旧 session 不报 stopped（R2）
        embyStartedEp = nil
        embyPlaySessionId = nil; embyMediaSourceId = nil
        if let cachedPreload, !cachedPreload.isEmpty {
            applyEmbyHDRFlags(url: cachedPreload, dolby: cachedDolby, hdr: cachedHDR)
            currentURL = cachedPreload
            embyPlaySessionId = cachedSession
            embyMediaSourceId = cachedMediaSource
            // 新集无头也要清旧集头：nil 保留旧值会拿旧集 headers 播新集链
            resolvedHeaders = cachedHeaders
            applyResolvedVariants(labels: cachedLabels, urls: cachedURLs, url: cachedPreload)
            reportStartedIfNeeded(ep: idx)
        } else if let resolveEpisodeURL {
            resolvingEpisode = true
            Task { @MainActor in
                defer { if gen == resolveGeneration { resolvingEpisode = false } }
                do {
                    if let r = try await resolveEpisodeURL(idx),
                       epIndex == idx, gen == resolveGeneration {
                        applyEmbyHDRFlags(url: r.url, dolby: r.isDolbyVision, hdr: r.isHDR10)
                        currentURL = r.url
                        if manualKernelSelected { manualKernelScope = r.url }
                        embyPlaySessionId = r.playSessionId
                        embyMediaSourceId = r.mediaSourceId
                        embyPlayMethod = r.playMethod ?? embyPlayMethod
                        resolvedHeaders = r.headers // nil 清旧集头，同预载命中路
                        applyResolvedVariants(labels: r.variantLabels, urls: r.variantURLs, url: r.url)
                        reportStartedIfNeeded(ep: idx)
                    } else if epIndex == idx, gen == resolveGeneration {
                        currentURL = nil // R2：失败不残留旧集 URL 冒充新集
                        resolveError = "取流无结果"
                        resolveErrorEp = idx
                    }
                } catch {
                    // 失败诊断常驻，不回退 episodeURLs 同形态 streamURL 再 404
                    guard epIndex == idx, gen == resolveGeneration else { return }
                    currentURL = nil // R2：同上，错误页后不留旧链
                    resolveError = error.localizedDescription
                    resolveErrorEp = idx
                }
            }
        } else if episodeURLs.indices.contains(idx), !episodeURLs[idx].isEmpty {
            currentURL = episodeURLs[idx]
            reportStartedIfNeeded(ep: idx)
        }
    }
}

// MARK: - 播放器（原生 AVPlayer：规矩流直开 / 重封装本地 HLS 呈现）
struct MerlinPlayerView: View {
    let url: URL
    var headers: [String: String] = [:]
    let title: String
    // 弹幕状态/面板在宿主 DanmakuController，本页只剩入口回调+信息快照+时钟上报
    var danmakuInfoText: String = "关"
    var onOpenDanmakuPanel: (() -> Void)? = nil
    // 弹幕层宿主注入：挂画面层之上、错误/提示/RexOverlay
    // (控制+等待)/面板/手势提示之下，层序见 playerContent
    var danmakuLayer: AnyView = AnyView(EmptyView())
    var onTime: ((Double) -> Void)? = nil
    var onPlayingChange: ((Bool) -> Void)? = nil
    var onRateChange: ((Double) -> Void)? = nil
    // 真实暂停态（timeControlStatus==paused 同步值），与 onPlayingChange
    // 区分：waiting 等数据时 onPlayingChange=false 但并未暂停。
    // Remux 看门狗靠它认手动暂停（P1-播2），waiting 不许抑制看门狗。
    var onPausedChange: ((Bool) -> Void)? = nil
    @Binding var kernel: String
    var progressKey: String = ""
    var onPlaybackFailure: (() -> Void)? = nil
    // Rex 面板数据（选集/清晰度/下一集），无数据时对应按钮不出现
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    // 自动连播门：onNext 是手动通道（底栏/更多），播完自动触发须过此门
    var autoNextEnabled = true
    var isLive = false
    // 重封装真实时长/产出完成态：EVENT 清单时长是产出量，不能拿它判播完/清进度
    var remuxState: (() -> (duration: Double, finished: Bool))? = nil
    // 显性提示（如分离音轨未合流无声），不许静默
    var notice: String? = nil
    // 错误页主出口文案+动作由宿主按实际回退路由下传，不许写死「切 Aether」：
    // 分离音轨切 Aether 会被强制重封装路由顶回（假出口），须切重封装合流；
    // 重封装内层失败须走宿主 onFallback（无声 AV/Aether），文案与动作必须一致。
    // fallbackLabel 传 nil 则只剩「关闭」出口；onErrorFallback 为 nil 时默认切 Aether
    var fallbackLabel: String? = "切 Aether 播放"
    var onErrorFallback: (() -> Void)? = nil
    // 宿主退出动画回调：有则关闭走宿主缩回淡出，无则本页 dismiss
    var onCloseHost: (() -> Void)? = nil
    // 重封装重建/干扰恢复时宿主下传的续播位置（>5 优先于进度记录，BUG-21）
    var resumeAt: Double = 0
    // 跳片尾标记（片尾前秒数）：宿主下传并按 continuousPlay 声明
    // 门控（声明 false 传 0），本页认参数不直读 UD（旧版直读绕过
    // 门控，AV/重封装在 continuousPlay=false 时仍自动跳片尾切集）
    var skipOutro: Double = 0
    @Environment(\.scenePhase) private var scenePhase
    @State private var skippedIntro = false
    @AppStorage("settings.autoSkip") private var autoSkip = true
    @AppStorage("settings.nextEpisodePreload") private var preloadNext = true
    @AppStorage("gesture.doubleTap") private var gestureDoubleTap = true
    @AppStorage("gesture.brightnessVolume") private var gestureBrightnessVolume = true
    @AppStorage("gesture.horizontalSeek") private var gestureHorizontalSeek = true
    @State private var skippedOutro = false
    @State private var autoNextFired = false
    @State private var sawMidPlayback = false
    @State private var stallSeconds = 0
    @State private var lastStallCheckTime = -1
    @State private var stallFired = false
    @StateObject private var coordinator = NativePlayerCoordinator()
    @State private var seekHint: String?
    @State private var dragStartTime: Int?
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    @State private var skipTask: Task<Void, Never>?
    @State private var manualOrientationOverride = false
    @State private var nativeExiting = false
    @State private var showControls = true
    @State private var videoRotation = 0
    @State private var hideTask: Task<Void, Never>?
    @State private var panel: String?
    @State private var episodeRange = -2  // 选集区间，-2 未初始化定位当前集
    @State private var speedOpen = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // 方向由宿主层（全屏 cover / 直连页外层）统一挂：本视图按集 .id
        // 重建，切集消失/出现不得触发方向退出转竖（退修：切集方向宿主层）
        playerContent
            .ignoresSafeArea()
            .opacity(nativeExiting ? 0 : 1)
            // 不要灵动岛波纹：清掉 Now Playing 信息，只留画中画小窗
            .task {
                while !Task.isCancelled {
                    if MPNowPlayingInfoCenter.default().nowPlayingInfo != nil {
                        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
    }

    private var playerContent: some View {
        ZStack {
            // 解析/加载整页黑底自带：旧版靠宿主垫黑，宿主白底时上半
            // 画面黑、下半白（直播解析半屏黑白）；本页不依赖宿主
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                NativePlayerLayerView(coordinator: coordinator)
                    .id(url.absoluteString)
                    .background(Color.black)
                    .clipped()
                    .frame(width: videoRotation % 180 == 0 ? geo.size.width : geo.size.height,
                           height: videoRotation % 180 == 0 ? geo.size.height : geo.size.width)
                    .rotationEffect(.degrees(Double(videoRotation)))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            // 手势只挂画面层（与 Aether 页同口径）：旧版挂整个 ZStack，
            // 双击/单击 exclusive 手势与控制层按钮抢点按，点了没反应。
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded {
                guard gestureDoubleTap else { return }
                if coordinator.isPaused { coordinator.play() } else { coordinator.pause() }
                scheduleHide()
            }.exclusively(before: TapGesture().onEnded {
                if panel != nil { closePanel(); return }
                if showControls { speedOpen = false }
                withAnimation(Theme.Motion.base) { showControls.toggle() }
                if showControls { scheduleHide() } else { hideTask?.cancel() }
            }))
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        // 进度条/底栏区域让行：外层横滑不在底部 150pt 内抢 seek（双 seek/底栏误 seek）
                        if value.startLocation.y > UIScreen.main.bounds.height - 150 { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if abs(dx) > abs(dy) {
                            if isLive || !gestureHorizontalSeek { return }
                            if dragStartTime == nil { dragStartTime = coordinator.currentTime }
                            let delta = Int(dx / 10)
                            // 提示落点与 seek 钳制同口径（已产出范围），不提示假落点
                            var target = max(0, (dragStartTime ?? 0) + delta)
                            let end = coordinator.seekableEnd
                            if end > 0 { target = min(target, max(0, Int(end) - 1)) }
                            seekHint = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")"
                        } else if !gestureBrightnessVolume {
                            return
                        } else if value.startLocation.x < UIScreen.main.bounds.width / 2 {
                            if dragStartTime == nil { dragStartBrightness = UIScreen.main.brightness; dragStartTime = -1 }
                            UIScreen.main.brightness = min(1, max(0, dragStartBrightness - dy / 300))
                            seekHint = "亮度 \(Int(UIScreen.main.brightness * 100))%"
                        } else {
                            if dragStartTime == nil { dragStartVolume = coordinator.volume; dragStartTime = -1 }
                            coordinator.volume = min(1, max(0, dragStartVolume - Float(dy) / 300))
                            seekHint = "音量 \(Int(coordinator.volume * 100))%"
                        }
                    }
                    .onEnded { value in
                        if value.startLocation.y > UIScreen.main.bounds.height - 150 {
                            dragStartTime = nil
                            return
                        }
                        if abs(value.translation.width) > abs(value.translation.height),
                           let start = dragStartTime, start >= 0 {
                            coordinator.seek(time: TimeInterval(max(0, start + Int(value.translation.width / 10))))
                        }
                        dragStartTime = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekHint = nil }
                    }
            )
            // 弹幕层序：画面 < 弹幕 < 错误/提示 < RexOverlay
            // (控制+等待) < 面板 < 手势提示；宿主锁钮更在其上
            danmakuLayer
            // 等待层只 RexOverlay 一份常驻（chromeVisible 控制顶/底栏）
            if let err = coordinator.errorText {
                // 错误页必须压过控制层：旧版在控制层下层，中央播放键/底栏 pill
                // 压住错误页按钮，点了没反应像 UI 全死。控制层同时隐藏（见下）。
                ZStack {
                    Color.black.opacity(0.55).ignoresSafeArea()
                VStack(spacing: 10) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("播放失败").font(.headline).foregroundStyle(.white)
                    Text(err).font(.footnote).foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                    HStack(spacing: 14) {
                        // 重试真重建（同 URL 强制重载+续原位置），不是只清错误文字
                        Button("重试") { coordinator.retryPlayback() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                        if let fallbackLabel {
                            Button(fallbackLabel) {
                                if let onErrorFallback { onErrorFallback() }
                                else { kernel = "aether" }
                            }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        Button("关闭") { closePlayer() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
                }
                .zIndex(2)
            }
            if let notice {
                VStack {
                    Text(notice).font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding(.top, 64)
                .allowsHitTesting(false)
            }
            if coordinator.errorText == nil {
                RexOverlay(coordinator: coordinator.chromeState,
                           title: title, kernel: $kernel,
                           onClose: { closePlayer() },
                           onFullscreen: { toggleOrientation() },
                           onRotate: { videoRotation = (videoRotation + 90) % 360 },
                           onInteract: { scheduleHide() },
                           onPanel: { kind in
                               // 弹幕面板收宿主一份，与 Aether 页同规格
                               if kind == "danmaku" { onOpenDanmakuPanel?() }
                               else { withAnimation(Theme.Motion.drawer) { panel = kind } }
                           },
                           hasEpisodes: !isLive && !episodeNames.isEmpty,
                           hasVariants: variantLabels.count > 1 && onSelectVariant != nil,
                           variantLabel: variantLabels.indices.contains(currentVariant)
                               ? variantLabels[currentVariant] : "线路",
                           onNext: isLive ? nil : onNext,
                           isLive: isLive,
                           onSpeedChange: { speedOpen = $0; if !$0 { scheduleHide() } },
                           chromeVisible: showControls && panel == nil,
                           episodeCount: episodeNames.count, currentEpisode: currentEpisode)
            }
            if let panel {
                panelView(panel)
            }
            if let seekHint {
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: seekHint.hasPrefix("亮度") ? "sun.max.fill"
                              : seekHint.hasPrefix("音量") ? "speaker.wave.2.fill" : "forward.fill")
                        Text(seekHint).font(.headline.monospacedDigit())
                    }
                    if let pct = hintPercent(seekHint) {
                        Capsule().fill(.white.opacity(0.3))
                            .frame(width: 120, height: 4)
                            .overlay(alignment: .leading) {
                                Capsule().fill(.white).frame(width: 120 * pct, height: 4)
                            }
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                .foregroundStyle(.white)
                .offset(y: -110)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .animation(Theme.Motion.base, value: showControls)
        .animation(Theme.Motion.drawer, value: panel)
        .animation(Theme.Motion.fast, value: seekHint)
        // 面板/倍速开合信号给宿主 PlayerLockOverlay：面板开时宿主
        // 边缘条/锁定钮撤下，不压右抽屉面板（同 FSKit 口径）
        .onChange(of: panel) { _ in
            PlayerPanelSignal.post(source: "av", open: panel != nil || speedOpen)
        }
        .onChange(of: speedOpen) { _ in
            PlayerPanelSignal.post(source: "av", open: panel != nil || speedOpen)
        }
        .onDisappear { PlayerPanelSignal.post(source: "av", open: false) }
        // 锁定钮跟随控制层显隐（Extras PlayerControlsSignal）
        .onChange(of: showControls) { PlayerControlsSignal.post(visible: $0) }
        .onChange(of: coordinator.currentTime) { t in onTime?(Double(t)) }
        .onChange(of: coordinator.rate) { r in onRateChange?(Double(r)) }
        .onChange(of: coordinator.isPaused) { paused in
            onPlayingChange?(!paused)
            onPausedChange?(paused)
        }
        .onChange(of: coordinator.isWaiting) { waiting in
            if waiting { onPlayingChange?(false) }
            else if !coordinator.isPaused { onPlayingChange?(true) }
        }
        .onAppear {
            scheduleHide()
            PlayerControlsSignal.post(visible: showControls)
            // P2-8 倍速跨内核统一：默认倍速优先，旧 aether.rate 兜底；
            // 直播恒 1x，保存的点播倍速不作用到直播流（按钮藏了也锁）
            coordinator.rate = isLive ? 1
                : Float(UserDefaults.standard.object(forKey: SettingsKey.defaultRate) as? Double
                ?? UserDefaults.standard.object(forKey: "aether.rate") as? Double ?? 1.0)
            coordinator.nowPlayingTitle = title // P2-3 锁屏信息标题
            // 直播竖屏恒适应不填充：填充把9:16放大裁上下（直播画面
            // 放大裁切实锤）；点播仍认设置/菜单切换
            coordinator.aspectFill = isLive ? false
                : UserDefaults.standard.bool(forKey: SettingsKey.aspectFill)
            coordinator.onFailure = onPlaybackFailure
            // P1-播4：进度身份下传 coordinator。退页进小窗后本视图消失、
            // skipTask 被取消，靠 coordinator 自己的周期观察器落盘。
            coordinator.progressKey = progressKey
            coordinator.progressIsLive = isLive
            let startAt: Double = {
                if !isLive, resumeAt > 5 { return resumeAt }
                guard !isLive, !progressKey.isEmpty,
                      UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true,
                      let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int],
                      let t = dict[progressKey], t > 5 else { return 0 }
                return Double(t)
            }()
            coordinator.load(url: url, headers: headers, startAt: startAt,
                             bufferSeconds: UserDefaults.standard.object(forKey: SettingsKey.bufferSeconds) as? Double ?? 60,
                             isLive: isLive,
                             knownDuration: remuxState?().duration ?? 0)
            skipTask?.cancel()
            skipTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let cur = coordinator.currentTime
                    let total = coordinator.totalTime
                    if !isLive, !progressKey.isEmpty, cur > 5, cur % 5 == 0,
                       UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
                        ProgressStore.save(key: progressKey, seconds: cur)
                    }
                    let remux = remuxState?()
                    // demuxer 时长晚到/重建后变化：同步给 coordinator 刷总时长显示
                    if let remuxDuration = remux?.duration, remuxDuration > 0,
                       coordinator.knownDuration != remuxDuration {
                        coordinator.knownDuration = remuxDuration
                    }
                    let remuxUnfinished = remux != nil && !(remux?.finished ?? true)
                    let effectiveTotal = max(total, Int(remux?.duration ?? 0))
                    // 只按本剧标记自动跳，不用全局默认秒数（用户定版）
                    let showKey = title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
                    let skipIntro = UserDefaults.standard.integer(forKey: "skipIntro." + showKey)
                    let outroMark = Int(skipOutro)
                    // 跳片头目标未产出时不消费标记：等产出追上再跳，
                    // 旧版 seek 钳边缘+标记已清，片头永远跳不过去
                    if !isLive && autoSkip && skipIntro > 0 && !skippedIntro && cur > 0 && cur < skipIntro
                        && coordinator.canSeek(to: TimeInterval(skipIntro)) {
                        skippedIntro = true
                        coordinator.seek(time: TimeInterval(skipIntro))
                    }
                    if !isLive && autoSkip && outroMark > 0 && !skippedOutro && effectiveTotal > 0
                        && !remuxUnfinished && cur >= effectiveTotal - outroMark {
                        skippedOutro = true
                        coordinator.seek(time: TimeInterval(effectiveTotal))
                    }
                    // 自动下一集：播到片尾触发一次；
                    // 须先真实播过中段，防续播落在片尾/时长误报一进页就跳集；直播 total=0 不触发
                    if total > 30 && cur > 5 && cur < total - 5 { sawMidPlayback = true }
                    // 卡死看门狗：播放中进度不推进触发失败回退（原生档此前只有 item.failed）；
                    // 起播卡在 0 给 30 秒（慢网探测），已起播冻结 15 秒
                    // waiting（贴直播边缘/断流等数据）也算卡死：旧版只认 !isPaused，
                    // AVPlayer waiting 时 isPaused 可能为 true，看门狗永不触发。
                    // 小窗活跃/App 非活跃不判卡死：后台进度信号不可靠，误判切内核会杀
                    // 小窗且重封装后台拉不到流 open_input 失败；期间清零，回前台重新计时。
                    let suppressStall = coordinator.isPictureInPictureActive
                        || coordinator.isInterruptionSuppressed
                        || UIApplication.shared.applicationState != .active
                    if !suppressStall && (!coordinator.isPaused || coordinator.isWaiting) {
                        if cur == lastStallCheckTime { stallSeconds += 1 } else { stallSeconds = 0 }
                        lastStallCheckTime = cur
                        let stallLimit = isLive ? 8 : (cur == 0 ? 30 : 15)
                        if stallSeconds >= stallLimit && !stallFired && coordinator.errorText == nil {
                            stallFired = true
                            coordinator.errorText = "播放卡住"
                            onPlaybackFailure?()
                        }
                    } else {
                        stallSeconds = 0
                        lastStallCheckTime = cur
                    }
                    if autoNextEnabled, !isLive, sawMidPlayback && !autoNextFired && !remuxUnfinished
                        && effectiveTotal > 30 && cur >= effectiveTotal - 1,
                       let onNext {
                        autoNextFired = true
                        onNext()
                    }
                }
            }
            // 尺寸已就绪（续播/重封装本地流）立刻判方向；未就绪等 onChange，不再 100ms 轮询，
            // 慢源超过旧版 10 秒轮询上限也能转。手动切过不覆盖。
            if !manualOrientationOverride {
                OrientationResolver.autoRotateIfEnabled(videoSize: coordinator.naturalSize, isLive: isLive)
            }
        }
        .onChange(of: scenePhase) { phase in
            // BUG-21：切后台/锁屏快照，回前台按意图续播原位置（与通知同口径幂等）
            switch phase {
            case .background, .inactive:
                coordinator.handleScenePhaseBackground()
            case .active:
                coordinator.handleScenePhaseActive()
            @unknown default:
                break
            }
        }
        .onChange(of: coordinator.aspectFill) { _ in
            NotificationCenter.default.post(
                name: Notification.Name("MerlinPlayerVideoRect"), object: nil,
                userInfo: ["w": Double(coordinator.naturalSize.width),
                           "h": Double(coordinator.naturalSize.height),
                           "fill": coordinator.aspectFill])
        }
        .onChange(of: coordinator.naturalSize) { size in
            NotificationCenter.default.post(
                name: Notification.Name("MerlinPlayerVideoRect"), object: nil,
                userInfo: ["w": Double(size.width), "h": Double(size.height),
                           "fill": coordinator.aspectFill])
            if !manualOrientationOverride {
                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
            }
        }
        .onDisappear {
            skipTask?.cancel(); skipTask = nil
            hideTask?.cancel(); hideTask = nil
            if !isLive, !progressKey.isEmpty,
               UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
                let cur = coordinator.currentTime, total = coordinator.totalTime
                let remuxDone = remuxState.map { $0().finished } ?? true
                if remuxDone && total > 0 && cur >= total - 10 { ProgressStore.remove(key: progressKey) }
                else if cur > 5 { ProgressStore.save(key: progressKey, seconds: cur) }
            }
            coordinator.teardown()
            // 方向退出由 playerOrientation 代次守卫统一处理：切集旧视图消失不误转竖屏。
        }
    }

    private func closePanel() {
        withAnimation(Theme.Motion.drawer) { panel = nil }
        scheduleHide()
    }

    // 控制栏自动隐藏（秒数读设置 controlHide，旧版是死开关）
    private func scheduleHide() {
        hideTask?.cancel()
        let seconds = UserDefaults.standard.object(forKey: "controlHide") as? Int ?? 5
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(2, seconds)) * 1_000_000_000)
            // 缓冲/无首帧期不自动隐藏:RexOverlay等待卡绑控制层,
            // 隐藏即整层卸载成纯黑干等(f7);等待中顺延再判
            if !Task.isCancelled && panel == nil && !speedOpen && !coordinator.isPaused
                && coordinator.naturalSize != .zero && !coordinator.isWaiting {
                withAnimation(Theme.Motion.base) { showControls = false }
            } else if !Task.isCancelled && panel == nil && !speedOpen
                        && !coordinator.isPaused {
                scheduleHide()
            }
        }
    }

    // 退出：先停播、转回竖屏，等旋转动画再关页，旧版同帧叠加＝跳一下
    private func closePlayer() {
        manualOrientationOverride = true
        coordinator.pause()
        if let onCloseHost { onCloseHost(); return }
        // 无宿主兜底同三路口径：先淡出（方向仍锁横屏），淡完
        // 才转竖+无动画退页；旧版缩放动画与 exitPlayer 同帧，
        // 旋转落在缩放中的画面上斜转拉伸
        guard !nativeExiting else { return }
        withAnimation(.easeOut(duration: 0.18),
                      completionCriteria: .logicallyComplete) {
            nativeExiting = true
        } completion: {
            OrientationResolver.exitPlayer()
            var tx = Transaction(); tx.disablesAnimations = true
            withTransaction(tx) { dismiss() }
        }
    }

    @ViewBuilder
    private func panelView(_ kind: String) -> some View {
        // 竖屏面板限高限宽（真机：320 宽×全高占大半屏）：竖屏
        // 宽封顶屏宽 70%（≤272）、高封顶屏高 72% 居中悬浮，
        // 内容 ScrollView 内滚；横屏 280×全高与右裁切修
        // （内容 maxWidth 钳制+clipped）原样不回退。
        let bounds = UIScreen.main.bounds
        let isPortrait = bounds.width <= bounds.height
        let panelWidth = isPortrait ? min(272, bounds.width * 0.70) : 280
        let panelMaxHeight = isPortrait ? bounds.height * 0.72 : CGFloat.infinity
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.35).ignoresSafeArea()
                .onTapGesture { closePanel() }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(panelTitle(kind)).font(.headline).foregroundStyle(.white)
                    Spacer()
                    Button { closePanel() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8))
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        switch kind {
                        case "more":
                            // 更多菜单毛玻璃面板（扩围退修）：原系统 Menu
                            // 浅色白卡无法 regularMaterial；项与旧 Menu
                            // 一一对应真接线，子面板原地切换不关面板
                            moreRow("内核：\(kernel == "auto" ? "自动" : kernel == "aether" ? "Aether" : kernel == "fsplayer" ? "FSPlayer" : kernel == "remux" ? "重封装" : kernel == "avplayer" ? "AVPlayer" : kernel)", icon: "cpu") { panel = "kernel" }
                            moreRow(isLive ? "画面：适应（直播锁定）"
                                    : (coordinator.aspectFill ? "画面：填充" : "画面：适应"), icon: "aspectratio") {
                                guard !isLive else { return }
                                coordinator.aspectFill.toggle()
                                UserDefaults.standard.set(coordinator.aspectFill, forKey: SettingsKey.aspectFill)
                            }
                            if !isLive {
                                moreRow("跳过片头 / 片尾", icon: "forward.end") { panel = "skip" }
                                Toggle(isOn: $autoSkip) { Label("自动跳过片头片尾", systemImage: "wand.and.stars") }
                                    .foregroundStyle(.white).padding(12)
                                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                Toggle(isOn: $preloadNext) { Label("下一集预加载", systemImage: "arrow.down.circle") }
                                    .foregroundStyle(.white).padding(12)
                                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                            }
                            if variantLabels.count > 1 && onSelectVariant != nil {
                                moreRow("线路", icon: "4k.tv") { panel = "variants" }
                            }
                            moreRow("全屏 / 旋转", icon: "arrow.up.left.and.arrow.down.right") { closePanel(); toggleOrientation() }
                            moreRow("旋转画面", icon: "rotate.right") { videoRotation = (videoRotation + 90) % 360 }
                            moreRow("字幕 / 音轨", icon: "captions.bubble") { panel = "tracks" }
                            moreRow("播放信息", icon: "info.circle") { panel = "info" }
                            if coordinator.pipSupported {
                                moreRow("画中画", icon: "pip.enter") { closePanel(); coordinator.startPictureInPicture() }
                            }
                        case "episodes":
                            if isLive {
                                Text("直播无选集").foregroundStyle(.white.opacity(0.7))
                            } else {
                            EpisodeRangeBar(total: episodeNames.count, current: currentEpisode,
                                            rangeIndex: $episodeRange)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
                                ForEach(Array(episodeNames.enumerated())
                                            .filter { EpisodeRange.slice(total: episodeNames.count,
                                                                         rangeIndex: episodeRange)
                                                .contains($0.offset) },
                                        id: \.offset) { idx, name in
                                    Button(name) {
                                        closePanel()
                                        onSelectEpisode?(idx)
                                    }
                                    .font(.subheadline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                    .background(idx == currentEpisode
                                                ? AnyShapeStyle(Theme.accent)
                                                : AnyShapeStyle(Color.white.opacity(0.15)),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                    .foregroundStyle(.white)
                                }
                            }
                            }
                        case "variants":
                            ForEach(Array(variantLabels.enumerated()), id: \.offset) { idx, label in
                                Button {
                                    closePanel()
                                    onSelectVariant?(idx)
                                } label: {
                                    HStack {
                                        Text(label).foregroundStyle(.white)
                                        Spacer()
                                        if idx == currentVariant {
                                            Image(systemName: "checkmark").foregroundStyle(.white)
                                        }
                                    }
                                    .padding(12)
                                    .background(idx == currentVariant ? Theme.accent : Color.white.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                }
                            }
                        case "kernel":
                            ForEach([("auto", "自动"), ("aether", "Aether"), ("fsplayer", "FSPlayer"), ("remux", "重封装"), ("avplayer", "AVPlayer")], id: \.0) { value, label in
                                Button {
                                    closePanel()
                                    kernel = value
                                } label: {
                                    HStack {
                                        Text(label).foregroundStyle(.white)
                                        Spacer()
                                        if kernel == value {
                                            Image(systemName: "checkmark").foregroundStyle(.white)
                                        }
                                    }
                                    .padding(12)
                                    .background(kernel == value ? Theme.accent : Color.white.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                }
                            }
                        case "skip":
                            if isLive {
                                Text("直播无片头片尾").foregroundStyle(.white.opacity(0.7))
                            } else {
                            let showKey = title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
                            Button("片头（记当前帧）") {
                                UserDefaults.standard.set(coordinator.currentTime, forKey: "skipIntro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                            Button("片尾（记当前帧）") {
                                let remain = max(0, coordinator.totalTime - coordinator.currentTime)
                                UserDefaults.standard.set(remain, forKey: "skipOutro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                            Toggle("自动跳过（关则显示跳过按钮）", isOn: $autoSkip).foregroundStyle(.white)
                            if !isLive {
                                Toggle("下一集预加载", isOn: $preloadNext).foregroundStyle(.white)
                            }
                            Text("标记后进度条显示小针；自动跳开直接跳，关则区间内弹跳过按钮。")
                                .font(.caption).foregroundStyle(.white.opacity(0.65))
                            Button("重置") {
                                UserDefaults.standard.removeObject(forKey: "skipIntro." + showKey)
                                UserDefaults.standard.removeObject(forKey: "skipOutro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                            }
                        case "info":
                            infoPanel
                        default: // tracks
                            TracksPanel(coordinator: coordinator, isRemux: kernel == "remux")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(18)
            .frame(width: panelWidth, alignment: .leading)
            .clipped()
            .frame(maxHeight: panelMaxHeight)
            // 面板层统一 regular，与弹幕面板同材质；竖屏悬浮圆角
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: isPortrait ? Theme.Radius.l : 0))
            .padding(.trailing, isPortrait ? 10 : 0)
        }
        // 播放面板恒深色玻璃（Rex）：浅色模式下 regularMaterial 是白卡，
        // 与画面/紫色选中钮割裂实锤；强制 dark 只作用面板子树
        .environment(\.colorScheme, .dark)
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    private func hintPercent(_ hint: String) -> CGFloat? {
        guard hint.hasSuffix("%"),
              let n = Int(hint.filter { $0.isNumber }) else { return nil }
        return min(1, max(0, CGFloat(n) / 100))
    }

    private var infoPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            infoRow("标题", title)
            infoRow("内核", kernel == "auto" ? "自动" : kernel == "aether" ? "Aether" : kernel == "fsplayer" ? "FSPlayer" : kernel == "remux" ? "重封装" : kernel == "avplayer" ? "AVPlayer" : (kernel.isEmpty ? "内核" : kernel))
            if variantLabels.count > 1 {
                infoRow("播放档位", variantLabels.indices.contains(currentVariant) ? variantLabels[currentVariant] : "-")
            }
            if !isLive, !episodeNames.isEmpty {
                infoRow("选集", "\(currentEpisode + 1) / \(episodeNames.count)")
            }
            infoRow("弹幕", danmakuInfoText)
            infoRow("形态", isLive ? "直播" : "点播")
        }
    }

    private func infoRow(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name).font(.subheadline).foregroundStyle(.white.opacity(0.65))
                .frame(width: 56, alignment: .leading)
            Text(value).font(.subheadline).foregroundStyle(.white)
            Spacer()
        }
        .padding(12)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.m))
    }

    private func moreRow(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 22)
                Text(label).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(12)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.m))
            .contentShape(Rectangle())
        }
    }

    private func panelTitle(_ kind: String) -> String {
        switch kind {
        case "more": return "更多"
        case "episodes": return "选集"
        case "variants": return "线路"
        case "danmaku": return "弹幕"
        case "info": return "播放信息"
        case "kernel": return "内核"
        case "skip": return "跳过片头 / 片尾"
        default: return "字幕 / 音轨"
        }
    }

    private func fmt(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func toggleOrientation() {
        manualOrientationOverride = true
        OrientationResolver.toggleFullscreen()
    }
}

// 字幕 / 音轨面板（AVMediaSelectionGroup）
struct TracksPanel: View {
    @ObservedObject var coordinator: NativePlayerCoordinator
    // FEAT-06/07 重封装边界：MRDemuxer 只取第一条过门音频、不映射字幕流，
    // 本地清单只有单音轨无字幕轨，面板明说不假装可选（多轨请切 Aether）。
    var isRemux: Bool = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("字幕").font(.subheadline.bold()).foregroundStyle(.white)
            let legible = coordinator.selectionGroup(.legible)?.options ?? []
            if legible.isEmpty {
                Text("无字幕轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            Button {
                coordinator.select(option: nil, characteristic: .legible)
            } label: {
                trackRow("关闭字幕", selected: coordinator.selectedOption(.legible) == nil)
            }
            ForEach(Array(legible.enumerated()), id: \.offset) { _, option in
                Button {
                    coordinator.select(option: option, characteristic: .legible)
                } label: {
                    trackRow(option.displayName,
                             selected: coordinator.selectedOption(.legible)?.isEqual(option) == true)
                }
            }
            Text("音轨").font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.top, 8)
            let audios = coordinator.selectionGroup(.audible)?.options ?? []
            if audios.isEmpty {
                Text("无可选音轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            ForEach(Array(audios.enumerated()), id: \.offset) { _, option in
                Button {
                    coordinator.select(option: option, characteristic: .audible)
                } label: {
                    trackRow(option.displayName,
                             selected: coordinator.selectedOption(.audible)?.isEqual(option) == true)
                }
            }
            if isRemux {
                Text("重封装只合流第一条音轨、不带字幕；多音轨/字幕请切 Aether 内核。")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 8)
            }
            // 选中态刷新靠 coordinator.select 里的 objectWillChange,不用透明 Text 撑
        }
    }
    private func trackRow(_ name: String, selected: Bool) -> some View {
        HStack {
            Text(name).foregroundStyle(.white).lineLimit(1)
            Spacer()
            if selected { Image(systemName: "checkmark").foregroundStyle(.white) }
        }
        .padding(12)
        .background(selected ? Theme.accent : Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.m))
    }
}

// 方向单一判据：期望方向（已请求、可能还在旋转动画中）优先，未锁方向时看真实场景方向。
// Aether/原生共用；begin/end 带代次，切集/切内核时旧视图消失不得把新播放页转回竖屏。
enum OrientationResolver {
    private static var generation = 0
    private static var currentGeneration = 0
    // token 栈：嵌套宿主（解析页+播放页/全屏 overlay）各 begin 一次，
    // 内层消失只摘自己的 token，外层仍在不得 exit 转竖（监工FAIL:
    // 旧版只认最新 token，内层 end 即延迟退出把外层播放页转竖）
    private static var activeTokens: [Int] = []
    private static var desiredLandscape: Bool? = nil
    // 用户手动切过方向后自动旋转不再覆盖（进新播放页重置）
    private(set) static var manualOverride = false
    private static var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
    static var isLandscape: Bool {
        desiredLandscape ?? scene?.interfaceOrientation.isLandscape ?? false
    }
    @discardableResult
    static func beginPlayer(isLive: Bool) -> Int {
        generation += 1
        currentGeneration = generation
        // 嵌套宿主 begin 不强转（监工FAIL二轮）：解析页/overlay/
        // 切内核重挂时外层已定方向（竖屏视频/手动方向），内层
        // begin 再 apply(.landscape) 会把竖屏/手动拽回横屏。
        // 只有首个 token（真进播放）才定初始方向；isLive 变化
        // 由 modifier 先摘旧 token 再 begin，仍走首 token 路径
        let isFirstToken = activeTokens.isEmpty
        activeTokens.append(generation)
        guard isFirstToken, !manualOverride else { return generation }
        // 不清manualOverride:解析页->播放页换宿主/切集重挂begin会
        // 清掉用户手动方向随后被autoRotate拽回(f7);真退出exitPlayer清
        // 直播不预判方向（2026-12-22 真机 SOOP/KBJ 横屏直播被
        // 锁竖屏上下大黑边）：旧版直播无条件 apply(.portrait)
        // 且 autoRotateIfEnabled 挡直播，16:9 直播永不转横。
        // 直播进页只解锁等视频尺寸，autoRotate 按宽高比定
        // 横/竖（竖屏直播尺寸回来照样锁竖）。点播进页即请求
        // 横屏（影视横屏为主，百度等网盘资源 resolve/预探慢，
        // 旧版只解锁等尺寸回调，竖屏小窗 loading 停留久再分段
        // 转横），竖屏视频尺寸回来后 autoRotate 纠回竖屏；
        // 设置关自动旋转只解锁不强转，尊重用户。切集/切内核
        // 新视图接管同样直接横屏，不转竖再转回。
        applyInitialOrientation(isLive: isLive)
        return generation
    }
    private static func applyInitialOrientation(isLive: Bool) {
        let autoRotateOn = UserDefaults.standard.object(
            forKey: SettingsKey.autoRotate) as? Bool ?? true
        if isLive || !autoRotateOn {
            // 直播方向未定：只解锁不强转，尺寸回调 autoRotate
            // 按宽高比锁横/竖；设置关自动旋转同口径尊重用户
            apply(.allButUpsideDown, request: false)
        } else {
            apply(.landscape)
        }
    }
    // isLive 中途翻转（流形态纠正）定向：嵌套宿主在场时新
    // token 非首 token、begin 不强转，旧版方向不随 isLive
    // 更新（直播纠回点播仍锁竖/反之不锁竖）。手动方向不覆盖
    static func reorientForLiveChange(isLive: Bool) {
        guard !manualOverride, !activeTokens.isEmpty else { return }
        applyInitialOrientation(isLive: isLive)
    }
    static func endPlayer(_ token: Int) {
        guard token != 0 else { return }
        activeTokens.removeAll { $0 == token }
        // 还有外层宿主在播：只摘 token，不退出不转竖
        guard activeTokens.isEmpty else { return }
        // 乱序出栈（监工FAIL二轮）：嵌套宿主内层后 begin 先
        // 消失、外层 token 最后摘时 token != currentGeneration，
        // 旧守卫直接 return 永不退出，方向锁死横屏回列表。
        // 改认调度时点代次：期间任何新 begin/exit 递增代次
        // 即作废本次延迟退出，与摘的是哪个 token 无关
        let scheduledGeneration = generation
        // 切集 .id 换视图时旧视图可能先消失、新视图后出现：立即 exitPlayer
        // 会先转竖、新页 begin 又不请求方向，横屏切集转竖。延迟 0.4s，
        // 期间新 beginPlayer 递增代次即作废本次退出；真退出播放页照常转竖。
        // 1.2s 盖慢网 resolve/probe 中间态（旧 0.4s 盖不住仍横→竖→横）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            guard scheduledGeneration == generation,
                  activeTokens.isEmpty else { return }
            exitPlayer()
        }
    }
    static func exitPlayer() {
        generation += 1
        currentGeneration = generation
        activeTokens = []
        manualOverride = false
        apply(.portrait)
    }
    static func toggleFullscreen() {
        manualOverride = true
        apply(isLandscape ? .portrait : .landscape)
    }
    static func autoRotate(videoSize: CGSize) {
        guard !manualOverride, videoSize.width > 0, videoSize.height > 0 else { return }
        // 近方形/尺寸回调瞬时值不翻方向:宽高比须越过1.15才判横、
        // 低于0.87才判竖,中间带保持现方向,防多内核尺寸回调交替
        // 把界面来回转(f7方向乱转)
        let ratio = videoSize.width / videoSize.height
        if ratio > 1.15 { apply(.landscape) }
        else if ratio < 0.87 { apply(.portrait) }
    }
    // 三路共用入口：直播同样按尺寸定方向（横屏直播转横、
    // 竖屏直播锁竖），设置关不转、手动切过不覆盖（autoRotate 内守）
    static func autoRotateIfEnabled(videoSize: CGSize, isLive: Bool) {
        _ = isLive
        guard UserDefaults.standard.object(
            forKey: SettingsKey.autoRotate) as? Bool ?? true
        else { return }
        autoRotate(videoSize: videoSize)
    }
    // 首帧重申：apply 去重在场景已到位时不排重申，若随后被
    // overlay 转场/系统恢复翻回竖屏且无新尺寸回调，方向卡死。
    // 首帧/开始播放时再核一次：到位零打扰，未到位重发+重申链
    private static var lastReassertGeneration = -1
    static func reassertOnFirstFrame() {
        // 只认首帧（监工FAIL二轮）：onPlayingChange 在缓冲恢复/
        // 暂停续播时反复 true，旧版每次都重申锁方向，用户
        // 物理旋转/手动切向后被反复拽回。每代次（每次 begin）
        // 只重申一次，切集/切内核新 begin 后可再重申
        guard lastReassertGeneration != generation else { return }
        lastReassertGeneration = generation
        let mask = AppDelegate.orientationLock
        guard mask == .landscape || mask == .portrait else { return }
        apply(mask)
    }
    // apply 代次：延迟重申只认最新一次 apply，手动切向/退出/新页
    // begin 后旧重申作废，不把用户新方向拽回去（竞态守卫）
    private static var applyGeneration = 0
    private static func apply(_ mask: UIInterfaceOrientationMask, request: Bool = true) {
        // 同方向去重:已锁此方向且场景已到位时重复apply(嵌套宿主
        // begin/尺寸回调/退出多路)不再发geometry请求,防旋转动画
        // 被反复重启斜转;未到位(请求被吞)仍走重申不误杀
        if request, AppDelegate.orientationLock == mask,
           let cur = scene?.interfaceOrientation,
           (mask == .landscape && cur.isLandscape)
            || (mask == .portrait && cur.isPortrait) {
            desiredLandscape = mask == .landscape
            return
        }
        AppDelegate.orientationLock = mask
        desiredLandscape = mask == .landscape ? true : mask == .portrait ? false : nil
        applyGeneration += 1
        let gen = applyGeneration
        guard request else { return }
        requestGeometry(mask)
        // 录屏实锤竞态：进页 beginPlayer 与 push/fullScreenCover/
        // 全屏 overlay 动画同帧发 geometry 请求会被系统吞掉，探测
        // 期整段竖屏黑屏、探测完 autoRotate 重申才斜转横屏。转场
        // 落定后 0.45/1.1 秒各重申一次（仍与期望不符才发，已转
        // 到位零打扰）；代次+期望双守卫防覆盖手动/退出新方向。
        for delay in [0.45, 1.1] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard gen == applyGeneration,
                      AppDelegate.orientationLock == mask else { return }
                let wantLandscape = mask == .landscape
                let wantPortrait = mask == .portrait
                guard wantLandscape || wantPortrait,
                      let cur = scene?.interfaceOrientation,
                      cur.isLandscape != wantLandscape else { return }
                requestGeometry(mask)
            }
        }
    }
    private static func requestGeometry(_ mask: UIInterfaceOrientationMask) {
        guard let scene else { return }
        // 先刷新 supported orientations 再发请求（旧序请求在前，
        // 系统按旧 mask 评估可吞掉本次旋转）
        scene.windows.first?.rootViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
    }
}

struct PlayerOrientationModifier: ViewModifier {
    let isLive: Bool
    var enabled = true
    @State private var token = 0
    func body(content: Content) -> some View {
        content
            .onAppear {
                // onAppear 可重复触发（cover 盖上再揭开）且不配
                // onDisappear：旧 token 被覆盖泄漏在栈里永不摘，
                // 退出后栈非空方向锁死。已有 token 不重复 begin。
                // 方向请求延后一帧（半糖录屏斜转）：全屏层先黑底
                // 挂载落定，再发方向，不与挂载同帧斜拉布局
                if enabled, token == 0 {
                    DispatchQueue.main.async {
                        guard enabled, token == 0 else { return }
                        token = OrientationResolver.beginPlayer(isLive: isLive)
                    }
                }
            }
            .onChange(of: isLive) { live in
                if enabled {
                    // 先摘旧再 begin：新 token 成首 token 才能按
                    // 新 isLive 定方向（嵌套 begin 不强转）；摘旧
                    // 排的延迟退出被 begin 递增代次作废
                    if token != 0 { OrientationResolver.endPlayer(token) }
                    token = OrientationResolver.beginPlayer(isLive: live)
                    OrientationResolver.reorientForLiveChange(isLive: live)
                }
            }
            .onDisappear {
                if enabled {
                    OrientationResolver.endPlayer(token)
                    token = 0
                }
            }
    }
}

extension View {
    func playerOrientation(isLive: Bool, enabled: Bool = true) -> some View {
        modifier(PlayerOrientationModifier(isLive: isLive, enabled: enabled))
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 窗口根层黑底（真机一圈白边）：旋转/呈现间隙与播放页
        // 安全区外露的都是窗口底色，默认白；各页自有 Theme.bg
        // 盖满内容区，窗口黑只补缝不改浅色页观感
        UIWindow.appearance().backgroundColor = .black
        return true
    }
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

// MARK: - 添加猫源（内嵌 Node）
struct AddCatView: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("catBase") private var catBase = ""
    @ObservedObject var node = CatNode.shared
    @State private var urlText = CatNode.md5URL
    @State private var showConfig = false
    var body: some View {
        NavigationStack {
            Form {
                Section("猫源脚本 MD5 地址") {
                    TextField("index.js.md5 地址", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    Text("App 内下载脚本并在本机运行（内嵌 Node），不用外部服务。更新脚本后须重启 App 生效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("状态") {
                    Text(node.status)
                    Button("导入并启动") {
                        Task {
                            await node.importAndStart(md5Address: urlText.trimmingCharacters(in: .whitespacesAndNewlines))
                            if node.running { catBase = CatNode.base }
                        }
                    }
                    .disabled(node.importing)
                    if node.running {
                        Button("配置（网盘/弹幕）") { showConfig = true }
                    }
                }
            }
            .navigationTitle("猫源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showConfig) {
                NavigationStack {
                    CatConfigWebView()
                        .navigationTitle("猫源配置")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { showConfig = false }
                            }
                        }
                }
            }
        }
    }
}

struct CatConfigWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        if let url = URL(string: CatNode.base + "/website") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 全局搜索（TMDB + Emby + 猫源各站 + Hamo 模块四路，P1-2）
struct GlobalSearchView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.dismiss) var dismiss
    @AppStorage("catBase") private var catBase = ""
    @State private var keyword = ""
    @State private var submittedKeyword = ""
    @State private var searching = false
    @State private var searched = 0
    @State private var totalSources = 0
    @State private var failedSources: [String] = []
    @State private var searchGen = 0
    @State private var searchTask: Task<Void, Never>? = nil
    // 结果按任务下标存，渲染按来源固定顺序，不随完成先后跳动
    @State private var tmdbResults: [TMDBItem] = []
    @State private var embyResults: [(EmbyServer, [EmbyItem])] = []
    @State private var catResults: [(CatSite, [CatItem])] = []
    @State private var results: [(JSModule, [Item])] = []
    // 模块结果条目 actions 长按 running（监工FAIL覆盖面），
    // 跨模块共用串行；refresh 重跑 startSearch 全源重搜
    @State private var runningItemActionId: String? = nil
    @ObservedObject private var historyStore = HistoryStore.shared
    // 片3-8 最近搜索词（提交才记，去重封顶 10，可清空）
    @State private var recentKeywords: [String] =
        UserDefaults.standard.stringArray(
            forKey: "search.recentKeywords.v1") ?? []
    private var hasAnyResult: Bool {
        !tmdbResults.isEmpty || !embyResults.isEmpty || !catResults.isEmpty || !results.isEmpty
    }
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        // 片3-8 无关键词直达最近打开（按媒体
                        // 类型分组）+最近搜索词，不再空白页
                        if submittedKeyword.isEmpty && !searching {
                            recentSection
                        }
                        if searching {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("已搜 \(searched)/\(max(totalSources, searched)) 个来源")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("取消") { cancelSearch() }.font(.caption.bold())
                            }
                        }
                        if !failedSources.isEmpty && !searching {
                            HStack(spacing: 10) {
                                Text("\(failedSources.count) 个来源失败/超时：\(failedSources.prefix(6).joined(separator: "、"))\(failedSources.count > 6 ? "…" : "")")
                                    .font(.caption).foregroundStyle(.orange)
                                Spacer()
                                Button("重试") { startSearch() }.font(.caption.bold())
                            }
                        }
                        if !tmdbResults.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("TMDB").font(.headline)
                                // 片3-8 按媒体类型分组：电影/剧集
                                ForEach(tmdbGroups, id: \.0) { group in
                                    if tmdbGroups.count > 1 {
                                        Text(group.0).font(.subheadline.bold())
                                            .foregroundStyle(.secondary)
                                    }
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 14) {
                                        ForEach(group.1) { item in
                                            tmdbCell(item)
                                        }
                                    }
                                }
                            }
                        }
                        ForEach(embyResults, id: \.0.id) { pair in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Emby · \(pair.0.name)").font(.headline)
                                ForEach(embyGroups(pair.1), id: \.0) { group in
                                    if embyGroups(pair.1).count > 1 {
                                        Text(group.0).font(.subheadline.bold())
                                            .foregroundStyle(.secondary)
                                    }
                                    ForEach(group.1) { item in
                                        NavigationLink { EmbyDetailView(server: pair.0, item: item) } label: {
                                            HStack(spacing: 10) {
                                                PosterImage(urlString: EmbyClient(server: pair.0).imageURL(item: item))
                                                    .frame(width: 36, height: 50)
                                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(item.Name).foregroundStyle(.primary)
                                                        .lineLimit(2)
                                                    if let y = item.ProductionYear {
                                                        Text(String(y)).font(.caption)
                                                            .foregroundStyle(.secondary)
                                                    }
                                                }
                                                Spacer(minLength: 0)
                                            }
                                        }
                                        .buttonStyle(.plain)
                                        .contextMenu {
                                            AddToMenuItems(
                                                moduleId: "emby|\(pair.0.id)",
                                                item: { var it = Item(id: item.SeriesId ?? item.Id, title: item.SeriesName ?? item.Name); it.ref = .string(item.type ?? "Movie"); return it }())
                                        }
                                        .longPressHaptic()
                                    }
                                }
                            }
                        }
                        ForEach(catResults, id: \.0.id) { pair in
                            VStack(alignment: .leading, spacing: 10) {
                                Text("猫源 · \(pair.0.name)").font(.headline)
                                ForEach(catGroups(pair.1), id: \.0) { group in
                                    if catGroups(pair.1).count > 1 {
                                        Text(group.0).font(.subheadline.bold())
                                            .foregroundStyle(.secondary)
                                    }
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 14) {
                                        ForEach(group.1) { item in
                                            NavigationLink {
                                                CatDetailView(base: catBase, site: pair.0, item: item)
                                            } label: {
                                                VStack(alignment: .leading, spacing: 6) {
                                                    PosterImage(urlString: item.vod_pic, baseURL: catBase)
                                                        .aspectRatio(0.72, contentMode: .fit)
                                                        .frame(maxWidth: .infinity)
                                                        .clipped()
                                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                                    Text(item.vod_name).font(.footnote.weight(.medium)).lineLimit(2)
                                                }
                                            }.buttonStyle(.plain)
                                            .contextMenu {
                                                AddToMenuItems(
                                                    moduleId: pair.0.historyModuleId(base: catBase),
                                                    item: Item(id: item.vod_id, title: item.vod_name, poster: item.vod_pic))
                                            }
                                            .longPressHaptic()
                                        }
                                    }
                                }
                            }
                        }
                        ForEach(results, id: \.0.id) { pair in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(pair.0.name).font(.headline)
                                    Spacer()
                                    // 全局搜索每模块只拉第一页，更多进模块内搜索分页续拉；
                                    // 带已提交词，改输入框未提交不串词（P1-2）
                                    NavigationLink("更多") {
                                        ModuleHomeView(module: pair.0, initialKeyword: submittedKeyword)
                                    }
                                    .font(.subheadline)
                                }
                                ForEach(moduleGroups(pair.1), id: \.0) { group in
                                    if moduleGroups(pair.1).count > 1 {
                                        Text(group.0).font(.subheadline.bold())
                                            .foregroundStyle(.secondary)
                                    }
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 14) {
                                        ForEach(group.1) { item in
                                            NavigationLink { ModuleItemDestination(module: pair.0, item: item) } label: {
                                                ItemCard(item: item, module: pair.0,
                                                         baseURL: pair.0.imageBaseURL)
                                            }.buttonStyle(.plain)
                                            .modifier(ItemActionsMenu(module: pair.0, item: item,
                                                                      runningId: $runningItemActionId,
                                                                      onRefresh: { startSearch() }))
                                        }
                                    }
                                }
                            }
                        }
                        if !searching && !hasAnyResult && searched > 0 {
                            Text("没有搜到「\(submittedKeyword)」").foregroundStyle(.secondary)
                        }
                    }.padding(16)
                }
            }
            .navigationTitle("全局搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $keyword, prompt: "搜 TMDB / Emby / 猫源 / 全部模块")
            .onSubmit(of: .search) { startSearch() }
            .onDisappear { cancelSearch() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
    // MARK: 片3-8 最近打开/媒体类型分组
    private var tmdbGroups: [(String, [TMDBItem])] {
        let movies = tmdbResults.filter { !$0.isTV }
        let tvs = tmdbResults.filter { $0.isTV }
        return [("电影", movies), ("剧集", tvs)].filter { !$0.1.isEmpty }
    }
    private func embyGroups(_ items: [EmbyItem]) -> [(String, [EmbyItem])] {
        func label(_ item: EmbyItem) -> String {
            switch item.type {
            case "Movie": return "电影"
            case "Series": return "剧集"
            case "Episode": return "单集"
            default: return item.type ?? "未分类"
            }
        }
        return grouped(items, by: label)
    }
    private func catGroups(_ items: [CatItem]) -> [(String, [CatItem])] {
        func label(_ item: CatItem) -> String {
            let c = item.vod_class ?? ""
            if c.contains("电影") { return "电影" }
            if c.contains("电视剧") || c.contains("剧集") { return "剧集" }
            if c.contains("综艺") { return "综艺" }
            if c.contains("动漫") || c.contains("动画") { return "动漫" }
            return "未分类"
        }
        return grouped(items, by: label)
    }
    private func moduleGroups(_ items: [Item]) -> [(String, [Item])] {
        func label(_ item: Item) -> String {
            if item.isLive == true || item.isLiveContent { return "直播" }
            let t = (item.mediaType ?? item.type ?? "").lowercased()
            if t.contains("tv") || t.contains("series") || t.contains("剧") {
                return "剧集"
            }
            if t.contains("movie") || t.contains("电影") { return "电影" }
            if t.contains("live") || t.contains("直播") { return "直播" }
            return "未分类"
        }
        return grouped(items, by: label)
    }
    /// 按媒体类型分组：固定序 电影/剧集/单集/综艺/动漫/直播/
    /// 其余/未分类，组内保原序，空组不显
    private func grouped<T>(_ items: [T],
                            by label: (T) -> String) -> [(String, [T])] {
        let order = ["电影", "剧集", "单集", "综艺", "动漫", "直播"]
        var buckets: [String: [T]] = [:]
        var extra: [String] = []
        for item in items {
            let key = label(item)
            if buckets[key] == nil, !order.contains(key), key != "未分类" {
                extra.append(key)
            }
            buckets[key, default: []].append(item)
        }
        return (order + extra + ["未分类"]).compactMap { key in
            buckets[key].map { (key, $0) }
        }
    }
    private func tmdbCell(_ item: TMDBItem) -> some View {
        NavigationLink { TMDBDetailView(item: item) } label: {
            VStack(alignment: .leading, spacing: 6) {
                PosterImage(urlString: item.posterURL)
                    .aspectRatio(0.72, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                Text(item.displayTitle).font(.footnote.weight(.medium)).lineLimit(2)
                Text(item.year).font(.caption2).foregroundStyle(.secondary)
            }
        }.buttonStyle(.plain)
        .contextMenu { AddToMenuItems(tmdbItem: item) }
        .longPressHaptic()
    }
    /// 最近打开：历史去重保最新 24 条，按媒体类型分组；
    /// 类型只认记录里真实字段（ref mediaType/type、Emby
    /// ref 类型串、直播标记），认不出落未分类不编造
    private var recentGroups: [(String, [HistoryEntry])] {
        var seen = Set<String>()
        let entries = historyStore.entries.filter { e in
            seen.insert((e.moduleId ?? "") + "|" + (e.itemId ?? e.title))
                .inserted
        }.prefix(24).map { $0 }
        func label(_ e: HistoryEntry) -> String {
            if case .string(let t)? = e.itemRef {
                if t == "Series" { return "剧集" }
                if t == "Movie" { return "电影" }
                if t == "Episode" { return "单集" }
            }
            if case .object(let obj)? = e.itemRef {
                if let v = obj["isLive"]?.stringValue,
                   LiveClassifier.boolValue(v) == true { return "直播" }
                let t = (obj["mediaType"]?.stringValue
                    ?? obj["type"]?.stringValue ?? "").lowercased()
                if t.contains("tv") || t.contains("series") || t.contains("剧") {
                    return "剧集"
                }
                if t.contains("movie") || t.contains("电影") { return "电影" }
                if t.contains("live") || t.contains("直播") { return "直播" }
            }
            if let mid = e.moduleId,
               let m = store.modules.first(where: { $0.id == mid }),
               let ct = m.contentType,
               LiveClassifier.typeIndicatesLive(ct) == true { return "直播" }
            return "未分类"
        }
        return grouped(entries, by: label)
    }
    @ViewBuilder private var recentSection: some View {
        if !recentKeywords.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("最近搜索").font(.headline)
                    Spacer()
                    Button("清空") {
                        recentKeywords = []
                        UserDefaults.standard.removeObject(
                            forKey: "search.recentKeywords.v1")
                    }.font(.caption.bold())
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(recentKeywords, id: \.self) { kw in
                            Button(kw) {
                                keyword = kw
                                startSearch()
                            }
                            .font(.subheadline)
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(Theme.accentSoft, in: Capsule())
                            .overlay(Capsule().stroke(
                                Theme.chipBorder, lineWidth: 1))
                            .foregroundStyle(.primary)
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                }
            }
        }
        if recentGroups.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("最近打开").font(.headline)
                Text("还没有打开记录，搜点什么或先去首页逛逛")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text("最近打开").font(.headline)
                ForEach(recentGroups, id: \.0) { group in
                    if recentGroups.count > 1 {
                        Text(group.0).font(.subheadline.bold())
                            .foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)],
                              spacing: 14) {
                        ForEach(group.1) { e in
                            recentCell(e)
                        }
                    }
                }
            }
        }
    }
    @ViewBuilder private func recentDestination(_ e: HistoryEntry) -> some View {
        if let mid = e.moduleId, mid.hasPrefix("cat|"), let iid = e.itemId {
            if let rec = CatSite.fromHistory(moduleId: mid, currentBase: catBase) {
                CatDetailView(
                    base: rec.base, site: rec.site,
                    item: CatItem(vod_id: iid, vod_name: e.title,
                                  vod_pic: e.poster, vod_remarks: nil,
                                  vod_year: nil, vod_content: nil,
                                  vod_play_from: nil, vod_play_url: nil))
            } else {
                Text("旧记录无来源，重新播放一次即可续播")
                    .foregroundStyle(.secondary)
            }
        } else if let mid = e.moduleId, mid.hasPrefix("emby|"),
                  let iid = e.itemId,
                  let server = embyStore.servers.first(
                      where: { "emby|" + $0.id == mid }) {
            EmbyDetailView(
                server: server,
                item: EmbyItem(Id: iid, Name: e.title,
                               type: { if case .string(let t)? = e.itemRef {
                                   return t }; return nil }()))
        } else if let mid = e.moduleId, let iid = e.itemId,
                  let m = store.modules.first(where: { $0.id == mid }) {
            DetailView(module: m, item: { var it = Item(id: iid, title: e.title, poster: e.poster); it.ref = e.itemRef; return it }())
        } else {
            Text("旧记录无来源，重新播放一次即可续播")
                .foregroundStyle(.secondary)
        }
    }
    private func recentCell(_ e: HistoryEntry) -> some View {
        NavigationLink { recentDestination(e) } label: {
            VStack(alignment: .leading, spacing: 6) {
                PosterImage(
                    urlString: e.poster,
                    module: e.moduleId.flatMap { mid in
                        store.modules.first { $0.id == mid } },
                    baseURL: (e.moduleId?.hasPrefix("cat|") == true)
                        ? catBase : nil)
                    .aspectRatio(0.72, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                Text(e.title).font(.footnote.weight(.medium)).lineLimit(2)
                if let resume = historyStore.resumeInfoText(e) {
                    Text(resume).font(.caption2).foregroundStyle(Theme.accent)
                        .lineLimit(1)
                } else {
                    Text(e.date, style: .relative)
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }.buttonStyle(.plain)
        .contextMenu {
            if let mid = e.moduleId, let iid = e.itemId {
                AddToMenuItems(
                    moduleId: mid,
                    item: { var it = Item(id: iid, title: e.title, poster: e.poster); it.ref = e.itemRef; return it }())
            }
            Button(role: .destructive) {
                historyStore.remove(ids: [e.id])
                AddToFeedback.confirm("已从最近打开移除")
            } label: {
                Label("从最近打开移除", systemImage: "trash")
            }
        }
        .longPressHaptic()
    }
    private func cancelSearch() {
        searchGen += 1
        searchTask?.cancel(); searchTask = nil
        searching = false
    }
    private func startSearch() {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        searchTask?.cancel()
        searchGen += 1; let gen = searchGen
        submittedKeyword = kw
        guard !kw.isEmpty else {
            searching = false; tmdbResults = []; embyResults = []
            catResults = []; results = []; searched = 0; failedSources = []
            return
        }
        recentKeywords = [kw] + recentKeywords.filter { $0 != kw }
        recentKeywords = Array(recentKeywords.prefix(10))
        UserDefaults.standard.set(recentKeywords,
                                  forKey: "search.recentKeywords.v1")
        searchTask = Task { await search(kw: kw, gen: gen) }
    }
    private enum Outcome {
        case tmdb([TMDBItem])
        case emby(EmbyServer, [EmbyItem])
        case cat(CatSite, [CatItem])
        case module(JSModule, [Item])
        case failed(String)
    }
    private struct Job {
        let label: String
        let run: @Sendable () async throws -> Outcome
    }
    // 单源超时竞速：超时抛错记失败，不阻塞其余来源（宿主自身 90s 太长）
    private static func withTimeout<T: Sendable>(
        _ seconds: Double, _ op: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw JSError.message("超时")
            }
            guard let first = try await group.next() else { throw JSError.message("超时") }
            group.cancelAll()
            return first
        }
    }
    private func search(kw: String, gen: Int) async {
        searching = true; searched = 0; failedSources = []
        tmdbResults = []; embyResults = []; catResults = []; results = []
        var jobs: [Job] = []
        // TMDB（有 Key 才搜）
        let tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
        if !tmdbKey.isEmpty {
            jobs.append(Job(label: "TMDB") {
                var comps = URLComponents(string: "https://api.themoviedb.org/3/search/multi")!
                comps.queryItems = [URLQueryItem(name: "api_key", value: tmdbKey),
                                    URLQueryItem(name: "language", value: "zh-CN"),
                                    URLQueryItem(name: "query", value: kw)]
                guard let url = comps.url else { throw JSError.message("TMDB 地址无效") }
                let (data, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    throw JSError.message("TMDB HTTP \(http.statusCode)")
                }
                let items = try JSONDecoder().decode(TMDBResponse.self, from: data).results
                    .filter { $0.media_type == "movie" || $0.media_type == "tv" }
                return .tmdb(items)
            })
        }
        for server in embyStore.servers {
            jobs.append(Job(label: "Emby·\(server.name)") {
                .emby(server, try await EmbyClient(server: server).search(kw))
            })
        }
        // 猫源各站：先拉站表（缓存），拉不到记一路失败不拖死其余
        if !catBase.isEmpty {
            let base = catBase
            if let sites = try? await Self.withTimeout(12, { try await CatClient(base: base).sites() }) {
                for site in sites {
                    jobs.append(Job(label: "猫源·\(site.name)") {
                        let r = try await CatClient(base: base)
                            .search(site: site, keyword: kw, page: 1, timeout: 12)
                        return .cat(site, r.list ?? [])
                    })
                }
            } else {
                failedSources.append("猫源站表")
            }
        }
        for module in store.modules {
            jobs.append(Job(label: module.name) {
                let r: ListResult = try await JSModuleHost(module: module).call(
                    "search", params: ["keyword": kw, "page": 1, "extra": [:]])
                return .module(module, r.items)
            })
        }
        guard gen == searchGen, !Task.isCancelled else { return }
        totalSources = jobs.count
        // 并发上限 5 分批，单源超时 12s，结果按任务序稳定回填
        var outcomes: [Int: Outcome] = [:]
        for batchStart in stride(from: 0, to: jobs.count, by: 5) {
            if Task.isCancelled || gen != searchGen { return }
            let batch = Array(jobs.enumerated())[batchStart..<min(batchStart + 5, jobs.count)]
            await withTaskGroup(of: (Int, Outcome).self) { group in
                for (idx, job) in batch {
                    group.addTask {
                        do {
                            return (idx, try await Self.withTimeout(12, job.run))
                        } catch {
                            return (idx, .failed(job.label))
                        }
                    }
                }
                for await (idx, outcome) in group {
                    outcomes[idx] = outcome
                    if gen == searchGen { searched = outcomes.count; apply(outcomes) } // 逐个回填，快源不等慢源批屏障
                }
            }
            guard gen == searchGen else { return }
            searched = outcomes.count
            apply(outcomes)
        }
        if gen == searchGen { searching = false }
    }
    private func apply(_ outcomes: [Int: Outcome]) {
        var tmdb: [TMDBItem] = []
        var emby: [(EmbyServer, [EmbyItem])] = []
        var cat: [(CatSite, [CatItem])] = []
        var mods: [(JSModule, [Item])] = []
        var failed = failedSources.filter { $0 == "猫源站表" }
        for idx in outcomes.keys.sorted() {
            switch outcomes[idx]! {
            case .tmdb(let items): tmdb = items
            case .emby(let server, let items): if !items.isEmpty { emby.append((server, items)) }
            case .cat(let site, let items): if !items.isEmpty { cat.append((site, items)) }
            case .module(let module, let items): if !items.isEmpty { mods.append((module, items)) }
            case .failed(let label): failed.append(label)
            }
        }
        tmdbResults = tmdb; embyResults = emby; catResults = cat
        results = mods; failedSources = failed
    }
}

// MARK: - Rex 参数/动作声明（P2 声明即设置 UI，1.2.0 片C）
// 声明来源容错解析（运行时片 paramsJSON/actionsJSON 形态未定版前
// UI 侧多形态认）：①JSModule.paramsJSON（数组 / {globalParams,
// modules[].params}）；②JSModule.actionsJSON（{globalActions,
// editActions, modules[].editActions} / 数组作 globalActions）；
// ③configSchemaJSON 里 Rex 形态条目（name+type 属 Rex 类型表或
// 带 enumOptions/belongTo）与旧 configSchema（key+string/boolean/
// select/secret/number/json/url）并存，同名 Rex 声明优先不双显。
// 参数值一律字符串（Rex 口径），存 moduleConfig.<id> 与旧配置同表。
struct RexParamDecl: Identifiable {
    var name: String
    var title: String
    var type: String
    var value: String?
    var description: String?
    var enumOptions: [(value: String, title: String)] = []
    var placeholders: [(value: String, title: String)] = []
    var belongTo: [(paramName: String, values: [String])] = []
    var startPage: Int? = nil
    var id: String { name }
    /// App 注入型：设置页只读展示，不落盘（注入归运行时）
    var isInjected: Bool {
        ["language", "timezone", "userId", "configId"].contains(type)
    }
    /// 注入型当前值（belongTo 判定/只读展示共用）与运行时
    /// compose 注入同源（监工二轮片②-4）：language 取
    /// preferredLanguages 首项、userId/configId 读同一
    /// stableId 落盘键，不再回 nil 视为满足/永久隐藏分叉。
    func injectedValue(moduleId: String) -> String? {
        switch type {
        case "language":
            return Locale.preferredLanguages.first ?? "zh-CN"
        case "timezone": return TimeZone.current.identifier
        case "userId", "configId":
            return RexContract.injectedStableId(
                moduleId: moduleId, type: type)
        default: return nil
        }
    }
    /// Rex 默认值口径：value > 首个 placeholders/enumOptions >
    /// 类型默认（count/offset "0"、page startPage ?? 1、folder "-1"）
    var defaultValue: String {
        if let value { return value }
        switch type {
        case "input": return placeholders.first?.value ?? ""
        case "enumeration": return enumOptions.first?.value ?? ""
        case "count", "offset": return "0"
        case "page": return String(startPage ?? 1)
        case "folder": return "-1"
        default: return ""
        }
    }
}
struct RexActionDecl: Identifiable {
    var id: String
    var title: String
    var functionName: String
    var entryId: String? = nil
}
enum RexDeclParser {
    static let rexTypes: Set<String> = [
        "input", "enumeration", "password", "language", "page",
        "count", "offset", "folder", "constant", "timezone",
        "userId", "configId",
    ]
    static func stringify(_ v: Any?) -> String? {
        guard let v, !(v is NSNull) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber {
            // JSON bool 桥成 NSNumber 后 stringValue 是 "1"/"0"，
            // 与表单/已存 "true"/"false" 对不上（belongTo
            // value:[true] 永不命中）；bool 型归一真值串
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        }
        return nil
    }
    /// 空/纯空白标题回落：声明 title="" 时 Section/按钮空白
    /// 无从点选，回落 name/id/functionName
    static func nonEmptyTitle(_ raw: String?, fallback: String) -> String {
        let t = (raw ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        return t.isEmpty ? fallback : t
    }
    private static func json(_ raw: String?) -> Any? {
        guard let raw, !raw.isEmpty,
              let data = raw.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
    private static func options(_ raw: Any?) -> [(value: String, title: String)] {
        guard let arr = raw as? [Any] else { return [] }
        // 同 value 重复选项去重保首条：Picker tag 重复身份冲突
        var seen = Set<String>()
        return arr.compactMap { el in
            if let s = el as? String {
                return (s, s.isEmpty ? "（空）" : s)
            }
            guard let o = el as? [String: Any],
                  let v = stringify(o["value"]) ?? stringify(o["v"])
            else { return nil }
            let t = nonEmptyTitle(
                stringify(o["title"]) ?? stringify(o["name"])
                    ?? stringify(o["n"]), fallback: v)
            return (v, t)
        }.filter { seen.insert($0.value).inserted }
    }
    private static func param(_ o: [String: Any]) -> RexParamDecl? {
        // name trim 后判空：纯空白 name 旧版放行成 id=" " 的
        // 幽灵字段，落盘键也带空格运行时读不到
        guard let rawName = stringify(o["name"]) ?? stringify(o["key"]),
              let type = stringify(o["type"]), rexTypes.contains(type)
        else { return nil }
        let name = rawName.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        var belong: [(paramName: String, values: [String])] = []
        let rawBelong = o["belongTo"]
        let belongList: [[String: Any]]
        if let d = rawBelong as? [String: Any] { belongList = [d] }
        else if let a = rawBelong as? [[String: Any]] { belongList = a }
        else { belongList = [] }
        for b in belongList {
            guard let rawPn = stringify(b["paramName"])
                    ?? stringify(b["name"])
            else { continue }
            let pn = rawPn.trimmingCharacters(
                in: .whitespacesAndNewlines)
            // 自引用条件恒真/恒假都无意义，丢弃不堵死字段
            guard !pn.isEmpty, pn != name else { continue }
            let vals: [String]
            if let arr = b["value"] as? [Any] {
                vals = arr.compactMap { stringify($0) }
            } else if let one = stringify(b["value"]) {
                vals = [one]
            } else { vals = [] }
            if !vals.isEmpty { belong.append((pn, vals)) }
        }
        return RexParamDecl(
            name: name,
            title: nonEmptyTitle(stringify(o["title"]), fallback: name),
            type: type,
            value: stringify(o["value"]),
            description: stringify(o["description"]),
            enumOptions: options(o["enumOptions"] ?? o["options"]),
            placeholders: options(o["placeholders"]),
            belongTo: belong,
            // startPage 钳 0...100000：非法大值喂 Stepper
            // range lo...100000 直接崩（lo>hi）
            startPage: (o["startPage"] as? NSNumber).map {
                min(max($0.intValue, 0), 100000)
            })
    }
    private static func params(from raw: Any?) -> [RexParamDecl] {
        if let arr = raw as? [[String: Any]] {
            return arr.compactMap { param($0) }
        }
        guard let dict = raw as? [String: Any] else { return [] }
        var out = params(from: dict["globalParams"])
        if let mods = dict["modules"] as? [[String: Any]] {
            for m in mods { out += params(from: m["params"]) }
        }
        out += params(from: dict["params"])
        return out
    }
    // 声明解析缓存：params/actions 被 body 反复读（配置页
    // rexVisible 逐字段、诊断台、菜单），旧版每次全量
    // JSONSerialization 重解析，字段多时 O(n²) 卡顿。键=
    // 模块 id+版本+三份声明串长度/哈希，声明变版自动失效；
    // 上限 96 条整表清，防长跑膨胀。
    private static let cacheLock = NSLock()
    private static var paramsCache: [String: [RexParamDecl]] = [:]
    private static var actionsCache: [String: [RexActionDecl]] = [:]
    private static var configUICache: [String: Bool] = [:]
    private static func cacheKey(module: JSModule) -> String {
        func sig(_ raw: String?) -> String {
            guard let raw else { return "-" }
            return "\(raw.count).\(raw.hashValue)"
        }
        return [module.id, module.version, sig(module.paramsJSON),
                sig(module.actionsJSON),
                sig(module.configSchemaJSON)].joined(separator: "|")
    }
    static func params(module: JSModule) -> [RexParamDecl] {
        let key = cacheKey(module: module)
        cacheLock.lock()
        if let hit = paramsCache[key] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()
        var out = params(from: json(module.paramsJSON))
        out += params(from: json(module.actionsJSON))
        // configSchemaJSON 里 Rex 形态条目（旧 configSchema 条目
        // type 不在 Rex 表内，param() 自动滤掉，两套并存）
        out += params(from: json(module.configSchemaJSON))
        var seen = Set<String>()
        let result = out.filter { seen.insert($0.name).inserted }
        cacheLock.lock()
        if paramsCache.count >= 96 { paramsCache.removeAll() }
        paramsCache[key] = result
        cacheLock.unlock()
        return result
    }
    /// 配置入口门控单源：Rex-only 模块（只有 paramsJSON/
    /// actionsJSON 声明、无 configSchemaJSON）也要有入口；
    /// 三处皆空的模块不挂空配置页。
    static func hasConfigUI(module: JSModule) -> Bool {
        let key = cacheKey(module: module)
        cacheLock.lock()
        if let hit = configUICache[key] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()
        var result = !params(module: module).isEmpty
            || !actions(module: module,
                        kind: "globalActions").isEmpty
        if !result, let raw = module.configSchemaJSON,
           let arr = json(raw) as? [[String: Any]] {
            result = arr.contains {
                !(stringify($0["key"]) ?? "")
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty
            }
        }
        cacheLock.lock()
        if configUICache.count >= 96 { configUICache.removeAll() }
        configUICache[key] = result
        cacheLock.unlock()
        return result
    }
    private static func action(_ o: [String: Any],
                               entryId: String? = nil) -> RexActionDecl? {
        guard let rawFn = stringify(o["functionName"]) else {
            return nil
        }
        let fn = rawFn.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !fn.isEmpty else { return nil }
        let rawId = (stringify(o["id"]) ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        let aid = rawId.isEmpty ? fn : rawId
        return RexActionDecl(
            id: aid,
            title: nonEmptyTitle(stringify(o["title"]), fallback: aid),
            functionName: fn, entryId: entryId)
    }
    private static func actions(from raw: Any?, kind: String) -> [RexActionDecl] {
        if let arr = raw as? [[String: Any]] {
            // 裸数组只认作 globalActions（editActions 须带入口归属）
            return kind == "globalActions" ? arr.compactMap { action($0) } : []
        }
        guard let dict = raw as? [String: Any] else { return [] }
        var out: [RexActionDecl] = []
        if let arr = dict[kind] as? [[String: Any]] {
            out += arr.compactMap { action($0) }
        }
        if kind == "editActions",
           let mods = dict["modules"] as? [[String: Any]] {
            for m in mods {
                let eid = stringify(m["id"])
                if let arr = m["editActions"] as? [[String: Any]] {
                    out += arr.compactMap { action($0, entryId: eid) }
                }
            }
        }
        return out
    }
    static func actions(module: JSModule, kind: String) -> [RexActionDecl] {
        let key = cacheKey(module: module) + "|" + kind
        cacheLock.lock()
        if let hit = actionsCache[key] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()
        var out = actions(from: json(module.actionsJSON), kind: kind)
        out += actions(from: json(module.paramsJSON), kind: kind)
        out += actions(from: json(module.configSchemaJSON), kind: kind)
        // 按 id 去重保首条：同 id 异 functionName 旧版双留，
        // ForEach 身份（id）重复致按钮串位；actionId 本就
        // 须唯一，重复声明以首条为准
        var seen = Set<String>()
        let result = out.filter { seen.insert($0.id).inserted }
        cacheLock.lock()
        if actionsCache.count >= 96 { actionsCache.removeAll() }
        actionsCache[key] = result
        cacheLock.unlock()
        return result
    }
    /// 条目 actions（长按菜单，R-65）：优先读 Item 顶层 actions
    /// （Models 片 ItemAction 落点，id/title/functionName），顶层
    /// 缺失/全无 functionName 才兜底旧 ref 对象内 actions 数组，
    /// 两路同 RexActionDecl 口径。
    static func itemActions(item: Item) -> [RexActionDecl] {
        var seen = Set<String>()
        let top = (item.actions ?? [])
            .compactMap { a -> RexActionDecl? in
                let fn = a.functionName.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                guard !fn.isEmpty else { return nil }
                let rawId = a.id.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                let aid = rawId.isEmpty ? fn : rawId
                return RexActionDecl(
                    id: aid,
                    title: nonEmptyTitle(a.title, fallback: aid),
                    functionName: fn)
            }
            .filter { seen.insert($0.id).inserted }
        if !top.isEmpty { return top }
        guard let ref = item.ref,
              let dict = ref.foundation as? [String: Any],
              let arr = dict["actions"] as? [[String: Any]]
        else { return [] }
        var seenRef = Set<String>()
        return arr.compactMap { action($0) }
            .filter { seenRef.insert($0.id).inserted }
    }
    /// 已保存全局参数（字符串化）：动作回调与 belongTo 判定共用
    static func savedParams(module: JSModule) -> [String: String] {
        let saved = UserDefaults.standard
            .dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
        var out: [String: String] = [:]
        for (k, v) in saved { if let s = stringify(v) { out[k] = s } }
        return out
    }
}

// MARK: - 模块诊断记录（最近错误/请求日志，UI 侧落盘）
// 数据来自本机真实调用（动作运行/首页分区拉取失败）；运行时片
// 若提供请求日志通道，写入同一键即可在诊断台展示。无记录明说无。
enum ModuleDiagStore {
    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: Date())
    }
    static func recordError(moduleId: String, message: String) {
        UserDefaults.standard.set(
            "\(stamp()) \(JSModuleHost.sanitizeError(message))",
            forKey: "moduleDiag.lastError.\(moduleId)")
    }
    static func recordRequest(moduleId: String, line: String) {
        let key = "moduleDiag.requestLog.\(moduleId)"
        var log = UserDefaults.standard.stringArray(forKey: key) ?? []
        log.insert("\(stamp()) \(line)", at: 0)
        UserDefaults.standard.set(Array(log.prefix(20)), forKey: key)
    }
    static func lastError(moduleId: String) -> String? {
        UserDefaults.standard.string(forKey: "moduleDiag.lastError.\(moduleId)")
    }
    static func requestLog(moduleId: String) -> [String] {
        UserDefaults.standard.stringArray(
            forKey: "moduleDiag.requestLog.\(moduleId)") ?? []
    }
    // 运行时 console.log 专用键（片② F7 写、片⑤集成读）：
    // requestLog 里亦有 console 前缀行，此处整表直读不截断
    static func consoleLog(moduleId: String) -> [String] {
        UserDefaults.standard.stringArray(
            forKey: "moduleDiag.consoleLog.\(moduleId)") ?? []
    }
    // 导入 Validator 诊断（ModuleStore.commitContract 落键）；
    // 无键回 nil，诊断台回退现算 contractDiagnostics
    static func contractDiagnostics(moduleId: String) -> [String]? {
        UserDefaults.standard.stringArray(
            forKey: "moduleDiag.contract.\(moduleId)")
    }
}

// MARK: - Rex 三档按钮运行器（global/edit/条目 actions/网页回调共用）
// 回调走 JSModuleHost.callAction canonical 入口：参数=已保存全局
// 参数（全字符串）+ moduleId/actionId（+条目 itemId/分区 entryId；
// 网页回调另补 callbackUrl 与 query 包装、query 键平铺兼容）。
// 返回 {message, refresh, globalParams, openUrl, callbackAction}：
// globalParams 回写与 refresh/globalParams 清结果缓存归 callAction
// 内部（旧版走 host.call 裸通道两样都不做，refresh 是假刷新）；
// 本片处理 message toast、openUrl 只开 http(s)（带 callbackAction
// 时附 callback 回调参数）、refresh 失效首页分区新鲜表+发
// MerlinModuleRefresh 通知分区真重拉+交调用方 onRefresh。
// 函数不存在/抛错进 toast+诊断记录，不静默。
enum RexActionRunner {
    /// refresh 通知：userInfo["moduleId"] 指定模块，首页分区收到
    /// 同模块即 force 重拉（设置/编排页 behind 的分区也真刷新，
    /// 不只靠调用方 onRefresh 一条路）
    static let refreshNotification =
        Notification.Name("MerlinModuleRefresh")
    @MainActor
    static func run(module: JSModule, action: RexActionDecl,
                    extra: [String: String] = [:],
                    onRefresh: (() -> Void)? = nil) async {
        var params: [String: Any] = [:]
        for (k, v) in RexDeclParser.savedParams(module: module) {
            params[k] = v
        }
        params["moduleId"] = module.id
        params["actionId"] = action.id
        if let entryId = action.entryId { params["entryId"] = entryId }
        for (k, v) in extra { params[k] = v }
        await execute(module: module, functionName: action.functionName,
                      actionId: action.id, title: action.title,
                      params: params, onRefresh: onRefresh)
    }
    /// 网页回调（merlin://module-callback）同 runner：params 补
    /// moduleId/actionId/callbackUrl/query 包装，返回的
    /// message/openUrl/refresh 与三档按钮同口径；回调内再
    /// openWebView 的宿主门禁在 JSModuleHost，呈现走
    /// ModuleWebPresenter 叠最上层。
    @MainActor
    static func runCallback(module: JSModule, functionName: String,
                            query: [String: String],
                            callbackUrl: String) async {
        // 保留键剔除（监工片②三轮 F2）：网页 query 是外部
        // 输入，只覆盖 moduleId/actionId 不够——itemId/
        // entryId 注入会让运行时误判条目/edit 动作、夺
        // 全局上下文或冒用入口参数。savedParams 与 query
        // 先剔除全部保留键，宿主再写自己的值；params
        // ["query"] 同样只带清洗后的 query。entryId/
        // itemId 回调宿主不写，保持缺席。
        let reservedKeys: Set<String> = [
            "moduleId", "actionId", "entryId", "itemId",
            "callbackUrl", "query",
        ]
        let cleanQuery = query.filter {
            !reservedKeys.contains($0.key)
        }
        var params: [String: Any] = [:]
        for (k, v) in RexDeclParser.savedParams(module: module)
        where !reservedKeys.contains(k) {
            params[k] = v
        }
        for (k, v) in cleanQuery { params[k] = v }
        params["moduleId"] = module.id
        // actionId 传已声明 globalActions 的精确 id（监工二轮
        // 片②-3）：运行时仅精确 id 认全局上下文，传
        // functionName 会被同名冒用防线拒开 openWebView/alert；
        // 查不到声明时传 functionName，运行时按非全局执行
        let actionId = RexDeclParser.actions(
            module: module, kind: "globalActions")
            .first { $0.functionName == functionName }?.id
            ?? functionName
        params["actionId"] = actionId
        params["callbackUrl"] = callbackUrl
        params["query"] = cleanQuery
        await execute(module: module, functionName: functionName,
                      actionId: actionId, title: "模块回调",
                      params: params, onRefresh: nil)
    }
    @MainActor
    private static func execute(module: JSModule, functionName: String,
                                actionId: String, title: String,
                                params: [String: Any],
                                onRefresh: (() -> Void)?) async {
        ModuleDiagStore.recordRequest(
            moduleId: module.id,
            line: "action \(functionName) (\(actionId))")
        do {
            let outcome = try await JSModuleHost(module: module)
                .callAction(functionName: functionName, params: params)
            // openUrl 失败不静默：地址不支持/系统打不开都记
            // 诊断并并入最终 toast（旧版 if-let 失败整段跳过，
            // 还被 message toast 盖掉，用户以为已打开）
            var openFailure: String?
            if let raw = outcome.openUrl,
               !raw.trimmingCharacters(
                   in: .whitespacesAndNewlines).isEmpty {
                if let url = Self.openURL(
                        raw: raw, moduleId: module.id,
                        callbackAction: outcome.callbackAction) {
                    if await !UIApplication.shared.open(url) {
                        openFailure = "链接打开失败（系统无可打开的应用）"
                    }
                } else {
                    openFailure = "openUrl 不支持（只许带 host、"
                        + "无账密的 http/https）"
                }
                if let openFailure {
                    ModuleDiagStore.recordError(
                        moduleId: module.id, message: openFailure)
                }
            }
            if outcome.refresh {
                // callAction 已清声明式结果缓存；此处再失效首页
                // 分区新鲜表并通知在屏分区 force 重拉（force 拉
                // 传 forceRefresh:true 且空结果也替换），调用方
                // onRefresh 同步触发，三路有一路活即真刷新
                ModuleHomeSectionView.invalidateFreshness(
                    moduleId: module.id)
                NotificationCenter.default.post(
                    name: refreshNotification, object: nil,
                    userInfo: ["moduleId": module.id])
                onRefresh?()
            }
            if let openFailure {
                toast(outcome.message.map { "\($0)；\(openFailure)" }
                    ?? "「\(title)」\(openFailure)")
            } else {
                toast(outcome.message ?? "「\(title)」已执行")
            }
        } catch {
            let msg = JSModuleHost.sanitizeError(error.localizedDescription)
            ModuleDiagStore.recordError(moduleId: module.id, message: msg)
            toast("「\(title)」失败：\(msg)")
        }
    }
    /// openUrl 只开带 host、无账密的 http(s)；带 callbackAction
    /// 时附 callback=merlin:// 回调参数（与 openWebView 同口径），
    /// 网页跳回后走 handleModuleCallback 同 runner。
    private static func openURL(raw: String, moduleId: String,
                                callbackAction: String?) -> URL? {
        guard var comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty,
              comps.user == nil, comps.password == nil else { return nil }
        if let callbackAction, !callbackAction.isEmpty {
            // App 生成 callback 覆盖模块预置 callback 参数
            // （与 openWebView 宿主同口径，预置值不许冒充）
            var items = (comps.queryItems ?? [])
                .filter { $0.name != "callback" }
            items.append(URLQueryItem(
                name: "callback",
                value: RexContract.callbackURL(
                    moduleId: moduleId, action: callbackAction)))
            comps.queryItems = items
        }
        return comps.url
    }
    @MainActor
    static func toast(_ text: String) {
        NotificationCenter.default.post(
            name: Notification.Name("MerlinToast"), object: text)
    }
}

// MARK: - 模块诊断台（字段存在性/最近错误/请求日志）
// 只展示本机已有状态：声明字段有无、已保存配置键名（值不展示，
// 防密钥上屏）、最近错误与请求日志（无记录明说无数据不编造）。
struct ModuleDiagnosticsView: View {
    let module: JSModule
    private var rexParams: [RexParamDecl] { RexDeclParser.params(module: module) }
    private var globalActions: [RexActionDecl] {
        RexDeclParser.actions(module: module, kind: "globalActions")
    }
    private var editActions: [RexActionDecl] {
        RexDeclParser.actions(module: module, kind: "editActions")
    }
    private var legacyFieldCount: Int {
        guard let json = module.configSchemaJSON,
              let arr = (try? JSONSerialization.jsonObject(
                with: Data(json.utf8))) as? [[String: Any]]
        else { return 0 }
        let rexNames = Set(rexParams.map { $0.name })
        return arr.filter {
            RexDeclParser.stringify($0["key"]).map { !rexNames.contains($0) }
                ?? true
        }.count
    }
    var body: some View {
        List {
            Section("模块") {
                diagRow("名称", module.displayName(
                    language: Locale.current.identifier))
                diagRow("id", module.id)
                diagRow("版本", module.version)
                diagRow("requiredVersion", module.requiredVersion ?? "未声明")
                diagRow("contentType", module.contentType ?? "未声明")
                diagRow("来源", module.sourceURL
                    .flatMap { URL(string: $0)?.host } ?? "本地导入")
                diagRow("capabilities",
                        module.capabilities?.joined(separator: ", ") ?? "未声明")
                diagRow("env", module.envPaths?.joined(separator: ", ") ?? "未声明")
                diagRow("readme", (module.readme?.isEmpty == false) ? "有" : "无")
            }
            Section("声明字段") {
                diagRow("Rex 参数声明", rexParams.isEmpty
                    ? "无" : rexParams.map { "\($0.name)(\($0.type))" }
                        .joined(separator: ", "))
                diagRow("旧 configSchema 字段",
                        legacyFieldCount > 0 ? "\(legacyFieldCount) 个" : "无")
                diagRow("globalActions", globalActions.isEmpty
                    ? "无" : globalActions.map { $0.title }.joined(separator: ", "))
                diagRow("editActions", editActions.isEmpty
                    ? "无" : editActions.map { $0.title }.joined(separator: ", "))
                let savedKeys = (UserDefaults.standard
                    .dictionary(forKey: "moduleConfig.\(module.id)") ?? [:])
                    .keys.sorted()
                diagRow("已保存配置键", savedKeys.isEmpty
                    ? "无" : savedKeys.joined(separator: ", "))
            }
            Section("契约诊断") {
                // 导入落键优先（Validator 结果），无键现算；
                // 旧 Hamo 无 Rex 声明两路皆空明说无
                let stored = ModuleDiagStore.contractDiagnostics(
                    moduleId: module.id)
                let lines = stored ?? module.contractDiagnostics
                    .map { "\($0.field)：\($0.issue)" }
                if lines.isEmpty {
                    Text("无（声明校验通过或旧形态模块）")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.footnote).foregroundStyle(.orange)
                    }
                }
            }
            Section("最近错误") {
                if let err = ModuleDiagStore.lastError(moduleId: module.id) {
                    Text(err).font(.footnote).foregroundStyle(.orange)
                } else {
                    Text("无记录（本机尚未捕获该模块错误）")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("console 日志") {
                let log = ModuleDiagStore.consoleLog(moduleId: module.id)
                if log.isEmpty {
                    Text("无数据（模块尚未 console.log 或未运行）")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section("请求日志") {
                let log = ModuleDiagStore.requestLog(moduleId: module.id)
                if log.isEmpty {
                    Text("无数据（运行时未提供请求日志，本机仅记录动作调用）")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("\(module.name) 诊断")
        .navigationBarTitleDisplayMode(.inline)
    }
    private func diagRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
                .frame(width: 110, alignment: .leading)
            Text(value).font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - 模块配置（configSchema 表单）
struct ModuleConfigView: View {
    let module: JSModule
    @Environment(\.dismiss) var dismiss
    @State private var values: [String: String] = [:]
    @State private var bools: [String: Bool] = [:]
    // Rex 参数声明表单态：值全字符串；只落盘用户改过/已保存过的，
    // 未动过的默认值不 pin 死（声明改版默认值还能跟随）
    @State private var rexValues: [String: String] = [:]
    @State private var rexEdited: Set<String> = []
    @State private var editedFieldKeys: Set<String> = []
    @State private var didLoad = false
    @State private var runningActionId: String? = nil
    private var rexParams: [RexParamDecl] { RexDeclParser.params(module: module) }
    private var globalActions: [RexActionDecl] {
        RexDeclParser.actions(module: module, kind: "globalActions")
    }
    /// belongTo 条件显隐：全部条件满足才显示。当前值解析：
    /// 注入型取与运行时同源注入值（language/timezone 本机、
    /// userId/configId 读 stableId，片②-4）；未声明参数条件
    /// 无从判定不堵死字段（视为满足）；其余表单值/默认，
    /// trim 后与条件值比（input 带空格不误判）。
    private func rexVisible(_ p: RexParamDecl) -> Bool {
        let decls = rexParams
        return p.belongTo.allSatisfy { cond in
            guard let decl = decls.first(where: {
                $0.name == cond.paramName }) else { return true }
            let cur: String
            if decl.isInjected {
                guard let injected = decl.injectedValue(
                    moduleId: module.id) else {
                    return true
                }
                cur = injected
            } else {
                cur = rexValues[cond.paramName] ?? decl.defaultValue
            }
            let trimmed = cur.trimmingCharacters(
                in: .whitespacesAndNewlines)
            return cond.values.contains(cur)
                || cond.values.contains(trimmed)
        }
    }
    private func rexBinding(_ p: RexParamDecl) -> Binding<String> {
        Binding(get: { rexValues[p.name] ?? p.defaultValue },
                set: { rexValues[p.name] = $0; rexEdited.insert(p.name) })
    }
    private struct Field: Identifiable {
        var key: String; var title: String; var type: String
        var placeholder: String?; var options: [String]
        var defaultValue: String?; var required: Bool
        var id: String { key }
    }
    private var fields: [Field] {
        guard let json = module.configSchemaJSON,
              let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
        else { return [] }
        let rexNames = Set(rexParams.map { $0.name })
        var seenKeys = Set<String>()
        return arr.compactMap { o in
            // key trim+去重：重复 key 旧版 ForEach 身份冲突
            // 双行串值，纯空白 key 成幽灵字段
            guard let rawKey = o["key"] as? String else { return nil }
            let key = rawKey.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !key.isEmpty, !rexNames.contains(key),
                  seenKeys.insert(key).inserted else { return nil }
            var seenOpts = Set<String>()
            let opts = ((o["options"] as? [Any]) ?? [])
                .compactMap { RexDeclParser.stringify($0) }
                .filter { seenOpts.insert($0).inserted }
            return Field(key: key,
                         title: RexDeclParser.nonEmptyTitle(
                             o["title"] as? String, fallback: key),
                         type: (o["type"] as? String) ?? "string",
                         placeholder: o["placeholder"] as? String, options: opts,
                         defaultValue: o["default"].flatMap { v -> String? in
                             if let str = v as? String { return str }
                             if let data = try? JSONSerialization.data(withJSONObject: v) {
                                 return String(data: data, encoding: .utf8)
                             }
                             return "\(v)"
                         },
                         required: (o["required"] as? Bool) ?? false)
        }
    }
    /// 逐字段格式校验（P1-11）：旧版 number/json 解析失败静默丢弃、
    /// 保存无条件关闭，用户以为存上了。空值=不写（必填另判）。
    private func fieldError(_ f: Field) -> String? {
        // select 有效值=表单值/首选项（Picker 显示首选项但
        // values 未落时旧版按空判必填，保存钮永久禁用堵死）
        let effective = f.type == "select"
            ? (values[f.key] ?? f.options.first ?? "")
            : (values[f.key] ?? "")
        let raw = effective.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if f.required, f.type != "boolean", raw.isEmpty {
            return "「\(f.title)」为必填项"
        }
        guard !raw.isEmpty else { return nil }
        switch f.type {
        case "number":
            guard let n = Double(raw), n.isFinite else {
                return "「\(f.title)」须填数字（当前：\(raw)）"
            }
        case "json":
            guard let data = raw.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) != nil else {
                return "「\(f.title)」不是合法 JSON"
            }
        case "select":
            // 不再以选项表成员资格堵保存：已存旧值不在新选项
            // 表时 Picker 保留该值一行供改选，保存保留原值
            // 不堵死（旧版必填+旧值双堵无路可走）
            break
        case "url":
            guard let u = URL(string: raw), ["http", "https"].contains(u.scheme ?? ""),
                  u.host != nil else {
                return "「\(f.title)」须填 http(s):// 地址"
            }
        default:
            break
        }
        return nil
    }
    private var firstError: String? { fields.lazy.compactMap { fieldError($0) }.first }
    var body: some View {
        NavigationStack {
            Form {
                if fields.isEmpty && rexParams.isEmpty && globalActions.isEmpty {
                    Text("该模块没有可配置项").foregroundStyle(.secondary)
                }
                // Rex 参数声明即设置 UI（R-30…R-38）：类型表全量、
                // belongTo 显隐、enumOptions/placeholders、description
                ForEach(rexParams.filter { rexVisible($0) }) { p in
                    Section(p.title) {
                        rexField(p)
                        if let desc = p.description, !desc.isEmpty {
                            Text(desc).font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(fields) { f in
                    Section(f.title) {
                        switch f.type {
                        case "boolean":
                            Toggle(f.title, isOn: Binding(
                                get: { bools[f.key] ?? false },
                                set: {
                                    bools[f.key] = $0
                                    editedFieldKeys.insert(f.key)
                                }))
                        case "select" where !f.options.isEmpty:
                            Picker(f.title, selection: Binding(
                                get: { values[f.key] ?? f.options.first ?? "" },
                                set: {
                                    values[f.key] = $0
                                    editedFieldKeys.insert(f.key)
                                })) {
                                ForEach(f.options, id: \.self) {
                                    Text($0.isEmpty ? "（空）" : $0)
                                        .tag($0)
                                }
                                // 已存值不在选项表：保留一行，
                                // 不静默改值也不堵保存
                                if let cur = values[f.key],
                                   !f.options.contains(cur) {
                                    Text(cur).tag(cur)
                                }
                            }
                        case "secret":
                            SecureField(f.placeholder ?? f.title, text: Binding(
                                get: { values[f.key] ?? "" },
                                set: {
                                    values[f.key] = $0
                                    editedFieldKeys.insert(f.key)
                                }))
                        default:
                            // select 无选项退化文本框（旧版空
                            // Picker 必填时保存永久堵死）
                            TextField(f.placeholder ?? f.title, text: Binding(
                                get: { values[f.key] ?? "" },
                                set: {
                                    values[f.key] = $0
                                    editedFieldKeys.insert(f.key)
                                }))
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                        if let err = fieldError(f) {
                            Text(err).font(.footnote).foregroundStyle(.red)
                        }
                    }
                }
                if let firstError {
                    Text(firstError).font(.footnote).foregroundStyle(.red)
                }
                // globalActions（R-66）：模块设置页动作按钮，回调
                // 收全局参数+moduleId+actionId，返回 message/globalParams
                if !globalActions.isEmpty {
                    Section("模块操作") {
                        ForEach(globalActions) { action in
                            Button {
                                guard runningActionId == nil else { return }
                                // 动作吃当前表单值：先落盘再跑
                                // （runner 读已保存参数，旧版未保存
                                // 编辑被动作忽略吃旧值）；校验不过
                                // 明说不跑
                                guard persist() else {
                                    RexActionRunner.toast(
                                        firstError ?? "配置校验未通过")
                                    return
                                }
                                // 落盘即失效三件（与 save 共用
                                // 单源）：动作不回 refresh 时
                                // 分区/结果缓存也不留旧参数数据
                                invalidateAfterConfigPersist()
                                runningActionId = action.id
                                Task {
                                    await RexActionRunner.run(
                                        module: module, action: action,
                                        onRefresh: {
                                            ModuleHomeSectionView
                                                .invalidateFreshness(
                                                    moduleId: module.id)
                                            load(preserveEdits: true)
                                        })
                                    runningActionId = nil
                                    // 回写 globalParams 后重读，
                                    // 但不冲用户未保存编辑
                                    load(preserveEdits: true)
                                }
                            } label: {
                                HStack {
                                    Text(action.title)
                                    Spacer()
                                    if runningActionId == action.id {
                                        ProgressView().controlSize(.small)
                                    }
                                }
                            }
                            .disabled(runningActionId != nil)
                        }
                    }
                }
                Section {
                    NavigationLink {
                        ModuleDiagnosticsView(module: module)
                    } label: {
                        Label("模块诊断", systemImage: "stethoscope")
                    }
                }
                Button("保存配置") { if save() { dismiss() } }
                    .disabled(firstError != nil)
            }
            .navigationTitle("\(module.name) 配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            // 首次全量载入；之后 onAppear（诊断页返回等）
            // 保编辑重读，不冲未保存输入
            .onAppear { load(preserveEdits: didLoad) }
        }
    }

    /// Rex 参数类型表渲染（R-31）：input/enumeration/password/
    /// language/page/count/offset/folder/constant + 注入型只读。
    /// password 文档删行客户端未证（R-39）：Merlin 自家保留密码框，
    /// 不声称 Rex 兼容。
    @ViewBuilder
    private func rexField(_ p: RexParamDecl) -> some View {
        switch p.type {
        case "enumeration":
            let opts = p.enumOptions
            let cur = rexValues[p.name] ?? p.defaultValue
            Picker(p.title, selection: rexBinding(p)) {
                ForEach(Array(opts.enumerated()), id: \.offset) { _, opt in
                    Text(opt.title).tag(opt.value)
                }
                // 已保存值不在选项表内：保留为一项，不静默改值
                if !opts.contains(where: { $0.value == cur }), !cur.isEmpty {
                    Text(cur).tag(cur)
                }
            }
        case "password":
            SecureField(p.placeholders.first?.title ?? p.title,
                        text: rexBinding(p))
        case "constant":
            HStack {
                Text(p.title).foregroundStyle(.secondary)
                Spacer()
                Text(p.value ?? "").foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        case "language", "timezone", "userId", "configId":
            HStack {
                Text(p.title).foregroundStyle(.secondary)
                Spacer()
                Text(p.type == "language" ? Locale.current.identifier
                     : p.type == "timezone" ? TimeZone.current.identifier
                     : "由 App 注入")
                    .foregroundStyle(.secondary).font(.footnote)
            }
        case "page", "count", "offset":
            // range 合法化：startPage 已钳 0...100000，此处
            // lo/hi 再钳一遍，存量值越界/非数字钳回区间
            // （旧版 lo>100000 时 lo...100000 直接崩）
            let lo = min(max(p.type == "page"
                ? (p.startPage ?? 1) : 0, 0), 100000)
            let hi = max(lo, 100000)
            let current = min(max(
                Int((rexValues[p.name] ?? p.defaultValue)
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)) ?? lo,
                lo), hi)
            Stepper(value: Binding(
                get: { current },
                set: {
                    rexValues[p.name] = String(min(max($0, lo), hi))
                    rexEdited.insert(p.name)
                }), in: lo...hi) {
                HStack {
                    Text(p.title)
                    Spacer()
                    Text(String(current))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
            }
        case "folder":
            TextField(p.placeholders.first?.title ?? "文件夹 id（-1 为根）",
                      text: rexBinding(p))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(.numbersAndPunctuation)
        default: // input
            TextField(p.placeholders.first?.title ?? p.title,
                      text: rexBinding(p))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if p.placeholders.count > 1 {
                Menu("预设值") {
                    ForEach(Array(p.placeholders.enumerated()),
                            id: \.offset) { _, preset in
                        Button(preset.title) {
                            rexValues[p.name] = preset.value
                            rexEdited.insert(p.name)
                        }
                    }
                }
                .font(.footnote)
            }
        }
    }
    /// 载入已保存值。preserveEdits=true 时只更新未编辑
    /// 字段：动作回写/onAppear 重读不冲用户未保存输入
    /// （旧版 load() 全量覆盖，编辑中途被冲且 rexEdited
    /// 残留，保存把旧编辑标记写成重读值）。
    private func load(preserveEdits: Bool = false) {
        let saved = UserDefaults.standard.dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
        if !preserveEdits {
            rexEdited = []
            editedFieldKeys = []
        }
        for p in rexParams where !p.isInjected {
            if preserveEdits, rexEdited.contains(p.name) { continue }
            rexValues[p.name] = RexDeclParser.stringify(saved[p.name])
                ?? p.defaultValue
        }
        for f in fields {
            if preserveEdits, editedFieldKeys.contains(f.key) {
                continue
            }
            if f.type == "boolean" {
                bools[f.key] = (saved[f.key] as? Bool) ?? (f.defaultValue == "true" || f.defaultValue == "1")
            } else if let v = saved[f.key] {
                if f.type == "json", !(v is String),
                   let data = try? JSONSerialization.data(withJSONObject: v),
                   let str = String(data: data, encoding: .utf8) {
                    values[f.key] = str
                } else {
                    values[f.key] = RexDeclParser.stringify(v)
                        ?? "\(v)"
                }
            } else if f.type == "select", !f.options.isEmpty {
                // select 默认落表单：Picker 显示值与保存值
                // 一致，必填不堵死；声明 default 在表内优先
                let d = f.defaultValue?.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                values[f.key] = (d != nil && f.options.contains(d!))
                    ? d! : f.options.first
            } else if let d = f.defaultValue {
                values[f.key] = d
            } else {
                values[f.key] = nil
            }
        }
        didLoad = true
    }
    /// 配置落盘后失效三件单源（监工FAIL残余）：清结果缓存+
    /// 失效分区新鲜表+通知首页分区 force 重拉。save 与
    /// global 动作 persist 共用——旧版 global 只 persist
    /// 不失效，动作不回 refresh 时分区继续显旧参数数据、
    /// 结果缓存也留旧，改配置像没生效。
    private func invalidateAfterConfigPersist() {
        JSModuleHost.clearResultCache(moduleId: module.id)
        ModuleHomeSectionView.invalidateFreshness(
            moduleId: module.id)
        NotificationCenter.default.post(
            name: RexActionRunner.refreshNotification, object: nil,
            userInfo: ["moduleId": module.id])
    }
    /// 保存配置：落盘后走失效三件单源（旧版只写 UD，
    /// 首页分区继续显旧参数拉的数据，改配置不见效）。
    @discardableResult
    private func save() -> Bool {
        guard persist() else { return false }
        invalidateAfterConfigPersist()
        return true
    }
    /// 校验不过返回 false 不落盘不关闭（双保险，按钮已禁用）。
    /// 文本类 trim 后落盘（旧版只 trim 判空、原样带空格
    /// 落盘，运行时拿带空格 token/url 用不了）；secret/
    /// password 保留原样（空格可能是密码本体）。
    @discardableResult
    private func persist() -> Bool {
        guard firstError == nil else { return false }
        // 以已存表为底：隐藏（belongTo）参数已显式保存的值仍保留
        // 传入（R-34 第④步），未知键不误删；旧字段清空则删键
        var out = UserDefaults.standard
            .dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
        for f in fields { out.removeValue(forKey: f.key) }
        // Rex 参数：改过的落盘（空串也落，R-34 空串覆盖口径）；
        // constant 恒写声明值；注入型不落盘
        let savedBefore = RexDeclParser.savedParams(module: module)
        for p in rexParams where !p.isInjected {
            if p.type == "constant" {
                out[p.name] = p.value ?? ""
            } else if rexEdited.contains(p.name)
                        || savedBefore[p.name] != nil {
                let raw = rexValues[p.name] ?? p.defaultValue
                // input/folder/数字型 trim 落盘；enumeration
                // 选项值与 password 原样（空格可能是本体）
                out[p.name] = ["input", "folder", "page",
                               "count", "offset"].contains(p.type)
                    ? raw.trimmingCharacters(
                        in: .whitespacesAndNewlines) : raw
            }
        }
        for f in fields {
            let raw = (values[f.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch f.type {
            case "boolean":
                out[f.key] = bools[f.key] ?? false
            case "number":
                if !raw.isEmpty, let n = Double(raw) { out[f.key] = n }
            case "json":
                if !raw.isEmpty, let data = raw.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    out[f.key] = obj
                }
            case "secret":
                if let v = values[f.key], !v.isEmpty {
                    out[f.key] = v
                }
            case "select":
                // 选项值原样落盘（trim 只判空）；无值取首选项
                let current = values[f.key] ?? ""
                let effective = current.isEmpty
                    ? (f.options.first ?? "") : current
                if !effective.isEmpty { out[f.key] = effective }
            default:
                if !raw.isEmpty { out[f.key] = raw }
            }
        }
        UserDefaults.standard.set(out, forKey: "moduleConfig.\(module.id)")
        return true
    }
}


// Rex 分区模块化：单个模块入口=首页一分区，滚到才懒拉 home
// （HomeCache 先显），横滚卡点进详情、标题点进模块首页；
// 拉不到/空分区整段不占位，不在首页留空墙。
/// 条目长按菜单（R-65 + Rex1.3靠齐片3-4）：恒挂「添加到」
/// （待看/播放列表，与详情同款），条目声明 actions 时再叠
/// 模块动作段；回调收全局参数+actionId+itemId，refresh
/// 重拉分区。旧版无 actions 不挂菜单，首页卡长按无反应。
struct ItemActionsMenu: ViewModifier {
    let module: JSModule
    let item: Item
    @Binding var runningId: String?
    var onRefresh: () -> Void
    func body(content: Content) -> some View {
        let actions = RexDeclParser.itemActions(item: item)
        content.contextMenu {
            AddToMenuItems(moduleId: module.id, item: item)
            if !actions.isEmpty {
                Section(module.name) {
                    ForEach(actions) { action in
                        Button(action.title) {
                            guard runningId == nil else { return }
                            runningId = action.id
                            Task {
                                await RexActionRunner.run(
                                    module: module, action: action,
                                    extra: ["itemId": item.id],
                                    onRefresh: onRefresh)
                                runningId = nil
                            }
                        }
                        .disabled(runningId != nil)
                    }
                }
            }
        }
        .longPressHaptic()
    }
}
struct ModuleHomeSectionView: View {
    let module: JSModule
    var style: HomeSectionStyle = .poster
    @State private var items: [Item] = []
    @State private var loaded = false
    @State private var loadFailed = false
    @State private var runningItemActionId: String? = nil
    // 双拉守卫:旧版两分支各挂 .task,缓存先显切分支即重挂重拉;
    // 现单 task 挂外层 + 进程内在飞/新鲜表,滚出滚回不重复拉 home。
    @MainActor private static var inFlight: Set<String> = []
    @MainActor private static var forceInFlight: Set<String> = []
    @MainActor private static var fetchedAt: [String: Date] = [:]
    @MainActor private static var lastForceDoneAt: [String: Date] = [:]
    // 失效代次（监工FAIL配置保存残余）：invalidate 时递增；
    // 在飞 load 完成时 epoch 已变说明回包是失效前旧配置
    // 拉的，不许记 fetchedAt/lastForceDoneAt 冒充已刷新，
    // 须丢弃重拉。只清表不够：在飞回包会把新鲜表重新盖上
    @MainActor private static var freshnessEpoch: [String: Int] = [:]
    /// 新鲜表失效（动作 refresh/KV 回写/配置保存后调用）：
    /// 递增代次+清该模块全版本新鲜记录，下次分区出现/收到
    /// 刷新通知必真拉，不吃 600 秒新鲜窗冒充已刷新；在飞
    /// load 靠 epoch 对账丢弃旧回包重拉
    static func invalidateFreshness(moduleId: String) {
        // 调用点都在主线程（按钮/onReceive/runner）；非主线程
        // 兜底投递主队列，不跨线程碰 @MainActor 新鲜表
        let work = {
            MainActor.assumeIsolated {
                freshnessEpoch[moduleId, default: 0] += 1
                for key in fetchedAt.keys
                where key.hasPrefix(moduleId + "@") {
                    fetchedAt.removeValue(forKey: key)
                }
                // 失效即新一轮刷新诉求：清 force 合并窗，
                // 紧随的 force 不许被上一轮合并掉假刷新
                for key in lastForceDoneAt.keys
                where key.hasPrefix(moduleId + "@") {
                    lastForceDoneAt.removeValue(forKey: key)
                }
            }
        }
        if Thread.isMainThread { work() }
        else { DispatchQueue.main.async(execute: work) }
    }
    var body: some View {
        Group {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                NavigationLink { ModuleHomeView(module: module) } label: {
                    HStack(spacing: 8) {
                        InitialIcon(name: module.name, size: 26)
                        Text(module.name).font(.title3.bold())
                        Image(systemName: "chevron.right").font(.subheadline.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                    if loadFailed {
                        Text("刷新失败，显示旧数据")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    }.padding(.horizontal, 16)
                }.buttonStyle(.plain)
                if style == .ranking {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(items.prefix(10).enumerated()), id: \.element.id) { idx, item in
                            NavigationLink { ModuleItemDestination(module: module, item: item) } label: {
                                HStack(spacing: 12) {
                                    Text("\(idx + 1)").font(.title3.bold())
                                        .foregroundStyle(idx < 3 ? Theme.accent : .secondary)
                                        .frame(width: 28)
                                    Color.clear.frame(width: 44, height: 62)
                                        .overlay { PosterImage(urlString: item.poster, module: module,
                                                               baseURL: PosterURLResolver.moduleBase(
                                                                   module, itemTypes: [item.type]),
                                                               headers: item.customHeaders) }
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                    Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                    Spacer()
                                }.padding(.horizontal, 16)
                            }.buttonStyle(.plain)
                            .modifier(ItemActionsMenu(module: module, item: item,
                                                      runningId: $runningItemActionId,
                                                      onRefresh: { Task { await load(force: true) } }))
                        }
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(items.prefix(20)) { item in
                                NavigationLink { ModuleItemDestination(module: module, item: item) } label: {
                                    if style == .poster {
                                        ItemCard(item: item, module: module,
                                                 baseURL: module.imageBaseURL).frame(width: 118)
                                    } else {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Color.clear
                                                .frame(width: style == .large ? 320 : 200,
                                                       height: style == .large ? 180 : 112)
                                                .overlay { PosterImage(urlString: LiveClassifier.firstNonEmpty([item.backdrop, item.poster]),
                                                                       module: module,
                                                                       baseURL: PosterURLResolver.moduleBase(
                                                                           module, itemTypes: [item.type]),
                                                                       headers: item.customHeaders) }
                                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                            Text(item.title).font(.footnote.weight(.medium)).lineLimit(2)
                                                .frame(width: style == .large ? 320 : 200, alignment: .leading)
                                        }
                                    }
                                }.buttonStyle(.plain)
                                .modifier(ItemActionsMenu(module: module, item: item,
                                                          runningId: $runningItemActionId,
                                                          onRefresh: { Task { await load(force: true) } }))
                            }
                        }
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap(inset: 16)
                }
            }
        } else if loadFailed {
            // 拉取失败显一行可重试（旧版整段不占位，失败与
            // 空分区无从区分、刷新失败像已刷新）
            HStack(spacing: 10) {
                Text("\(module.name) 加载失败")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("重试") { Task { await load(force: true) } }
                    .font(.footnote.bold())
                Spacer()
            }.padding(.horizontal, 16)
        } else if !loaded {
            // 骨架占位（旧版 1pt 空白，模块分区到齐整页跳版）：
            // 标题行+海报卡同形，内容到齐交叉淡入
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    InitialIcon(name: module.name, size: 26)
                    Text(module.name).font(.title3.bold())
                    Spacer()
                }.padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(0..<4, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 6) {
                                SkeletonBlock(height: 164, radius: Theme.Radius.m)
                                    .frame(width: 118)
                                SkeletonBlock(height: 14, radius: Theme.Radius.s)
                                    .frame(width: 96)
                            }
                        }
                    }.padding(.horizontal, 16)
                }
                .scrollDisabled(true)
            }
            .transition(.opacity)
        }
        }
        .task { await load() }
        // 动作 refresh 通知（global/edit/条目/网页回调/KV 回写）：
        // 同模块分区 force 真重拉，设置/编排 sheet 后面的分区也刷
        .onReceive(NotificationCenter.default.publisher(
            for: RexActionRunner.refreshNotification)) { note in
            // 单模块刷新或首页下拉全量刷新（all 标志）
            guard note.userInfo?["moduleId"] as? String == module.id
                    || note.userInfo?["all"] as? Bool == true
            else { return }
            Task { await load(force: true) }
        }
    }
    @MainActor private func load(force: Bool = false) async {
        // epoch 对账循环：loadOnce 返回 true=期间被失效
        // （配置保存/refresh），旧回包已丢弃且未记新鲜表，
        // 以 force 真拉重跑一轮；代次只由 invalidate 递增，
        // 用户连存几次就重拉几次，不自旋
        var force = force
        while await loadOnce(force: force) {
            force = true
        }
    }
    /// 单轮拉取；返回 true 表示本轮结果已被失效代次作废，
    /// 调用方须重拉（不记 fetchedAt、不应用旧回包）
    @MainActor private func loadOnce(force: Bool) async -> Bool {
        let epochAtEntry = Self.freshnessEpoch[module.id] ?? 0
        // force 不先显落盘缓存冒充刷新结果；非 force 冷启动先显
        if !force, items.isEmpty, let cached = HomeCache.load(module), !cached.items.isEmpty {
            items = cached.items
        }
        let key = module.id + "@" + module.version
        if force {
            // 同一轮 refresh 双路（onRefresh+通知）合并口径：
            // 已有 force 拉取在飞则等它完成即满足本次（那次
            // 是真拉）；force 刚成功完成 1 秒内不重复拉。
            // 旧版起拉即记 lastForceAt：拉取失败/等在飞超时
            // 后 1 秒内再刷被合并返回，假刷新。
            if Self.forceInFlight.contains(key) {
                var waited = 0
                while Self.forceInFlight.contains(key), waited < 450 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    waited += 1
                }
                loaded = true
                // 等待期间被失效：在飞那轮是旧配置回包，
                // 不许拿它满足本次刷新，报 stale 重拉
                return (Self.freshnessEpoch[module.id] ?? 0)
                    != epochAtEntry
            }
            if let at = Self.lastForceDoneAt[key],
               Date().timeIntervalSince(at) < 1 {
                loaded = true; return false
            }
            // 已有非 force 拉取在飞时 force 不许直接返回：
            // 等它结束再真拉一轮（上限约 90 秒）
            var waited = 0
            while Self.inFlight.contains(key), waited < 450 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                waited += 1
            }
            if Self.inFlight.contains(key) {
                // 等超时明说失败可重试，不冒充已刷新
                loadFailed = true
                loaded = true
                return false
            }
        } else if !items.isEmpty {
            // 已有数据且另一实例在拉：不重复拉
            if Self.inFlight.contains(key) { loaded = true; return false }
        } else if Self.inFlight.contains(key) {
            // 另一实例在拉：本实例无数据时等它结束再走
            // 新鲜判定/自拉（旧版直接返回 loaded，本实例
            // 永久空分区）
            var waited = 0
            while Self.inFlight.contains(key), waited < 450 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                waited += 1
            }
        }
        if !force, let at = Self.fetchedAt[key],
           Date().timeIntervalSince(at) < 600,
           !items.isEmpty || loaded {
            // 新鲜窗内跳过仅限本实例已有结果；空实例
            // （重建/上次空结果）不吃新鲜窗永久空。等待
            // 期间被失效又被新一轮盖了新鲜表时，本实例
            // 条目仍是旧配置的，报 stale 重拉不吃窗
            loaded = true
            return (Self.freshnessEpoch[module.id] ?? 0)
                != epochAtEntry
        }
        // 起拉代次：完成时对账，期间失效即旧配置回包
        let epochAtFetch = Self.freshnessEpoch[module.id] ?? 0
        Self.inFlight.insert(key)
        if force { Self.forceInFlight.insert(key) }
        defer {
            Self.inFlight.remove(key)
            Self.forceInFlight.remove(key)
        }
        do {
            // force 拉传 forceRefresh:true 绕声明式结果缓存，
            // 不拿缓存回包冒充刷新
            let r: HomeResult = try await JSModuleHost(module: module).call("home", params: ["extra": [:]], forceRefresh: force)
            // 代次对账：拉取期间配置保存/refresh 失效过，
            // 本回包是旧配置数据——不落缓存、不记
            // fetchedAt/lastForceDoneAt、不应用条目，
            // 报 stale 由 wrapper force 重拉新配置
            guard (Self.freshnessEpoch[module.id] ?? 0)
                    == epochAtFetch else { return true }
            HomeCache.save(module, r)
            Self.fetchedAt[key] = Date()
            if force { Self.lastForceDoneAt[key] = Date() }
            loadFailed = false
            // 空结果也替换：刷新后分区变空须真变空（整段不占位），
            // 旧版空结果保留旧条目是假刷新；重复 id 去重保首条
            items = r.items.dedupedItems()
            // 片3-5 首页缓存预热：分区前 12 张封面提前入内存/
            // 磁盘缓存，横滚/快滚到时直接命中不现拉
            PosterImage.preheat(items.prefix(12).map {
                PosterImage.PreheatTarget(urlString: $0.poster,
                                          module: module,
                                          baseURL: PosterURLResolver.moduleBase(
                                              module, itemTypes: [$0.type]),
                                          headers: $0.customHeaders)
            })
        } catch {
            // 旧代次失败不记账：配置已变，报 stale 以新
            // 配置重拉，不拿旧失败标 loadFailed/进诊断
            if (Self.freshnessEpoch[module.id] ?? 0)
                != epochAtFetch { return true }
            // 失败不冒充刷新：保留旧条目但标 loadFailed
            // 显「刷新失败」/空时显重试行，进诊断不静默
            loadFailed = true
            ModuleDiagStore.recordError(moduleId: module.id,
                                        message: error.localizedDescription)
        }
        loaded = true
        return false
    }
}

struct HomeLayoutView: View {
    var modules: [JSModule] = []
    private var allIds: [String] { HomeBlockCatalog.all(modules: modules) }
    private func label(_ id: String) -> String {
        if id == "continue" { return "继续观看" }
        if id.hasPrefix("module:") {
            return modules.first { "module:" + $0.id == id }?.name ?? id
        }
        return id
    }
    private func persist() {
        UserDefaults.standard.set(order, forKey: "home.sectionOrder")
        UserDefaults.standard.set(Array(hidden), forKey: "home.hiddenSections")
        UserDefaults.standard.set(true, forKey: "home.layoutEdited")
    }
    @State private var order: [String] = []
    @State private var hidden: Set<String> = []
    @State private var runningEditActionId: String? = nil
    /// editActions（R-64）：各模块入口级按钮汇总到编辑分区
    /// 「模块操作」区；无声明整段不显
    private var editActionRows: [(module: JSModule, action: RexActionDecl)] {
        modules.flatMap { m in
            RexDeclParser.actions(module: m, kind: "editActions")
                .map { (module: m, action: $0) }
        }
    }
    @State private var styles: [String: String] = HomeSectionStyle.load()
    var body: some View {
        List {
            ForEach(order, id: \.self) { name in
                HStack {
                    Text(label(name))
                    Spacer()
                    if name != "continue" {
                        Menu {
                            ForEach(HomeSectionStyle.allCases, id: \.rawValue) { st in
                                Button {
                                    styles[name] = st.rawValue
                                    HomeSectionStyle.save(styles)
                                    persist()
                                } label: {
                                    Label(st.label, systemImage: (styles[name] ?? "poster") == st.rawValue ? "checkmark" : "rectangle")
                                }
                            }
                        } label: {
                            Text(HomeSectionStyle(rawValue: styles[name] ?? "")?.label ?? "海报墙")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("", isOn: Binding(
                        get: { !hidden.contains(name) },
                        set: { on in
                            if on { hidden.remove(name) } else { hidden.insert(name) }
                            persist()
                        }))
                    .labelsHidden()
                }
            }
            .onMove { from, to in
                order.move(fromOffsets: from, toOffset: to)
                persist()
            }
            if !editActionRows.isEmpty {
                Section("模块操作") {
                    ForEach(Array(editActionRows.enumerated()),
                            id: \.offset) { _, row in
                        Button {
                            let runKey = row.module.id + "|" + row.action.id
                            guard runningEditActionId == nil else { return }
                            runningEditActionId = runKey
                            Task {
                                await RexActionRunner.run(
                                    module: row.module, action: row.action,
                                    extra: ["sectionId": "module:" + row.module.id],
                                    onRefresh: {
                                        // refresh 真刷新：失效该模块
                                        // 分区新鲜表，runner 通知
                                        // 在屏分区 force 重拉
                                        ModuleHomeSectionView
                                            .invalidateFreshness(
                                                moduleId: row.module.id)
                                    })
                                runningEditActionId = nil
                            }
                        } label: {
                            HStack {
                                Text(row.action.title)
                                Text(row.module.name)
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if runningEditActionId
                                    == row.module.id + "|" + row.action.id {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(runningEditActionId != nil)
                    }
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("首页编排")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("恢复默认") {
                    order = allIds
                    hidden = HomeBlockCatalog.defaultHidden(modules: modules)
                    styles = [:]
                    HomeSectionStyle.save(styles)
                    UserDefaults.standard.removeObject(forKey: "home.sectionOrder")
                    UserDefaults.standard.removeObject(forKey: "home.hiddenSections")
                    UserDefaults.standard.removeObject(forKey: "home.layoutEdited")
                }
            }
        }
        .onAppear {
            let saved = UserDefaults.standard.stringArray(forKey: "home.sectionOrder") ?? []
            // 存量顺序去重：重复 id 让 List ForEach 身份冲突
            var seen = Set<String>()
            order = (saved.filter { allIds.contains($0) }
                + allIds.filter { !saved.contains($0) })
                .filter { seen.insert($0).inserted }
            hidden = Set(UserDefaults.standard.stringArray(forKey: "home.hiddenSections") ?? [])
            if !UserDefaults.standard.bool(forKey: "home.layoutEdited") {
                hidden.formUnion(HomeBlockCatalog.defaultHidden(modules: modules))
            }
        }
    }
}
