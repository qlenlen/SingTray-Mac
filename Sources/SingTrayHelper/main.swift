import Darwin
import Foundation

// MARK: - SingTrayHelper
//
// Root 权限的 sing-box 生命周期助手，以 LaunchDaemon（com.singtray.helper）常驻运行。
//
// - 监听本地 Unix socket（默认 /var/run/com.singtray.helper/sock，0666），
//   只接受白名单命令：ping / status / start / stop / restart / set-autostart。
// - 内核、配置、日志等路径来自 root 属主的 helper-config.plist，客户端无法指定，
//   因此 socket 权限放给本地用户也不会放大成"任意命令以 root 执行"。
// - sing-box 作为本进程的子进程托管：优雅 SIGTERM → 3s → SIGKILL 停止；
//   开启开机自启时子进程异常退出会在 3s 后自动拉起。
// - 启动前先执行 sing-box check -c <config> 预校验配置，失败信息回传客户端。
//
// 协议（每行一个 JSON）：
//   请求: {"id": <int>, "cmd": "<verb>", "args": {...}}
//   响应: {"id": <int>, "ok": true,  "data": {...}}
//         {"id": <int>, "ok": false, "error": "<message>"}

let helperVersion = "1.0.0"
let helperProto = 1

// MARK: - Config

struct HelperConfig: Codable {
    var appDir: String
    var kernelPath: String
    var configPath: String
    var logPath: String
    var pidPath: String
    var autoStart: Bool

    var kernelName: String { (kernelPath as NSString).lastPathComponent }
}

// MARK: - Errors

enum HelperError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let m): return m
        }
    }
}

// MARK: - JSON payload

enum Response {
    case ok([String: Any])
    case error(String)

    var data: Data {
        switch self {
        case .ok(let body):
            return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        case .error(let body):
            return Data(body.utf8)
        }
    }
}

// MARK: - Service

final class HelperService {
    private let configURL: URL
    private let socketPath: String
    private let stateQueue = DispatchQueue(label: "com.singtray.helper.state")

    private var config: HelperConfig!
    private var child: Process?
    private var shuttingDown = false
    private var pendingRestart: DispatchWorkItem?
    /// 被主动停止（优雅退出）的 PID 集合：这些进程退出后不应触发自动重启。
    private var gracefulExitPIDs = Set<pid_t>()

    init(configURL: URL, socketPath: String) {
        self.configURL = configURL
        self.socketPath = socketPath
    }

    // MARK: Boot

    func run() throws {
        try loadConfig()

        let server = SocketServer(path: socketPath) { [weak self] data, reply in
            guard let self else {
                reply(Response.error("服务不可用"))
                return
            }
            self.handleRequest(data: data) { resp in
                reply(resp)
            }
        }
        try server.start()

        installSignalHandlers()

        // 开机自启：LaunchDaemon RunAtLoad 后直接拉起 sing-box。
        if config.autoStart {
            stateQueue.async { [weak self] in
                guard let self else { return }
                self.killStrays()
                _ = try? self.spawn()
            }
        }

        dispatchMain()
    }

    private func installSignalHandlers() {
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: stateQueue)
        term.setEventHandler { [weak self] in
            self?.shutdown()
            exit(0)
        }
        term.resume()
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: stateQueue)
        intr.setEventHandler { [weak self] in
            self?.shutdown()
            exit(0)
        }
        intr.resume()
        signal(SIGPIPE, SIG_IGN)
    }

    private func shutdown() {
        shuttingDown = true
        pendingRestart?.cancel()
        pendingRestart = nil
        stopChild(graceSeconds: 3)
    }

    // MARK: Config

    private func loadConfig() throws {
        let data = try Data(contentsOf: configURL)
        let cfg = try PropertyListDecoder().decode(HelperConfig.self, from: data)
        guard !cfg.kernelPath.isEmpty, !cfg.configPath.isEmpty else {
            throw HelperError.message("helper-config.plist 缺少必要字段")
        }
        config = cfg
        if !FileManager.default.fileExists(atPath: cfg.appDir) {
            try? FileManager.default.createDirectory(atPath: cfg.appDir, withIntermediateDirectories: true)
        }
    }

    // MARK: Request dispatch

    func handleRequest(data: Data, reply: @escaping (Response) -> Void) {
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            reply(.error("请求不是合法 JSON"))
            return
        }
        guard
            let dict = json as? [String: Any],
            let id = dict["id"] as? Int,
            let cmd = dict["cmd"] as? String
        else {
            reply(.error("请求缺少 id/cmd"))
            return
        }
        let args = (dict["args"] as? [String: Any]) ?? [:]
        stateQueue.async { [weak self] in
            guard let self else {
                reply(Response.error("服务不可用"))
                return
            }
            self.dispatch(cmd: cmd, args: args, id: id) { resp in
                reply(resp)
            }
        }
    }

    private func dispatch(cmd: String, args: [String: Any], id: Int, reply: @escaping (Response) -> Void) {
        let respond: (Response) -> Void = { resp in
            switch resp {
            case .ok(let data):
                reply(.ok(["id": id, "ok": true, "data": data]))
            case .error(let msg):
                reply(.ok(["id": id, "ok": false, "error": msg]))
            }
        }
        switch cmd {
        case "ping":
            respond(.ok(["proto": helperProto, "version": helperVersion]))
        case "status":
            let pid = currentPID()
            respond(.ok([
                "running": pid != nil,
                "pid": pid ?? 0,
                "autostart": config.autoStart,
                "proto": helperProto,
                "version": helperVersion
            ]))
        case "start":
            do {
                let pid = try start()
                respond(.ok(["pid": pid]))
            } catch let e as HelperError {
                respond(.error(e.description))
            } catch {
                respond(.error(error.localizedDescription))
            }
        case "stop":
            do {
                try stop()
                respond(.ok([:]))
            } catch let e as HelperError {
                respond(.error(e.description))
            } catch {
                respond(.error(error.localizedDescription))
            }
        case "restart":
            do {
                try stop()
                let pid = try start()
                respond(.ok(["pid": pid]))
            } catch let e as HelperError {
                respond(.error(e.description))
            } catch {
                respond(.error(error.localizedDescription))
            }
        case "set-autostart":
            let on = (args["on"] as? Bool) ?? false
            do {
                try setAutoStart(on)
                respond(.ok(["autostart": config.autoStart]))
            } catch {
                respond(.error(error.localizedDescription))
            }
        default:
            respond(.error("未知命令: \(cmd)"))
        }
    }

    // MARK: - sing-box 生命周期

    @discardableResult
    private func start() throws -> pid_t {
        if let pid = currentPID() {
            throw HelperError.message("sing-box 已在运行（PID \(pid)）。")
        }
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: config.kernelPath) else {
            throw HelperError.message("内核文件不可执行：\(config.kernelPath)")
        }
        guard fm.fileExists(atPath: config.configPath) else {
            throw HelperError.message("配置文件不存在：\(config.configPath)")
        }

        // 预校验配置：sing-box check -c。失败时把错误尾部回传给用户。
        let check = runAndWait(
            URL(fileURLWithPath: config.kernelPath),
            ["check", "-c", config.configPath],
            timeout: 60
        )
        if check.timedOut {
            throw HelperError.message("配置校验超时（60 秒）。")
        }
        if check.status != 0 {
            let detail = tail(check.output, maxBytes: 4096).trimmingCharacters(in: .whitespacesAndNewlines)
            throw HelperError.message(detail.isEmpty ? "配置校验失败（退出码 \(check.status)）。" : "配置校验失败：\n\(detail)")
        }

        // 清理遗留的同名进程（例如助手曾崩溃、旧版本 sudoers 模式留下的 root 进程）。
        gracefulExitPIDs = gracefulExitPIDs.filter { isAlive($0) }
        killStrays()
        return try spawn()
    }

    private func spawn() throws -> pid_t {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.kernelPath)
        proc.arguments = ["run", "-c", config.configPath]
        proc.currentDirectoryURL = URL(fileURLWithPath: config.appDir)

        let fm = FileManager.default
        if !fm.fileExists(atPath: config.logPath) {
            fm.createFile(atPath: config.logPath, contents: nil)
        }
        let logHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: config.logPath))
        if #available(macOS 10.15.4, *) {
            try logHandle.seekToEnd()
        }
        proc.standardOutput = logHandle
        proc.standardError = logHandle
        proc.terminationHandler = { [weak self] terminated in
            self?.stateQueue.async {
                self?.childExited(terminated)
            }
        }

        try proc.run()
        child = proc
        let pid = proc.processIdentifier
        try? String(pid).write(toFile: config.pidPath, atomically: true, encoding: .utf8)
        return pid
    }

    private func childExited(_ terminated: Process) {
        let graceful = gracefulExitPIDs.remove(terminated.processIdentifier) != nil
        if child === terminated {
            child = nil
        }
        // PID 文件只在本进程仍持有该 PID 时清理（避免误删被复用的 PID）。
        if let text = try? String(contentsOfFile: config.pidPath, encoding: .utf8),
           let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           pid == terminated.processIdentifier {
            try? FileManager.default.removeItem(atPath: config.pidPath)
        }
        if config.autoStart, !graceful, !shuttingDown {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingRestart = nil
                guard self.config.autoStart, !self.shuttingDown, self.currentPID() == nil else { return }
                self.killStrays()
                _ = try? self.spawn()
            }
            pendingRestart = work
            stateQueue.asyncAfter(deadline: .now() + 3, execute: work)
        }
    }

    private func stop() throws {
        stopChild(graceSeconds: 3)
    }

    private func stopChild(graceSeconds: TimeInterval) {
        if let pid = currentPID() {
            // 主动停止的进程退出后不应触发自动重启。
            gracefulExitPIDs.insert(pid)
            kill(pid, SIGTERM)
            var deadline = Date().addingTimeInterval(graceSeconds)
            while Date() < deadline && isAlive(pid) {
                Thread.sleep(forTimeInterval: 0.1)
            }
            if isAlive(pid) {
                kill(pid, SIGKILL)
                deadline = Date().addingTimeInterval(1)
                while Date() < deadline && isAlive(pid) {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
        try? FileManager.default.removeItem(atPath: config.pidPath)
        // 兜底：清掉任何遗漏的同名进程（含旧版本/异常残留）。
        killStrays()
        child = nil
    }

    private func setAutoStart(_ on: Bool) throws {
        config.autoStart = on
        let data = try PropertyListEncoder().encode(config)
        try data.write(to: configURL, options: .atomic)
    }

    // MARK: - 状态探测

    /// 依次按子进程 → PID 文件 → pgrep 探测运行中的 sing-box PID。
    private func currentPID() -> pid_t? {
        if let c = child, c.isRunning {
            return c.processIdentifier
        }
        if let text = try? String(contentsOfFile: config.pidPath, encoding: .utf8),
           let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           pid > 0,
           isAlive(pid) {
            return pid
        }
        return pgrepPIDs().first
    }

    private func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private func pgrepPIDs() -> [pid_t] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", config.kernelName]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)
        else { return [] }
        return text
            .split(separator: "\n")
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    }

    private func killStrays() {
        for pid in pgrepPIDs() {
            kill(pid, SIGKILL)
        }
    }

    // MARK: - 通用工具

    /// 运行命令并等待，输出重定向到临时文件避免管道死锁；超时则先 TERM 后 KILL。
    private func runAndWait(_ url: URL, _ args: [String], timeout: TimeInterval)
        -> (status: Int32, output: String, timedOut: Bool)
    {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("singtray-helper-check-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let proc = Process()
        proc.executableURL = url
        proc.arguments = args
        if let handle = try? FileHandle(forWritingTo: tmp) {
            proc.standardOutput = handle
            proc.standardError = handle
        }
        let sem = DispatchSemaphore(value: 0)
        var status: Int32 = -1
        proc.terminationHandler = { terminated in
            status = terminated.terminationStatus
            sem.signal()
        }
        do {
            try proc.run()
        } catch {
            return (-1, error.localizedDescription, false)
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = sem.wait(timeout: .now() + 3)
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                _ = sem.wait(timeout: .now() + 1)
            }
            let output = (try? String(contentsOf: tmp, encoding: .utf8)) ?? ""
            return (status, output, true)
        }
        let output = (try? String(contentsOf: tmp, encoding: .utf8)) ?? ""
        return (status, output, false)
    }

    private func tail(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        return String(text.suffix(maxBytes))
    }
}

// MARK: - Unix socket 服务器

final class SocketServer {
    typealias Handler = (Data, @escaping (Response) -> Void) -> Void

    private let path: String
    private let handler: Handler
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let acceptQueue = DispatchQueue(label: "com.singtray.helper.accept")

    init(path: String, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    func start() throws {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HelperError.message("无法创建 socket（errno \(errno)）")
        }
        listenFD = fd

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = strcpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self), cstr)
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, len)
            }
        }
        guard bound == 0 else {
            close(fd)
            listenFD = -1
            throw HelperError.message("无法绑定 socket \(path)（errno \(errno)）")
        }
        chmod(path, 0o666)
        guard listen(fd, 16) == 0 else {
            close(fd)
            listenFD = -1
            throw HelperError.message("listen 失败（errno \(errno)）")
        }

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        src.setEventHandler { [weak self] in
            self?.acceptConnections()
        }
        src.setCancelHandler { [weak self] in
            if let fd = self?.listenFD, fd >= 0 {
                close(fd)
                self?.listenFD = -1
            }
        }
        acceptSource = src
        src.resume()
    }

    private func acceptConnections() {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { break }
            let conn = Connection(fd: fd) { [weak self] data, reply in
                self?.handler(data, reply)
            }
            conn.start()
        }
    }
}

/// 单条连接的读写：阻塞 recv/send + SO_RCVTIMEO/SO_SNDTIMEO 超时，逐行协议。
final class Connection {
    private let fd: Int32
    private let handler: (Data, @escaping (Response) -> Void) -> Void
    private let ioQueue: DispatchQueue

    init(fd: Int32, handler: @escaping (Data, @escaping (Response) -> Void) -> Void) {
        self.fd = fd
        self.handler = handler
        self.ioQueue = DispatchQueue(label: "com.singtray.helper.conn-\(fd)")
    }

    func start() {
        // 强引用自身：在 run() 结束前保持连接对象存活（否则会立刻被释放）。
        ioQueue.async {
            self.run()
        }
    }

    private func run() {
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        while true {
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = recv(fd, &chunk, chunk.count, 0)
            if n == 0 { break }  // 对端关闭
            if n < 0 {
                if errno == EINTR { continue }
                break  // 超时或错误
            }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count > 8192 { break }  // 单行过大，丢弃连接
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<nl])
                buffer.removeSubrange(...nl)
                guard !line.isEmpty else { continue }
                handler(line) { [weak self] response in
                    self?.send(response.data)
                }
            }
        }
        close(fd)
    }

    private func send(_ data: Data) {
        var remaining = data
        while !remaining.isEmpty {
            var sent = 0
            remaining.withUnsafeBytes { raw in
                sent = Darwin.send(fd, raw.baseAddress, raw.count, 0)
            }
            if sent <= 0 {
                if errno == EINTR { continue }
                return
            }
            remaining = remaining.dropFirst(sent)
        }
        // 每个响应以换行结束，方便对端逐行读取。
        var nl: UInt8 = 0x0A
        withUnsafeBytes(of: &nl) { raw in
            _ = Darwin.send(fd, raw.baseAddress, 1, 0)
        }
    }
}

// MARK: - 入口

let defaultConfigPath = "/Library/PrivilegedHelperTools/com.singtray/helper-config.plist"
let defaultSocketPath = "/var/run/com.singtray.helper/sock"

var configPath = defaultConfigPath
var socketPath = defaultSocketPath

var args = CommandLine.arguments.dropFirst()
while let arg = args.first {
    switch arg {
    case "--config":
        args = args.dropFirst()
        if let v = args.first { configPath = v }
    case "--socket":
        args = args.dropFirst()
        if let v = args.first { socketPath = v }
    case "--version":
        print(helperVersion)
        exit(0)
    case "--help":
        print("SingTrayHelper \(helperVersion)\n用法: SingTrayHelper [--config <plist>] [--socket <path>]")
        exit(0)
    default:
        break
    }
    args = args.dropFirst()
}

do {
    let service = HelperService(
        configURL: URL(fileURLWithPath: configPath),
        socketPath: socketPath
    )
    try service.run()
} catch {
    fputs("SingTrayHelper: \(error.localizedDescription)\n", stderr)
    exit(1)
}
