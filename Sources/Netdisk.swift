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
    @State private var revealedIDs: Set<String> = []  // 粘贴框默认遮罩，点眼睛才明文（P1-3）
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
    // 粘贴校验：有实锤标志的网盘无标志不保存（清空允许），防游客 Cookie 注入模块
    private func pasteBinding(_ provider: NetdiskProvider) -> Binding<String> {
        Binding(get: { cookie(provider) }, set: { v in
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || Self.hasLoginMark(key: provider.key, cookie: trimmed) {
                CredentialStore.set(provider.key, trimmed)
                pasteHint = ""
            } else {
                pasteHint = "粘贴的 Cookie 无登录标志，未保存（请粘贴登录后的完整 Cookie）"
            }
            refreshTick += 1
        })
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
                        Button("网页登录") { loginTarget = provider }
                        Spacer()
                        if !cookie(provider).isEmpty {
                            Button(testingIDs.contains(provider.id) ? "校验中…" : "测试登录") {
                                Task { await testLogin(provider) }
                            }.disabled(testingIDs.contains(provider.id))
                        }
                    }
                        .disabled(clearingIDs.contains(provider.id))
                    HStack(alignment: .top) {
                        if revealedIDs.contains(provider.id) {
                            TextField(isTokenType(provider) ? "粘贴 refresh_token / Cookie"
                                      : (provider.loginMarks.isEmpty ? "粘贴 Cookie / Token" : "粘贴 Cookie"),
                                      text: pasteBinding(provider), axis: .vertical)
                                .lineLimit(2...4)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField(isTokenType(provider) ? "粘贴 refresh_token / Cookie（已遮罩）"
                                        : "粘贴 Cookie（已遮罩）",
                                        text: pasteBinding(provider))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Button {
                            if revealedIDs.contains(provider.id) { revealedIDs.remove(provider.id) }
                            else { revealedIDs.insert(provider.id) }
                        } label: {
                            Image(systemName: revealedIDs.contains(provider.id) ? "eye.slash" : "eye")
                        }.buttonStyle(.plain)
                    }
                    if isTokenType(provider) {
                        Text("该网盘为 token 型：优先粘贴 refresh_token，网页 Cookie 未必能被模块使用。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    // 常显：没保存 Cookie 也可能留有网页会话（未实锤家登录后没点完成、
                    // 或粘贴框手动清空），只删已保存值时无处可清、重开仍已登录（P0-12）
                    Button(clearingIDs.contains(provider.id) ? "正在退出…"
                           : (cookie(provider).isEmpty ? "清除网页登录会话" : "退出登录（清除）"),
                           role: .destructive) {
                        CredentialStore.delete(provider.key)
                        clearingIDs.insert(provider.id)
                        refreshTick += 1
                        provider.clearWebSession {
                            clearingIDs.remove(provider.id)
                            refreshTick += 1
                        }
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
        .navigationTitle("网盘账号")
        .sheet(item: $loginTarget, onDismiss: { refreshTick += 1 }) { item in
            NavigationStack {
                CookieLoginView(urlString: item.url, storageKey: item.key,
                                cookieDomain: item.cookieDomain,
                                verified: item.verified, captureTick: captureTick) { captured in
                    // 未实锤家：点完成才抓；没抓到不保存，已有非空先确认再覆盖，
                    // 防首屏游客 Cookie 冲掉用户粘贴的有效 token（FEAT-03）
                    if captured.isEmpty || !Self.hasLoginMark(key: item.key, cookie: captured) {
                        pasteHint = "未抓到登录 Cookie，未保存（登录后再点完成）"
                        loginTarget = nil
                    } else if cookie(item).isEmpty || cookie(item) == captured {
                        CredentialStore.set(item.key, captured)
                        loginTarget = nil
                    } else {
                        pendingCapture = captured
                    }
                    refreshTick += 1
                }
                    .navigationTitle("\(item.name)登录")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                if item.verified { loginTarget = nil }
                                else { captureTick += 1 }
                            }
                        }
                    }
                    .confirmationDialog("覆盖已保存的登录信息？",
                                        isPresented: Binding(
                                            get: { pendingCapture != nil },
                                            set: { if !$0 { pendingCapture = nil } }),
                                        titleVisibility: .visible) {
                        Button("覆盖保存", role: .destructive) {
                            if let pendingCapture {
                                CredentialStore.set(item.key, pendingCapture)
                            }
                            pendingCapture = nil
                            loginTarget = nil
                            refreshTick += 1
                        }
                        Button("保留原有", role: .cancel) {
                            pendingCapture = nil
                            loginTarget = nil
                        }
                    } message: {
                        Text("抓到的 Cookie 将替换此前保存/粘贴的内容。")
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
        // 钉死默认数据仓：退出清会话清的正是这个仓，别让配置漂移成两套会话
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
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

    final class Coordinator: NSObject, WKNavigationDelegate {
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
                let mine = cookies.filter {
                    NetdiskProvider.isDomain($0.domain, within: self.cookieDomain)
                }
                completion(mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
            }
        }
        /// 未实锤家点「完成」时抓取，交宿主确认后保存，不自动落盘
        func capture() {
            guard let webView else { onCapture(""); return }
            cookieString(webView) { [weak self] str in self?.onCapture(str) }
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
