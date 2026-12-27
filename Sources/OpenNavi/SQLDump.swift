import Foundation

protocol SQLDumpDriver {
    func tableDDL(_ object: DatabaseObject) throws -> String
    func streamInserts(_ object: DatabaseObject, emit: (String) throws -> Void) throws -> Int
}

enum SQLDump {
    static func emit(_ driver: any SQLDumpDriver, _ objects: [DatabaseObject], _ data: Bool,
                     output: (String) throws -> Void) throws -> Int {
        var total = 0
        try output("-- OpenNavi SQL Dump\n")
        for table in objects.filter({ !$0.isView }) + objects.filter({ $0.isView }) {
            try Task.checkCancellation()
            let ddl = try driver.tableDDL(table).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ddl.isEmpty else { throw DatabaseError(message: (AppLanguage.english ? "Missing schema: \(table.label)" : "缺少结构：\(table.label)")) }
            try output(ddl + (ddl.hasSuffix(";") ? "\n" : ";\n"))
            if data && !table.isView {
                var written = 0
                let read = try driver.streamInserts(table) { insert in
                    try Task.checkCancellation()
                    try output(insert + ";\n")
                    written += 1
                }
                guard written == read else { throw DatabaseError(message: ui("转储行数不一致。")) }
                try output("-- \(written) rows\n\n")
                total += written
            }
        }
        return total
    }

    static func write(_ driver: any SQLDumpDriver, _ objects: [DatabaseObject], _ data: Bool, to url: URL) throws -> Int {
        let files = FileManager.default
        let dir = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? files.removeItem(at: dir) }
        let temp = dir.appendingPathComponent("dump.sql")
        guard files.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw DatabaseError(message: ui("无法创建转储临时文件。"))
        }
        let file = try FileHandle(forWritingTo: temp)
        var buffer = Data()
        let count: Int
        do {
            count = try emit(driver, objects, data) { line in
                buffer.append(contentsOf: line.utf8)
                if buffer.count >= 262144 {
                    try file.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            try file.write(contentsOf: buffer)
            try file.synchronize()
            try file.close()
        } catch { try? file.close(); throw error }
        try Task.checkCancellation()
        if files.fileExists(atPath: url.path) {
            _ = try files.replaceItemAt(url, withItemAt: temp)
        } else { try files.moveItem(at: temp, to: url) }
        return count
    }
}

extension Data {
    var dumpHex: String {
        let digits = Array("0123456789ABCDEF".utf8)
        var result = [UInt8]()
        result.reserveCapacity(count * 2)
        for byte in self {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}
