import C7z
import Foundation

/// Everything that zip, tar and gz don't cover: 7z, rar, xz, disc and disk images, installers… read by 7-Zip's engine.
public final class SevenZipReader: ArchiveReader {
    public private(set) var entries: [ArchiveEntry] = []
    /// Symbolic links aren't shown, because the app's folders can't be trusted to keep them inside.
    public private(set) var hiddenLinks = 0
    public let format: String
    public let hasHiddenNames: Bool
    let canUpdate: Bool
    private let handle: OpaquePointer
    private let lock = NSLock()
    private let cleanup: URL?
    /// Path of every item, in the engine's order.
    let rawPaths: [String]
    private let paths: [String]            // the same, trimmed as shown
    private let folders: Set<Int>
    private var hardLinks: [Int: Int] = [:]   // entry → the item that has its data

    /// `cleanup` is a temporary file to delete afterwards.
    public init(url: URL, name: String? = nil, password: String? = nil, cleanup: URL? = nil, control: JobControl? = nil) throws {
        SevenZip.prepare()
        var h: OpaquePointer?
        let calls = Calls(control: control)
        let r = withExtendedLifetime(calls) { calls.with { c7z_open(url.path, name ?? url.lastPathComponent, password, $0, &h) } }
        guard r == C7Z_OK.code, let h else { throw SevenZip.error(r, url.lastPathComponent, opening: true) }
        handle = h
        format = String(cString: c7z_format(h)); hasHiddenNames = c7z_has_encrypted_names(h) != 0; canUpdate = c7z_can_update(h) != 0
        var raw: [String] = [], shown: [String] = [], dirs = Set<Int>(), list: [ArchiveEntry] = [], links: [(Int, String)] = [], skipped = 0
        let n = Int(c7z_count(h))
        raw.reserveCapacity(n)
        for i in 0..<n {
            var x = c7z_item()
            guard c7z_get(h, UInt32(i), &x) == C7Z_OK.code else { raw.append(""); shown.append(""); continue }
            let path = String(cString: x.path)
            raw.append(path)
            var p = path
            while p.hasPrefix("./") { p.removeFirst(2) }
            while p.hasSuffix("/") { p.removeLast() }
            while p.hasPrefix("/") { p.removeFirst() }
            if p.isEmpty, n == 1, x.is_dir == 0 { p = SevenZip.innerName(name ?? url.lastPathComponent) }
            shown.append(p)
            if x.is_dir != 0 { dirs.insert(i) }
            if x.is_hidden != 0 || p.isEmpty || p == "." { continue }
            if x.is_symlink != 0 { skipped += 1; continue }
            let link = String(cString: x.hard_link)
            if !link.isEmpty, x.size <= 0 { links.append((i, link)) }
            list.append(ArchiveEntry(index: i, path: p, isDirectory: x.is_dir != 0, size: max(0, x.size), packedSize: x.packed,
                                     modified: x.modified == 0 ? nil : Date(timeIntervalSince1970: x.modified), isEncrypted: x.is_encrypted != 0))
        }
        if !links.isEmpty {
            let at = Dictionary(raw.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            for (i, l) in links { if let t = at[l], t != i { hardLinks[i] = t } }
        }
        entries = list; rawPaths = raw; paths = shown; folders = dirs; hiddenLinks = skipped; self.cleanup = cleanup
    }
    deinit { c7z_close(handle); if let cleanup { try? FileManager.default.removeItem(at: cleanup) } }

    public func read(_ entry: ArchiveEntry, password: String?, _ sink: (Data) throws -> Void) throws {
        try withoutActuallyEscaping(sink) { s in
            try readAll([entry], password: password, tick: {}) { _ in .init(write: s, end: {}) }
        }
    }

    /// In one pass, because reaching one file in a solid archive means unpacking everything before it.
    public func readAll(_ list: [ArchiveEntry], password: String?, tick: @escaping () throws -> Void, _ begin: @escaping (ArchiveEntry) throws -> ArchiveOutput?) throws {
        lock.lock(); defer { lock.unlock() }
        func pass(_ part: [(item: Int, entry: ArchiveEntry)]) throws {
            let sorted = part.sorted { $0.item < $1.item }, byItem = Dictionary(sorted.map { (UInt32($0.item), $0.entry) }, uniquingKeysWith: { a, _ in a })
            let calls = Calls(control: nil)
            calls.tick = tick
            var heard = Set<UInt32>()
            calls.begin = { i in heard.insert(i); return try byItem[i].flatMap(begin) }
            calls.failed = { i, r in heard.insert(i); return SevenZip.itemError(r, byItem[i], password) }
            let r = calls.with { c7z_extract(handle, sorted.map { UInt32($0.item) }, UInt32(sorted.count), password, $0) }
            if let e = calls.problem { throw e }
            if r != C7Z_OK.code { throw SevenZip.error(r, "", opening: false) }
            // Nothing may go missing quietly.
            if let e = byItem.first(where: { !heard.contains($0.key) })?.value { throw TandemError("“\(e.name)” couldn't be unpacked. The archive is damaged or incomplete.") }
        }
        let files = list.filter { !$0.isDirectory }
        try pass(files.filter { hardLinks[$0.index] == nil }.map { ($0.index, $0) })
        for e in files { if let t = hardLinks[e.index] { try pass([(t, e)]) } }
    }

    /// The first bytes of an entry, without unpacking the rest.
    func peek(_ entry: ArchiveEntry, _ count: Int, password: String?) throws -> Data {
        struct Enough: Error {}
        var d = Data()
        do { try read(entry, password: password) { d.append($0); if d.count >= count { throw Enough() } } } catch is Enough {}
        return d
    }

    /// Writes a changed copy. What stays isn't packed again unless it shares a solid block with something removed.
    func update(to dst: URL, remove: (String) -> Bool, rename: (String) -> String, add: [(url: URL, path: String, isDirectory: Bool, size: Int64)], password: String?, share: Int64, control: JobControl) throws {
        guard canUpdate else { throw TandemError("7-Zip can open this kind of archive, but it can't change it.") }
        let added = Set(add.filter { !$0.isDirectory }.map(\.path))
        var items: [SevenZip.New] = [], dirs = Set<String>()
        for i in rawPaths.indices {
            let p = paths[i]
            if !p.isEmpty, remove(p) || added.contains(p) { continue }
            let q = p.isEmpty ? p : rename(p)
            if folders.contains(i) { dirs.insert(q) }
            items.append(.init(from: i, path: q == p ? nil : q, url: nil, isDirectory: folders.contains(i), size: 0))
        }
        for f in add where !(f.isDirectory && dirs.contains(f.path)) { items.append(.init(from: nil, path: f.path, url: f.url, isDirectory: f.isDirectory, size: f.size)) }
        lock.lock(); defer { lock.unlock() }
        // An empty archive isn't possible in every format.
        guard !items.isEmpty || format == "7z" else { throw TandemError("This is the last item in the archive. Delete the archive instead.") }
        try SevenZip.write(dst, format: format, base: handle, items, password: password, hideNames: hasHiddenNames, level: nil, share: share, control: control)
    }
}

/// Where the content of one entry goes.
public struct ArchiveOutput {
    let write: (Data) throws -> Void, end: () throws -> Void
    public init(write: @escaping (Data) throws -> Void, end: @escaping () throws -> Void) { self.write = write; self.end = end }
}

public enum SevenZip {
    /// How much memory unpacking may take. The app sets what iOS allows it.
    public static var memoryLimit: () -> UInt64 = { 1 << 32 }
    static func prepare() { c7z_set_memory_limit(memoryLimit()) }
    public static var formatCount: Int { Int(c7z_format_count()) }

    struct New { let from: Int?, path: String?, url: URL?, isDirectory: Bool, size: Int64 }

    /// "photo.tar.xz" → "photo.tar"
    static func innerName(_ name: String) -> String {
        let e = (name as NSString).pathExtension.lowercased(), base = (name as NSString).deletingPathExtension
        if ["txz", "tbz", "tbz2", "tzst", "taz", "tgz"].contains(e) { return base + ".tar" }
        return base.isEmpty || e.isEmpty ? name + ".unpacked" : base
    }

    static func write(_ dst: URL, format: String, base: OpaquePointer? = nil, _ list: [New], password: String?, hideNames: Bool = false, level: Int?, share: Int64, control: JobControl) throws {
        prepare()
        var strings: [UnsafeMutablePointer<CChar>] = []; defer { strings.forEach { free($0) } }
        func c(_ s: String) -> UnsafePointer<CChar> { let p = strdup(s)!; strings.append(p); return UnsafePointer(p) }
        let items = list.map { x -> c7z_new_item in
            var n = c7z_new_item()
            n.from = Int64(x.from ?? -1); n.path = x.path.map(c); n.file = x.url.map { c($0.path) }; n.is_dir = x.isDirectory ? 1 : 0; n.size = x.size
            if let u = x.url { n.modified = Archives.modified(u).timeIntervalSince1970; n.mode = x.isDirectory ? 0o755 : 0o644 }
            return n
        }
        let start = control.done
        let calls = Calls(control: control)
        calls.begin = { i in if let u = list[Int(i)].url { control.detail = u.lastPathComponent }; return nil }
        calls.progress = { control.setDone(start + Int64(Double(share) * Double($0) / 1000)) }
        // The larger the dictionary, the smaller the archive, but packing takes about 11 times as much memory.
        let r = calls.with { c7z_write(dst.path, format, base, items, UInt32(items.count), password, hideNames ? 1 : 0, Int32(level ?? -1), (level ?? 5) >= 9 ? 32 << 20 : 16 << 20, $0) }
        if let e = calls.problem { throw e }
        if r != C7Z_OK.code { throw error(r, dst.lastPathComponent, opening: false, writing: true) }
        control.setDone(start + share)
    }

    static func error(_ r: Int32, _ name: String, opening: Bool, writing: Bool = false) -> Error {
        switch UInt32(bitPattern: r) {
        case C7Z_NEEDS_PASSWORD.rawValue: return TandemError.needsPassword
        case C7Z_WRONG_PASSWORD.rawValue: return TandemError.wrongPassword
        case C7Z_CANCELLED.rawValue: return CancellationError()
        case C7Z_MEMORY.rawValue: return TandemError("This archive needs more memory than iOS gives an app.")
        case C7Z_DISK_FULL.rawValue: return TandemError("There isn't enough free space.")
        case C7Z_UNSUPPORTED.rawValue: return TandemError(writing ? "7-Zip can open this kind of archive, but it can't change it." : "This archive uses something 7-Zip can't read.")
        case C7Z_PART_MISSING.rawValue: return TandemError("A part of “\(name)” is missing or damaged. All parts have to be in the same folder.")
        case C7Z_NOT_ARCHIVE.rawValue: return TandemError("“\(name)” isn't an archive that can be opened, or it is damaged.")
        default: return TandemError(opening ? "“\(name)” can't be opened." : writing ? "The archive couldn't be written. A file may have changed or can't be read, or the storage is full." : "The archive is damaged or incomplete.")
        }
    }
    static func itemError(_ r: Int32, _ e: ArchiveEntry?, _ password: String?) -> Error? {
        let n = e?.name ?? ""
        switch UInt32(bitPattern: r) {
        case C7Z_ITEM_OK.rawValue: return nil
        case C7Z_ITEM_PASSWORD.rawValue: return password?.isEmpty == false ? TandemError.wrongPassword : TandemError.needsPassword
        case C7Z_ITEM_METHOD.rawValue: return TandemError("“\(n)” is packed in a way 7-Zip can't read.")
        case C7Z_ITEM_INCOMPLETE.rawValue: return TandemError("“\(n)” is incomplete. A part of the archive may be missing.")
        // Most formats can't tell a wrong password from damage.
        default: return e?.isEncrypted == true ? TandemError.wrongPassword : TandemError("“\(n)” is damaged.")
        }
    }
}

extension c7z_result_code { var code: Int32 { Int32(rawValue) } }

/// Carries Swift closures through C callbacks. The first error stops the work and is thrown afterwards.
private final class Calls {
    var begin: ((UInt32) throws -> ArchiveOutput?)?
    var failed: ((UInt32, Int32) -> Error?)?
    var progress: ((UInt64) -> Void)?
    var tick: (() throws -> Void)?
    private var output: ArchiveOutput?
    private let lock = NSLock()
    private var _problem: Error?
    var problem: Error? { lock.lock(); defer { lock.unlock() }; return _problem }
    private func fail(_ e: Error) { lock.lock(); if _problem == nil { _problem = e }; lock.unlock() }

    init(control: JobControl?) { if let control { tick = { try control.advance() } } }

    func with(_ body: (UnsafePointer<c7z_callbacks>) -> Int32) -> Int32 {
        var c = c7z_callbacks()
        c.context = Unmanaged.passUnretained(self).toOpaque()
        c.begin = { x, i in
            let me = Unmanaged<Calls>.fromOpaque(x!).takeUnretainedValue()
            if me.problem != nil { return -1 }
            do { me.output = try me.begin?(i); return me.output == nil ? (me.progress == nil ? 1 : 0) : 0 } catch { me.fail(error); return -1 }
        }
        c.write = { x, p, n in
            let me = Unmanaged<Calls>.fromOpaque(x!).takeUnretainedValue()
            do { try me.output?.write(Data(bytes: p!, count: Int(n))); return 0 } catch { me.fail(error); return 1 }
        }
        c.end = { x, i, r in
            let me = Unmanaged<Calls>.fromOpaque(x!).takeUnretainedValue()
            if let e = me.failed?(i, r) { me.fail(e) } else { do { try me.output?.end() } catch { me.fail(error) } }
            me.output = nil
        }
        c.tick = { x, n in
            let me = Unmanaged<Calls>.fromOpaque(x!).takeUnretainedValue()
            if me.problem != nil { return 1 }
            me.progress?(n)
            do { try me.tick?(); return 0 } catch { me.fail(error); return 1 }
        }
        return withExtendedLifetime(self) { body(&c) }
    }
}
