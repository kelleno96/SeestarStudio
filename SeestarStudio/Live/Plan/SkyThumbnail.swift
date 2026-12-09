import SwiftUI
import StudioCore

/// DSS colour cut-outs of the sky (CDS hips2fits), cached on disk: what an object actually looks like, at a
/// field the Seestar frame can be drawn on. Only catalogue coordinates go to the server.
actor SkyCutouts {
    static let shared = SkyCutouts()
    private let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SeestarStudio/Cutouts", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private var memory: [String: CGImage] = [:]
    private var inFlight: [String: Task<CGImage?, Never>] = [:]
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    static func key(_ c: SkyCoord, fov: Double, px: Int) -> String {
        String(format: "%.3f_%+.3f_%.2f_%d", c.ra, c.dec, fov, px)
    }

    /// A square `px`-pixel picture `fov` degrees across, north up, east left.
    func image(_ c: SkyCoord, fov: Double, px: Int) async -> CGImage? {
        let k = Self.key(c, fov: fov, px: px)
        if let m = memory[k] { return m }
        if let t = inFlight[k] { return await t.value }
        let file = dir.appendingPathComponent(k + ".jpg")
        let t = Task<CGImage?, Never> {
            if let img = Self.decode(try? Data(contentsOf: file)) { return img }
            await self.acquire()
            defer { Task { await self.release() } }
            var u = URLComponents(string: "https://alasky.cds.unistra.fr/hips-image-services/hips2fits")!
            u.queryItems = [.init(name: "hips", value: "CDS/P/DSS2/color"), .init(name: "width", value: "\(px)"),
                            .init(name: "height", value: "\(px)"), .init(name: "fov", value: String(format: "%.4f", fov)),
                            .init(name: "projection", value: "TAN"), .init(name: "coordsys", value: "icrs"),
                            .init(name: "ra", value: String(format: "%.5f", c.ra)), .init(name: "dec", value: String(format: "%.5f", c.dec)),
                            .init(name: "format", value: "jpg")]
            var req = URLRequest(url: u.url!, timeoutInterval: 30)
            req.setValue("SeestarStudio/1.0", forHTTPHeaderField: "User-Agent")
            guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
                  let img = Self.decode(d) else { return nil }
            try? d.write(to: file, options: .atomic)
            return img
        }
        inFlight[k] = t
        let img = await t.value
        inFlight[k] = nil
        if let img { memory[k] = img; if memory.count > 400 { memory.removeAll() } }
        return img
    }

    private func acquire() async {
        if running < 4 { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }

    nonisolated static func decode(_ d: Data?) -> CGImage? {
        guard let d, let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// A field that shows the object whole with room around it, never narrower than a Seestar frame.
    static func fov(for size: Double?) -> Double {
        min(4, max(1.5, (size ?? 0) / 60 * 1.5))
    }
}

/// The cut-out, tinted for night vision, with a soft placeholder while it loads.
struct SkyCutoutView: View {
    let coord: SkyCoord
    var fov: Double
    var px = 160

    @State private var image: CGImage?
    @State private var failed = false
    var night: Bool { Theme.palette.id == "night" }

    var body: some View {
        ZStack {
            Rectangle().fill(RadialGradient(colors: [Theme.panel, Theme.bg], center: .center, startRadius: 0, endRadius: 80))
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
                    .grayscale(night ? 1 : 0).colorMultiply(night ? Color(red: 1, green: 0.25, blue: 0.2) : .white)
                    .transition(.opacity)
            } else {
                Image(systemName: failed ? "wifi.slash" : "sparkle").font(.caption).foregroundStyle(Theme.faint)
            }
        }
        .task(id: SkyCutouts.key(coord, fov: fov, px: px)) {
            let img = await SkyCutouts.shared.image(coord, fov: fov, px: px)
            withAnimation(.easeOut(duration: 0.25)) { image = img; failed = img == nil }
        }
    }
}
