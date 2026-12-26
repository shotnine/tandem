import Foundation

/// An error with a sentence the user can read.
public struct TandemError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }

    public static let wrongPassword = TandemError("That password doesn't open this file.")
    public static let needsPassword = TandemError("This file is protected with a password.")
}

/// Progress and cancellation for one long job. Safe to share between threads.
public final class JobControl: @unchecked Sendable {
    private let lock = NSLock()
    private var _done: Int64 = 0, _total: Int64 = 0, _cancelled = false, _detail = ""
    public init(total: Int64 = 0) { _total = total }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    public var total: Int64 { get { locked { _total } } set { locked { _total = newValue } } }
    public var done: Int64 { locked { _done } }
    public var detail: String { get { locked { _detail } } set { locked { _detail = newValue } } }
    public var isCancelled: Bool { locked { _cancelled } }
    public var fraction: Double { locked { _total > 0 ? min(1, Double(_done) / Double(_total)) : 0 } }
    public func cancel() { locked { _cancelled = true } }
    public func setFraction(_ f: Double) { locked { if _total <= 0 { _total = 1000 }; _done = Int64(f * Double(_total)) } }
    func setDone(_ n: Int64) { locked { _done = max(_done, n) } }
    /// Counts work and throws once the job is cancelled.
    public func advance(_ n: Int = 0) throws {
        if locked({ _done += Int64(n); return _cancelled }) { throw CancellationError() }
    }
}

extension Data {
    func u16(_ o: Int) -> Int { let i = startIndex + o; return Int(self[i]) | Int(self[i + 1]) << 8 }
    func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
    func u64(_ o: Int) -> Int { Int(truncatingIfNeeded: UInt64(u32(o)) | UInt64(u32(o + 4)) << 32) }
    func be16(_ o: Int) -> Int { let i = startIndex + o; return Int(self[i]) << 8 | Int(self[i + 1]) }
    func be24(_ o: Int) -> Int { be16(o) << 8 | Int(self[startIndex + o + 2]) }
    func be32(_ o: Int) -> Int { be16(o) << 16 | be16(o + 2) }
    func be64(_ o: Int) -> Int { Int(truncatingIfNeeded: UInt64(be32(o)) << 32 | UInt64(be32(o + 4))) }
    /// A copy of a range, indexed from zero.
    func sub(_ o: Int, _ n: Int) -> Data { Data(self[(startIndex + o)..<(startIndex + o + n)]) }
    mutating func add16(_ v: Int) { append(UInt8(v & 255)); append(UInt8(v >> 8 & 255)) }
    mutating func add32(_ v: Int) { add16(v & 0xffff); add16(v >> 16 & 0xffff) }
    mutating func add64(_ v: Int) { add32(v & 0xffff_ffff); add32(v >> 32 & 0xffff_ffff) }
    mutating func addBE32(_ v: Int) { for s in [24, 16, 8, 0] { append(UInt8(v >> s & 255)) } }
    var latin1: String { String(String.UnicodeScalarView(map { Unicode.Scalar($0) })) }
}

extension String {
    /// Bytes of a string made with `latin1`; characters above 255 become "?".
    var latin1Data: Data { Data(unicodeScalars.map { $0.value < 256 ? UInt8($0.value) : 63 }) }
}

extension FileHandle {
    func readExactly(_ n: Int) throws -> Data {
        var out = Data()
        while out.count < n {
            guard let d = try read(upToCount: n - out.count), !d.isEmpty else { throw TandemError("The file ends too early. It may be damaged or incomplete.") }
            out.append(d)
        }
        return out
    }
}

/// Kind, size and date of a file, without Foundation's slow owner-name lookup.
public struct FileInfo: Sendable {
    public enum Kind: Sendable { case file, folder, link, other }
    public let kind: Kind, size: Int64, modified: Date, created: Date
    public init?(_ url: URL, followLinks: Bool = false) {
        var s = stat()
        guard (followLinks ? stat(url.path, &s) : lstat(url.path, &s)) == 0 else { return nil }
        switch s.st_mode & S_IFMT { case S_IFREG: kind = .file; case S_IFDIR: kind = .folder; case S_IFLNK: kind = .link; default: kind = .other }
        size = Int64(s.st_size)
        #if canImport(Darwin)
        modified = Date(timeIntervalSince1970: Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)
        created = Date(timeIntervalSince1970: Double(s.st_birthtimespec.tv_sec))
        #else
        modified = Date(timeIntervalSince1970: Double(s.st_mtim.tv_sec) + Double(s.st_mtim.tv_nsec) / 1e9)
        created = modified
        #endif
    }
}

public enum FileNames {
    /// "Song.flac" → "Song 2.flac" when the name is taken.
    public static func free(_ url: URL) -> URL {
        if !exists(url) { return url }
        let ext = compoundExtension(url.lastPathComponent)
        let base = ext.isEmpty ? url.lastPathComponent : String(url.lastPathComponent.dropLast(ext.count + 1))
        let dir = url.deletingLastPathComponent()
        for n in 2... {
            let u = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            if !exists(u) { return u }
        }
        return url
    }
    /// True for anything at the path, including a link that points nowhere.
    public static func exists(_ url: URL) -> Bool {
        FileInfo(url) != nil
    }
    public static func compoundExtension(_ name: String) -> String {
        if let r = name.range(of: #"\.(tar\.(gz|xz|bz2|zst|lzma|z)|part\d+\.rar|[a-z0-9]{1,4}\.001)$"#, options: [.regularExpression, .caseInsensitive]), r.lowerBound > name.startIndex { return String(name[r].dropFirst()) }
        let e = (name as NSString).pathExtension
        return name.hasPrefix(".") && name.filter({ $0 == "." }).count == 1 ? "" : e
    }
    public static func withoutExtension(_ name: String) -> String {
        let e = compoundExtension(name)
        return e.isEmpty ? name : String(name.dropLast(e.count + 1))
    }
    /// Turns a path from an archive into one that can't leave the destination folder.
    public static func safeRelative(_ path: String) -> String? {
        let parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init).filter { $0 != "." && !$0.isEmpty }
        if parts.isEmpty || parts.contains("..") || parts.contains(where: { $0.contains("\0") }) { return nil }
        return parts.joined(separator: "/")
    }
}
