import SwiftUI
import StudioCore
import Observation

struct Annotation: Identifiable {
    let id = UUID()
    var x: Double, y: Double        // display pixel coords (top-left origin) in the rendered preview
    var rx: Double, ry: Double      // ellipse radii in px
    var angle: Double
    var label: String
    var kind: Kind
    enum Kind { case deepSky, star }
}

@MainActor @Observable
final class StudioModel {
    let stack: StackRecord
    var loading = true
    var loadMessage = "Loading master…"
    var error: String?
    var recipe = EditRecipe() { didSet { if recipe != oldValue { scheduleRender(); scheduleSave() } } }
    var rendered: CGImage?
    var before: CGImage?
    private var beforeGeometryKey = -1   // geometry hash the `before` layer was rendered with
    var rendering = false
    var histogram: [[Int]] = []
    /// Luminance histogram of the image entering the stretch stage, shown in the stretch tool.
    var stretchHistogram: [[Int]] = []
    var report = ProcessInfoReport()
    var solution: PlateSolution?
    var solving = false
    var solveMessage: String?
    var showAnnotations = false
    var compare = false
    var split: Double = 0.5
    var annotations: [Annotation] = []
    var exportProgress: String?
    var masterSize: (Int, Int) = (0, 0)
    private var master: StudioCore.Image?
    private var header = FITSHeader()
    private var proxy: StudioPipeline?
    private var pending = false
    private var saveTask: Task<Void, Never>?
    private var proxyScale = 1.0

    init(stack: StackRecord) {
        self.stack = stack
        if let d = try? Data(contentsOf: recipeURL), let r = try? JSONDecoder().decode(EditRecipe.self, from: d) { recipe = r }
        load()
    }

    var recipeURL: URL {
        stack.kind == .seestar
        ? stack.folder.appendingPathComponent(stack.fits.deletingPathExtension().lastPathComponent + ".edit.json")
        : stack.folder.appendingPathComponent("edit.json")
    }

    func load() {
        let url = stack.fits
        Task.detached(priority: .userInitiated) {
            do {
                var (img, hdr) = try FITS.read(url)
                // Seestar's own stacks are stored as 16-bit, already stretched a little — still fine as input.
                if img.channels == 1, let pat = hdr.bayerPattern { img = GPU.shared.debayer(img, pattern: pat) }
                let proxyImg = img   // full resolution: the interactive pipeline caches per stage, so sliders stay responsive
                let scale = Double(proxyImg.width) / Double(img.width)
                let wcs = WCS(header: hdr)
                await MainActor.run {
                    self.master = img; self.header = hdr; self.proxyScale = scale
                    self.masterSize = (img.width, img.height)
                    self.proxy = StudioPipeline(source: proxyImg, header: hdr, solution: nil, scale: scale)
                    self.loading = false
                    self.scheduleRender()
                }
                // Plate solution for colour calibration & annotations (in the background).
                await MainActor.run { self.solving = true; self.solveMessage = "Identifying stars…" }
                var sol: PlateSolution? = nil
                if let w = wcs { sol = PlateSolver.solution(for: img, wcs: w) }
                if sol == nil { sol = try? PlateSolver.solve(img, hint: hdr) }
                await MainActor.run {
                    self.solving = false
                    self.solution = sol
                    self.solveMessage = sol.map { String(format: "Solved: %d stars, %.1f″ RMS", $0.matchedStars, $0.rmsArcsec) } ?? "Couldn't plate-solve this image"
                    if let s = sol, let px = self.proxy {
                        self.proxy = StudioPipeline(source: px.source, header: hdr, solution: s, scale: scale)
                        self.scheduleRender()
                    }
                    self.updateAnnotations()
                }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; self.loading = false }
            }
        }
    }

    func scheduleRender() {
        guard let p = proxy else { return }
        if rendering { pending = true; return }
        rendering = true
        let r = recipe
        let bkey = beforeGeometryKey
        Task.detached(priority: .userInitiated) {
            let out = p.render(r)
            let cg = ImageExport.cgImage(out)
            let hist = Tone.histogram(out, bins: 128)
            let stretchHist = Tone.histogram(p.stretchInput(r).luminance(), bins: 256)
            // Rebuild the compare "before" layer only when its geometry (crop/flip/rotation) changes.
            let gk = Self.geometryKey(r)
            let beforeCG = gk == bkey ? nil : ImageExport.cgImage(Stretch.auto(p.geometryRender(r)))
            await MainActor.run {
                self.rendered = cg
                self.histogram = hist
                self.stretchHistogram = stretchHist
                self.report = p.report
                if let beforeCG { self.before = beforeCG; self.beforeGeometryKey = gk }
                self.rendering = false
                self.updateAnnotations()
                if self.pending { self.pending = false; self.scheduleRender() }
            }
        }
    }

    nonisolated static func geometryKey(_ r: EditRecipe) -> Int {
        var h = Hasher()
        h.combine(r.rotation); h.combine(r.flipHorizontal); h.combine(r.crop)
        return h.finalize()
    }

    func scheduleSave() {
        saveTask?.cancel()
        let r = recipe, url = recipeURL
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            if Task.isCancelled { return }
            if let d = try? JSONEncoder().encode(r) { try? d.write(to: url) }
        }
    }

    func reset() { recipe = EditRecipe() }

    // MARK: Annotations

    func updateAnnotations() {
        guard let sol = solution, let cg = rendered else { annotations = []; return }
        let wcs = sol.wcs
        let (mw, mh) = masterSize
        let crop = recipe.crop ?? PixelRect(x: 0, y: 0, width: mw, height: mh)
        let s = proxyScale
        let cw = Double(crop.width) * s, ch = Double(crop.height) * s
        // Map master file-order pixel → display coordinates of the rendered image.
        func toDisplay(_ x: Double, _ y: Double) -> (Double, Double)? {
            var px = (x - Double(crop.x)) * s, py = (y - Double(crop.y)) * s
            guard px >= 0, py >= 0, px < cw, py < ch else { return nil }
            if recipe.flipHorizontal { px = cw - 1 - px }
            switch ((recipe.rotation % 360) + 360) % 360 {
            case 90: return (py, cw - 1 - px)
            case 180: return (cw - 1 - px, ch - 1 - py)
            case 270: return (ch - 1 - py, px)
            default: return (px, py)
            }
        }
        _ = cg
        var out = [Annotation]()
        let center = wcs.pixelToSky(Double(mw) / 2, Double(mh) / 2)
        let radius = Double(max(mw, mh)) * wcs.pixelScale / 3600 * 0.75
        for o in Catalogs.shared.deepSky(near: center, radius: radius) {
            guard let (x, y) = wcs.skyToPixel(o.coord), let (dx, dy) = toDisplay(x, y) else { continue }
            let a = (o.a ?? 1) * 60 / wcs.pixelScale * s / 2, b = (o.b ?? o.a ?? 1) * 60 / wcs.pixelScale * s / 2
            if a < 3 && o.M == nil && (o.m ?? 99) > 13 { continue }
            out.append(Annotation(x: dx, y: dy, rx: max(6, a), ry: max(6, b), angle: o.pa ?? 0, label: o.label, kind: .deepSky))
        }
        for st in Catalogs.shared.stars(near: center, radius: radius, maxMagnitude: 7.5, limit: 60) {
            guard let name = Catalogs.shared.starNames[st.hip] ?? (st.vt < 6 ? String(format: "mag %.1f", st.v) : nil),
                  let (x, y) = wcs.skyToPixel(SkyCoord(ra: st.ra, dec: st.dec)), let (dx, dy) = toDisplay(x, y) else { continue }
            out.append(Annotation(x: dx, y: dy, rx: 8, ry: 8, angle: 0, label: name, kind: .star))
        }
        annotations = out
    }

    // MARK: Export

    func export(format: ExportFormat, to url: URL, fullResolution: Bool = true) {
        guard let master else { return }
        exportProgress = "Rendering full resolution…"
        let r = recipe, hdr = header, sol = solution
        Task.detached(priority: .userInitiated) {
            do {
                if format == .fits32 {
                    let p = StudioPipeline(source: master, header: hdr, solution: sol, scale: 1)
                    let img = p.renderLinear(r)
                    try ImageExport.export(img, header: hdr, format: .fits32, to: url)
                } else {
                    let p = StudioPipeline(source: master, header: hdr, solution: sol, scale: 1)
                    let img = p.render(r)
                    try ImageExport.export(img, format: format, to: url)
                }
                await MainActor.run { self.exportProgress = nil; NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } catch {
                await MainActor.run { self.exportProgress = nil; self.error = "Export failed: \(error.localizedDescription)" }
            }
        }
    }
}
