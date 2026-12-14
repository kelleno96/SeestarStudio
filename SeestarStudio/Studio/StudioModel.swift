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
    /// The recipe `rendered` was made from (it lags `recipe` while a render runs).
    private(set) var renderedRecipe: EditRecipe?
    /// Cropping on the image: the picture shows uncropped, with `cropDraft` drawn over it until Done.
    var cropEditing = false {
        didSet { guard cropEditing != oldValue else { return }; if cropEditing { cropDraft = recipe.crop }; scheduleRender() }
    }
    var cropDraft: PixelRect?
    /// Display width ÷ height the crop is held to while dragging (nil = free).
    var cropAspect: Double?
    /// Show a fine grid while the straighten slider moves.
    var straightening = false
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
        let r = displayRecipe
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
                self.renderedRecipe = r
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
        h.combine(r.rotation); h.combine(r.flipHorizontal); h.combine(r.angle); h.combine(r.crop)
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

    func reset() { cropEditing = false; recipe = EditRecipe() }

    // MARK: Framing

    /// Turn the shown picture by the straighten change a render hasn't caught up with yet, so the slider
    /// feels live (the render replaces it).
    var previewRotation: Double {
        guard let rr = renderedRecipe, rr.flipHorizontal == recipe.flipHorizontal, rr.rotation == recipe.rotation else { return 0 }
        return (recipe.flipHorizontal ? -1 : 1) * (recipe.angle - rr.angle)
    }

    /// The crop handles, once the uncropped picture is on screen.
    var cropOverlay: CropOverlay? {
        guard cropEditing, let rr = renderedRecipe, rr.crop == nil, rr.rotation == recipe.rotation,
              rr.flipHorizontal == recipe.flipHorizontal, rr.angle == recipe.angle else { return nil }
        return CropOverlay(rect: cropDisplayRect, aspect: cropAspect,
                           isValid: { [weak self] r in self?.cropIsValid(r) ?? false },
                           onChange: { [weak self] r in self?.setCrop(display: r) })
    }

    /// What gets rendered: the recipe, uncropped while the crop is being edited on the image.
    var displayRecipe: EditRecipe { var r = recipe; if cropEditing { r.crop = nil }; return r }

    private var quarter: Int { ((recipe.rotation % 360) + 360) % 360 }

    /// The straightened master's size, and its size as displayed (after quarter turns).
    var straightSize: (w: Double, h: Double) { (Double(masterSize.0), Double(masterSize.1)) }
    var displayFullSize: CGSize {
        let (w, h) = straightSize
        return quarter == 90 || quarter == 270 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    /// Straightened data point → display point of the uncropped, oriented picture (continuous coords).
    func toDisplay(_ p: CGPoint) -> CGPoint {
        let (w, h) = straightSize
        var x = Double(p.x), y = Double(p.y)
        if recipe.flipHorizontal { x = w - x }
        switch quarter {
        case 90: return CGPoint(x: h - y, y: x)
        case 180: return CGPoint(x: w - x, y: h - y)
        case 270: return CGPoint(x: y, y: w - x)
        default: return CGPoint(x: x, y: y)
        }
    }

    func fromDisplay(_ p: CGPoint) -> CGPoint {
        let (w, h) = straightSize
        let X = Double(p.x), Y = Double(p.y)
        var x: Double, y: Double
        switch quarter {
        case 90: (x, y) = (Y, h - X)
        case 180: (x, y) = (w - X, h - Y)
        case 270: (x, y) = (w - Y, X)
        default: (x, y) = (X, Y)
        }
        if recipe.flipHorizontal { x = w - x }
        return CGPoint(x: x, y: y)
    }

    func toDisplay(_ r: PixelRect) -> CGRect {
        let a = toDisplay(CGPoint(x: r.x, y: r.y)), b = toDisplay(CGPoint(x: r.x + r.width, y: r.y + r.height))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    func fromDisplay(_ r: CGRect) -> (x: Double, y: Double, w: Double, h: Double) {
        let a = fromDisplay(CGPoint(x: r.minX, y: r.minY)), b = fromDisplay(CGPoint(x: r.maxX, y: r.maxY))
        return (min(a.x, b.x), min(a.y, b.y), abs(b.x - a.x), abs(b.y - a.y))
    }

    /// The crop being edited, in display coordinates of the uncropped picture (the whole picture if none).
    var cropDisplayRect: CGRect {
        toDisplay(cropDraft ?? PixelRect(x: 0, y: 0, width: masterSize.0, height: masterSize.1))
    }

    func cropIsValid(_ r: CGRect) -> Bool {
        let d = fromDisplay(r)
        return Straighten.contains(x: d.x, y: d.y, width: d.w, height: d.h, imageWidth: masterSize.0, imageHeight: masterSize.1, degrees: recipe.angle)
    }

    func setCrop(display r: CGRect) {
        let d = fromDisplay(r)
        var p = PixelRect(x: Int(d.x.rounded()), y: Int(d.y.rounded()), width: Int(d.w.rounded()), height: Int(d.h.rounded()))
        p = p.clamped(width: masterSize.0, height: masterSize.1)
        cropDraft = p.x == 0 && p.y == 0 && p.width == masterSize.0 && p.height == masterSize.1 && recipe.angle == 0 ? nil : p
    }

    func commitCrop() { recipe.crop = cropDraft; cropEditing = false }
    func cancelCrop() { cropEditing = false }
    func resetCrop() {
        cropDraft = recipe.angle == 0 ? nil : Straighten.inscribed(width: masterSize.0, height: masterSize.1, degrees: recipe.angle)
        if let a = cropAspect { applyAspect(a) }
    }

    /// Hold the crop to a display aspect: the largest crop of that shape inside the current one, same centre.
    func applyAspect(_ a: Double?) {
        cropAspect = a
        guard let a else { return }
        let r = cropDisplayRect
        var w = r.width, h = w / a
        if h > r.height { h = r.height; w = h * a }
        var n = CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
        while !cropIsValid(n) && n.width > 32 { n = n.insetBy(dx: n.width * 0.01, dy: n.height * 0.01) }
        setCrop(display: n)
    }

    /// The straighten angle as seen on screen (the mirror reverses the stored angle's sense).
    var visualAngle: Double {
        get { recipe.flipHorizontal ? -recipe.angle : recipe.angle }
        set { setAngle(recipe.flipHorizontal ? -newValue : newValue) }
    }

    /// Change the straighten angle, keeping the crop on the picture: a crop that was the automatic one (or
    /// none) follows the angle; a hand-made crop shrinks only if the turn would expose a corner inside it.
    /// An angle brought into −180…180.
    static func wrap(_ a: Double) -> Double {
        var v = a.truncatingRemainder(dividingBy: 360)
        if v > 180 { v -= 360 } else if v <= -180 { v += 360 }
        return v
    }

    func setAngle(_ a: Double) {
        let a = (Self.wrap(a) * 100).rounded() / 100
        let old = recipe.angle
        guard a != old, masterSize.0 > 0 else { return }
        let (w, h) = masterSize
        let current = cropEditing ? cropDraft : recipe.crop
        let wasAuto = current == nil || current == Straighten.inscribed(width: w, height: h, degrees: old)
        var next: PixelRect?
        if wasAuto { next = a == 0 ? nil : Straighten.inscribed(width: w, height: h, degrees: a) }
        else { next = Straighten.fit(current!, width: w, height: h, degrees: a) }
        if cropEditing { cropDraft = next; recipe.angle = a } else { var r = recipe; r.angle = a; r.crop = next; recipe = r }
    }

    /// Turn the picture so celestial north points up (quarter turns plus a straighten), from the plate solution.
    func northUp() {
        guard let sol = solution else { return }
        let (mw, mh) = masterSize
        let c = sol.wcs.pixelToSky(Double(mw) / 2, Double(mh) / 2)
        guard let p0 = sol.wcs.skyToPixel(c),
              let p1 = sol.wcs.skyToPixel(SkyCoord(ra: c.ra, dec: min(89.9, c.dec + 0.05))) else { return }
        // North's direction on screen with the current framing.
        func screen(_ p: (Double, Double)) -> CGPoint {
            let f = Straighten.forward(p.0, p.1, width: mw, height: mh, degrees: recipe.angle)
            return toDisplay(CGPoint(x: f.x, y: f.y))
        }
        let a = screen(p0), b = screen(p1)
        let off = atan2(Double(b.x - a.x), -Double(b.y - a.y)) * 180 / .pi   // clockwise from up
        let total = Double(quarter) + visualAngle - off
        var q = Int((total / 90).rounded()) * 90
        var fine = total - Double(q)
        q = ((q % 360) + 360) % 360
        if fine > 45 { fine -= 90; q = (q + 90) % 360 } else if fine < -45 { fine += 90; q = (q + 270) % 360 }
        recipe.rotation = q
        visualAngle = fine
    }

    // MARK: Annotations

    func updateAnnotations() {
        guard let sol = solution, let cg = rendered else { annotations = []; return }
        let wcs = sol.wcs
        let (mw, mh) = masterSize
        let rr = renderedRecipe ?? displayRecipe
        let crop = rr.crop ?? PixelRect(x: 0, y: 0, width: mw, height: mh)
        let s = proxyScale
        let cw = Double(crop.width) * s, ch = Double(crop.height) * s
        // Map master file-order pixel → display coordinates of the rendered image.
        func toDisplay(_ x: Double, _ y: Double) -> (Double, Double)? {
            let f = Straighten.forward(x, y, width: mw, height: mh, degrees: rr.angle)
            var px = (f.x - Double(crop.x)) * s, py = (f.y - Double(crop.y)) * s
            guard px >= 0, py >= 0, px < cw, py < ch else { return nil }
            if rr.flipHorizontal { px = cw - 1 - px }
            switch ((rr.rotation % 360) + 360) % 360 {
            case 90: return (ch - 1 - py, px)
            case 180: return (cw - 1 - px, ch - 1 - py)
            case 270: return (py, cw - 1 - px)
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
