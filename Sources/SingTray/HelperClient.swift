import Darwin
import Foundation

// MARK: - HelperClient
//
// SingTray 与 root 助手守护进程（SingTrayHelper）之间的 Unix socket 客户端。
// 协议：每行一个 JSON（请求与响应都带换行结尾），见 SingTrayHelper/main.swift。

enum HelperClientError: Error, LocalizedError {
    case cannotCreateSocket(String)
    case cannotConnect
    case writeFailed
    case timedOut
    case readFailed
    case responseTooLarge
    case badResponse
    case helperError(String)

    var errorDescription: String? {
        switch self {
        case .cannotCreateSocket(let reason): return "无法创建与权限助手的连接（\(reason)）。"
        case .cannotConnect: return "无法连接权限助手（助手未安装或未运行）。"
        case .writeFailed: return "向权限助手发送请求失败。"
        case .timedOut: return "权限助手响应超时。"
        case .readFailed: return "读取权限助手响应失败。"
        case .responseTooLarge: return "权限助手响应过大。"
        case .badResponse: return "权限助手返回了无法解析的响应。"
        case .helperError(let message): return message
        }
    }
}

final class HelperClient {
    static let socketPath = "/var/run/com.singtray.helper/sock"
    static let protocolVersion = 1

    /// 并发队列：慢请求（如 start 的配置校验）不会阻塞并行的 status 轮询。
    private let ioQueue = DispatchQueue(label: "com.singtray.helper-client.io", attributes: .concurrent)
    private let idLock = NSLock()
    private var nextID = 1

    /// 实际连接的 socket 路径（默认为生产路径，测试可覆盖）。
    let socketPath: String

    init(socketPath: String = HelperClient.socketPath) {
        self.socketPath = socketPath
    }

    /// 发送一次请求并等待响应（超时按秒计）。线程安全，可在任意队列调用。
    func request(
        _ cmd: String,
        args: [String: Any] = [:],
        timeout: TimeInterval = 10
    ) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async { [self] in
                do {
                    let result = try self.perform(cmd: cmd, args: args, timeout: timeout)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 阻塞执行一次请求（必须在 ioQueue 上调用）。
    private func perform(cmd: String, args: [String: Any], timeout: TimeInterval) throws -> [String: Any] {
        idLock.lock()
        let id = nextID
        nextID += 1
        idLock.unlock()

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HelperClientError.cannotCreateSocket(String(cString: strerror(errno)))
        }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = socketPath
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = strcpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self), cstr)
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, len)
            }
        }
        guard connected == 0 else {
            throw HelperClientError.cannotConnect
        }

        var payload: [String: Any] = ["id": id, "cmd": cmd]
        if !args.isEmpty {
            payload["args"] = args
        }
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0A)
        try writeAll(fd: fd, data: data)

        // 读一行响应
        var buffer = Data()
        while true {
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = recv(fd, &chunk, chunk.count, 0)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { throw HelperClientError.timedOut }
                throw HelperClientError.readFailed
            }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.firstIndex(of: 0x0A) != nil { break }
            if buffer.count > 1_048_576 { throw HelperClientError.responseTooLarge }
        }
        guard let nl = buffer.firstIndex(of: 0x0A) else {
            throw HelperClientError.badResponse
        }
        let line = Data(buffer[..<nl])
        guard
            let obj = try? JSONSerialization.jsonObject(with: line),
            let dict = obj as? [String: Any],
            let ok = dict["ok"] as? Bool
        else {
            throw HelperClientError.badResponse
        }
        guard ok else {
            let message = dict["error"] as? String ?? "未知错误"
            throw HelperClientError.helperError(message)
        }
        return (dict["data"] as? [String: Any]) ?? [:]
    }

    private func writeAll(fd: Int32, data: Data) throws {
        var remaining = data
        while !remaining.isEmpty {
            var sent = 0
            remaining.withUnsafeBytes { raw in
                sent = Darwin.send(fd, raw.baseAddress, raw.count, 0)
            }
            if sent < 0 {
                if errno == EINTR { continue }
                throw HelperClientError.writeFailed
            }
            remaining = remaining.dropFirst(sent)
        }
    }
}

// MARK: - 状态模型

struct HelperStatus {
    var running = false
    var pid: Int32 = 0
    var autostart = false
    var version = ""

    static func parse(_ data: [String: Any]) -> HelperStatus {
        var status = HelperStatus()
        status.running = data["running"] as? Bool ?? false
        status.pid = Int32(data["pid"] as? Int ?? 0)
        status.autostart = data["autostart"] as? Bool ?? false
        status.version = data["version"] as? String ?? ""
        return status
    }
}
