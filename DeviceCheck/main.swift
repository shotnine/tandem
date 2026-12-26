import Foundation
import TandemCore
// devicecheck <in> <out>: converts every sound to every format, then tries pictures and videos.
setvbuf(stdout, nil, _IOLBF, 0)
let dir = URL(fileURLWithPath: CommandLine.arguments[1]), out = URL(fileURLWithPath: CommandLine.arguments[2])
let all = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
let pics = all.filter { ["jpg", "png", "heic", "tiff"].contains($0.pathExtension) }, films = all.filter { ["mp4", "mov"].contains($0.pathExtension) }
for f in all where !pics.contains(f) && !films.contains(f) {
    do {
        print("SRC", f.lastPathComponent, "|", try AudioConvert.details(f).text)
        for k in AudioFormat.allCases {
            let dst = out.appendingPathComponent("\(f.lastPathComponent).\(k.rawValue).\(k.fileExtension)")
            do { let same = try AudioConvert.convert(f, to: dst, format: k); print("OUT", dst.lastPathComponent, same ? "identical" : "lossy", "|", try AudioConvert.details(dst).text) }
            catch { print("NO ", dst.lastPathComponent, error.localizedDescription) }
        }
    } catch { print("BAD", f.lastPathComponent, error.localizedDescription) }
}
let extra = out.appendingPathComponent("extra"); try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
func test(_ n: String, _ body: () async throws -> Bool) async { do { print(try await body() ? "ok  " : "FAIL", n) } catch { print("FAIL", n, error.localizedDescription) } }
let c = JobControl()
for p in pics {
    for f in ImageWork.Format.allCases {
        let heic = p.lastPathComponent + "-" + f.rawValue + "." + f.ext, dst = extra.appendingPathComponent(heic)
        await test("picture \(p.lastPathComponent) to \(f.rawValue)") { try ImageWork.convert(p, to: dst, format: f, quality: 0.9, maxSide: 0, keepInfo: true); return try ImageWork.info(dst).size == ImageWork.info(p).size }
        await test("  its details") {
            var i = try ImageWork.info(dst); i.date = Date(timeIntervalSince1970: 1_600_000_000); if f != .tiff { i.latitude = -33.5; i.longitude = 151.25 }; i.title = "Tïtle"; i.caption = "日本 text"; i.artist = "Me"; i.copyright = "(c)"; i.model = "Cam"; i.keywords = "a, b"
            do { try ImageWork.write(i, to: dst) } catch { print("     setting:", error.localizedDescription); return false }; var j = try ImageWork.info(dst)
            if i != j { print("     want", i, "\n     got ", j); return false }
            j.latitude = nil; j.longitude = nil; j.caption = ""; try ImageWork.write(j, to: dst); let k = try ImageWork.info(dst)
            if j != k { print("     want", j, "\n     got ", k); return false }
            if f != .tiff, try Data(contentsOf: dst).range(of: Data("日本".utf8)) != nil { print("     the removed caption is still in the file"); return false }
            let cl = extra.appendingPathComponent("clean-" + heic); try FileManager.default.copyItem(at: dst, to: cl); try ImageWork.write(.init(), to: cl, removeAll: true); let z = try ImageWork.info(cl)
            if !z.isClean { print("     left", z); return false }
            return true
        }
    }
    await test("  TIFF says it can't hold a place") { let d = extra.appendingPathComponent(p.lastPathComponent + "-TIFF.tiff"); var i = try ImageWork.info(d); i.latitude = 1; i.longitude = 1; do { try ImageWork.write(i, to: d); let j = try ImageWork.info(d); return j.latitude != nil } catch { return true } }
    await test("  smaller") { let d = extra.appendingPathComponent("small.jpg"); try? FileManager.default.removeItem(at: d); try ImageWork.convert(p, to: d, format: .jpeg, quality: 0.8, maxSide: 50, keepInfo: false); return try ImageWork.info(d).size.contains("50") }
}
for v in films {
    for f in VideoWork.Format.allCases { await test("video \(v.lastPathComponent) to \(f.rawValue)") { try await VideoWork.convert(v, to: extra.appendingPathComponent(v.lastPathComponent + "-" + f.id.prefix(8).filter(\.isLetter) + "\(f.hashValue & 0xff)." + f.ext), format: f, control: JobControl()); return true } }
    await test("  its details") {
        let d = extra.appendingPathComponent("tagged-" + v.lastPathComponent); try FileManager.default.copyItem(at: v, to: d)
        try await VideoWork.write(["Title": "Nëw", "Artist": "Me", "Description": "words"], to: d, control: c); let i = try await VideoWork.info(d)
        if i["Title"] != "Nëw" || i["Artist"] != "Me" || i["Description"] != "words" { print("     got", i); return false }
        do { try await VideoWork.write(i.merging(["Creation date": "2020-01-02T03:04:05Z", "Location": "+48.8584+002.2945/"]) { $1 }, to: d, control: c); print("     date and place kept:", try await VideoWork.info(d)) } catch { print("     refused:", error.localizedDescription) }
        try await VideoWork.write([:], removeAll: true, to: d, control: c); let j = try await VideoWork.info(d); if j["Title"] != nil { print("     left", j); return false }; return true
    }
}
