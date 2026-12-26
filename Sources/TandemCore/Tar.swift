import Foundation

final class TarReader: ArchiveReader {
    private(set) var entries: [ArchiveEntry] = []
    private var offsets: [UInt64] = []
    private let url: URL, file: FileHandle, deleteWhenDone: Bool
    private let lock = NSLock()

    static func looksLikeTar(_ d: Data) -> Bool {
        guard d.count >= 512, d[0] != 0, let sum = number(d.sub(148, 8)) else { return false }
        return d[0..<512].enumerated().reduce(0) { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) } == sum
    }
    private static func number(_ d: Data) -> Int? {
        if let f = d.first, f & 0x80 != 0 { return d.dropFirst().reduce(Int(f & 0x7f)) { ($0 &<< 8) | Int($1) } }
        let s = text(d).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? 0 : Int(s, radix: 8)
    }
    private static func text(_ d: Data) -> String { String(decoding: d.prefix { $0 != 0 }, as: UTF8.self) }

    init(url: URL, deleteWhenDone: Bool = false) throws {
        self.url = url
        file = try FileHandle(forReadingFrom: url)
        let length = Int(try file.seekToEnd())
        try file.seek(toOffset: 0)
        var pos = 0, longName: String?, pax: [String: String] = [:], any = false
        while pos + 512 <= length {
            try file.seek(toOffset: UInt64(pos))
            let h = try file.readExactly(512); pos += 512
            if h.allSatisfy({ $0 == 0 }) { break }
            guard TarReader.looksLikeTar(h) else { if any { throw TandemError("The tar file is damaged.") }; throw TandemError("This isn't a tar file.") }
            any = true
            guard var size = TarReader.number(h.sub(124, 12)), size >= 0 else { throw TandemError("The tar file is damaged.") }
            let kind = h[156]
            if kind == 0x4c || kind == 0x78 || kind == 0x67 {   // GNU long name, pax headers
                guard size < 1 << 20 else { throw TandemError("The tar file is damaged.") }
                let d = try file.readExactly(size)
                if kind == 0x4c { longName = TarReader.text(d) }
                if kind == 0x78 {
                    var i = 0
                    while i < d.count, let sp = d[i...].firstIndex(of: 32), let n = Int(String(decoding: d[i..<sp], as: UTF8.self)), n > 0, i + n <= d.count, sp + 1 < i + n {
                        let kv = String(decoding: d[(sp + 1)..<(i + n - 1)], as: UTF8.self).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                        if kv.count == 2 { pax[String(kv[0])] = String(kv[1]) }
                        i += n
                    }
                }
                pos += (size + 511) / 512 * 512; continue
            }
            var name = TarReader.text(h.sub(0, 100))
            let prefix = TarReader.text(h.sub(345, 155))
            if TarReader.text(h.sub(257, 5)) == "ustar", h[262] == 0, !prefix.isEmpty { name = prefix + "/" + name }
            name = pax["path"] ?? longName ?? name
            if let s = pax["size"].flatMap({ Int($0) }), s >= 0 { size = s }
            let time = pax["mtime"].flatMap { Double($0) } ?? Double(TarReader.number(h.sub(136, 12)) ?? 0)
            longName = nil; pax = [:]
            let isDir = kind == 0x35 || name.hasSuffix("/")
            while name.hasPrefix("./") { name.removeFirst(2) }
            while name.hasSuffix("/") { name.removeLast() }
            while name.hasPrefix("/") { name.removeFirst() }
            if (isDir || kind == 0 || kind == 0x30 || kind == 0x37), !name.isEmpty, name != "." {
                guard isDir || size <= length - pos else { throw TandemError("The tar file is incomplete.") }
                entries.append(ArchiveEntry(index: offsets.count, path: name, isDirectory: isDir, size: isDir ? 0 : Int64(size), packedSize: Int64(size),
                                            modified: Date(timeIntervalSince1970: time), isEncrypted: false))
                offsets.append(UInt64(pos))
            }
            guard size <= length else { throw TandemError("The tar file is damaged.") }
            pos += (size + 511) / 512 * 512
        }
        guard any else { throw TandemError("This isn't a tar file.") }
        self.deleteWhenDone = deleteWhenDone
    }
    deinit { try? file.close(); if deleteWhenDone { try? FileManager.default.removeItem(at: url) } }

    func read(_ entry: ArchiveEntry, password: String?, _ sink: (Data) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        try file.seek(toOffset: offsets[entry.index])
        var left = Int(entry.size)
        while left > 0 { let d = try file.readExactly(min(left, 1 << 18)); left -= d.count; try sink(d) }
    }
}

enum TarWriter {
    private static func header(_ name: String, size: Int, date: Date, kind: UInt8) -> Data {
        var h = Data(count: 512)
        func put(_ s: String, _ o: Int, _ n: Int) { for (i, b) in s.utf8.prefix(n).enumerated() { h[o + i] = b } }
        func oct(_ v: Int, _ n: Int) -> String { let s = String(v, radix: 8); return String(repeating: "0", count: max(0, n - s.count)) + s }
        put(name, 0, 100); put(kind == 0x35 ? "0000755" : "0000644", 100, 8); put("0000000", 108, 8); put("0000000", 116, 8)
        put(size < 1 << 33 ? oct(size, 11) : "00000000000", 124, 12); put(oct(max(0, Int(date.timeIntervalSince1970)), 11), 136, 12)
        put("        ", 148, 8); h[156] = kind; put("ustar\u{0}00", 257, 8)
        put(oct(h.reduce(0) { $0 + Int($1) }, 6) + "\u{0} ", 148, 8)
        return h
    }
    static func write(_ files: [(url: URL, path: String, isDirectory: Bool, size: Int64)], to dst: URL, control: JobControl) throws {
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let o = try FileHandle(forWritingTo: dst); defer { try? o.close() }
        func pad(_ n: Int) throws { if n % 512 != 0 { try o.write(contentsOf: Data(count: 512 - n % 512)) } }
        for f in files {
            control.detail = f.url.lastPathComponent
            let name = f.path + (f.isDirectory ? "/" : ""), date = Archives.modified(f.url)
            let size = Int(f.size)
            var records = ""
            func add(_ k: String, _ v: String) {
                let body = " \(k)=\(v)\n"; var n = body.utf8.count
                while true { let t = String(n).utf8.count + body.utf8.count; if t == n { break }; n = t }
                records += "\(n)\(body)"
            }
            if name.utf8.count > 100 || !name.allSatisfy(\.isASCII) { add("path", name) }
            if size >= 1 << 33 { add("size", String(size)) }
            if !records.isEmpty {
                let d = Data(records.utf8)
                try o.write(contentsOf: header("PaxHeader", size: d.count, date: date, kind: 0x78)); try o.write(contentsOf: d); try pad(d.count)
            }
            try o.write(contentsOf: header(name, size: size, date: date, kind: f.isDirectory ? 0x35 : 0x30))
            if f.isDirectory { continue }
            let h = try FileHandle(forReadingFrom: f.url); defer { try? h.close() }
            var n = 0
            while n < size, let d = try h.read(upToCount: min(1 << 18, size - n)), !d.isEmpty { try o.write(contentsOf: d); n += d.count; try control.advance(d.count) }
            guard n == size else { throw TandemError("“\(f.url.lastPathComponent)” changed while it was being packed.") }
            try pad(n)
        }
        try o.write(contentsOf: Data(count: 1024))
    }
}
