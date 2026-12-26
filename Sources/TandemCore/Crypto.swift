import Foundation

// Small, dependency-free versions of the ciphers that the zip and PDF formats prescribe,
// so the same code runs (and is tested) on Linux and iOS.

public struct SHA1 {
    private var h: (UInt32, UInt32, UInt32, UInt32, UInt32) = (0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0)
    private var pending: [UInt8] = []
    private var length: UInt64 = 0
    private var w = [UInt32](repeating: 0, count: 80)
    public init() { pending.reserveCapacity(64) }

    public mutating func update<D: DataProtocol>(_ data: D) {
        for r in data.regions { r.withUnsafeBytes { feed($0) } }
    }
    private mutating func feed(_ b: UnsafeRawBufferPointer) {
        length += UInt64(b.count)
        var i = 0
        if !pending.isEmpty {
            let n = min(64 - pending.count, b.count)
            pending.append(contentsOf: b[0..<n]); i = n
            if pending.count == 64 { let p = pending; p.withUnsafeBytes { block($0.baseAddress!) }; pending.removeAll(keepingCapacity: true) }
        }
        while i + 64 <= b.count { block(b.baseAddress! + i); i += 64 }
        if i < b.count { pending.append(contentsOf: b[i...]) }
    }
    private mutating func block(_ p: UnsafeRawPointer) {
        var (a, b, c, d, e) = h
        w.withUnsafeMutableBufferPointer { w in
            for i in 0..<16 { w[i] = UInt32(bigEndian: p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)) }
            for i in 16..<80 { let x = w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]; w[i] = x << 1 | x >> 31 }
            for i in 0..<80 {
                let f: UInt32, k: UInt32
                if i < 20 { f = b & c | ~b & d; k = 0x5A827999 }
                else if i < 40 { f = b ^ c ^ d; k = 0x6ED9EBA1 }
                else if i < 60 { f = b & c | b & d | c & d; k = 0x8F1BBCDC }
                else { f = b ^ c ^ d; k = 0xCA62C1D6 }
                let t = (a << 5 | a >> 27) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = b << 30 | b >> 2; b = a; a = t
            }
        }
        h = (h.0 &+ a, h.1 &+ b, h.2 &+ c, h.3 &+ d, h.4 &+ e)
    }
    public func finish() -> [UInt8] {
        var s = self
        let bits = length * 8
        var tail: [UInt8] = [0x80]
        while (pending.count + tail.count) % 64 != 56 { tail.append(0) }
        tail += (0..<8).map { UInt8(truncatingIfNeeded: bits >> UInt64(56 - $0 * 8)) }
        s.update(tail)
        return [s.h.0, s.h.1, s.h.2, s.h.3, s.h.4].flatMap { v in [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> UInt32($0)) } }
    }
    public static func hash<D: DataProtocol>(_ d: D) -> [UInt8] { var s = SHA1(); s.update(d); return s.finish() }
}

public struct HMACSHA1 {
    private var inner = SHA1(), outer = SHA1()
    public init(key: [UInt8]) {
        var k = key.count > 64 ? SHA1.hash(key) : key
        k += [UInt8](repeating: 0, count: 64 - k.count)
        inner.update(k.map { $0 ^ 0x36 }); outer.update(k.map { $0 ^ 0x5c })
    }
    public mutating func update<D: DataProtocol>(_ d: D) { inner.update(d) }
    public func finish() -> [UInt8] { var o = outer; o.update(inner.finish()); return o.finish() }
    public static func pbkdf2(password: [UInt8], salt: [UInt8], rounds: Int, length: Int) -> [UInt8] {
        let base = HMACSHA1(key: password)
        var out: [UInt8] = [], n: UInt32 = 1
        while out.count < length {
            var m = base; m.update(salt); m.update([UInt8(n >> 24), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)])
            var u = m.finish(), t = u
            for _ in 1..<max(1, rounds) { var m = base; m.update(u); u = m.finish(); for i in 0..<20 { t[i] ^= u[i] } }
            out += t; n += 1
        }
        return Array(out.prefix(length))
    }
}

enum Hash {
    static func md5(_ input: [UInt8]) -> [UInt8] {
        let s: [UInt32] = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]
        var (a0, b0, c0, d0): (UInt32, UInt32, UInt32, UInt32) = (0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476)
        var m = input + [0x80]
        while m.count % 64 != 56 { m.append(0) }
        let bits = UInt64(input.count) * 8
        m += (0..<8).map { UInt8(truncatingIfNeeded: bits >> UInt64($0 * 8)) }
        for o in stride(from: 0, to: m.count, by: 64) {
            let w = (0..<16).map { i in (0..<4).reduce(UInt32(0)) { $0 | UInt32(m[o + i * 4 + $1]) << UInt32($1 * 8) } }
            var (a, b, c, d) = (a0, b0, c0, d0)
            for i in 0..<64 {
                var f: UInt32, g: Int
                switch i / 16 {
                case 0: f = b & c | ~b & d; g = i
                case 1: f = d & b | ~d & c; g = (5 * i + 1) % 16
                case 2: f = b ^ c ^ d; g = (3 * i + 5) % 16
                default: f = c ^ (b | ~d); g = 7 * i % 16
                }
                f = f &+ a &+ md5K[i] &+ w[g]
                a = d; d = c; c = b
                let r = s[i / 16 * 4 + i % 4]
                b = b &+ (f << r | f >> (32 - r))
            }
            a0 = a0 &+ a; b0 = b0 &+ b; c0 = c0 &+ c; d0 = d0 &+ d
        }
        return [a0, b0, c0, d0].flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32($0 * 8)) } }
    }
    private static let md5K: [UInt32] = (0..<64).map { UInt32(truncatingIfNeeded: Int64(abs(sin(Double($0 + 1))) * 4294967296)) }

    // SHA-2 constants are the leading fraction bits of roots of the first primes.
    private static let k512: [UInt64] = {
        var primes: [Int] = [], n = 2
        while primes.count < 80 { if !primes.contains(where: { n % $0 == 0 }) { primes.append(n) }; n += 1 }
        return primes.map { cubeRootFraction($0) }
    }()
    /// First 64 fraction bits of the cube root of p, by integer bisection on 256-bit products.
    private static func cubeRootFraction(_ p: Int) -> UInt64 {
        // Find the largest x < 2^67 with x^3 <= p * 2^192.
        var lo: [UInt32] = [0, 0, 0]
        for bit in stride(from: 66, through: 0, by: -1) {
            var t = lo; t[bit / 32] |= 1 << UInt32(bit % 32)
            let cube = mul(mul(t, t), t)
            var limit = [UInt32](repeating: 0, count: cube.count); limit[6] = UInt32(p)
            if !greater(cube, limit) { lo = t }
        }
        return UInt64(lo[1]) << 32 | UInt64(lo[0])
    }
    private static func mul(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var r = [UInt32](repeating: 0, count: a.count + b.count)
        for i in a.indices {
            var c: UInt64 = 0
            for j in b.indices { let v = UInt64(a[i]) * UInt64(b[j]) + UInt64(r[i + j]) + c; r[i + j] = UInt32(truncatingIfNeeded: v); c = v >> 32 }
            r[i + b.count] = UInt32(c)
        }
        return r
    }
    private static func greater(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        for i in a.indices.reversed() where a[i] != b[i] { return a[i] > b[i] }
        return false
    }

    static func sha256(_ input: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        func rr(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
        var m = input + [0x80]
        while m.count % 64 != 56 { m.append(0) }
        let bits = UInt64(input.count) * 8
        m += (0..<8).map { UInt8(truncatingIfNeeded: bits >> UInt64(56 - $0 * 8)) }
        var w = [UInt32](repeating: 0, count: 64)
        for o in stride(from: 0, to: m.count, by: 64) {
            for i in 0..<16 { let p = o + i * 4; w[i] = UInt32(m[p]) << 24 | UInt32(m[p + 1]) << 16 | UInt32(m[p + 2]) << 8 | UInt32(m[p + 3]) }
            for i in 16..<64 {
                let a = rr(w[i-15], 7) ^ rr(w[i-15], 18) ^ w[i-15] >> 3, b = rr(w[i-2], 17) ^ rr(w[i-2], 19) ^ w[i-2] >> 10
                w[i] = w[i-16] &+ a &+ w[i-7] &+ b
            }
            var v = h
            for i in 0..<64 {
                let s1 = rr(v[4], 6) ^ rr(v[4], 11) ^ rr(v[4], 25), ch = v[4] & v[5] ^ ~v[4] & v[6]
                let t1 = v[7] &+ s1 &+ ch &+ UInt32(k512[i] >> 32) &+ w[i]
                let s0 = rr(v[0], 2) ^ rr(v[0], 13) ^ rr(v[0], 22), mj = v[0] & v[1] ^ v[0] & v[2] ^ v[1] & v[2]
                v[7] = v[6]; v[6] = v[5]; v[5] = v[4]; v[4] = v[3] &+ t1; v[3] = v[2]; v[2] = v[1]; v[1] = v[0]; v[0] = t1 &+ s0 &+ mj
            }
            for i in 0..<8 { h[i] = h[i] &+ v[i] }
        }
        return h.flatMap { v in [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> UInt32($0)) } }
    }

    static func sha512(_ input: [UInt8], is384: Bool = false) -> [UInt8] {
        var h: [UInt64] = is384
            ? [0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939, 0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4]
            : [0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1, 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179]
        func rr(_ x: UInt64, _ n: UInt64) -> UInt64 { x >> n | x << (64 - n) }
        var m = input + [0x80]
        while m.count % 128 != 120 { m.append(0) }
        let bits = UInt64(input.count) * 8
        m += (0..<8).map { UInt8(truncatingIfNeeded: bits >> UInt64(56 - $0 * 8)) }
        var w = [UInt64](repeating: 0, count: 80)
        for o in stride(from: 0, to: m.count, by: 128) {
            for i in 0..<16 { var x: UInt64 = 0; for j in 0..<8 { x = x << 8 | UInt64(m[o + i * 8 + j]) }; w[i] = x }
            for i in 16..<80 {
                let a = rr(w[i-15], 1) ^ rr(w[i-15], 8) ^ w[i-15] >> 7, b = rr(w[i-2], 19) ^ rr(w[i-2], 61) ^ w[i-2] >> 6
                w[i] = w[i-16] &+ a &+ w[i-7] &+ b
            }
            var v = h
            for i in 0..<80 {
                let s1 = rr(v[4], 14) ^ rr(v[4], 18) ^ rr(v[4], 41), ch = v[4] & v[5] ^ ~v[4] & v[6]
                let t1 = v[7] &+ s1 &+ ch &+ k512[i] &+ w[i]
                let s0 = rr(v[0], 28) ^ rr(v[0], 34) ^ rr(v[0], 39), mj = v[0] & v[1] ^ v[0] & v[2] ^ v[1] & v[2]
                v[7] = v[6]; v[6] = v[5]; v[5] = v[4]; v[4] = v[3] &+ t1; v[3] = v[2]; v[2] = v[1]; v[1] = v[0]; v[0] = t1 &+ s0 &+ mj
            }
            for i in 0..<8 { h[i] = h[i] &+ v[i] }
        }
        let out = h.flatMap { v in (0..<8).map { UInt8(truncatingIfNeeded: v >> UInt64(56 - $0 * 8)) } }
        return is384 ? Array(out.prefix(48)) : out
    }
}

struct RC4 {
    private var s = (0..<256).map { UInt8($0) }, i = 0, j = 0
    init(key: [UInt8]) {
        var j = 0
        for i in 0..<256 { j = (j + Int(s[i]) + Int(key[i % key.count])) & 255; s.swapAt(i, j) }
    }
    mutating func apply(_ d: [UInt8]) -> [UInt8] {
        var out = d
        for n in out.indices { i = (i + 1) & 255; j = (j + Int(s[i])) & 255; s.swapAt(i, j); out[n] ^= s[(Int(s[i]) + Int(s[j])) & 255] }
        return out
    }
}

struct AES {
    private static let tables: (sbox: [UInt8], inv: [UInt8], te: [UInt32], td: [UInt32]) = {
        var sbox = [UInt8](repeating: 0, count: 256), inv = sbox
        var p: UInt8 = 1, q: UInt8 = 1
        repeat {
            p = p ^ p << 1 ^ (p & 0x80 != 0 ? 0x1b : 0)
            q ^= q << 1; q ^= q << 2; q ^= q << 4; if q & 0x80 != 0 { q ^= 0x09 }
            func r(_ n: UInt8) -> UInt8 { q << n | q >> (8 - n) }
            sbox[Int(p)] = q ^ r(1) ^ r(2) ^ r(3) ^ r(4) ^ 0x63
        } while p != 1
        sbox[0] = 0x63
        for i in 0..<256 { inv[Int(sbox[i])] = UInt8(i) }
        func m(_ a: UInt8, _ b: UInt8) -> UInt32 {
            var a = a, b = b, r: UInt8 = 0
            while b != 0 { if b & 1 != 0 { r ^= a }; a = a << 1 ^ (a & 0x80 != 0 ? 0x1b : 0); b >>= 1 }
            return UInt32(r)
        }
        let te = (0..<256).map { i in let s = sbox[i]; return m(s, 2) << 24 | UInt32(s) << 16 | UInt32(s) << 8 | m(s, 3) }
        let td = (0..<256).map { i in let s = inv[i]; return m(s, 14) << 24 | m(s, 9) << 16 | m(s, 13) << 8 | m(s, 11) }
        return (sbox, inv, te, td)
    }()
    private let ek: [UInt32], dk: [UInt32], rounds: Int
    private let sbox: [UInt8], inv: [UInt8], te: [UInt32], td: [UInt32]

    init(key: [UInt8]) {
        let t = AES.tables; sbox = t.sbox; inv = t.inv; te = t.te; td = t.td
        let nk = key.count / 4; rounds = nk + 6
        var w = (0..<nk).map { UInt32(key[$0 * 4]) << 24 | UInt32(key[$0 * 4 + 1]) << 16 | UInt32(key[$0 * 4 + 2]) << 8 | UInt32(key[$0 * 4 + 3]) }
        func sub(_ x: UInt32) -> UInt32 { UInt32(t.sbox[Int(x >> 24)]) << 24 | UInt32(t.sbox[Int(x >> 16 & 255)]) << 16 | UInt32(t.sbox[Int(x >> 8 & 255)]) << 8 | UInt32(t.sbox[Int(x & 255)]) }
        var rcon: UInt32 = 1
        for i in nk..<(4 * (rounds + 1)) {
            var x = w[i - 1]
            if i % nk == 0 { x = sub(x << 8 | x >> 24) ^ rcon << 24; rcon = rcon << 1 ^ (rcon & 0x80 != 0 ? 0x11b : 0) } else if nk > 6 && i % nk == 4 { x = sub(x) }
            w.append(w[i - nk] ^ x)
        }
        ek = w
        // Decryption keys, reversed and mixed, so both directions use table lookups.
        var d: [UInt32] = []
        for r in stride(from: rounds, through: 0, by: -1) {
            for c in 0..<4 {
                let x = w[r * 4 + c]
                if r == 0 || r == rounds { d.append(x); continue }
                func v(_ s: UInt32, _ rot: UInt32) -> UInt32 { let y = t.td[Int(t.sbox[Int(x >> s & 255)])]; return rot == 0 ? y : y >> rot | y << (32 - rot) }
                d.append(v(24, 0) ^ v(16, 8) ^ v(8, 16) ^ v(0, 24))
            }
        }
        dk = d
    }

    private func crypt(_ p: UnsafeMutablePointer<UInt8>, _ k: [UInt32], _ t: [UInt32], _ s: [UInt8], _ dir: Int) {
        k.withUnsafeBufferPointer { k in t.withUnsafeBufferPointer { t in s.withUnsafeBufferPointer { s in
            var a: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
            func load(_ i: Int) -> UInt32 { UInt32(p[i]) << 24 | UInt32(p[i + 1]) << 16 | UInt32(p[i + 2]) << 8 | UInt32(p[i + 3]) }
            a = (load(0) ^ k[0], load(4) ^ k[1], load(8) ^ k[2], load(12) ^ k[3])
            @inline(__always) func ror(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
            @inline(__always) func mix(_ w: UInt32, _ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 {
                t[Int(w >> 24)] ^ ror(t[Int(x >> 16 & 255)], 8) ^ ror(t[Int(y >> 8 & 255)], 16) ^ ror(t[Int(z & 255)], 24)
            }
            @inline(__always) func last(_ w: UInt32, _ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 {
                UInt32(s[Int(w >> 24)]) << 24 | UInt32(s[Int(x >> 16 & 255)]) << 16 | UInt32(s[Int(y >> 8 & 255)]) << 8 | UInt32(s[Int(z & 255)])
            }
            for r in 1..<rounds {
                let o = r * 4
                a = dir > 0
                    ? (mix(a.0, a.1, a.2, a.3) ^ k[o], mix(a.1, a.2, a.3, a.0) ^ k[o + 1], mix(a.2, a.3, a.0, a.1) ^ k[o + 2], mix(a.3, a.0, a.1, a.2) ^ k[o + 3])
                    : (mix(a.0, a.3, a.2, a.1) ^ k[o], mix(a.1, a.0, a.3, a.2) ^ k[o + 1], mix(a.2, a.1, a.0, a.3) ^ k[o + 2], mix(a.3, a.2, a.1, a.0) ^ k[o + 3])
            }
            let o = rounds * 4
            a = dir > 0
                ? (last(a.0, a.1, a.2, a.3) ^ k[o], last(a.1, a.2, a.3, a.0) ^ k[o + 1], last(a.2, a.3, a.0, a.1) ^ k[o + 2], last(a.3, a.0, a.1, a.2) ^ k[o + 3])
                : (last(a.0, a.3, a.2, a.1) ^ k[o], last(a.1, a.0, a.3, a.2) ^ k[o + 1], last(a.2, a.1, a.0, a.3) ^ k[o + 2], last(a.3, a.2, a.1, a.0) ^ k[o + 3])
            func store(_ x: UInt32, _ i: Int) { p[i] = UInt8(x >> 24); p[i + 1] = UInt8(x >> 16 & 255); p[i + 2] = UInt8(x >> 8 & 255); p[i + 3] = UInt8(x & 255) }
            store(a.0, 0); store(a.1, 4); store(a.2, 8); store(a.3, 12)
        } } }
    }
    func encrypt(_ p: UnsafeMutablePointer<UInt8>) { crypt(p, ek, te, sbox, 1) }
    func decrypt(_ p: UnsafeMutablePointer<UInt8>) { crypt(p, dk, td, inv, -1) }

    func cbcEncrypt(_ d: [UInt8], iv: [UInt8], pad: Bool) -> [UInt8] {
        var out = d
        if pad { let n = 16 - d.count % 16; out += [UInt8](repeating: UInt8(n), count: n) }
        var prev = iv
        out.withUnsafeMutableBufferPointer { b in
            for o in stride(from: 0, to: b.count, by: 16) {
                for i in 0..<16 { b[o + i] ^= prev[i] }
                encrypt(b.baseAddress! + o)
                for i in 0..<16 { prev[i] = b[o + i] }
            }
        }
        return out
    }
    func cbcDecrypt(_ d: [UInt8], iv: [UInt8], unpad: Bool) -> [UInt8] {
        var out = Array(d.prefix(d.count / 16 * 16)), prev = iv
        out.withUnsafeMutableBufferPointer { b in
            var cur = [UInt8](repeating: 0, count: 16)
            for o in stride(from: 0, to: b.count, by: 16) {
                for i in 0..<16 { cur[i] = b[o + i] }
                decrypt(b.baseAddress! + o)
                for i in 0..<16 { b[o + i] ^= prev[i] }
                swap(&prev, &cur)
            }
        }
        if unpad, let n = out.last, n >= 1, n <= 16, out.count >= Int(n) { out.removeLast(Int(n)) }
        return out
    }
}

/// AES in the counter mode WinZip uses (little-endian counter starting at 1).
struct ZipCTR {
    private let aes: AES
    private var counter: UInt64 = 0, pad = [UInt8](repeating: 0, count: 16), used = 16
    init(key: [UInt8]) { aes = AES(key: key) }
    mutating func apply(_ d: inout Data) {
        d.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            for i in 0..<raw.count {
                if used == 16 {
                    counter += 1
                    for j in 0..<16 { pad[j] = j < 8 ? UInt8(truncatingIfNeeded: counter >> UInt64(j * 8)) : 0 }
                    pad.withUnsafeMutableBufferPointer { aes.encrypt($0.baseAddress!) }
                    used = 0
                }
                raw[i] ^= pad[used]; used += 1
            }
        }
    }
}

func randomBytes(_ n: Int) -> [UInt8] {
    var g = SystemRandomNumberGenerator()
    return (0..<n).map { _ in UInt8.random(in: 0...255, using: &g) }
}
