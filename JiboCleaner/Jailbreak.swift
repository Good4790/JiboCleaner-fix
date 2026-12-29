import Foundation

// MARK: - 越狱环境探测
//
// 这台机器是「隐根 RootHide + dpkg arm64e + ElleKit 1.2-3」：
//   * 没有 /var/jb 软链，越狱根是 /var/containers/Bundle/Application/.jbroot-XXXXXXXXXXXXXXXX
//   * 目录名每次重新越狱都会变，只能现场枚举
//   * 原版只认 /var/jb，于是在这台机器上「越狱根 = 无」「越狱方式 = 无越狱环境」
//     「插件目录 = 未找到」「dpkg 缓存 = 空」，连带全盘/极速扫描都少了整棵越狱树。
//
// 这里把三套方案统一成一份快照，供扫描器、保护名单、运行环境页共用。

enum JBScheme: String {
    case rootful
    case rootless
    case roothide
    case none

    var title: String {
        switch self {
        case .rootful:  return "有根 rootful"
        case .rootless: return "无根 rootless（Dopamine / palera1n）"
        case .roothide: return "隐根 RootHide（Bootstrap）"
        case .none:     return "未检测到越狱环境"
        }
    }

    /// dpkg 世界里这套方案的包架构名
    var dpkgArch: String {
        switch self {
        case .rootful:  return "iphoneos-arm"
        case .rootless: return "iphoneos-arm64"
        case .roothide: return "iphoneos-arm64e"
        case .none:     return "未知"
        }
    }
}

struct JBEnv {
    static let shared = JBEnv()

    let scheme: JBScheme
    /// 真实越狱根。rootless = /var/jb 解析后的 preboot 目录；roothide = .jbroot-XXXX；rootful / 无越狱 = nil
    let root: String?
    /// 插件注入目录（真实存在的那几处，已去重）
    let injectionDirs: [String]
    /// dpkg status 候选路径（按优先级）
    let dpkgStatusPaths: [String]
    /// apt 需要的目录骨架（只在这个方案真正该用的位置）
    let aptDirs: [String]

    private init() {
        let fm = FileManager.default

        // 1) RootHide：/var/containers/Bundle/Application/.jbroot-<16 位十六进制>
        //    目录枚举被隐根过滤挡掉时，退回“本 App 自己的安装路径”反推越狱根：
        //    RootHide 下 App 实际是从 <jbroot>/Applications/… 注册的，路径里必带 .jbroot-XXXX。
        let hidden = JBEnv.findRootHideRoot(fm) ?? JBEnv.rootFromBundlePath()

        // 2) rootless：/var/jb 是指向 preboot 的软链
        let link = "/var/jb"
        let resolved = URL(fileURLWithPath: link).resolvingSymlinksInPath().path
        let rootlessRoot: String? = (resolved.isEmpty || resolved == link) ? nil : resolved

        // 3) 有些 RootHide 机器仍保留 /var/jb 软链指向同一个 .jbroot 目录，
        //    这时以 .jbroot 为准；只有隐根目录才按 roothide 处理。
        var detected: JBScheme
        var detectedRoot: String?

        if let h = hidden {
            detected = .roothide
            detectedRoot = h
        } else if let r = rootlessRoot {
            detected = .rootless
            detectedRoot = r
        } else if fm.fileExists(atPath: "/usr/lib/TweakInject")
                    || fm.fileExists(atPath: "/Library/MobileSubstrate/DynamicLibraries") {
            detected = .rootful
            detectedRoot = nil
        } else {
            detected = .none
            detectedRoot = nil
        }

        self.scheme = detected
        self.root = detectedRoot

        // 注入目录：越狱根优先，其次 /var/jb 与有根路径；只留真实存在的
        var cands: [String] = []
        if let r = detectedRoot {
            cands.append(r + "/usr/lib/TweakInject")
            cands.append(r + "/Library/MobileSubstrate/DynamicLibraries")
        }
        cands.append("/var/jb/usr/lib/TweakInject")
        cands.append("/var/jb/Library/MobileSubstrate/DynamicLibraries")
        cands.append("/usr/lib/TweakInject")
        cands.append("/Library/MobileSubstrate/DynamicLibraries")
        self.injectionDirs = JBEnv.existingDirs(cands)

        // dpkg 数据库
        var dpkg: [String] = []
        if let r = detectedRoot { dpkg.append(r + "/var/lib/dpkg/status") }
        dpkg.append("/var/jb/var/lib/dpkg/status")
        dpkg.append("/var/lib/dpkg/status")
        var uniq: [String] = []
        for p in dpkg where !uniq.contains(p) { uniq.append(p) }
        self.dpkgStatusPaths = uniq

        // apt 骨架：隐根/无根都只能写进越狱根，绝不能往真实根 /var/lib/apt 上乱建目录
        switch detected {
        case .roothide, .rootless:
            if let r = detectedRoot {
                self.aptDirs = [r + "/var/lib/apt/lists", r + "/var/cache/apt/archives"]
            } else {
                self.aptDirs = []
            }
        case .rootful:
            self.aptDirs = ["/var/lib/apt/lists", "/var/cache/apt/archives"]
        case .none:
            self.aptDirs = []
        }
    }

    // MARK: RootHide 根目录定位
    /// 目录名形如 .jbroot-CFB53A009C72E54B，每次越狱随机；挑一个最像完整 bootstrap 的。
    static func findRootHideRoot(_ fm: FileManager = .default) -> String? {
        var bases = ["/var/containers/Bundle/Application",
                     "/private/var/containers/Bundle/Application"]
        var best: String?
        var bestScore = -1
        var seenBases = Set<String>()
        for base in bases {
            let key = ScanEngine.canonical(base).lowercased()
            guard seenBases.insert(key).inserted else { continue }
            guard let names = try? fm.contentsOfDirectory(atPath: base) else { continue }
            for n in names where n.hasPrefix(".jbroot-") {
                let p = base + "/" + n
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
                var score = 0
                if fm.fileExists(atPath: p + "/var/lib/dpkg/status") { score += 8 }
                if fm.fileExists(atPath: p + "/usr/lib/dpkg/status") { score += 6 }
                if fm.fileExists(atPath: p + "/Library") { score += 3 }
                if fm.fileExists(atPath: p + "/usr") { score += 2 }
                if fm.fileExists(atPath: p + "/Applications") { score += 2 }
                if fm.fileExists(atPath: p + "/usr/lib/TweakInject") { score += 3 }
                if score > bestScore {
                    bestScore = score
                    best = p
                }
            }
        }
        // 至少像个越狱根（有 usr 或 Library）才算，避免误认空的同名目录
        return bestScore >= 2 ? best : nil
    }

    /// 从本 App 的 bundle 路径反推隐根：<jbroot>/Applications/Xxx.app
    /// 只有路径里真的带 .jbroot-XXXX 才认，其他安装位置（有根/无根）自然返回 nil。
    static func rootFromBundlePath() -> String? {
        let fm = FileManager.default
        var comps = Bundle.main.bundlePath.split(separator: "/").map(String.init)
        guard !comps.isEmpty else { return nil }
        if comps.last?.hasSuffix(".app") == true { comps.removeLast() }
        // 允许 app 装在 <jbroot>/Applications 或 <jbroot>/var/…/Applications
        if comps.last == "Applications" { comps.removeLast() }
        guard let idx = comps.lastIndex(where: { $0.hasPrefix(".jbroot-") }) else { return nil }
        let root = "/" + comps[0...idx].joined(separator: "/")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else { return nil }
        return root
    }

    /// 保序、按真实路径去重、只留目录
    static func existingDirs(_ list: [String]) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        var seen = Set<String>()
        for d in list {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: d, isDirectory: &isDir), isDir.boolValue else { continue }
            let real = URL(fileURLWithPath: d).resolvingSymlinksInPath().path
            guard seen.insert(real).inserted else { continue }
            out.append(d)
        }
        return out
    }

    /// 展示用越狱根：rootless 显示 /var/jb（真实软链），roothide 显示真实随机目录
    var displayRoot: String {
        guard let r = root else { return scheme == .rootful ? "/（有根，无独立越狱根）" : "未检测到" }
        return r
    }

    /// 里面有 libellekit 的那些位置（诊断用）
    func ellekitLibraries() -> [String] {
        var out: [String] = []
        var cands: [String] = []
        if let r = root { cands.append(r + "/usr/lib/libellekit.dylib") }
        cands.append("/var/jb/usr/lib/libellekit.dylib")
        cands.append("/usr/lib/libellekit.dylib")
        cands.append("/usr/lib/libhooker.dylib")
        for p in cands where FileManager.default.fileExists(atPath: p) && !out.contains(p) {
            out.append(p)
        }
        return out
    }
}

// MARK: - dpkg 数据库读取
struct DpkgInfo {
    var statusPath: String = ""
    var packages: [String: String] = [:]
    var archCounts: [String: Int] = [:]

    var count: Int { packages.count }

    /// 出现次数最多的包架构，用来推断 dpkg 世界里的架构。
    /// Architecture: all 的脚本/资源包占绝对多数，统计时必须排除，否则永远显示 all。
    var dominantArch: String? {
        archCounts
            .filter { $0.key.lowercased() != "all" && !$0.key.isEmpty }
            .max { $0.value < $1.value }?.key
    }

    static func load(_ paths: [String], maxBytes: Int = 8 * 1024 * 1024) -> DpkgInfo {
        let fm = FileManager.default
        for p in paths {
            guard let attrs = try? fm.attributesOfItem(atPath: p),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size > 0, size < Int64(maxBytes) else { continue }
            guard let txt = try? String(contentsOfFile: p, encoding: .utf8) else { continue }

            var info = DpkgInfo()
            info.statusPath = p
            var name = "", ver = "", arch = ""
            func flush() {
                if !name.isEmpty {
                    info.packages[name] = ver
                    if !arch.isEmpty { info.archCounts[arch, default: 0] += 1 }
                }
                name = ""; ver = ""; arch = ""
            }
            for raw in txt.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(raw)
                if line.hasPrefix("Package: ") { name = String(line.dropFirst(9)) }
                else if line.hasPrefix("Version: ") { ver = String(line.dropFirst(9)) }
                else if line.hasPrefix("Architecture: ") { arch = String(line.dropFirst(14)) }
                else if line.trimmingCharacters(in: .whitespaces).isEmpty { flush() }
            }
            flush()
            if !info.packages.isEmpty { return info }
        }
        return DpkgInfo()
    }
}

// MARK: - 注入框架（ElleKit / Substrate）
struct InjectionInfo {
    var framework: String = "未检测到"
    var detail: String = ""

    static func load(_ dpkg: DpkgInfo, env: JBEnv) -> InjectionInfo {
        var info = InjectionInfo()

        let libs = env.ellekitLibraries()
        var parts: [String] = []

        if let v = dpkg.packages["ellekit"] {
            parts.append("ElleKit \(v)")
        } else if !libs.isEmpty {
            parts.append("ElleKit（未在 dpkg 登记版本）")
        }

        if dpkg.packages["mobilesubstrate"] != nil || dpkg.packages["preferenceloader"] != nil {
            parts.append("Cydia Substrate / PreferenceLoader")
        }
        if dpkg.packages["libhooker"] != nil {
            parts.append("libhooker")
        }

        info.framework = parts.isEmpty ? "未检测到" : parts.joined(separator: " + ")
        info.detail = libs.isEmpty ? "未找到 libellekit.dylib" : libs.joined(separator: "\n")
        return info
    }
}

// MARK: - 存储目录（配置 / 回收站 / 白名单 / 历史）
//
// 原版所有状态都写死在 /private/var/mobile/Library/JiboCleaner：
// 隐根机器上偶尔不可写（或被系统清理），写失败被 try? 吞掉，
// 表现就是「手动加的路径保存后自动丢失」。这里改成「能写就写老位置，
// 不能写就落到 App 自己的容器」，两条路都参与读取。
enum StorePaths {
    static let legacyBase = "/private/var/mobile/Library/JiboCleaner"

    /// App 容器内的备份位置，永远可写
    static var containerBase: String {
        let fm = FileManager.default
        if let d = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return d.path + "/JiboCleaner"
        }
        return NSTemporaryDirectory() + "JiboCleaner"
    }

    /// 主写入位置：老位置可写就用老位置（保留旧数据），否则用容器
    static let shared: String = {
        if isWritable(legacyBase) { return legacyBase }
        if isWritable(containerBase) { return containerBase }
        return legacyBase
    }()

    static func isWritable(_ dir: String) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: dir, isDirectory: &isDir) {
            do { try fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            catch { return false }
        } else if !isDir.boolValue {
            return false
        }
        let probe = dir + "/.write-probe"
        do {
            try Data([0x31]).write(to: URL(fileURLWithPath: probe), options: .atomic)
            try? fm.removeItem(atPath: probe)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - apt 目录骨架修复
struct AptRepairOutcome {
    var checked = 0
    /// 这次真正补建出来的目录
    var created: [String] = []
    /// 本来就在、而且本 App 有写权限，不需要动
    var existing: [String] = []
    /// 本来就在，但归 root / 越狱环境所有：只读，不算失败，也不去 chmod
    var readOnly: [String] = []
    var failed: [(String, String)] = []

    var ok: Bool { failed.isEmpty }

    var summary: String {
        if checked == 0 {
            return "没找到越狱根，定位不到软件源目录；先在系统上确认越狱是否还在运行"
        }
        if !ok {
            let first = failed.first.map { "\($0.0)：\($0.1)" } ?? "未知错误"
            return "修复未完成：检查 \(checked) 处，补建 \(created.count) 个，失败 \(failed.count) 处（\(first)）"
        }
        if created.isEmpty {
            if readOnly.isEmpty {
                return "软件源目录已完整：检查 \(checked) 处，无需改动"
            }
            return "软件源目录已完整：检查 \(checked) 处，其中 \(readOnly.count) 处归越狱环境所有（root 只读，没有改动）"
        }
        var s = "已检查 \(checked) 处，补建 \(created.count) 个目录"
        if !readOnly.isEmpty { s += "，\(readOnly.count) 处 root 只读未改动" }
        return s
    }
}

enum AptEnv {
    static var baseDirs: [String] { JBEnv.shared.aptDirs }

    /// 一个 apt 目录该不该存在：目录本身 + 它下面的 partial
    static func wantedDirs() -> [String] {
        var out: [String] = []
        for base in baseDirs {
            out.append(base)
            out.append(base + "/partial")
        }
        return out
    }

    /// 缺哪些目录（运行环境页展示用）
    static func missingDirs() -> [String] {
        let fm = FileManager.default
        return wantedDirs().filter { d in
            var isDir: ObjCBool = false
            return !(fm.fileExists(atPath: d, isDirectory: &isDir) && isDir.boolValue)
        }
    }

    /// 只做三件事：缺的补建；已有的不碰；明确的失败说清原因。
    /// 早前会去 chmod 每一处，但 apt 骨架属于越狱环境（root 所有），
    /// App 跑在 mobile 身份下改不动权限，报「权限改不动」纯属自找的假失败。
    @discardableResult
    static func ensure() -> AptRepairOutcome {
        let fm = FileManager.default
        var out = AptRepairOutcome()
        for d in wantedDirs() {
            out.checked += 1
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: d, isDirectory: &isDir) {
                if isDir.boolValue {
                    if fm.isWritableFile(atPath: d) {
                        out.existing.append(d)
                    } else {
                        out.readOnly.append(d)
                    }
                } else {
                    out.failed.append((d, "同名文件占位，不是目录"))
                }
                continue
            }
            do {
                try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
                out.created.append(d)
            } catch {
                out.failed.append((d, "建不了（越狱环境目录归 root，需要在终端用 root 补建）：\(error.localizedDescription)"))
            }
        }
        return out
    }
}
