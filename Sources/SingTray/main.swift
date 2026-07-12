import AppKit
import Darwin
import Foundation
import ServiceManagement
import UniformTypeIdentifiers

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func appleScriptQuote(_ value: String) -> String {
    "\"" + value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

// MARK: - Store

@MainActor
private final class SingBoxStore {
    private let fileManager = FileManager.default

    let appSupportURL: URL
    let configURL: URL
    let kernelURL: URL
    let pidURL: URL
    let logURL: URL

    private var process: Process?

    /// 通过 pgrep 检查 sing-box 是否在运行（不依赖 PID 文件）
    private var pgrepPID: pid_t? {
        guard FileManager.default.isExecutableFile(atPath: kernelURL.path) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", kernelURL.lastPathComponent]  // 精确匹配可执行文件名
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // pgrep 可能返回多个 PID（不应发生），取第一个
            let pids = output.split(separator: "\n").compactMap { pid_t($0) }
            return pids.first
        } catch {
            return nil
        }
    }

    init() {
        let baseURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        appSupportURL = baseURL.appendingPathComponent("SingTray", isDirectory: true)
        configURL = appSupportURL.appendingPathComponent("config.json")
        kernelURL = appSupportURL.appendingPathComponent("sing-box")
        pidURL = appSupportURL.appendingPathComponent("sing-box.pid")
        logURL = appSupportURL.appendingPathComponent("sing-box.log")
        try? fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
    }

    var hasConfig: Bool { fileManager.fileExists(atPath: configURL.path) }
    var hasKernel: Bool { fileManager.isExecutableFile(atPath: kernelURL.path) }

    var runningPID: pid_t? {
        if let process, process.isRunning { return process.processIdentifier }

        // 主要检测：通过 pgrep 直接检查进程列表（最可靠，不依赖 PID 文件）
        if let pid = pgrepPID {
            // 同步更新 PID 文件，确保文件与实际状态一致
            if !fileManager.fileExists(atPath: pidURL.path) {
                try? "\(pid)".write(to: pidURL, atomically: true, encoding: .utf8)
            }
            return pid
        }

        // 辅助检测：通过 PID 文件检查（pgrep 可能在某些极端情况下失败）
        guard
            let text = try? String(contentsOf: pidURL, encoding: .utf8),
            let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            pid > 0
        else { return nil }
        if kill(pid, 0) == 0 || errno == EPERM { return pid }
        // 进程已不存在，清理过期的 PID 文件
        try? fileManager.removeItem(at: pidURL)
        return nil
    }

    var isRunning: Bool { runningPID != nil }

    func importConfig(from sourceURL: URL) throws {
        let data = try Data(contentsOf: sourceURL)
        _ = try JSONSerialization.jsonObject(with: data)
        try fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: configURL.path) { try fileManager.removeItem(at: configURL) }
        try data.write(to: configURL, options: .atomic)
    }

    func importKernel(from sourceURL: URL) throws {
        try fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: kernelURL.path) { try fileManager.removeItem(at: kernelURL) }
        try fileManager.copyItem(at: sourceURL, to: kernelURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kernelURL.path)
    }

    func startTunMode() throws {
        guard hasConfig else { throw AppError.missingConfig }
        guard hasKernel else { throw AppError.missingKernel }
        guard !isRunning else { throw AppError.alreadyRunning }
        if isAutoStartTunEnabled {
            try startViaLaunchd()
        } else {
            let command = "cd \(shellQuote(appSupportURL.path)); trap '' HUP; \(shellQuote(kernelURL.path)) run -c \(shellQuote(configURL.path)) >> \(shellQuote(logURL.path)) 2>&1 < /dev/null & pid=$!; echo $pid > \(shellQuote(pidURL.path)); sleep 0.3; kill -0 $pid"
            try runPrivilegedShell(command)
        }
    }

    func stop() throws {
        if let process, process.isRunning {
            process.terminate()
            process.waitUntilExit()
            self.process = nil
        }

        // 优先通过 LaunchDaemon 停止（无需密码）
        if isAutoStartTunEnabled {
            try? stopViaLaunchd()
        }

        // 通过 PID 文件终止进程（以 root 权限）
        if fileManager.fileExists(atPath: pidURL.path) {
            let command = "if [ -f \(shellQuote(pidURL.path)) ]; then kill $(cat \(shellQuote(pidURL.path))) 2>/dev/null || true; sleep 0.2; kill -0 $(cat \(shellQuote(pidURL.path)) 2>/dev/null) 2>/dev/null && kill -9 $(cat \(shellQuote(pidURL.path)) 2>/dev/null) 2>/dev/null || true; rm -f \(shellQuote(pidURL.path)); fi"
            try runPrivilegedShell(command)
        }

        // 兜底：如果 PID 文件丢失但进程仍在运行，通过 pgrep 找到并终止
        if let pid = pgrepPID {
            let command = "kill \(pid) 2>/dev/null || true; sleep 0.2; kill -0 \(pid) 2>/dev/null && kill -9 \(pid) 2>/dev/null || true"
            try? runPrivilegedShell(command)
        }

        // 确保 PID 文件被清理
        try? fileManager.removeItem(at: pidURL)
    }

    func openLog() {
        if !fileManager.fileExists(atPath: logURL.path) { fileManager.createFile(atPath: logURL.path, contents: nil) }
        NSWorkspace.shared.open(logURL)
    }

    private func runPrivilegedShell(_ command: String) throws {
        let script = "do shell script \(appleScriptQuote(command)) with administrator privileges"
        let osascript = Process()
        osascript.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osascript.arguments = ["-e", script]
        let errorPipe = Pipe()
        osascript.standardError = errorPipe
        try osascript.run()
        osascript.waitUntilExit()
        guard osascript.terminationStatus == 0 else {
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppError.privilegedCommandFailed(message?.isEmpty == false ? message! : "管理员命令执行失败。")
        }
    }

    // MARK: - LaunchDaemon

    private static let launchDaemonLabel = "com.singtray.sing-box"
    private static let launchDaemonPath = "/Library/LaunchDaemons/\(launchDaemonLabel).plist"

    var isAutoStartTunEnabled: Bool {
        FileManager.default.fileExists(atPath: Self.launchDaemonPath)
    }

    private func launchDaemonPlist() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(Self.launchDaemonLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(kernelURL.path)</string>
                <string>run</string>
                <string>-c</string>
                <string>\(configURL.path)</string>
            </array>
            <key>WorkingDirectory</key>
            <string>\(appSupportURL.path)</string>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <false/>
            <key>StandardOutPath</key>
            <string>\(logURL.path)</string>
            <key>StandardErrorPath</key>
            <string>\(logURL.path)</string>
        </dict>
        </plist>
        """
    }

    func installLaunchDaemon() throws {
        guard hasConfig else { throw AppError.missingConfig }
        guard hasKernel else { throw AppError.missingKernel }

        let plist = launchDaemonPlist()
        let escapedPlist = plist.replacingOccurrences(of: "'", with: "'\\''")
        let command = "echo '\(escapedPlist)' > \(shellQuote(Self.launchDaemonPath)) && launchctl load \(shellQuote(Self.launchDaemonPath))"
        try runPrivilegedShell(command)
    }

    func uninstallLaunchDaemon() {
        let command = "launchctl unload \(shellQuote(Self.launchDaemonPath)) 2>/dev/null; rm -f \(shellQuote(Self.launchDaemonPath))"
        try? runPrivilegedShell(command)
    }

    private func startViaLaunchd() throws {
        // launchctl start 对 LaunchDaemon 需要 root 权限，通过 osascript 提权
        try runPrivilegedShell("launchctl start \(shellQuote(Self.launchDaemonLabel))")
    }

    private func stopViaLaunchd() throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["stop", Self.launchDaemonLabel]
        try proc.run()
        proc.waitUntilExit()
    }
}

private enum AppError: LocalizedError {
    case missingConfig
    case missingKernel
    case alreadyRunning
    case privilegedCommandFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingConfig: return "请先导入 sing-box JSON 配置。"
        case .missingKernel: return "请先导入 sing-box 内核文件。"
        case .alreadyRunning: return "sing-box 已在运行。"
        case .privilegedCommandFailed(let message): return message
        }
    }
}

// MARK: - Settings Window

@MainActor
private final class SettingsWindowController: NSWindowController {
    private let store: SingBoxStore
    private let configValue = NSTextField(labelWithString: "")
    private let kernelValue = NSTextField(labelWithString: "")
    private let statusValue = NSTextField(labelWithString: "")

    var onImportConfig: (() -> Void)?
    var onImportKernel: (() -> Void)?
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onOpenLog: (() -> Void)?
    var onOpenWebUI: (() -> Void)?

    init(store: SingBoxStore) {
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "SingTray"
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildUI(in: window)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refresh() {
        configValue.stringValue = store.hasConfig ? store.configURL.path : "未导入"
        kernelValue.stringValue = store.hasKernel ? store.kernelURL.path : "未导入"
        if let pid = store.runningPID {
            statusValue.stringValue = "运行中，PID \(pid)"
        } else {
            statusValue.stringValue = "已停止"
        }
    }

    private func buildUI(in window: NSWindow) {
        let contentView = NSView()
        contentView.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = contentView

        let titleLabel = NSTextField(labelWithString: "SingTray")
        titleLabel.font = .systemFont(ofSize: 22, weight: .semibold)
        let subtitleLabel = NSTextField(labelWithString: "原生 macOS 状态栏 sing-box 管理器")
        subtitleLabel.textColor = .secondaryLabelColor

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        stack.addArrangedSubview(row(label: "配置", value: configValue, buttonTitle: "导入 JSON") { [weak self] in self?.onImportConfig?() })
        stack.addArrangedSubview(row(label: "内核", value: kernelValue, buttonTitle: "导入内核") { [weak self] in self?.onImportKernel?() })
        stack.addArrangedSubview(row(label: "状态", value: statusValue, buttonTitle: "查看日志") { [weak self] in self?.onOpenLog?() })

        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 10
        controls.alignment = .leading

        let startButton = NSButton(title: "启动 TUN", target: self, action: #selector(startTapped))
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = "\r"
        let stopButton = NSButton(title: "停止", target: self, action: #selector(stopTapped))
        stopButton.bezelStyle = .rounded
        let webUIButton = NSButton(title: "打开 WebUI", target: self, action: #selector(webUITapped))
        webUIButton.bezelStyle = .rounded

        controls.addArrangedSubview(startButton)
        controls.addArrangedSubview(stopButton)
        controls.addArrangedSubview(webUIButton)
        stack.addArrangedSubview(controls)

        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 22)
        ])
    }

    private func row(label: String, value: NSTextField, buttonTitle: String, action: @escaping () -> Void) -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        let labelView = NSTextField(labelWithString: label)
        labelView.font = .systemFont(ofSize: 13, weight: .medium)
        labelView.translatesAutoresizingMaskIntoConstraints = false
        value.lineBreakMode = .byTruncatingMiddle
        value.textColor = .secondaryLabelColor
        value.translatesAutoresizingMaskIntoConstraints = false
        let button = CallbackButton(title: buttonTitle, callback: action)
        button.bezelStyle = .rounded
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(labelView)
        view.addSubview(value)
        view.addSubview(button)
        NSLayoutConstraint.activate([
            view.heightAnchor.constraint(equalToConstant: 32),
            labelView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            labelView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            labelView.widthAnchor.constraint(equalToConstant: 44),
            button.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            button.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 96),
            value.leadingAnchor.constraint(equalTo: labelView.trailingAnchor, constant: 12),
            value.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -12),
            value.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        return view
    }

    @objc private func startTapped() { onStart?() }
    @objc private func stopTapped() { onStop?() }
    @objc private func webUITapped() { onOpenWebUI?() }
}

@MainActor
private final class CallbackButton: NSButton {
    private let callback: () -> Void
    init(title: String, callback: @escaping () -> Void) {
        self.callback = callback
        super.init(frame: .zero)
        self.title = title
        self.target = self
        self.action = #selector(runCallback)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func runCallback() { callback() }
}

// MARK: - App Delegate

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = SingBoxStore()
    private var statusItem: NSStatusItem!
    private var settingsWindowController: SettingsWindowController?
    private var refreshTimer: Timer?

    private let statusMenuItem = NSMenuItem(title: "状态：已停止", action: nil, keyEquivalent: "")
    private let startMenuItem = NSMenuItem(title: "启动 TUN 模式", action: #selector(startTunMode), keyEquivalent: "s")
    private let stopMenuItem = NSMenuItem(title: "停止", action: #selector(stop), keyEquivalent: "x")
    private let autoStartTunMenuItem = NSMenuItem(title: "开机自动启动 TUN", action: #selector(toggleAutoStartTun), keyEquivalent: "t")
    private let loginItemMenuItem = NSMenuItem(title: "登录时打开 SingTray", action: #selector(toggleLoginItem), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildMenu()
        refreshUI()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshUI() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { refreshTimer?.invalidate() }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        let menu = NSMenu()
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())

        startMenuItem.target = self
        stopMenuItem.target = self
        menu.addItem(startMenuItem)
        menu.addItem(stopMenuItem)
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
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func refreshUI() {
        let running = store.isRunning
        statusMenuItem.title = running ? "状态：运行中" : "状态：已停止"
        startMenuItem.isHidden = running
        stopMenuItem.isHidden = !running
        let symbolName = running ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SingTray")
        image?.isTemplate = true
        statusItem.button?.image = image
        autoStartTunMenuItem.state = store.isAutoStartTunEnabled ? .on : .off
        loginItemMenuItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        settingsWindowController?.refresh()
    }

    @objc private func importConfig() {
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
        } catch { showError(error) }
    }

    @objc private func importKernel() {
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
        } catch { showError(error) }
    }

    @objc private func startTunMode() {
        do {
            try store.startTunMode()
            refreshUI()
            showInfo("TUN 模式已启动。")
        } catch {
            showError(error)
            refreshUI()
        }
    }

    @objc private func stop() {
        do {
            try store.stop()
            refreshUI()
            showInfo("已停止。")
        } catch {
            showError(error)
            refreshUI()
        }
    }

    @objc private func showSettings() {
        if settingsWindowController == nil {
            let controller = SettingsWindowController(store: store)
            controller.onImportConfig = { [weak self] in self?.importConfig() }
            controller.onImportKernel = { [weak self] in self?.importKernel() }
            controller.onStart = { [weak self] in self?.startTunMode() }
            controller.onStop = { [weak self] in self?.stop() }
            controller.onOpenLog = { [weak self] in self?.openLog() }
            controller.onOpenWebUI = { [weak self] in self?.openWebUI() }
            settingsWindowController = controller
        }
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshUI()
    }

    @objc private func openLog() { store.openLog() }

    @objc private func openWebUI() {
        guard let url = URL(string: "http://127.0.0.1:9090") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleAutoStartTun() {
        if store.isAutoStartTunEnabled {
            store.uninstallLaunchDaemon()
            showInfo("已关闭开机自动启动 TUN。")
        } else {
            do {
                try store.installLaunchDaemon()
                showInfo("已开启开机自动启动 TUN。\n下次开机将自动以 root 权限启动 sing-box。")
            } catch {
                showError(error)
            }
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

    @objc private func quit() { NSApp.terminate(nil) }

    private func showInfo(_ message: String) { showAlert(title: "SingTray", message: message, style: .informational) }
    private func showError(_ error: Error) { showAlert(title: "SingTray 错误", message: error.localizedDescription, style: .critical) }
    private func showAlert(title: String, message: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = style
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

// MARK: - Main

private let app = NSApplication.shared
private let delegate = AppDelegate()
app.delegate = delegate
app.run()
