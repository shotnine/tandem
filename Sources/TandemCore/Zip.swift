import Foundation

public final class ZipReader: ArchiveReader {
    struct Raw {
        var name: Data, flags: Int, method: Int, crc: UInt32, packed: Int, size: Int, offset: Int
        var dosTime: Int, dosDate: Int, external: Int, madeBy: Int
        var aesStrength = 0, aesVersion = 0, realMethod = 0
        var stamp: Date?
    }
    public private(set) var entries: [ArchiveEntry] = []
    private(set) var raws: [Raw] = []
    private let file: FileHandle
    private let lock = NSLock()

    public init(url: URL) throws {
        file = try FileHandle(forReadingFrom: url)
        let length = Int(try file.seekToEnd())
        let tailSize = min(length, 65_557)
        try file.seek(toOffset: UInt64(length - tailSize))
        let tail = try file.readExactly(tailSize)
        var end = -1, i = tail.count - 22
        while i >= 0 { if tail[i] == 0x50, tail.u32(i) == 0x06054b50 { end = i; break }; i -= 1 }
        guard end >= 0 else { throw TandemError("This isn't a zip file, or it is incomplete.") }
        guard tail.u16(end + 4) == 0 || tail.u16(end + 4) == 0xffff else { throw TandemError("This zip is one part of several.") }
        var count = tail.u16(end + 10), size = tail.u32(end + 12), offset = tail.u32(end + 16)
        var endPos = length - tailSize + end
        if end >= 20, tail.u32(end - 20) == 0x07064b50 {
            let p = tail.u64(end - 12)
            guard p >= 0, p + 56 <= length else { throw TandemError("The zip file's index is damaged.") }
            try file.seek(toOffset: UInt64(p))
            let d = try file.readExactly(56)
            guard d.u32(0) == 0x06064b50 else { throw TandemError("The zip file's index is damaged.") }
            count = d.u64(32); size = d.u64(40); offset = d.u64(48); endPos = p
        }
        // Files with something in front (self-extracting zips) have shifted offsets.
        let shift = endPos - size - offset
        guard size >= 0, offset >= 0, shift >= 0, offset + size <= length else { throw TandemError("The zip file's index is damaged.") }
        try file.seek(toOffset: UInt64(offset + shift))
        let dir = try file.readExactly(size)
        var p = 0
        while p + 46 <= dir.count, dir.u32(p) == 0x02014b50, raws.count < max(count, 0xffff) {
            let nl = dir.u16(p + 28), xl = dir.u16(p + 30), cl = dir.u16(p + 32)
            guard p + 46 + nl + xl + cl <= dir.count else { throw TandemError("The zip file's index is damaged.") }
            var r = Raw(name: dir.sub(p + 46, nl), flags: dir.u16(p + 8), method: dir.u16(p + 10), crc: UInt32(dir.u32(p + 16)),
                        packed: dir.u32(p + 20), size: dir.u32(p + 24), offset: dir.u32(p + 42),
                        dosTime: dir.u16(p + 12), dosDate: dir.u16(p + 14), external: dir.u32(p + 38), madeBy: dir.u16(p + 4))
            r.realMethod = r.method
            let x = dir.sub(p + 46 + nl, xl)
            var q = 0
            while q + 4 <= x.count {
                let id = x.u16(q), n = x.u16(q + 2)
                guard q + 4 + n <= x.count else { break }
                var o = q + 4
                if id == 1 {
                    if r.size == 0xffff_ffff, o + 8 <= q + 4 + n { r.size = x.u64(o); o += 8 }
                    if r.packed == 0xffff_ffff, o + 8 <= q + 4 + n { r.packed = x.u64(o); o += 8 }
                    if r.offset == 0xffff_ffff, o + 8 <= q + 4 + n { r.offset = x.u64(o) }
                } else if id == 0x9901, n >= 7 {
                    r.aesVersion = x.u16(o); r.aesStrength = Int(x[o + 4]); r.realMethod = x.u16(o + 5)
                } else if id == 0x5455, n >= 5, x[o] & 1 == 1 {
                    r.stamp = Date(timeIntervalSince1970: Double(Int32(truncatingIfNeeded: x.u32(o + 1))))
                }
                q += 4 + n
            }
            guard r.size >= 0, r.packed >= 0, r.offset >= 0 else { throw TandemError("The zip file's index is damaged.") }
            r.offset += shift
            var name = (r.flags & 0x800 != 0 ? nil : String(data: r.name, encoding: .utf8)) ?? (r.flags & 0x800 != 0 ? String(decoding: r.name, as: UTF8.self) : cp437(r.name))
            if r.madeBy >> 8 == 0 { name = name.replacingOccurrences(of: "\\", with: "/") }
            let isDir = name.hasSuffix("/") || (r.madeBy >> 8 == 0 && r.external & 0x10 != 0 && r.size == 0)
            while name.hasSuffix("/") { name.removeLast() }
            while name.hasPrefix("/") { name.removeFirst() }
            if !name.isEmpty {
                entries.append(ArchiveEntry(index: raws.count, path: name, isDirectory: isDir, size: Int64(r.size), packedSize: Int64(r.packed),
                                            modified: r.stamp ?? dosDate(r.dosDate, r.dosTime), isEncrypted: r.flags & 1 != 0))
            }
            raws.append(r)
            p += 46 + nl + xl + cl
        }
    }
    deinit { try? file.close() }
    /// Compression and encryption that only 7-Zip's engine reads.
    var needsEngine: Bool { raws.contains { ($0.realMethod != 0 && $0.realMethod != 8) || $0.flags & 0x40 != 0 } }

    /// Streams the stored bytes of an entry as they are.
    func readPacked(_ r: Raw, _ sink: (Data) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        try file.seek(toOffset: UInt64(r.offset))
        let h = try file.readExactly(30)
        guard h.u32(0) == 0x04034b50 else { throw TandemError("An item in the zip file is damaged.") }
        var pos = UInt64(r.offset + 30 + h.u16(26) + h.u16(28)), left = r.packed
        while left > 0 {
            try file.seek(toOffset: pos)
            let d = try file.readExactly(min(left, 1 << 18))
            left -= d.count; pos += UInt64(d.count)
            try sink(d)
        }
    }

    public func read(_ entry: ArchiveEntry, password: String?, _ sink: (Data) throws -> Void) throws {
        let r = raws[entry.index]
        guard r.realMethod == 0 || r.realMethod == 8 else { throw TandemError("“\(entry.name)” uses a compression method (\(r.realMethod)) that Tandem can't read.") }
        if r.flags & 0x40 != 0 { throw TandemError("“\(entry.name)” uses an encryption method that Tandem can't read.") }
        let inflater = r.realMethod == 8 ? try Inflater(.raw) : nil
        var crc: UInt32 = 0, written = 0
        func out(_ d: Data) throws {
            written += d.count
            // A zip that unpacks to more than it says is broken or hostile.
            if written > r.size { throw TandemError("“\(entry.name)” is damaged.") }
            crc = Zlib.crc(crc, d); try sink(d)
        }
        func plain(_ d: Data) throws { if d.isEmpty { return }; if let inflater { try inflater.feed(d, out) } else { try out(d) } }

        let encrypted = r.flags & 1 != 0
        if encrypted {
            guard let password, !password.isEmpty else { throw TandemError.needsPassword }
            if r.method == 99 {
                guard (1...3).contains(r.aesStrength) else { throw TandemError("“\(entry.name)” uses an encryption method that Tandem can't read.") }
                let kl = 8 + 8 * r.aesStrength, sl = kl / 2
                var head = Data(), hold = Data(), ctr: ZipCTR?, mac: HMACSHA1?
                try readPacked(r) { d in
                    var d = d
                    if ctr == nil {
                        head.append(d)
                        if head.count < sl + 2 { return }
                        let k = HMACSHA1.pbkdf2(password: [UInt8](password.utf8), salt: [UInt8](head[0..<sl]), rounds: 1000, length: kl * 2 + 2)
                        guard Array(k[(kl * 2)...]) == [UInt8](head[sl..<(sl + 2)]) else { throw TandemError.wrongPassword }
                        ctr = ZipCTR(key: Array(k[0..<kl])); mac = HMACSHA1(key: Array(k[kl..<(kl * 2)]))
                        d = Data(head.dropFirst(sl + 2))
                    }
                    hold.append(d)   // the last 10 bytes are the checksum
                    if hold.count > 10 {
                        var part = hold.sub(0, hold.count - 10); hold = hold.sub(hold.count - 10, 10)
                        mac!.update(part); ctr!.apply(&part); try plain(part)
                    }
                }
                guard let mac, Array(mac.finish().prefix(10)) == [UInt8](hold) else { throw TandemError("“\(entry.name)” is damaged.") }
            } else {
                var c = ZipCrypto(password: [UInt8](password.utf8)), head = 0
                try readPacked(r) { d in
                    var d = d; c.decrypt(&d)
                    if head < 12 {
                        let n = min(12 - head, d.count); head += n
                        if head == 12 {
                            let check = r.flags & 8 != 0 ? UInt8(r.dosTime >> 8) : UInt8(r.crc >> 24)
                            guard d[n - 1] == check else { throw TandemError.wrongPassword }
                        }
                        d = Data(d.dropFirst(n))
                    }
                    try plain(d)
                }
            }
        } else { try readPacked(r, plain) }
        // AE-2 zips leave the checksum out; their own check is done above.
        let checkCRC = !(r.method == 99 && r.aesVersion == 2)
        if written != r.size || (checkCRC && crc != r.crc) {
            throw encrypted && r.method != 99 ? TandemError.wrongPassword : TandemError("“\(entry.name)” is damaged.")
        }
    }
}

/// The original, weak zip encryption. Read only.
struct ZipCrypto {
    private static let table: [UInt32] = (0..<256).map { n in (0..<8).reduce(UInt32(n)) { c, _ in c & 1 != 0 ? 0xEDB88320 ^ c >> 1 : c >> 1 } }
    private var k: (UInt32, UInt32, UInt32) = (0x12345678, 0x23456789, 0x34567890)
    init(password: [UInt8]) { for b in password { update(b) } }
    private mutating func update(_ b: UInt8) {
        k.0 = k.0 >> 8 ^ ZipCrypto.table[Int((k.0 ^ UInt32(b)) & 255)]
        k.1 = (k.1 &+ (k.0 & 255)) &* 134775813 &+ 1
        k.2 = k.2 >> 8 ^ ZipCrypto.table[Int((k.2 ^ k.1 >> 24) & 255)]
    }
    mutating func decrypt(_ d: inout Data) {
        for i in d.indices {
            let t = k.2 & 0xffff | 2
            let b = d[i] ^ UInt8(truncatingIfNeeded: (t &* (t ^ 1)) >> 8)
            update(b); d[i] = b
        }
    }
}

public final class ZipWriter {
    private let out: FileHandle
    private var pos = 0
    private var central = Data(), count = 0
    private let password: String?, level: Int

    public init(url: URL, password: String? = nil, level: Int = 6) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        out = try FileHandle(forWritingTo: url)
        self.password = password?.isEmpty == true ? nil : password
        self.level = level
    }
    deinit { try? out.close() }
    // Output is gathered in memory, so many small files don't mean many small writes.
    private var buffer = Data(), flushed = 0
    private var deflater: Deflater?
    private func put(_ d: Data) throws {
        buffer.append(d); pos += d.count
        if buffer.count > 1 << 20 { try flush() }
    }
    private func flush() throws { try out.write(contentsOf: buffer); flushed += buffer.count; buffer.removeAll(keepingCapacity: true) }
    private func patch(_ d: Data, at o: Int) throws {
        if o < flushed { try flush(); try out.seek(toOffset: UInt64(o)); try out.write(contentsOf: d); try out.seek(toOffset: UInt64(flushed)) }
        else { buffer.replaceSubrange((o - flushed)..<(o - flushed + d.count), with: d) }
    }

    private static let packedKinds: Set<String> = ["zip", "gz", "tgz", "7z", "rar", "jpg", "jpeg", "png", "heic", "webp", "gif", "mp3", "m4a", "aac", "flac", "mp4", "mov", "m4v", "ipa", "apk", "epub", "cbz", "docx", "xlsx", "pptx"]

    public func addDirectory(_ path: String, modified: Date) throws {
        try record(name: Data((path + "/").utf8), flags: 0x800, method: 0, date: modified, external: 0o40755 << 16 | 0x10, extra: Data(), expected: 0) { (0, 0, 0) }
    }

    public func addFile(_ path: String, from url: URL, control: JobControl? = nil) throws {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        let size = Int(try h.seekToEnd()); try h.seek(toOffset: 0)
        let stored = size == 0 || level == 0 || ZipWriter.packedKinds.contains(url.pathExtension.lowercased())
        var extra = Data(), method = stored ? 0 : 8, flags = 0x800
        var ctr: ZipCTR?, mac: HMACSHA1?, head = Data()
        if let password {
            extra.add16(0x9901); extra.add16(7); extra.add16(2); extra.append(contentsOf: [0x41, 0x45, 3]); extra.add16(method)
            method = 99; flags |= 1
            let salt = randomBytes(16), k = HMACSHA1.pbkdf2(password: [UInt8](password.utf8), salt: salt, rounds: 1000, length: 66)
            head = Data(salt + k[64...])
            ctr = ZipCTR(key: Array(k[0..<32])); mac = HMACSHA1(key: Array(k[32..<64]))
        }
        try record(name: Data(path.utf8), flags: flags, method: method, date: Archives.modified(url), external: 0o100644 << 16, extra: extra, expected: size) {
            var crc: UInt32 = 0, total = 0
            let start = self.pos
            try self.put(head)
            let emit: (Data) throws -> Void = { d in
                var d = d
                if ctr != nil { ctr!.apply(&d); mac!.update(d) }
                try self.put(d)
            }
            var z: Deflater?
            if !stored { z = try self.deflater ?? Deflater(.raw, level: self.level); z!.reset(); self.deflater = z }
            while let d = try h.read(upToCount: 1 << 18), !d.isEmpty {
                try control?.advance(d.count)
                crc = Zlib.crc(crc, d); total += d.count
                if let z { try z.feed(d, emit) } else { try emit(d) }
            }
            try z?.feed(Data(), end: true, emit)
            if let mac { try self.put(Data(mac.finish().prefix(10))); crc = 0 }
            return (crc, self.pos - start, total)
        }
    }

    /// Copies an entry from another zip without unpacking it.
    func addCopy(of e: ArchiveEntry, from r: ZipReader, as path: String, control: JobControl? = nil) throws {
        let raw = r.raws[e.index]
        var extra = Data()
        if raw.method == 99 {
            extra.add16(0x9901); extra.add16(7); extra.add16(raw.aesVersion); extra.append(contentsOf: [0x41, 0x45, UInt8(raw.aesStrength)]); extra.add16(raw.realMethod)
        }
        let external = raw.madeBy >> 8 == 3 ? raw.external : (e.isDirectory ? 0o40755 << 16 | 0x10 : 0o100644 << 16)
        // Old-style encryption checks its password against the time field, so flag 8 and the time stay.
        try record(name: Data((path + (e.isDirectory ? "/" : "")).utf8), flags: raw.flags & 0x000f | 0x800, method: raw.method, date: e.modified ?? Date(),
                   dos: (raw.dosDate, raw.dosTime), external: external, extra: extra, expected: max(raw.size, raw.packed)) {
            try r.readPacked(raw) { try self.put($0); try control?.advance($0.count) }
            return (raw.crc, raw.packed, raw.size)
        }
    }

    private func record(name: Data, flags: Int, method: Int, date: Date, dos: (Int, Int)? = nil, external: Int, extra: Data, expected: Int,
                        body: () throws -> (UInt32, Int, Int)) throws {
        let start = pos, big = expected > 0xF000_0000
        let (dd, dt) = dos ?? dosFields(date)
        var x = extra
        x.add16(0x5455); x.add16(5); x.append(1); x.add32(Int(max(0, min(Double(Int32.max), date.timeIntervalSince1970))))
        // Sizes come before the data, so they are filled in afterwards. With a data-descriptor
        // flag (copied entries) the descriptor is still written.
        func header(_ crc: UInt32, _ packed: Int, _ size: Int) -> Data {
            var h = Data(); h.add32(0x04034b50); h.add16(big ? 45 : method == 99 ? 51 : 20); h.add16(flags); h.add16(method); h.add16(dt); h.add16(dd)
            h.add32(Int(crc)); h.add32(big ? 0xffff_ffff : packed); h.add32(big ? 0xffff_ffff : size)
            h.add16(name.count); h.add16(x.count + (big ? 20 : 0)); h.append(name)
            if big { h.add16(1); h.add16(16); h.add64(size); h.add64(packed) }
            h.append(x); return h
        }
        let placeholder = header(0, 0, 0)
        try put(placeholder)
        let (crc, packed, size) = try body()
        if flags & 8 != 0 {
            var d = Data(); d.add32(0x08074b50); d.add32(Int(crc))
            if big { d.add64(packed); d.add64(size) } else { d.add32(packed); d.add32(size) }
            try put(d)
        }
        try patch(header(crc, packed, size), at: start)

        var z = Data()
        if size >= 0xffff_ffff { z.add64(size) }
        if packed >= 0xffff_ffff { z.add64(packed) }
        if start >= 0xffff_ffff { z.add64(start) }
        central.add32(0x02014b50); central.add16(3 << 8 | 63); central.add16(z.isEmpty ? method == 99 ? 51 : 20 : 45); central.add16(flags); central.add16(method)
        central.add16(dt); central.add16(dd); central.add32(Int(crc)); central.add32(min(packed, 0xffff_ffff)); central.add32(min(size, 0xffff_ffff))
        central.add16(name.count); central.add16(x.count + (z.isEmpty ? 0 : z.count + 4)); central.add16(0); central.add16(0); central.add16(0)
        central.add32(external); central.add32(min(start, 0xffff_ffff)); central.append(name)
        if !z.isEmpty { central.add16(1); central.add16(z.count); central.append(z) }
        central.append(x)
        count += 1
    }

    public func finish() throws {
        let start = pos, size = central.count
        try put(central)
        var e = Data()
        if count >= 0xffff || start >= 0xffff_ffff || size >= 0xffff_ffff {
            let p = pos
            e.add32(0x06064b50); e.add64(44); e.add16(3 << 8 | 63); e.add16(45); e.add32(0); e.add32(0)
            e.add64(count); e.add64(count); e.add64(size); e.add64(start)
            e.add32(0x07064b50); e.add32(0); e.add64(p); e.add32(1)
        }
        e.add32(0x06054b50); e.add16(0); e.add16(0); e.add16(min(count, 0xffff)); e.add16(min(count, 0xffff))
        e.add32(min(size, 0xffff_ffff)); e.add32(min(start, 0xffff_ffff)); e.add16(0)
        try put(e); try flush(); try out.close()
    }
}

private let zipCalendar = Calendar(identifier: .gregorian)
private func dosDate(_ d: Int, _ t: Int) -> Date? {
    guard d != 0 else { return nil }
    return zipCalendar.date(from: DateComponents(year: 1980 + d >> 9, month: d >> 5 & 15, day: d & 31, hour: t >> 11, minute: t >> 5 & 63, second: (t & 31) * 2))
}
private func dosFields(_ date: Date) -> (Int, Int) {
    let c = zipCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    let y = min(max(c.year!, 1980), 2107) - 1980
    return (y << 9 | c.month! << 5 | c.day!, c.hour! << 11 | c.minute! << 5 | c.second! / 2)
}
private func cp437(_ d: Data) -> String {
    let high = Array("ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{a0}")
    return String(d.map { $0 < 128 ? Character(Unicode.Scalar($0)) : high[Int($0) - 128] })
}
