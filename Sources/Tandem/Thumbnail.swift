import QuickLookThumbnailing
import SwiftUI
import UIKit

struct Thumbnail: View {
    let item: Item, side: CGFloat
    @State private var image: UIImage?
    private static let cache: NSCache<NSString, UIImage> = { let c = NSCache<NSString, UIImage>(); c.countLimit = 600; return c }()
    private var key: String { "\(item.id)|\(item.modified?.timeIntervalSince1970 ?? 0)|\(side)" }
    private var wanted: Bool { item.url != nil && [.image, .video, .pdf, .audio, .model].contains(item.kind) }
    var body: some View {
        ZStack {
            if let image { Image(uiImage: image).resizable().scaledToFill().frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: side / 6)) }
            else {
                RoundedRectangle(cornerRadius: side / 5).fill(item.color.opacity(0.15))
                Image(systemName: item.symbol).font(.system(size: side * 0.45)).foregroundStyle(item.color)
            }
        }.frame(width: side, height: side).accessibilityHidden(true)
        .task(id: key) {
            image = Thumbnail.cache.object(forKey: key as NSString)
            guard image == nil, wanted, let u = item.url else { return }
            if item.kind == .model {
                guard item.size < 30_000_000 else { return }
                let s = side
                if let i = await ModelPainter.shared.picture(u, side: s * 3) { image = i; Thumbnail.cache.setObject(i, forKey: key as NSString) }
                return
            }
            let r = QLThumbnailGenerator.Request(fileAt: u, size: CGSize(width: side, height: side), scale: 3, representationTypes: .thumbnail)
            if let t = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: r) { image = t.uiImage; Thumbnail.cache.setObject(t.uiImage, forKey: key as NSString) }
        }
    }
}
struct ShareSheet: UIViewControllerRepresentable {
    let items: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}
