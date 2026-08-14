import AppKit
import ServiceManagement

// MARK: - SettingsWindowController
//
// 设置窗口：配置/内核/状态、启停按钮、免密权限、开机自启、登录项，
// 以及实时日志预览（尾部 64KB，随状态刷新）。

@MainActor
final class SettingsWindowController: NSWindowController {
    private let store: SingBoxStore
    private let configValue = NSTextField(labelWithString: "")
    private let kernelValue = NSTextField(labelWithString: "")
    private let statusValue = NSTextField(labelWithString: "")
    private let passwordlessValue = NSTextField(labelWithString: "")
    private let passwordlessButton = NSButton(title: "启用免密权限", target: nil, action: nil)
    private let autoStartCheckbox = NSButton(checkboxWithTitle: "开机自动启动 TUN", target: nil, action: nil)
    private let loginItemCheckbox = NSButton(checkboxWithTitle: "登录时打开 SingTray", target: nil, action: nil)
    private let logTextView = NSTextView()

    var onImportConfig: (() -> Void)?
    var onImportKernel: (() -> Void)?
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onRestart: (() -> Void)?
    var onOpenLog: (() -> Void)?
    var onOpenWebUI: (() -> Void)?
    var onToggleAutoStart: (() -> Void)?
    var onToggleLoginItem: (() -> Void)?
    var onTogglePasswordless: (() -> Void)?

    init(store: SingBoxStore) {
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 560),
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

    // MARK: - 刷新

    func refresh() {
        configValue.stringValue = store.hasConfig ? store.configURL.path : "未导入"
        kernelValue.stringValue = store.hasKernel ? store.kernelURL.path : "未导入"
        if let pid = store.displayPID, pid > 0 {
            statusValue.stringValue = "运行中，PID \(pid)"
        } else {
            statusValue.stringValue = "已停止"
        }
        passwordlessValue.stringValue = store.passwordlessEnabled ? "已启用（启动/停止无需密码）" : "未启用"
        passwordlessButton.title = store.passwordlessEnabled ? "撤销免密权限" : "启用免密权限"
        autoStartCheckbox.state = store.isAutoStartTunEnabled ? .on : .off
        loginItemCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off

        let tail = store.logTail()
        if logTextView.string != tail {
            logTextView.string = tail
            logTextView.scrollToEndOfDocument(nil)
        }
    }

    // MARK: - UI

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
        stack.spacing = 10
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        stack.addArrangedSubview(row(label: "配置", value: configValue, buttonTitle: "导入 JSON") { [weak self] in self?.onImportConfig?() })
        stack.addArrangedSubview(row(label: "内核", value: kernelValue, buttonTitle: "导入内核") { [weak self] in self?.onImportKernel?() })
        stack.addArrangedSubview(row(label: "状态", value: statusValue, buttonTitle: "查看日志") { [weak self] in self?.onOpenLog?() })

        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 10
        controls.alignment = .centerY

        let startButton = NSButton(title: "启动 TUN", target: self, action: #selector(startTapped))
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = "\r"
        let stopButton = NSButton(title: "停止", target: self, action: #selector(stopTapped))
        stopButton.bezelStyle = .rounded
        let restartButton = NSButton(title: "重启", target: self, action: #selector(restartTapped))
        restartButton.bezelStyle = .rounded
        let webUIButton = NSButton(title: "打开 WebUI", target: self, action: #selector(webUITapped))
        webUIButton.bezelStyle = .rounded

        controls.addArrangedSubview(startButton)
        controls.addArrangedSubview(stopButton)
        controls.addArrangedSubview(restartButton)
        controls.addArrangedSubview(webUIButton)
        stack.addArrangedSubview(controls)

        let options = NSStackView()
        options.orientation = .vertical
        options.spacing = 4
        options.alignment = .leading

        passwordlessButton.target = self
        passwordlessButton.action = #selector(passwordlessTapped)
        passwordlessButton.bezelStyle = .rounded
        let passwordlessRow = NSStackView()
        passwordlessRow.orientation = .horizontal
        passwordlessRow.spacing = 10
        passwordlessRow.alignment = .centerY
        passwordlessRow.addArrangedSubview(passwordlessValue)
        passwordlessRow.addArrangedSubview(passwordlessButton)
        options.addArrangedSubview(passwordlessRow)

        autoStartCheckbox.target = self
        autoStartCheckbox.action = #selector(autoStartTapped)
        options.addArrangedSubview(autoStartCheckbox)

        loginItemCheckbox.target = self
        loginItemCheckbox.action = #selector(loginItemTapped)
        options.addArrangedSubview(loginItemCheckbox)
        stack.addArrangedSubview(options)

        let logLabel = NSTextField(labelWithString: "运行日志（最近 64KB）")
        logLabel.font = .systemFont(ofSize: 12, weight: .medium)
        stack.addArrangedSubview(logLabel)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        logTextView.isEditable = false
        logTextView.isSelectable = true
        logTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logTextView.textContainerInset = NSSize(width: 4, height: 4)
        logTextView.autoresizingMask = [.width]
        logTextView.isVerticallyResizable = true
        logTextView.isHorizontallyResizable = false
        logTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        logTextView.textContainer?.widthTracksTextView = true
        scroll.documentView = logTextView
        stack.addArrangedSubview(scroll)

        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -20),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120)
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
            view.heightAnchor.constraint(equalToConstant: 28),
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
    @objc private func restartTapped() { onRestart?() }
    @objc private func webUITapped() { onOpenWebUI?() }
    @objc private func passwordlessTapped() { onTogglePasswordless?() }
    @objc private func autoStartTapped() { onToggleAutoStart?() }
    @objc private func loginItemTapped() { onToggleLoginItem?() }
}

// MARK: - CallbackButton

@MainActor
final class CallbackButton: NSButton {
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
