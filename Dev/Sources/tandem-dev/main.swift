import Foundation
import TandemCore

// tandem-dev <command> <arguments…>
let a = Array(CommandLine.arguments.dropFirst())
func u(_ s: String) -> URL { URL(fileURLWithPath: s) }
func opt(_ s: String?) -> String? { s == nil || s == "-" ? nil : s }
func pdf(_ s: String) throws -> PDFFile { let p = s.split(separator: "@", maxSplits: 1).map(String.init); return try PDFFile(url: u(p[0]), password: p.count > 1 ? p[1] : nil) }
func save(_ d: Data) throws { try d.write(to: u(a[1])) }
func pairs(_ x: ArraySlice<String>) -> [String: String] { Dictionary(uniqueKeysWithValues: x.map { let p = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false); return (String(p[0]), String(p[1])) }) }
do {
    switch a.first ?? "" {
    case "zip": try Archives.createZip(a.dropFirst(3).map(u), at: u(a[1]), password: opt(a[2]))
    case "tar": try Archives.createTar(a.dropFirst(2).map(u), at: u(a[1]), gzip: a[1].hasSuffix("gz"))
    case "make": try Archives.create(ArchiveKind(rawValue: a[1])!, a.dropFirst(4).map(u), at: u(a[2]), password: opt(a[3]), hideNames: ProcessInfo.processInfo.environment["HIDE"] != nil)
    case "formats": print(SevenZip.formatCount)
    case "canedit": let r = try Archives.open(u(a[1]), password: opt(a.count > 2 ? a[2] : nil)); print(Archives.canEdit(u(a[1]), r) ? "yes" : "no")
    case "edit":   // archive password removePrefix from to add…
        try Archives.edit(u(a[1]), remove: { $0.hasPrefix(a[3]) }, rename: { $0.replacingOccurrences(of: a[4], with: a[5]) }, add: a.dropFirst(6).map(u), into: "added", password: opt(a[2]))
    case "stl": let m = try STLMesh(url: u(a[1])); print(m.triangleCount, m.size.x, m.size.y, m.size.z, (m.area * 1000).rounded() / 1000, m.volume.map { "\(($0 * 1000).rounded() / 1000)" } ?? "open", m.name)
    case "list": for e in try Archives.open(u(a[1])).entries { print(e.path, e.isDirectory ? "dir" : "\(e.size)", e.isEncrypted ? "enc" : "") }
    case "extract": try Archives.extract(try Archives.open(u(a[1]), password: opt(a.count > 3 ? a[3] : nil)), into: u(a[2]), password: opt(a.count > 3 ? a[3] : nil))
    case "zipedit":   // archive removePrefix from to add…
        try Archives.editZip(u(a[1]), remove: { $0.hasPrefix(a[2]) }, rename: { $0.replacingOccurrences(of: a[3], with: a[4]) }, add: a.dropFirst(5).map(u), into: "added")
    // PDF: the output comes first; "file@password" opens protected files.
    case "cat", "shuffle":   // out ranges files…
        let f = try a.dropFirst(3).map(pdf), r = try PageRanges.parse(a[2], counts: f.map(\.pageCount))
        try save(PDFTools.arrange(f, a[0] == "cat" ? r.flatMap { $0 } : PageRanges.shuffle(r), titles: ProcessInfo.processInfo.environment["TITLES"] == nil ? nil : a.dropFirst(3).map { $0 }))
    case "resave": try save(PDFTools.resave(pdf(a[2]), options: PDFOptions(streams: a.count > 3 && a[3] == "compress" ? .compress : a.count > 3 && a[3] == "uncompress" ? .uncompress : .keep)))
    case "protect": try save(PDFTools.resave(pdf(a[2]), options: PDFOptions(protection: PDFProtection(openPassword: opt(a[3]) ?? "", ownerPassword: opt(a[4]) ?? "", permissions: a.count > 5 ? [.print, .copy] : .all))))
    case "burst":
        let f = try pdf(a[2]), how: PDFTools.Split = a[3] == "marks" ? .bookmarks : .every(Int(a[3])!)
        for p in try PDFTools.split(f, how) { try PDFTools.arrange([f], p.pages).write(to: u(a[1]).appendingPathComponent(p.name + ".pdf")) }
    case "stamp", "background": try save(PDFTools.stamp(pdf(a[2]), with: pdf(a[3]), under: a[0] == "background", each: a.count > 4))
    case "sheets", "print":   // out in perSheet paper orientation [options] [ranges]; perSheet 0 prints pages as they are
        let f = try pdf(a[2]), o = a.count > 6 ? a[6] : "", r = a.count > 7 ? try PageRanges.parse(a[7], counts: [f.pageCount]).flatMap { $0 } : nil
        let l = PDFSheetLayout(perSheet: Int(a[3])!, paper: .init(rawValue: a[4])!, orientation: .init(rawValue: a[5])!, down: o.contains("down"), border: o.contains("border"), margin: o.contains("edge") ? 0 : 18)
        try save(a[0] == "sheets" ? PDFTools.sheets(f, l, pages: r) : PDFTools.printable(f, a[3] == "0" ? nil : l, pages: r))
    case "lines": for l in try PDFTools.textLines(pdf(a[1]), page: a.count > 2 ? Int(a[2])! - 1 : 0) { print(l.id, Int(l.x.rounded()), Int(l.y.rounded()), Int(l.width.rounded()), Int(l.height.rounded()), l.text, separator: "|") }
    case "retext":   // out in page old new: changes every line that contains the old text
        let f = try pdf(a[2]), n = Int(a[3])! - 1, hit = try PDFTools.textLines(f, page: n).filter { $0.text.contains(a[4]) }
        guard !hit.isEmpty else { throw TandemError("not found") }
        try save(PDFTools.replaceText(f, page: n, Dictionary(uniqueKeysWithValues: hit.map { ($0.id, $0.text.replacingOccurrences(of: a[4], with: a[5])) })))
    case "restyle":   // out in page old new anchor right up line|words font|- spare|-
        let f = try pdf(a[2]), n = Int(a[3])! - 1, font = { (s: String) -> PDFFontFile? in s == "-" ? nil : (try? Data(contentsOf: u(s))).flatMap { PDFFontFile(name: u(s).deletingPathExtension().lastPathComponent, bold: s.contains("Bold"), italic: s.contains("Italic"), data: $0) } }
        guard let l = try PDFTools.textLines(f, page: n).first(where: { $0.text.contains(a[4]) }) else { throw TandemError("not found") }
        try save(PDFTools.changeText(f, page: n, [l.id: PDFTextChange(l.text.replacingOccurrences(of: a[4], with: a[5]), anchor: .init(rawValue: a[6])!, right: Double(a[7])!, up: Double(a[8])!, wholeLine: a[9] == "line", font: font(a[10]), spare: font(a[11]))]))
    case "closest":   // in page text fonts…
        let l = try PDFTools.textLines(pdf(a[1]), page: Int(a[2])! - 1).first { $0.text.contains(a[3]) }!
        for (d, n) in a.dropFirst(4).compactMap({ s in (try? Data(contentsOf: u(s))).flatMap { PDFFontFile(name: u(s).deletingPathExtension().lastPathComponent, bold: s.contains("Bold"), italic: s.contains("Italic"), data: $0) }.map { ($0.distance(to: l.style), $0.name) } }).sorted(by: { $0.0 < $1.0 }) { print(n, Int(d)) }
    case "redact":   // out in page jpeg width height
        try save(PDFTools.redact(pdf(a[2]), [Int(a[3])! - 1: PDFPagePicture(jpeg: Data(contentsOf: u(a[4])), width: Int(a[5])!, height: Int(a[6])!)]))
    case "text": try save(PDFTools.stampText(pdf(a[2]), PDFTextStamp(text: a[3], place: .init(rawValue: a[4])!, size: Double(a[5])!, opacity: Double(a[6])!)))
    case "crop": let n = a[3].split(separator: ",").map { Double($0)! }; try save(PDFTools.crop(pdf(a[2]), left: n[0], top: n[1], right: n[2], bottom: n[3]))
    case "image": try save(PDFTools.placeImage(pdf(a[2]), page: 0, rgb: Data((0..<100).flatMap { _ in [255, 0, 0] as [UInt8] }), alpha: Data(repeating: 128, count: 100), width: 10, height: 10, x: 50, y: 60, w: 100, h: 40))
    case "info": try save(PDFTools.update(pdf(a[2]), info: pairs(a.dropFirst(3))))
    case "report": print(PDFTools.report(try pdf(a[1])), terminator: "")
    case "update": let r = PDFTools.parseReport(try String(contentsOf: u(a[3]), encoding: .utf8)); try save(PDFTools.update(pdf(a[2]), info: r.info, bookmarks: r.bookmarks))
    case "attach": try save(PDFTools.attach(pdf(a[2]), add: a.dropFirst(3).map { (u($0).lastPathComponent, try Data(contentsOf: u($0))) }))
    case "unattach": try save(PDFTools.attach(pdf(a[2]), add: [], remove: [a[3]]))
    case "attachments": let f = try pdf(a[2]); for x in PDFTools.attachments(f) { print(x.name, x.size); try PDFTools.attachmentData(f, x.id).write(to: u(a[1]).appendingPathComponent(x.name)) }
    case "fields": for f in PDFTools.fields(try pdf(a[1])) { print(f.name, f.kind, f.value, f.options, f.page ?? -1, separator: "|") }
    case "fill": try save(PDFTools.fill(pdf(a[2]), pairs(a.dropFirst(4)), flatten: a[3] == "flat"))
    case "flatten": try save(PDFTools.flatten(pdf(a[2])))
    case "fdf": try save(PDFTools.fdf(pdf(a[2])))
    case "fillfdf": try save(PDFTools.fill(pdf(a[2]), PDFTools.parseFDF(Data(contentsOf: u(a[3])))))
    case "tags": let t = AudioTags.read(u(a[1])); for k in AudioTags.Key.allCases where !t[k].isEmpty { print("\(k.rawValue)=\(t[k])") }; print("picture=\(t.picture?.count ?? 0)")
    case "settag": var t = AudioTags.read(u(a[1])); t[AudioTags.Key(rawValue: a[2])!] = a[3]; guard try t.write(to: u(a[1])) else { throw TandemError("no tags in this format") }
    case "copytags": guard try AudioTags.read(u(a[1])).write(to: u(a[2])) else { throw TandemError("no tags in this format") }
    case "data":
        let d = try Data(contentsOf: u(a[2]))
        switch a[3] { case "csvjson": try save(DataConvert.csvToJSON(d)); case "jsoncsv": try save(DataConvert.jsonToCSV(d)); case "plistjson": try save(DataConvert.plistToJSON(d)); case "jsonplist": try save(DataConvert.jsonToPlist(d))
        default: try save(Data(DataConvert.markdownToHTML(DataConvert.text(d), title: "T").utf8)) }
    default: throw TandemError("unknown command")
    }
} catch { FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8)); exit(1) }
