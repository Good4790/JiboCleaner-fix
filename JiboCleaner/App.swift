import SwiftUI
import UIKit

@main
struct JiboCleanerApp: App {
    /// CI 与运行时共用的构建标记，用于验证产物确实是「全盘扫描 + 后台续扫 + 深空青绿」这一版。
    /// 这两个都是普通字符串字面量，Release 下必然留在 __TEXT，可作为产物门禁依据。
    static let buildMarker = "JIBOCLEANER-1.7.0-FULLDISK-BACKGROUND"
    static let capMarker = "CAP:full-disk,background-resume,pause-resume,protected-paths,symlink-follow,orphan-container,zombie-tweak,apt-cache,dup-files,deep-ocean-ui,mem-guard,stream-dup,mascot-ambient,scan-mode,trash-undo,eta,home-button,scan-meta,mascot-busy,result-cache,export-report,auto-publish,plugin-residue,report-inapp,big-file,hash-cache,ellekit-dirs,app-residue,similar-photo,whitelist,clean-history,env-panel,trash-fix,restore-all,apt-skeleton,bundle-scan,filza-jump,vortex-icon,rename-qingdaofu,risk-precheck,trash-label,kind-ratio,incremental-scan,whats-new,ring-mascot,clean-particles,title-gap,idle-scroll,app-group-view,shared-split,tab-tap,per-app-picked,trash-index-guard,trash-rebuild,wechat-lock,cache-root-expand,single-sheet-route,trash-push-nav,trash-lazy-load,trash-overwrite,roothide-jbroot,ellekit-env,whitelist-mirror,filza-direct-jump,core-protect,roots-detail-page,apt-readonly-env,config-cache,fast-switch,doubao-lock,smart-pick,lazy-detail-fix,doubao-id-bot,whitelist-label,swipe-note,note-fallback,swipe-in-flow,inline-note,scroll-relief,note-above-keyboard,system-list-scroll,usage-index,uitable-list,dopamine-shield,locked-bottom,log-unlock,apt-hardlock,whitelist-shield"

    init() {
        Self.warmUp()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }

    /// 预热：打印关键目录可达性，排查沙盒与越狱根权限问题。
    static func warmUp() {
        NSLog("[JiboCleaner] build=%@", buildMarker)
        NSLog("[JiboCleaner] capabilities=%@", capMarker)
        let fm = FileManager.default
        let probes = [
            "/",
            "/var/jb",
            "/Applications",
            "/Library",
            "/var/mobile/Containers/Data/Application",
            "/var/mobile/Library/Caches",
            "/var/mobile/Media",
            "/var/minis/shared"
        ]
        for p in probes {
            var isDir: ObjCBool = false
            let ok = fm.fileExists(atPath: p, isDirectory: &isDir)
            NSLog("[JiboCleaner] probe %@ exists=%d dir=%d", p, ok ? 1 : 0, isDir.boolValue ? 1 : 0)
        }
        let env = JBEnv.shared
        NSLog("[JiboCleaner] scheme=%@ dpkgArch=%@", env.scheme.rawValue, env.scheme.dpkgArch)
        if let jb = env.root {
            NSLog("[JiboCleaner] jbRoot=%@", jb)
        } else {
            NSLog("[JiboCleaner] jbRoot=none")
        }
        let dpkg = DpkgInfo.load(env.dpkgStatusPaths)
        NSLog("[JiboCleaner] dpkg status=%@ pkgs=%d arch=%@", dpkg.statusPath,
              dpkg.count, dpkg.dominantArch ?? "-")
        let inj = InjectionInfo.load(dpkg, env: env)
        NSLog("[JiboCleaner] injection=%@ dirs=%d", inj.framework, env.injectionDirs.count)
        for d in env.injectionDirs { NSLog("[JiboCleaner] tweakDir=%@", d) }
        NSLog("[JiboCleaner] storeBase=%@", StorePaths.shared)
        let readable = (try? fm.contentsOfDirectory(atPath: "/var/mobile/Library/Caches")) != nil
        NSLog("[JiboCleaner] deepReadable(/var/mobile/Library/Caches)=%d", readable ? 1 : 0)
        let jbReadable = (try? fm.contentsOfDirectory(atPath: "/var/jb")) != nil
        NSLog("[JiboCleaner] deepReadable(/var/jb)=%d", jbReadable ? 1 : 0)
    }
}
