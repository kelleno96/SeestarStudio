import SwiftUI
import StudioCore

struct TargetDetailView: View {
    let targetName: String
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var sessions: [SessionRecord] = []
    @State private var selected: Set<String> = []
    @State private var stacks: [StackRecord] = []
    @State private var showStackSheet = false
    @State private var inspectSession: SessionRecord?
    @State private var confirmDeleteSession: SessionRecord?
    @State private var showCombine = false

    var target: TargetSummary? { model.targets.first { $0.name == targetName } }
    var dso: DeepSkyObject? { Catalogs.shared.resolve(targetName) }
    var chosen: [SessionRecord] { sessions.filter { selected.contains($0.id) } }
    var chosenFrames: Int { chosen.reduce(0) { $0 + $1.frameCount } }
    var chosenExposure: Double { chosen.reduce(0) { $0 + $1.totalExposure } }
    var chosenMixesFilters: Bool { Set(chosen.map { $0.filter }).count > 1 }
    var chosenIsMosaic: Bool { chosen.contains { $0.isMosaic } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                hero
                if !sessions.isEmpty { sessionsSection }
                stacksSection
            }
            .padding(28)
        }
        .onAppear {
            load()
            if UserDefaults.standard.string(forKey: "combine") == targetName { showCombine = true }   // testing hook
        }
        .onChange(of: targetName) { load() }
        .onChange(of: model.revision) { load() }
        .sheet(isPresented: $showStackSheet) {
            StackOptionsSheet(target: targetName, sessions: chosen, isMosaic: chosenIsMosaic) { job in
                showStackSheet = false
                model.selection = .activity
                _ = job
            }
            .environment(model)
        }
        .sheet(isPresented: $showCombine) { CombineSheet(target: targetName, stacks: stacks).environment(model) }
        .sheet(item: $inspectSession) { s in
            SessionDetailView(session: s).environment(model)
        }
        .confirmationDialog("Delete this session?", isPresented: Binding(get: { confirmDeleteSession != nil }, set: { if !$0 { confirmDeleteSession = nil } }), presenting: confirmDeleteSession) { s in
            Button("Delete \(s.frameCount) frames from disk", role: .destructive) {
                model.library.deleteSession(s.id, deleteFiles: true); model.refresh()
            }
            Button("Remove from library only") { model.library.deleteSession(s.id, deleteFiles: false); model.refresh() }
        } message: { _ in Text("Frames still on your Seestar can be imported again later.") }
    }

    func load() {
        sessions = model.library.sessions(target: targetName)
        stacks = model.library.stacks(target: targetName)
        // Default selection: every non-mosaic session of the most common filter.
        let normal = sessions.filter { !$0.isMosaic }
        let pool = normal.isEmpty ? sessions : normal
        let filters = Dictionary(grouping: pool, by: { $0.filter }).max { $0.value.reduce(0) { $0 + $1.totalExposure } < $1.value.reduce(0) { $0 + $1.totalExposure } }?.key
        selected = Set(pool.filter { $0.filter == filters }.map { $0.id })
    }

    // MARK: Hero

    var hero: some View {
        HStack(alignment: .top, spacing: 24) {
            AsyncThumb(url: stacks.first(where: { $0.kind != .seestar })?.preview ?? stacks.first?.preview ?? sessions.first.flatMap { model.library.frames(session: $0.id).first?.thumbnail }, maxPixel: 800)
                .frame(width: 320, height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.stroke))
            VStack(alignment: .leading, spacing: 10) {
                Text(targetName).font(.system(size: 40, weight: .bold))
                if let d = dso {
                    Text([d.c, d.typeName, d.M != nil ? d.n : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.title3).foregroundStyle(Theme.muted)
                    HStack(spacing: 8) {
                        StatPill(icon: "location", text: "\(d.coord.raHMS)  \(d.coord.decDMS)")
                        if let a = d.a { StatPill(icon: "arrow.up.left.and.arrow.down.right", text: a >= 1 ? String(format: "%.0f′", a) : String(format: "%.1f′", a)) }
                        if let m = d.m { StatPill(icon: "sun.max", text: String(format: "mag %.1f", m)) }
                    }
                }
                if let t = target {
                    HStack(spacing: 8) {
                        StatPill(icon: "timer", text: "\(Fmt.duration(t.totalExposure)) total", tint: Theme.accent)
                        StatPill(icon: "square.stack.3d.down.right", text: "\(t.frameCount) frames")
                        StatPill(icon: "moon.stars", text: "\(t.sessionCount) sessions")
                    }
                }
                Spacer(minLength: 0)
            }
            Spacer()
        }
    }

    // MARK: Sessions

    var sessionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom) {
                SectionHeader(title: "Sessions", subtitle: "Pick the nights to combine. Each night is calibrated with its own matching dark.")
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    Button {
                        showStackSheet = true
                    } label: {
                        Label(chosenIsMosaic ? "Build mosaic…" : "Stack \(chosenFrames) frames…", systemImage: chosenIsMosaic ? "square.grid.3x3.fill" : "square.stack.3d.down.right.fill")
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(chosen.isEmpty)
                    if !chosen.isEmpty {
                        Text("\(Fmt.duration(chosenExposure)) of exposure").font(.caption).foregroundStyle(Theme.muted)
                    }
                }
            }
            if chosenMixesFilters {
                Label("You're mixing IR-cut and LP (dual-band) sessions. They record very different colours — stack each filter separately, then use “Combine IR-cut + LP” below.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Theme.warm)
                    .card(padding: 10)
            }
            VStack(spacing: 10) {
                ForEach(sessions) { s in
                    SessionRow(session: s, selected: selected.contains(s.id)) {
                        if selected.contains(s.id) { selected.remove(s.id) } else { selected.insert(s.id) }
                    } inspect: { inspectSession = s } delete: { confirmDeleteSession = s }
                }
            }
        }
    }

    // MARK: Stacks

    var stacksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom) {
                SectionHeader(title: "Stacks", subtitle: stacks.isEmpty ? "Your master images will appear here." : "Click to open in the Studio.")
                if !stacks.isEmpty {
                    Button { showCombine = true } label: { Label("Combine IR-cut + LP…", systemImage: "square.2.layers.3d.top.filled") }
                        .help("Blend a broadband (IR-cut) stack with a dual-band (LP) stack: Ha-boosted RGB, LP luminance, or bicolor")
                }
            }
            if !stacks.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 340), spacing: 16)], spacing: 16) {
                    ForEach(stacks) { s in StackCard(stack: s) { openWindow(id: "studio", value: s.id) } }
                }
            }
        }
    }
}

struct SessionRow: View {
    let session: SessionRecord
    let selected: Bool
    var toggle: () -> Void
    var inspect: () -> Void
    var delete: () -> Void
    @Environment(AppModel.self) private var model
    @State private var thumbs: [URL] = []

    var body: some View {
        HStack(spacing: 14) {
            Button(action: toggle) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title2).foregroundStyle(selected ? Theme.accent : Theme.faint)
            }.buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(Fmt.night(session.night)).font(.headline)
                    FilterBadge(filter: session.filter)
                    if session.isMosaic { StatPill(icon: "square.grid.3x3", text: "Mosaic", tint: Theme.warm) }
                }
                HStack(spacing: 8) {
                    StatPill(icon: "camera.aperture", text: "\(session.frameCount) × \(session.exposure.formatted())s")
                    StatPill(icon: "timer", text: Fmt.duration(session.totalExposure), tint: Theme.accent)
                    if let a = session.start, let b = session.end {
                        StatPill(icon: "clock", text: "\(Fmt.time(a))–\(Fmt.time(b))")
                    }
                }
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(thumbs, id: \.self) { u in
                    AsyncThumb(url: u, maxPixel: 200).frame(width: 46, height: 70).clipShape(RoundedRectangle(cornerRadius: 5))
                }
            }
            Button(action: inspect) { Label("Frames", systemImage: "chart.xyaxis.line") }
            Menu {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([session.folder]) }
                Button("Delete session…", role: .destructive, action: delete)
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).frame(width: 30)
        }
        .card(padding: 12)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(selected ? Theme.accent.opacity(0.5) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .task(id: session.id) {
            let fr = model.library.frames(session: session.id)
            let picks = stride(from: 0, to: fr.count, by: max(1, fr.count / 4)).prefix(4).compactMap { fr[$0].thumbnail }
            thumbs = Array(picks)
        }
    }
}
