import Darwin
import Foundation

struct SSHTunnelSettings: Codable, Hashable, Sendable {
    var enabled = false
    var host = ""
    var port = "22"
    var user = NSUserName()
    var identityFile = ""

    var isConfigured: Bool {
        enabled && !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func validate() throws {
        guard enabled else { return }
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let portNum = UInt16(port), portNum > 0 else {
            throw DatabaseError(message: ui("SSH 隧道配置无效：请填写 SSH 主机、用户名和有效端口。"))
        }
        let keyPath = identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyPath.isEmpty {
            let expanded = (keyPath as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                throw DatabaseError(message: (AppLanguage.english ? "SSH private key not found: \(expanded)" : "找不到 SSH 私钥文件：\(expanded)"))
            }
        }
    }
}

final class SSHTunnel {
    private let process: Process
    let localPort: UInt16

    init(settings: SSHTunnelSettings, remoteHost: String, remotePort: UInt16) throws {
        try settings.validate()
        let port = try Self.allocateLocalPort()
        self.localPort = port

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var args = [
            "-N", "-T",
            "-o", "BatchMode=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-p", settings.port,
            "-L", "127.0.0.1:\(port):\(remoteHost):\(remotePort)"
        ]
        let keyPath = settings.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyPath.isEmpty {
            args.append(contentsOf: ["-i", (keyPath as NSString).expandingTildeInPath])
        }
        args.append("\(settings.user)@\(settings.host)")
        proc.arguments = args

        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            throw DatabaseError(message: (AppLanguage.english ? "Cannot start SSH tunnel: \(error.localizedDescription)" : "启动 SSH 隧道失败：\(error.localizedDescription)"))
        }
        self.process = proc

        // Wait until local forwarded port is accepting TCP connections or process exits
        let deadline = Date().addingTimeInterval(6.0)
        while Date() < deadline {
            if !proc.isRunning {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw DatabaseError(message: errText.isEmpty ? (AppLanguage.english ? "SSH tunnel exited unexpectedly (status \(proc.terminationStatus))." : "SSH 隧道意外退出（状态码 \(proc.terminationStatus)）。") : (AppLanguage.english ? "SSH tunnel failed: \(errText)" : "SSH 隧道失败：\(errText)"))
            }
            if Self.canConnectLocal(port: port) {
                return
            }
            usleep(60_000)
        }

        proc.terminate()
        throw DatabaseError(message: ui("SSH 隧道连接超时（请确认已配置 SSH 公钥认证且主机可达）。"))
    }

    deinit {
        close()
    }

    func close() {
        if process.isRunning {
            process.terminate()
        }
    }

    private static func allocateLocalPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DatabaseError(message: ui("无法创建本地端口以建立 SSH 隧道。")) }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw DatabaseError(message: ui("无法分配本地转发端口。")) }

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameResult == 0 else { throw DatabaseError(message: ui("无法读取分配的本地端口。")) }
        return UInt16(bigEndian: addr.sin_port)
    }

    private static func canConnectLocal(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }
}
