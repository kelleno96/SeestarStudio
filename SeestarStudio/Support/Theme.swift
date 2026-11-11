import SwiftUI
import AppKit
import StudioCore

enum Theme {
    static let bg = Color(red: 0.035, green: 0.045, blue: 0.07)
    static let panel = Color(red: 0.07, green: 0.085, blue: 0.12)
    static let card = Color(red: 0.09, green: 0.105, blue: 0.145)
    static let stroke = Color.white.opacity(0.08)
    static let accent = Color(red: 0.36, green: 0.78, blue: 0.95)
    static let warm = Color(red: 1.0, green: 0.55, blue: 0.42)
    static let good = Color(red: 0.42, green: 0.85, blue: 0.55)
    static let bad = Color(red: 1.0, green: 0.42, blue: 0.42)
    static let muted = Color.white.opacity(0.55)
    static let faint = Color.white.opacity(0.35)
}

extension View {
    func card(padding: CGFloat = 14) -> some View {
        self.padding(padding)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))
    }
}

enum Fmt {
    static func duration(_ s: Double) -> String {
        if s <= 0 { return "—" }
        let m = Int(s / 60), h = m / 60
        if h > 0 { return "\(h)h \(m % 60)m" }
        if m > 0 { return "\(m)m \(Int(s) % 60)s" }
        return "\(Int(s))s"
    }
    static func bytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
    static func night(_ s: String) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: s) else { return s }
        let o = DateFormatter(); o.dateFormat = "EEE, MMM d"
        return "Night of " + o.string(from: d)
    }
    static func shortDate(_ d: Date) -> String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        return f.string(from: d)
    }
    static func time(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
}

/// Async, cached image loading for thumbnails and previews.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, NSImage>()
    init() { cache.countLimit = 600 }

    func image(_ url: URL, maxPixel: Int) async -> NSImage? {
        let key = "\(url.path)#\(maxPixel)" as NSString
        if let i = cache.object(forKey: key) { return i }
        let img: NSImage? = await Task.detached(priority: .utility) {
            if ["fit", "fits"].contains(url.pathExtension.lowercased()) {
                guard let (im, _) = try? FITS.read(url) else { return nil }
                var small = im.downsampled(maxEdge: maxPixel)
                if small.channels == 1, let pat = try? FITS.readHeader(url).bayerPattern {
                    small = GPU.shared.debayer(im, pattern: pat).downsampled(maxEdge: maxPixel)
                }
                guard let cg = ImageExport.cgImage(Stretch.auto(small)) else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            guard let cg = ImageExport.loadCGImage(url, maxPixel: maxPixel) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let i = img { cache.setObject(i, forKey: key) }
        return img
    }

    func invalidate(_ url: URL) {
        for m in [200, 400, 600, 800, 1200, 1600] { cache.removeObject(forKey: "\(url.path)#\(m)" as NSString) }
    }
}

struct AsyncThumb: View {
    let url: URL?
    var maxPixel = 400
    var contentMode: ContentMode = .fill
    @State private var image: NSImage?

    var body: some View {
        // The rectangle defines the layout size; the (possibly much larger) filled image is an overlay that
        // can't affect layout or hit-testing. Clipping alone only hides overflow visually — the overflowing
        // image would still capture hovers and clicks over neighbouring views.
        Rectangle()
            .fill(LinearGradient(colors: [Theme.panel, Theme.card], startPoint: .top, endPoint: .bottom))
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: contentMode)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                } else {
                    Image(systemName: "sparkles").font(.title2).foregroundStyle(Theme.faint)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .task(id: url) {
            guard let url else { image = nil; return }
            let i = await ImageCache.shared.image(url, maxPixel: maxPixel)
            withAnimation(.easeOut(duration: 0.2)) { image = i }
        }
    }
}

struct StatPill: View {
    let icon: String
    let text: String
    var tint: Color = Theme.muted
    var body: some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.medium))
            .lineLimit(1).fixedSize()
            .foregroundStyle(tint)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(Color.white.opacity(0.06)))
    }
}

struct FilterBadge: View {
    let filter: String
    var body: some View {
        Text(filter == "LP" ? "LP dual-band" : (filter == "IRCUT" ? "IR-cut" : filter))
            .font(.caption2.weight(.semibold))
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(filter == "LP" ? Theme.warm.opacity(0.22) : Theme.accent.opacity(0.18)))
            .foregroundStyle(filter == "LP" ? Theme.warm : Theme.accent)
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.title3.weight(.semibold))
            if let subtitle { Text(subtitle).font(.callout).foregroundStyle(Theme.muted) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct EmptyState: View {
    let icon: String
    let title: String
    let message: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 44, weight: .light)).foregroundStyle(Theme.accent.opacity(0.8))
            Text(title).font(.title2.weight(.semibold))
            Text(message).multilineTextAlignment(.center).foregroundStyle(Theme.muted).frame(maxWidth: 420)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
