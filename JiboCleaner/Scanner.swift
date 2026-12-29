import Foundation
import CryptoKit
import Darwin
import CoreGraphics
import ImageIO

// MARK: - 扫描引擎（全盘 · 可暂停 · 可续扫）
/// 只在后台线程推进；暂停 / 取消只翻转标志位，不跨线程改队列。
/// 断点保存在 queue / head / seen 里，所以回到前台后从原位置继续，不从头遍历。
final class ScanEngine: @unchecked Sendable {

    struct Frame { let path: String; let depth: Int }

    // MARK: 分类规则
    private static let junkNames: Set<String> = [".DS_Store", "Thumbs.db", "desktop.ini", ".localized"]
    private static let junkExts: Set<String> = ["pyc", "pyo", "o", "obj", "d", "lo", "gcno", "gcda", "orig", "rej", "bak", "swp", "swo"]
    private static let tempExts: Set<String> = ["tmp", "temp", "part", "partial", "crdownload", "download", "cache"]
    private static let logExts: Set<String> = ["ips", "crash", "diag", "log", "stackshot", "spin", "spindump"]
    private static let cacheDirNames: Set<String> = ["Caches", "cache", "caches", "tmp", "Temp", "temp", "CodeCache", "GPUCache", "ShaderCache", "CachedData", "image_cache", "ImageCache", "SDWebImageCache", "Kingfisher", "YYCache", "AFNetworking"]
    /// 重复文件不参与的类型：成品包、二进制、配置
    private static let dupSkipExts: Set<String> = ["ipa", "deb", "dylib", "plist", "app", "framework", "dmg", "zip"]
    /// 大文件榜门槛：低于这个值不值得单独列一条
    static let bigFileThreshold: Int64 = 300 * 1024 * 1024
    /// 超过 800MB 的单文件不进重复比对：读它一次就要几十秒，收益极低
    static let dupMaxFileSize: Int64 = 800 * 1024 * 1024
    /// 照片/视频/录音/系统日志这些目录里的同尺寸大文件极多，哈希代价高且误报多，直接排除
    static let dupSkipPrefixes: [String] = [
        "/private/var/mobile/Media/DCIM",
        "/private/var/mobile/Media/PhotoData",
        "/private/var/mobile/Media/Recordings",
        "/private/var/db/diagnostics",
        "/private/var/log",
        "/private/var/mobile/Library/Logs"
    ]

    /// 不含可清理物、但体量巨大的子树，直接剪掉。preboot 在下面单独处理（越狱根要留着）。
    private static let pruneStatic: Set<String> = [
        "/dev", "/proc", "/sys",
        "/usr/lib", "/usr/include", "/usr/share/man", "/usr/share/doc", "/usr/share/terminfo",
        "/system/library/frameworks", "/system/library/privateframeworks", "/system/library/caches",
        "/library/developer",
        "/private/var/db", "/private/var/keychains", "/private/var/folders",
        "/private/var/mobile/library/caches/com.apple.dyld",
        // 相册原图/缩略图数十万文件，里面没有可清理目标，剪掉以免全盘扫描被拖死
        "/private/var/mobile/media/dcim",
        "/private/var/mobile/media/photodata",
        "/private/var/mobile/media/photosdata"
    ]

    // MARK: 越狱根（三套方案统一走 JBEnv）
    /// 真实越狱根：rootless = preboot 目录，roothide = .jbroot-XXXX，rootful / 无越狱 = nil。
    /// 隐根机器上没有 /var/jb，旧实现只认软链，于是整棵越狱树被当成「不存在」。
    static var jbRoot: String? { JBEnv.shared.root }

    /// 插件注入目录：旧式 MobileSubstrate 与 ellekit（Dopamine / RootHide 现在是 usr/lib/TweakInject）
    static var tweakDirCandidates: [String] {
        var d = JBEnv.shared.injectionDirs
        d.append(contentsOf: ["/Library/MobileSubstrate/DynamicLibraries",
                              "/usr/lib/TweakInject",
                              "/var/jb/Library/MobileSubstrate/DynamicLibraries",
                              "/var/jb/usr/lib/TweakInject"])
        if let jb = jbRoot {
            d.append(jb + "/Library/MobileSubstrate/DynamicLibraries")
            d.append(jb + "/usr/lib/TweakInject")
        }
        var out: [String] = []
        for x in d where !out.contains(x) { out.append(x) }
        return out
    }

    /// 真实存在的插件目录（用于检测，以及结果页说明「查了几处」）
    static func existingTweakDirs() -> [String] {
        JBEnv.existingDirs(tweakDirCandidates)
    }

    /// apt 需要的目录骨架：少了 lists 或 partial，Sileo / Filza / apt 会直接崩或报 .partial 不存在。
    /// 隐根 / 无根只在越狱根里补，绝不在真实根 /var/lib/apt 上建目录。
    static func aptBaseDirs() -> [String] { AptEnv.baseDirs }

    /// 幂等补建：任何清理动作之后都要调一次，保证 apt 环境始终可用
    @discardableResult
    static func ensureAptSkeleton() -> Bool { AptEnv.ensure().ok }

    /// 带明细的补建（运行环境页底部按钮用）
    static func repairAptSkeleton() -> AptRepairOutcome { AptEnv.ensure() }

    /// 展示用：rootless 才映射 /var/jb；隐根没有软链，必须保留真实路径，否则删除 / Filza 全对不上
    static func virtualJB(_ path: String) -> String {
        guard JBEnv.shared.scheme == .rootless,
              let root = jbRoot, !root.isEmpty,
              path.hasPrefix(root + "/") else { return path }
        return "/var/jb" + String(path.dropFirst(root.count))
    }

    /// 反向：把用户手输的 /var/jb/... 落回真实越狱根
    static func realJB(_ path: String) -> String {
        guard path == "/var/jb" || path.hasPrefix("/var/jb/"), let root = jbRoot else { return path }
        return root + String(path.dropFirst("/var/jb".count))
    }

    // MARK: 状态（只在引擎线程写）
    private let config: ScanConfig
    private let fm = FileManager.default
    private var queue: [Frame] = []
    private var head = 0
    private var seen = Set<String>()
    private var found: [ScanItem] = []
    private var kindCounts: [ItemKind: Int] = [:]
    private var bytesTotal: Int64 = 0
    private var dirsVisited = 0
    private var lastEmit: TimeInterval = 0

    private var installedIDs: Set<String> = []
    /// 容器 UUID（大写）-> bundle id：App 分组视图据此把一堆 UUID 归到同一个 App
    private var containerOwners: [String: String] = [:]
    private var pruneExtra: Set<String> = []

    private struct DupCand { let path: String; let size: Int64; let mtime: Date; let name: String }
    private var dupCandidates: [DupCand] = []
    /// 重复分析的真实进度（字节），驱动进度条 78%→97% 段
    private var dupTotal: Int64 = 1
    private var dupDone: Int64 = 0
    private var bigFileCount = 0
    /// 本次实际检查到的插件注入目录数量
    private var tweakDirsChecked = 0
    /// 增量扫描：可跳过的零命中子树（路径 -> 上次 mtime）
    private var skipRoots: [String: Double] = [:]
    private var carriedRoots: [String: Double] = [:]
    /// 本次展开过的目录 -> mtime（用于重算零命中子树）
    private var visitedMtimes: [String: Double] = [:]
    private var skippedDirs = 0
    private var incrementalOn = false
    /// 内存接近上限时提前收工，宁可少几组重复也不让进程被杀
    private(set) var trimmedByMemory = false

    // MARK: 跨线程标志
    private let stateLock = NSLock()
    private var pausedFlag = false
    private var cancelledFlag = false

    init(config: ScanConfig, skipRoots: [String: Double] = [:]) {
        self.config = config
        self.skipRoots = skipRoots
        self.incrementalOn = config.useIncremental && !skipRoots.isEmpty
        for root in config.roots {
            // /var/jb 是软链，canonical 会把它错改成 /private/var/jb；这里先映射到真实越狱根
            var r = root
            if r == "/var/jb" || r.hasPrefix("/var/jb/") {
                if let jb = ScanEngine.jbRoot {
                    r = jb + String(r.dropFirst("/var/jb".count))
                } else {
                    continue
                }
            }
            let p = ScanEngine.canonical(r)
            // 不存在的根直接丢，白排队只会把进度条拖住
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            if seen.contains(p) { continue }
            seen.insert(p)
            queue.append(Frame(path: p, depth: 0))
        }
    }

    // MARK: 控制
    func pause() {
        stateLock.lock(); pausedFlag = true; stateLock.unlock()
    }
    func resume() {
        stateLock.lock(); pausedFlag = false; stateLock.unlock()
    }
    func cancel() {
        stateLock.lock(); cancelledFlag = true; pausedFlag = false; stateLock.unlock()
    }
    var isPausedNow: Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return pausedFlag
    }
    var isCancelledNow: Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return cancelledFlag
    }

    /// 返回 false 表示已被取消，调用方应立即收尾。
    private func pauseGate() -> Bool {
        while true {
            stateLock.lock()
            let p = pausedFlag, c = cancelledFlag
            stateLock.unlock()
            if c { return false }
            if !p { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    // MARK: 主循环
    func run(progress: (ScanProgress) -> Void) -> ScanResult {
        emit(progress, phase: "盘点已装 App", currentPath: "", force: true)
        preflight()

        emit(progress, phase: "全盘扫描", currentPath: "/", force: true)
        while head < queue.count {
            if !pauseGate() { break }
            let frame = queue[head]
            head += 1
            if frame.depth > config.maxDepth { continue }
            dirsVisited += 1
            if let names = try? fm.contentsOfDirectory(atPath: frame.path) {
                scan(names: names, frame: frame, progress: progress)
            }
            // 队列裁剪：避免 head 无限增长
            if head > 4096 && head * 2 > queue.count {
                queue.removeFirst(head)
                head = 0
            }
            emit(progress, phase: isPausedNow ? "已暂停" : "全盘扫描", currentPath: frame.path)
        }

        if config.detectSimilarPhotos && !isCancelledNow,
           config.kinds.contains(.similarPhoto) {
            loadSimilarPhotos(progress: progress)
        }

        if config.detectDuplicates && !isCancelledNow {
            emit(progress, phase: "分析重复文件", currentPath: "", force: true)
            analyzeDuplicates(progress: progress)
        }

        let stopped = isCancelledNow
        emit(progress, phase: stopped ? "已停止" : "归组", currentPath: "", force: true)
        return buildResult()
    }

    private func scan(names: [String], frame: Frame, progress: (ScanProgress) -> Void) {
        for name in names {
            if !pauseGate() { return }
            // 关键：每个条目一个 autoreleasepool。全盘几十万次 attribute/URL/String
            // 产生的临时对象若挂在后台队列的隐式池上，会一直涨到 3GB 被 jetsam 杀。
            autoreleasepool {
                step(name: name, frame: frame, progress: progress)
            }
        }
    }

    private func step(name: String, frame: Frame, progress: (ScanProgress) -> Void) {
        let raw = frame.path == "/" ? "/" + name : frame.path + "/" + name
        let path = ScanEngine.canonical(raw)
        if seen.contains(path) { return }
        seen.insert(path)

        if pruneExtra.contains(path) { return }
        if ScanEngine.pruneStatic.contains(path.lowercased()) { return }
        if isPrunedPrefork(path) { return }

        // 一次 stat 拿到 类型 / 大小 / 时间，避免对每个文件 stat 两遍（全盘就是几十万次多余系统调用）
        guard let attrs = try? fm.attributesOfItem(atPath: path) else { return }
        let ftype = attrs[.type] as? FileAttributeType

        // iOS 的 /var、/tmp、/etc 都是符号链接：必须解析后继续，否则全盘扫描会跳过整个 /var。
        if ftype == .typeSymbolicLink {
            let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let realKey = ScanEngine.canonical(real)
            if realKey == path || seen.contains(realKey) { return }
            var realIsDir: ObjCBool = false
            guard fm.fileExists(atPath: real, isDirectory: &realIsDir), realIsDir.boolValue else { return }
            seen.insert(realKey)
            if ScanEngine.pruneStatic.contains(realKey.lowercased()) { return }
            if isPrunedPrefork(realKey) { return }
            if incrementalOn, let old = skipRoots[realKey],
               let a2 = try? fm.attributesOfItem(atPath: real),
               let m2 = (a2[.modificationDate] as? Date)?.timeIntervalSince1970,
               abs(old - m2) < 0.001 {
                skippedDirs += 1
                carriedRoots[realKey] = old
                return
            }
            if visitedMtimes.count < 400000 {
                visitedMtimes[realKey] = (try? fm.attributesOfItem(atPath: real))
                    .flatMap { ($0[.modificationDate] as? Date)?.timeIntervalSince1970 } ?? 0
            }
            queue.append(Frame(path: realKey, depth: frame.depth + 1))
            return
        }
        guard ftype == .typeDirectory || ftype == .typeRegular else { return }

        if ftype == .typeDirectory {
            // 微信 / 豆包写死锁定：整个容器树直接不进，省得把几千个文件读一遍再丢掉
            if isHardLockedTree(path) { return }
            let dirMtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            // 增量扫描：整棵子树上次零命中且 mtime 没动，直接不进（子项增删必改父目录 mtime）
            if incrementalOn, let old = skipRoots[path], abs(old - dirMtime) < 0.001 {
                skippedDirs += 1
                carriedRoots[path] = old
                return
            }

            // 孤儿容器：App 已卸载但数据容器还在
            if let orphan = orphanContainer(path) {
                if config.kinds.contains(.orphan) {
                    record(orphan)
                    emit(progress, phase: "全盘扫描", currentPath: path)
                }
                return
            }
            if ScanEngine.cacheDirNames.contains(name) {
                // 系统缓存根本身不记录：直接展开，里面的 com.apple.* 由卸载残留过滤掉
                if ScanEngine.systemCacheRoots.contains(path.lowercased()) {
                    queue.append(Frame(path: path, depth: frame.depth + 1))
                    return
                }
                if let item = makeCacheItem(path: path, name: name),
                   config.kinds.contains(item.kind), item.size >= config.minSize {
                    record(item)
                    emit(progress, phase: "全盘扫描", currentPath: path)
                    return
                }
            }
            if visitedMtimes.count < 400000 { visitedMtimes[path] = dirMtime }
            queue.append(Frame(path: path, depth: frame.depth + 1))
            return
        }

        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date) ?? Date()
        if let item = classify(path: path, name: name, size: size, mtime: mtime) {
            if config.kinds.contains(item.kind), item.size >= config.minSize {
                record(item)
                if found.count % 200 == 0 {
                    emit(progress, phase: "全盘扫描", currentPath: path)
                }
            }
        } else if size >= ScanEngine.bigFileThreshold,
                  bigFileCount < 300,
                  ScanEngine.isUserWritable(path) {
            bigFileCount += 1
            record(ScanItem(path: path, size: size, kind: .bigFile, mtime: mtime,
                            displayName: name,
                            subtitle: "单个 \(ByteFmt.string(size)) 的大文件"))
        } else if config.detectDuplicates, size >= 2 * 1024 * 1024,
                  size <= ScanEngine.dupMaxFileSize,
                  dupCandidates.count < 12000, ScanEngine.isUserWritable(path) {
            let ext = (name.lowercased() as NSString).pathExtension
            if !ScanEngine.dupSkipExts.contains(ext),
               !ScanEngine.dupSkipPrefixes.contains(where: { path.hasPrefix($0) }) {
                dupCandidates.append(DupCand(path: path, size: size, mtime: mtime, name: name))
            }
        }
    }

    private func record(_ item: ScanItem) {
        if WhitelistStore.shared.contains(item.path) { return }
        var item = item
        if item.owner.isEmpty { item.owner = ownerOf(item.path) }
        found.append(item)
        bytesTotal += item.size
        kindCounts[item.kind, default: 0] += 1
    }

    /// preboot 里除越狱根以外全部剪掉，否则光 bootstrap 就要走几十万文件
    private func isPrunedPrefork(_ path: String) -> Bool {
        let low = path.lowercased()
        guard low.hasPrefix("/private/preboot") else { return false }
        if let jb = ScanEngine.jbRoot, path.hasPrefix(jb + "/") { return false }
        if let jb = ScanEngine.jbRoot, path == jb { return false }
        return true
    }

    // MARK: 预检：已装 App / 残留插件 / dpkg 缓存
    private func preflight() {
        // 老版本可能把 lists / archives 整目录删过，这里先补回来，Sileo 才能正常刷新
        ScanEngine.ensureAptSkeleton()
        UsageIndex.shared.loadIfNeeded()
        loadInstalledApps()
        loadContainerOwners()
        loadAppResidue()
        loadZombieTweaks()
        loadStrayPluginArtifacts()
        collectAptCaches()
    }

    private func loadInstalledApps() {
        // 来源一：系统 App 目录与越狱 App 目录
        var dirs = ["/Applications", "/private/var/staged_system_apps", "/var/jb/Applications"]
        if let jb = ScanEngine.jbRoot { dirs.append(jb + "/Applications") }
        for dir in Set(dirs) {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasSuffix(".app") {
                readBundleID(dir + "/" + name + "/Info.plist")
            }
        }

        // 来源二：所有 App 的 bundle 容器（TrollStore、正常安装、重签的都在这里）。
        // 少了这一步，TrollStore 装的 Filza / Sileo 会被当成已卸载，数据容器会被判孤儿删掉。
        var bundleRoots = ["/private/var/containers/Bundle/Application",
                           "/var/containers/Bundle/Application"]
        if let jb = ScanEngine.jbRoot {
            bundleRoots.append(jb + "/var/containers/Bundle/Application")
        }
        for root in Set(bundleRoots) {
            guard let uuids = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for uuid in uuids where !uuid.hasPrefix(".") {
                let inner = root + "/" + uuid
                guard let apps = try? fm.contentsOfDirectory(atPath: inner) else { continue }
                for a in apps where a.hasSuffix(".app") {
                    let bid = readBundleID(inner + "/" + a + "/Info.plist")
                    if let bid, !bid.isEmpty { containerOwners[uuid.uppercased()] = bid }
                }
            }
        }

        // 来源三：LaunchServices 注册表，系统自己记的已装 App 名单，最权威
        for map in ["/private/var/mobile/Library/MobileInstallation/LastLaunchServicesMap.plist",
                    "/var/mobile/Library/MobileInstallation/LastLaunchServicesMap.plist"] {
            guard let d = try? Data(contentsOf: URL(fileURLWithPath: map), options: .mappedIfSafe),
                  let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any] else { continue }
            for bucket in ["Applications", "User"] {
                if let sec = pl[bucket] as? [String: Any] {
                    for k in sec.keys { installedIDs.insert(k.lowercased()) }
                }
            }
        }
    }

    /// Data 容器与 AppGroup 的目录名也是 UUID，metadata 里写着它属于哪个 App
    private func loadContainerOwners() {
        for base in ["/private/var/mobile/Containers/Data/Application",
                     "/private/var/mobile/Containers/Shared/AppGroup"] {
            guard let names = try? fm.contentsOfDirectory(atPath: base) else { continue }
            for n in names where !n.hasPrefix(".") {
                let meta = base + "/" + n + "/.com.apple.mobile_container_manager.metadata.plist"
                guard containerOwners[n.uppercased()] == nil,
                      let d = try? Data(contentsOf: URL(fileURLWithPath: meta), options: .mappedIfSafe),
                      let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any],
                      let bid = pl["MCMMetadataIdentifier"] as? String, !bid.isEmpty else { continue }
                containerOwners[n.uppercased()] = bid
            }
        }
    }

    /// 推出这条清理项属于哪个 App（bundle id）；判断不出来就返回空
    /// 目录是否属于写死锁定的 App（微信 / 豆包）：容器按 UUID 反查，其余按路径关键字兜底
    private func isHardLockedTree(_ path: String) -> Bool {
        let owner = ownerOf(path)
        if !owner.isEmpty, ScanEngine.isHardLocked(path: path, owner: owner) { return true }
        return ScanEngine.isHardLocked(path: path, owner: "")
    }

    private func ownerOf(_ path: String) -> String {
        let low = path.lowercased()
        // 1) 容器路径：按 UUID 反查
        if low.contains("/containers/") {
            for part in low.split(separator: "/") {
                if let bid = containerOwners[String(part).uppercased()] { return bid }
            }
        }
        // 2) 路径里直接带 bundle id 的目录（Caches/com.xxx、Preferences/com.xxx.plist）
        for part in path.split(separator: "/").reversed() {
            var name = String(part)
            if name.hasSuffix(".plist") { name = String(name.dropLast(6)) }
            if name.contains(".") && !name.contains("-") && name.count > 4,
               name.range(of: "^[A-Za-z0-9._]+$", options: .regularExpression) != nil,
               name.contains(".com") || name.hasPrefix("com.") || name.hasPrefix("group.") || name.hasPrefix("org.") || name.hasPrefix("me.") || name.hasPrefix("net.") {
                return name
            }
        }
        return ""
    }

    @discardableResult
    private func readBundleID(_ plist: String) -> String? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: plist), options: .mappedIfSafe),
              let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any],
              let bid = pl["CFBundleIdentifier"] as? String else { return nil }
        installedIDs.insert(bid.lowercased())
        return bid
    }

    private func loadZombieTweaks() {
        let dirs = ScanEngine.existingTweakDirs()
        tweakDirsChecked = dirs.count
        UsageIndex.shared.loadIfNeeded()
        var seenBase = Set<String>()
        for dir in dirs {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            // 同一个目录里现存的 dylib 名字，先收一份（真机上常有 libXxx.dylib / XxxPrefs.dylib 的写法）
            let localDylibs = names.filter { $0.lowercased().hasSuffix(".dylib") }
            for name in names where name.hasSuffix(".plist") {
                let base = String(name.dropLast(6))
                guard seenBase.insert(base.lowercased()).inserted else { continue }
                let plistPath = dir + "/" + name

                // 四条「还在用」证据，任一成立就照列但锁死，绝不参与清理
                var alive = false
                var note = "dylib 已不存在"
                if fm.fileExists(atPath: dir + "/" + base + ".dylib")
                    || localDylibs.contains(where: { UsageIndex.looseMatch($0, name) }) {
                    alive = true
                    note = "同目录里 dylib 还在 · 已锁定"
                } else if UsageIndex.shared.hasDylib(base) {
                    alive = true
                    note = "别的注入目录里 dylib 还在 · 已锁定"
                } else if UsageIndex.shared.hasPanel(base) {
                    alive = true
                    note = "设置面板 / 入口还在 · 已锁定"
                } else if UsageIndex.shared.isOwned(plistPath) {
                    alive = true
                    note = "属于已安装包装的文件 · 已锁定"
                }

                let attrs = try? fm.attributesOfItem(atPath: plistPath)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let mtime = (attrs?[.modificationDate] as? Date) ?? Date()
                record(ScanItem(path: ScanEngine.virtualJB(plistPath),
                                size: size,
                                kind: .zombie,
                                mtime: mtime,
                                displayName: name,
                                subtitle: note,
                                inUse: alive))
            }
        }
    }

    /// 插件残留的第二、三类：dylib 还在但没人调用它；设置面板还挂在系统设置里但插件本体已经没了
    private func loadStrayPluginArtifacts() {
        let dlDirs = ScanEngine.existingTweakDirs()
        let dlSet = Set(dlDirs)
        if tweakDirsChecked == 0 { tweakDirsChecked = dlDirs.count }

        // 先把所有 .dylib / .plist 的基名收齐
        var dylibStems = Set<String>()
        var plistStems = Set<String>()
        for dir in dlSet {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for n in names {
                let low = n.lowercased()
                if low.hasSuffix(".dylib") { dylibStems.insert(String(low.dropLast(6))) }
                if low.hasSuffix(".plist") { plistStems.insert(String(low.dropLast(6))) }
            }
        }

        // 核心库绝不参与残留判定：误删会直接让所有插件失效
        let coreHints = ["substrate", "hooker", "ellekit", "rocketbootstrap", "cydia",
                         "preferenceloader", "libjailbreak", "libkrw", "sandbox"]

        // 孤立 dylib：没有同名滤镜 plist，MobileSubstrate 根本不会加载它
        for dir in dlSet {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for n in names where n.lowercased().hasSuffix(".dylib") {
                let stem = String(n.lowercased().dropLast(6))
                guard !coreHints.contains(where: { stem.contains($0) }) else { continue }
                let full = dir + "/" + n

                // 还在用：有滤波器（会被加载）/ 有面板接管 / 已被某个已装包装过
                var alive = false
                var note = "孤立 dylib · 没有滤波器 plist，不会被加载"
                if plistStems.contains(stem) || UsageIndex.shared.hasFilter(stem) {
                    alive = true
                    note = "滤波器 plist 还在 · 已锁定"
                } else if UsageIndex.shared.hasPanel(stem) {
                    alive = true
                    note = "设置面板还在 · 已锁定"
                } else if UsageIndex.shared.isOwned(full) {
                    alive = true
                    note = "属于已安装包装的文件 · 已锁定"
                }

                let attrs = try? fm.attributesOfItem(atPath: full)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                guard size > 0 else { continue }
                record(ScanItem(path: ScanEngine.virtualJB(full),
                                size: size,
                                kind: .pluginResidue,
                                mtime: (attrs?[.modificationDate] as? Date) ?? Date(),
                                displayName: n,
                                subtitle: note,
                                inUse: alive))
            }
        }

        // 残留 PreferenceBundle：插件设置面板
        var pbDirs = ["/Library/PreferenceBundles", "/var/jb/Library/PreferenceBundles"]
        if let jb = ScanEngine.jbRoot { pbDirs.append(jb + "/Library/PreferenceBundles") }
        var liveBundles = Set<String>()
        for dir in Set(pbDirs) {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for n in names where n.lowercased().hasSuffix(".bundle") {
                liveBundles.insert(String(n.lowercased().dropLast(7)))
            }
        }
        for dir in Set(pbDirs) {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for n in names where n.lowercased().hasSuffix(".bundle") {
                let stem = String(n.lowercased().dropLast(7))
                let full = dir + "/" + n

                // 只用插件本体 dylib / 滤镜当证据：面板自己还在，证明不了自己在用
                var alive = false
                var note = "残留设置面板 · 对应插件 dylib 已不存在"
                if dylibStems.contains(stem) || dylibStems.contains(where: { UsageIndex.looseMatch($0, stem) })
                    || UsageIndex.shared.hasDylib(stem) {
                    alive = true
                    note = "插件 dylib 还在 · 已锁定"
                } else if UsageIndex.shared.hasFilter(stem) {
                    alive = true
                    note = "滤波器 plist 还在 · 已锁定"
                } else if UsageIndex.shared.isOwned(full) {
                    alive = true
                    note = "属于已安装包装的目录 · 已锁定"
                }

                guard let size = dirSize(full), size > 0 else { continue }
                let mtime = ((try? fm.attributesOfItem(atPath: full))?[.modificationDate] as? Date) ?? Date()
                record(ScanItem(path: ScanEngine.virtualJB(full),
                                size: size,
                                kind: .pluginResidue,
                                mtime: mtime,
                                displayName: n,
                                subtitle: note,
                                inUse: alive))
            }
        }

        // 失效的 PreferenceLoader 条目：指向一个已经不存在的设置面板，设置里点开就是白页
        var plDirs = ["/Library/PreferenceLoader/Preferences", "/var/jb/Library/PreferenceLoader/Preferences"]
        if let jb = ScanEngine.jbRoot { plDirs.append(jb + "/Library/PreferenceLoader/Preferences") }
        for dir in Set(plDirs) {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for n in names where n.lowercased().hasSuffix(".plist") {
                let full = dir + "/" + n
                guard let d = try? Data(contentsOf: URL(fileURLWithPath: full), options: .mappedIfSafe),
                      let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any] else { continue }
                var target = ""
                if let entry = pl["entry"] as? [String: Any], let b = entry["bundle"] as? String { target = b }
                if target.isEmpty, let b = pl["bundle"] as? String { target = b }
                guard !target.isEmpty else { continue }
                let stem = ((target as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
                guard !liveBundles.contains(stem) else { continue }
                if UsageIndex.shared.isOwned(full) { continue }
                if UsageIndex.shared.hasPanel(stem) { continue }
                let size = ((try? fm.attributesOfItem(atPath: full))?[.size] as? NSNumber)?.int64Value ?? 0
                record(ScanItem(path: ScanEngine.virtualJB(full),
                                size: size,
                                kind: .pluginResidue,
                                mtime: ((try? fm.attributesOfItem(atPath: full))?[.modificationDate] as? Date) ?? Date(),
                                displayName: n,
                                subtitle: "失效设置入口 · 指向的面板 \(target) 不存在"))
            }
        }
    }

    private func collectAptCaches() {
        // 只列目录里的文件，绝不把 lists / archives 目录本身列为可删项：
        // 目录一旦被移走，Sileo 启动就崩、下载报 ".partial 不存在"，Filza 读包信息也会闪退。
        let bases = ScanEngine.aptBaseDirs()
        for base in bases {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: base, isDirectory: &isDir), isDir.boolValue else { continue }
            pruneExtra.insert(ScanEngine.canonical(base))
            guard let names = try? fm.contentsOfDirectory(atPath: base) else { continue }
            for n in names {
                if n == "partial" || n == "lock" || n.hasSuffix(".lock") { continue }
                let full = base + "/" + n
                guard let attrs = try? fm.attributesOfItem(atPath: full) else { continue }
                guard (attrs[.type] as? FileAttributeType) == .typeRegular else { continue }
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                guard size >= config.minSize else { continue }
                // dpkg / apt 缓存整类锁死：这里只看 inUse，用来说明它是否还有对应源
                let referenced = UsageIndex.shared.aptFileInUse(n)
                record(ScanItem(path: ScanEngine.virtualJB(full),
                                size: size,
                                kind: .apt,
                                mtime: (attrs[.modificationDate] as? Date) ?? Date(),
                                displayName: n,
                                subtitle: referenced ? "对应软件源还在用 · 已锁定"
                                                     : "缓存索引 · 已锁定（只查看）",
                                inUse: true))
            }
        }
    }

    private func orphanContainer(_ path: String) -> ScanItem? {
        let prefix = "/private/var/mobile/Containers/Data/Application/"
        guard path.hasPrefix(prefix) else { return nil }
        let rest = String(path.dropFirst(prefix.count))
        guard !rest.contains("/"), rest.count > 8 else { return nil }
        let meta = path + "/.com.apple.mobile_container_manager.metadata.plist"
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: meta), options: .mappedIfSafe),
              let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any],
              let bid = pl["MCMMetadataIdentifier"] as? String else { return nil }
        guard !installedIDs.contains(bid.lowercased()) else { return nil }
        guard let size = dirSize(path), size > 0 else { return nil }
        let mtime = ((try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? Date()
        return ScanItem(path: path, size: size, kind: .orphan, mtime: mtime,
                        displayName: bid, subtitle: "App 已卸载 · 容器残留")
    }

    // MARK: App 卸载残留（容器之外：偏好文件 / 缓存目录 / 界面状态）
    /// 判定依据：偏好文件名就是 bundle id，而这个 id 不在已装 App 列表里。
    /// 系统 App 与插件偏好一律排除，避免把 com.apple.* 或 local.jibo.* 当残留删掉。
    /// 这个标识（可能带 .banner / .settings 这类尾巴）是不是已安装包的——插件偏好常这么写
    private func relatedToInstalledPackage(_ bid: String) -> Bool {
        UsageIndex.shared.loadIfNeeded()
        var parts = bid.lowercased().split(separator: ".").map(String.init)
        while parts.count >= 2 {
            if UsageIndex.shared.isInstalledPackage(parts.joined(separator: ".")) { return true }
            parts.removeLast()
        }
        return false
    }

    private func loadAppResidue() {
        guard config.kinds.contains(.appResidue) else { return }

        func looksLikeAppID(_ raw: String) -> Bool {
            let low = raw.lowercased()
            guard low.contains("."), low.count > 5, !low.hasPrefix(".") else { return false }
            if low.hasPrefix("com.apple.") { return false }          // 系统组件大量用到偏好文件
            if low.contains("jibo") { return false }                  // 本机插件自己的偏好
            if low.hasPrefix("group.") { return false }               // App 组共享，映射不到单个 App
            if low.hasPrefix("systemgroup.") { return false }         // 系统组（iCloud 等）
            if low.hasPrefix("com.apple") { return false }
            return true
        }

        // 1) 偏好文件：~/Library/Preferences/<bundleid>.plist
        let prefDirs = ["/private/var/mobile/Library/Preferences"]
        for dir in prefDirs {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for n in names where n.hasSuffix(".plist") {
                let bid = String(n.dropLast(6))
                guard looksLikeAppID(bid), !installedIDs.contains(bid.lowercased()) else { continue }
                let full = dir + "/" + n
                // 插件包的偏好（包名就是 bundle id）→ 包里还在装，别当 App 残留
                if relatedToInstalledPackage(bid) { continue }
                if UsageIndex.shared.isOwned(full) { continue }
                guard let attrs = try? fm.attributesOfItem(atPath: full) else { continue }
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                record(ScanItem(path: full, size: size, kind: .appResidue,
                                mtime: (attrs[.modificationDate] as? Date) ?? Date(),
                                displayName: bid,
                                subtitle: "App 已卸载 · 只剩偏好文件"))
            }
        }

        // 2) 缓存目录：~/Library/Caches/<bundleid>
        let cacheDirs = ["/private/var/mobile/Library/Caches"]
        for dir in cacheDirs {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for n in names {
                guard looksLikeAppID(n), !installedIDs.contains(n.lowercased()) else { continue }
                if relatedToInstalledPackage(n) { continue }
                let full = dir + "/" + n
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let size = dirSize(full), size > 0 else { continue }
                record(ScanItem(path: full, size: size, kind: .appResidue,
                                mtime: ((try? fm.attributesOfItem(atPath: full))?[.modificationDate] as? Date) ?? Date(),
                                displayName: n,
                                subtitle: "App 已卸载 · 只剩缓存目录"))
            }
        }

        // 3) 界面状态：~/Library/Saved Application State/<bundleid>.savedState
        let stateDir = "/private/var/mobile/Library/Saved Application State"
        if let names = try? fm.contentsOfDirectory(atPath: stateDir) {
            for n in names where n.hasSuffix(".savedState") {
                let bid = String(n.dropLast(11))
                guard looksLikeAppID(bid), !installedIDs.contains(bid.lowercased()) else { continue }
                if relatedToInstalledPackage(bid) { continue }
                let full = stateDir + "/" + n
                guard let size = dirSize(full), size > 0 else { continue }
                record(ScanItem(path: full, size: size, kind: .appResidue,
                                mtime: ((try? fm.attributesOfItem(atPath: full))?[.modificationDate] as? Date) ?? Date(),
                                displayName: n,
                                subtitle: "App 已卸载 · 只剩界面快照状态"))
            }
        }
    }

    // MARK: 相似图片（dHash 9x8，汉明距离聚类）
    private struct PhotoCand { let path: String; let size: Int64; let mtime: Date; let name: String; let hash: UInt64 }

    private func dHash64(_ path: String) -> UInt64? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 72
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        var buf = [UInt8](repeating: 0, count: 9 * 8)
        let cs = CGColorSpaceCreateDeviceGray()
        var h: UInt64 = 0
        // CGContext 只借用这块内存，绘制必须在闭包内完成，否则指针已失效
        let ok: Bool = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 9, height: 8,
                                      bitsPerComponent: 8, bytesPerRow: 9, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 9, height: 8))
            let px = raw.bindMemory(to: UInt8.self)
            var bit: UInt64 = 0
            for y in 0..<8 {
                for x in 0..<8 {
                    if px[y * 9 + x] > px[y * 9 + x + 1] { h |= (UInt64(1) << bit) }
                    bit += 1
                }
            }
            return true
        }
        guard ok else { return nil }
        return h
    }

    private func hamming(_ a: UInt64, _ b: UInt64) -> Int {
        return Int((a ^ b).nonzeroBitCount)
    }

    private func loadSimilarPhotos(progress: (ScanProgress) -> Void) {
        let fmr = fm
        let roots = ["/private/var/mobile/Media/DCIM"]
        let exts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif"]
        let minSize: Int64 = 200 * 1024
        let maxFiles = 2500

        var paths: [String] = []
        var stack = roots
        while let dir = stack.popLast(), paths.count < maxFiles {
            guard let names = try? fmr.contentsOfDirectory(atPath: dir) else { continue }
            for n in names {
                if isCancelledNow || !pauseGate() { return }
                let full = dir + "/" + n
                guard let attrs = try? fmr.attributesOfItem(atPath: full) else { continue }
                if (attrs[.type] as? FileAttributeType) == .typeDirectory {
                    if stack.count < 64 { stack.append(full) }
                    continue
                }
                let ext = (n.lowercased() as NSString).pathExtension
                guard exts.contains(ext) else { continue }
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                guard size >= minSize else { continue }
                paths.append(full)
                if paths.count >= maxFiles { break }
            }
        }
        guard paths.count > 1 else { return }

        emit(progress, phase: "分析相似图片", currentPath: "0 / \(paths.count)", absolute: 0.72, force: true)

        var cands: [PhotoCand] = []
        for (i, p) in paths.enumerated() {
            if isCancelledNow || !pauseGate() { return }
            if i % 100 == 0 {
                if footprintMB() > 800 { break }
                emit(progress, phase: "分析相似图片",
                     currentPath: "\(i) / \(paths.count)",
                     absolute: 0.72 + 0.08 * (Double(i) / Double(max(1, paths.count))))
            }
            autoreleasepool {
                guard let h = dHash64(p),
                      let attrs = try? fmr.attributesOfItem(atPath: p) else { return }
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                cands.append(PhotoCand(path: p, size: size,
                                       mtime: (attrs[.modificationDate] as? Date) ?? Date(),
                                       name: (p as NSString).lastPathComponent, hash: h))
            }
        }
        guard cands.count > 1 else { return }

        // 聚类：与簇代表图汉明距离 ≤ 6 视为同一画面
        var clusters: [[PhotoCand]] = []
        for c in cands {
            var placed = false
            for idx in clusters.indices {
                if hamming(clusters[idx][0].hash, c.hash) <= 6 {
                    clusters[idx].append(c)
                    placed = true
                    break
                }
            }
            if !placed { clusters.append([c]) }
        }

        emit(progress, phase: "归集相似图片", currentPath: "", absolute: 0.80, force: true)
        var groups = 0
        for cl in clusters where cl.count > 1 {
            // 保留：尺寸最大者，同尺寸保留最新
            guard let keep = cl.max(by: { a, b in
                a.size == b.size ? a.mtime < b.mtime : a.size < b.size
            }) else { continue }
            groups += 1
            for c in cl where c.path != keep.path {
                record(ScanItem(path: c.path, size: c.size, kind: .similarPhoto, mtime: c.mtime,
                                displayName: c.name,
                                subtitle: "与 \(keep.name) 画面相似 · 保留 \(ByteFmt.string(keep.size)) 那张"))
            }
        }
        emit(progress, phase: "相似图片完成", currentPath: "共 \(groups) 组",
             absolute: 0.82, force: true)
    }

    // MARK: 重复文件
    private func analyzeDuplicates(progress: (ScanProgress) -> Void) {
        guard dupCandidates.count > 1 else { return }
        var bySize: [Int64: [DupCand]] = [:]
        for c in dupCandidates { bySize[c.size, default: []].append(c) }

        // 只有「大小相同」才可能是重复：先按计划量算出要读多少字节，用于真实进度
        var planned: Int64 = 0
        for (_, group) in bySize where group.count > 1 { planned += group.reduce(0) { $0 + $1.size } }
        dupTotal = max(1, planned)
        dupDone = 0
        var hashed: Int64 = 0
        let budget: Int64 = 1200 * 1024 * 1024      // 全量哈希预算 1.2GB，防止无限读盘
        let memoryCeilingMB = 900                    // 自身占用超过 900MB 立刻收工，绝不碰 3GB 线

        for (size, group) in bySize where group.count > 1 {
            if isCancelledNow || !pauseGate() { return }
            if hashed > budget || trimmedByMemory { break }
            var byHead: [String: [DupCand]] = [:]
            for c in group {
                if isCancelledNow || !pauseGate() { return }
                let h: String? = autoreleasepool { hashFile(c.path, limit: 65536) }
                guard let h = h else { continue }
                byHead[h, default: []].append(c)
                hashed += min(65536, size)
            }
            for sub in byHead.values where sub.count > 1 {
                var exact: [String: [DupCand]] = [:]
                for c in sub {
                    if isCancelledNow || !pauseGate() { return }
                    if footprintMB() > memoryCeilingMB { trimmedByMemory = true; break }
                    if hashed > budget { break }
                    let ck = HashCache.key(path: c.path, size: c.size, mtime: c.mtime)
                    var cached = false
                    var h: String? = HashCache.get(ck)
                    if h != nil { cached = true }
                    if h == nil {
                        h = autoreleasepool { hashFile(c.path, limit: nil) }
                        if let v = h { HashCache.put(ck, v) }
                    }
                    dupDone += c.size
                    if let h = h {
                        exact[h, default: []].append(c)
                        if !cached { hashed += size }
                    }
                    emit(progress, phase: "比对重复文件",
                         currentPath: c.name,
                         fraction: dupFraction())
                }
                HashCache.flush()
        if trimmedByMemory { break }
                for same in exact.values where same.count > 1 {
                    guard let keep = same.max(by: { $0.mtime < $1.mtime }) else { continue }
                    let keepName = (keep.path as NSString).lastPathComponent
                    for c in same where c.path != keep.path {
                        let item = ScanItem(path: c.path, size: c.size, kind: .dup, mtime: c.mtime,
                                            displayName: c.name,
                                            subtitle: "重复 ×\(same.count) · 保留 \(keepName)")
                        if config.kinds.contains(.dup) {
                            record(item)
                        }
                    }
                }
            }
            emit(progress, phase: "比对重复文件",
                 currentPath: "已比对 \(hashed / 1048576) MB",
                 fraction: dupFraction(), force: true)
        }
        HashCache.flush()
        if trimmedByMemory {
            emit(progress, phase: "重复分析已提前收工", currentPath: "内存接近上限，先出结果",
                 fraction: dupFraction(), force: true)
        }
    }

    private func dupFraction() -> Double {
        guard dupTotal > 0 else { return 0.8 }
        return min(1, Double(dupDone) / Double(dupTotal))
    }

    /// 当前进程物理占用（MB）；取不到时返回 -1，调用方跳过护栏
    private func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { p in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), p, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    private func hashFile(_ path: String, limit: Int?) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        var remaining = limit ?? Int.max
        while remaining > 0 {
            let n = Swift.min(256 * 1024, remaining)
            let chunk = fh.readData(ofLength: n)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            remaining -= chunk.count
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 进度（4Hz 节流，避免刷爆主线程）
    private func emit(_ progress: (ScanProgress) -> Void,
                      phase: String,
                      currentPath: String,
                      fraction: Double? = nil,
                      absolute: Double? = nil,
                      force: Bool = false) {
        let now = Date().timeIntervalSince1970
        if !force && now - lastEmit < 0.25 { return }
        lastEmit = now
        // 阶段权重：遍历 0→78%，重复比对 78→97%，归组收尾到 100%
        let overall: Double
        if let a = absolute {
            overall = a
        } else if let f = fraction {
            overall = 0.85 + 0.13 * f
        } else {
            overall = 0.02 + 0.70 * rawWalkFraction()
        }
        progress(ScanProgress(phase: phase,
                              scanned: found.count,
                              currentPath: currentPath,
                              foundBytes: bytesTotal,
                              visitedDirs: dirsVisited,
                              queued: queue.count > head ? queue.count - head : 0,
                              isPaused: isPausedNow,
                              counts: kindCounts,
                              fraction: min(1, max(0, overall))))
    }

    private func rawWalkFraction() -> Double {
        let total = Double(dirsVisited + (queue.count - head))
        guard total > 0 else { return 1 }
        return min(1, Double(dirsVisited) / total)
    }

    // MARK: 归组
    private func buildResult() -> ScanResult {
        ScanResult.make(items: found, dirs: dirsVisited,
                        tweakDirs: tweakDirsChecked, skippedDirs: skippedDirs)
    }

    /// 扫描正常收尾后，把「整棵子树零命中」的目录交给调用方落盘
    func makeCleanRoots() -> [String: Double]? {
        guard !isCancelledNow else { return nil }
        return CleanRootCache.build(visited: visitedMtimes,
                                    found: found.map { $0.path },
                                    carried: carriedRoots)
    }

    var skippedSubtreeCount: Int { skippedDirs }

    // MARK: 单文件分类
    private func classify(path: String, name: String, size: Int64, mtime: Date) -> ScanItem? {
        let low = name.lowercased()
        let ext = (low as NSString).pathExtension

        if low.hasSuffix(".ipa") || low.hasSuffix(".tipa") {
            var bid: String?
            var ver: String?
            if let r = IPAParser.parse(URL(fileURLWithPath: path)) {
                bid = r.bundleId
                ver = r.version
            }
            return ScanItem(path: path, size: size, kind: .ipa, mtime: mtime,
                            groupKey: "\(bid ?? path)@\(ver ?? "?")",
                            displayName: bid ?? (name as NSString).deletingPathExtension,
                            subtitle: "v\(ver ?? "?")",
                            versionString: ver ?? "")
        }
        if low.hasSuffix(".deb") {
            var pkg: String?
            var ver: String?
            var arch: String?
            if let r = DEBParser.control(URL(fileURLWithPath: path)) {
                pkg = r.package
                ver = r.version
                arch = r.arch
            }
            if pkg == nil {
                let f = DEBParser.fromFilename(name)
                pkg = f.0
                ver = f.1
                arch = f.2
            }
            // 安装方案按包架构判定（roothide = iphoneos-arm64e），文件名只是兜底
            let a = arch ?? (low.contains("arm64e") ? "iphoneos-arm64e" : "iphoneos-arm64")
            let scheme: String
            if a.contains("arm64e") || low.contains("roothide") {
                scheme = "roothide"
            } else if a.contains("arm64") {
                scheme = "rootless"
            } else {
                scheme = "rootful"
            }
            let mine = JBEnv.shared.scheme.dpkgArch
            let cross = (mine != "未知" && a != mine) ? " · 非本机架构" : ""
            let pkgName = pkg ?? ""
            let installed = !pkgName.isEmpty && UsageIndex.shared.isInstalledPackage(pkgName)
            return ScanItem(path: path, size: size, kind: .deb, mtime: mtime,
                            groupKey: "\(pkg ?? path)|\(scheme)|\(a)",
                            displayName: pkg ?? (name as NSString).deletingPathExtension,
                            subtitle: "v\(ver ?? "?") · \(scheme)\(cross)"
                                + (installed ? " · 已安装，已锁定" : ""),
                            versionString: ver ?? "",
                            package: pkgName,
                            inUse: installed)
        }

        // 以下类别会真正删文件，只落在可写用户区域
        guard ScanEngine.isUserWritable(path) else { return nil }

        if ScanEngine.logExts.contains(ext) {
            return ScanItem(path: path, size: size, kind: .log, mtime: mtime,
                            displayName: name, subtitle: ext.uppercased())
        }
        if ScanEngine.junkNames.contains(name) {
            return ScanItem(path: path, size: size, kind: .junk, mtime: mtime,
                            displayName: name, subtitle: "系统垃圾")
        }
        if ScanEngine.junkExts.contains(ext) {
            return ScanItem(path: path, size: size, kind: .junk, mtime: mtime,
                            displayName: name, subtitle: "." + ext)
        }
        if ScanEngine.tempExts.contains(ext) {
            return ScanItem(path: path, size: size, kind: .temp, mtime: mtime,
                            displayName: name, subtitle: "." + ext)
        }
        if name.hasSuffix("~") {
            return ScanItem(path: path, size: size, kind: .temp, mtime: mtime,
                            displayName: name, subtitle: "临时")
        }
        if low == "core" || low.hasPrefix("core.") {
            return ScanItem(path: path, size: size, kind: .log, mtime: mtime,
                            displayName: name, subtitle: "core dump")
        }
        if size == 0 {
            return ScanItem(path: path, size: 0, kind: .empty, mtime: mtime,
                            displayName: name, subtitle: "0 字节")
        }
        return nil
    }

    // MARK: 缓存目录
    private func makeCacheItem(path: String, name: String) -> ScanItem? {
        // 只收用户可写区里的缓存：/System、/usr、App 包内同名目录列出来也删不掉，
        // 会把「可清理总量」虚高，直接不收。
        guard ScanEngine.isUserWritable(path) else { return nil }
        guard let size = dirSize(path), size > 0,
              let attrs = try? fm.attributesOfItem(atPath: path) else { return nil }
        let mtime = (attrs[.modificationDate] as? Date) ?? Date()
        let low = path.lowercased()
        let isSystem = low.hasPrefix("/private/var/mobile/library/caches")
            || low.hasPrefix("/private/var/mobile/library/logs")
            || low.hasPrefix("/private/var/tmp")
        var owner = ""
        if let r = path.range(of: "/Containers/Data/Application/") {
            if let slash = path[r.upperBound...].firstIndex(of: "/") {
                let uuid = String(path[r.upperBound..<slash])
                owner = appName(forContainer: uuid) ?? String(uuid.prefix(8))
            }
        }
        return ScanItem(path: path, size: size,
                        kind: isSystem ? .sysCache : .appCache,
                        mtime: mtime,
                        displayName: owner.isEmpty ? name : "\(owner) / \(name)",
                        subtitle: isSystem ? "系统缓存" : "App 缓存")
    }

    /// 可中断的目录体积统计；上限 30000 个文件，避免单个巨型缓存拖死扫描。
    private func dirSize(_ path: String, budget: Int = 30000) -> Int64? {
        guard let e = fm.enumerator(at: URL(fileURLWithPath: path),
                                    includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                    options: [.skipsHiddenFiles],
                                    errorHandler: nil) else { return nil }
        var total: Int64 = 0
        var n = 0
        for case let f as URL in e {
            if isCancelledNow { break }
            if !pauseGate() { break }
            n += 1
            if n > budget { break }
            if let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               v.isRegularFile == true, let sz = v.fileSize {
                total += Int64(sz)
            }
        }
        return total
    }

    private func appName(forContainer uuid: String) -> String? {
        let meta = "/private/var/mobile/Containers/Data/Application/\(uuid)/.com.apple.mobile_container_manager.metadata.plist"
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: meta)),
              let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any],
              let bid = pl["MCMMetadataIdentifier"] as? String else { return nil }
        return bid.split(separator: ".").last.map(String.init)
    }

    // MARK: 路径规范化
    /// /var 在 iOS 上是 /private/var 的符号链接，统一按真实路径做去重键。
    /// 注意 /var/jb 例外：它是越狱入口软链，改写成 /private/var/jb 之后既不存在也匹配不上白名单。
    static func canonical(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.contains("//") {
            p = p.replacingOccurrences(of: "//", with: "/")
        }
        if p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        let lower = p.lowercased()
        if lower == "/var/jb" || lower.hasPrefix("/var/jb/") { return p }
        if lower == "/var" { return "/private/var" }
        if lower.hasPrefix("/var/") { return "/private" + p }
        if lower == "/tmp" { return "/private/var/tmp" }
        if lower == "/etc" { return "/private/etc" }
        return p
    }

    // MARK: 可写区（小型垃圾/日志/空文件的判定域）
    private static let writableRoots: [String] = [
        "/private/var/mobile",
        "/private/var/tmp",
        "/private/var/minis",
        "/private/var/root",
        "/var/jb/var/mobile"
    ]
    static func isUserWritable(_ path: String) -> Bool {
        let p = virtualJB(canonical(path)).lowercased()
        if isCoreProtected(p) { return false }
        return writableRoots.contains { p == $0 || p.hasPrefix($0 + "/") }
    }

    // MARK: 删除护栏
    /// 成品包（ipa/deb）用黑名单：不在系统区、dpkg 库、插件框架里就允许删。
    /// 用户真正的 deb 常躺在 Files「我的 iPhone」（AppGroup File Provider Storage）、
    /// 隐根目录、Documents 里，白名单模型会把这些全判死。
    private static let packageDenySubstrings: [String] = [
        "/usr/", "/bin/", "/sbin/", "/system/", "/private/etc/",
        "/private/preboot", "/private/var/db/", "/private/var/keychains",
        "/private/var/containers/bundle", "/applications/", "/staged_system_apps",
        "/mobilesubstrate/", "/var/lib/dpkg", "/library/dpkg",
        "jibo_repo/live", "jibo_repo/pending", "/live-files"
    ]
    /// 垃圾/缓存/日志只允许在这些目录内删
    private static let writableDeleteRoots: [String] = [
        "/private/var/mobile/documents",
        "/private/var/mobile/downloads",
        "/private/var/mobile/media/downloads",
        "/private/var/mobile/media/documents",
        "/private/var/minis/shared",
        "/private/var/minis/workspace",
        "/private/var/minis/attachments",
        "/private/var/minis/offloads"
    ]

    /// 删除风险提示：返回 nil 表示常规项；返回文字则在下单前必须让用户看见。
    /// 这是 1.4.3 那次事故的教训——把 apt 目录、活跃 App 容器当普通垃圾删掉，工具会直接打不开。
    static func riskNote(_ item: ScanItem) -> String? {
        let p = virtualJB(canonical(item.path)).lowercased()
        if p == "/var/lib/apt/lists" || p == "/var/cache/apt/archives"
            || p.hasSuffix("/var/lib/apt/lists") || p.hasSuffix("/var/cache/apt/archives") {
            return "apt 目录本身：删了 Sileo / Filza 会闪退"
        }
        switch item.kind {
        case .orphan:
            let bid = item.displayName.lowercased()
            let managers = ["sileo", "zebra", "cydia", "installer", "filza", "roothide", "dopamine", "trollstore"]
            if managers.contains(where: { bid.contains($0) }) {
                return "\(item.displayName) 是包管理器 / 文件工具的数据容器，删了它本身可能打不开"
            }
            // 普通孤儿容器是已卸载 App 的数据，属于本工具的主战场，不当作风险反复骚扰
            return nil
        case .zombie, .pluginResidue:
            return "插件相关文件：删错会让对应插件的设置面板或注入失效"
        case .appResidue, .sysCache, .appCache:
            if p.contains("/containers/data/application/") || p.contains("/containers/shared/appgroup/") {
                return "位于仍然存在的 App 容器内，可能影响正在用的 App"
            }
            return nil
        case .similarPhoto:
            return "相册原图：删后照片库里会留空位，无法从 App 内撤销以外恢复"
        case .bigFile:
            return item.size >= 1024 * 1024 * 1024 ? "超过 1GB 的单个文件，删前请确认路径" : nil
        default:
            return nil
        }
    }

    static func isDeletable(_ item: ScanItem) -> Bool {
        // 检测阶段已确认「还在用 / 与已装包有关联」的，照样列出来但锁死
        if item.inUse { return false }
        return isDeletable(item.path, kind: item.kind)
    }
    static func isDeletionProtected(_ item: ScanItem) -> Bool { !isDeletable(item) }

    // MARK: - 系统 / 越狱核心硬保护
    /// 按插件说明（README 的保护路径）：系统文件与越狱环境文件不进入清理名单。
    /// 隐根机器上这条尤其关键 —— 越狱根整棵树都不允许删，只有「apt 缓存文件」和
    /// 「插件残留」这两个本工具明确提供的项目放行，而且都进回收站、可撤销。
    private static let systemMarkers: [String] = [
        "/system/", "/usr/", "/bin/", "/sbin/", "/etc/", "/private/etc/",
        "/applications/", "/private/preboot", "/private/var/db/",
        "/private/var/keychains", "/private/var/containers/bundle",
        "/private/var/staged_system_apps", "/developer/", "/cores/",
        "/private/var/vm/", "/private/firmware/"
    ]
    private static let jbMarkers: [String] = [
        "/library/mobilesubstrate", "/library/preferencebundles",
        "/library/preferenceloader", "/var/lib/dpkg", "/library/dpkg",
        "/var/cache/apt", "/var/lib/apt", "/etc/apt",
        "/usr/libexec/cydia", "/usr/share"
    ]
    /// Dopamine / RootHide（v3.0.13 源码里导出的硬依赖）：引导链、隐藏根、注入框架、
    /// dpkg/apt 库、守护进程配置，删任何一项越狱都会起不来或 Sileo 打不开。
    private static let dopamineMarkers: [String] = [
        "/basebin",                 // 引导器本体：jbctl / systemhook / launchdhook / .fakelib / LaunchDaemons
        "/.jbroot-",                // RootHide 隐藏根（每轮越狱重新随机，只能按前缀认）
        "jbroot-",
        "/procursus",               // 无根方案的系统层
        "/var/jb",                  // 常规入口软链
        "systemhook.dylib",
        "launchdhook.dylib",
        "dyldhook",
        "libjailbreak.dylib",
        "/usr/bin/jbctl",
        "/usr/bin/opainject",
        "/usr/libexec/xpcproxy",
        "/library/launchdaemons",
        "/var/lib/cydia",
        "/var/lib/dpkg",
        "/var/cache/apt",
        "/var/lib/apt",
        "launch_log.txt",
        "/.installed_dopamine",
        "/var/suid_profile",
        "dopamine_tmp",
        ".safe_mode",
        "zp.unject"
    ]
    private static let coreLibs: [String] = [
        "libsubstrate", "substrate", "libellekit", "ellekit", "substitute",
        "libhooker", "hooker", "rocketbootstrap", "preferenceloader",
        "libjailbreak", "libroothide", "libkrw", "jailbreakd", "tweakloader"
    ]

    static func isCoreProtected(_ p: String) -> Bool {
        let low = p.lowercased()
        if low.isEmpty || low == "/" { return true }

        // 1) 系统区
        if Self.systemMarkers.contains(where: { low.contains($0) }) { return true }

        // 2) 越狱根（隐根 / 无根都按真实路径匹配，软链形态也认）
        if low == "/var/jb" || low.hasPrefix("/var/jb/") { return true }
        if let r = jbRoot {
            let rl = r.lowercased()
            if low == rl || low.hasPrefix(rl + "/") { return true }
        }

        // 3) 有根方案下的越狱目录，以及 apt / dpkg 骨架
        if Self.jbMarkers.contains(where: { low.contains($0) }) { return true }

        // 4) 注入框架 / 引导器核心库
        if Self.coreLibs.contains(where: { low.contains($0) }) { return true }

        // 4b) Dopamine / RootHide 引导链与隐藏根
        if Self.dopamineMarkers.contains(where: { low.contains($0) }) { return true }

        // 5) 本 App 自身与配置
        if low.contains("com.zaka.jibocleaner") || low.contains("/jibocleaner.app") { return true }
        if low.contains("/library/jibocleaner/") { return true }
        return false
    }

    /// 日志类（.log / .tmp / 垃圾 / 空文件）的放行域。
    /// 只按「目录」放行，命中核心保护（basebin、注入框架、系统二进制）依旧不许删。
    static func isLogLikeDeletable(_ p: String) -> Bool {
        let low = p.lowercased()
        // 系统日志与崩溃报告
        if low.hasPrefix("/private/var/log/") || low.hasPrefix("/var/log/") { return true }
        // 系统临时目录
        if low.hasPrefix("/private/var/tmp/") || low.hasPrefix("/tmp/") { return true }
        // 从日志/临时目录里挑出来的，都是这一类文件本身
        if Self.logDirs.contains(where: { low == $0 || low.hasPrefix($0 + "/") }) { return true }
        // 越狱根内：只放行 var/log、var/tmp 这两棵，其它（basebin / usr / Library）不动
        if let r = jbRoot {
            let rl = r.lowercased()
            if low.hasPrefix(rl + "/var/log/") || low.hasPrefix(rl + "/var/tmp/") { return true }
        }
        return false
    }

    /// 日志与临时文件出现最多的目录（整目录下都算可删）
    private static let logDirs: [String] = [
        "/private/var/mobile/library/logs",
        "/private/var/root/library/logs"
    ]

    // MARK: - 微信永久锁定
    /// 微信本体与其容器一律不参与清理，也不在结果里出现。
    /// 判定优先看 bundle id（容器 UUID 已由扫描侧反查），路径关键字只作兜底。
    /// 系统级缓存/日志根目录：整目录搬走会把全系统 App 的缓存骨架抽掉，
    /// 系统随后重建，等于白清还添乱。这些路径只展开、逐项判定。
    static let systemCacheRoots: Set<String> = [
        "/private/var/mobile/library/caches",
        "/private/var/root/library/caches",
        "/private/var/mobile/library/logs",
        "/private/var/root/library/logs"
    ]

    static let weChatOwners: [String] = [
        "com.tencent.xin",          // 微信
        "com.tencent.xinwechat",    // 部分重签名版本
        "com.tencent.xin.enterprise",
        "com.tencent.wechat"
    ]

    static func isWeChat(path: String, owner: String) -> Bool {
        let o = owner.lowercased().trimmingCharacters(in: .whitespaces)
        if !o.isEmpty, weChatOwners.contains(where: { o == $0 || o.hasPrefix($0 + ".") }) { return true }
        let p = path.lowercased()
        if weChatOwners.contains(where: { p.contains("/" + $0) }) || p.contains("com.tencent.xin") { return true }
        if p.hasSuffix("/wechat.app") || p.contains("/wechat.app/") { return true }
        if p.contains("/tencent/xin") || p.contains("/tencent.xin/") { return true }
        return false
    }

    static func isWeChat(_ item: ScanItem) -> Bool {
        let owner = item.owner.isEmpty ? item.displayName : item.owner
        return isWeChat(path: item.path, owner: owner)
    }

    // MARK: - 豆包永久锁定（和微信同级，排在微信下面）
    /// 豆包（Doubao）本体、容器、缓存、AppGroup 一律不扫、不显示、不可删。
    /// 用户明确要求写死，不走白名单文件，也不受面板增删影响。
    static let doubaoOwners: [String] = [
        "com.bot.doubao",           // 真机实测包名（主）
        "com.bot.doubao.hd",
        "com.larus.nova",           // 公开资料里的包名，兜底
        "com.larus.nova.hd",
        "com.bytedance.doubao",
        "com.larus.doubao"
    ]

    static func isDoubao(path: String, owner: String) -> Bool {
        let o = owner.lowercased().trimmingCharacters(in: .whitespaces)
        if !o.isEmpty {
            if doubaoOwners.contains(where: { o == $0 || o.hasPrefix($0 + ".") }) { return true }
            // 兜底：包名里带 doubao 的一律算豆包系（企业签名 / 改包名 / 以后换名都不会漏）
            if o.contains("doubao") { return true }
        }
        let p = path.lowercased()
        if doubaoOwners.contains(where: { p.contains("/" + $0) }) { return true }
        if p.contains("com.bot.doubao") || p.contains("com.larus.nova") { return true }
        // 路径片段里带 doubao 的目录 / plist（Preferences、Caches 下常见这种写法）
        if p.contains("/doubao.") || p.contains("/doubao/") || p.contains("doubao.app") { return true }
        if p.hasSuffix("/豆包.app") || p.contains("/豆包.app/") { return true }
        return false
    }

    /// 微信 + 豆包：两条写死的硬锁，任何类型、任何路径都先过这一关
    static func isHardLocked(path: String, owner: String) -> Bool {
        isWeChat(path: path, owner: owner) || isDoubao(path: path, owner: owner)
    }

    static func isHardLocked(_ item: ScanItem) -> Bool {
        let owner = item.owner.isEmpty ? item.displayName : item.owner
        return isHardLocked(path: item.path, owner: owner)
    }

    static func isDeletable(_ path: String, kind: ItemKind) -> Bool {
        let p = virtualJB(canonical(path)).lowercased()
        if p.isEmpty || p == "/" { return false }
        if p.contains("/../") || p.hasSuffix("/..") { return false }
        if p.contains("/./") || p.hasSuffix("/.") { return false }
        // 微信 / 豆包锁死：不管什么类型，路径命中就一律不可删
        if isHardLocked(path: path, owner: "") { return false }

        // 保护名单里的路径（含胶囊自动加入的常用目录）一律锁死，连智能勾选都不进
        if WhitelistStore.shared.contains(path) { return false }

        // 日志 / 临时 / 垃圾 / 空文件：先给一条专用放行通道，免得被下面的系统区、越狱根门禁误杀。
        // 覆盖系统日志（/private/var/log）、越狱里的 var/log 与 var/tmp（deb 安装与插件日志）、
        // App 容器与 AppGroup 内的 .log / .tmp / 空文件。
        if kind == .log || kind == .temp || kind == .junk || kind == .empty {
            if isLogLikeDeletable(p) { return true }
        }

        // 系统区 / 越狱根 / 注入框架：默认一律不可删，只有两个明确功能放行
        if isCoreProtected(p) {
            // 注入框架本体（ellekit / substrate / libhooker / 引导器）任何情况下都不放行，
            // 否则「插件残留」这一条会把框架自己的 dylib 当成残留列出来。
            if Self.coreLibs.contains(where: { p.contains($0) }) { return false }
            switch kind {
            case .zombie, .pluginResidue:
                // 插件残留是插件的卖点功能，且进回收站可撤销；但只认那三种后缀
                return p.hasSuffix(".plist") || p.hasSuffix(".dylib") || p.contains(".bundle")
            case .apt:
                return false
            default:
                return false
            }
        }

        // 日志与空文件：全盘放行（系统区、注入框架、保护名单已在上面挡掉）。
        // 0 字节文件删掉不丢任何内容，日志留着也没人看，这两类不该再被目录门禁锁住。
        if kind == .log || kind == .empty { return true }

        // 临时文件：凡在任意 tmp / Temporary 目录下的都放行，其余仍按可写区判定
        if kind == .temp {
            if p.contains("/tmp/") || p.hasSuffix("/tmp") || p.contains("/temporary/") { return true }
            if isUserWritable(p) { return true }
        }

        // 日志 / 临时 / 垃圾 / 空文件：只要在用户可写区内就允许删。
        // 上面已经过掉系统区与越狱根，这里的可写区判定本身又会再排一次核心保护，
        // 所以 AppGroup、容器内、/var/tmp 下的 .log、.tmp 不再被误锁。
        if kind == .log || kind == .temp || kind == .junk || kind == .empty {
            if isUserWritable(p) { return true }
        }

        switch kind {
        case .ipa, .deb:
            if packageDenySubstrings.contains(where: { p.contains($0) }) { return false }
            return true
        case .orphan:
            return isContainerRoot(p)
        case .zombie:
            return p.hasSuffix(".plist")
        case .pluginResidue:
            return p.hasSuffix(".plist") || p.hasSuffix(".dylib") || p.contains(".bundle")
        case .appResidue:
            // 只允许这三类位置，且必须在用户域内，绝不碰系统 / 越狱根
            guard p.hasPrefix("/private/var/mobile/library/") else { return false }
            return p.hasPrefix("/private/var/mobile/library/preferences/")
                || p.hasPrefix("/private/var/mobile/library/caches/")
                || p.hasPrefix("/private/var/mobile/library/saved application state/")
        case .similarPhoto:
            // 相册原图：只按扩展名白名单放开，路径必须在 DCIM 内
            guard p.hasPrefix("/private/var/mobile/media/dcim/") else { return false }
            let ext = (p as NSString).pathExtension
            return ["jpg", "jpeg", "png", "heic", "heif"].contains(ext)
        case .apt:
            // 用户要求：dpkg / apt 缓存整类锁死，只列不选
            return false
        default:
            break
        }

        if p.hasPrefix("/private/var/mobile/library/caches") { return true }
        if p.hasPrefix("/private/var/mobile/library/logs") { return true }
        if p == "/private/var/tmp" { return false }
        if p.hasPrefix("/private/var/tmp/") { return true }
        if writableDeleteRoots.contains(where: { p.hasPrefix($0 + "/") }) { return true }

        let containers = ["/private/var/mobile/containers/data/application/",
                          "/private/var/mobile/containers/shared/appgroup/"]
        if containers.contains(where: { p.hasPrefix($0) }) {
            if p.contains("/library/caches") || p.contains("/library/logs") { return true }
            if p.hasSuffix("/tmp") || p.contains("/tmp/") { return true }
            if p.contains("/file provider storage/") || p.contains("/documents/") { return true }
        }
        return false
    }

    /// 形如 .../Containers/Data/Application/<UUID>，且就是容器根
    private static func isContainerRoot(_ p: String) -> Bool {
        let prefix = "/private/var/mobile/containers/data/application/"
        guard p.hasPrefix(prefix) else { return false }
        let rest = String(p.dropFirst(prefix.count))
        return !rest.isEmpty && !rest.contains("/")
    }
}
