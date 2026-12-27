import Foundation

/// Pull one record at a time so the driver's transaction also covers late parse errors.
final class CSVInput {
    private let nextRecord: () throws -> [String]?
    private(set) var count = 0
    private var width = 0

    init(_ rows: [[String]]) {
        var iterator = rows.makeIterator()
        nextRecord = { iterator.next() }
    }

    init(url: URL, maxBytes: Int? = nil) throws {
        let reader = try CSVReader(url, maxBytes)
        nextRecord = { try reader.record() }
    }

    func headers(caseInsensitive: Bool = false) throws -> [String] {
        let fields = try CSV.headers([try nextRecord() ?? []], caseInsensitive: caseInsensitive)
        width = fields.count
        return fields
    }

    func next() throws -> [String]? {
        try Task.checkCancellation()
        guard let row = try nextRecord() else { return nil }
        guard row.count == width else { throw DatabaseError(message: (AppLanguage.english ? "CSV record \(count + 2) has a different column count than the header." : "CSV 第 \(count + 2) 条记录与表头列数不符。")) }
        count += 1
        return row
    }
}

private final class CSVReader {
    private let file: FileHandle
    private var remaining: Int?
    private var chunk = Data()
    private var index = 0
    private var skipLF = false

    init(_ url: URL, _ maxBytes: Int?) throws {
        file = try FileHandle(forReadingFrom: url)
        remaining = maxBytes
        try refill()
        if chunk.starts(with: [239,187,191]) { index = 3 }
    }

    deinit { try? file.close() }

    private func refill() throws {
        chunk = try file.read(upToCount: 65536) ?? Data()
        if let limit = remaining {
            guard chunk.count <= limit else { throw DatabaseError(message: ui("批作业 CSV 导入超过 64 MiB。")) }
            remaining = limit - chunk.count
        }
        index = 0
    }

    func record() throws -> [String]? {
        enum State { case plain, quoted, closed }
        var state = State.plain
        var fields: [String] = []
        var bytes: [UInt8] = []
        var size = 0
        func finish() throws {
            guard let field = String(bytes: bytes, encoding: .utf8) else {
                throw DatabaseError(message: ui("CSV 导入要求 UTF-8 文件。"))
            }
            guard fields.count < 32768 else { throw DatabaseError(message: ui("CSV 列数过多。")) }
            fields.append(field)
            bytes.removeAll(keepingCapacity: true)
            state = .plain
        }
        while true {
            if index == chunk.count {
                try refill()
                if chunk.isEmpty {
                    guard state != .quoted else { throw DatabaseError(message: ui("CSV 有未闭合的引号。")) }
                    if size == 0 { return nil }
                    try finish()
                    return fields
                }
            }
            let byte = chunk[index]
            index += 1
            if skipLF {
                skipLF = false
                if byte == 10 { continue }
            }
            size += 1
            guard size <= 32 * 1024 * 1024 else { throw DatabaseError(message: ui("CSV 单条记录超过 32 MiB。")) }
            if state == .quoted {
                if byte == 34 { state = .closed } else { bytes.append(byte) }
            } else if byte == 34 && state == .closed {
                bytes.append(byte)
                state = .quoted
            } else if byte == 44 {
                try finish()
            } else if byte == 10 || byte == 13 {
                skipLF = byte == 13
                try finish()
                return fields
            } else if byte == 34 && bytes.isEmpty {
                state = .quoted
            } else if byte != 34 && state == .plain {
                bytes.append(byte)
            } else { throw DatabaseError(message: ui("CSV 包含无效的引号。")) }
        }
    }
}
