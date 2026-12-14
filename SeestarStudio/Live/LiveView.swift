import SwiftUI
import StudioCore

struct LiveView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let live = model.live
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Live control").font(.largeTitle.weight(.bold))
                    Spacer()
                    if live.isConnected {
                        Button(role: .destructive) { live.stop() } label: {
                            Label("Stop", systemImage: "stop.fill").frame(minWidth: 70)
                        }
                        .buttonStyle(.borderedProminent).tint(Theme.bad)
                        .keyboardShortcut(".", modifiers: .command)
                        .help("Abort any slew and exposure (⌘.)")
                    }
                }
                ConnectionCard()
                if live.isConnected {
                    HStack(alignment: .top, spacing: 20) {
                        VStack(spacing: 20) {
                            MountCard()
                            GoToCard()
                        }
                        .frame(width: 380)
                        CameraCard()
                    }
                    FlatsCard()
                }
                LogCard()
            }
            .padding(28)
        }
    }
}

// MARK: Connection

private struct ConnectionCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let live = model.live
        HStack(spacing: 16) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 30))
                .foregroundStyle(live.isConnected ? Theme.good : Theme.faint)
                .symbolEffect(.variableColor.iterative, isActive: live.phase == .connecting)
            VStack(alignment: .leading, spacing: 4) {
                switch live.phase {
                case .disconnected:
                    Text("Not connected").font(.title3.weight(.semibold))
                    Text("Put the Seestar in “Seestar Alpaca” mode on the same network as this Mac.").foregroundStyle(Theme.muted)
                case .connecting:
                    Text("Looking for the Seestar…").font(.title3.weight(.semibold))
                    Text("Searching the local network").foregroundStyle(Theme.muted)
                case .connected:
                    Text(live.rigName).font(.title3.weight(.semibold))
                    Text("ASCOM Alpaca · \(live.host ?? "")").foregroundStyle(Theme.muted)
                case .failed(let msg):
                    Text("Couldn't connect").font(.title3.weight(.semibold))
                    Text(msg).foregroundStyle(Theme.bad).textSelection(.enabled)
                }
            }
            Spacer()
            if live.isConnected {
                if let b = live.busy {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text(b).foregroundStyle(Theme.muted) }
                }
                Button("Disconnect") { live.disconnect() }
            } else {
                Button { live.connect() } label: { Label("Connect", systemImage: "link") }
                    .buttonStyle(.borderedProminent)
                    .disabled(live.phase == .connecting)
            }
        }
        .card()
    }
}

// MARK: Mount

private struct MountCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let live = model.live
        let s = live.status
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Mount").font(.headline)
                Spacer()
                if s?.slewing == true { StatPill(icon: "arrow.triangle.2.circlepath", text: "Slewing", tint: Theme.warm) }
                else if s?.tracking == true { StatPill(icon: "scope", text: "Tracking", tint: Theme.good) }
            }
            if let s {
                if s.armClosed {
                    Label("Arm folded", systemImage: "arrow.down.to.line").font(.title3.weight(.semibold)).foregroundStyle(Theme.muted)
                } else if let alt = s.altitude, let az = s.azimuth {
                    HStack(spacing: 18) {
                        BigStat(label: "Altitude", value: String(format: "%.1f°", alt))
                        BigStat(label: "Azimuth", value: String(format: "%.1f° %@", az, Astro.compass(az)))
                    }
                    if let ra = s.ra, let dec = s.dec {
                        Text("RA \(Astro.formatRA(ra))   Dec \(Astro.formatDec(dec))").font(.callout.monospacedDigit()).foregroundStyle(Theme.muted)
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    if let f = live.filterNames.indices.contains(s.filterIndex ?? -1) ? live.filterNames[s.filterIndex!] : nil {
                        GridRow { Text("Filter").foregroundStyle(Theme.muted); Text(f == "IR" ? "IR-cut" : f) }
                    }
                    if let t = s.sensorTemperature { GridRow { Text("Temperature").foregroundStyle(Theme.muted); Text(String(format: "%.1f °C", t)) } }
                    if let fp = s.focuser { GridRow { Text("Focuser").foregroundStyle(Theme.muted); Text("\(fp)") } }
                }.font(.callout)
            } else {
                ProgressView().controlSize(.small)
            }
            Divider()
            HStack {
                Button { live.openArm() } label: { Label("Open arm", systemImage: "arrow.up.forward") }
                    .disabled(live.busy != nil || s?.armClosed == false)
                Button { live.closeArm() } label: { Label("Close arm", systemImage: "arrow.down.to.line") }
                    .disabled(live.busy != nil || s?.armClosed == true)
                Spacer()
                Toggle("Tracking", isOn: Binding(get: { s?.tracking ?? false }, set: { live.setTracking($0) }))
                    .toggleStyle(.switch).controlSize(.small)
                    .disabled(s?.armClosed != false)
            }
            HStack {
                Picker("Filter", selection: Binding(get: { s?.filterIndex ?? 1 }, set: { live.setFilter($0) })) {
                    ForEach(live.filterNames.indices, id: \.self) { i in Text(live.filterNames[i] == "IR" ? "IR-cut" : live.filterNames[i]).tag(i) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .disabled(live.busy != nil)
                Spacer()
                Toggle("Dew heater", isOn: Binding(get: { s?.dewHeater ?? false }, set: { live.setDewHeater($0) }))
                    .toggleStyle(.switch).controlSize(.small)
            }
        }
        .card()
    }
}

private struct BigStat: View {
    let label: String, value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(Theme.muted)
            Text(value).font(.title2.weight(.semibold).monospacedDigit())
        }
    }
}

// MARK: Go to

private struct GoToCard: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var now = Date()

    struct Resolved { var name: String; var coord: SkyCoord }

    var resolved: Resolved? {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return nil }
        if let t = model.targets.first(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }), let ra = t.ra, let dec = t.dec {
            return Resolved(name: t.name, coord: SkyCoord(ra: ra, dec: dec))
        }
        if let o = Catalogs.shared.resolve(q) { return Resolved(name: o.displayName, coord: o.coord) }
        return nil
    }

    var body: some View {
        let live = model.live
        VStack(alignment: .leading, spacing: 12) {
            Text("Go to").font(.headline)
            HStack {
                TextField("M 31, NGC 7000, Orion Nebula…", text: $query).textFieldStyle(.roundedBorder)
                Menu {
                    ForEach(model.targets.filter { $0.ra != nil }) { t in Button(t.name) { query = t.name } }
                } label: { Image(systemName: "list.bullet") }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Your library targets")
            }
            if let r = resolved {
                let site = live.status?.site
                let h = site.map { Astro.altAz(r.coord, site: $0, date: now) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(r.name).font(.callout.weight(.semibold))
                    Text("RA \(Astro.formatRA(r.coord.ra))   Dec \(Astro.formatDec(r.coord.dec))")
                        .font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                    if let h {
                        Text(String(format: "Now at altitude %.0f°, %@", h.alt, Astro.compass(h.az)))
                            .font(.caption).foregroundStyle(h.alt > 15 ? Theme.good : (h.alt > 0 ? Theme.warm : Theme.bad))
                    }
                }
                Button { live.goTo(r.coord, name: r.name) } label: { Label("Slew to \(r.name)", systemImage: "location.north.line") }
                    .buttonStyle(.borderedProminent)
                    .disabled(live.busy != nil || live.status == nil || (h?.alt ?? 0) < 0)
                if live.status?.armClosed == true {
                    Text("The arm unfolds automatically on the way.").font(.caption).foregroundStyle(Theme.muted)
                }
            } else if !query.isEmpty {
                Text("Not found in the catalogue or your library.").font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .card()
        .task { while !Task.isCancelled { now = Date(); try? await Task.sleep(for: .seconds(30)) } }
    }
}

// MARK: Camera

private struct CameraCard: View {
    @Environment(AppModel.self) private var model
    @AppStorage("liveCamera") private var camera = RigCamera.telephoto.rawValue
    @AppStorage("liveSeconds") private var seconds = 10.0
    @AppStorage("liveGain") private var gain = 80

    var body: some View {
        let live = model.live
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Camera").font(.headline)
                Spacer()
                Picker("", selection: $camera) {
                    ForEach(RigCamera.allCases) { Text($0.label).tag($0.rawValue) }
                }.pickerStyle(.segmented).fixedSize().labelsHidden()
            }
            HStack(spacing: 14) {
                LabeledContent("Exposure") {
                    TextField("", value: $seconds, format: .number).frame(width: 60).textFieldStyle(.roundedBorder)
                    Text("s").foregroundStyle(Theme.muted)
                }.fixedSize()
                LabeledContent("Gain") {
                    TextField("", value: $gain, format: .number).frame(width: 60).textFieldStyle(.roundedBorder)
                }.fixedSize()
                Spacer()
                if live.exposing {
                    Button("Cancel") { live.cancelExposure() }
                } else {
                    Button { live.expose(RigCamera(rawValue: camera) ?? .telephoto, seconds: max(0.001, seconds), gain: min(600, max(0, gain))) } label: {
                        Label("Take test frame", systemImage: "camera.aperture")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            if live.exposing, let start = live.exposureStarted {
                TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
                    let t = ctx.date.timeIntervalSince(start)
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: min(1, t / max(0.1, live.exposureSeconds)))
                        Text(t < live.exposureSeconds ? String(format: "Exposing… %.0f / %.0f s", t, live.exposureSeconds) : "Downloading frame (≈15 s over Wi-Fi)…")
                            .font(.caption).foregroundStyle(Theme.muted)
                    }
                }
            }
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Color.black)
                if let f = live.lastFrame {
                    ZoomableImage(image: f.preview, before: nil, split: nil, annotations: [], showAnnotations: false)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    Text("No frame yet").foregroundStyle(Theme.faint)
                }
            }
            .frame(minHeight: 420)
            if let f = live.lastFrame {
                HStack {
                    StatPill(icon: f.camera == .wide ? "camera.metering.matrix" : "scope", text: f.camera.label)
                    StatPill(icon: "timer", text: "\((f.exposure.header.exposure ?? 0).formatted())s · gain \(f.exposure.header.int("GAIN") ?? 0)")
                    StatPill(icon: "chart.bar", text: String(format: "mean %.0f · max %.0f", f.mean * 65535, f.max * 65535),
                             tint: f.looksBlank ? Theme.bad : Theme.muted)
                    Spacer()
                    Button("Save FITS…") { live.saveLastFrame() }
                }
            }
        }
        .card()
    }
}

// MARK: Flats

private struct FlatsCard: View {
    @Environment(AppModel.self) private var model
    @AppStorage("flatsLP") private var lp = true
    @AppStorage("flatsIR") private var ir = true
    @AppStorage("flatsFrames") private var frames = 24
    @State private var existing: [FlatInfo] = []

    var body: some View {
        let live = model.live
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Flat frames").font(.headline)
                Spacer()
                if live.capturingFlats {
                    Button("Cancel") { live.cancelFlats() }
                } else {
                    Button { start() } label: { Label("Point up & capture flats", systemImage: "iphone.gen3") }
                        .buttonStyle(.borderedProminent)
                        .disabled(live.busy != nil || !(lp || ir))
                }
            }
            Text("Corrects the vignetting, dust and banding the Seestar removes from its own frames but not from Alpaca ones. The scope points straight up; lay your phone face-down on the lens, its screen showing plain white at full brightness (turn off Auto-Lock, Auto-Brightness, True Tone and Night Shift). A layer of thin white cloth between them evens out the light. It starts by itself when it sees the screen, and chimes when the phone can come off.")
                .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                Toggle("LP", isOn: $lp)
                Toggle("IR-cut", isOn: $ir)
                Stepper("\(frames) frames each", value: $frames, in: 8...60, step: 4)
            }
            .disabled(live.capturingFlats)
            .font(.callout)
            status(live)
            if !live.flatNotes.isEmpty {
                ForEach(live.flatNotes, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warm) }
            }
            if !existing.isEmpty {
                Divider()
                Text("In the library").font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
                ForEach(existing) { f in
                    HStack {
                        Text(f.filter == "IRCUT" ? "IR-cut" : f.filter).frame(width: 50, alignment: .leading)
                        Text(f.date.formatted(date: .abbreviated, time: .shortened))
                        Text(String(format: "· %d × %.3f s", f.frames, f.exposure)).foregroundStyle(Theme.muted)
                        if let fp = f.focus { Text("· focus \(fp)").foregroundStyle(Theme.muted) }
                        Spacer()
                        Button { NSWorkspace.shared.activateFileViewerSelecting([f.url]) } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(.borderless).help("Show in Finder")
                    }.font(.caption)
                }
            }
        }
        .card()
        .onAppear(perform: reload)
        .onChange(of: live.flatsSaved) { reload() }
    }

    @ViewBuilder func status(_ live: LiveModel) -> some View {
        switch live.flatStep {
        case .idle: EmptyView()
        case .pointing: step("Pointing the tube straight up…", busy: true)
        case .waiting: step("Waiting for the phone — lay it on the lens, white screen, full brightness", busy: true, tint: Theme.accent)
        case .metering(let f): step("Finding the exposure for \(f)…", busy: true)
        case .shooting(let f, let d, let t):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: Double(d), total: Double(t))
                Text("\(f) flats: \(d) of \(t) — keep the phone still").font(.caption).foregroundStyle(Theme.muted)
            }
        case .removePanel(let d, let t):
            VStack(alignment: .leading, spacing: 4) {
                Label("Take the phone off the lens", systemImage: "hand.raised.fill").font(.title3.weight(.semibold)).foregroundStyle(Theme.warm)
                ProgressView(value: Double(d), total: Double(max(1, t)))
                Text("Dark flats through the scope's dark filter: \(d) of \(t)").font(.caption).foregroundStyle(Theme.muted)
            }
        case .done: step("Done — new master flats saved. Stacks use them from now on.", busy: false, tint: Theme.good)
        case .failed(let m): step(m, busy: false, tint: Theme.bad)
        }
    }

    func step(_ text: String, busy: Bool, tint: Color? = nil) -> some View {
        HStack(spacing: 8) {
            if busy { ProgressView().controlSize(.small) }
            Text(text).font(.callout).foregroundStyle(tint ?? Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    func start() {
        var o = FlatCapture.Options()
        o.filters = (lp ? ["LP"] : []) + (ir ? ["IR"] : [])
        o.frames = frames
        o.darkFrames = max(8, frames * 2 / 3)
        model.live.captureFlats(options: o, flatsDir: model.library.flatsDir)
    }

    func reload() { existing = model.library.flats() }
}

// MARK: Log

private struct LogCard: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let log = model.live.log
        if !log.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Activity").font(.headline)
                ForEach(log.prefix(40)) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(Fmt.time(e.date)).font(.caption.monospacedDigit()).foregroundStyle(Theme.faint)
                        Text(e.text).font(.callout).foregroundStyle(e.isError ? Theme.bad : Theme.muted).textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        }
    }
}
