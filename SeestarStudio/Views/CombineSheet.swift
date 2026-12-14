import SwiftUI
import StudioCore

/// Combine an IR-cut stack with an LP (dual-band) stack of the same target.
struct CombineSheet: View {
    let target: String
    let stacks: [StackRecord]
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var filters: [String: String] = [:]
    @State private var baseID: String?
    @State private var overlayID: String?
    @State private var options = CombineOptions()
    @State private var combiner: StackCombiner?
    @State private var previewCombiner: StackCombiner?
    @State private var preview: NSImage?
    @State private var status = "Pick two stacks"
    @State private var working = false
    @State private var saving = false
    @State private var error: String?
    @State private var loadToken = UUID()

    var base: StackRecord? { stacks.first { $0.id == baseID } }
    var overlay: StackRecord? { stacks.first { $0.id == overlayID } }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Image(systemName: "square.2.layers.3d.top.filled").font(.title).foregroundStyle(Theme.accent)
                    VStack(alignment: .leading) {
                        Text("Combine stacks").font(.title2.weight(.bold))
                        Text(target).foregroundStyle(Theme.muted)
                    }
                }
                picker("Broadband (IR-cut)", selection: $baseID, prefer: "IRCUT")
                    .disabled(options.mode == .bicolor)
                    .opacity(options.mode == .bicolor ? 0.4 : 1)
                picker("Dual-band (LP)", selection: $overlayID, prefer: "LP")

                VStack(alignment: .leading, spacing: 8) {
                    Text("Method").font(.headline)
                    Picker("", selection: $options.mode) { ForEach(CombineMode.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.radioGroup).labelsHidden()
                    Text(options.mode.explanation).font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    SliderRow(label: options.mode == .bicolor ? "Ha in green (warmer)" : "Blend strength", value: $options.strength,
                              range: options.mode.strengthRange)
                    Text(options.mode.strengthHelp).font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    if options.mode == .bicolor {
                        SliderRow(label: "OIII (teal) brightness", value: $options.oiiiBoost, range: 0.2...3)
                    }
                }.card(padding: 12)

                if let e = error { Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.bad).font(.callout) }
                Text(status).font(.caption).foregroundStyle(Theme.muted)
                Spacer()
                HStack {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button { save() } label: {
                        if saving { ProgressView().controlSize(.small) } else { Label("Create combined stack", systemImage: "checkmark.circle.fill") }
                    }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(combiner == nil || saving || working)
                }
            }
            .frame(width: 340)

            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color.black)
                if let p = preview {
                    Image(nsImage: p).resizable().aspectRatio(contentMode: .fit).padding(6)
                } else if working {
                    VStack { ProgressView(); Text("Aligning stacks…").font(.caption).foregroundStyle(Theme.muted) }
                } else {
                    Text("Preview").foregroundStyle(Theme.faint)
                }
                if working && preview != nil { ProgressView().padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing) }
            }
            .frame(width: 460, height: 620)
        }
        .padding(24)
        .background(Theme.panel)
        .task { await loadFilters() }
        .onChange(of: baseID) { align() }
        .onChange(of: overlayID) { align() }
        .onChange(of: options) { renderPreview() }
        .onChange(of: options.mode) { old, new in if old == .bicolor || new == .bicolor { align() } }
    }

    func picker(_ title: String, selection: Binding<String?>, prefer: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Picker("", selection: selection) {
                Text("Choose…").tag(String?.none)
                ForEach(stacks) { s in
                    Text("\(label(filters[s.id])) · \(s.title) · \(Fmt.duration(s.totalExposure))").tag(String?.some(s.id))
                }
            }.labelsHidden()
            if let id = selection.wrappedValue, let f = filters[id], f != prefer, !(f.contains(prefer)) {
                Text("This stack was shot with \(label(f)), not \(label(prefer)).").font(.caption).foregroundStyle(Theme.warm)
            }
        }
    }

    func label(_ f: String?) -> String {
        switch f { case "LP": "LP"; case "IRCUT": "IR-cut"; case nil: "?"; default: f! }
    }

    func loadFilters() async {
        let lib = model.library, st = stacks
        let f: [String: String] = await Task.detached {
            var d = [String: String]()
            for s in st { d[s.id] = lib.filter(of: s) ?? "?" }
            return d
        }.value
        filters = f
        // Sensible defaults: newest own stack per filter (fall back to Seestar's).
        func best(_ want: String) -> String? {
            let c = stacks.filter { f[$0.id] == want }
            return (c.first { $0.kind != .seestar } ?? c.first)?.id
        }
        baseID = best("IRCUT"); overlayID = best("LP")
        if baseID == nil && overlayID != nil { options.mode = .bicolor }
        if baseID == nil && overlayID == nil { status = "This target needs one IR-cut stack and one LP stack (or one LP stack for bicolor)." }
    }

    func align() {
        combiner = nil; previewCombiner = nil; preview = nil; error = nil
        guard let o = overlay else { return }
        let b = options.mode == .bicolor ? o : (base ?? o)
        if options.mode != .bicolor && base == nil { status = "Pick an IR-cut stack too (or switch to bicolor)."; return }
        working = true; status = "Loading and aligning…"
        let token = UUID(); loadToken = token
        Task.detached(priority: .userInitiated) {
            func load(_ s: StackRecord) throws -> (StudioCore.Image, FITSHeader) {
                var (i, h) = try FITS.read(s.fits)
                if i.channels == 1, let p = h.bayerPattern { i = GPU.shared.debayer(i, pattern: p) }
                return (i, h)
            }
            do {
                let c = try StackCombiner(base: try load(b), overlay: try load(o))
                let p = c.preview(maxEdge: 900)
                await MainActor.run {
                    guard loadToken == token else { return }
                    combiner = c; previewCombiner = p; working = false
                    status = options.mode == .bicolor ? "Using the LP stack on its own." : c.alignment
                    renderPreview()
                }
            } catch {
                await MainActor.run {
                    guard loadToken == token else { return }
                    working = false; self.error = error.localizedDescription; status = ""
                }
            }
        }
    }

    func renderPreview() {
        guard let p = previewCombiner else { return }
        let o = options
        Task.detached(priority: .userInitiated) {
            let img = p.combine(o)
            let cg = ImageExport.cgImage(Stretch.auto(img, linked: true))
            await MainActor.run {
                if let cg { preview = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)) }
            }
        }
    }

    func save() {
        guard let c = combiner, let o = overlay else { return }
        let b = base ?? o
        saving = true
        let opts = options, lib = model.library
        Task.detached(priority: .userInitiated) {
            do {
                let img = c.combine(opts)
                let rec = try lib.saveCombined(img, combiner: c, options: opts, base: b, overlay: o)
                await MainActor.run {
                    saving = false
                    model.refresh()
                    dismiss()
                    openWindow(id: "studio", value: rec.id)
                }
            } catch {
                await MainActor.run { saving = false; self.error = error.localizedDescription }
            }
        }
    }
}
