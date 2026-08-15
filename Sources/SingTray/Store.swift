import AppKit
import Foundation

// MARK: - 应用错误

enum AppError: LocalizedError {
    case missingConfig
    case missingKernel
    case privilegedCommandFailed(String)
    case helperNotInstalled

    var errorDescription: String? {
        switch self {
        case .missingConfig: return "请先导入 sing-box JSON 配置。"
        case .missingKernel: return "请先导入 sing-box 内核文件。"
        case .privilegedCommandFailed(let message): return message
        case .helperNotInstalled: return "免密权限助手未安装或未运行，请先启用免密权限。"
        }
    }
}

// MARK: - SingBoxStore
//
// 应用状态中心：导入配置/内核、启停 sing-box（全部经 root 助手免密执行）、
// 开机自启开关、日志与 WebUI。UI 层只调用这里，不直接接触 socket/授权细节。

@MainActor
final class SingBoxStore {
    private let fileManager = FileManager.default

    let appSupportURL: URL
    let configURL: URL
    let kernelURL: URL
    let logURL: URL
    let pidURL: URL

    let client = HelperClient()
    private let installer: PrivilegeInstaller

    /// 最近一次从助手拉取的状态。
    private(set) var status = HelperStatus()
    /// 助手 socket 是否可达。
    private(set) var helperReachable = false

    init() {
        let baseURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        appSupportURL = baseURL.appendingPathComponent("SingTray", isDirectory: true)
        configURL = appSupportURL.appendingPathComponent("config.json")
        kernelURL = appSupportURL.appendingPathComponent("sing-box")
        logURL = appSupportURL.appendingPathComponent("sing-box.log")
        pidURL = appSupportURL.appendingPathComponent("sing-box.pid")
        installer = PrivilegeInstaller(appSupportURL: appSupportURL)
        try? fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
    }

    // MARK: - 状态

    var hasConfig: Bool { fileManager.fileExists(atPath: configURL.path) }
    var hasKernel: Bool { fileManager.isExecutableFile(atPath: kernelURL.path) }

    var isRunning: Bool { status.running || pgrepPID != nil }

    /// 免密权限是否已启用（助手已安装且可达）。
    var passwordlessEnabled: Bool { installer.isInstalled && helperReachable }

    /// 助手是否已安装（文件层面，不含可达性）。
    var helperInstalled: Bool { installer.isInstalled }

    var isAutoStartTunEnabled: Bool { status.autostart }

    /// 展示用 PID：优先助手报告，助手不可达时回退 pgrep。
    var displayPID: pid_t? {
        if status.pid > 0 { return status.pid }
        return pgrepPID
    }

    /// 随应用分发的助手可执行文件：优先 app bundle，开发时回退到同级构建产物。
    var helperBinaryURL: URL? {
        if Bundle.main.bundleURL.pathExtension == "app" {
            let url = Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers/SingTrayHelper")
            if fileManager.isExecutableFile(atPath: url.path) { return url }
        }
        if let exec = Bundle.main.executableURL {
            let url = exec.deletingLastPathComponent().appendingPathComponent("SingTrayHelper")
            if fileManager.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    // MARK: - 状态刷新

    /// 从助手拉取最新状态；助手不可达时回退 pgrep（例如助手被手动删除）。
    func refresh() async {
        if let data = try? await client.request("status", timeout: 3) {
            status = HelperStatus.parse(data)
            helperReachable = true
        } else {
            helperReachable = false
            status.running = pgrepPID != nil
            status.pid = pgrepPID ?? 0
        }
    }

    // MARK: - 启停（免密）

    func start() async throws {
        guard hasConfig else { throw AppError.missingConfig }
        guard hasKernel else { throw AppError.missingKernel }
        try await ensureHelperAvailable()
        _ = try await client.request("start", timeout: 120)
        await refresh()
    }

    func stop() async throws {
        guard isRunning else { return }
        try await ensureHelperAvailable()
        _ = try await client.request("stop", timeout: 120)
        await refresh()
    }

    func restart() async throws {
        guard hasConfig else { throw AppError.missingConfig }
        guard hasKernel else { throw AppError.missingKernel }
        try await ensureHelperAvailable()
        _ = try await client.request("restart", timeout: 120)
        await refresh()
    }

    func setAutoStart(_ on: Bool) async throws {
        try await ensureHelperAvailable()
        _ = try await client.request("set-autostart", args: ["on": on], timeout: 30)
        await refresh()
    }

    // MARK: - 免密权限安装 / 撤销

    /// 助手不可达时先安装（或修复重装），安装会弹一次管理员授权框。
    func ensureHelperAvailable() async throws {
        if helperReachable { return }
        guard let binary = helperBinaryURL else {
            throw AppError.privilegedCommandFailed("找不到随应用分发的权限助手（SingTrayHelper）。")
        }
        try await installer.install(helperBinaryURL: binary, config: currentHelperConfig())
        // 等待 launchd 拉起助手并开始响应。
        for _ in 0..<20 {
            if let _ = try? await client.request("ping", timeout: 2) {
                helperReachable = true
                await refresh()
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        throw AppError.privilegedCommandFailed("免密权限助手已安装但未响应，请重试或检查系统设置。")
    }

    /// 撤销免密权限：卸载助手 LaunchDaemon（同时停掉 sing-box 与开机自启）。
    func revokePasswordless() async throws {
        try await installer.revoke()
        helperReachable = false
        status = HelperStatus()
        await refresh()
    }

    private func currentHelperConfig() -> HelperConfigFile {
        HelperConfigFile(
            appDir: appSupportURL.path,
            kernelPath: kernelURL.path,
            configPath: configURL.path,
            logPath: logURL.path,
            pidPath: pidURL.path,
            autoStart: false
        )
    }

    // MARK: - 导入

    func importConfig(from sourceURL: URL) throws {
        let data = try Data(contentsOf: sourceURL)
        _ = try JSONSerialization.jsonObject(with: data)
        try fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: configURL.path) {
            try fileManager.removeItem(at: configURL)
        }
        try data.write(to: configURL, options: .atomic)
    }

    func importKernel(from sourceURL: URL) throws {
        try fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: kernelURL.path) {
            try fileManager.removeItem(at: kernelURL)
        }
        try fileManager.copyItem(at: sourceURL, to: kernelURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kernelURL.path)
    }

    // MARK: - 日志

    func openLog() {
        if !fileManager.fileExists(atPath: logURL.path) {
            fileManager.createFile(atPath: logURL.path, contents: nil)
        }
        NSWorkspace.shared.open(logURL)
    }

    /// 读取日志尾部（设置窗口预览用）。
    func logTail(maxBytes: Int = 64 * 1024) -> String {
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return "" }
        defer { try? handle.close() }
        do {
            let end = try handle.seekToEnd()
            // 注意：end 可能小于 maxBytes（小文件/空文件），减法会 UInt64 下溢崩溃。
            let start = end > UInt64(maxBytes) ? end - UInt64(maxBytes) : 0
            try handle.seek(toOffset: start)
            guard let data = try handle.read(upToCount: maxBytes) else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    // MARK: - WebUI

    /// 从配置解析 WebUI 端口（clash_api.external_controller），host 固定为 127.0.0.1，默认 9090。
    func webUIURL() -> URL {
        let defaultURL = URL(string: "http://127.0.0.1:9090")!

        guard
            let data = try? Data(contentsOf: configURL),
            let obj = try? JSONSerialization.jsonObject(with: data),
            let root = obj as? [String: Any],
            let experimental = root["experimental"] as? [String: Any],
            let clash = experimental["clash_api"] as? [String: Any],
            let controller = clash["external_controller"] as? String,
            !controller.isEmpty
        else {
            return defaultURL
        }

        let candidate = controller.trimmingCharacters(in: .whitespacesAndNewlines)
        let port: Int

        if let url = URL(string: candidate), let parsedPort = url.port {
            port = parsedPort
        } else if let colonIndex = candidate.lastIndex(of: ":") {
            let tail = String(candidate[candidate.index(after: colonIndex)...])
            port = Int(tail) ?? 9090
        } else {
            port = Int(candidate) ?? 9090
        }

        return URL(string: "http://127.0.0.1:\(port)") ?? defaultURL
    }

    // MARK: - pgrep 兜底

    /// 通过 pgrep 直接检查 sing-box 进程（助手不可达时的显示兜底）。
    private var pgrepPID: pid_t? {
        guard fileManager.isExecutableFile(atPath: kernelURL.path) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", kernelURL.lastPathComponent]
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
            return output.split(separator: "\n").compactMap { pid_t($0) }.first
        } catch {
            return nil
        }
    }
}
