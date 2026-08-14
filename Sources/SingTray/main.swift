import AppKit

// MARK: - SingTray 入口
//
// 原生 macOS 状态栏 sing-box 管理器。
// 实现分布：
//   - Store.swift               应用状态与业务逻辑（启停全部经 root 助手免密执行）
//   - HelperClient.swift        与 SingTrayHelper 守护进程的 socket 客户端
//   - PrivilegeInstaller.swift  一次性管理员授权安装/卸载免密助手
//   - AppDelegate.swift         状态栏菜单
//   - SettingsWindowController  设置窗口（含实时日志预览）
//   - ../SingTrayHelper         以 root 常驻的 sing-box 生命周期守护进程

let app = NSApplication.shared
// main.swift 顶层代码运行在主线程，这里显式告知编译器以便调用 @MainActor 初始化。
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
