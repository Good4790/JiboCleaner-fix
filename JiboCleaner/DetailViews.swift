import SwiftUI
import UIKit

// MARK: - Filza 跳转
enum FilzaBridge {
    /// Filza 官方支持的两种写法：filza://view/<path> 与 filza://<path>
    /// 这里按「文件本体 → 所在目录 → 只开 App」逐级降级，全失败就把路径复制走，绝不让用户点了没反应。
    ///
    /// 隐根机器上没有 /var/jb，路径必须先落回真实 .jbroot 目录，否则 Filza 打开的是不存在的路径。
    static var installed: Bool {
        guard let u = URL(string: "filza://") else { return false }
        return UIApplication.shared.canOpenURL(u)
    }

    static func open(_ path: String, done: @escaping (Bool) -> Void) {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.hasPrefix("/") { p = "/" + p }
        p = ScanEngine.realJB(ScanEngine.canonical(p))

        guard installed else {
            UIPasteboard.general.string = p
            DispatchQueue.main.async { done(false) }
            return
        }

        let enc = p.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? p
        let dir = (p as NSString).deletingLastPathComponent
        let dirEnc = dir.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dir

        var candidates: [String] = []
        candidates.append("filza://view" + enc)          // 定位到文件/目录本身
        candidates.append("filza://" + enc)              // 官方另一种写法（带前导斜杠）
        if dir != p && !dir.isEmpty {
            candidates.append("filza://view" + dirEnc)   // 退一步：定位到父目录
        }
        candidates.append("filza://")                    // 最后：只把 Filza 打开

        tryOpen(candidates, index: 0, path: p, done: done)
    }

    private static func tryOpen(_ urls: [String], index: Int, path: String,
                                done: @escaping (Bool) -> Void) {
        guard index < urls.count, let url = URL(string: urls[index]) else {
            UIPasteboard.general.string = path
            DispatchQueue.main.async { done(false) }
            return
        }
        UIApplication.shared.open(url, options: [:]) { ok in
            if ok {
                DispatchQueue.main.async { done(true) }
            } else {
                tryOpen(urls, index: index + 1, path: path, done: done)
            }
        }
    }
}

// MARK: - 某分类下的全部文件
/// List 的自带底色在本 App 的深色主题里会露出灰白，按系统版本抹掉
struct ClearListBackground: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.scrollContentBackground(.hidden)
        } else {
            content.onAppear {
                UITableView.appearance().backgroundColor = .clear
                UITableView.appearance().separatorColor = .clear
            }
        }
    }
}

struct ItemListView: View {
    let kind: ItemKind
    @ObservedObject var vm: ScanViewModel

    @State private var query = ""
    @State private var sortBySize = true

    /// 每次重算：清理完已删的行自动消失，不留点不动的死行
    private var items: [ScanItem] { vm.result?.items(for: kind) ?? [] }

    private var filtered: [ScanItem] {
        var list = items
        if !query.isEmpty {
            let q = query.lowercased()
            list = list.filter {
                $0.path.lowercased().contains(q)
                    || $0.displayName.lowercased().contains(q)
                    || $0.subtitle.lowercased().contains(q)
            }
        }
        return list.sorted { sortBySize ? $0.size > $1.size : $0.mtime > $1.mtime }
    }

    var body: some View {
        // 只算一次：重复文件动辄上千项，每次 body 里重排三遍会很卡
        let list = filtered
        // 用系统 List 承载这些长列表：滚动、行高缓存、手势共存都由 UIScrollView 自己管，
        // 不再用 ScrollView + LazyVStack 自己拼（拼出来的长列表在这台机器上滑不动）。
        return List {
            searchField
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            headerCard
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            ForEach(list) { item in
                ItemRow(item: item,
                        selected: vm.isSelected(item),
                        locked: vm.isLocked(item),
                        toggle: { vm.toggle(item) },
                        reveal: { vm.reveal(item) },
                        filza: { openInFilza(item) })
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.card))
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            if list.isEmpty {
                Text(items.isEmpty ? "这一档没有扫到内容" : "没有匹配「\(query)」的条目")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.sub)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .modifier(ClearListBackground())
        .background(Theme.background)
        .navigationBarTitle(kind.rawValue, displayMode: .inline)
        .navigationBarItems(trailing: menuButton)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(Theme.sub)
            TextField("搜路径、包名或版本", text: $query)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .textFieldStyle(PlainTextFieldStyle())
                .autocapitalization(.none)
                .disableAutocorrection(true)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.sub)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.card))
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(items.count) 项")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text(ByteFmt.string(items.reduce(Int64(0)) { $0 + $1.size }))
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.accent)
            }
            if !kind.note.isEmpty {
                Text(kind.note)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.sub)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
    }

    private func openInFilza(_ item: ScanItem) {
        FilzaBridge.open(item.path) { ok in
            if !ok {
                vm.toast = "没找到 Filza，路径已复制"
                vm.clearToastLater()
            }
        }
    }

    private var menuButton: some View {
        Menu {
            Button { sortBySize.toggle() } label: {
                Label(sortBySize ? "按时间排" : "按体积排",
                      systemImage: sortBySize ? "clock" : "arrow.up.arrow.down")
            }
            Button { vm.select(filtered) } label: {
                Label("全选可删", systemImage: "checkmark.circle")
            }
            Button { vm.deselect(filtered) } label: {
                Label("全不选", systemImage: "circle")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(Theme.accent)
        }
    }
}

// MARK: - 单行
struct ItemRow: View {
    let item: ScanItem
    let selected: Bool
    let locked: Bool
    let toggle: () -> Void
    let reveal: () -> Void
    var filza: () -> Void = {}

    /// 每行都 new 一个 DateFormatter 在几千行的列表里非常贵，这里共用一个
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f
    }()

    private var dateStr: String { Self.dayFormatter.string(from: item.mtime) }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: toggle) {
                Image(systemName: locked ? "lock.fill" : (selected ? "checkmark.circle.fill" : "circle"))
                    .font(.system(size: 18))
                    .foregroundStyle(locked ? Theme.sub.opacity(0.45) : (selected ? Theme.accent : Theme.sub.opacity(0.6)))
            }
            .buttonStyle(.plain)
            .disabled(locked)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(locked ? Theme.sub : .white)
                    .lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(locked ? Theme.sub.opacity(0.7) : Color(hex: item.kind.tint))
                        .lineLimit(1)
                }
                Text(item.path)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Theme.sub.opacity(0.75))
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 3) {
                Text(ByteFmt.string(item.size))
                    .font(.system(size: 11))
                    .foregroundStyle(.white)
                Text(dateStr)
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.sub.opacity(0.7))
            }

            Button(action: reveal) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.sub.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
        // 长按直接丢给 Filza：不再弹二级菜单，按住 0.45 秒就跳。
        // 必须用 simultaneousGesture：独占的长按手势会抢走列表的拖动手势，
        // 行多了以后整页就彻底滑不动（先前的「滑不动」就是它）。
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45, maximumDistance: 14)
                .onEnded { _ in
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    filza()
                }
        )
    }
}

// MARK: - 同包多版本
struct GroupView: View {
    let group: ItemGroup
    @ObservedObject var vm: ScanViewModel

    /// 只展示还存在的条目（清理后不留死行）
    private var liveItems: [ScanItem] {
        let live = Set((vm.result?.items(for: group.kind) ?? []).map { $0.path })
        return group.items.filter { live.contains($0.path) }
    }

    private var liveGroup: ItemGroup {
        var g = group
        g.items = liveItems
        return g
    }

    private func openInFilza(_ item: ScanItem) {
        FilzaBridge.open(item.path) { ok in
            if !ok {
                vm.toast = "没找到 Filza，路径已复制"
                vm.clearToastLater()
            }
        }
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            ScrollView {
                LazyVStack(spacing: 12) {
                    if let n = liveGroup.newest {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 5) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 10))
                                Text("最新版本")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(Theme.gold)

                            HStack(spacing: 8) {
                                Text("v\(n.versionString.isEmpty ? "?" : n.versionString)")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text(ByteFmt.string(n.size))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.sub)
                                Spacer()
                            }

                            Text(n.path)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Theme.sub)
                                .lineLimit(2)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("旧版本 \(liveGroup.olderItems.count) 个")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.sub)
                            Spacer()
                            Button { vm.select(liveGroup.olderItems) } label: {
                                Text("全选旧版")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.accent)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)

                        ForEach(liveGroup.olderItems) { item in
                            ItemRow(item: item,
                                    selected: vm.isSelected(item),
                                    locked: vm.isLocked(item),
                                    toggle: { vm.toggle(item) },
                                    reveal: { vm.reveal(item) },
                                    filza: { openInFilza(item) })
                            if item.id != liveGroup.olderItems.last?.id {
                                Divider().background(Theme.line).padding(.leading, 40)
                            }
                        }

                        Text("只勾确定要删的旧版本，「全选旧版」只影响这一组。")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.sub.opacity(0.8))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                    }
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
        }
        .navigationBarTitle(group.title, displayMode: .inline)
    }
}
