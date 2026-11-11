import SwiftUI
import Charts
import StudioCore

struct SessionDetailView: View {
    let session: SessionRecord
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var frames: [FrameRecord] = []
    @State private var measuring = false
    @State private var progress = 0.0
    @State private var metric: Metric = .fwhm
    @State private var preview: FrameRecord?
    @State private var cancel = CancelToken()

    enum Metric: String, CaseIterable, Identifiable {
        case fwhm = "Star size (FWHM)", stars = "Star count", background = "Sky brightness", ecc = "Elongation", snr = "Signal-to-noise"
        var id: String { rawValue }
        func value(_ m: FrameMetrics) -> Double {
            switch self {
            case .fwhm: return m.fwhm
            case .stars: return Double(m.starCount)
            case .background: return m.background * 1000
            case .ecc: return m.eccentricity
            case .snr: return m.snr
            }
        }
        var unit: String {
            switch self { case .fwhm: "px"; case .stars: "stars"; case .background: "‰"; case .ecc: "e"; case .snr: "×" }
        }
        var lowerIsBetter: Bool { self == .fwhm || self == .background || self == .ecc }
    }

    var measured: [FrameRecord] { frames.filter { $0.metrics != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading) {
                    Text("\(session.target) — \(Fmt.night(session.night))").font(.title2.weight(.bold))
                    Text("\(frames.count) frames · \(session.exposure.formatted())s · \(session.filter)").foregroundStyle(Theme.muted)
                }
                Spacer()
                if measuring {
                    ProgressView(value: progress).frame(width: 160)
                    Button("Stop") { cancel.cancel() }
                } else {
                    Button { measure() } label: { Label(measured.isEmpty ? "Measure quality" : "Re-measure", systemImage: "waveform.path.ecg") }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }

            if measured.isEmpty && !measuring {
                Label("Measure the frames to see star size, sky brightness and tracking quality across the night. (This also happens automatically when you stack.)", systemImage: "info.circle")
                    .foregroundStyle(Theme.muted).card()
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("", selection: $metric) { ForEach(Metric.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden()
                    chart.frame(height: 220)
                    summary
                }.card()
            }

            Text("Click a frame to preview it. Excluded frames are skipped when stacking.").font(.caption).foregroundStyle(Theme.muted)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
                    ForEach(frames) { f in FrameTile(frame: f, metric: metric) { preview = f } toggle: { toggle(f) } }
                }
            }
        }
        .padding(22)
        .frame(width: 980, height: 760)
        .background(Theme.panel)
        .onAppear { frames = model.library.frames(session: session.id) }
        .onDisappear { cancel.cancel() }
        .sheet(item: $preview) { f in FramePreview(frame: f) }
    }

    var chart: some View {
        Chart {
            ForEach(measured) { f in
                if let d = f.date, let m = f.metrics {
                    LineMark(x: .value("Time", d), y: .value(metric.rawValue, metric.value(m)))
                        .foregroundStyle(Theme.accent.opacity(0.5))
                        .interpolationMethod(.monotone)
                    PointMark(x: .value("Time", d), y: .value(metric.rawValue, metric.value(m)))
                        .foregroundStyle(f.excluded ? Theme.bad : Theme.accent)
                        .symbolSize(f.excluded ? 50 : 24)
                }
            }
        }
        .chartYAxisLabel(metric.unit)
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 8)) { _ in AxisGridLine(); AxisValueLabel(format: .dateTime.hour().minute()) } }
    }

    var summary: some View {
        let ms = measured.compactMap { $0.metrics }
        func med(_ f: (FrameMetrics) -> Double) -> Double { ms.isEmpty ? 0 : Double(Stats.median(ms.map { Float(f($0)) })) }
        return HStack(spacing: 8) {
            StatPill(icon: "scope", text: String(format: "median FWHM %.2f px (%.1f″)", med { $0.fwhm }, med { $0.fwhm } * 2.3), tint: Theme.accent)
            StatPill(icon: "star", text: "\(Int(med { Double($0.starCount) })) stars/frame")
            StatPill(icon: "circle.lefthalf.filled", text: String(format: "elongation %.2f", med { $0.eccentricity }))
            Spacer()
            Button("Exclude worst 10%") { excludeWorst() }.disabled(ms.count < 10)
        }
    }

    func toggle(_ f: FrameRecord) {
        model.library.setExcluded(!f.excluded, path: f.path)
        if let i = frames.firstIndex(where: { $0.id == f.id }) { frames[i].excluded.toggle() }
    }

    func excludeWorst() {
        let ranked = measured.sorted { a, b in
            let va = metric.value(a.metrics!), vb = metric.value(b.metrics!)
            return metric.lowerIsBetter ? va > vb : va < vb
        }
        for f in ranked.prefix(max(1, measured.count / 10)) where !f.excluded { toggle(f) }
    }

    func measure() {
        measuring = true; progress = 0
        cancel = CancelToken()
        let token = cancel
        let darks = model.library.darks()
        let lib = model.library
        let fs = frames.map { StackFrame(url: $0.path, darks: darks) }
        Task.detached(priority: .userInitiated) {
            FrameAnalyzer.measure(fs, cancel: token) { p, rep in
                if let m = rep.metrics { lib.setMetrics(m, for: rep.url) }
                Task { @MainActor in
                    progress = p
                    if let i = frames.firstIndex(where: { $0.path == rep.url }) { frames[i].metrics = rep.metrics }
                }
            }
            await MainActor.run { measuring = false }
        }
    }
}

struct FrameTile: View {
    let frame: FrameRecord
    let metric: SessionDetailView.Metric
    var open: () -> Void
    var toggle: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                AsyncThumb(url: frame.thumbnail, maxPixel: 240)
                    .frame(height: 150).clipShape(RoundedRectangle(cornerRadius: 8))
                    .opacity(frame.excluded ? 0.35 : 1)
                    .onTapGesture(perform: open)
                Button(action: toggle) {
                    Image(systemName: frame.excluded ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(frame.excluded ? Theme.bad : Theme.good)
                        .background(Circle().fill(.black.opacity(0.5)))
                }.buttonStyle(.plain).padding(5)
                    .help(frame.excluded ? "Excluded — click to include" : "Included — click to exclude")
            }
            HStack {
                Text(frame.date.map(Fmt.time) ?? "").font(.caption2.monospacedDigit())
                Spacer()
                if let m = frame.metrics { Text(String(format: "%.1f %@", metric.value(m), metric.unit)).font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted) }
            }
        }
    }
}

struct FramePreview: View {
    let frame: FrameRecord
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(frame.name).font(.headline)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            AsyncThumb(url: frame.path, maxPixel: 1200, contentMode: .fit)
                .frame(width: 520, height: 860)
            if let m = frame.metrics {
                HStack {
                    StatPill(icon: "scope", text: String(format: "FWHM %.2f px", m.fwhm))
                    StatPill(icon: "star", text: "\(m.starCount) stars")
                    StatPill(icon: "circle.lefthalf.filled", text: String(format: "e %.2f", m.eccentricity))
                    StatPill(icon: "sun.haze", text: String(format: "sky %.4f", m.background))
                }
            }
        }.padding(18).background(Theme.panel)
    }
}
