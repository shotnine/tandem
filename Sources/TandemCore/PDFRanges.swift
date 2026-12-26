import Foundation

/// Page ranges as pdftk writes them: "1-5 9 end", "A1-12even B3east", "r3-r1", "1-end~4-6", "10-1".
public enum PageRanges {
    public static func parse(_ text: String, counts: [Int]) throws -> [[PDFPageRef]] {
        let parts = text.split { $0 == " " || $0 == "," || $0 == ";" || $0.isNewline }.map(String.init)
        if parts.isEmpty { return counts.indices.map { f in (0..<counts[f]).map { PDFPageRef(file: f, page: $0) } } }
        return try parts.map { try one($0, counts) }
    }
    /// "A" is the first file, "B" the second; "AA" follows "Z".
    public static func handle(_ i: Int) -> String {
        var n = i, s = ""
        repeat { s = String(UnicodeScalar(UInt8(65 + n % 26))) + s; n = n / 26 - 1 } while n >= 0
        return s
    }

    private static func one(_ part: String, _ counts: [Int]) throws -> [PDFPageRef] {
        let bad = TandemError("“\(part)” isn't a page range. Examples: 1-5, end-1, 2-end even, A1-3 B4east.")
        var s = Substring(part), file = 0
        let h = s.prefix { $0.isASCII && $0.isUppercase }
        if !h.isEmpty {
            file = h.unicodeScalars.reduce(0) { $0 * 26 + Int($1.value) - 64 } - 1
            s = s.dropFirst(h.count)
            guard counts.indices.contains(file) else { throw TandemError("“\(part)” refers to file \(h), but there \(counts.count == 1 ? "is only file A" : "are only \(counts.count) files").") }
        }
        let count = counts[file]
        func page(_ s: inout Substring) -> Int? {
            var back = false
            if s.first == "r" , s.dropFirst().first?.isNumber == true || s.hasPrefix("rend") { back = true; s = s.dropFirst() }
            if s.hasPrefix("end") { s = s.dropFirst(3); return back ? 1 : count }
            let d = s.prefix { $0.isASCII && $0.isNumber }
            guard !d.isEmpty, let n = Int(d) else { return nil }
            s = s.dropFirst(d.count)
            return back ? count + 1 - n : n
        }
        func check(_ n: Int) throws -> Int {
            guard n >= 1, n <= count else { throw TandemError("“\(part)” goes past the last page (\(count)).") }
            return n
        }
        var list = Array(1...max(1, count))
        if let a = page(&s) {
            var b = a
            if s.first == "-" { s = s.dropFirst(); guard let e = page(&s) else { throw bad }; b = e }
            let x = try check(a), y = try check(b)
            list = x <= y ? Array(x...y) : Array((y...x).reversed())
        }
        var turn = 0
        let words: [(String, Int)] = [("north", 0), ("east", 90), ("south", 180), ("west", 270), ("left", 270), ("right", 90), ("down", 180)]
        scan: while !s.isEmpty {
            if s.hasPrefix("even") { list = list.filter { $0 % 2 == 0 }; s = s.dropFirst(4); continue }
            if s.hasPrefix("odd") { list = list.filter { $0 % 2 == 1 }; s = s.dropFirst(3); continue }
            if s.first == "~" {
                s = s.dropFirst()
                guard let a = page(&s) else { throw bad }
                var b = a
                if s.first == "-" { s = s.dropFirst(); guard let e = page(&s) else { throw bad }; b = e }
                let lo = min(a, b), hi = max(a, b); list = list.filter { $0 < lo || $0 > hi }; continue
            }
            for (w, t) in words where s.hasPrefix(w) { turn = t; s = s.dropFirst(w.count); continue scan }
            throw bad
        }
        return list.map { PDFPageRef(file: file, page: $0 - 1, turn: turn) }
    }

    /// Takes one page from each range in turn, for scans of front and back sides.
    public static func shuffle(_ ranges: [[PDFPageRef]]) -> [PDFPageRef] {
        (0..<(ranges.map(\.count).max() ?? 0)).flatMap { i in ranges.compactMap { i < $0.count ? $0[i] : nil } }
    }
}
