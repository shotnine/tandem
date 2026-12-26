import Foundation

/// Opens (all standard password schemes) and applies (AES-256) PDF protection.
final class PDFCrypt {
    enum Method { case none, rc4, aes128, aes256 }
    private(set) var key: [UInt8] = []
    private(set) var streams = Method.rc4, strings = Method.rc4
    private(set) var isOwner = false
    private(set) var permissions = -1
    let encryptMetadata: Bool

    private static let pad: [UInt8] = [0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08, 0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A]

    init(dict e: [String: PDFObj], id: Data, password: String?, resolve: (PDFObj?) -> PDFObj) throws {
        guard resolve(e["Filter"]).name == "Standard" else { throw TandemError("This PDF uses a protection system that Tandem can't open.") }
        let v = resolve(e["V"]).int ?? 0, r = resolve(e["R"]).int ?? 2
        let o = [UInt8](resolve(e["O"]).string ?? Data()), u = [UInt8](resolve(e["U"]).string ?? Data())
        permissions = resolve(e["P"]).int ?? -1
        encryptMetadata = resolve(e["EncryptMetadata"]).bool ?? true
        var bits = resolve(e["Length"]).int ?? 40
        if bits < 40 { bits *= 8 }
        if v == 1 { bits = 40 }
        guard (40...256).contains(bits), [1, 2, 4, 5].contains(v) else { throw TandemError("This PDF uses a protection system that Tandem can't open.") }
        if v >= 4 {
            let cf = resolve(e["CF"]).dict ?? [:]
            func method(_ k: String) -> Method {
                let n = resolve(e[k]).name ?? "Identity"
                guard n != "Identity", let f = resolve(cf[n]).dict else { return .none }
                switch resolve(f["CFM"]).name { case "V2": return .rc4; case "AESV2": return .aes128; case "AESV3": return .aes256; default: return .none }
            }
            streams = method("StmF"); strings = method("StrF")
            if v == 4 { bits = 128 }
        }
        guard o.count >= 32, u.count >= 32 else { throw TandemError("This PDF's protection data is damaged.") }

        for attempt in [password ?? "", ""] {
            if v == 5 {
                guard o.count >= 48, u.count >= 48 else { throw TandemError("This PDF's protection data is damaged.") }
                let pw = Array(attempt.precomposedStringWithCompatibilityMapping.utf8.prefix(127))
                let uu = Array(u[0..<48])
                func h(_ salt: ArraySlice<UInt8>, _ extra: [UInt8]) -> [UInt8] { r >= 6 ? PDFCrypt.hash6(pw, Array(salt), extra) : Hash.sha256(pw + salt + extra) }
                let zero = [UInt8](repeating: 0, count: 16)
                if h(o[32..<40], uu) == Array(o[0..<32]), let oe = resolve(e["OE"]).string, oe.count >= 32 {
                    key = AES(key: h(o[40..<48], uu)).cbcDecrypt([UInt8](oe.prefix(32)), iv: zero, unpad: false); isOwner = true; return
                }
                if h(u[32..<40], []) == Array(u[0..<32]), let ue = resolve(e["UE"]).string, ue.count >= 32 {
                    key = AES(key: h(u[40..<48], [])).cbcDecrypt([UInt8](ue.prefix(32)), iv: zero, unpad: false); return
                }
                continue
            }
            let n = bits / 8, pw = [UInt8](attempt.latin1Data)
            func padded(_ p: [UInt8]) -> [UInt8] { Array((p + PDFCrypt.pad).prefix(32)) }
            func userKey(_ p: [UInt8]) -> [UInt8] {
                let pv = UInt32(truncatingIfNeeded: permissions)
                var m = padded(p) + o[0..<32] + (0..<4).map { UInt8(truncatingIfNeeded: pv >> UInt32($0 * 8)) } + [UInt8](id)
                if r >= 4 && !encryptMetadata { m += [255, 255, 255, 255] }
                var k = Hash.md5(m)
                if r >= 3 { for _ in 0..<50 { k = Hash.md5(Array(k[0..<n])) } }
                return Array(k[0..<n])
            }
            func check(_ k: [UInt8]) -> Bool {
                if r == 2 { var c = RC4(key: k); return c.apply(PDFCrypt.pad) == Array(u[0..<32]) }
                var x = Hash.md5(PDFCrypt.pad + [UInt8](id))
                for i in 0..<20 { var c = RC4(key: k.map { $0 ^ UInt8(i) }); x = c.apply(x) }
                return x == Array(u[0..<16])
            }
            // As the owner's password: it unlocks the user's one.
            var ok = Hash.md5(padded(pw))
            if r >= 3 { for _ in 0..<50 { ok = Hash.md5(ok) } }
            ok = Array(ok[0..<n])
            var up = Array(o[0..<32])
            for i in stride(from: r == 2 ? 0 : 19, through: 0, by: -1) { var c = RC4(key: ok.map { $0 ^ UInt8(i) }); up = c.apply(up) }
            if check(userKey(up)) { key = userKey(up); isOwner = true; return }
            if check(userKey(pw)) { key = userKey(pw); return }
        }
        throw password == nil || password == "" ? TandemError.needsPassword : TandemError.wrongPassword
    }

    func decrypt(_ d: Data, object: Int, generation: Int, method: Method) -> Data {
        if method == .none { return d }
        let b = [UInt8](d)
        if method == .aes256 { return b.count < 32 ? Data() : Data(AES(key: key).cbcDecrypt(Array(b[16...]), iv: Array(b[0..<16]), unpad: true)) }
        var k = key + [UInt8(object & 255), UInt8(object >> 8 & 255), UInt8(object >> 16 & 255), UInt8(generation & 255), UInt8(generation >> 8 & 255)]
        if method == .aes128 { k += [0x73, 0x41, 0x6C, 0x54] }
        k = Array(Hash.md5(k).prefix(min(16, key.count + 5)))
        if method == .rc4 { var c = RC4(key: k); return Data(c.apply(b)) }
        return b.count < 32 ? Data() : Data(AES(key: k).cbcDecrypt(Array(b[16...]), iv: Array(b[0..<16]), unpad: true))
    }

    /// The hardened hash of PDF 2.0.
    private static func hash6(_ pw: [UInt8], _ salt: [UInt8], _ extra: [UInt8]) -> [UInt8] {
        var k = Hash.sha256(pw + salt + extra), i = 0
        while true {
            let one = pw + k + extra
            var k1: [UInt8] = []; k1.reserveCapacity(one.count * 64)
            for _ in 0..<64 { k1 += one }
            let e = AES(key: Array(k[0..<16])).cbcEncrypt(k1, iv: Array(k[16..<32]), pad: false)
            switch e[0..<16].reduce(0, { $0 + Int($1) }) % 3 { case 0: k = Hash.sha256(e); case 1: k = Hash.sha512(e, is384: true); default: k = Hash.sha512(e) }
            i += 1
            if i >= 64, Int(e.last!) <= i - 32 { return Array(k[0..<32]) }
        }
    }

    // MARK: Applying protection

    static func make(user: String, owner: String, permissions: Int) -> (key: [UInt8], dict: [String: PDFObj]) {
        let key = randomBytes(32), zero = [UInt8](repeating: 0, count: 16)
        func pw(_ s: String) -> [UInt8] { Array(s.precomposedStringWithCompatibilityMapping.utf8.prefix(127)) }
        let us = randomBytes(16), os = randomBytes(16)
        let u = hash6(pw(user), Array(us[0..<8]), []) + us
        let ue = AES(key: hash6(pw(user), Array(us[8...]), [])).cbcEncrypt(key, iv: zero, pad: false)
        let o = hash6(pw(owner), Array(os[0..<8]), u) + os
        let oe = AES(key: hash6(pw(owner), Array(os[8...]), u)).cbcEncrypt(key, iv: zero, pad: false)
        let p = UInt32(truncatingIfNeeded: permissions)
        var perms = (0..<4).map { UInt8(truncatingIfNeeded: p >> UInt32($0 * 8)) } + [255, 255, 255, 255, 0x54, 0x61, 0x64, 0x62] + randomBytes(4)
        perms.withUnsafeMutableBufferPointer { AES(key: key).encrypt($0.baseAddress!) }
        return (key, ["Filter": .name("Standard"), "V": .int(5), "R": .int(6), "Length": .int(256), "P": .int(Int(Int32(bitPattern: p))),
                      "U": .string(Data(u)), "UE": .string(Data(ue)), "O": .string(Data(o)), "OE": .string(Data(oe)), "Perms": .string(Data(perms)),
                      "CF": .dict(["StdCF": .dict(["CFM": .name("AESV3"), "AuthEvent": .name("DocOpen"), "Length": .int(32)])]),
                      "StmF": .name("StdCF"), "StrF": .name("StdCF")])
    }
}
