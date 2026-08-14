import AppKit
import ServiceManagement

// MARK: - AppDelegate
//
// 状态栏菜单 + 设置窗口的 UI 协调层。所有实际动作都转发给 SingBoxStore。

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = SingBoxStore()
    private var statusItem: NSStatusItem!
    private var settingsWindowController: SettingsWindowController?
    private var refreshTimer: Timer?

    private let statusMenuItem = NSMenuItem(title: "状态：已停止", action: nil, keyEquivalent: "")
    private let startMenuItem = NSMenuItem(title: "启动 TUN 模式", action: #selector(startTunMode), keyEquivalent: "s")
    private let stopMenuItem = NSMenuItem(title: "停止", action: #selector(stop), keyEquivalent: "x")
    private let restartMenuItem = NSMenuItem(title: "重启 TUN 模式", action: #selector(restart), keyEquivalent: "r")
    private let autoStartTunMenuItem = NSMenuItem(title: "开机自动启动 TUN", action: #selector(toggleAutoStartTun), keyEquivalent: "t")
    private let loginItemMenuItem = NSMenuItem(title: "登录时打开 SingTray", action: #selector(toggleLoginItem), keyEquivalent: "")
    private let passwordlessMenuItem = NSMenuItem(title: "启用免密权限（需一次管理员授权）", action: #selector(togglePasswordless), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildMenu()
        Task { @MainActor in
            await store.refresh()
            refreshUI()
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.store.refresh()
                self.refreshUI()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
    }

    // MARK: - 菜单

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.toolTip = "SingTray"

        let menu = NSMenu()
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())

        for item in [startMenuItem, stopMenuItem, restartMenuItem] {
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let importConfigItem = NSMenuItem(title: "导入 JSON 配置...", action: #selector(importConfig), keyEquivalent: "j")
        importConfigItem.target = self
        menu.addItem(importConfigItem)

        let importKernelItem = NSMenuItem(title: "导入 sing-box 内核...", action: #selector(importKernel), keyEquivalent: "k")
        importKernelItem.target = self
        menu.addItem(importKernelItem)
        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "打开设置...", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let logItem = NSMenuItem(title: "查看日志", action: #selector(openLog), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        let webUIItem = NSMenuItem(title: "打开 WebUI", action: #selector(openWebUI), keyEquivalent: "w")
        webUIItem.target = self
        menu.addItem(webUIItem)
        menu.addItem(.separator())

        autoStartTunMenuItem.target = self
        menu.addItem(autoStartTunMenuItem)

        loginItemMenuItem.target = self
        menu.addItem(loginItemMenuItem)

        passwordlessMenuItem.target = self
        menu.addItem(passwordlessMenuItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func refreshUI() {
        let running = store.isRunning
        statusMenuItem.title = running
            ? (store.status.pid > 0 ? "状态：运行中（PID \(store.status.pid)）" : "状态：运行中")
            : "状态：已停止"
        startMenuItem.isHidden = running
        stopMenuItem.isHidden = !running
        restartMenuItem.isHidden = !running

        let symbolName = running
            ? "antenna.radiowaves.left.and.right"
            : "antenna.radiowaves.left.and.right.slash"
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SingTray")
        image?.isTemplate = true
        statusItem.button?.image = image

        autoStartTunMenuItem.state = store.isAutoStartTunEnabled ? .on : .off
        loginItemMenuItem.state = SMAppService.mainApp.status == .enabled ? .on : .off

        if store.passwordlessEnabled {
            passwordlessMenuItem.title = "撤销免密权限"
        } else {
            passwordlessMenuItem.title = "启用免密权限（需一次管理员授权）"
        }

        settingsWindowController?.refresh()
    }

    // MARK: - 动作

    @objc private func importConfig() {
        guard confirmWhenRunning(reason: "配置") else { return }
        let panel = NSOpenPanel()
        panel.title = "选择 sing-box JSON 配置"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.importConfig(from: url)
            refreshUI()
            showInfo("配置已导入。")
        } catch {
            showError(error)
        }
    }

    @objc private func importKernel() {
        guard confirmWhenRunning(reason: "内核") else { return }
        let panel = NSOpenPanel()
        panel.title = "选择 sing-box 内核文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.importKernel(from: url)
            refreshUI()
            showInfo("内核已导入。")
        } catch {
            showError(error)
        }
    }

    @objc private func startTunMode() {
        runTask(success: "TUN 模式已启动。") { try await self.store.start() }
    }

    @objc private func stop() {
        runTask(success: "已停止。") { try await self.store.stop() }
    }

    @objc private func restart() {
        runTask(success: "TUN 模式已重启。") { try await self.store.restart() }
    }

    @objc private func toggleAutoStartTun() {
        runTask(success: nil) {
            try await self.store.setAutoStart(!self.store.isAutoStartTunEnabled)
        }
        refreshUI()
    }

    @objc private func toggleLoginItem() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            do {
                try SMAppService.mainApp.register()
            } catch {
                showError(error)
            }
        }
        refreshUI()
    }

    @objc private func togglePasswordless() {
        if store.passwordlessEnabled {
            runTask(success: "已撤销免密权限。\n此后启动/停止将要求先重新启用免密权限。") {
                try await self.store.revokePasswordless()
            }
        } else {
            runTask(success: "已启用免密权限，之后启动/停止内核不再需要密码。") {
                try await self.store.ensureHelperAvailable()
            }
        }
    }

    @objc private func showSettings() {
        if settingsWindowController == nil {
            let controller = SettingsWindowController(store: store)
            controller.onImportConfig = { [weak self] in self?.importConfig() }
            controller.onImportKernel = { [weak self] in self?.importKernel() }
            controller.onStart = { [weak self] in self?.startTunMode() }
            controller.onStop = { [weak self] in self?.stop() }
            controller.onRestart = { [weak self] in self?.restart() }
            controller.onOpenLog = { [weak self] in self?.openLog() }
            controller.onOpenWebUI = { [weak self] in self?.openWebUI() }
            controller.onToggleAutoStart = { [weak self] in self?.toggleAutoStartTun() }
            controller.onToggleLoginItem = { [weak self] in self?.toggleLoginItem() }
            controller.onTogglePasswordless = { [weak self] in self?.togglePasswordless() }
            settingsWindowController = controller
        }
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshUI()
    }

    @objc private func openLog() { store.openLog() }

    @objc private func openWebUI() {
        NSWorkspace.shared.open(store.webUIURL())
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - 辅助

    /// 统一异步动作入口：执行成功刷新 UI 并提示。
    private func runTask(success: String?, _ body: @escaping () async throws -> Void) {
        Task { @MainActor in
            do {
                try await body()
                refreshUI()
                if let success {
                    showInfo(success)
                }
            } catch {
                refreshUI()
                showError(error)
            }
        }
    }

    /// 内核运行中导入配置/内核前确认。
    private func confirmWhenRunning(reason: String) -> Bool {
        guard store.isRunning else { return true }
        let alert = NSAlert()
        alert.messageText = "sing-box 正在运行"
        alert.informativeText = "运行中替换\(reason)不会立即生效，需要重启 TUN 模式。是否继续导入？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "继续导入")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showInfo(_ message: String) {
        showAlert(title: "SingTray", message: message, style: .informational)
    }

    private func showError(_ error: Error) {
        showAlert(title: "SingTray 错误", message: error.localizedDescription, style: .critical)
    }

    private func showAlert(title: String, message: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = style
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
