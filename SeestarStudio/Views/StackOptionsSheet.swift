import SwiftUI
import StudioCore

struct StackOptionsSheet: View {
    let target: String
    let sessions: [SessionRecord]
    let isMosaic: Bool
    var started: (StackJob) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    enum Preset: String, CaseIterable, Identifiable {
        case balanced = "Balanced", detail = "Maximum detail", everything = "Keep every frame"
        var id: String { rawValue }
        var blurb: String {
            switch self {
            case .balanced: return "Automatic quality control, outlier rejection and weighting. Best for most nights."
            case .detail: return "Adds 2× Bayer drizzle for finer stars and more resolution. Output is 4× larger and takes longer."
            case .everything: return "No frames are thrown away for quality. Use when every photon counts."
            }
        }
        var icon: String {
            switch self { case .balanced: "dial.medium"; case .detail: "sparkle.magnifyingglass"; case .everything: "tray.full" }
        }
    }

    @State private var preset: Preset = .balanced
    @State private var settings = StackSettings()
    @State private var showAdvanced = false
    @State private var title = ""

    var frames: Int { sessions.reduce(0) { $0 + $1.frameCount } }
    var exposure: Double { sessions.reduce(0) { $0 + $1.totalExposure } }
    var darks: [DarkInfo] { model.library.darks() }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: isMosaic ? "square.grid.3x3.fill" : "square.stack.3d.down.right.fill").font(.title).foregroundStyle(Theme.accent)
                VStack(alignment: .leading) {
                    Text(isMosaic ? "Build mosaic of \(target)" : (mixedFilters ? "Stack & combine \(target)" : "Stack \(target)")).font(.title2.weight(.bold))
                    Text("\(frames) frames · \(Fmt.duration(exposure)) · \(sessions.count) session\(sessions.count == 1 ? "" : "s")").foregroundStyle(Theme.muted)
                }
            }

            if isMosaic {
                Label("Mosaic nights are included: frames are grouped into panels by where the telescope pointed. Each panel is stacked with the settings below and plate-solved, then everything is reprojected onto one canvas with matched backgrounds and invisible seams.", systemImage: "square.grid.3x3")
                    .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                ForEach(Preset.allCases) { p in
                    let unavailable = isMosaic && p == .detail
                    Button { preset = p; apply(p) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: p.icon).font(.title2)
                            Text(p.rawValue).font(.headline)
                            Text(unavailable ? "Drizzle isn't available for mosaics yet." : p.blurb)
                                .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(preset == p ? Theme.accent.opacity(0.16) : Theme.card))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(preset == p ? Theme.accent : Theme.stroke))
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .disabled(unavailable)
                    .opacity(unavailable ? 0.45 : 1)
                }
            }

            if mixedFilters { combineSection }
            darkSummary

            DisclosureGroup("Advanced settings", isExpanded: $showAdvanced) {
                advanced.padding(.top, 8)
            }

            HStack {
                TextField("Name (optional)", text: $title).textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    let t = title.isEmpty ? defaultTitle : title
                    let job = isMosaic ? model.startMosaic(target: target, sessions: sessions, settings: settings)
                                       : model.startStack(target: target, sessions: sessions, settings: settings, title: t)
                    started(job)
                } label: { Label(isMosaic ? "Build mosaic" : (mixedFilters ? "Stack & combine" : "Start stacking"), systemImage: "play.fill").padding(.horizontal, 8) }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 720)
        .background(Theme.panel)
    }

    var filters: [String] { Array(Set(sessions.map { $0.filter })).sorted() }
    var mixedFilters: Bool { filters.count > 1 }
    var canCombine: Bool { filters.contains("IRCUT") && filters.contains("LP") }

    var combineSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(canCombine ? "IR-cut + LP: stacked separately, then combined" : "Different filters: each is stacked separately", systemImage: "square.2.layers.3d.top.filled")
                .font(.headline)
            ForEach(filters, id: \.self) { f in
                let ss = sessions.filter { $0.filter == f }
                Text("\(f == "IRCUT" ? "IR-cut" : f): \(ss.count) night\(ss.count == 1 ? "" : "s"), \(ss.reduce(0) { $0 + $1.frameCount }) frames, \(Fmt.duration(ss.reduce(0) { $0 + $1.totalExposure }))")
                    .font(.callout).foregroundStyle(Theme.muted)
            }
            if canCombine {
                Picker("Combine as", selection: $settings.combine.mode) {
                    ForEach(CombineMode.allCases.filter { $0 != .bicolor }) { Text($0.rawValue).tag($0) }
                }.frame(width: 320)
                Text(settings.combine.mode.explanation).font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("Blend strength").font(.callout)
                    Slider(value: $settings.combine.strength, in: 0...1.5).frame(width: 180)
                    Text(String(format: "%.2f", settings.combine.strength)).monospacedDigit().font(.callout)
                }
                Text("You can re-blend later with “Combine IR-cut + LP…” on the target page.").font(.caption2).foregroundStyle(Theme.faint)
            }
        }
        .card(padding: 12)
    }

    var defaultTitle: String {
        let nights = Set(sessions.map { $0.night }).count
        var s = "\(frames) frames · \(nights) night\(nights == 1 ? "" : "s")"
        if settings.drizzle > 1 { s += " · drizzle \(settings.drizzle)×" }
        return s
    }

    func apply(_ p: Preset) {
        var s = StackSettings()
        s.combine = settings.combine
        switch p {
        case .balanced: break
        case .detail: s.drizzle = 2
        case .everything: s.autoRejectFrames = false
        }
        settings = s
    }

    var darkSummary: some View {
        let ds = darks
        let need = Set(sessions.map { $0.exposure })
        return VStack(alignment: .leading, spacing: 6) {
            Label("Calibration", systemImage: "moon.dust").font(.headline)
            if ds.isEmpty {
                Text("No master darks in your library yet — they're imported automatically from the Seestar's dark library. Frames will be calibrated with the sensor bias only.")
                    .font(.callout).foregroundStyle(Theme.warm)
            } else if settings.calibration.darkMode == .modeled && DarkModel.canFit(ds) {
                let ts = ds.map { $0.temperature }, es = Set(ds.map { $0.exposure })
                Text("A per-pixel thermal model is fitted to all \(ds.count) master darks (\(String(format: "%.0f–%.0f °C", ts.min()!, ts.max()!)), \(es.sorted().map { "\($0.formatted())s" }.joined(separator: ", "))), and a dark is synthesised for every frame's exact exposure and sensor temperature.")
                    .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                let outside = need.filter { e in e < (es.min() ?? 0) * 0.9 || e > (es.max() ?? 0) * 1.1 }
                if !outside.isEmpty {
                    Text("\(outside.map { "\($0.formatted())s" }.joined(separator: ", ")) is outside the darks' exposure range — those frames use the nearest master instead.")
                        .font(.caption).foregroundStyle(Theme.warm)
                }
            } else {
                ForEach(Array(need).sorted(), id: \.self) { e in
                    let matching = ds.filter { abs($0.exposure - e) < 0.01 }
                    HStack {
                        Text("\(e.formatted())s lights").frame(width: 90, alignment: .leading)
                        if matching.isEmpty {
                            Text("no exact-exposure dark → closest will be scaled").foregroundStyle(Theme.warm)
                        } else {
                            Text("\(matching.count) master dark\(matching.count == 1 ? "" : "s") (\(matching.map { String(format: "%.0f°C", $0.temperature) }.joined(separator: ", "))) — best temperature match per frame")
                                .foregroundStyle(Theme.muted)
                        }
                    }.font(.callout)
                }
            }
        }
        .card(padding: 12)
    }

    var advanced: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                Text("Rejection")
                Picker("", selection: $settings.integration.rejection) {
                    ForEach(RejectionMethod.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden().frame(width: 260)
            }
            GridRow {
                Text("Sigma low / high")
                HStack {
                    Stepper(value: $settings.integration.kappaLow, in: 1...8, step: 0.5) { Text(String(format: "%.1f", settings.integration.kappaLow)).monospacedDigit() }
                    Stepper(value: $settings.integration.kappaHigh, in: 1...8, step: 0.5) { Text(String(format: "%.1f", settings.integration.kappaHigh)).monospacedDigit() }
                }
            }
            GridRow {
                Text("Frame quality")
                VStack(alignment: .leading) {
                    Toggle("Automatically reject poor frames", isOn: $settings.autoRejectFrames)
                    HStack {
                        Text("FWHM limit (σ)"); Slider(value: $settings.fwhmSigma, in: 1...5).frame(width: 140); Text(String(format: "%.1f", settings.fwhmSigma)).monospacedDigit()
                    }.disabled(!settings.autoRejectFrames)
                    HStack {
                        Text("Max eccentricity"); Slider(value: $settings.maxEccentricity, in: 0.4...0.95).frame(width: 140); Text(String(format: "%.2f", settings.maxEccentricity)).monospacedDigit()
                    }.disabled(!settings.autoRejectFrames)
                }
            }
            GridRow {
                Text("Weighting")
                Toggle("Weight frames by noise (cleaner frames count more)", isOn: $settings.weighting)
            }
            if !isMosaic {
                GridRow {
                    Text("Sky gradient")
                    VStack(alignment: .leading) {
                        Toggle("Remove each night's sky separately (stack per night, flatten, then combine)", isOn: $settings.nightWiseBackground)
                        Text("Nights are usually shot from different places under different skies, so each night carries its own gradient and one polynomial fitted to the blend fits none of them. This stacks each night on its own, removes that night's sky, then combines the nights on the best night as the base — picked automatically from integration time, sky quality and sharpness.")
                            .font(.caption2).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            GridRow {
                Text("Saturation")
                VStack(alignment: .leading) {
                    Toggle("Saturation-aware combine (saturated pixels come from exposures that aren't clipped there)", isOn: $settings.integration.excludeClipped)
                    Text("When a target has both short and long subs, bright cores are taken from the short frames while the long frames still carry the faint nebulosity. Weights and outlier rejection are unchanged, so the longest clean exposure still wins wherever it isn't saturated.")
                        .font(.caption2).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                }
            }
            GridRow {
                Text("Calibration")
                VStack(alignment: .leading) {
                    Toggle("Subtract master darks", isOn: $settings.calibration.useDarks)
                    Picker("Dark frames", selection: $settings.calibration.darkMode) {
                        ForEach(DarkMode.allCases) { Text($0.rawValue).tag($0) }
                    }.frame(width: 380).disabled(!settings.calibration.useDarks)
                    Toggle("Optimise dark scaling (minimise noise)", isOn: $settings.calibration.optimizeDarkScale).disabled(!settings.calibration.useDarks)
                    Toggle("Cosmetic correction (hot & cold pixels)", isOn: $settings.calibration.cosmeticCorrection)
                }
            }
            if !isMosaic {
                GridRow {
                    Text("Drizzle")
                    HStack {
                        Picker("", selection: $settings.drizzle) { Text("Off").tag(1); Text("2× Bayer drizzle").tag(2) }.labelsHidden().frame(width: 180)
                        if settings.drizzle > 1 {
                            Text("Drop size"); Slider(value: $settings.drizzlePixfrac, in: 0.4...1).frame(width: 100); Text(String(format: "%.2f", settings.drizzlePixfrac)).monospacedDigit()
                        }
                    }
                }
            }
            GridRow {
                Text("Framing")
                Toggle("Auto-crop ragged edges", isOn: $settings.autoCrop)
            }
        }
        .font(.callout)
    }
}
