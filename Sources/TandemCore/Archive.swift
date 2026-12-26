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
}

public enum Archives {
    public static func canOpen(_ name: String) -> Bool {
        let n = name.lowercased()
        return [".zip", ".cbz", ".epub", ".ipa", ".jar", ".apk", ".tar", ".tgz", ".tar.gz", ".gz"].contains { n.hasSuffix($0) }
    }
    /// Opens a zip, tar, tar.gz or gz. Compressed tars are unpacked to `scratch` first.
    public static func open(_ url: URL, scratch: URL = FileManager.default.temporaryDirectory) throws -> ArchiveReader {
        let h = try FileHandle(forReadingFrom: url)
        let head = try h.read(upToCount: 512) ?? Data()
        try h.close()
        if head.count >= 2, head[0] == 0x1f, head[1] == 0x8b {
            let tmp = scratch.appendingPathComponent(UUID().uuidString)
            do {
                try Zlib.gunzip(url, to: tmp)
                if let t = try? TarReader(url: tmp, deleteWhenDone: true) { return t }
                var name = url.lastPathComponent
                if name.lowercased().hasSuffix(".gz") { name = String(name.dropLast(3)) }
                return SingleFileReader(url: tmp, name: name)
            } catch { try? FileManager.default.removeItem(at: tmp); throw error }
        }
        if TarReader.looksLikeTar(head) { return try TarReader(url: url) }
        return try ZipReader(url: url)
    }

    /// Unpacks entries into a folder. Paths are made relative to `base` (a folder inside the archive).
    /// Existing files are never overwritten: the new one gets a number.
    public static func extract(_ reader: ArchiveReader, entries: [ArchiveEntry]? = nil, relativeTo base: String = "", into dir: URL,
                               password: String? = nil, control: JobControl = JobControl()) throws {
        let list = entries ?? reader.entries
        if control.total == 0 { control.total = list.reduce(0) { $0 + $1.size } }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for e in list {
            var p = e.path
            if !base.isEmpty, p.hasPrefix(base + "/") { p.removeFirst(base.count + 1) }
            guard let rel = FileNames.safeRelative(p) else { continue }
            let target = dir.appendingPathComponent(rel)
            control.detail = (rel as NSString).lastPathComponent
            try control.advance()
            if e.isDirectory { try fm.createDirectory(at: target, withIntermediateDirectories: true); continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Written under a temporary name so a failure can't leave half a file behind.
            let part = target.deletingLastPathComponent().appendingPathComponent(".tandem-\(UUID().uuidString)")
            fm.createFile(atPath: part.path, contents: nil)
            do {
                let h = try FileHandle(forWritingTo: part)
                do { try reader.read(e, password: password) { try h.write(contentsOf: $0); try control.advance($0.count) } } catch { try? h.close(); throw error }
                try h.close()
                if let m = e.modified { try? fm.setAttributes([.modificationDate: m], ofItemAtPath: part.path) }
                try fm.moveItem(at: part, to: FileNames.free(target))
            } catch { try? fm.removeItem(at: part); throw error }
        }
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
