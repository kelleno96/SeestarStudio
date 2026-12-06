import SwiftUI
import AppKit
import StudioCore

/// One complete look. `Theme` exposes the palette in use; Settings switches between them.
typealias RGB = (Double, Double, Double)

struct ThemePalette: Identifiable {
    let id: String
    let label: String
    var bg, panel, card, stroke, accent, warm, good, bad, muted, faint, fg: Color
    /// Card corners: soft and modern for Studio, near-square for the retro palette.
    var cornerRadius: CGFloat
    /// All-sky chart map colours (background render and legend).
    var chartClear, chartBlocked, chartUnknown: RGB

    static let studio = ThemePalette(
        id: "studio", label: "Studio",
        bg: Color(red: 0.035, green: 0.045, blue: 0.07),
        panel: Color(red: 0.07, green: 0.085, blue: 0.12),
        card: Color(red: 0.09, green: 0.105, blue: 0.145),
        stroke: .white.opacity(0.08),
        accent: Color(red: 0.36, green: 0.78, blue: 0.95),
        warm: Color(red: 1.0, green: 0.55, blue: 0.42),
        good: Color(red: 0.42, green: 0.85, blue: 0.55),
        bad: Color(red: 1.0, green: 0.42, blue: 0.42),
        muted: .white.opacity(0.55),
        faint: .white.opacity(0.35),
        fg: .white,
        cornerRadius: 14,
        chartClear: (0.16, 0.30, 0.48), chartBlocked: (0.45, 0.20, 0.16), chartUnknown: (0.22, 0.22, 0.22))

    /// Night vision: pure black, red only, square corners — kind to eyes adapted to the dark.
    /// good/bad are told apart by brightness, as on any red-only display.
    static let night = ThemePalette(
        id: "night", label: "Night vision",
        bg: .black,
        panel: Color(red: 0.05, green: 0.0, blue: 0.0),
        card: Color(red: 0.09, green: 0.005, blue: 0.005),
        stroke: .red.opacity(0.22),
        accent: Color(red: 0.95, green: 0.15, blue: 0.15),
        warm: Color(red: 1.0, green: 0.35, blue: 0.22),
        good: Color(red: 1.0, green: 0.45, blue: 0.38),
        bad: Color(red: 0.62, green: 0.05, blue: 0.05),
        muted: .red.opacity(0.6),
        faint: .red.opacity(0.38),
        fg: Color(red: 1.0, green: 0.45, blue: 0.4),
        cornerRadius: 3,
        chartClear: (0.30, 0.05, 0.05), chartBlocked: (0.08, 0.0, 0.0), chartUnknown: (0.16, 0.09, 0.09))

    static let all: [ThemePalette] = [.studio, .night]
}

// Palettes are immutable constants; identity is the whole story.
extension ThemePalette: Hashable {
    static func == (l: ThemePalette, r: ThemePalette) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

@MainActor @Observable
final class ThemeStore {
    static let shared = ThemeStore()
    var palette: ThemePalette
    private init() {
        palette = ThemePalette.all.first { $0.id == UserDefaults.standard.string(forKey: "uiTheme") } ?? .studio
    }
    func select(_ p: ThemePalette) {
        palette = p
        UserDefaults.standard.set(p.id, forKey: "uiTheme")
    }
}

@MainActor
enum Theme {
    static var palette: ThemePalette { ThemeStore.shared.palette }
    static var bg: Color { palette.bg }
    static var panel: Color { palette.panel }
    static var card: Color { palette.card }
    static var stroke: Color { palette.stroke }
    static var accent: Color { palette.accent }
    static var warm: Color { palette.warm }
    static var good: Color { palette.good }
    static var bad: Color { palette.bad }
    static var muted: Color { palette.muted }
    static var faint: Color { palette.faint }
    static var fg: Color { palette.fg }
    static var cornerRadius: CGFloat { palette.cornerRadius }
}

/// Strips the system sidebar material and default text colour in night-vision mode so the window
/// is pure black with red everywhere. Studio keeps the standard translucent sidebar.
struct NightSkin: ViewModifier {
    func body(content: Content) -> some View {
        if Theme.palette.id == "night" {
            content.scrollContentBackground(.hidden)
                .background(Theme.bg)
                .foregroundStyle(Theme.fg)
        } else {
            content
        }
    }
}

/// Rebuilds its content when the theme changes. Every view reads `Theme` directly, which SwiftUI
/// can't track, so a new identity is the honest way to pick up the new palette; app state lives
/// in the environment and survives the rebuild.
struct ThemeHost<Content: View>: View {
    @State private var store = ThemeStore.shared
    @ViewBuilder var content: Content
    var body: some View { content.id(store.palette.id) }
}

extension View {
    func card(padding: CGFloat = 14) -> some View {
        self.padding(padding)
            .background(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).stroke(Theme.stroke))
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
