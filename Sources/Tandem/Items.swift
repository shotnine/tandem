import SwiftUI
import TandemCore
import UniformTypeIdentifiers

/// One row in a pane: a file on disk or an entry in an archive.
struct Item: Identifiable, Hashable {
    enum Kind { case folder, archive, pdf, image, video, audio, text, document, model, other }
    let id: String            // full path, or the path inside the archive
    let name: String
    let url: URL?             // nil inside an archive
    let entry: ArchiveEntry?
    let isFolder: Bool
    let size: Int64
    let modified: Date?
    let isLocked: Bool
    let kind: Kind

    var ext: String { FileNames.compoundExtension(name).lowercased() }

    static func kind(_ name: String, folder: Bool) -> Kind {
        if folder { return .folder }
        let e = (name as NSString).pathExtension.lowercased()
        if Archives.canOpen(name) { return .archive }
        if e == "pdf" { return .pdf }
        if e == "stl" { return .model }
        if ["csv", "json", "plist", "md", "markdown", "txt", "log", "xml", "yaml", "yml", "html", "htm", "css", "js", "ts", "py", "swift", "sh", "ini", "conf", "toml", "srt", "vtt", "lrc", "cue", "m3u", "m3u8", "tsv", "fdf", "c", "h", "java", "rs", "go"].contains(e) { return .text }
        if ["flac", "m4a", "mp3", "wav", "aiff", "aif", "caf", "aac", "ogg", "opus", "alac"].contains(e) { return .audio }
        guard let t = UTType(filenameExtension: e) else { return .other }
        if t.conforms(to: .image) { return .image }
        if t.conforms(to: .audio) { return .audio }
        if t.conforms(to: .movie) || t.conforms(to: .video) { return .video }
        if t.conforms(to: .sourceCode) || t.conforms(to: .plainText) { return .text }
        if ["doc", "docx", "rtf", "rtfd", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "odt", "epub"].contains(e) { return .document }
        return .other
    }
    var symbol: String {
        switch kind {
        case .folder: "folder.fill"; case .archive: "archivebox.fill"; case .pdf: "doc.richtext.fill"; case .image: "photo.fill"; case .video: "film.fill"
        case .audio: "music.note"; case .text: "doc.plaintext.fill"; case .document: "doc.fill"; case .model: "cube.fill"; case .other: "doc.fill"
        }
    }
    var color: Color {
        switch kind {
        case .folder: .blue; case .archive: .brown; case .pdf: .red; case .image: .green; case .video: .purple; case .audio: .pink; case .text: .gray; case .document: .indigo; case .model: .teal; case .other: .gray
        }
    }
    var detail: String {
        var p: [String] = []
        if !isFolder { p.append(size.formatted(.byteCount(style: .file))) }
        if let modified { p.append(modified.formatted(date: .abbreviated, time: .omitted)) }
        return p.joined(separator: " · ")
    }

    init(url: URL, info: FileInfo) {
        id = url.path; name = url.lastPathComponent; self.url = url; entry = nil
        isFolder = info.kind == .folder; size = info.size; modified = info.modified; isLocked = false
        kind = Item.kind(name, folder: isFolder)
    }
    init(entry: ArchiveEntry?, path: String, isFolder: Bool) {
        id = path; name = (path as NSString).lastPathComponent; url = nil; self.entry = entry
        self.isFolder = isFolder; size = entry?.size ?? 0; modified = entry?.modified; isLocked = entry?.isEncrypted ?? false
        kind = Item.kind(name, folder: isFolder)
    }
}

/// An opened archive that a pane shows like a folder.
final class ArchiveMount {
    let url: URL, reader: ArchiveReader
    /// Tells whether the file changed since it was opened.
    let stamp: String
    static func stamp(_ u: URL) -> String { FileInfo(u, followLinks: true).map { "\($0.size)|\($0.modified.timeIntervalSince1970)" } ?? "" }
    var password: String?
    private var children: [String: [Item]] = [:]
    let canEdit: Bool
    /// Changing these may mean unpacking protected files first, which zips don't need.
    var needsPasswordToEdit: Bool { isLocked && !(reader is ZipReader) }
    /// An archive that was taken out of another one to look inside.
    static func isTemporary(_ u: URL) -> Bool { u.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path) }
    var isLocked: Bool { reader.entries.contains(where: \.isEncrypted) }

    init(url: URL, password: String? = nil) throws {
        self.url = url; stamp = ArchiveMount.stamp(url)
        let r = try Archives.open(url, password: password)
        reader = r; self.password = password
        canEdit = !ArchiveMount.isTemporary(url) && Archives.canEdit(url, r)
        var seen = Set<String>()
        // Many archives don't list their folders, so missing ones are filled in.
        func folder(_ path: String) {
            guard !path.isEmpty, seen.insert(path).inserted else { return }
            let up = (path as NSString).deletingLastPathComponent
            folder(up); children[up, default: []].append(Item(entry: nil, path: path, isFolder: true))
        }
        for e in reader.entries {
            if e.isDirectory { folder(e.path); continue }
            guard seen.insert(e.path).inserted else { continue }
            let up = (e.path as NSString).deletingLastPathComponent
            folder(up); children[up, default: []].append(Item(entry: e, path: e.path, isFolder: false))
        }
    }
    func list(_ path: String) -> [Item] { children[path] ?? [] }
    /// The entries behind some rows, with everything inside folders.
    func entries(_ items: [Item]) -> [ArchiveEntry] {
        let paths = Set(items.map(\.id)), folders = items.filter(\.isFolder).map { $0.id + "/" }
        return reader.entries.filter { e in paths.contains(e.path) || folders.contains { e.path.hasPrefix($0) } }
    }
}

enum Location: Hashable {
    case folder(URL), archive(URL, String), trash
}

enum SortKey: String, CaseIterable, Identifiable { case name = "Name", date = "Date", size = "Size", kind = "Kind"; var id: String { rawValue } }

/// Deleted items wait here for 30 days.
enum Trash {
    struct Record: Codable { var file: String, original: String, date: Date }
    static let dir: URL = {
        let u = URL.applicationSupportDirectory.appendingPathComponent("Trash")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    private static let lock = NSLock()
    private static var index: URL { dir.appendingPathComponent(".index.json") }
    static func records() -> [Record] { (try? JSONDecoder().decode([Record].self, from: Data(contentsOf: index))) ?? [] }
    private static func change(_ body: (inout [Record]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var r = records(); body(&r)
        if let d = try? JSONEncoder().encode(r) { try? d.write(to: index, options: .atomic) }
    }
    /// The app's own folder moves with updates, so places inside it are stored relative to it.
    private static func pack(_ u: URL) -> String { let h = NSHomeDirectory(); return u.path.hasPrefix(h) ? "~" + u.path.dropFirst(h.count) : u.path }
    private static func unpack(_ s: String) -> URL { URL(fileURLWithPath: s.hasPrefix("~") ? NSHomeDirectory() + s.dropFirst() : s) }

    static func put(_ u: URL) throws -> URL {
        let to = FileNames.free(dir.appendingPathComponent(u.lastPathComponent))
        try FileManager.default.moveItem(at: u, to: to)
        change { $0.append(Record(file: to.lastPathComponent, original: pack(u), date: Date())) }
        return to
    }
    static func restore(_ u: URL) throws -> URL {
        let old = records().first { $0.file == u.lastPathComponent }.map { unpack($0.original) } ?? URL.documentsDirectory.appendingPathComponent(u.lastPathComponent)
        var folder = old.deletingLastPathComponent()
        if !FileNames.exists(folder), (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) == nil { folder = .documentsDirectory }
        let to = FileNames.free(folder.appendingPathComponent(old.lastPathComponent))
        try FileManager.default.moveItem(at: u, to: to)
        forget(u)
        return to
    }
    static func forget(_ u: URL) { change { $0.removeAll { $0.file == u.lastPathComponent } } }
    static func deleteForever(_ u: URL) throws { try FileManager.default.removeItem(at: u); forget(u) }
    static func purge() { for r in records() where r.date < Date(timeIntervalSinceNow: -30 * 86400) { try? deleteForever(dir.appendingPathComponent(r.file)) } }
}

/// Copying and moving on disk.
enum Transfer {
    enum Clash: String { case keepBoth, replace, skip }
    struct Moved { let from: URL, to: URL }

    static func size(_ u: URL) -> Int64 {
        guard let i = FileInfo(u) else { return 0 }
        if i.kind != .folder { return i.size }
        return ((try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? []).reduce(0) { $0 + size(u.appendingPathComponent($1)) }
    }
    static func inside(_ a: URL, _ folder: URL) -> Bool { let x = a.standardizedFileURL.path, y = folder.standardizedFileURL.path; return x == y || x.hasPrefix(y + "/") }

    private static func copyTree(_ s: URL, _ d: URL, _ c: JobControl) throws {
        try c.advance(); c.detail = s.lastPathComponent
        guard let i = FileInfo(s) else { throw TandemError("“\(s.lastPathComponent)” is no longer there.") }
        let fm = FileManager.default
        if i.kind != .folder { try fm.copyItem(at: s, to: d); try c.advance(Int(i.size)); return }
        try fm.createDirectory(at: d, withIntermediateDirectories: false)
        for n in try fm.contentsOfDirectory(atPath: s.path) { try copyTree(s.appendingPathComponent(n), d.appendingPathComponent(n), c) }
        try? fm.setAttributes([.modificationDate: i.modified], ofItemAtPath: d.path)
    }

    /// Returns what was moved, so it can be undone. Replaced files go to the trash.
    static func run(_ items: [URL], into dir: URL, move: Bool, clash: Clash, control: JobControl) throws -> [Moved] {
        if !move { control.total = items.reduce(0) { $0 + size($1) } } else { control.total = Int64(items.count) }
        var done: [Moved] = []
        for s in items {
            try control.advance()
            if inside(dir, s) { throw TandemError("“\(s.lastPathComponent)” can't go into itself.") }
            var d = dir.appendingPathComponent(s.lastPathComponent), replaced: URL?
            if move, d.standardizedFileURL == s.standardizedFileURL { continue }
            if FileNames.exists(d) {
                switch clash {
                case .skip: continue
                case .replace where d.standardizedFileURL != s.standardizedFileURL:
                    // Replacing the folder that holds the original would take the original away with it.
                    if inside(s, d) { throw TandemError("“\(s.lastPathComponent)” is inside the folder it would replace. Nothing was replaced.") }
                    replaced = try Trash.put(d)
                default: d = FileNames.free(d)
                }
            }
            control.detail = s.lastPathComponent
            var problem: NSError?, inner: Error?
            // Coordination makes iCloud and other providers fetch the file first.
            NSFileCoordinator().coordinate(readingItemAt: s, options: [], error: &problem) { src in
                do {
                    if move { try FileManager.default.moveItem(at: src, to: d); try control.advance(1) }
                    else { do { try copyTree(src, d, control) } catch { try? FileManager.default.removeItem(at: d); throw error } }
                } catch { inner = error }
            }
            if let e = inner ?? problem {
                if let r = replaced, !FileNames.exists(d) { _ = try? Trash.restore(r) }
                throw e
            }
            done.append(Moved(from: s, to: d))
        }
        return done
    }
}
