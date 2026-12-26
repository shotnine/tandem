import Foundation

/// Conversions between plain data and text formats.
public enum DataConvert {
    public static func parseCSV(_ text: String, separator: Character? = nil) -> [[String]] {
        let first = text.prefix { $0 != "\n" && $0 != "\r\n" }
        let sep = separator ?? [",", ";", "\t"].max { a, b in first.filter { $0 == a }.count < first.filter { $0 == b }.count }!
        var rows: [[String]] = [], row: [String] = [], cell = "", quoted = false, any = false
        var i = text.startIndex
        if text.first == "\u{feff}" { i = text.index(after: i) }
        while i < text.endIndex {
            let c = text[i]; i = text.index(after: i)
            if quoted {
                if c == "\"" { if i < text.endIndex, text[i] == "\"" { cell.append(c); i = text.index(after: i) } else { quoted = false } } else { cell.append(c) }
            } else if c == "\"", cell.isEmpty { quoted = true; any = true }
            else if c == sep { row.append(cell); cell = ""; any = true }
            else if c.isNewline { if any || !cell.isEmpty { row.append(cell); rows.append(row) }; row = []; cell = ""; any = false }
            else { cell.append(c); any = true }
        }
        if any || !cell.isEmpty { row.append(cell); rows.append(row) }
        return rows
    }
    static func csv(_ rows: [[String]]) -> String {
        rows.map { $0.map { s in s.contains { $0 == "," || $0 == "\"" || $0.isNewline } ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s }.joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }
    /// Rows become objects named by the first row. Values stay text, so "007" doesn't turn into 7.
    public static func csvToJSON(_ d: Data) throws -> Data {
        let rows = parseCSV(try text(d))
        guard let head = rows.first else { throw TandemError("The table is empty.") }
        var names: [String] = []
        for (i, h) in head.enumerated() { var n = h.isEmpty ? "Column \(i + 1)" : h; var k = 2; while names.contains(n) { n = "\(h) \(k)"; k += 1 }; names.append(n) }
        let objects = rows.dropFirst().map { r in Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0 < r.count ? r[$0] : "") }) }
        return try JSONSerialization.data(withJSONObject: Array(objects), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
    public static func jsonToCSV(_ d: Data) throws -> Data {
        guard let list = try JSONSerialization.jsonObject(with: d) as? [Any], !list.isEmpty else { throw TandemError("Only a JSON list can become a table.") }
        func cell(_ v: Any?) throws -> String {
            switch v {
            case nil, is NSNull: return ""
            case let s as String: return s
            case let n as NSNumber: return String(decoding: try JSONSerialization.data(withJSONObject: [n]).dropFirst().dropLast(), as: UTF8.self)
            default: return String(decoding: try JSONSerialization.data(withJSONObject: v!, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            }
        }
        if let objects = list as? [[String: Any]] {
            let keys = Set(objects.flatMap(\.keys)).sorted()
            return Data(csv([keys] + (try objects.map { o in try keys.map { try cell(o[$0]) } })).utf8)
        }
        return Data(csv(try list.map { r in try (r as? [Any] ?? [r]).map { try cell($0) } }).utf8)
    }
    public static func plistToJSON(_ d: Data) throws -> Data {
        func plain(_ v: Any) -> Any {
            switch v {
            case let a as [Any]: return a.map(plain)
            case let m as [String: Any]: return m.mapValues(plain)
            case let x as Data: return x.base64EncodedString()
            case let t as Date: return ISO8601DateFormatter().string(from: t)
            default: return v
            }
        }
        let v = plain(try PropertyListSerialization.propertyList(from: d, format: nil))
        return try JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }
    public static func jsonToPlist(_ d: Data) throws -> Data {
        func plain(_ v: Any) -> Any? {
            switch v {
            case is NSNull: return nil
            case let a as [Any]: return a.compactMap(plain)
            case let m as [String: Any]: return m.compactMapValues(plain)
            default: return v
            }
        }
        guard let v = plain(try JSONSerialization.jsonObject(with: d)) else { throw TandemError("The file is empty.") }
        return try PropertyListSerialization.data(fromPropertyList: v, format: .xml, options: 0)
    }
    /// Text in whatever encoding it came.
    public static func text(_ d: Data) throws -> String {
        if d.starts(with: [0xff, 0xfe]) || d.starts(with: [0xfe, 0xff]), let s = String(data: d, encoding: .utf16) { return s }
        if let s = String(data: d, encoding: .utf8) { return s }
        if d.prefix(4096).contains(0) { throw TandemError("This isn't a text file.") }
        return String(data: d, encoding: .windowsCP1252) ?? d.latin1
    }

    /// Everyday Markdown: headings, lists, quotes, code, tables, links and emphasis.
    public static func markdownToHTML(_ md: String, title: String) -> String {
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;") }
        func re(_ s: String, _ p: String, _ t: String) -> String { s.replacingOccurrences(of: p, with: t, options: .regularExpression) }
        func inline(_ s: String) -> String {
            var codes: [String] = [], t = ""
            for (i, part) in s.components(separatedBy: "`").enumerated() { if i % 2 == 1 { codes.append(part); t += "\u{1}\(codes.count - 1)\u{1}" } else { t += part } }
            t = esc(t)
            t = re(t, #"!\[([^\]]*)\]\(((?:https?:|data:image/)?[^)\s:]*[^)\s]*)\)"#, #"<img alt="$1" src="$2">"#)
            t = re(t, #"\[([^\]]+)\]\(((?:https?|mailto):[^)\s]+|[^):\s]+)\)"#, #"<a href="$2">$1</a>"#)
            t = re(t, #"\*\*(.+?)\*\*"#, "<strong>$1</strong>"); t = re(t, #"(?<![\w])__(.+?)__(?![\w])"#, "<strong>$1</strong>")
            t = re(t, #"\*(.+?)\*"#, "<em>$1</em>"); t = re(t, #"(?<![\w])_(.+?)_(?![\w])"#, "<em>$1</em>"); t = re(t, "~~(.+?)~~", "<del>$1</del>")
            for (i, c) in codes.enumerated() { t = t.replacingOccurrences(of: "\u{1}\(i)\u{1}", with: "<code>\(esc(c))</code>") }
            return t
        }
        var out = "", para: [String] = [], lists: [String] = [], quote = false
        let lines = md.components(separatedBy: .newlines); var i = 0
        func close() { if !para.isEmpty { out += "<p>" + para.map(inline).joined(separator: "\n") + "</p>\n"; para = [] }; while let l = lists.popLast() { out += "</\(l)>\n" }; if quote { out += "</blockquote>\n"; quote = false } }
        while i < lines.count {
            let l = lines[i], t = l.trimmingCharacters(in: .whitespaces); i += 1
            if t.hasPrefix("```") { close(); var code: [String] = []; while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(lines[i]); i += 1 }; i += 1; out += "<pre><code>\(esc(code.joined(separator: "\n")))</code></pre>\n"; continue }
            if t.isEmpty { close(); continue }
            let hashes = t.prefix { $0 == "#" }.count
            if (1...6).contains(hashes), t.dropFirst(hashes).first == " " { close(); out += "<h\(hashes)>\(inline(t.dropFirst(hashes).trimmingCharacters(in: .whitespaces)))</h\(hashes)>\n"; continue }
            if t.count >= 3, Set(t).count == 1, "-*_".contains(t.first!) { close(); out += "<hr>\n"; continue }
            if t.hasPrefix("|"), i < lines.count, lines[i].contains("---") {
                close(); func cells(_ s: String) -> [String] { s.trimmingCharacters(in: CharacterSet(charactersIn: " |")).components(separatedBy: "|").map { inline($0.trimmingCharacters(in: .whitespaces)) } }
                out += "<table><tr>" + cells(t).map { "<th>\($0)</th>" }.joined() + "</tr>\n"; i += 1
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") { out += "<tr>" + cells(lines[i]).map { "<td>\($0)</td>" }.joined() + "</tr>\n"; i += 1 }
                out += "</table>\n"; continue
            }
            let bullet = t.range(of: #"^[-*+] "#, options: .regularExpression), num = t.range(of: #"^\d+[.)] "#, options: .regularExpression)
            if let r = bullet ?? num {
                if !para.isEmpty || quote { close() }
                let depth = min(l.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2 + 1, lists.count + 1), kind = bullet != nil ? "ul" : "ol"
                while lists.count > depth { out += "</\(lists.removeLast())>\n" }
                if lists.count < depth { lists.append(kind); out += "<\(kind)>\n" }
                out += "<li>\(inline(String(t[r.upperBound...])))</li>\n"; continue
            }
            if t.hasPrefix(">") { if !quote { close(); quote = true; out += "<blockquote>\n" }; out += inline(t.dropFirst().trimmingCharacters(in: .whitespaces)) + "<br>\n"; continue }
            if !lists.isEmpty || quote { close() }
            para.append(t)
        }
        close()
        return "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>\(esc(title))</title><style>body{font:16px -apple-system,sans-serif;line-height:1.5;max-width:44em;margin:2em auto;padding:0 1em}pre,code{font-family:ui-monospace,monospace;background:#f3f3f5;border-radius:4px}pre{padding:1em;white-space:pre-wrap}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:.3em .6em}blockquote{border-left:4px solid #ccc;margin-left:0;padding-left:1em;color:#555}img{max-width:100%}</style></head><body>\n\(out)</body></html>\n"
    }
}

/// Puts an XMP packet into a PNG, replacing the one that is there, and takes texts out of its EXIF block. The picture data stays as it is.
public enum PNGText {
    public static func setXMP(_ xmp: Data, in png: Data, dropping tags: Set<Int> = []) -> Data? {
        guard png.count > 40, png.sub(0, 8) == Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) else { return nil }
        let key = Data("XML:com.adobe.xmp".utf8) + Data([0])
        func chunk(_ kind: String, _ body: Data) -> Data {
            var c = Data(); c.addBE32(body.count); let x = Data(kind.utf8) + body; c.append(x); c.addBE32(Int(Zlib.crc(0, x))); return c
        }
        var out = png.sub(0, 8), p = 8
        while p + 12 <= png.count {
            let n = png.be32(p), kind = png.sub(p + 4, 4)
            guard p + 12 + n <= png.count else { return nil }
            // The older text fields say the same as the packet, so stale copies go too.
            let isText = ["iTXt", "tEXt", "zTXt"].contains { Data($0.utf8) == kind }
            let stale = isText && ([key] + ["Title", "Author", "Description", "Copyright"].map { Data($0.utf8) + Data([0]) }).contains { n >= $0.count && png.sub(p + 8, $0.count) == $0 }
            if kind == Data("eXIf".utf8), !tags.isEmpty { out.append(chunk("eXIf", without(tags, png.sub(p + 8, n)))) }
            else if !stale { out.append(png.sub(p, 12 + n)) }
            if kind == Data("IHDR".utf8) { out.append(chunk("iTXt", key + Data(count: 4) + xmp)) }   // no compression, no language
            p += 12 + n
        }
        return out
    }
    /// Removes entries from the first directory of an EXIF block and blanks the texts they pointed to.
    static func without(_ tags: Set<Int>, _ exif: Data) -> Data {
        var d = [UInt8](exif)
        guard d.count > 14, d[0] == d[1], d[0] == 0x4d || d[0] == 0x49 else { return exif }
        let big = d[0] == 0x4d
        func num(_ o: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 << 8 | Int(d[o + (big ? $1 : n - 1 - $1)]) } }
        let at = num(4, 4)
        guard at + 2 <= d.count, case let count = num(at, 2), at + 6 + count * 12 <= d.count else { return exif }
        var keep: [UInt8] = [], left = 0
        for i in 0..<count {
            let e = at + 2 + i * 12
            if tags.contains(num(e, 2)), num(e + 2, 2) == 2 {
                let n = num(e + 4, 4), o = num(e + 8, 4)
                if n > 4, n <= d.count, o <= d.count - n { for k in o..<(o + n) { d[k] = 0 } }
            } else { keep += d[e..<(e + 12)]; left += 1 }
        }
        keep += d[(at + 2 + count * 12)..<(at + 6 + count * 12)]   // where the next directory is
        keep += [UInt8](repeating: 0, count: (count - left) * 12)
        d.replaceSubrange((at + 2)..<(at + 6 + count * 12), with: keep)
        d[at] = UInt8(big ? left >> 8 : left & 255); d[at + 1] = UInt8(big ? left & 255 : left >> 8)
        return Data(d)
    }
}
