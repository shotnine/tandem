import Foundation

/// Song details, read from and written to FLAC, M4A, WAV, AIFF (and read from MP3).
public struct AudioTags: Equatable, Sendable {
    public enum Key: String, CaseIterable, Sendable { case title, artist, album, albumArtist, composer, genre, date, track, trackTotal, disc, discTotal, comment, lyrics }
    public var values: [Key: String] = [:]
    public var picture: Data?
    public init() {}
    public var isEmpty: Bool { values.isEmpty && picture == nil }
    public subscript(k: Key) -> String { get { values[k] ?? "" } set { values[k] = newValue.isEmpty ? nil : newValue } }
    var pictureType: String { picture?.starts(with: [0x89, 0x50]) == true ? "image/png" : "image/jpeg" }

    private mutating func pair(_ s: String, _ n: Key, _ total: Key) {
        let p = s.split(separator: "/", omittingEmptySubsequences: false)
        self[n] = p.first.flatMap { Int($0) }.map(String.init) ?? ""
        if p.count > 1, let t = Int(p[1]) { self[total] = String(t) }
    }

    // MARK: Reading

    public static func read(_ url: URL) -> AudioTags {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), d.count > 12 else { return AudioTags() }
        let head = d.sub(0, 12)
        if head.starts(with: "fLaC".utf8) { return flac(d, 0) }
        if head.starts(with: "ID3".utf8) {
            let n = id3Size(d, 0)
            if n + 4 <= d.count, d.sub(n, 4).starts(with: "fLaC".utf8) { return flac(d, n) }
            return id3(d.sub(0, min(n, d.count)))
        }
        if head.sub(4, 4).latin1 == "ftyp" { return mp4(d) }
        if head.sub(0, 4).latin1 == "RIFF" { return chunks(d, big: false) }
        if head.sub(0, 4).latin1 == "FORM" { return chunks(d, big: true) }
        return AudioTags()
    }

    private static let vorbis: [(String, Key)] = [("TITLE", .title), ("ARTIST", .artist), ("ALBUM", .album), ("ALBUMARTIST", .albumArtist), ("COMPOSER", .composer), ("GENRE", .genre), ("DATE", .date), ("TRACKNUMBER", .track), ("TRACKTOTAL", .trackTotal), ("TOTALTRACKS", .trackTotal), ("DISCNUMBER", .disc), ("DISCTOTAL", .discTotal), ("TOTALDISCS", .discTotal), ("COMMENT", .comment), ("DESCRIPTION", .comment), ("LYRICS", .lyrics)]
    private static func flac(_ d: Data, _ start: Int) -> AudioTags {
        var t = AudioTags(), p = start + 4
        while p + 4 <= d.count {
            let kind = d[p] & 0x7f, last = d[p] & 0x80 != 0, n = d.be24(p + 1); p += 4
            guard p + n <= d.count else { break }
            if kind == 4 {
                var q = p
                func text() -> String? { guard q + 4 <= p + n else { return nil }; let l = d.u32(q); q += 4; guard l <= p + n - q else { return nil }; defer { q += l }; return String(decoding: d.sub(q, l), as: UTF8.self) }
                if text() != nil, q + 4 <= p + n {
                    let c = d.u32(q); q += 4
                    for _ in 0..<c {
                        guard let s = text() else { break }
                        let kv = s.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                        guard kv.count == 2, let k = vorbis.first(where: { $0.0 == kv[0].uppercased() })?.1 else { continue }
                        if k == .track || k == .disc { t.pair(String(kv[1]), k, k == .track ? .trackTotal : .discTotal) }
                        else if let old = t.values[k], old != String(kv[1]), k == .artist || k == .genre || k == .composer { t[k] = old + "; " + kv[1] }
                        else if t.values[k] == nil { t[k] = String(kv[1]) }
                    }
                }
            } else if kind == 6, n > 32 {
                var q = p + 4
                let ml = d.be32(q); q += 4 + ml
                if ml < n, q + 4 <= p + n { let dl = d.be32(q); q += 4 + dl + 16; if dl < n, q + 4 <= p + n { let l = d.be32(q); q += 4; if q + l <= p + n, t.picture == nil || d.be32(p) == 3 { t.picture = d.sub(q, l) } } }
            }
            p += n
            if last { break }
        }
        return t
    }

    private static func id3Size(_ d: Data, _ o: Int) -> Int { 10 + (Int(d[o + 6] & 127) << 21 | Int(d[o + 7] & 127) << 14 | Int(d[o + 8] & 127) << 7 | Int(d[o + 9] & 127)) }
    private static let id3Keys: [String: Key] = ["TIT2": .title, "TT2": .title, "TPE1": .artist, "TP1": .artist, "TALB": .album, "TAL": .album, "TPE2": .albumArtist, "TP2": .albumArtist, "TCOM": .composer, "TCM": .composer, "TCON": .genre, "TCO": .genre, "TDRC": .date, "TYER": .date, "TYE": .date, "TRCK": .track, "TRK": .track, "TPOS": .disc, "TPA": .disc]
    private static func id3(_ raw: Data) -> AudioTags {
        var t = AudioTags()
        guard raw.count > 10 else { return t }
        let v = raw[3], flags = raw[5]
        var d = raw.dropFirst(10)
        if flags & 0x80 != 0, v < 4 {   // undo "unsynchronisation"
            var o = Data(), prev: UInt8 = 0
            for b in d { if !(prev == 0xff && b == 0) { o.append(b) }; prev = b }
            d = o[...]
        }
        let b = Data(d); var p = 0
        if flags & 0x40 != 0, v > 2, b.count > 4 { p = v == 4 ? b.be32(0) : b.be32(0) + 4 }
        func string(_ x: Data) -> String {
            guard let e = x.first else { return "" }
            let s = Data(x.dropFirst())
            let r: String = e == 0 ? s.latin1 : e == 3 ? String(decoding: s, as: UTF8.self) : e == 2 ? String(data: s, encoding: .utf16BigEndian) ?? "" : String(data: s, encoding: .utf16) ?? ""
            return r.split(separator: "\0").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}")) }.joined(separator: "; ")
        }
        /// Skips a zero-ended description and returns what follows.
        func after(_ x: Data, _ o: Int, wide: Bool) -> Int {
            var i = o
            if wide { while i + 1 < x.count, x[i] != 0 || x[i + 1] != 0 { i += 2 }; return i + 2 }
            while i < x.count, x[i] != 0 { i += 1 }; return i + 1
        }
        while p + (v == 2 ? 6 : 10) < b.count, b[p] != 0 {
            let id: String, n: Int, h: Int
            if v == 2 { id = b.sub(p, 3).latin1; n = b.be24(p + 3); h = 6 }
            else { id = b.sub(p, 4).latin1; h = 10; n = v == 4 ? Int(b[p + 4] & 127) << 21 | Int(b[p + 5] & 127) << 14 | Int(b[p + 6] & 127) << 7 | Int(b[p + 7] & 127) : b.be32(p + 4) }
            p += h
            guard n >= 0, p + n <= b.count else { break }
            let x = b.sub(p, n); p += n
            if x.isEmpty { continue }
            if let k = id3Keys[id] {
                var s = string(x)
                if k == .track || k == .disc { t.pair(s, k, k == .track ? .trackTotal : .discTotal); continue }
                if k == .genre, s.hasPrefix("("), let e = s.firstIndex(of: ")"), s.index(after: e) < s.endIndex { s = String(s[s.index(after: e)...]) }
                if t.values[k] == nil { t[k] = s }
            } else if id == "COMM" || id == "COM" || id == "USLT" || id == "ULT", n > 4 {
                let wide = x[0] == 1 || x[0] == 2, o = after(x, 4, wide: wide)
                let k: Key = id.hasPrefix("C") ? .comment : .lyrics
                let desc = o > 4 ? string(Data([x[0]]) + x.sub(4, min(o, x.count) - 4)) : ""
                if o <= x.count, t.values[k] == nil, !desc.hasPrefix("iTun") { t[k] = string(Data([x[0]]) + x.sub(o, x.count - o)) }
            } else if id == "APIC" || id == "PIC", n > 6 {
                let m = id == "PIC" ? 4 : after(x, 1, wide: false)
                let o = after(x, m + 1, wide: x[0] == 1 || x[0] == 2)
                if o < x.count { t.picture = x.sub(o, x.count - o) }
            }
        }
        return t
    }

    private static let info: [String: Key] = ["INAM": .title, "IART": .artist, "IPRD": .album, "IGNR": .genre, "ICRD": .date, "ICMT": .comment, "ITRK": .track, "IPRT": .track]
    private static func chunks(_ d: Data, big: Bool) -> AudioTags {
        var p = 12, fallback = AudioTags()
        while p + 8 <= d.count {
            let id = d.sub(p, 4).latin1, n = big ? d.be32(p + 4) : d.u32(p + 4); p += 8
            guard p + n <= d.count else { break }
            if id.uppercased() == "ID3 ", n > 10 { let t = id3(d.sub(p, n)); if !t.isEmpty { return t } }
            if id == "LIST", n > 12, d.sub(p, 4).latin1 == "INFO" {
                var q = p + 4
                while q + 8 <= p + n { let l = d.u32(q + 4), k = d.sub(q, 4).latin1; q += 8; guard q + l <= p + n else { break }; if let key = info[k] { let v = String(decoding: d.sub(q, l).prefix { $0 != 0 }, as: UTF8.self); if key == .track { fallback.pair(v, .track, .trackTotal) } else { fallback[key] = v } }; q += l + l % 2 }
            }
            p += n + n % 2
        }
        return fallback
    }

    private static let ilst: [(String, Key)] = [("\u{a9}nam", .title), ("\u{a9}ART", .artist), ("\u{a9}alb", .album), ("aART", .albumArtist), ("\u{a9}wrt", .composer), ("\u{a9}gen", .genre), ("\u{a9}day", .date), ("\u{a9}cmt", .comment), ("\u{a9}lyr", .lyrics)]
    private static func atoms(_ d: Data, _ from: Int, _ to: Int) -> [(name: String, start: Int, body: Int, end: Int)] {
        var out: [(String, Int, Int, Int)] = [], p = from
        while p + 8 <= to {
            var n = d.be32(p), h = 8
            if n == 1, p + 16 <= to { n = d.be64(p + 8); h = 16 } else if n == 0 { n = to - p }
            guard n >= h, n <= to - p else { break }
            out.append((d.sub(p + 4, 4).latin1, p, p + h, p + n)); p += n
        }
        return out
    }
    private static func mp4(_ d: Data) -> AudioTags {
        var t = AudioTags()
        guard let moov = atoms(d, 0, d.count).first(where: { $0.name == "moov" }), let udta = atoms(d, moov.body, moov.end).first(where: { $0.name == "udta" }),
              let meta = atoms(d, udta.body, udta.end).first(where: { $0.name == "meta" }), meta.end - meta.body > 4, let list = atoms(d, meta.body + 4, meta.end).first(where: { $0.name == "ilst" }) else { return t }
        for a in atoms(d, list.body, list.end) {
            guard let v = atoms(d, a.body, a.end).first(where: { $0.name == "data" }), v.end - v.body >= 8 else { continue }
            let x = d.sub(v.body + 8, v.end - v.body - 8)
            if let k = ilst.first(where: { $0.0 == a.name })?.1 { t[k] = String(decoding: x, as: UTF8.self) }
            else if a.name == "trkn" || a.name == "disk", x.count >= 6 {
                let n = x.be16(2), m = x.be16(4), tr = a.name == "trkn"
                t[tr ? .track : .disc] = n > 0 ? String(n) : ""; t[tr ? .trackTotal : .discTotal] = m > 0 ? String(m) : ""
            } else if a.name == "covr", t.picture == nil { t.picture = x }
        }
        return t
    }

    /// Kinds of files whose tags can be changed.
    public static func canEdit(_ name: String) -> Bool { ["flac", "m4a", "mp3", "wav", "aiff", "aif", "aifc", "m4b"].contains((name as NSString).pathExtension.lowercased()) }

    // MARK: Writing

    /// Puts the tags into a file, leaving the sound data untouched. Returns false when the format holds no tags.
    @discardableResult
    public func write(to url: URL) throws -> Bool {
        let d = try Data(contentsOf: url, options: .mappedIfSafe)
        guard d.count > 12 else { return false }
        let parts: [Data]
        switch (d.sub(0, 4).latin1, d.sub(4, 4).latin1) {
        case ("fLaC", _): parts = flacParts(d)
        case (_, "ftyp"): guard let p = mp4Parts(d) else { return false }; parts = p
        case ("RIFF", _): guard let p = chunkParts(d, big: false) else { return false }; parts = p
        case ("FORM", _): guard let p = chunkParts(d, big: true) else { return false }; parts = p
        case let (a, _) where a.hasPrefix("ID3") || d[0] == 0xff && d[1] & 0xe0 == 0xe0:   // MP3
            var o = 0
            while o + 10 < d.count, d.sub(o, 3).latin1 == "ID3" { o += AudioTags.id3Size(d, o) }
            guard o < d.count else { return false }
            var end = d.count   // the old-style tag at the end would contradict the new one
            if end - o > 128, d.sub(end - 128, 3).latin1 == "TAG" { end -= 128 }
            parts = [isEmpty ? Data() : id3Data(keeping: o > 10 ? d.sub(0, AudioTags.id3Size(d, 0)) : Data()), d[(d.startIndex + o)..<(d.startIndex + end)]]
        default: return false
        }
        try Archives.building(url, replacing: true) { tmp in
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            let h = try FileHandle(forWritingTo: tmp); defer { try? h.close() }
            for p in parts { try h.write(contentsOf: p) }
        }
        return true
    }

    private func flacParts(_ d: Data) -> [Data] {
        // Comments Tandem doesn't show (ReplayGain, ISRC…) stay.
        var kept: [(UInt8, Data)] = [], p = 4, vendor = Data("Tandem".utf8), others: [Data] = []
        while p + 4 <= d.count {
            let kind = d[p] & 0x7f, last = d[p] & 0x80 != 0, n = d.be24(p + 1); p += 4
            guard p + n <= d.count else { break }
            if kind == 4, n > 8, case let l = d.u32(p), l <= n - 8 {
                vendor = d.sub(p + 4, l)
                var q = p + 8 + l
                for _ in 0..<d.u32(q - 4) {
                    guard q + 4 <= p + n, case let m = d.u32(q), m <= p + n - q - 4 else { break }
                    let c = d.sub(q + 4, m); q += 4 + m
                    let key = String(decoding: c.prefix { $0 != 61 }, as: UTF8.self).uppercased()
                    if key != "METADATA_BLOCK_PICTURE", !AudioTags.vorbis.contains(where: { $0.0 == key }) { others.append(c) }
                }
            }
            if kind != 4, kind != 6, kind != 1 { kept.append((kind, d.sub(p, n))) }
            p += n; if last { break }
        }
        var c = Data(); c.add32(vendor.count); c.append(vendor)
        var seen = Set<Key>()
        let pairs = AudioTags.vorbis.compactMap { n, k -> Data? in guard let v = values[k], seen.insert(k).inserted else { return nil }; return Data("\(n)=\(v)".utf8) } + others
        c.add32(pairs.count); for x in pairs { c.add32(x.count); c.append(x) }
        kept.append((4, c))
        if let picture, picture.count < 16_000_000 {
            var b = Data(); b.addBE32(3); let m = Data(pictureType.utf8); b.addBE32(m.count); b.append(m); b.addBE32(0)
            for _ in 0..<4 { b.addBE32(0) }
            b.addBE32(picture.count); b.append(picture); kept.append((6, b))
        }
        var head = Data("fLaC".utf8)
        for (i, k) in kept.enumerated() { head.append(k.0 | (i == kept.count - 1 ? 0x80 : 0)); head.append(contentsOf: [UInt8(k.1.count >> 16 & 255), UInt8(k.1.count >> 8 & 255), UInt8(k.1.count & 255)]); head.append(k.1) }
        return [head, d[(d.startIndex + p)...]]
    }

    private static let shownFrames: Set<String> = ["TIT2", "TPE1", "TALB", "TPE2", "TCOM", "TCON", "TDRC", "TYER", "TRCK", "TPOS", "COMM", "USLT", "APIC"]
    /// Frames of an old tag that Tandem doesn't show.
    private static func otherFrames(_ d: Data) -> [(String, Data)] {
        guard d.count > 20, d[3] == 3 || d[3] == 4, d[5] == 0 else { return [] }
        var out: [(String, Data)] = [], p = 10
        while p + 10 < d.count, d[p] != 0 {
            let id = d.sub(p, 4).latin1, n = d[3] == 4 ? Int(d[p + 4] & 127) << 21 | Int(d[p + 5] & 127) << 14 | Int(d[p + 6] & 127) << 7 | Int(d[p + 7] & 127) : d.be32(p + 4)
            guard n >= 0, p + 10 + n <= d.count else { break }
            // iTunes keeps volume and gapless data in comments of its own.
            let own = id == "COMM" && n > 8 && d.sub(p + 14, 4).latin1 == "iTun"
            if d[p + 9] == 0, own || !shownFrames.contains(id) { out.append((id, d.sub(p + 10, n))) }
            p += 10 + n
        }
        return out
    }
    private func id3Data(keeping old: Data = Data()) -> Data {
        var f = Data()
        func frame(_ id: String, _ body: Data) {
            f.append(contentsOf: id.utf8); f.addBE32(body.count); f.append(contentsOf: [0, 0]); f.append(body)
        }
        func wide(_ s: String) -> Data { var o = Data([0xff, 0xfe]); for u in s.utf16 { o.add16(Int(u)) }; return o }
        func text(_ id: String, _ s: String) { if !s.isEmpty { frame(id, Data([1]) + wide(s)) } }
        text("TIT2", self[.title]); text("TPE1", self[.artist]); text("TALB", self[.album]); text("TPE2", self[.albumArtist]); text("TCOM", self[.composer]); text("TCON", self[.genre])
        if self[.date].count > 4 { text("TDRC", self[.date]) }
        text("TYER", String(self[.date].prefix(4)))
        text("TRCK", self[.track] + (self[.trackTotal].isEmpty ? "" : "/" + self[.trackTotal])); text("TPOS", self[.disc] + (self[.discTotal].isEmpty ? "" : "/" + self[.discTotal]))
        for (id, k) in [("COMM", Key.comment), ("USLT", .lyrics)] where !self[k].isEmpty { frame(id, Data([1]) + Data("eng".utf8) + Data([0xff, 0xfe, 0, 0]) + wide(self[k])) }
        if let picture { frame("APIC", Data([0]) + Data(pictureType.utf8) + Data([0, 3, 0]) + picture) }
        for (id, b) in AudioTags.otherFrames(old) { frame(id, b) }
        var h = Data("ID3".utf8); h.append(contentsOf: [3, 0, 0] + [21, 14, 7, 0].map { UInt8(f.count >> $0 & 127) })
        return h + f
    }
    private func chunkParts(_ d: Data, big: Bool) -> [Data]? {
        var p = 12, keep: [Data] = [], total = 4, old = Data()
        while p + 8 <= d.count {
            let id = d.sub(p, 4).latin1, n = big ? d.be32(p + 4) : d.u32(p + 4), e = min(d.count, p + 8 + n + n % 2)
            guard p + 8 + n <= d.count else { return nil }
            if id.uppercased() != "ID3 " { keep.append(d[(d.startIndex + p)..<(d.startIndex + e)]); total += e - p } else { old = d.sub(p + 8, n) }
            p = e
        }
        var t = id3Data(keeping: old); if t.count % 2 == 1 { t.append(0) }
        var h = Data((big ? "ID3 " : "id3 ").utf8); if big { h.addBE32(t.count) } else { h.add32(t.count) }
        total += 8 + t.count
        guard total < 0xffff_ffff else { return nil }
        var head = d.sub(0, 4); if big { head.addBE32(total) } else { head.add32(total) }
        head.append(d.sub(8, 4))
        return [head] + keep + [h + t]
    }

    private func mp4Parts(_ d: Data) -> [Data]? {
        func atom(_ n: String, _ b: Data) -> Data { var o = Data(); o.addBE32(b.count + 8); o.append(n.latin1Data); o.append(b); return o }
        func value(_ n: String, _ kind: Int, _ b: Data) -> Data { var x = Data(); x.addBE32(kind); x.addBE32(0); x.append(b); return atom(n, atom("data", x)) }
        var list = Data()
        for (n, k) in AudioTags.ilst { if let v = values[k] { list.append(value(n, 1, Data(v.utf8))) } }
        for (n, a, b) in [("trkn", Key.track, Key.trackTotal), ("disk", .disc, .discTotal)] {
            let x = Int(self[a]) ?? 0, y = Int(self[b]) ?? 0
            if x > 0 { value(n, 0, Data([0, 0, UInt8(x >> 8 & 255), UInt8(x & 255), UInt8(y >> 8 & 255), UInt8(y & 255)] + (n == "trkn" ? [0, 0] : []))).forEach { list.append($0) } }
        }
        if let picture { list.append(value("covr", pictureType == "image/png" ? 14 : 13, picture)) }
        // Whatever Tandem doesn't show stays: descriptions, gapless data, places…
        var userData = Data()
        let shown = Set(AudioTags.ilst.map(\.0) + ["trkn", "disk", "covr"])
        if let mv = AudioTags.atoms(d, 0, d.count).first(where: { $0.name == "moov" }), let ud = AudioTags.atoms(d, mv.body, mv.end).first(where: { $0.name == "udta" }) {
            for a in AudioTags.atoms(d, ud.body, ud.end) {
                if a.name != "meta" { userData.append(d.sub(a.start, a.end - a.start)); continue }
                guard a.end - a.body > 4, let il = AudioTags.atoms(d, a.body + 4, a.end).first(where: { $0.name == "ilst" }) else { continue }
                for x in AudioTags.atoms(d, il.body, il.end) where !shown.contains(x.name) { list.append(d.sub(x.start, x.end - x.start)) }
            }
        }
        var hdlr = Data(); hdlr.addBE32(0); hdlr.addBE32(0); hdlr.append(contentsOf: "mdirappl".utf8); hdlr.append(Data(count: 9))
        let udta = atom("udta", userData + atom("meta", Data(count: 4) + atom("hdlr", hdlr) + atom("ilst", list)))

        let top = AudioTags.atoms(d, 0, d.count)
        guard let moov = top.first(where: { $0.name == "moov" }), top.last?.end == d.count else { return nil }
        var body = Data()
        for a in AudioTags.atoms(d, moov.body, moov.end) where a.name != "udta" { body.append(d.sub(a.start, a.end - a.start)) }
        body.append(udta)
        var new = atom("moov", body)
        // When the index sits before the sound, the sound moves and its positions must follow.
        let delta = new.count - (moov.end - moov.start)
        if delta != 0, let m = top.first(where: { $0.name == "mdat" }), m.start > moov.start {
            func fix(_ from: Int, _ to: Int) {
                for a in AudioTags.atoms(new, from, to) {
                    switch a.name {
                    case "moov", "trak", "mdia", "minf", "stbl": fix(a.body, a.end)
                    case "stco": for i in 0..<new.be32(a.body + 4) { let o = a.body + 8 + i * 4; var x = Data(); x.addBE32(new.be32(o) + delta); new.replaceSubrange(o..<(o + 4), with: x) }
                    case "co64": for i in 0..<new.be32(a.body + 4) { let o = a.body + 8 + i * 8; let v = new.be64(o) + delta; var x = Data(); x.addBE32(v >> 32); x.addBE32(v & 0xffff_ffff); new.replaceSubrange(o..<(o + 8), with: x) }
                    default: break
                    }
                }
            }
            fix(0, new.count)
        }
        return [d[d.startIndex..<(d.startIndex + moov.start)], new, d[(d.startIndex + moov.end)...]]
    }
}
