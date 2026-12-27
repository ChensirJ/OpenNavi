import Darwin
import Foundation

struct RedisSettings: Codable, Hashable, Sendable {
    var host = "127.0.0.1"
    var port = "6379"
    var password = ""
    var database = 0
    var profileName: String?
    var profileIdentifier: UUID?
    var profileColor: ConnectionColor?
    var sshTunnel: SSHTunnelSettings?

    var label: String { "\(host):\(port)/\(database)" }
    private enum CodingKeys: String, CodingKey { case host, port, database, profileName, profileIdentifier, profileColor, sshTunnel }
}

indirect enum RESPValue: Equatable {
    case simpleString(String)
    case error(String)
    case integer(Int64)
    case bulkString(String?)
    case array([RESPValue])

    var stringValue: String? {
        switch self {
        case .simpleString(let s): return s
        case .bulkString(let s): return s
        case .integer(let n): return String(n)
        default: return nil
        }
    }

    var intValue: Int64? {
        if case .integer(let n) = self { return n }
        return stringValue.flatMap(Int64.init)
    }

    var arrayValue: [RESPValue] {
        if case .array(let items) = self { return items }
        return []
    }

    var display: String {
        switch self {
        case .simpleString(let s): return s
        case .error(let e): return "(error) \(e)"
        case .integer(let n): return "(integer) \(n)"
        case .bulkString(let s): return s ?? "(nil)"
        case .array(let items):
            if items.isEmpty { return "(empty array)" }
            return items.enumerated().map { "\($0.offset + 1)) \($0.element.display)" }.joined(separator: "\n")
        }
    }
}

final class RedisClient {
    private var fd: Int32 = -1
    private var buffer = Data()
    private var tunnel: SSHTunnel?

    init(settings: RedisSettings) throws {
        guard let portNum = UInt16(settings.port), portNum > 0, !settings.host.isEmpty else {
            throw DatabaseError(message: ui("请填写有效的 Redis 主机与端口。"))
        }
        var targetHost = settings.host
        var targetPort = portNum
        if let ssh = settings.sshTunnel, ssh.isConfigured {
            let opened = try SSHTunnel(settings: ssh, remoteHost: settings.host, remotePort: portNum)
            self.tunnel = opened
            targetHost = "127.0.0.1"
            targetPort = opened.localPort
        }

        self.fd = try Self.connectTCP(host: targetHost, port: targetPort)

        if !settings.password.isEmpty {
            _ = try command(["AUTH", settings.password])
        }
        if settings.database > 0 {
            _ = try command(["SELECT", String(settings.database)])
        }
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        tunnel?.close()
        tunnel = nil
    }

    private static func connectTCP(host: String, port: UInt16) throws -> Int32 {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let first = res else {
            throw DatabaseError(message: (AppLanguage.english ? "Cannot resolve Redis host: \(host)" : "无法解析 Redis 主机：\(host)"))
        }
        defer { freeaddrinfo(res) }

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        var lastErrno: Int32 = 0
        while let info = cursor {
            let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if sock >= 0 {
                var tv = timeval(tv_sec: 5, tv_usec: 0)
                setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                if Darwin.connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    return sock
                }
                lastErrno = errno
                Darwin.close(sock)
            }
            cursor = info.pointee.ai_next
        }
        throw DatabaseError(message: (AppLanguage.english ? "Redis connection failed: \(String(cString: strerror(lastErrno)))" : "连接 Redis 失败：\(String(cString: strerror(lastErrno)))"))
    }

    @discardableResult
    func command(_ args: [String]) throws -> RESPValue {
        guard fd >= 0 else { throw DatabaseError(message: ui("Redis 连接已断开。")) }
        var payload = "*\(args.count)\r\n"
        for arg in args {
            let bytes = arg.utf8.count
            payload += "$\(bytes)\r\n\(arg)\r\n"
        }
        try writeAll(Data(payload.utf8))
        let response = try readValue()
        if case .error(let msg) = response {
            throw DatabaseError(message: (AppLanguage.english ? "Redis error: \(msg)" : "Redis 错误：\(msg)"))
        }
        return response
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { throw DatabaseError(message: ui("写入 Redis 网络流失败。")) }
                sent += n
            }
        }
    }

    private func fillBuffer(minBytes: Int = 1) throws {
        var chunk = [UInt8](repeating: 0, count: 8192)
        while buffer.count < minBytes {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { throw DatabaseError(message: ui("Redis 连接已关闭或读取超时。")) }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    private func readLine() throws -> String {
        while true {
            if let crlf = buffer.range(of: Data([13, 10])) {
                let lineData = buffer[buffer.startIndex..<crlf.lowerBound]
                buffer.removeSubrange(buffer.startIndex..<crlf.upperBound)
                return String(decoding: lineData, as: UTF8.self)
            }
            try fillBuffer(minBytes: buffer.count + 1)
        }
    }

    private func readExact(_ count: Int) throws -> Data {
        try fillBuffer(minBytes: count)
        let slice = buffer[buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: count)]
        buffer.removeSubrange(buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: count))
        return Data(slice)
    }

    private func readValue() throws -> RESPValue {
        let line = try readLine()
        guard let prefix = line.first else { throw DatabaseError(message: ui("无效的 Redis 响应。")) }
        let body = String(line.dropFirst())
        switch prefix {
        case "+": return .simpleString(body)
        case "-": return .error(body)
        case ":": return .integer(Int64(body) ?? 0)
        case "$":
            let length = Int(body) ?? -1
            if length < 0 { return .bulkString(nil) }
            let data = try readExact(length)
            _ = try readExact(2) // CRLF
            return .bulkString(String(decoding: data, as: UTF8.self))
        case "*":
            let count = Int(body) ?? -1
            if count < 0 { return .array([]) }
            var items: [RESPValue] = []
            items.reserveCapacity(count)
            for _ in 0..<count {
                items.append(try readValue())
            }
            return .array(items)
        default:
            return .simpleString(line)
        }
    }

    // MARK: - High-level Redis Operations

    func ping() throws -> String { try command(["PING"]).stringValue ?? "PONG" }
    func dbSize() throws -> Int64 { try command(["DBSIZE"]).intValue ?? 0 }
    func select(db: Int) throws { _ = try command(["SELECT", String(db)]) }

    func scanKeys(pattern: String = "*", limit: Int = 500) throws -> [String] {
        var cursor = "0"
        var keys: [String] = []
        let match = pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : pattern
        repeat {
            let reply = try command(["SCAN", cursor, "MATCH", match, "COUNT", "200"]).arrayValue
            guard reply.count == 2, let next = reply[0].stringValue else { break }
            cursor = next
            for item in reply[1].arrayValue {
                if let k = item.stringValue { keys.append(k) }
            }
        } while cursor != "0" && keys.count < limit
        return Array(Set(keys)).sorted().prefix(limit).map { $0 }
    }

    func keyType(_ key: String) throws -> String { try command(["TYPE", key]).stringValue ?? "none" }
    func ttl(_ key: String) throws -> Int64 { try command(["TTL", key]).intValue ?? -1 }
    func get(_ key: String) throws -> String? { try command(["GET", key]).stringValue }

    func set(_ key: String, value: String, ttlSeconds: Int64? = nil) throws {
        if let ttl = ttlSeconds, ttl > 0 {
            _ = try command(["SET", key, value, "EX", String(ttl)])
        } else {
            _ = try command(["SET", key, value])
        }
    }

    func hgetall(_ key: String) throws -> [(field: String, value: String)] {
        let arr = try command(["HGETALL", key]).arrayValue
        var pairs: [(String, String)] = []
        var idx = 0
        while idx + 1 < arr.count {
            pairs.append((arr[idx].stringValue ?? "", arr[idx + 1].stringValue ?? ""))
            idx += 2
        }
        return pairs
    }

    func hset(_ key: String, field: String, value: String) throws { _ = try command(["HSET", key, field, value]) }
    func hdel(_ key: String, field: String) throws { _ = try command(["HDEL", key, field]) }

    func lrange(_ key: String, start: Int = 0, stop: Int = 200) throws -> [String] {
        try command(["LRANGE", key, String(start), String(stop)]).arrayValue.compactMap(\.stringValue)
    }
    func rpush(_ key: String, value: String) throws { _ = try command(["RPUSH", key, value]) }

    func smembers(_ key: String) throws -> [String] {
        try command(["SMEMBERS", key]).arrayValue.compactMap(\.stringValue).sorted()
    }
    func sadd(_ key: String, member: String) throws { _ = try command(["SADD", key, member]) }

    func zrangeWithScores(_ key: String, start: Int = 0, stop: Int = 200) throws -> [(member: String, score: String)] {
        let arr = try command(["ZRANGE", key, String(start), String(stop), "WITHSCORES"]).arrayValue
        var out: [(String, String)] = []
        var idx = 0
        while idx + 1 < arr.count {
            out.append((arr[idx].stringValue ?? "", arr[idx + 1].stringValue ?? "0"))
            idx += 2
        }
        return out
    }
    func zadd(_ key: String, score: String, member: String) throws { _ = try command(["ZADD", key, score, member]) }

    func delete(_ key: String) throws { _ = try command(["DEL", key]) }
    func expire(_ key: String, seconds: Int64) throws { _ = try command(["EXPIRE", key, String(seconds)]) }
    func persist(_ key: String) throws { _ = try command(["PERSIST", key]) }

    static func parseCommandLine(_ line: String) -> [String] {
        var args: [String] = []
        var current = ""
        var quote: Character?
        for ch in line {
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty { args.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { args.append(current) }
        return args
    }
}
