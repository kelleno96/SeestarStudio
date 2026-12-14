import SwiftUI
import StudioCore

struct FramingTool: View {
    @Bindable var studio: StudioModel
    @State private var angleText = ""

    enum Shape: String, CaseIterable, Identifiable {
        case free = "Free", original = "Original", square = "1:1", r4x3 = "4:3", r3x2 = "3:2", r16x9 = "16:9", r19x13 = "19:13", r5x4 = "5:4"
        var id: String { rawValue }
        var ratio: Double? {
            switch self { case .free, .original: nil; case .square: 1; case .r4x3: 4 / 3; case .r3x2: 3 / 2; case .r16x9: 16 / 9; case .r19x13: 19 / 13; case .r5x4: 5 / 4 }
        }
    }
    @State private var shape: Shape = .free
    @State private var portrait = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { studio.recipe.rotation = (studio.recipe.rotation + 270) % 360 } label: { Image(systemName: "rotate.left") }.help("Turn 90° left")
                Button { studio.recipe.rotation = (studio.recipe.rotation + 90) % 360 } label: { Image(systemName: "rotate.right") }.help("Turn 90° right")
                Button { studio.recipe.flipHorizontal.toggle() } label: { Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right") }.help("Mirror")
                Spacer()
                if studio.solution != nil {
                    Button { studio.northUp() } label: { Label("North up", systemImage: "location.north.line") }
                        .help("Turn the picture so celestial north points up, from the plate solution")
                }
            }
            .buttonStyle(.bordered)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Rotate").font(.caption.weight(.semibold))
                    Spacer()
                    TextField("0", text: $angleText)
                        .textFieldStyle(.roundedBorder).frame(width: 64).multilineTextAlignment(.trailing).font(.caption.monospacedDigit())
                        .onSubmit { if let v = Double(angleText.replacingOccurrences(of: "°", with: "")) { studio.visualAngle = StudioModel.wrap(v) }; syncText() }
                    Text("°").font(.caption)
                    Button { studio.visualAngle = 0 } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.borderless).help("Back to 0°").disabled(studio.recipe.angle == 0)
                }
                Slider(value: Binding(get: { studio.visualAngle }, set: { studio.visualAngle = $0 }), in: -180...180) { editing in
                    studio.straightening = editing
                }
                HStack(spacing: 4) {
                    ForEach([-1.0, -0.1, 0.1, 1.0], id: \.self) { d in
                        Button(String(format: "%+g°", d)) { studio.visualAngle = StudioModel.wrap(studio.visualAngle + d) }
                            .font(.caption.monospacedDigit())
                    }
                }.buttonStyle(.bordered).controlSize(.small)
                Text("Any angle, all the way round. The crop shrinks to keep the turned corners out.")
                    .font(.caption2).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                Text("Crop").font(.caption.weight(.semibold))
                Spacer()
                Text(cropSummary).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
            }
            HStack {
                Picker("Shape", selection: $shape) { ForEach(Shape.allCases) { Text($0.rawValue).tag($0) } }
                    .labelsHidden().frame(width: 110)
                    .onChange(of: shape) { applyShape() }
                Button { portrait.toggle(); applyShape() } label: { Image(systemName: portrait ? "rectangle.portrait" : "rectangle") }
                    .help("Portrait / landscape").disabled(shape.ratio == nil || shape == .square)
                Spacer()
                if studio.cropEditing {
                    Button("Done") { studio.commitCrop() }.buttonStyle(.borderedProminent)
                } else {
                    Button { studio.cropEditing = true } label: { Label("Crop on image", systemImage: "crop") }.buttonStyle(.borderedProminent)
                }
            }
            if studio.cropEditing {
                HStack {
                    Button("Reset") { studio.resetCrop() }
                    Button("Cancel") { studio.cancelCrop() }
                }.buttonStyle(.bordered).controlSize(.small)
            } else if studio.recipe.crop != nil {
                Button("Remove crop") {
                    studio.recipe.crop = studio.recipe.angle == 0 ? nil
                        : Straighten.inscribed(width: studio.masterSize.0, height: studio.masterSize.1, degrees: studio.recipe.angle)
                }.buttonStyle(.borderless).font(.caption)
            }
        }
        .onAppear(perform: syncText)
        .onChange(of: studio.recipe.angle) { syncText() }
        .onChange(of: studio.recipe.flipHorizontal) { syncText() }
    }

    var cropSummary: String {
        let c = (studio.cropEditing ? studio.cropDraft : studio.recipe.crop)
        guard let c else { return "none" }
        return "\(c.width) × \(c.height)"
    }

    func syncText() { angleText = String(format: "%.2f", studio.visualAngle) }

    func applyShape() {
        if !studio.cropEditing { studio.cropEditing = true }
        let full = studio.displayFullSize
        var a: Double? = shape == .original ? Double(full.width / full.height) : shape.ratio
        if let r = a, shape != .original, portrait == (r > 1) { a = 1 / r }
        studio.applyAspect(a)
    }
}

struct BackgroundTool: View {
    @Binding var recipe: EditRecipe
    var samples: Int
    var degreeUsed: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Removes light pollution, moonlight and vignetting by fitting a smooth surface to the sky between stars and nebulae.")
                .font(.caption).foregroundStyle(Theme.muted)
            Picker("Shape", selection: $recipe.background.smooth) {
                Text("Polynomial").tag(false); Text("Smooth (complex skies)").tag(true)
            }.pickerStyle(.segmented)
                .help("Smooth fits a free-form surface that can follow a light-pollution dome or uneven vignetting, which a polynomial can't, while still steering round nebulae.")
            if !recipe.background.smooth {
                Picker("Model", selection: $recipe.background.degree) {
                    Text("Gentle").tag(1); Text("Normal").tag(2); Text("Strong").tag(3); Text("Very strong").tag(4)
                }.pickerStyle(.segmented).disabled(recipe.background.autoDegree)
                Toggle("Pick the model automatically", isOn: $recipe.background.autoDegree)
                    .font(.caption)
                    .help("Cross-validates degrees 1–4 against your own sky samples. Past the point where a surface can describe the sky it starts describing the nebula, and subtracting that puts a gradient back — which is what the fixed high settings used to do.")
                Stepper("Sample grid: \(recipe.background.gridSize)", value: $recipe.background.gridSize, in: 6...32, step: 2).font(.caption)
            }
            SliderRow(label: "Nebula protection", value: $recipe.background.tolerance, range: 0.3...3)
                .help("How far a sample may sit from the surface before it is thrown out. Samples are also re-weighted robustly, so a few that survive cannot drag the surface.")
            Picker("Correction", selection: $recipe.background.subtract) { Text("Subtract (gradients)").tag(true); Text("Divide (vignetting)").tag(false) }
                .pickerStyle(.radioGroup).font(.caption)
            if samples > 0 {
                Text("\(samples) sky samples used · " + (degreeUsed == 0 ? "smooth surface" : "degree \(degreeUsed) surface"))
                    .font(.caption2).foregroundStyle(Theme.faint)
            }
        }
    }
}

struct ColorTool: View {
    @Binding var recipe: EditRecipe
    var report: ProcessInfoReport
    var solved: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("", selection: $recipe.colorMode) { ForEach(ColorCalibrationMode.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden()
            if recipe.colorMode == .photometric && !solved {
                Text("Waiting for the plate solution… (falls back to average star colour)").font(.caption).foregroundStyle(Theme.warm)
            }
            if let m = report.colorMethod { Text(m).font(.caption).foregroundStyle(Theme.muted) }
            if let f = report.colorFactors, f.count == 3 {
                HStack(spacing: 10) {
                    ForEach(0..<3, id: \.self) { i in
                        Text(String(format: "%@ ×%.2f", ["R", "G", "B"][i], f[i])).font(.caption.monospacedDigit())
                            .foregroundStyle([Color.red, .green, .blue][i].opacity(0.9))
                    }
                }
            }
        }
    }
}

struct DeconvTool: View {
    @Binding var recipe: EditRecipe
    var psfInfo: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sharpens stars and fine detail by reversing the blur from the atmosphere and optics (Richardson–Lucy, PSF measured from your stars).")
                .font(.caption).foregroundStyle(Theme.muted)
            Stepper("Iterations: \(recipe.sharpen.iterations)", value: $recipe.sharpen.iterations, in: 5...60, step: 5).font(.caption)
            SliderRow(label: "Strength", value: $recipe.sharpen.deconvStrength, range: 0...1)
            SliderRow(label: "Sky guard", value: $recipe.sharpen.skyGuard, range: 0...1)
                .help("How wide the band is, in σ above the sky, over which the deconvolution ramps in. Raise it if the sky picks up grain; lower it if faint detail near the background stays soft.")
            Text("The PSF is measured from the brightest stars, not from every star in the frame — the all-star median is much narrower and leaves a ring around them.")
                .font(.caption2).foregroundStyle(Theme.faint)
            if let i = psfInfo { Text(i).font(.caption2.monospacedDigit()).foregroundStyle(Theme.faint) }
        }
    }
}

struct StretchTool: View {
    @Binding var recipe: EditRecipe
    var info: String?
    /// Luminance of the image entering the stretch stage (linear data, before any stretch).
    var histogram: [[Int]] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // High up and in its own frame, deliberately separate from the adjustable tone curve below.
            VStack(alignment: .leading, spacing: 4) {
                Text("Luminance before stretch").font(.caption.weight(.semibold))
                HistogramView(hist: histogram)
                    .frame(height: 70)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.35)))
            }
            Picker("", selection: $recipe.stretch.mode) { ForEach(StretchMode.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden()
            SliderRow(label: "Sky brightness", value: $recipe.stretch.targetBackground, range: 0.05...0.4)
            switch recipe.stretch.mode {
            case .auto:
                Toggle("Link channels", isOn: $recipe.stretch.linked).font(.caption)
                    .help("Unlinked stretches each channel to its own background median, which erases the colour calibration.")
            case .ghs:
                SliderRow(label: "Stretch (D)", value: $recipe.stretch.ghsD, range: 0...10)
                SliderRow(label: "Intensity focus (b)", value: $recipe.stretch.ghsB, range: -1...15, format: "%.1f")
                SliderRow(label: "Protect shadows", value: $recipe.stretch.ghsLP, range: 0...1)
                SliderRow(label: "Protect highlights", value: $recipe.stretch.ghsHP, range: 0.5...1)
            case .arcsinh:
                SliderRow(label: "Stretch factor", value: $recipe.stretch.asinhFactor, range: 5...500, format: "%.0f")
            }
            if let i = info { Text(i).font(.caption2.monospacedDigit()).foregroundStyle(Theme.faint) }
        }
    }
}

struct StarsTool: View {
    @Binding var recipe: EditRecipe
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Separates stars from the nebula so you can shrink, dim or remove them.").font(.caption).foregroundStyle(Theme.muted)
            Toggle("Starless (remove all stars)", isOn: $recipe.stars.removeStars).font(.caption)
            SliderRow(label: "Star brightness", value: $recipe.stars.starIntensity, range: 0...1.5).disabled(recipe.stars.removeStars)
            SliderRow(label: "Star reduction", value: $recipe.stars.reduction, range: 0...1).disabled(recipe.stars.removeStars)
            SliderRow(label: "Mask size", value: $recipe.stars.maskGrowth, range: 0.6...2)
        }
    }
}

/// Download state for the AI denoise weights, owned by the noise-reduction tool. Mirrors how the live
/// view holds the sky-segmentation download (`LiveModel.downloadSkyModel`).
@MainActor @Observable
final class DenoiseModelDownloader {
    var installed = GraXpertDenoiseModel.isInstalled
    var progress: Double? = nil

    func start() {
        guard progress == nil, !installed else { return }
        progress = 0
        Task {
            do {
                try await GraXpertDenoiseModel.download { f in Task { @MainActor in self.progress = f } }
                self.installed = true
            } catch {
                // leave it uninstalled so the prompt stays up and the download can be retried
            }
            self.progress = nil
        }
    }
}

struct DenoiseTool: View {
    @Binding var recipe: EditRecipe
    @State private var downloader = DenoiseModelDownloader()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if DenoiseMethod.allCases.count > 1 {
                Picker("Method", selection: $recipe.denoise.method) {
                    ForEach(DenoiseMethod.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden()
            } else {
                Text(recipe.denoise.method.rawValue).font(.caption.weight(.medium))
            }
            if recipe.denoise.method == .ai {
                Text("GraXpert's trained denoiser, run tile-by-tile over the frame on a CoreML conversion of its 3.0.2 model. Inference is on the CPU, so a large master takes a while.")
                    .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                if downloader.installed {
                    SliderRow(label: "Strength", value: $recipe.denoise.aiStrength, range: 0...1)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("The AI weights are a one-time 478 MB download (CC BY-NC-SA 4.0, non-commercial). Until they are installed this method falls back to the multiscale wavelet denoise.")
                            .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            if let f = downloader.progress {
                                ProgressView(value: f).frame(width: 160)
                                Text("\(Int(f * 100))%").font(.caption).monospacedDigit().foregroundStyle(Theme.muted)
                            } else {
                                Button("Download AI model") { downloader.start() }
                            }
                            Link("License", destination: GraXpertDenoiseModel.licenseURL).font(.caption)
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel))
                }
            } else {
                Text("Splits the image into scale levels and thresholds the noise out of each detail layer, keeping the structure below the threshold by however much protection you ask for. PixInsight's MultiscaleNoiseReduction.")
                    .font(.caption).foregroundStyle(Theme.muted)
                SliderRow(label: "Luminance", value: $recipe.denoise.luminance, range: 0...1)
                SliderRow(label: "Color noise", value: $recipe.denoise.chrominance, range: 0...1)
                SliderRow(label: "Detail protection", value: $recipe.denoise.detailProtection, range: 0...1)
            }
        }
    }
}

/// PixInsight's MultiscaleLinearTransform: one gain per scale level of the starlet decomposition.
struct MultiscaleTool: View {
    @Binding var recipe: EditRecipe
    /// What each level carries, so the numbers mean something.
    static let labels = ["Stars & resolution", "Fine structure", "Medium structure", "Broad glow", "Large masses"]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Boosts individual scale levels of the image instead of one blanket sharpen. Stars live in level 1, nebula structure in 2–3, the broad tonal masses in 4–5.")
                .font(.caption).foregroundStyle(Theme.muted)
            ForEach(0..<MultiscaleOptions.levels, id: \.self) { j in
                SliderRow(label: "\(j + 1) · \(Self.labels[j])",
                          value: Binding(get: { recipe.multiscale.gains[j] },
                                         set: { recipe.multiscale.gains[j] = $0 }),
                          range: -0.5...2)
            }
            SliderRow(label: "Star protection", value: $recipe.multiscale.starProtection, range: 0...1)
                .help("Holds the boost back around stars, which is where an unguarded fine-scale gain bloats them.")
            Button("Reset") { recipe.multiscale = MultiscaleOptions() }.buttonStyle(.borderless).font(.caption)
        }
    }
}

struct FinishTool: View {
    @Binding var recipe: EditRecipe
    var toneInfo: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CurveEditor(points: $recipe.tone.curve).frame(height: 150)
            HStack {
                Button("Linear") { recipe.tone.curve = [CurvePoint(0, 0), CurvePoint(1, 1)] }
                Button("Gentle S") { recipe.tone.curve = [CurvePoint(0, 0), CurvePoint(0.25, 0.2), CurvePoint(0.75, 0.82), CurvePoint(1, 1)] }
                Button("Lift faint") { recipe.tone.curve = [CurvePoint(0, 0), CurvePoint(0.2, 0.27), CurvePoint(1, 1)] }
            }.buttonStyle(.borderless).font(.caption)
            SliderRow(label: "Black point", value: $recipe.tone.blackPoint, range: 0...0.3, format: "%.3f")
            SliderRow(label: "White point", value: $recipe.tone.whitePoint, range: 0.6...1, format: "%.3f")
            SliderRow(label: "Contrast", value: $recipe.tone.contrast, range: -0.5...1)
            SliderRow(label: "Saturation", value: $recipe.tone.saturation, range: 0...3)
            SliderRow(label: "Vibrance", value: $recipe.tone.vibrance, range: 0...2)
            SliderRow(label: "Hue", value: $recipe.tone.hueShift, range: -30...30, format: "%.0f°")
            SliderRow(label: "Darken sky", value: $recipe.tone.backgroundDarken, range: 0...1)
            Divider()
            Text("Local tone map compresses large bright masses (galaxy cores, dense nebulae) by the brightness of their surroundings, so stars and fine detail are left alone.")
                .font(.caption).foregroundStyle(Theme.muted)
            SliderRow(label: "Local tone map", value: $recipe.toneMap.amount, range: 0...1)
            SliderRow(label: "Neighbourhood size", value: $recipe.toneMap.scale, range: 0.02...0.6)
            SliderRow(label: "Knee (-1 = auto)", value: $recipe.toneMap.knee, range: -1...0.7, format: "%.2f")
            if let i = toneInfo { Text(i).font(.caption2.monospacedDigit()).foregroundStyle(Theme.faint) }
            Divider()
            SliderRow(label: "Fine detail", value: $recipe.sharpen.detail, range: -0.5...1.5)
            SliderRow(label: "Structure", value: $recipe.sharpen.structure, range: -0.5...1.5)
        }
    }
}

/// Drag points to shape the tone curve; double-click to add, right-click a point to remove.
struct CurveEditor: View {
    @Binding var points: [CurvePoint]
    @State private var dragging: Int?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            Canvas { ctx, sz in
                for i in 1..<4 {
                    let x = sz.width * CGFloat(i) / 4, y = sz.height * CGFloat(i) / 4
                    var g = Path(); g.move(to: CGPoint(x: x, y: 0)); g.addLine(to: CGPoint(x: x, y: sz.height))
                    g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: sz.width, y: y))
                    ctx.stroke(g, with: .color(.white.opacity(0.07)))
                }
                let lut = Tone.lut(points)
                var p = Path()
                for (i, v) in lut.enumerated() where i % 8 == 0 || i == lut.count - 1 {
                    let pt = CGPoint(x: sz.width * CGFloat(i) / 1023, y: sz.height * (1 - CGFloat(v)))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                ctx.stroke(p, with: .color(Theme.accent), lineWidth: 2)
                for pt in points {
                    let c = CGPoint(x: sz.width * CGFloat(pt.x), y: sz.height * CGFloat(1 - pt.y))
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)), with: .color(.white))
                }
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.35)))
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let x = Float(min(1, max(0, g.location.x / size.width))), y = Float(min(1, max(0, 1 - g.location.y / size.height)))
                if dragging == nil {
                    dragging = points.enumerated().min { hypot(CGFloat($0.element.x - x) * size.width, CGFloat($0.element.y - y) * size.height) < hypot(CGFloat($1.element.x - x) * size.width, CGFloat($1.element.y - y) * size.height) }
                        .flatMap { hypot(CGFloat($0.element.x - x) * size.width, CGFloat($0.element.y - y) * size.height) < 14 ? $0.offset : nil }
                    if dragging == nil {
                        points.append(CurvePoint(x, y)); points.sort { $0.x < $1.x }
                        dragging = points.firstIndex { $0.x == x && $0.y == y }
                    }
                }
                if let i = dragging, i < points.count {
                    let isEnd = i == 0 || i == points.count - 1
                    let lo = i > 0 ? points[i - 1].x + 0.01 : 0, hi = i < points.count - 1 ? points[i + 1].x - 0.01 : 1
                    points[i] = CurvePoint(isEnd ? points[i].x : min(hi, max(lo, x)), y)
                }
            }.onEnded { _ in dragging = nil })
            .contextMenu { Button("Reset curve") { points = [CurvePoint(0, 0), CurvePoint(1, 1)] } }
        }
    }
}
