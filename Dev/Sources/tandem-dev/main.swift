import Foundation
import TandemCore

// tandem-dev <command> <arguments…>
let a = Array(CommandLine.arguments.dropFirst())
func u(_ s: String) -> URL { URL(fileURLWithPath: s) }
func opt(_ s: String?) -> String? { s == nil || s == "-" ? nil : s }
do {
    switch a.first ?? "" {
    case "zip": try Archives.createZip(a.dropFirst(3).map(u), at: u(a[1]), password: opt(a[2]))
    case "tar": try Archives.createTar(a.dropFirst(2).map(u), at: u(a[1]), gzip: a[1].hasSuffix("gz"))
    case "list": for e in try Archives.open(u(a[1])).entries { print(e.path, e.isDirectory ? "dir" : "\(e.size)", e.isEncrypted ? "enc" : "") }
    case "extract": try Archives.extract(try Archives.open(u(a[1])), into: u(a[2]), password: opt(a.count > 3 ? a[3] : nil))
    case "zipedit":   // archive removePrefix from to add…
        try Archives.editZip(u(a[1]), remove: { $0.hasPrefix(a[2]) }, rename: { $0.replacingOccurrences(of: a[3], with: a[4]) }, add: a.dropFirst(5).map(u), into: "added")
    default: throw TandemError("unknown command")
    }
} catch { FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8)); exit(1) }
