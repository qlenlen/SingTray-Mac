import CSecurityHelper
import Foundation

// MARK: - 权限路径常量

enum PrivilegePaths {
    static let helperDir = "/Library/PrivilegedHelperTools/com.singtray"
    static let helperBinary = "\(helperDir)/singtray-helper"
    static let helperConfig = "\(helperDir)/helper-config.plist"
    static let helperDaemonPlist = "/Library/LaunchDaemons/com.singtray.helper.plist"
    static let helperLabel = "com.singtray.helper"

    // 旧版（sudoers 白名单 + root 属主 shell 脚本 + 独立 sing-box LaunchDaemon）遗留物。
    static let legacySudoers = "/etc/sudoers.d/zz-singtray"
    static let legacySingBoxPlist = "/Library/LaunchDaemons/com.singtray.sing-box.plist"
    static let legacySingBoxLabel = "com.singtray.sing-box"
}

/// 与 SingTrayHelper 的 HelperConfig 相同的键（写入 helper-config.plist）。
struct HelperConfigFile: Codable {
    var appDir: String
    var kernelPath: String
    var configPath: String
    var logPath: String
    var pidPath: String
    var autoStart: Bool
}

enum PrivilegeError: Error, LocalizedError {
    case helperBinaryMissing
    case authorizationFailed(String)
    case installNotVerified

    var errorDescription: String? {
        switch self {
        case .helperBinaryMissing: return "应用包内缺少权限助手程序（SingTrayHelper）。"
        case .authorizationFailed(let message): return message
        case .installNotVerified: return "免密权限安装后未能通过校验，请重试或检查系统设置。"
        }
    }
}

// MARK: - PrivilegeInstaller
//
// 一次性（需管理员密码）安装 / 卸载 root 权限助手：
//   1. 把随应用分发的 SingTrayHelper 二进制安装到 /Library/PrivilegedHelperTools/com.singtray/
//   2. 生成 root 属主的 helper-config.plist（内核/配置路径等，客户端不可改）
//   3. 以 LaunchDaemon（com.singtray.helper，KeepAlive）注册并由 launchd 常驻托管
//
// 安装之后，所有启停都通过 Unix socket 与助手通信，不再需要任何密码。
// 授权执行使用 AuthorizationExecuteWithPrivileges（CSecurityHelper），
// 失败时回退到 osascript do shell script ... with administrator privileges。

final class PrivilegeInstaller {
    private let fileManager = FileManager.default
    private let stagingDir: URL

    /// 授权引用（进程内缓存；仅一次性安装/卸载时使用）。
    private var authRef: AuthorizationRef?

    init(appSupportURL: URL) {
        self.stagingDir = appSupportURL.appendingPathComponent(".staging", isDirectory: true)
    }

    deinit {
        if let auth = authRef {
            singtray_auth_free(auth)
        }
    }

    // MARK: - 状态

    /// 助手二进制与 LaunchDaemon 注册文件是否都在位（无授权即可检测）。
    var isInstalled: Bool {
        fileManager.fileExists(atPath: PrivilegePaths.helperBinary)
            && fileManager.fileExists(atPath: PrivilegePaths.helperDaemonPlist)
    }

    /// 是否存在旧版（sudoers 白名单 / 独立 sing-box LaunchDaemon）遗留。
    var hasLegacyArtifacts: Bool {
        fileManager.fileExists(atPath: PrivilegePaths.legacySudoers)
            || fileManager.fileExists(atPath: PrivilegePaths.legacySingBoxPlist)
            || fileManager.fileExists(atPath: PrivilegePaths.helperBinary)
    }

    // MARK: - 安装

    /// 安装（或修复重装）免密助手。helperBinaryURL 为随应用分发的助手可执行文件。
    func install(
        helperBinaryURL: URL,
        config: HelperConfigFile
    ) async throws {
        guard fileManager.isExecutableFile(atPath: helperBinaryURL.path) else {
            throw PrivilegeError.helperBinaryMissing
        }

        // 保留旧设置：此前已开过"开机自动启动 TUN"就延续。
        var cfg = config
        cfg.autoStart = existingAutoStartValue(default: cfg.autoStart)

        // 1. 暂存文件（用户属主目录，仅供一次性授权命令拷贝到 root 属主位置）。
        try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagedBinary = stagingDir.appendingPathComponent("SingTrayHelper")
        let stagedConfig = stagingDir.appendingPathComponent("helper-config.plist")
        let stagedPlist = stagingDir.appendingPathComponent("com.singtray.helper.plist")
        defer {
            try? fileManager.removeItem(at: stagingDir)
        }

        if fileManager.fileExists(atPath: stagedBinary.path) {
            try? fileManager.removeItem(at: stagedBinary)
        }
        try fileManager.copyItem(at: helperBinaryURL, to: stagedBinary)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagedBinary.path)

        let configData = try PropertyListEncoder().encode(cfg)
        try configData.write(to: stagedConfig, options: .atomic)
        try launchDaemonPlist().write(to: stagedPlist, atomically: true, encoding: .utf8)

        // 2. 一次性授权执行安装 + 旧版遗留清理。
        let command = installCommand(
            stagedBinary: stagedBinary.path,
            stagedConfig: stagedConfig.path,
            stagedPlist: stagedPlist.path
        )
        _ = try await runPrivilegedShell(command)

        // 3. 事后校验（AEWP 返回码不代表 shell 命令本身成败）。
        guard isInstalled else {
            throw PrivilegeError.installNotVerified
        }
    }

    /// 卸载免密助手（同时停掉 sing-box 与开机自启），恢复为无权限状态。
    func revoke() async throws {
        let command = [
            "/bin/launchctl bootout system/\(PrivilegePaths.helperLabel) 2>/dev/null || true;",
            "/bin/rm -rf \(singleQuote(PrivilegePaths.helperDir));",
            "/bin/rm -f \(singleQuote(PrivilegePaths.helperDaemonPlist)) \(singleQuote(PrivilegePaths.legacySudoers)) \(singleQuote(PrivilegePaths.legacySingBoxPlist));",
            "echo revoked"
        ].joined(separator: " ")
        let output = try await runPrivilegedShell(command)
        guard output.contains("revoked") else {
            throw PrivilegeError.authorizationFailed("撤销免密权限失败。")
        }
    }

    // MARK: - 生成内容

    private func existingAutoStartValue(default value: Bool) -> Bool {
        // 新助手配置里已有记录 → 沿用。
        if let data = try? Data(contentsOf: URL(fileURLWithPath: PrivilegePaths.helperConfig)),
           let cfg = try? PropertyListDecoder().decode(HelperConfigFile.self, from: data) {
            return cfg.autoStart
        }
        // 旧版装了"开机自动启动 TUN"的独立 LaunchDaemon → 迁移该意愿。
        if fileManager.fileExists(atPath: PrivilegePaths.legacySingBoxPlist) {
            return true
        }
        return value
    }

    private func launchDaemonPlist() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(PrivilegePaths.helperLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(PrivilegePaths.helperBinary)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>StandardErrorPath</key>
            <string>/Library/Logs/com.singtray.helper.log</string>
        </dict>
        </plist>
        """
    }

    private func installCommand(stagedBinary: String, stagedConfig: String, stagedPlist: String) -> String {
        let q = singleQuote
        return [
            "umask 022 && {",
            "/bin/mkdir -p \(q(PrivilegePaths.helperDir)) &&",
            "/usr/sbin/chown root:wheel \(q(PrivilegePaths.helperDir)) &&",
            "/bin/chmod 0755 \(q(PrivilegePaths.helperDir)) &&",
            "/usr/bin/install -o root -g wheel -m 0755 \(q(stagedBinary)) \(q(PrivilegePaths.helperBinary)) &&",
            "/usr/bin/install -o root -g wheel -m 0644 \(q(stagedConfig)) \(q(PrivilegePaths.helperConfig)) &&",
            "/usr/bin/install -o root -g wheel -m 0644 \(q(stagedPlist)) \(q(PrivilegePaths.helperDaemonPlist)) &&",
            "/bin/rm -f \(q(PrivilegePaths.legacySudoers)) &&",
            "if [ -f \(q(PrivilegePaths.legacySingBoxPlist)) ]; then",
            "  /bin/launchctl bootout system/\(PrivilegePaths.legacySingBoxLabel) 2>/dev/null || true;",
            "  /bin/rm -f \(q(PrivilegePaths.legacySingBoxPlist));",
            "fi;",
            "/bin/launchctl bootout system/\(PrivilegePaths.helperLabel) 2>/dev/null || true;",
            "/bin/launchctl bootstrap system \(q(PrivilegePaths.helperDaemonPlist)) &&",
            "/bin/launchctl enable system/\(PrivilegePaths.helperLabel) &&",
            "/bin/launchctl kickstart -k system/\(PrivilegePaths.helperLabel);",
            "} 2>&1;",
            "echo SingTray-helper-installed"
        ].joined(separator: " ")
    }

    // MARK: - 授权执行

    /// 以 root 执行 shell 命令：优先 AEWP（缓存授权引用），失败回退 osascript。
    private func runPrivilegedShell(_ command: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    let output = try self.authorizedShell(command)
                    continuation.resume(returning: output)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func authorizedShell(_ command: String) throws -> String {
        do {
            return try authorizedShellViaAEWP(command)
        } catch let error as PrivilegeError {
            switch error {
            case .authorizationFailed:
                // 用户取消/密码错误等 → 直接抛出，不回退（回退只用于 AEWP 机制本身不可用）。
                throw error
            default:
                throw error
            }
        } catch {
            // AEWP 调用层失败（如旧系统弃用限制）→ 尝试 osascript 兜底。
            fputs("SingTray: AEWP 失败，回退 osascript：\(error.localizedDescription)\n", stderr)
            return try authorizedShellViaAppleScript(command)
        }
    }

    private func authorizedShellViaAEWP(_ command: String) throws -> String {
        let auth = try getOrCreateAuth()
        var outputPipe: UnsafeMutablePointer<FILE>?
        let status = singtray_auth_exec(auth, command, &outputPipe)
        var output = ""
        if let pipe = outputPipe {
            var buffer = [CChar](repeating: 0, count: 4096)
            while fgets(&buffer, Int32(buffer.count), pipe) != nil {
                if let null = buffer.firstIndex(of: 0) {
                    output += String(decoding: buffer[..<null].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                }
            }
            fclose(pipe)
        }
        guard status == errAuthorizationSuccess else {
            if status == errAuthorizationCanceled {
                throw PrivilegeError.authorizationFailed("用户取消了授权。")
            } else if status == errAuthorizationDenied {
                throw PrivilegeError.authorizationFailed("管理员密码错误。")
            } else {
                throw PrivilegeError.authorizationFailed("无法获取管理员授权（错误码 \(status)）。")
            }
        }
        return output
    }

    private func authorizedShellViaAppleScript(_ command: String) throws -> String {
        let script = "do shell script \(appleScriptQuote(command)) with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let message = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw PrivilegeError.authorizationFailed(
                message.isEmpty ? "管理员授权失败（osascript 退出码 \(proc.terminationStatus)）。" : "管理员授权失败：\(message)"
            )
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }

    private func getOrCreateAuth() throws -> AuthorizationRef {
        if let existing = authRef {
            return existing
        }
        guard let auth = singtray_auth_create() else {
            let lastError = singtray_auth_last_error()
            if lastError == errAuthorizationCanceled {
                throw PrivilegeError.authorizationFailed("用户取消了授权。")
            } else if lastError == errAuthorizationDenied {
                throw PrivilegeError.authorizationFailed("管理员密码错误。")
            } else {
                throw PrivilegeError.authorizationFailed("无法获取管理员授权（错误码：\(lastError)）。")
            }
        }
        authRef = auth
        return auth
    }

    // MARK: - 转义

    private func singleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// AppleScript 双引号字符串转义。
    private func appleScriptQuote(_ value: String) -> String {
        var out = "\""
        for ch in value {
            if ch == "\\" || ch == "\"" {
                out.append("\\")
            }
            out.append(ch)
        }
        out.append("\"")
        return out
    }
}
