import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - FEAT-08 模块文件夹网格（1.1.20）
// 用户拍板：Hamo 模块 / 猫源 / Emby 入口全部改方块网格（覆盖规格里
// 「猫源 Emby 保持大行卡」一条），三类条目统一进同一网格、都可入文件夹。
// 布局（顺序 + 文件夹 id/名/成员）存 Documents/library-layout.json，
// 条目删除（含订阅同步删除）经 reconcile 自动移除，文件夹剩 1 个自动解散。

// MARK: 条目模型

struct LibraryEntry: Identifiable, Hashable {
    enum Payload: Hashable {
        case module(JSModule)
        case cat(String)
        case emby(EmbyServer)
        // 网盘固定格：对照 Rex 资源库一级可见，恒在 entries 内、
        // 不可删除（deleteEntry/entryMenu/编辑角标三处门控）
        case netdisk
    }
    var payload: Payload

    var id: String {
        switch payload {
        case .module(let m): return "hamo:" + m.id
        case .cat: return "cat:main"
        case .emby(let s): return "emby:" + s.id
        case .netdisk: return "netdisk:main"
        }
    }
    var title: String {
        switch payload {
        case .module(let m): return m.name
        case .cat: return "猫源"
        case .emby(let s): return s.name
        case .netdisk: return "网盘"
        }
    }
    var subtitle: String {
        switch payload {
        case .module(let m):
            if let sub = m.subscriptionName { return "v\(m.version) · \(sub)" }
            return "Hamo 模块 · v\(m.version)"
        case .cat(let base): return base
        case .emby(let s): return "Emby · \(s.username)"
        case .netdisk: return "UC/迅雷/夸克/百度/阿里/115/123/天翼"
        }
    }
    var deleteLabel: String {
        switch payload {
        case .module: return "删除模块"
        case .cat: return "删除猫源"
        case .emby: return "删除服务器"
        case .netdisk: return "网盘（固定入口）"
        }
    }
    var module: JSModule? {
        if case .module(let m) = payload { return m }
        return nil
    }
    /// 固定入口（网盘）：恒显、不可删；可拖动排序/入文件夹与普通格同权
    var isFixed: Bool {
        if case .netdisk = payload { return true }
        return false
    }
}

struct LibraryFolder: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var memberIds: [String]
}

private struct LibraryLayoutData: Codable {
    var order: [String] = []
    var folders: [LibraryFolder] = []
}

// MARK: 布局存储

@MainActor
final class LibraryLayoutStore: ObservableObject {
    /// 顶层顺序：条目 id 或 "folder:<uuid>" 令牌
    @Published private(set) var order: [String] = []
    @Published private(set) var folders: [LibraryFolder] = []

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("library-layout.json")
    }

    init() { load() }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(LibraryLayoutData.self, from: data)
        else { return }
        order = decoded.order
        folders = decoded.folders
    }

    private func save() {
        let data = LibraryLayoutData(order: order, folders: folders)
        if let encoded = try? JSONEncoder().encode(data) {
            try? encoded.write(to: fileURL, options: .atomic)
        }
    }

    static func folderToken(_ folderId: String) -> String { return "folder:" + folderId }

    static func folderId(fromToken token: String) -> String? {
        guard token.hasPrefix("folder:") else { return nil }
        return String(token.dropFirst("folder:".count))
    }

    static func isFolderToken(_ token: String) -> Bool {
        return token.hasPrefix("folder:")
    }

    func folder(id: String) -> LibraryFolder? {
        return folders.first(where: { $0.id == id })
    }

    func folder(containing entryId: String) -> LibraryFolder? {
        return folders.first(where: { $0.memberIds.contains(entryId) })
    }

    var topLevelEntryIds: [String] {
        return order.filter { !Self.isFolderToken($0) }
    }

    /// 与现行条目对账：删掉不存在的成员/令牌，剩 1 个的文件夹自动解散
    /// （成员回到文件夹原位置），新条目（导入/订阅新增）追加主网格末尾。
    func reconcile(validIds: [String]) {
        let oldOrder = order
        let oldFolders = folders
        let valid = Set(validIds)

        // 成员去重（跨文件夹只留第一处）+ 剔除已删条目
        var seenMembers = Set<String>()
        for i in folders.indices {
            var kept: [String] = []
            for memberId in folders[i].memberIds
            where valid.contains(memberId) && !seenMembers.contains(memberId) {
                seenMembers.insert(memberId)
                kept.append(memberId)
            }
            folders[i].memberIds = kept
        }

        var newOrder: [String] = []
        for token in order {
            if let folderId = Self.folderId(fromToken: token) {
                guard let f = folder(id: folderId) else { continue }
                if f.memberIds.count >= 2 {
                    if !newOrder.contains(token) { newOrder.append(token) }
                } else {
                    // 剩 1 个自动解散回主网格原位置；空文件夹直接消失
                    for memberId in f.memberIds where !newOrder.contains(memberId) {
                        newOrder.append(memberId)
                    }
                }
            } else if valid.contains(token) {
                // 已在存续文件夹里的条目不应再占顶层位置（防数据损坏双显）
                let inSurvivingFolder = folders.contains(where: {
                    $0.memberIds.count >= 2 && $0.memberIds.contains(token)
                })
                if !inSurvivingFolder && !newOrder.contains(token) {
                    newOrder.append(token)
                }
            }
        }
        folders.removeAll { $0.memberIds.count < 2 }
        // 令牌丢失的文件夹补回末尾，不丢归属
        for f in folders where !newOrder.contains(Self.folderToken(f.id)) {
            newOrder.append(Self.folderToken(f.id))
        }
        // 新条目进主网格末尾
        var placed = Set(newOrder)
        for f in folders { placed.formUnion(f.memberIds) }
        for entryId in validIds where !placed.contains(entryId) {
            newOrder.append(entryId)
            placed.insert(entryId)
        }

        if newOrder != order { order = newOrder }
        if order != oldOrder || folders != oldFolders { save() }
    }

    /// 剩 1 个（或空）的文件夹解散，成员回到文件夹原位置。
    private func dissolveSmallFolders() {
        var newOrder: [String] = []
        for token in order {
            if let folderId = Self.folderId(fromToken: token),
               let f = folder(id: folderId), f.memberIds.count < 2 {
                for memberId in f.memberIds where !newOrder.contains(memberId) {
                    newOrder.append(memberId)
                }
            } else if !newOrder.contains(token) {
                newOrder.append(token)
            }
        }
        order = newOrder
        folders.removeAll { $0.memberIds.count < 2 }
    }

    /// 主网格拖动排序：把 dragged 令牌移到 target 前/后。
    func moveToken(_ dragged: String, target: String, after: Bool) {
        guard dragged != target, let from = order.firstIndex(of: dragged) else { return }
        order.remove(at: from)
        guard let targetIndex = order.firstIndex(of: target) else {
            order.insert(dragged, at: min(from, order.count))
            save()
            return
        }
        order.insert(dragged, at: after ? targetIndex + 1 : targetIndex)
        save()
    }

    /// 拖条目到另一条目上合并建夹，文件夹占目标条目原位置。
    func merge(draggedEntryId: String, targetEntryId: String) -> LibraryFolder? {
        guard draggedEntryId != targetEntryId,
              folder(containing: draggedEntryId) == nil,
              folder(containing: targetEntryId) == nil,
              order.contains(draggedEntryId),
              order.contains(targetEntryId)
        else { return nil }
        let newFolder = LibraryFolder(id: UUID().uuidString, name: "文件夹",
                                      memberIds: [targetEntryId, draggedEntryId])
        order.removeAll { $0 == draggedEntryId }
        guard let targetIndex = order.firstIndex(of: targetEntryId) else { return nil }
        order[targetIndex] = Self.folderToken(newFolder.id)
        folders.append(newFolder)
        save()
        return newFolder
    }

    /// 选择式新建文件夹（编辑态「新建文件夹」按钮），成员须为顶层条目。
    func createFolder(name: String, memberIds: [String]) -> LibraryFolder? {
        let members = memberIds.filter { order.contains($0) }
        guard members.count >= 2 else { return nil }
        let firstIndex = members.compactMap { order.firstIndex(of: $0) }.min() ?? order.count
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let newFolder = LibraryFolder(id: UUID().uuidString,
                                      name: trimmed.isEmpty ? "文件夹" : trimmed,
                                      memberIds: members)
        order.removeAll { members.contains($0) }
        order.insert(Self.folderToken(newFolder.id), at: min(firstIndex, order.count))
        folders.append(newFolder)
        save()
        return newFolder
    }

    /// 条目移入文件夹（顶层或另一文件夹均可）；来源文件夹剩 1 个自动解散。
    func addToFolder(entryId: String, folderId: String) {
        guard let targetIndex = folders.firstIndex(where: { $0.id == folderId }),
              !folders[targetIndex].memberIds.contains(entryId)
        else { return }
        for i in folders.indices where folders[i].id != folderId {
            folders[i].memberIds.removeAll { $0 == entryId }
        }
        order.removeAll { $0 == entryId }
        folders[targetIndex].memberIds.append(entryId)
        dissolveSmallFolders()
        save()
    }

    /// 条目移出文件夹，落到文件夹令牌之后；剩 1 个自动解散。
    func removeFromFolder(entryId: String) {
        guard let source = folder(containing: entryId) else { return }
        if let i = folders.firstIndex(where: { $0.id == source.id }) {
            folders[i].memberIds.removeAll { $0 == entryId }
        }
        if let tokenIndex = order.firstIndex(of: Self.folderToken(source.id)) {
            order.insert(entryId, at: tokenIndex + 1)
        } else {
            order.append(entryId)
        }
        dissolveSmallFolders()
        save()
    }

    /// 文件夹内拖动排序。
    func moveMember(folderId: String, dragged: String, target: String, after: Bool) {
        guard dragged != target,
              let folderIndex = folders.firstIndex(where: { $0.id == folderId }),
              let from = folders[folderIndex].memberIds.firstIndex(of: dragged)
        else { return }
        folders[folderIndex].memberIds.remove(at: from)
        guard let targetIndex = folders[folderIndex].memberIds.firstIndex(of: target) else {
            folders[folderIndex].memberIds.insert(
                dragged, at: min(from, folders[folderIndex].memberIds.count))
            save()
            return
        }
        folders[folderIndex].memberIds.insert(dragged, at: after ? targetIndex + 1 : targetIndex)
        save()
    }

    func rename(folderId: String, name: String) {
        guard let i = folders.firstIndex(where: { $0.id == folderId }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        folders[i].name = trimmed.isEmpty ? "文件夹" : trimmed
        save()
    }

    /// 解散文件夹，成员保留并回到文件夹原位置。
    func dissolve(folderId: String) {
        guard let f = folder(id: folderId) else { return }
        if let tokenIndex = order.firstIndex(of: Self.folderToken(folderId)) {
            order.remove(at: tokenIndex)
            order.insert(contentsOf: f.memberIds, at: tokenIndex)
        } else {
            order.append(contentsOf: f.memberIds)
        }
        folders.removeAll { $0.id == folderId }
        save()
    }

    /// 只删文件夹记录（连内容一起删时，内容由调用方逐个删源）。
    /// restoringEntryIds（固定入口如网盘，不可删）回到文件夹原位置
    /// 顶层：旧版删夹连固定格一起从 order 摘掉，条目还在 entries 里
    /// 却整格消失、要等 reconcile 才回来，等于把不可删格删了。
    func deleteFolderRecord(folderId: String, restoringEntryIds: [String] = []) {
        let token = Self.folderToken(folderId)
        let index = order.firstIndex(of: token)
        order.removeAll { $0 == token }
        folders.removeAll { $0.id == folderId }
        let restoring = restoringEntryIds.filter { !order.contains($0) }
        if !restoring.isEmpty {
            order.insert(contentsOf: restoring,
                         at: min(index ?? order.count, order.count))
        }
        save()
    }

    /// 条目被删时从布局移除；所在文件夹剩 1 个自动解散。
    func removeEntry(_ entryId: String) {
        order.removeAll { $0 == entryId }
        for i in folders.indices {
            folders[i].memberIds.removeAll { $0 == entryId }
        }
        dissolveSmallFolders()
        save()
    }
}

// MARK: 图标与格子

struct LibraryEntryIcon: View {
    let entry: LibraryEntry
    let size: CGFloat

    private var candidates: [String] {
        entry.module?.libraryIconURLs ?? []
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(iconGradient)
            if let text = entry.module?.libraryIconText {
                // emoji/短文本形态 icon 直接显字，不当图片 URL 拉
                Text(text)
                    .font(.system(size: size * 0.5))
            } else if let first = candidates.first {
                // 候选链（落盘 icon→代码字面量→site favicon 三档）
                // 走 PosterImage 三级缓存+兜底链逐档试；透明占位
                // 露出底下符号，全档失败不留破图（G114）
                Image(systemName: symbolName)
                    .font(.system(size: size * 0.42))
                    .foregroundStyle(.white)
                PosterImage(urlString: first, module: entry.module,
                            baseURL: entry.module?.imageBaseURL,
                            fallbackURLStrings: Array(candidates.dropFirst()),
                            transparentPlaceholder: true)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
            } else {
                Image(systemName: symbolName)
                    .font(.system(size: size * 0.42))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }

    private var symbolName: String {
        switch entry.payload {
        case .module: return "film.fill"
        case .cat: return "cat.fill"
        case .emby: return "server.rack"
        case .netdisk: return "externaldrive.fill"
        }
    }

    private var iconGradient: LinearGradient {
        switch entry.payload {
        case .emby: return Theme.embyGradient
        case .cat: return Theme.catGradient
        case .module, .netdisk: return Theme.gradient
        }
    }
}

/// 文件夹格图标：3x3 迷你图标预览（录屏样式，浅底圆角方块内 9 格）。
struct LibraryFolderIcon: View {
    let folder: LibraryFolder
    let entriesById: [String: LibraryEntry]
    let size: CGFloat

    var body: some View {
        let mini = size * 0.255
        let gap = size * 0.055
        RoundedRectangle(cornerRadius: size * 0.22)
            .fill(Color.black.opacity(0.06))
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.22)
                    .stroke(Theme.separator, lineWidth: 1))
            .frame(width: size, height: size)
            .overlay {
                VStack(spacing: gap) {
                    ForEach(0..<3, id: \.self) { row in
                        HStack(spacing: gap) {
                            ForEach(0..<3, id: \.self) { col in
                                miniIcon(at: row * 3 + col, mini: mini)
                            }
                        }
                    }
                }
            }
            .frame(width: size, height: size)
    }

    @ViewBuilder
    private func miniIcon(at index: Int, mini: CGFloat) -> some View {
        if index < folder.memberIds.count,
           let entry = entriesById[folder.memberIds[index]] {
            LibraryEntryIcon(entry: entry, size: mini)
        } else {
            RoundedRectangle(cornerRadius: mini * 0.22)
                .fill(Color.black.opacity(0.05))
                .frame(width: mini, height: mini)
        }
    }
}

/// 方块格子：图标（约格宽 60%）+ 名称 2 行 + 版本/副标题小字。
struct LibraryCell<Icon: View>: View {
    let title: String
    let subtitle: String
    var badge: String? = nil
    let iconSize: CGFloat
    var highlighted: Bool = false
    @ViewBuilder var icon: Icon

    var body: some View {
        VStack(spacing: 6) {
            icon.frame(width: iconSize, height: iconSize)
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(height: 34, alignment: .top)
            if let badge {
                Text(badge)
                    .font(.caption2.bold())
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Theme.accentSoft, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.horizontal, 4)
        // 无卡面罩子：图标+名称直接落在页面底上（2026-12-21 真机：
        // 每格白罩子+Hamo 副标题累赘）；仅拖放高亮时显 accent 底边。
        // subtitle 保留入参供无障碍/搜索，不再渲染
        .background(highlighted ? Theme.accentSoft : Color.clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .overlay {
            if highlighted {
                RoundedRectangle(cornerRadius: Theme.Radius.l)
                    .stroke(Theme.accent, lineWidth: 2)
            }
        }
        .scaleEffect(highlighted ? 1.04 : 1)
        .animation(Theme.Motion.base, value: highlighted)
        // 媒体库不抖动(2026-12-22用户令直接去掉):编辑态
        // 只显删除钮/拖放区,格子静止
        .contentShape(Rectangle())
    }
}

// MARK: 拖放

enum LibraryDropZone: Hashable {
    case before
    case center
    case after
}

/// 格子分三区落点：左右边缘 = 排序插入，中心 = 合并建夹 / 移入文件夹。
struct LibraryDropDelegate: DropDelegate {
    let token: String
    let zone: LibraryDropZone
    @Binding var draggingToken: String?
    @Binding var hoverToken: String?
    @Binding var hoverZone: LibraryDropZone?
    var onDrop: (String, String, LibraryDropZone) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard let dragging = draggingToken else { return false }
        return dragging != token
    }

    func dropEntered(info: DropInfo) {
        guard let dragging = draggingToken, dragging != token else { return }
        hoverToken = token
        hoverZone = zone
    }

    func dropExited(info: DropInfo) {
        if hoverToken == token && hoverZone == zone {
            hoverToken = nil
            hoverZone = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let dragging = draggingToken, dragging != token else { return false }
        onDrop(dragging, token, zone)
        draggingToken = nil
        hoverToken = nil
        hoverZone = nil
        return true
    }
}

/// 进入模块缩放过渡：iOS 17 无 navigationTransition(.zoom)（18 才有），
/// 目标页出现时 0.96→1 缩放+淡入 spring，近似录屏图标展开进模块。
struct EntryZoomIn: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .scaleEffect(shown || reduceMotion ? 1 : 0.96)
            .opacity(shown || reduceMotion ? 1 : 0)
            .onAppear {
                if reduceMotion { shown = true }
                else { withAnimation(Theme.Motion.base) { shown = true } }
            }
    }
}

@ViewBuilder
func libraryEntryDestination(_ entry: LibraryEntry) -> some View {
    switch entry.payload {
    case .module(let m):
        ModuleHomeView(module: m).modifier(EntryZoomIn())
    case .cat(let base):
        CatHomeView(base: base).modifier(EntryZoomIn())
    case .emby(let server):
        EmbyHomeView(server: server).modifier(EntryZoomIn())
    case .netdisk:
        NetdiskView().modifier(EntryZoomIn())
    }
}

// MARK: 媒体库（方块网格 + 文件夹）

/// 文件夹源格图标的锚点（folderId → 图标 bounds）。
/// 开合动画不用 matchedGeometryEffect：旧实现只把卡片本体绑形变、
/// 标题行只做原地 opacity transition、卡内固定宽度网格不随形变
/// frame 缩放而溢出裁剪外，收回时标题/「整理」残留、成员图标
/// 半透明散射到网格上（2026-12-20 20:51 真机录屏）。改实测源格
/// frame，展开层（标题+卡+成员同一层）整体 scale+offset 缩回
/// 源格位置后才卸载，成员不单独飞散、标题不残留。
private struct FolderCellAnchorKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>],
                       nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// 展开层实测尺寸（标题+卡），算缩回源格的 scale 用。
private struct FolderCardSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

struct LibraryView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var layout = LibraryLayoutStore()
    @AppStorage("catBase") private var catBase = ""

    @State private var showImport = false
    @State private var showAddEmby = false
    @State private var showAddCat = false
    @State private var showGlobalSearch = false
    @State private var configModule: JSModule?
    @State private var alertMessage: String?

    @State private var searchText = ""
    @State private var editing = false
    @State private var draggingToken: String?
    @State private var hoverToken: String?
    @State private var hoverZone: LibraryDropZone?
    @State private var navEntry: LibraryEntry?
    @State private var openFolderId: String?
    @State private var renameFolderId: String?
    @State private var renameText = ""
    @State private var pendingDeleteEntry: LibraryEntry?
    @State private var pendingDeleteFolder: LibraryFolder?
    @State private var showCreateFolder = false
    @State private var createName = ""
    @State private var selectedForCreate: Set<String> = []

    // 文件夹开合状态机（单入口，所有路径统一走 open/close）：
    // openFolderId = 展开层已挂载（含收回动画中）；folderExpanded =
    // 展开目标态（false 时整层缩在源格位置）；folderClosing = 收回
    // 动画中（可反向重开）；closingFolderId = 收回后要改数据
    // （解散/删除），期间禁重开。收回先动画、后卸载、最后改数据，
    // 不再同事务改 openFolderId 让过渡层与网格层双份渲染。
    @State private var folderExpanded = false
    @State private var folderClosing = false
    @State private var folderCardSize: CGSize = .zero
    @State private var folderAnimGeneration = 0
    @State private var closingFolderId: String? = nil

    private func openFolder(_ id: String) {
        guard closingFolderId != id else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        folderAnimGeneration += 1
        if openFolderId == id {
            // 收回动画中重开同夹：反向展开，不卸载不重测
            folderClosing = false
            withAnimation(reduceMotion ? nil : Theme.Motion.base) {
                folderExpanded = true
            }
            return
        }
        // 先以缩回态挂载，实测到展开层尺寸后由 onPreferenceChange
        // 触发展开动画（首帧在源格位置，不闪大卡）
        folderClosing = false
        folderExpanded = reduceMotion
        folderCardSize = .zero
        openFolderId = id
        // 兜底：尺寸 preference 若未回调也不许卡在缩回态（scale 有
        // geo 宽度近似值，照样从源格位置展开）
        let generation = folderAnimGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard generation == folderAnimGeneration, openFolderId == id,
                  !folderExpanded, !folderClosing, !reduceMotion else { return }
            withAnimation(Theme.Motion.base) { folderExpanded = true }
        }
    }

    private func closeFolder() {
        guard openFolderId != nil, !folderClosing else { return }
        if reduceMotion {
            resetFolderOverlay()
            return
        }
        folderClosing = true
        folderAnimGeneration += 1
        let generation = folderAnimGeneration
        withAnimation(Theme.Motion.base) {
            folderExpanded = false
        }
        // spring（response 0.34）+ 末段淡出约 0.45s 落定后才卸载；
        // 提前卸载就是旧版散乱残影的来源之一
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard generation == folderAnimGeneration else { return }
            resetFolderOverlay()
        }
    }

    private func resetFolderOverlay() {
        folderAnimGeneration += 1
        openFolderId = nil
        folderExpanded = false
        folderClosing = false
        folderCardSize = .zero
    }

    // 解散/删除若与关浮层同事务，源格与浮层数据源同帧消失，缩回
    // 无落点被截断闪消。先关浮层缩回源格，卸载后再改数据。
    private func mutateFolderAfterClose(_ folder: LibraryFolder,
                                        _ mutate: @escaping () -> Void) {
        guard openFolderId == folder.id else {
            withAnimation(reduceMotion ? nil : Theme.Motion.base) { mutate() }
            return
        }
        closingFolderId = folder.id
        closeFolder()
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (reduceMotion ? 0 : 0.5)) {
            closingFolderId = nil
            withAnimation(reduceMotion ? nil : Theme.Motion.base) { mutate() }
        }
    }

    /// 打开中的文件夹只剩 2 个成员时，移出/移入别夹/删除成员都会
    /// 触发自动解散：先收回动画再改数据，不让浮层数据源先消失。
    private func mutateAfterCloseIfOpenFolderDissolves(
        entryId: String, _ mutate: @escaping () -> Void) {
        if let folderId = openFolderId, closingFolderId == nil,
           let folder = layout.folder(id: folderId),
           folder.memberIds.contains(entryId), folder.memberIds.count <= 2 {
            mutateFolderAfterClose(folder, mutate)
        } else {
            mutate()
        }
    }

    private enum CellContext: Equatable {
        case main
        case folder(String)
        case search
    }

    private var entries: [LibraryEntry] {
        var list = store.modules.map { LibraryEntry(payload: .module($0)) }
        if !catBase.isEmpty { list.append(LibraryEntry(payload: .cat(catBase))) }
        list.append(contentsOf: embyStore.servers.map { LibraryEntry(payload: .emby($0)) })
        // 网盘固定格恒入列（无账号也显，点进 NetdiskView 登录/管理）
        list.append(LibraryEntry(payload: .netdisk))
        return list
    }

    private var entriesById: [String: LibraryEntry] {
        return Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var validIds: [String] { return entries.map { $0.id } }

    private var searchQuery: String {
        return searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack { libraryContent }
    }
    private var libraryContent: AnyView { libraryStage4 }
    private var libraryStage1: AnyView { AnyView(
            ZStack {
                Theme.bg.ignoresSafeArea()
                if entries.isEmpty {
                    emptyState
                } else {
                    GeometryReader { geo in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                if !store.pausedModules.isEmpty { modulePausedBanner }
                                if !store.availableUpdates.isEmpty { moduleUpdateBanner }
                                if editing { editBar }
                                if searchQuery.isEmpty {
                                    mainGrid(width: geo.size.width - 32)
                                } else {
                                    searchGrid(width: geo.size.width - 32)
                                }
                            }
                            .padding(16)
                        }
                        // Rex 式下拉刷新：查模块新版（只查不装，结果弹报）
                        .refreshable { await checkModuleUpdates() }
                    }
                }
            }
            // 展开层挂在网格之上，源格锚点经 preference 传入算缩回落点
            .overlayPreferenceValue(FolderCellAnchorKey.self) { anchors in
                Group {
                    if let folderId = openFolderId,
                       let folder = layout.folder(id: folderId) {
                        folderOverlay(folder, sourceAnchor: anchors[folderId])
                    }
                }
            }
            .navigationTitle("媒体库")
            .searchable(text: $searchText, prompt: "搜索模块、猫源、Emby、网盘")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !entries.isEmpty {
                        Button { toggleEditing() } label: {
                            Text(editing ? "完成" : "整理")
                                .fontWeight(editing ? .bold : .regular)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { showImport = true } label: { Label("添加模块", systemImage: "puzzlepiece.extension") }
                        Button {
                            Task { await checkModuleUpdates() }
                        } label: {
                            Label(store.checkingUpdates ? "检查更新中…" : "检查模块更新",
                                  systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(store.checkingUpdates)
                        if !store.availableUpdates.isEmpty {
                            Button {
                                Task { await updateAllModules() }
                            } label: {
                                Label("一键更新全部（\(store.availableUpdates.count)）",
                                      systemImage: "arrow.down.circle.fill")
                            }
                        }
                        Button { showAddEmby = true } label: { Label("添加 Emby", systemImage: "server.rack") }
                        Button { showAddCat = true } label: { Label("添加猫源", systemImage: "cat") }
                        Button { showGlobalSearch = true } label: { Label("全局搜索", systemImage: "magnifyingglass") }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
    ) }
    private var libraryStage2: AnyView { AnyView(libraryStage1
            .navigationDestination(item: $navEntry) { entry in
                libraryEntryDestination(entry)
            }
            .sheet(isPresented: $showImport) { ImportView() }
            .sheet(isPresented: $showAddEmby) { AddEmbyView() }
            .sheet(isPresented: $showAddCat) { AddCatView() }
            .fullScreenCover(isPresented: $showGlobalSearch) { GlobalSearchView() }
            .sheet(item: $configModule) { m in ModuleConfigView(module: m) }
            .sheet(isPresented: $showCreateFolder) { createFolderSheet }
    ) }
    private var libraryStage3: AnyView { AnyView(libraryStage2
            .alert("模块更新", isPresented: Binding(get: { alertMessage != nil },
                                                    set: { if !$0 { alertMessage = nil } })) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
            .alert("文件夹名称", isPresented: Binding(get: { renameFolderId != nil },
                                                      set: { if !$0 { renameFolderId = nil } })) {
                TextField("名称", text: $renameText)
                Button("保存") {
                    if let folderId = renameFolderId {
                        layout.rename(folderId: folderId, name: renameText)
                    }
                    renameFolderId = nil
                }
                Button("取消", role: .cancel) { renameFolderId = nil }
            } message: {
                Text("空名称将恢复为「文件夹」")
            }
    ) }
    private var libraryStage4: AnyView { AnyView(libraryStage3
            .confirmationDialog(pendingDeleteEntry.map { "删除「\($0.title)」？" } ?? "删除？",
                                isPresented: Binding(get: { pendingDeleteEntry != nil },
                                                     set: { if !$0 { pendingDeleteEntry = nil } }),
                                titleVisibility: .visible) {
                if let entry = pendingDeleteEntry, !entry.isFixed {
                    Button(entry.deleteLabel, role: .destructive) {
                        pendingDeleteEntry = nil
                        deleteEntry(entry)
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteEntry = nil }
            } message: {
                Text(pendingDeleteEntry?.isFixed == true
                     ? "固定入口不可删除"
                     : "删除后不可恢复")
            }
            .confirmationDialog(pendingDeleteFolder.map { "文件夹「\($0.name)」" } ?? "文件夹",
                                isPresented: Binding(get: { pendingDeleteFolder != nil },
                                                     set: { if !$0 { pendingDeleteFolder = nil } }),
                                titleVisibility: .visible) {
                if let folder = pendingDeleteFolder {
                    Button("解散文件夹（保留内容）") {
                        pendingDeleteFolder = nil
                        mutateFolderAfterClose(folder) {
                            layout.dissolve(folderId: folder.id)
                        }
                    }
                    Button("删除文件夹及全部内容", role: .destructive) {
                        pendingDeleteFolder = nil
                        deleteFolderAll(folder)
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteFolder = nil }
            } message: {
                Text(deleteFolderMessage)
            }
            .onAppear { layout.reconcile(validIds: validIds) }
            .onChange(of: validIds) { ids in layout.reconcile(validIds: ids) }
            .onChange(of: layout.folders) { _ in
                // 数据源已消失（外部解散/删除）无从缩回，硬重置状态，
                // 不留 folderExpanded 残态影响下一次打开
                if let folderId = openFolderId, layout.folder(id: folderId) == nil,
                   closingFolderId != folderId {
                    resetFolderOverlay()
                }
            }
    ) }

    /// 异常自动暂停横幅（Rex 1.3 靠齐片1）：明示哪个模块
    /// 为何被暂停，一键恢复全部；单模块恢复走长按菜单。
    private var modulePausedBanner: some View {
        let paused = store.modules.filter {
            store.pausedModules[$0.id] != nil
        }
        return HStack(spacing: 12) {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(store.pausedModules.count) 个模块已自动暂停")
                    .font(.subheadline.bold())
                Text(paused.prefix(3).map { module in
                    let reason = store.pausedModules[module.id]?
                        .pauseReason ?? "行为异常"
                    return "\(module.name)：\(reason)"
                }.joined(separator: "；"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("一键恢复") { store.resumeAllPausedModules() }
                .font(.subheadline.bold())
                .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(Theme.accentSoft,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.m))
    }

    /// 条目暂停态（仅模块条目）：角标/菜单/无障碍共用
    private func pausedState(_ entry: LibraryEntry)
        -> ModulePauseState? {
        guard let module = entry.module else { return nil }
        return store.pausedModules[module.id]
    }

    /// Rex 式更新横幅：查到新版常驻提示，一键更新全部
    private var moduleUpdateBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(store.availableUpdates.count) 个模块有新版")
                    .font(.subheadline.bold())
                Text(store.availableUpdates.prefix(3).map { $0.line }.joined(separator: "；"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("一键更新") { Task { await updateAllModules() } }
                .font(.subheadline.bold())
                .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
    }

    private func checkModuleUpdates() async {
        alertMessage = await store.checkForUpdates().summary
    }

    private func updateAllModules() async {
        alertMessage = await store.updateAllModules().summary
    }

    private var editBar: some View {
        HStack(spacing: 12) {
            Text("拖动排序 · 拖到条目上合并成文件夹 · 拖到文件夹上移入")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button {
                createName = ""
                selectedForCreate = []
                showCreateFolder = true
            } label: {
                Label("新建文件夹", systemImage: "folder.badge.plus")
                    .font(.footnote.bold())
            }
            .buttonStyle(PressableButtonStyle())
        }
    }

    private func toggleEditing() {
        if !editing { searchText = "" }
        withAnimation(Theme.Motion.base) { editing.toggle() }
        if editing {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } else {
            draggingToken = nil
            hoverToken = nil
            hoverZone = nil
        }
    }

    // MARK: 网格几何（竖屏 3 列，横屏自适应更多列）

    private func columnCount(width: CGFloat) -> Int {
        if width < 520 { return 4 }
        return max(5, Int((width + 12) / 104))
    }

    private func gridColumns(width: CGFloat) -> [GridItem] {
        return Array(repeating: GridItem(.flexible(), spacing: 12),
                     count: columnCount(width: width))
    }

    private func iconSize(width: CGFloat, columns: Int? = nil) -> CGFloat {
        let cols = CGFloat(columns ?? columnCount(width: width))
        let cellWidth = (width - (cols - 1) * 12) / cols
        return cellWidth * 0.78
    }

    @ViewBuilder
    private func mainGrid(width: CGFloat) -> some View {
        gridContent(width: width)
    }

    // 靠齐5 主区按来源分组：模块/猫源/Emby/网盘分区标题+各自网格。
    // 组内保持 layout.order 原序，格子点击/菜单/拖放逻辑全走原
    // tokenCell 不变；文件夹按首个成员来源归组（无成员归模块区）；
    // 空分区不显标题。搜索网格不分组（原样）。
    private func sourceGroup(ofToken token: String,
                             byId: [String: LibraryEntry]) -> Int? {
        if let folderId = LibraryLayoutStore.folderId(fromToken: token),
           let folder = layout.folder(id: folderId) {
            for memberId in folder.memberIds {
                if let entry = byId[memberId] { return sourceGroup(of: entry) }
            }
            return 0
        }
        guard let entry = byId[token] else { return nil }
        return sourceGroup(of: entry)
    }
    private func sourceGroup(of entry: LibraryEntry) -> Int {
        switch entry.payload {
        case .module: return 0
        case .cat: return 1
        case .emby: return 2
        case .netdisk: return 3
        }
    }
    private func gridContent(width: CGFloat) -> some View {
        // entriesById 只建一次、单遍分桶：旧版每 token 调
        // sourceGroup 重建整字典、4 组各扫一遍，O(n²)
        let byId = entriesById
        var buckets: [[(offset: Int, element: String)]] =
            [[], [], [], []]
        for pair in layout.order.enumerated() {
            if let group = sourceGroup(ofToken: pair.element,
                                       byId: byId) {
                buckets[group].append(pair)
            }
        }
        let groups: [(String, [(offset: Int, element: String)])] =
            ["模块", "猫源", "Emby", "网盘"].enumerated()
                .compactMap { group, title in
                    buckets[group].isEmpty
                        ? nil : (title, buckets[group])
                }
        return VStack(alignment: .leading, spacing: 22) {
            ForEach(groups, id: \.0) { group in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Text(group.0).font(.title3.bold())
                        Text("\(group.1.count)").font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: gridColumns(width: width), spacing: 16) {
                        ForEach(group.1, id: \.element) { pair in
                            tokenCell(token: pair.element, index: pair.offset,
                                      width: width, byId: byId)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func tokenCell(token: String, index: Int, width: CGFloat,
                           byId: [String: LibraryEntry]) -> some View {
        if let folderId = LibraryLayoutStore.folderId(fromToken: token),
           let folder = layout.folder(id: folderId) {
            folderCell(folder, index: index, width: width,
                       byId: byId, context: .main)
        } else if let entry = byId[token] {
            entryCell(entry, index: index, width: width,
                      byId: byId, context: .main)
        } else {
            Color.clear.frame(height: 1)
        }
    }

    @ViewBuilder
    private func searchGrid(width: CGFloat) -> some View {
        let byId = entriesById
        let query = searchQuery
        let matchedFolders = layout.folders.filter {
            $0.name.localizedCaseInsensitiveContains(query)
        }
        let matchedEntries = entries.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                $0.subtitle.localizedCaseInsensitiveContains(query)
        }
        if matchedFolders.isEmpty && matchedEntries.isEmpty {
            Text("没有找到「\(query)」")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else {
            LazyVGrid(columns: gridColumns(width: width), spacing: 16) {
                ForEach(Array(matchedFolders.enumerated()), id: \.element.id) { pair in
                    folderCell(pair.element, index: pair.offset,
                               width: width, byId: byId, context: .search)
                }
                ForEach(Array(matchedEntries.enumerated()), id: \.element.id) { pair in
                    entryCell(pair.element, index: pair.offset,
                              width: width, byId: byId, context: .search)
                }
            }
        }
    }

    private func searchBadge(_ entry: LibraryEntry, context: CellContext) -> String? {
        guard context == .search,
              let folder = layout.folder(containing: entry.id)
        else { return nil }
        return "在「\(folder.name)」文件夹"
    }

    // MARK: 格子

    @ViewBuilder
    private func entryCell(_ entry: LibraryEntry, index: Int, width: CGFloat,
                           byId: [String: LibraryEntry],
                           context: CellContext) -> some View {
        let highlighted = editing && hoverToken == entry.id &&
            hoverZone == .center && draggingToken != entry.id
        let cellColumns: Int? = { if case .folder = context { return 3 }; return nil }()
        let cell = LibraryCell(title: entry.title, subtitle: entry.subtitle,
                               badge: pausedState(entry) != nil
                                   ? "已暂停"
                                   : searchBadge(entry, context: context),
                               iconSize: iconSize(width: width, columns: cellColumns),
                               highlighted: highlighted) {
            LibraryEntryIcon(entry: entry, size: iconSize(width: width, columns: cellColumns))
        }
        let content = ZStack(alignment: .topLeading) {
            Button {
                if !editing {
                    navEntry = entry
                }
            } label: {
                cell
            }
            .buttonStyle(PressableButtonStyle())
            if editing && context != .search {
                dropZones(token: entry.id, onTap: nil) { dragged, target, zone in
                    handleDrop(dragged: dragged, target: target, zone: zone, context: context)
                }
            }
            if editing && !entry.isFixed {
                deleteBadge(label: entry.deleteLabel) { pendingDeleteEntry = entry }
            }
            dropEdgeIndicator(token: entry.id)
        }
        Group {
            if context == .search {
                content
            } else {
                content
                    .onDrag {
                        beginDrag(token: entry.id)
                        return NSItemProvider(object: entry.id as NSString)
                    } preview: {
                        cell
                            .frame(width: width / CGFloat(columnCount(width: width)))
                            .scaleEffect(1.05)
                            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    }
            }
        }
        .contextMenu { entryMenu(entry, context: context) }
        .accessibilityLabel(pausedState(entry) != nil
            ? "\(entry.title)，已自动暂停，\(entry.subtitle)"
            : "\(entry.title)，\(entry.subtitle)")
    }

    @ViewBuilder
    private func folderCell(_ folder: LibraryFolder, index: Int, width: CGFloat,
                            byId: [String: LibraryEntry],
                            context: CellContext) -> some View {
        let token = LibraryLayoutStore.folderToken(folder.id)
        let highlighted = editing && hoverToken == token &&
            hoverZone == .center && draggingToken != token &&
            !(draggingToken.map { LibraryLayoutStore.isFolderToken($0) } ?? false)
        let hasPausedMember = folder.memberIds.contains { memberId in
            byId[memberId].flatMap { pausedState($0) } != nil
        }
        let cell = LibraryCell(title: folder.name,
                               subtitle: "\(folder.memberIds.count) 个条目",
                               badge: hasPausedMember ? "含已暂停模块" : nil,
                               iconSize: iconSize(width: width),
                               highlighted: highlighted) {
            LibraryFolderIcon(folder: folder, entriesById: byId,
                              size: iconSize(width: width))
                // 上报图标 frame 作展开层缩回落点（锚点不触发状态更新）
                .anchorPreference(key: FolderCellAnchorKey.self, value: .bounds) {
                    [folder.id: $0]
                }
        }
        // 拖拽预览不带锚点：预览与源格同 id 双注册会抢落点
        let previewCell = LibraryCell(title: folder.name,
                                      subtitle: "\(folder.memberIds.count) 个条目",
                                      iconSize: iconSize(width: width),
                                      highlighted: highlighted) {
            LibraryFolderIcon(folder: folder, entriesById: byId,
                              size: iconSize(width: width))
        }
        let content = ZStack(alignment: .topLeading) {
            Button {
                openFolder(folder.id)
            } label: {
                cell
            }
            // plain：Pressable 的 scale+opacity 与开合动画同跑是残影
            // 第二动画，文件夹格不用（触感在 openFolder 给）
            .buttonStyle(.plain)
            if editing && context != .search {
                dropZones(token: token, onTap: { openFolder(folder.id) }) { dragged, target, zone in
                    handleDrop(dragged: dragged, target: target, zone: zone, context: context)
                }
            }
            if editing {
                deleteBadge(label: "删除文件夹") { pendingDeleteFolder = folder }
            }
            dropEdgeIndicator(token: token)
        }
        Group {
            if context == .search {
                content
            } else {
                content
                    .onDrag {
                        beginDrag(token: token)
                        return NSItemProvider(object: token as NSString)
                    } preview: {
                        previewCell
                            .frame(width: width / CGFloat(columnCount(width: width)))
                            .scaleEffect(1.05)
                            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    }
            }
        }
        // 展开中源格整格透明（含删除角标，旧版角标是格外兄弟视图
        // 不随格透明、编辑态打开会悬浮残留）；收回末段展开层缩到
        // 源格位置并淡出时源格才延迟淡回，不与成员图标双份重叠。
        // 挂载首帧 folderExpanded=false 源格仍显，展开触发才隐藏。
        .opacity(openFolderId == folder.id && folderExpanded ? 0 : 1)
        .animation(folderExpanded ? Theme.Motion.fade
                                  : Theme.Motion.fade.delay(0.22),
                   value: folderExpanded)
        .contextMenu { folderMenu(folder) }
        .accessibilityLabel("文件夹 \(folder.name)，\(folder.memberIds.count) 个条目")
    }

    /// 排序落点指示：hover before/after 区显 accent 竖条
    /// （旧版只有中心合并高亮，排序落点无反馈像拖不动）
    @ViewBuilder
    private func dropEdgeIndicator(token: String) -> some View {
        if editing, hoverToken == token,
           hoverZone == .before || hoverZone == .after {
            HStack {
                if hoverZone == .after { Spacer() }
                Capsule().fill(Theme.accent)
                    .frame(width: 3)
                    .padding(.vertical, 6)
                if hoverZone == .before { Spacer() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    private func deleteBadge(label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color.white).frame(width: 22, height: 22)
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(Theme.live)
            }
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
        }
        .buttonStyle(PressableButtonStyle())
        .offset(x: 2, y: 2)
        .accessibilityLabel(label)
    }

    /// 编辑态落点三区：左右 25% 排序、中心 50% 合并/移入。
    private func dropZones(token: String, onTap: (() -> Void)?,
                           onDrop: @escaping (String, String, LibraryDropZone) -> Void) -> some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                dropZone(token: token, zone: .before, onTap: onTap, onDrop: onDrop)
                    .frame(width: geo.size.width * 0.25)
                dropZone(token: token, zone: .center, onTap: onTap, onDrop: onDrop)
                    .frame(width: geo.size.width * 0.5)
                dropZone(token: token, zone: .after, onTap: onTap, onDrop: onDrop)
                    .frame(width: geo.size.width * 0.25)
            }
        }
    }

    private func dropZone(token: String, zone: LibraryDropZone, onTap: (() -> Void)?,
                          onDrop: @escaping (String, String, LibraryDropZone) -> Void) -> some View {
        Color.clear
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { onTap?() }
            .onDrop(of: [UTType.text],
                    delegate: LibraryDropDelegate(token: token, zone: zone,
                                                  draggingToken: $draggingToken,
                                                  hoverToken: $hoverToken,
                                                  hoverZone: $hoverZone,
                                                  onDrop: onDrop))
    }

    private func beginDrag(token: String) {
        draggingToken = token
        if !editing {
            searchText = ""
            withAnimation(Theme.Motion.base) { editing = true }
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func handleDrop(dragged: String, target: String,
                            zone: LibraryDropZone, context: CellContext) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch context {
        case .folder(let folderId):
            layout.moveMember(folderId: folderId, dragged: dragged,
                              target: target, after: zone != .before)
        case .search:
            break
        case .main:
            if zone == .center {
                if let folderId = LibraryLayoutStore.folderId(fromToken: target) {
                    if LibraryLayoutStore.isFolderToken(dragged) {
                        layout.moveToken(dragged, target: target, after: true)
                    } else {
                        layout.addToFolder(entryId: dragged, folderId: folderId)
                    }
                } else if LibraryLayoutStore.isFolderToken(dragged) {
                    layout.moveToken(dragged, target: target, after: true)
                } else if let folder = layout.merge(draggedEntryId: dragged,
                                                    targetEntryId: target) {
                    renameText = folder.name
                    renameFolderId = folder.id
                }
            } else {
                // 分组拖拽：分组按来源固定，跨组 before/after
                // 旧版改全局 order 但视觉纹丝不动（像拖不动/
                // 乱跳）。跨组落点改为移到本组朝向目标组的
                // 边缘并明说；组内排序原样。
                let byId = entriesById
                let draggedGroup = sourceGroup(ofToken: dragged,
                                               byId: byId)
                let targetGroup = sourceGroup(ofToken: target,
                                              byId: byId)
                if let draggedGroup, let targetGroup,
                   draggedGroup != targetGroup {
                    let own = layout.order.filter {
                        sourceGroup(ofToken: $0, byId: byId)
                            == draggedGroup
                    }
                    let toEnd = targetGroup > draggedGroup
                    let edge = toEnd ? own.last : own.first
                    if let edge, edge != dragged {
                        layout.moveToken(dragged, target: edge,
                                         after: toEnd)
                        NotificationCenter.default.post(
                            name: Notification.Name("MerlinToast"),
                            object: "分组按来源固定，已移到本组边缘")
                    } else {
                        NotificationCenter.default.post(
                            name: Notification.Name("MerlinToast"),
                            object: "分组按来源固定，只能在本组内排序")
                    }
                } else {
                    layout.moveToken(dragged, target: target,
                                     after: zone == .after)
                }
            }
        }
    }

    // MARK: 长按菜单（非编辑态保留，编辑态同样可用作无障碍等价操作）

    @ViewBuilder
    private func entryMenu(_ entry: LibraryEntry, context: CellContext) -> some View {
        // 已暂停模块一键恢复（Rex 1.3 靠齐片1）：原因明示，
        // 恢复清计数、入口立即放行
        if let module = entry.module,
           let paused = store.pausedModules[module.id] {
            Label("已自动暂停：\(paused.pauseReason ?? "行为异常")",
                  systemImage: "pause.circle.fill")
            Button {
                store.resumeModule(moduleId: module.id)
            } label: {
                Label("恢复模块", systemImage: "play.circle.fill")
            }
            Divider()
        }
        // Rex-only 模块（params/actions 声明、无
        // configSchemaJSON）也要配置入口；无任何声明不挂
        if let m = entry.module, RexDeclParser.hasConfigUI(module: m) {
            Button {
configModule = m
            } label: {
                Label("模块配置", systemImage: "slider.horizontal.3")
            }
        }
        if let m = entry.module, m.subscriptionURL != nil || m.sourceURL != nil {
            Button {
                Task {
                    do {
                        alertMessage = try await store.updateModule(m).summary
                    } catch {
                        alertMessage = error.localizedDescription
                    }
                }
            } label: {
                Label(m.subscriptionURL != nil ? "更新订阅" : "更新模块",
                      systemImage: "arrow.triangle.2.circlepath")
            }
            if store.availableUpdates.contains(where: { $0.moduleId == m.id }) {
                Label("有新版可更新", systemImage: "arrow.down.circle.fill")
            }
        }
        Menu {
            if layout.folders.isEmpty {
                Text("暂无文件夹，拖到另一条目上创建")
            } else {
                ForEach(layout.folders) { folder in
                    Button {
                        if folder.id == openFolderId {
                            layout.addToFolder(entryId: entry.id, folderId: folder.id)
                        } else {
                            mutateAfterCloseIfOpenFolderDissolves(entryId: entry.id) {
                                layout.addToFolder(entryId: entry.id, folderId: folder.id)
                            }
                        }
                    } label: {
                        let isCurrent = layout.folder(containing: entry.id)?.id == folder.id
                        Label(folder.name, systemImage: isCurrent ? "checkmark" : "folder")
                    }
                }
            }
        } label: {
            Label("移入文件夹", systemImage: "folder")
        }
        if let folder = layout.folder(containing: entry.id) {
            Button {
                mutateAfterCloseIfOpenFolderDissolves(entryId: entry.id) {
                    layout.removeFromFolder(entryId: entry.id)
                }
            } label: {
                Label("移出「\(folder.name)」", systemImage: "tray.and.arrow.up")
            }
        }
        Button {
            toggleEditing()
        } label: {
            Label(editing ? "完成整理" : "整理桌面",
                  systemImage: editing ? "checkmark.circle" : "square.grid.3x3")
        }
        if !entry.isFixed {
            Divider()
            // 长按菜单删除与编辑角标同走确认弹窗：旧版菜单直删，
            // 误删模块/猫源/Emby 无确认不可恢复（监工 FAIL）
            Button(role: .destructive) {
                pendingDeleteEntry = entry
            } label: {
                Label(entry.deleteLabel, systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: LibraryFolder) -> some View {
        Button {
            openFolder(folder.id)
        } label: {
            Label("打开文件夹", systemImage: "folder")
        }
        Button {
            renameText = folder.name
            renameFolderId = folder.id
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button {
            toggleEditing()
        } label: {
            Label(editing ? "完成整理" : "整理桌面",
                  systemImage: editing ? "checkmark.circle" : "square.grid.3x3")
        }
        Divider()
        Button {
            mutateFolderAfterClose(folder) {
                layout.dissolve(folderId: folder.id)
            }
        } label: {
            Label("解散文件夹（保留内容）", systemImage: "folder.badge.minus")
        }
        Button(role: .destructive) {
            pendingDeleteFolder = folder
        } label: {
            Label("删除文件夹…", systemImage: "trash")
        }
    }

    // MARK: 删除

    private var deleteFolderMessage: String {
        guard let folder = pendingDeleteFolder else { return "" }
        let members = folder.memberIds.compactMap { entriesById[$0] }
        let fixed = members.filter { $0.isFixed }
        let deletable = members.count - fixed.count
        if fixed.isEmpty {
            return "共 \(members.count) 个条目。删除文件夹及全部内容不可恢复；解散则保留全部内容。"
        }
        return "将删除 \(deletable) 个条目（不可恢复）；"
            + fixed.map { $0.title }.joined(separator: "、")
            + "为固定入口不可删除，保留并回到顶层。解散则保留全部内容。"
    }

    private func deleteEntry(_ entry: LibraryEntry) {
        // 固定格（网盘）不可删：任何入口到这里都直接返回，不摘布局
        // （删夹时固定格由 deleteFolderAll 恢复到顶层，见下）
        guard !entry.isFixed else { return }
        // 打开中的文件夹删成员致解散时先收回再删（删夹整批走
        // mutateFolderAfterClose，届时 openFolderId 已 nil 直删）
        mutateAfterCloseIfOpenFolderDissolves(entryId: entry.id) {
            performDeleteEntry(entry)
        }
    }

    private func performDeleteEntry(_ entry: LibraryEntry) {
        layout.removeEntry(entry.id)
        switch entry.payload {
        case .module(let m):
            store.remove(m)
        case .cat:
            catBase = ""
        case .emby(let server):
            embyStore.remove(server)
        case .netdisk:
            break
        }
    }

    private func deleteFolderAll(_ folder: LibraryFolder) {
        let members = folder.memberIds.compactMap { entriesById[$0] }
        let fixedIds = members.filter { $0.isFixed }.map { $0.id }
        let deletable = members.filter { !$0.isFixed }
        mutateFolderAfterClose(folder) {
            layout.deleteFolderRecord(folderId: folder.id,
                                      restoringEntryIds: fixedIds)
            for entry in deletable {
                deleteEntry(entry)
            }
        }
    }

    // MARK: 文件夹毛玻璃大卡浮层（录屏样式）
    // 背景模糊变暗、标题在卡上方、卡内 3 列图标网格；点卡外关闭。
    // 浮层在主 NavigationStack 同层级：点条目 push 进模块，返回仍在文件夹里。
    // 开合：标题+卡+成员同一层整体 scale+offset 在源格位置与居中
    // 位置之间 spring（Theme.Motion.base 开合统一）；内容只在收回
    // 末段淡出、背景独立淡入淡出，不再标题原地残留/成员散射。
    private func folderOverlay(_ folder: LibraryFolder,
                               sourceAnchor: Anchor<CGRect>?) -> some View {
        GeometryReader { geo in
            // 源格图标在浮层坐标系的 frame；锚点缺失（搜索切换等）
            // 退化为屏幕中心小缩放，不飞向错误位置
            let sourceRect = sourceAnchor.map { geo[$0] }
                ?? CGRect(x: geo.size.width / 2 - 36,
                          y: geo.size.height / 2 - 36, width: 72, height: 72)
            let cardWidth = folderCardSize.width > 0
                ? folderCardSize.width : geo.size.width - 44
            let collapsedScale = min(max(sourceRect.width / cardWidth, 0.05), 0.6)
            let collapsedOffset = CGSize(
                width: sourceRect.midX - geo.size.width / 2,
                height: sourceRect.midY - geo.size.height / 2)
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.18))
                    .ignoresSafeArea()
                    .onTapGesture { closeFolder() }
                    .accessibilityLabel("关闭文件夹")
                    .opacity(folderExpanded ? 1 : 0)
                    .animation(Theme.Motion.fade, value: folderExpanded)
                VStack(spacing: 14) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Button {
                            renameText = folder.name
                            renameFolderId = folder.id
                        } label: {
                            HStack(spacing: 6) {
                                Text(folder.name).font(.title.bold())
                                Image(systemName: "pencil")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .foregroundStyle(.primary)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("重命名文件夹 \(folder.name)")
                        Spacer(minLength: 8)
                        Button { toggleEditing() } label: {
                            Text(editing ? "完成" : "整理")
                                .font(.subheadline.bold())
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                    .padding(.horizontal, 6)
                    ScrollView {
                        VStack(spacing: 12) {
                            folderGrid(folder, width: geo.size.width - 80)
                            if editing {
                                Text("拖动排序 · 拖到下方区域移出文件夹")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                moveOutZone
                            }
                        }
                        .padding(18)
                    }
                    // 定宽：动画期间卡内网格宽度恒定，整体缩放不重排
                    .frame(width: geo.size.width - 44)
                    .frame(maxHeight: geo.size.height * 0.58)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 28))
                    .clipShape(RoundedRectangle(cornerRadius: 28))
                    .overlay(RoundedRectangle(cornerRadius: 28)
                        .stroke(Color.white.opacity(0.35), lineWidth: 1))
                    .shadow(color: .black.opacity(0.25), radius: 24, y: 12)
                }
                // 实测展开层尺寸供缩回 scale；首测到尺寸才触发展开
                .background {
                    GeometryReader { cardGeo in
                        Color.clear.preference(key: FolderCardSizeKey.self,
                                               value: cardGeo.size)
                    }
                }
                // 内容淡入快、收回末段才淡出（缩到源格附近与源格
                // 交叉淡化）；opacity 动画只挂内层，不抢外层形变曲线
                .opacity(folderExpanded ? 1 : 0)
                .animation(folderExpanded ? Theme.Motion.fade
                                          : Theme.Motion.fade.delay(0.2),
                           value: folderExpanded)
                .padding(.horizontal, 22)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .scaleEffect(folderExpanded ? 1 : collapsedScale)
                .offset(folderExpanded ? .zero : collapsedOffset)
                .allowsHitTesting(folderExpanded)
            }
            .onPreferenceChange(FolderCardSizeKey.self) { size in
                guard size != .zero else { return }
                if folderCardSize != size { folderCardSize = size }
                if openFolderId == folder.id, !folderExpanded, !folderClosing,
                   !reduceMotion {
                    withAnimation(Theme.Motion.base) { folderExpanded = true }
                }
            }
        }
    }

    @ViewBuilder
    private func folderGrid(_ folder: LibraryFolder, width: CGFloat) -> some View {
        folderGridContent(folder, width: width)
    }

    private func folderGridContent(_ folder: LibraryFolder, width: CGFloat) -> some View {
        let byId = entriesById
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3),
                  spacing: 16) {
            ForEach(Array(folder.memberIds.enumerated()), id: \.element) { pair in
                if let entry = byId[pair.element] {
                    entryCell(entry, index: pair.offset, width: width,
                              byId: byId, context: .folder(folder.id))
                }
            }
        }
    }

    private var moveOutZone: some View {
        let highlighted = hoverToken == "__moveout__"
        return ZStack {
            RoundedRectangle(cornerRadius: Theme.Radius.l)
                .fill(highlighted ? Theme.accent.opacity(0.18) : Theme.accentSoft)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.l)
                        .stroke(Theme.accent,
                                style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
            Label("拖到这里移出文件夹", systemImage: "tray.and.arrow.up")
                .font(.subheadline.bold())
                .foregroundStyle(Theme.accent)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 56)
        .contentShape(Rectangle())
        .onDrop(of: [UTType.text],
                delegate: LibraryDropDelegate(token: "__moveout__", zone: .center,
                                              draggingToken: $draggingToken,
                                              hoverToken: $hoverToken,
                                              hoverZone: $hoverZone) { dragged, _, _ in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    mutateAfterCloseIfOpenFolderDissolves(entryId: dragged) {
                        layout.removeFromFolder(entryId: dragged)
                    }
                })
        .accessibilityLabel("移出文件夹区域")
    }

    // MARK: 新建文件夹（选择式）

    private var topLevelEntries: [LibraryEntry] {
        return layout.topLevelEntryIds.compactMap { entriesById[$0] }
    }

    private var createNameDuplicated: Bool {
        let trimmed = createName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        return layout.folders.contains { $0.name == trimmed }
    }

    private var createFolderSheet: some View {
        NavigationStack {
            Form {
                Section("名称") {
                    TextField("文件夹", text: $createName)
                    if createNameDuplicated {
                        Text("已有同名文件夹")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                Section("选择条目（至少 2 个）") {
                    ForEach(topLevelEntries) { entry in
                        Button {
                            if selectedForCreate.contains(entry.id) {
                                selectedForCreate.remove(entry.id)
                            } else {
                                selectedForCreate.insert(entry.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                LibraryEntryIcon(entry: entry, size: 36)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(entry.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                if selectedForCreate.contains(entry.id) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                        }
                    }
                }
                if !layout.folders.isEmpty {
                    Section {
                        Text("仅显示主网格条目；文件夹内的条目先移出，再加入新文件夹。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("新建文件夹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showCreateFolder = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") {
                        let members = topLevelEntries
                            .map { $0.id }
                            .filter { selectedForCreate.contains($0) }
                        if layout.createFolder(name: createName, memberIds: members) != nil {
                            showCreateFolder = false
                        }
                    }
                    .disabled(selectedForCreate.count < 2)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "play.rectangle.on.rectangle.fill")
                .font(.system(size: 56))
                .foregroundStyle(Theme.accent)
            Text("媒体库是空的").font(.title3.bold())
            Text("添加 Hamo 协议 JS 模块、猫源或 Emby 服务器，\n用 Aether / 重封装内核播放")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button { showImport = true } label: {
                Text("导入模块")
                    .font(.headline)
                    .padding(.horizontal, 28).padding(.vertical, 12)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                    .foregroundStyle(.white)
            }
            .buttonStyle(PressableButtonStyle())
        }
        .padding()
    }
}
