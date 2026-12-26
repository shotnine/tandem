import Foundation
import CZ

enum ZFormat: Int32 { case raw = -15, zlib = 15, gzip = 31 }

/// Streaming inflate.
final class Inflater {
    private var z = z_stream()
    private(set) var finished = false
    init(_ format: ZFormat) throws {
        guard inflateInit2_(&z, format.rawValue, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw TandemError("Couldn't start unpacking.") }
    }
    deinit { inflateEnd(&z) }
    /// Returns how many input bytes were used.
    @discardableResult
    func feed(_ data: Data, _ sink: (Data) throws -> Void) throws -> Int {
        if finished || data.isEmpty { return 0 }
        var used = 0
        var out = [UInt8](repeating: 0, count: 1 << 17)
        try data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            z.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: UInt8.self).baseAddress!)
            z.avail_in = uInt(src.count)
            repeat {
                let n: Int = try out.withUnsafeMutableBufferPointer { b in
                    z.next_out = b.baseAddress; z.avail_out = uInt(b.count)
                    let r = inflate(&z, Z_NO_FLUSH)
                    if r == Z_STREAM_END { finished = true } else if r != Z_OK && r != Z_BUF_ERROR { throw TandemError("The compressed data is damaged.") }
                    return b.count - Int(z.avail_out)
                }
                if n > 0 { try sink(Data(out[0..<n])) }
            } while !finished && (z.avail_in > 0 || z.avail_out == 0)
            used = src.count - Int(z.avail_in)
        }
        return used
    }
}

/// Streaming deflate.
final class Deflater {
    private var z = z_stream()
    init(_ format: ZFormat, level: Int = 6) throws {
        guard deflateInit2_(&z, Int32(level), Z_DEFLATED, format.rawValue, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw TandemError("Couldn't start compressing.") }
    }
    deinit { deflateEnd(&z) }
    func reset() { deflateReset(&z) }
    func feed(_ data: Data, end: Bool = false, _ sink: (Data) throws -> Void) throws {
        if data.isEmpty && !end { return }
        var out = [UInt8](repeating: 0, count: min(1 << 17, data.count + 4096))
        var input = [UInt8](data)
        if input.isEmpty { input = [0] }
        try input.withUnsafeMutableBufferPointer { src in
            z.next_in = src.baseAddress; z.avail_in = uInt(data.count)
            repeat {
                let n = out.withUnsafeMutableBufferPointer { b -> Int in
                    z.next_out = b.baseAddress; z.avail_out = uInt(b.count)
                    deflate(&z, end ? Z_FINISH : Z_NO_FLUSH)
                    return b.count - Int(z.avail_out)
                }
                if n > 0 { try sink(Data(out[0..<n])) }
            } while z.avail_out == 0
        }
    }
}

public enum Zlib {
    static func crc(_ seed: UInt32, _ data: Data) -> UInt32 {
        data.isEmpty ? seed : data.withUnsafeBytes { UInt32(truncatingIfNeeded: crc32(uLong(seed), $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))) }
    }
    static func deflated(_ d: Data, level: Int = 6) throws -> Data {
        var out = Data(); try Deflater(.zlib, level: level).feed(d, end: true) { out.append($0) }; return out
    }
    /// Inflates PDF stream data; damaged tails give back what could be read.
    static func inflated(_ d: Data) throws -> Data {
        var out = Data()
        let z = try Inflater(.zlib)
        do { try z.feed(d) { out.append($0) } } catch { if out.isEmpty { out = try rawInflated(d.dropFirst(2)) } }
        return out
    }
    private static func rawInflated(_ d: Data) throws -> Data {
        var out = Data(); try Inflater(.raw).feed(Data(d)) { out.append($0) }; return out
    }
    public static func gunzip(_ src: URL, to dst: URL, control: JobControl? = nil) throws {
        let i = try FileHandle(forReadingFrom: src); defer { try? i.close() }
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let o = try FileHandle(forWritingTo: dst); defer { try? o.close() }
        var z = try Inflater(.gzip), any = false
        while var d = try i.read(upToCount: 1 << 18), !d.isEmpty {
            try control?.advance(d.count)
            while !d.isEmpty {   // a .gz may hold several members one after another
                if z.finished { if d.first != 0x1f { d = Data(); break }; z = try Inflater(.gzip) }
                let n = try z.feed(d) { try o.write(contentsOf: $0) }
                any = true; d = Data(d.dropFirst(n))
            }
        }
        if !any || !z.finished { throw TandemError("The .gz file is incomplete.") }
    }
    public static func gzip(_ src: URL, to dst: URL, control: JobControl? = nil) throws {
        let i = try FileHandle(forReadingFrom: src); defer { try? i.close() }
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let o = try FileHandle(forWritingTo: dst); defer { try? o.close() }
        let z = try Deflater(.gzip)
        while let d = try i.read(upToCount: 1 << 18), !d.isEmpty { try control?.advance(d.count); try z.feed(d) { try o.write(contentsOf: $0) } }
        try z.feed(Data(), end: true) { try o.write(contentsOf: $0) }
    }
}
