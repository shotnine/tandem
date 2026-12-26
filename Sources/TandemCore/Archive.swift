import Foundation

public struct ArchiveEntry: Hashable, Identifiable, Sendable {
    public let index: Int
    public let path: String          // no leading or trailing slash
    public let isDirectory: Bool
    public let size: Int64
    public let packedSize: Int64
    public let modified: Date?
    public let isEncrypted: Bool
    public var id: Int { index }
    public var name: String { (path as NSString).lastPathComponent }
}

public protocol ArchiveReader: AnyObject {
    var entries: [ArchiveEntry] { get }
    /// Streams one entry. Throws `needsPassword` / `wrongPassword` for protected entries.
    func read(_ entry: ArchiveEntry, password: String?, _ sink: (Data) throws -> Void) throws
    /// Streams several entries, in whatever order is fastest. `begin` returns where one goes, or nil to leave it out.
    func readAll(_ list: [ArchiveEntry], password: String?, tick: @escaping () throws -> Void, _ begin: @escaping (ArchiveEntry) throws -> ArchiveOutput?) throws
}
public extension ArchiveReader {
    func readAll(_ list: [ArchiveEntry], password: String?, tick: @escaping () throws -> Void, _ begin: @escaping (ArchiveEntry) throws -> ArchiveOutput?) throws {
        for e in list where !e.isDirectory { if let o = try begin(e) { try read(e, password: password, o.write); try o.end() } }
    }
}

/// What Tandem can make.
public enum ArchiveKind: String, CaseIterable, Identifiable, Sendable {
    case zip, sevenZip = "7z", tar, tarGz = "tar.gz", tarXz = "tar.xz", tarBz2 = "tar.bz2", wim, gz, xz, bz2
    public var id: String { rawValue }
    public var ext: String { rawValue }
    /// These hold one file and no folders.
    public var isSingle: Bool { [.gz, .xz, .bz2].contains(self) }
    public var hasPassword: Bool { self == .zip || self == .sevenZip }
    public var hasLevel: Bool { self != .tar && self != .wim }
}

public enum Archives {
    private static let zipLike: Set<String> = ["zip", "cbz", "ipa", "jar", "apk", "aab", "zipx", "xpi", "appx", "msix", "war", "ear", "whl", "crx", "nupkg", "vsix"]
    private static let known: Set<String> = zipLike.union([
        "tar", "tgz", "gz", "gzip", "tpz", "ova", "cbt", "7z", "cb7", "rar", "cbr", "xz", "txz", "bz2", "bzip2", "tbz", "tbz2", "lzma", "zst", "tzst", "z", "taz",
        "wim", "swm", "esd", "ppkg", "cab", "arj", "lzh", "lha", "cpio", "ar", "deb", "udeb", "rpm", "xar", "pkg", "xip", "chm", "msi", "msp", "exe", "nsis",
        "iso", "udf", "img", "dmg", "vhd", "vhdx", "avhdx", "vmdk", "vdi", "qcow", "qcow2", "squashfs", "cramfs", "simg", "ext2", "ext3", "ext4", "fat", "ntfs", "hfs", "hfsx", "apfs", "gpt", "mbr", "001",
    ])
    /// Files that a tap opens like a folder. Others, like Word documents, can still be opened with `open`.
    public static func canOpen(_ name: String) -> Bool { known.contains((name as NSString).pathExtension.lowercased()) }

    /// Any archive or image that 7-Zip knows. Compressed tars are unpacked to `scratch` first.
    /// Throws `needsPassword` when even the names are protected.
    public static func open(_ file: URL, password: String? = nil, scratch: URL = FileManager.default.temporaryDirectory, control: JobControl? = nil) throws -> ArchiveReader {
        let url = firstPart(file), name = url.lastPathComponent
        let head = try start(url)
        func temporary() -> URL { scratch.appendingPathComponent(UUID().uuidString) }
        if head.count >= 2, head[0] == 0x1f, head[1] == 0x8b {
            let tmp = temporary()
            do {
                try Zlib.gunzip(url, to: tmp)
                if let t = try? TarReader(url: tmp, deleteWhenDone: true) { return t }
                return SingleFileReader(url: tmp, name: SevenZip.innerName(name))
            } catch { try? FileManager.default.removeItem(at: tmp); throw error }
        }
        if TarReader.looksLikeTar(head) { return try TarReader(url: url) }
        if head.starts(with: [0x50, 0x4b]) || zipLike.contains(url.pathExtension.lowercased()), let z = try? ZipReader(url: url), !z.needsEngine { return z }
        let r = try SevenZipReader(url: url, password: password, control: control)
        // xz, bz2, zst… hold one file, and packages one more archive inside.
        guard r.entries.count == 1, let e = r.entries.first, !e.isDirectory, ["xz", "bzip2", "lzma", "lzma86", "zstd", "zstd2", "z", "gzip", "rpm", "ar"].contains(r.format.lowercased()) else { return r }
        let inner = (try? r.peek(e, 512, password: password)) ?? Data()
        let cpio = inner.starts(with: Data("0707".utf8)) || inner.starts(with: [0xc7, 0x71])
        guard cpio || TarReader.looksLikeTar(inner) else { return r }
        let tmp = temporary()
        do {
            try unpack(r, e, to: tmp, password: password, control: control)
            return cpio ? try SevenZipReader(url: tmp, name: "content.cpio", cleanup: tmp) : try TarReader(url: tmp, deleteWhenDone: true)
        } catch { try? FileManager.default.removeItem(at: tmp); throw error }
    }
    private static func start(_ url: URL) throws -> Data {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        return try h.read(upToCount: 512) ?? Data()
    }
    private static func unpack(_ r: ArchiveReader, _ e: ArchiveEntry, to url: URL, password: String? = nil, control: JobControl? = nil) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url); defer { try? h.close() }
        try r.read(e, password: password) { try h.write(contentsOf: $0); try control?.advance() }
    }
    /// A series opens from its first part, whichever one was chosen.
    static func firstPart(_ u: URL) -> URL {
        let n = u.lastPathComponent
        guard let m = n.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) else { return u }
        let digits = n[m].dropFirst(5).dropLast(4), first = n[..<m.lowerBound] + n[m].prefix(5) + String(repeating: "0", count: digits.count - 1) + "1" + n.suffix(4)
        let f = u.deletingLastPathComponent().appendingPathComponent(String(first))
        return FileNames.exists(f) ? f : u
    }

    /// Unpacks entries into a folder. Paths are made relative to `base` (a folder inside the archive).
    /// Existing files are never overwritten: the new one gets a number.
    public static func extract(_ reader: ArchiveReader, entries: [ArchiveEntry]? = nil, relativeTo base: String = "", into dir: URL,
                               password: String? = nil, control: JobControl = JobControl()) throws {
        let list = entries ?? reader.entries
        if control.total == 0 { control.total = list.reduce(0) { $0 + $1.size } }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func place(_ e: ArchiveEntry) -> String? {
            var p = e.path
            if !base.isEmpty, p.hasPrefix(base + "/") { p.removeFirst(base.count + 1) }
            return FileNames.safeRelative(p)
        }
        for e in list where e.isDirectory { if let r = place(e) { try control.advance(); try fm.createDirectory(at: dir.appendingPathComponent(r), withIntermediateDirectories: true) } }
        var open: (part: URL, file: FileHandle)?
        do {
            try reader.readAll(list.filter { !$0.isDirectory }, password: password, tick: { try control.advance() }) { e in
                guard let rel = place(e) else { return nil }
                let target = dir.appendingPathComponent(rel)
                control.detail = (rel as NSString).lastPathComponent
                try control.advance()
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Written under a temporary name so a failure can't leave half a file behind.
                let part = target.deletingLastPathComponent().appendingPathComponent(".tandem-\(UUID().uuidString)")
                fm.createFile(atPath: part.path, contents: nil)
                let h = try FileHandle(forWritingTo: part)
                open = (part, h)
                return ArchiveOutput(write: { try h.write(contentsOf: $0); try control.advance($0.count) }, end: {
                    try h.close()
                    if let m = e.modified { try? fm.setAttributes([.modificationDate: m], ofItemAtPath: part.path) }
                    try fm.moveItem(at: part, to: FileNames.free(target))
                    open = nil
                })
            }
        } catch { if let o = open { try? o.file.close(); try? fm.removeItem(at: o.part) }; throw error }
    }

    /// Every file and folder below the given items, with the path each gets in an archive.
    public static func collect(_ items: [URL], under prefix: String = "") -> [(url: URL, path: String, isDirectory: Bool, size: Int64)] {
        let fm = FileManager.default
        var out: [(URL, String, Bool, Int64)] = []
        func add(_ u: URL, _ path: String) {
            guard let a = FileInfo(u) else { return }
            if a.kind == .folder {
                out.append((u, path, true, 0))
                for c in ((try? fm.contentsOfDirectory(atPath: u.path)) ?? []).sorted() where c != ".DS_Store" { add(u.appendingPathComponent(c), path + "/" + c) }
            } else if a.kind == .file {
                out.append((u, path, false, a.size))
            }
        }
        for u in items { add(u, prefix.isEmpty ? u.lastPathComponent : prefix + "/" + u.lastPathComponent) }
        return out
    }

    public static func createZip(_ items: [URL], at dst: URL, password: String? = nil, level: Int = 6, control: JobControl = JobControl()) throws {
        let all = collect(items)
        control.total = all.reduce(0) { $0 + $1.size }
        try building(dst) { tmp in
            let w = try ZipWriter(url: tmp, password: password, level: level)
            for f in all {
                control.detail = f.url.lastPathComponent
                if f.isDirectory { try w.addDirectory(f.path, modified: modified(f.url)) } else { try w.addFile(f.path, from: f.url, control: control) }
            }
            try w.finish()
        }
    }

    public static func createTar(_ items: [URL], at dst: URL, gzip: Bool, control: JobControl = JobControl()) throws {
        let all = collect(items)
        control.total = all.reduce(0) { $0 + $1.size } * (gzip ? 2 : 1)
        try building(dst) { tmp in
            let raw = gzip ? tmp.appendingPathExtension("tar") : tmp
            defer { if gzip { try? FileManager.default.removeItem(at: raw) } }
            try TarWriter.write(all, to: raw, control: control)
            if gzip { try Zlib.gzip(raw, to: tmp, control: control) }
        }
    }

    public static func create(_ kind: ArchiveKind, _ items: [URL], at dst: URL, password: String? = nil, hideNames: Bool = false, level: Int = 6, control: JobControl = JobControl()) throws {
        let pw = kind.hasPassword && password?.isEmpty == false ? password : nil
        switch kind {
        case .zip: try createZip(items, at: dst, password: pw, level: level, control: control)
        case .tar, .tarGz: try createTar(items, at: dst, gzip: kind == .tarGz, control: control)
        case .tarXz, .tarBz2:
            let all = collect(items), size = all.reduce(0) { $0 + $1.size }
            control.total = size * 2
            try building(dst) { tmp in
                let raw = tmp.appendingPathExtension("tar"); defer { try? FileManager.default.removeItem(at: raw) }
                try TarWriter.write(all, to: raw, control: control)
                try pack(raw, as: kind == .tarXz ? "xz" : "bzip2", to: tmp, level: level, share: size, control: control)
            }
        case .gz, .xz, .bz2:
            guard items.count == 1, let i = FileInfo(items[0]), i.kind == .file else { throw TandemError("This format holds a single file. Choose Tar with it for more.") }
            control.total = max(1, i.size)
            try building(dst) { try pack(items[0], as: kind == .gz ? "gzip" : kind == .xz ? "xz" : "bzip2", to: $0, level: level, share: control.total, control: control) }
        case .sevenZip, .wim:
            let all = collect(items); control.total = max(1, all.reduce(0) { $0 + $1.size })
            try building(dst) { tmp in
                try SevenZip.write(tmp, format: kind == .wim ? "wim" : "7z", all.map { .init(from: nil, path: $0.path, url: $0.url, isDirectory: $0.isDirectory, size: $0.size) },
                                   password: pw, hideNames: hideNames, level: kind == .wim ? nil : level, share: control.total, control: control)
            }
        }
    }
    private static func pack(_ file: URL, as format: String, to dst: URL, level: Int?, share: Int64, control: JobControl) throws {
        try SevenZip.write(dst, format: format, [.init(from: nil, path: file.lastPathComponent, url: file, isDirectory: false, size: FileInfo(file)?.size ?? 0)], password: nil, level: level, share: share, control: control)
    }

    private enum EditWay { case zip, engine, tar(packer: String?) }
    private static func editWay(_ url: URL, _ r: ArchiveReader) -> EditWay? {
        if r is ZipReader { return .zip }
        if let s = r as? SevenZipReader {
            if s.format == "zip" { return (try? ZipReader(url: url)) != nil ? .zip : nil }
            return s.canUpdate && ["7z", "wim", "tar"].contains(s.format) ? .engine : nil
        }
        guard r is TarReader, let head = try? start(url) else { return nil }
        if TarReader.looksLikeTar(head) { return .tar(packer: nil) }
        for (magic, name) in [([0x1f, 0x8b], "gzip"), ([0x42, 0x5a, 0x68], "bzip2"), ([0xfd, 0x37, 0x7a, 0x58, 0x5a], "xz")] as [([UInt8], String)] where head.starts(with: magic) { return .tar(packer: name) }
        return nil
    }
    /// 7-Zip can write zip, 7z, tar (also as gz, bz2, xz) and wim. Everything else is read only.
    public static func canEdit(_ url: URL, _ reader: ArchiveReader) -> Bool { editWay(url, reader) != nil }

    /// Removes, renames and adds in an archive of any kind that can be written.
    public static func edit(_ url: URL, remove: (String) -> Bool = { _ in false }, rename: (String) -> String = { $0 },
                            add: [URL] = [], into folder: String = "", password: String? = nil, control: JobControl = JobControl()) throws {
        let r = try open(url, password: password, control: control)
        guard let way = editWay(url, r) else { throw TandemError("This kind of archive can be opened, but not changed.") }
        if case .zip = way { return try editZip(url, remove: remove, rename: rename, add: add, into: folder, password: password, control: control) }
        let new = collect(add, under: folder), size = max(1, r.entries.reduce(0) { $0 + $1.size } + new.reduce(0) { $0 + $1.size })
        try building(url, replacing: true) { tmp in
            switch way {
            case .zip: break
            case .engine:
                control.total = size
                let s = try r as? SevenZipReader ?? SevenZipReader(url: url, password: password)
                try s.update(to: tmp, remove: remove, rename: rename, add: new, password: password, share: size, control: control)
            case .tar(let packer):
                control.total = packer == nil ? size : size * 3
                let old = tmp.appendingPathExtension("old.tar"), changed = packer == nil ? tmp : tmp.appendingPathExtension("tar")
                defer { try? FileManager.default.removeItem(at: old); if packer != nil { try? FileManager.default.removeItem(at: changed) } }
                if packer == "gzip" { try Zlib.gunzip(url, to: old) }
                else if packer != nil { let x = try SevenZipReader(url: url); guard let e = x.entries.first else { return }; try unpack(x, e, to: old, control: control) }
                if packer != nil { control.setDone(size) }
                let s = try SevenZipReader(url: packer == nil ? url : old, name: "content.tar")
                try s.update(to: changed, remove: remove, rename: rename, add: new, password: nil, share: size, control: control)
                if let packer { try pack(changed, as: packer, to: tmp, level: nil, share: size, control: control) }
            }
        }
    }

    /// Changes a zip in place: removes, renames and adds without recompressing what stays.
    public static func editZip(_ url: URL, remove: (String) -> Bool = { _ in false }, rename: (String) -> String = { $0 },
                               add: [URL] = [], into folder: String = "", password: String? = nil, control: JobControl = JobControl()) throws {
        let r = try ZipReader(url: url)
        let new = collect(add, under: folder)
        control.total = r.entries.reduce(0) { $0 + $1.packedSize } + new.reduce(0) { $0 + $1.size }
        let replaced = Set(new.filter { !$0.isDirectory }.map(\.path))
        try building(url, replacing: true) { tmp in
            let w = try ZipWriter(url: tmp, password: password)
            var have = Set<String>()
            for e in r.entries where !remove(e.path) && !replaced.contains(e.path) {
                let p = rename(e.path)
                if have.insert(p).inserted { try w.addCopy(of: e, from: r, as: p, control: control) }
            }
            for f in new {
                if f.isDirectory { if have.insert(f.path).inserted { try w.addDirectory(f.path, modified: modified(f.url)) } }
                else { try w.addFile(f.path, from: f.url, control: control) }
            }
            try w.finish()
        }
    }

    static func modified(_ u: URL) -> Date { FileInfo(u)?.modified ?? Date() }

    /// Builds next to the destination and moves into place only when everything worked.
    public static func building(_ dst: URL, replacing: Bool = false, _ body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".tandem-\(UUID().uuidString)")
        do {
            try body(tmp)
            if FileNames.exists(dst) {
                guard replacing else { throw TandemError("“\(dst.lastPathComponent)” already exists.") }
                _ = try fm.replaceItemAt(dst, withItemAt: tmp)
            } else { try fm.moveItem(at: tmp, to: dst) }
        } catch { try? fm.removeItem(at: tmp); throw error }
    }
}

/// A plain .gz: one file with no folder structure.
final class SingleFileReader: ArchiveReader {
    let url: URL
    let entries: [ArchiveEntry]
    init(url: URL, name: String) {
        self.url = url
        let size = FileInfo(url)?.size ?? 0
        entries = [ArchiveEntry(index: 0, path: name, isDirectory: false, size: size, packedSize: size, modified: nil, isEncrypted: false)]
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    func read(_ entry: ArchiveEntry, password: String?, _ sink: (Data) throws -> Void) throws {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        while let d = try h.read(upToCount: 1 << 18), !d.isEmpty { try sink(d) }
    }
}
