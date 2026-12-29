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
// MARK: - 某分类下的全部文件（UITableView 承载）
/// SwiftUI 的 ScrollView 与 List 在这台机器上、行数一多就滑不动（长按手势与懒加载容器都试过），
/// 索性把这一层换成 UIKit 的 UITableView：滚动完全由 UIScrollView 处理，行复用、行高固定，
/// 几千行也不会卡；长按用 UIGestureRecognizer（cancelsTouchesInView = false）挂在表格上，
/// 与滚动天然共存，不再参与 SwiftUI 的手势竞争。
final class FileCell: UITableViewCell {
    static let reuseID = "FileCell"
    static let rowHeight: CGFloat = 68

    private let card = UIView()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let pathLabel = UILabel()
    private let sizeLabel = UILabel()
    private let dateLabel = UILabel()
    private let copyButton = UIButton(type: .system)
    private var onCopy: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        card.backgroundColor = UIColor(Theme.card)
        card.layer.cornerRadius = 12
        card.layer.cornerCurve = .continuous
        contentView.addSubview(card)

        icon.contentMode = .scaleAspectFit
        contentView.addSubview(icon)

        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)

        subLabel.font = .systemFont(ofSize: 10)
        subLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(subLabel)

        pathLabel.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        pathLabel.textColor = UIColor(Theme.sub)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        contentView.addSubview(pathLabel)

        sizeLabel.font = .systemFont(ofSize: 11, weight: .regular)
        sizeLabel.textColor = .white
        sizeLabel.textAlignment = .right
        sizeLabel.adjustsFontSizeToFitWidth = true
        sizeLabel.minimumScaleFactor = 0.7
        contentView.addSubview(sizeLabel)

        dateLabel.font = .systemFont(ofSize: 9)
        dateLabel.textColor = UIColor(Theme.sub)
        dateLabel.textAlignment = .right
        contentView.addSubview(dateLabel)

        copyButton.tintColor = UIColor(Theme.sub)
        copyButton.setImage(UIImage(systemName: "doc.on.doc"), for: .normal)
        copyButton.addTarget(self, action: #selector(tapCopy), for: .touchUpInside)
        contentView.addSubview(copyButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapCopy() { onCopy?() }

    func configure(_ item: ScanItem, selected: Bool, locked: Bool, day: String,
                   onCopy: @escaping () -> Void) {
        self.onCopy = onCopy
        titleLabel.text = item.displayName
        titleLabel.textColor = locked ? UIColor(Theme.sub) : .white
        subLabel.text = item.subtitle
        subLabel.textColor = locked ? UIColor(Theme.sub).withAlphaComponent(0.7) : UIColor(Color(hex: item.kind.tint))
        pathLabel.text = item.path
        sizeLabel.text = ByteFmt.string(item.size)
        dateLabel.text = day

        if locked {
            icon.image = UIImage(systemName: "lock.fill")
            icon.tintColor = UIColor(Theme.sub).withAlphaComponent(0.45)
        } else if selected {
            icon.image = UIImage(systemName: "checkmark.circle.fill")
            icon.tintColor = UIColor(Theme.accent)
        } else {
            icon.image = UIImage(systemName: "circle")
            icon.tintColor = UIColor(Theme.sub).withAlphaComponent(0.6)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        let h = contentView.bounds.height
        card.frame = CGRect(x: 16, y: 3, width: max(0, w - 32), height: h - 6)

        icon.frame = CGRect(x: 30, y: (h - 22) / 2, width: 22, height: 22)

        let copySize: CGFloat = 22
        copyButton.frame = CGRect(x: w - 16 - 14 - copySize, y: (h - copySize) / 2,
                                  width: copySize, height: copySize)
        let right = copyButton.frame.minX - 6
        let sizeW: CGFloat = 58
        sizeLabel.frame = CGRect(x: right - sizeW, y: 14, width: sizeW, height: 14)
        dateLabel.frame = CGRect(x: right - sizeW, y: 30, width: sizeW, height: 12)

        let left: CGFloat = 62
        let textW = max(0, sizeLabel.frame.minX - 6 - left)
        titleLabel.frame = CGRect(x: left, y: 10, width: textW, height: 16)
        subLabel.frame = CGRect(x: left, y: 27, width: textW, height: 13)
        pathLabel.frame = CGRect(x: left, y: 43, width: textW, height: 12)
    }
}

final class FileTableCoordinator: NSObject, UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate {
    weak var tableView: UITableView?
    var items: [ScanItem] = []
    var signature: [String] = []
    var loaded = false
    var isSelected: (ScanItem) -> Bool = { _ in false }
    var isLocked: (ScanItem) -> Bool = { _ in true }
    var onToggle: (ScanItem) -> Void = { _ in }
    var onCopy: (ScanItem) -> Void = { _ in }
    var onFilza: (ScanItem) -> Void = { _ in }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f
    }()

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        FileCell.rowHeight
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: FileCell.reuseID, for: indexPath)
        guard let c = cell as? FileCell, indexPath.row < items.count else { return cell }
        let item = items[indexPath.row]
        c.configure(item,
                    selected: isSelected(item),
                    locked: isLocked(item),
                    day: Self.dayFormatter.string(from: item.mtime),
                    onCopy: { [weak self] in self?.onCopy(item) })
        return c
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard indexPath.row < items.count else { return }
        onToggle(items[indexPath.row])
    }

    func refreshVisible() {
        guard let tv = tableView else { return }
        for cell in tv.visibleCells {
            guard let c = cell as? FileCell, let ip = tv.indexPath(for: cell),
                  ip.row < items.count else { continue }
            let item = items[ip.row]
            c.configure(item,
                        selected: isSelected(item),
                        locked: isLocked(item),
                        day: Self.dayFormatter.string(from: item.mtime),
                        onCopy: { [weak self] in self?.onCopy(item) })
        }
    }

    /// 长按 = 直接在 Filza 里定位这一条（cancelsTouchesInView 为 false，不影响滚动与点选）
    @objc func handleLong(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let tv = tableView else { return }
        let point = g.location(in: tv)
        guard let ip = tv.indexPathForRow(at: point), ip.row < items.count else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onFilza(items[ip.row])
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

struct FileTable: UIViewRepresentable {
    let items: [ScanItem]
    let isSelected: (ScanItem) -> Bool
    let isLocked: (ScanItem) -> Bool
    let onToggle: (ScanItem) -> Void
    let onCopy: (ScanItem) -> Void
    let onFilza: (ScanItem) -> Void

    func makeCoordinator() -> FileTableCoordinator {
        let c = FileTableCoordinator()
        c.items = items
        c.isSelected = isSelected
        c.isLocked = isLocked
        c.onToggle = onToggle
        c.onCopy = onCopy
        c.onFilza = onFilza
        return c
    }

    func makeUIView(context: Context) -> UITableView {
        let tv = UITableView(frame: .zero, style: .plain)
        tv.backgroundColor = .clear
        tv.separatorStyle = .none
        tv.rowHeight = FileCell.rowHeight
        tv.estimatedRowHeight = 0
        tv.showsVerticalScrollIndicator = true
        tv.alwaysBounceVertical = true
        tv.keyboardDismissMode = .onDrag
        tv.contentInset = UIEdgeInsets(top: 4, left: 0, bottom: 28, right: 0)
        tv.scrollIndicatorInsets = UIEdgeInsets(top: 4, left: 0, bottom: 28, right: 0)
        tv.register(FileCell.self, forCellReuseIdentifier: FileCell.reuseID)
        tv.dataSource = context.coordinator
        tv.delegate = context.coordinator

        let long = UILongPressGestureRecognizer(target: context.coordinator,
                                                action: #selector(FileTableCoordinator.handleLong(_:)))
        long.minimumPressDuration = 0.5
        long.allowableMovement = 12
        long.cancelsTouchesInView = false
        long.delegate = context.coordinator
        tv.addGestureRecognizer(long)

        context.coordinator.tableView = tv
        return tv
    }

    func updateUIView(_ tv: UITableView, context: Context) {
        let c = context.coordinator
        c.items = items
        c.isSelected = isSelected
        c.isLocked = isLocked
        c.onToggle = onToggle
        c.onCopy = onCopy
        c.onFilza = onFilza

        let sig = items.map { $0.path }
        if !c.loaded || c.signature != sig {
            c.signature = sig
            c.loaded = true
            tv.reloadData()
        } else {
            c.refreshVisible()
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
        // 排序口径：还能删的排最前面（要清理的先看到），
        // 判定为「还在用 / 有关联」加锁的一律沉到列表底部。
        return list.sorted { a, b in
            let la = vm.isLocked(a), lb = vm.isLocked(b)
            if la != lb { return !la }
            return sortBySize ? a.size > b.size : a.mtime > b.mtime
        }
    }

    var body: some View {
        let list = filtered
        return VStack(spacing: 0) {
            VStack(spacing: 8) {
                searchField
                headerCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 6)

            if list.isEmpty {
                Text(items.isEmpty ? "这一档没有扫到内容" : "没有匹配「\(query)」的条目")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.sub)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FileTable(items: list,
                          isSelected: { vm.isSelected($0) },
                          isLocked: { vm.isLocked($0) },
                          onToggle: { vm.toggle($0) },
                          onCopy: { vm.reveal($0) },
                          onFilza: { openInFilza($0) })
            }
        }
        .background(Theme.background.ignoresSafeArea())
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

// MARK: - 单行（二级页里其余列表仍用这个 SwiftUI 行）
struct ItemRow: View {
    let item: ScanItem
    let selected: Bool
    let locked: Bool
    let toggle: () -> Void
    let reveal: () -> Void
    var filza: () -> Void = {}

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
