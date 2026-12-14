import SwiftUI
import StudioCore
import UniformTypeIdentifiers

struct StudioView: View {
    let stack: StackRecord
    @State private var studio: StudioModel

    init(stack: StackRecord) {
        self.stack = stack
        _studio = State(initialValue: StudioModel(stack: stack))
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color(red: 0.02, green: 0.025, blue: 0.04)
                if studio.loading {
                    VStack(spacing: 10) { ProgressView(); Text(studio.loadMessage).foregroundStyle(Theme.muted) }
                } else if let e = studio.error, studio.rendered == nil {
                    EmptyState(icon: "exclamationmark.triangle", title: "Couldn't open this image", message: e)
                } else {
                    ZoomableImage(image: studio.rendered, before: studio.before, split: studio.compare && !studio.cropEditing ? studio.split : nil,
                                  annotations: studio.annotations, showAnnotations: studio.showAnnotations,
                                  previewRotation: studio.previewRotation, showGrid: studio.straightening,
                                  crop: studio.cropOverlay)
                }
                VStack {
                    Spacer()
                    HStack {
                        if studio.rendering { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Rendering").font(.caption) }.padding(8).background(.ultraThinMaterial, in: Capsule()) }
                        if let p = studio.exportProgress { HStack(spacing: 6) { ProgressView().controlSize(.small); Text(p).font(.caption) }.padding(8).background(.ultraThinMaterial, in: Capsule()) }
                        Spacer()
                        if studio.cropEditing {
                            HStack(spacing: 10) {
                                Text("Drag the edges or corners · drag inside to move · drag outside for a new crop").font(.caption).foregroundStyle(.secondary)
                                Button("Reset") { studio.resetCrop() }
                                Button("Cancel") { studio.cancelCrop() }.keyboardShortcut(.cancelAction)
                                Button("Done") { studio.commitCrop() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                            }
                            .padding(8).background(.ultraThinMaterial, in: Capsule())
                        } else if studio.compare {
                            HStack { Text("Before").font(.caption); Slider(value: $studio.split, in: 0...1).frame(width: 200); Text("After").font(.caption) }
                                .padding(8).background(.ultraThinMaterial, in: Capsule())
                        }
                    }.padding(14)
                }
            }
            .toolbar { toolbar }
            Divider()
            Inspector(studio: studio)
                .frame(width: 340)
                .background(Theme.panel)
        }
        .navigationTitle("\(stack.target) — \(stack.title)")
    }

    @ToolbarContentBuilder var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: $studio.compare) { Label("Compare", systemImage: "rectangle.split.2x1") }
                .help("Before / after split view")
            Toggle(isOn: $studio.showAnnotations) { Label("Annotate", systemImage: "scope") }
                .help(studio.solution == nil ? (studio.solving ? "Plate solving…" : "Needs a plate solution") : "Label galaxies, nebulae and named stars")
                .disabled(studio.solution == nil)
            Menu {
                ForEach(ExportFormat.allCases) { f in
                    Button(f.rawValue) { export(f) }
                }
            } label: { Label("Export", systemImage: "square.and.arrow.up") }
        }
    }

    func export(_ f: ExportFormat) {
        let p = NSSavePanel()
        p.nameFieldStringValue = "\(stack.target) \(Date().formatted(date: .numeric, time: .omitted).replacingOccurrences(of: "/", with: "-")).\(f.fileExtension)"
        p.canCreateDirectories = true
        if p.runModal() == .OK, let u = p.url { studio.export(format: f, to: u) }
    }
}

// MARK: - Inspector

struct Inspector: View {
    @Bindable var studio: StudioModel
    @State private var open: Set<String> = ["Stretch", "Color", "Finish"]

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                HistogramView(hist: studio.histogram).frame(height: 90).card(padding: 8)
                solveInfo
                ToolCard(title: "Framing", icon: "crop", open: $open) { FramingTool(studio: studio) }
                ToolCard(title: "Gradient removal", icon: "circle.lefthalf.striped.horizontal", open: $open, enabled: $studio.recipe.backgroundEnabled) {
                    BackgroundTool(recipe: $studio.recipe, samples: studio.report.backgroundSamples.count,
                                   degreeUsed: studio.report.backgroundDegree)
                }
                ToolCard(title: "Color", icon: "paintpalette", open: $open, enabled: $studio.recipe.colorEnabled) {
                    ColorTool(recipe: $studio.recipe, report: studio.report, solved: studio.solution != nil)
                }
                ToolCard(title: "Deconvolution", icon: "scope", open: $open, enabled: $studio.recipe.deconvEnabled) {
                    DeconvTool(recipe: $studio.recipe, psfInfo: studio.report.deconvParams)
                }
                ToolCard(title: "Stretch", icon: "chart.line.uptrend.xyaxis", open: $open) { StretchTool(recipe: $studio.recipe, info: studio.report.stretchParams, histogram: studio.stretchHistogram) }
                ToolCard(title: "Stars", icon: "sparkles", open: $open, enabled: $studio.recipe.starsEnabled) { StarsTool(recipe: $studio.recipe) }
                ToolCard(title: "Noise reduction", icon: "aqi.medium", open: $open, enabled: $studio.recipe.denoiseEnabled) { DenoiseTool(recipe: $studio.recipe) }
                ToolCard(title: "HDR wavelets", icon: "square.stack.3d.up", open: $open) {
                    MultiscaleTool(recipe: $studio.recipe)
                }
                ToolCard(title: "Finish", icon: "slider.horizontal.3", open: $open) { FinishTool(recipe: $studio.recipe, toneInfo: studio.report.toneMapParams) }
                Button(role: .destructive) { studio.reset() } label: { Label("Reset all edits", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(.borderless).padding(.top, 4)
                Text("Edits are non-destructive and saved automatically. The master stays untouched.")
                    .font(.caption2).foregroundStyle(Theme.faint).multilineTextAlignment(.center)
            }
            .padding(12)
        }
    }

    var solveInfo: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: studio.solution != nil ? "checkmark.seal.fill" : (studio.solving ? "hourglass" : "questionmark.circle"))
                    .foregroundStyle(studio.solution != nil ? Theme.good : Theme.muted)
                Text(studio.solveMessage ?? "Plate solving…").font(.caption.weight(.medium))
            }
            if let s = studio.solution {
                Text("Center \(s.center.raHMS)  \(s.center.decDMS)").font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
                Text(String(format: "%.2f″/px · field %.2f° × %.2f° · rotation %.1f°", s.pixelScale,
                            Double(studio.masterSize.0) * s.pixelScale / 3600, Double(studio.masterSize.1) * s.pixelScale / 3600, s.rotation))
                    .font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 10)
    }
}

struct ToolCard<Content: View>: View {
    let title: String
    let icon: String
    @Binding var open: Set<String>
    var enabled: Binding<Bool>? = nil
    @ViewBuilder var content: () -> Content

    var isOpen: Bool { open.contains(title) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { if isOpen { open.remove(title) } else { open.insert(title) } }
                } label: {
                    HStack {
                        Image(systemName: "chevron.right").rotationEffect(.degrees(isOpen ? 90 : 0)).font(.caption.weight(.bold)).foregroundStyle(Theme.faint)
                        Image(systemName: icon).foregroundStyle(Theme.accent).frame(width: 20)
                        Text(title).font(.callout.weight(.semibold))
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if let e = enabled { Toggle("", isOn: e).toggleStyle(.switch).controlSize(.mini).labelsHidden() }
            }
            if isOpen {
                content()
                    .disabled(enabled.map { !$0.wrappedValue } ?? false)
                    .opacity(enabled.map { $0.wrappedValue ? 1 : 0.45 } ?? 1)
            }
        }
        .card(padding: 12)
    }
}

struct SliderRow: View {
    let label: String
    @Binding var value: Float
    var range: ClosedRange<Float>
    var format = "%.2f"
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption)
                Spacer()
                Text(String(format: format, value)).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
            }
            Slider(value: $value, in: range).controlSize(.small)
        }
    }
}

struct HistogramView: View {
    let hist: [[Int]]
    var body: some View {
        Canvas { ctx, size in
            guard !hist.isEmpty else { return }
            let colors: [Color] = hist.count == 3 ? [.red, .green, .blue] : [.white]
            let mx = Double(hist.flatMap { $0.dropFirst().dropLast() }.max() ?? 1)
            for (c, h) in hist.enumerated() {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: size.height))
                for (i, v) in h.enumerated() {
                    let x = size.width * CGFloat(i) / CGFloat(h.count - 1)
                    let y = size.height * (1 - CGFloat(min(1, sqrt(Double(v) / max(1, mx)))))
                    p.addLine(to: CGPoint(x: x, y: y))
                }
                p.addLine(to: CGPoint(x: size.width, y: size.height))
                ctx.fill(p, with: .color(colors[c].opacity(0.35)))
                ctx.stroke(p, with: .color(colors[c].opacity(0.8)), lineWidth: 1)
            }
        }
    }
}
