import Foundation

/// A 3D model from an .stl file, with its measurements. STL has no units; most programs mean millimetres.
public struct STLMesh: Sendable {
    /// Nine numbers per triangle: three corners with x, y, z.
    public private(set) var points: [Float] = []
    public private(set) var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
    public private(set) var area = 0.0
    /// Only when the surface is closed, because an open one has no inside.
    public private(set) var volume: Double?
    public private(set) var name = ""
    public var triangleCount: Int { points.count / 9 }
    public var size: SIMD3<Float> { high - low }

    public init(url: URL) throws {
        if let i = FileInfo(url, followLinks: true), i.size > 700_000_000 { throw TandemError("This model is too large to show.") }
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }
    public init(data: Data) throws {
        let d = data.startIndex == 0 ? data : Data(data)
        // Some binary files begin with "solid" too, so the length decides.
        let count = d.count >= 84 ? d.u32(80) : -1
        if count > 0, d.count >= 84 + count * 50, d.count == 84 + count * 50 || !d.starts(with: Data("solid".utf8)) {
            points.reserveCapacity(count * 9)
            d.withUnsafeBytes { b in
                for t in 0..<count { for k in 0..<9 { points.append(Float(bitPattern: UInt32(littleEndian: b.loadUnaligned(fromByteOffset: 84 + t * 50 + 12 + k * 4, as: UInt32.self)))) } }
            }
            name = String(decoding: d.prefix(80).prefix { $0 >= 32 && $0 < 127 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        } else { try readText(d) }
        guard !points.isEmpty else { throw TandemError("There are no surfaces in this STL file, or it is damaged.") }
        guard points.allSatisfy(\.isFinite) else { throw TandemError("This STL file is damaged.") }
        measure()
    }

    private mutating func readText(_ d: Data) throws {
        var bytes = [UInt8](d); bytes.append(0)
        var out: [Float] = [], title = ""
        try bytes.withUnsafeBufferPointer { b in
            let p = UnsafeRawPointer(b.baseAddress!).assumingMemoryBound(to: CChar.self), n = b.count - 1
            var i = 0
            func space(_ c: UInt8) -> Bool { c == 32 || (9...13).contains(c) }
            func word() -> Range<Int>? { while i < n, space(b[i]) { i += 1 }; let s = i; while i < n, !space(b[i]) { i += 1 }; return s == i ? nil : s..<i }
            func same(_ r: Range<Int>, _ w: StaticString) -> Bool {
                r.count == w.utf8CodeUnitCount && r.indices.allSatisfy { b[$0] | 32 == w.utf8Start[$0 - r.lowerBound] }
            }
            guard let first = word(), same(first, "solid") else { throw TandemError("This isn't an STL file.") }
            let line = i; while i < n, b[i] != 10, b[i] != 13 { i += 1 }
            title = String(decoding: b[line..<i], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            var corners = 0, open = false
            while let w = word() {
                if same(w, "vertex") {
                    for _ in 0..<3 {
                        var end: UnsafeMutablePointer<CChar>?
                        let v = strtof(p + i, &end), next = end.map { UnsafePointer($0) - p } ?? i
                        guard next > i, next <= n else { throw TandemError("This STL file is damaged.") }
                        out.append(v); i = next
                    }
                    corners += 1
                } else if same(w, "facet") { open = true
                } else if same(w, "endfacet") {
                    guard corners == 3 else { throw TandemError("This STL file is damaged.") }
                    corners = 0; open = false
                }
            }
            guard corners == 0, !open else { throw TandemError("This STL file is incomplete.") }
        }
        points = out; name = title
    }

    private mutating func measure() {
        points.withUnsafeBufferPointer { p in
            for i in stride(from: 0, to: p.count, by: 3) { let v = SIMD3(p[i], p[i + 1], p[i + 2]); low = pointwiseMin(low, v); high = pointwiseMax(high, v) }
            let c = SIMD3<Double>(low + (high - low) / 2)
            var a = 0.0, six = 0.0, sum = SIMD3<Double>.zero
            func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> { SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x) }
            for i in stride(from: 0, to: p.count, by: 9) {
                let u = SIMD3(Double(p[i]), Double(p[i + 1]), Double(p[i + 2])) - c, v = SIMD3(Double(p[i + 3]), Double(p[i + 4]), Double(p[i + 5])) - c, w = SIMD3(Double(p[i + 6]), Double(p[i + 7]), Double(p[i + 8])) - c
                let n = cross(v - u, w - u)
                a += (n * n).sum().squareRoot() / 2; sum += n / 2; six += (u * cross(v, w)).sum()
            }
            area = a
            // The faces of a closed body point equally in all directions.
            volume = a > 0 && (sum * sum).sum().squareRoot() < a * 1e-4 && abs(six) > 0 ? abs(six) / 6 : nil
        }
    }
}
