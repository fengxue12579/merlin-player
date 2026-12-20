import SwiftUI
import WebKit

// 网盘登录：网页登录抓 Cookie / 手动粘贴 Cookie（阿里/123 为 token 型，粘贴 refresh_token 亦可）。
// 存储键 cookie.<id>，JSModuleHost 以 $env.cookies.<id> 注入模块（别名 ali/123/189 见宿主）。
struct NetdiskProvider: Identifiable {
    let id: String          // env 名：uc/xunlei/quark/baidu/aliyun/pan115/pan123/tianyi
    let name: String
    let url: String
    // 注册域（钉死，不从当前页 host 猜）：抓 Cookie 与退出清会话都只认本域及子域。
    // 登录常跳 passport/login 等子域，按注册域收才不漏；跳第三方 SSO 时也不误抓他域。
    let cookieDomain: String
    // 登录标志：任一分组内全部 Cookie 带非空值即算登录；空数组=标志未实锤，
    // 宽松接受任意 name=value 对（可能存到游客态，真机核到标志名再收紧）。
    let loginMarks: [[String]]
    // 标志是否真机实锤：夸克/百度/115 已实锤；UC 借夸克同名、迅雷/阿里/123/天翼
    // 未实锤。未实锤不自动保存（防首屏游客 Cookie 覆盖粘贴 token）、状态只报待核
    let verified: Bool
    var key: String { "cookie.\(id)" }
    static let all: [NetdiskProvider] = [
        .init(id: "uc", name: "UC 网盘", url: "https://drive.uc.cn/", cookieDomain: "uc.cn",
              loginMarks: [["__puus"], ["_UP_A4A_11_"]], verified: false),
        .init(id: "xunlei", name: "迅雷云盘", url: "https://pan.xunlei.com/", cookieDomain: "xunlei.com",
              loginMarks: [], verified: false),
        .init(id: "quark", name: "夸克网盘", url: "https://pan.quark.cn/", cookieDomain: "quark.cn",
              loginMarks: [["__puus"], ["_UP_A4A_11_"]], verified: true),
        .init(id: "baidu", name: "百度网盘", url: "https://pan.baidu.com/", cookieDomain: "baidu.com",
              loginMarks: [["BDUSS"]], verified: true),
        .init(id: "aliyun", name: "阿里云盘", url: "https://www.alipan.com/", cookieDomain: "alipan.com",
              loginMarks: [], verified: false),
        .init(id: "pan115", name: "115 网盘", url: "https://115.com/", cookieDomain: "115.com",
              loginMarks: [["UID", "SEID"]], verified: true),
        .init(id: "pan123", name: "123 云盘", url: "https://www.123pan.com/", cookieDomain: "123pan.com",
              loginMarks: [], verified: false),
        .init(id: "tianyi", name: "天翼云盘", url: "https://cloud.189.cn/", cookieDomain: "189.cn",
              loginMarks: [], verified: false),
    ]

    /// 域名精确匹配：domain 等于注册域、或以「.注册域」结尾才算本家。
    /// 禁 contains 子串匹配——evilquark.cn、quark.cn.evil.com 都含 "quark.cn" 子串，
    /// 旧写法会把他站 Cookie 抓进本家、退出时也会误删他站会话（P0-12）。
    /// HTTPCookie.domain 常带前导点（.pan.quark.cn），先剥掉再比；大小写不敏感。
    static func isDomain(_ domain: String, within registrable: String) -> Bool {
        func normalize(_ s: String) -> String {
            var d = s.lowercased().trimmingCharacters(in: .whitespaces)
            while d.hasPrefix(".") { d.removeFirst() }
            while d.hasSuffix(".") { d.removeLast() }
            return d
        }
        let d = normalize(domain)
        let r = normalize(registrable)
        guard !d.isEmpty, !r.isEmpty else { return false }
        return d == r || d.hasSuffix("." + r)
    }

    /// 退出登录清 WebView 会话：删本家域全部 Cookie + 本家域网站数据
    /// （localStorage/IndexedDB/缓存等，阿里/123 等 token 型登录态多存这里）。
    /// 只删已保存的 Cookie 值不清这里的话，下次打开网页登录仍是已登录态，
    /// 实锤三家 didFinish 还会自动把旧 Cookie 写回，退出等于没退（P0-12）。
    /// 只按 cookieDomain 精确匹配删，不动其他网盘/站点的会话。
    /// completion 在主队列回调；调用方须等它回来再允许重新打开网页登录，
    /// 防删除未完就重开、旧 Cookie 被自动保存抢先写回。
    func clearWebSession(completion: @escaping () -> Void) {
        let store = WKWebsiteDataStore.default()
        let group = DispatchGroup()
        group.enter()
        store.httpCookieStore.getAllCookies { cookies in
            for cookie in cookies where Self.isDomain(cookie.domain, within: cookieDomain) {
                group.enter()
                store.httpCookieStore.delete(cookie) { group.leave() }
            }
            group.leave()
        }
        group.enter()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
            let mine = records.filter { Self.isDomain($0.displayName, within: cookieDomain) }
            if mine.isEmpty {
                group.leave()
            } else {
                store.removeData(ofTypes: types, for: mine) { group.leave() }
            }
        }
        group.notify(queue: .main) { completion() }
    }
}

struct NetdiskView: View {
    @State private var loginTarget: NetdiskProvider?
    @State private var captureTick = 0          // 未实锤家点「完成」才抓取保存
    @State private var pendingCapture: String?  // 抓到的 Cookie 待确认覆盖
    @State private var pasteHint = ""
    @State private var refreshTick = 0   // 网页登录回写 UserDefaults 后刷新状态行
    @State private var clearingIDs: Set<String> = []  // 退出清会话进行中，防未清完就重开登录抢写回
    @State private var pasteDrafts: [String: String] = [:]  // 粘贴草稿：已保存 Cookie 永不回显（连遮罩长度都不露）
    @State private var captureHint = ""  // 网页登录抓取失败提示，留在登录页内显示不关页
    @State private var pendingUnconfirmed = false  // 标志未实锤：抓到的可能是游客态，须用户确认才保存
    @State private var pendingClear: NetdiskProvider?  // 退出/清会话待确认（不可恢复）
    @State private var testResults: [String: String] = [:]
    @State private var testingIDs: Set<String> = []
    // 阿里/123 为 token 型：单独标注粘贴 refresh_token，不冒充网页 Cookie（P1-3）
    private func isTokenType(_ provider: NetdiskProvider) -> Bool {
        provider.id == "aliyun" || provider.id == "pan123"
    }
    // 只读校验：标志齐全性 + 带 Cookie 访问自家首页看是否被拒。
    // 不做账号级接口校验（五家标志未实锤），结果文案不冒充「已验证账号」。
    @MainActor private func testLogin(_ provider: NetdiskProvider) async {
        let value = cookie(provider)
        guard !value.isEmpty else { testResults[provider.id] = "未登录"; return }
        if isTokenType(provider) && !value.contains("=") {
            testResults[provider.id] = value.count >= 20
                ? "已保存 Token（格式可接受，账号有效性待模块实播核）"
                : "Token 太短，疑似粘贴不完整"
            return
        }
        guard Self.hasLoginMark(key: provider.key, cookie: value) else {
            testResults[provider.id] = "无登录标志，疑似游客态/已过期，请重新登录"
            return
        }
        testingIDs.insert(provider.id)
        defer { testingIDs.remove(provider.id) }
        guard let url = URL(string: provider.url) else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue(value, forHTTPHeaderField: "Cookie")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            testResults[provider.id] = (code == 401 || code == 403)
                ? "站点返回 HTTP \(code)，疑似已过期，请重新登录"
                : "标志齐全、站点可达（HTTP \(code)；账号级有效性以模块实播为准）"
        } catch {
            testResults[provider.id] = "校验请求失败（网络），无法判断是否过期"
        }
    }

    private func cookie(_ provider: NetdiskProvider) -> String {
        _ = refreshTick
        return CredentialStore.get(provider.key) ?? ""
    }
    // 粘贴草稿绑定：只绑本地草稿，绝不把已保存 Cookie 填回输入框明文/遮罩显示
    private func pasteDraftBinding(_ provider: NetdiskProvider) -> Binding<String> {
        Binding(get: { pasteDrafts[provider.id] ?? "" },
                set: { pasteDrafts[provider.id] = $0 })
    }
    // 点「保存粘贴」才校验落盘：有实锤标志的网盘无标志不保存，防游客 Cookie 注入模块
    private func savePaste(_ provider: NetdiskProvider) {
        let trimmed = (pasteDrafts[provider.id] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if Self.hasLoginMark(key: provider.key, cookie: trimmed) {
            CredentialStore.set(provider.key, trimmed)
            pasteDrafts[provider.id] = ""
            pasteHint = ""
        } else {
            pasteHint = "粘贴的 Cookie 无登录标志，未保存（请粘贴登录后的完整 Cookie）"
        }
        refreshTick += 1
    }

    var body: some View {
        Form {
            ForEach(NetdiskProvider.all) { provider in
                Section(provider.name) {
                    statusRow(cookie(provider), key: provider.key)
                    if let result = testResults[provider.id] {
                        Text(result).font(.footnote).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("网页登录") { captureTick = 0; captureHint = ""; pendingCapture = nil; pendingUnconfirmed = false; loginTarget = provider }
                        Spacer()
                        if !cookie(provider).isEmpty {
                            Button(testingIDs.contains(provider.id) ? "校验中…" : "测试登录") {
                                Task { await testLogin(provider) }
                            }.disabled(testingIDs.contains(provider.id))
                        }
                    }
                        .disabled(clearingIDs.contains(provider.id))
                    HStack(alignment: .top) {
                        SecureField(isTokenType(provider) ? "粘贴 refresh_token / Cookie"
                                    : (provider.loginMarks.isEmpty ? "粘贴 Cookie / Token" : "粘贴 Cookie"),
                                    text: pasteDraftBinding(provider))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("保存粘贴") { savePaste(provider) }
                            .disabled((pasteDrafts[provider.id] ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !cookie(provider).isEmpty {
                        Text("已保存的登录信息不回显；重新粘贴将覆盖。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if isTokenType(provider) {
                        Text("该网盘为 token 型：优先粘贴 refresh_token，网页 Cookie 未必能被模块使用。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    // 常显：没保存 Cookie 也可能留有网页会话（未实锤家登录后没点完成、
                    // 或粘贴框手动清空），只删已保存值时无处可清、重开仍已登录（P0-12）
                    // 退出清会话不可恢复（已保存 Cookie/token + 网页会话
                    // 一并清）：先确认再删，旧版一点即删无确认
                    Button(clearingIDs.contains(provider.id) ? "正在退出…"
                           : (cookie(provider).isEmpty ? "清除网页登录会话" : "退出登录（清除）"),
                           role: .destructive) {
                        pendingClear = provider
                    }
                    .disabled(clearingIDs.contains(provider.id))
                }
            }
        }
        .overlay(alignment: .bottom) {
            if !pasteHint.isEmpty {
                Text(pasteHint).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.orange, in: Capsule()).padding(.bottom, 24)
            }
        }
        .confirmationDialog(pendingClear.map { "退出「\($0.name)」？" } ?? "退出？",
                            isPresented: Binding(get: { pendingClear != nil },
                                                 set: { if !$0 { pendingClear = nil } }),
                            titleVisibility: .visible) {
            if let provider = pendingClear {
                Button(cookie(provider).isEmpty ? "清除网页登录会话" : "退出登录（清除）",
                       role: .destructive) {
                    pendingClear = nil
                    CredentialStore.delete(provider.key)
                    clearingIDs.insert(provider.id)
                    refreshTick += 1
                    provider.clearWebSession {
                        clearingIDs.remove(provider.id)
                        refreshTick += 1
                    }
                }
            }
            Button("取消", role: .cancel) { pendingClear = nil }
        } message: {
            Text("将删除已保存的登录信息并清除网页登录会话，之后需重新登录。")
        }
        .navigationTitle("网盘账号")
        .sheet(item: $loginTarget, onDismiss: { refreshTick += 1 }) { item in
            NavigationStack {
                CookieLoginView(urlString: item.url, storageKey: item.key,
                                cookieDomain: item.cookieDomain,
                                verified: item.verified, captureTick: captureTick) { captured in
                    // 全家统一：点「完成」才抓取判定（含实锤三家，SPA 登录无跳转
                    // didFinish 不触发时旧版静默关页、什么都没存还像成功）。
                    // 抓不到登录标志不关页、不保存，留在登录页提示继续登录，
                    // 防游客 Cookie 被当已保存、也防误报未抓到就把人赶出去。
                    if captured.isEmpty {
                        captureHint = "未抓到任何 Cookie，未保存。请确认已在网页内登录成功后再点完成。"
                    } else if !item.loginMarks.isEmpty,
                              !Self.hasLoginMark(key: item.key, cookie: captured) {
                        captureHint = "未抓到登录标志 Cookie（当前可能是游客态），未保存。登录成功后再点完成。"
                    } else if item.loginMarks.isEmpty {
                        // 标志未实锤（迅雷/阿里/123/天翼）：任意 Cookie 对无法区分
                        // 游客/登录，不静默当已保存，须用户确认网页内确已登录。
                        pendingUnconfirmed = true
                        pendingCapture = captured
                    } else if cookie(item).isEmpty || cookie(item) == captured {
                        CredentialStore.set(item.key, captured)
                        captureHint = ""
                        loginTarget = nil
                    } else {
                        pendingUnconfirmed = false
                        pendingCapture = captured
                    }
                    refreshTick += 1
                }
                    .navigationTitle("\(item.name)登录")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { captureHint = ""; loginTarget = nil }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { captureTick += 1 }
                        }
                    }
                    .safeAreaInset(edge: .bottom) {
                        if !captureHint.isEmpty {
                            Text(captureHint).font(.footnote).foregroundStyle(.white)
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .background(.orange, in: Capsule()).padding(.bottom, 16)
                        }
                    }
                    .confirmationDialog(pendingUnconfirmed ? "无法确认登录状态，仍保存？"
                                        : "覆盖已保存的登录信息？",
                                        isPresented: Binding(
                                            get: { pendingCapture != nil },
                                            set: { if !$0 { pendingCapture = nil } }),
                                        titleVisibility: .visible) {
                        Button(pendingUnconfirmed ? "已确认登录，保存" : "覆盖保存",
                               role: .destructive) {
                            if let pendingCapture {
                                CredentialStore.set(item.key, pendingCapture)
                            }
                            pendingCapture = nil
                            pendingUnconfirmed = false
                            captureHint = ""
                            loginTarget = nil
                            refreshTick += 1
                        }
                        Button(pendingUnconfirmed ? "还没登录，继续" : "保留原有",
                               role: .cancel) {
                            let wasUnconfirmed = pendingUnconfirmed
                            pendingCapture = nil
                            pendingUnconfirmed = false
                            if !wasUnconfirmed { loginTarget = nil }
                        }
                    } message: {
                        Text(pendingUnconfirmed
                             ? "该网盘登录标志未实锤，抓到的 Cookie 无法区分游客态与登录态。请确认网页内已显示登录成功再保存，否则存下的可能是游客 Cookie。"
                             : "抓到的 Cookie 将替换此前保存/粘贴的内容。")
                    }
            }
        }
    }

    // 登录标志 Cookie：没有这些就是游客态，不能算已登录
    static func hasLoginMark(key: String, cookie: String) -> Bool {
        // 标志须带非空值（BDUSS= 空值/子串冒充不算）
        func hasValue(_ name: String) -> Bool {
            for part in cookie.split(separator: ";") {
                let kv = part.trimmingCharacters(in: .whitespaces)
                    .split(separator: "=", maxSplits: 1)
                if kv.count == 2, String(kv[0]) == name, !kv[1].isEmpty { return true }
            }
            return false
        }
        guard let provider = NetdiskProvider.all.first(where: { $0.key == key }) else {
            return !cookie.isEmpty
        }
        if provider.loginMarks.isEmpty {
            // 标志未实锤（迅雷/阿里/123/天翼）：任意 name=value 对或够长的 token 先接受，
            // 状态行只报「已保存」不冒充已登录，真机核到标志名后填 loginMarks 收紧。
            if cookie.count >= 20, !cookie.contains("=") { return true }
            return cookie.split(separator: ";").contains {
                let kv = $0.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                return kv.count == 2 && !kv[0].isEmpty && !kv[1].isEmpty
            }
        }
        return provider.loginMarks.contains { group in group.allSatisfy { hasValue($0) } }
    }
    private func statusRow(_ cookie: String, key: String = "") -> some View {
        let logged = Self.hasLoginMark(key: key, cookie: cookie)
        let marksVerified = NetdiskProvider.all.first { $0.key == key }?.verified == true
        return HStack {
            Text(cookie.isEmpty ? "未登录"
                 : (logged ? (marksVerified ? "已验证（已登录）" : "已保存未验证（登录标志待真机核）")
                           : "疑似已过期（无登录标志）"))
            Spacer()
            if logged {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else if !cookie.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }
}

struct CookieLoginView: UIViewRepresentable {
    let urlString: String
    let storageKey: String
    let cookieDomain: String   // 本家注册域，抓 Cookie 只认本域及子域（P0-12 精确匹配）
    let verified: Bool
    var captureTick: Int = 0
    var onCapture: (String) -> Void = { _ in }

    func makeUIView(context: Context) -> WKWebView {
        // 会话只存 Keychain 一份：登录网页用非持久仓，关页即清，不与 Keychain 双份落盘
        // （代价：每次打开登录页需重新扫码/登录，抓取后以 Keychain 为准）
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // 二维码登录只在桌面版页面出现：UC/迅雷/阿里/123/天翼等见移动 UA
        // 会跳 App 下载/移动页，根本不出扫码框。桌面内容模式给宽视口，
        // 配合下面桌面 UA 让站方按电脑浏览器下发登录页。
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        // 登录框常 window.open 弹 passport 页；不放行自动开窗会被静默吞掉
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: config)
        // WKWebView 默认 UA 是 iPhone 且无 Safari 尾巴，多家网盘据此判移动端
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"
        webView.navigationDelegate = context.coordinator
        // 弹窗委托：createWebViewWith 不接，window.open 的登录页直接消失（见 Coordinator）
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.webView = webView
        if let url = URL(string: urlString) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onCapture = onCapture
        if captureTick != context.coordinator.lastCaptureTick {
            context.coordinator.lastCaptureTick = captureTick
            context.coordinator.capture()
        }
    }
    func makeCoordinator() -> Coordinator {
        Coordinator(storageKey: storageKey, cookieDomain: cookieDomain,
                    verified: verified, onCapture: onCapture)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let storageKey: String
        let cookieDomain: String
        let verified: Bool
        var onCapture: (String) -> Void
        weak var webView: WKWebView?
        var lastCaptureTick = 0
        init(storageKey: String, cookieDomain: String, verified: Bool,
             onCapture: @escaping (String) -> Void) {
            self.storageKey = storageKey
            self.cookieDomain = cookieDomain
            self.verified = verified
            self.onCapture = onCapture
        }
        private func cookieString(_ webView: WKWebView,
                                  completion: @escaping (String) -> Void) {
            // 按本家注册域精确匹配（P0-12）：旧写法拿当前页 host 后两段做 contains，
            // evilquark.cn / quark.cn.evil.com 这类含子串的他站 Cookie 会被误抓，
            // 跳第三方 SSO 时还会抓错整站；现只收本域及子域，与当前页在哪无关。
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                // 过期 Cookie 不抓；同名多域/多路径只留最具体一条（域最长优先），
                // 防游客旧值与登录新值同名拼接后模块取到旧值、判定也串台。
                var best: [String: HTTPCookie] = [:]
                for cookie in cookies where NetdiskProvider.isDomain(cookie.domain, within: self.cookieDomain) {
                    if let exp = cookie.expiresDate, exp < Date() { continue }
                    if let old = best[cookie.name],
                       old.domain.count > cookie.domain.count { continue }
                    best[cookie.name] = cookie
                }
                let mine = best.values.sorted { $0.name < $1.name }
                completion(mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
            }
        }
        /// 未实锤家点「完成」时抓取，交宿主确认后保存，不自动落盘
        func capture() {
            guard let webView else { onCapture(""); return }
            cookieString(webView) { [weak self] str in self?.onCapture(str) }
        }
        // window.open / target=_blank 的登录弹窗：同窗打开，不新建 WebView
        // （新窗的 Cookie 与本页同仓虽可抓，但宿主看不见也关不掉）。
        // 旧版没接 uiDelegate，弹窗被 WKWebView 直接丢弃，点登录毫无反应、
        // 二维码页出不来。返回 nil 表示已自行处理。
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 只有标志已实锤的旧三家自动保存；未实锤五家（含 UC）首屏游客
            // Cookie 不落盘，防覆盖用户粘贴的有效 token（FEAT-03）
            guard verified else { return }
            cookieString(webView) { str in
                guard !str.isEmpty,
                      NetdiskView.hasLoginMark(key: self.storageKey, cookie: str) else { return }
                CredentialStore.set(self.storageKey, str)
            }
        }
    }
}
