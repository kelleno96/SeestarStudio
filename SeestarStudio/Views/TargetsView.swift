import SwiftUI
import StudioCore

struct TargetsView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""

    var filtered: [TargetSummary] {
        search.isEmpty ? model.targets : model.targets.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                if model.targets.isEmpty {
                    EmptyState(icon: "scope", title: "Your sky, collected",
                               message: model.mountedDevice != nil
                               ? "Your Seestar is connected. Import its captures to start building your library."
                               : "Connect your Seestar over USB or mount it in Finder — new captures are detected automatically. You can also import any folder of Seestar files.")
                    HStack {
                        Spacer()
                        if model.mountedDevice != nil {
                            Button { model.showImportSheet = true } label: { Label("Import from Seestar", systemImage: "square.and.arrow.down") }
                                .buttonStyle(.borderedProminent)
                        }
                        Button { pickFolder() } label: { Label("Import a folder…", systemImage: "folder") }
                        Spacer()
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 360), spacing: 18)], spacing: 18) {
                        ForEach(filtered) { t in
                            Button { model.selection = .target(t.name) } label: { TargetCard(target: t) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(28)
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search targets")
    }

    var header: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Targets").font(.largeTitle.weight(.bold))
                let total = model.targets.reduce(0) { $0 + $1.totalExposure }
                let frames = model.targets.reduce(0) { $0 + $1.frameCount }
                if !model.targets.isEmpty {
                    Text("\(model.targets.count) objects · \(frames) frames · \(Fmt.duration(total)) of photons collected")
                        .foregroundStyle(Theme.muted)
                }
            }
            Spacer()
            Button { pickFolder() } label: { Label("Import folder", systemImage: "folder.badge.plus") }
            if model.mountedDevice != nil {
                Button { model.showImportSheet = true } label: { Label("Import from Seestar", systemImage: "square.and.arrow.down") }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    func pickFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false
        p.message = "Choose a Seestar volume, its MyWorks folder, or any folder of Seestar .fit captures"
        if p.runModal() == .OK, let u = p.url { model.importFolder(u) }
    }
}

struct TargetCard: View {
    let target: TargetSummary
    @State private var hover = false

    var dso: DeepSkyObject? { Catalogs.shared.resolve(target.name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                AsyncThumb(url: target.heroPreview, maxPixel: 600)
                    .frame(height: 190)
                    .scaleEffect(hover ? 1.04 : 1)
                LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.name).font(.title2.weight(.bold))
                    if let d = dso {
                        Text([d.c, d.typeName].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.white.opacity(0.75))
                    }
                }.padding(12)
            }
            .frame(height: 190)
            .clipped()
            .contentShape(Rectangle())
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    StatPill(icon: "timer", text: Fmt.duration(target.totalExposure), tint: Theme.accent)
                    StatPill(icon: "moon.stars", text: "\(target.sessionCount) session\(target.sessionCount == 1 ? "" : "s")")
                    if target.stackCount > 0 { StatPill(icon: "photo.stack", text: "\(target.stackCount)") }
                }
                HStack(spacing: 6) {
                    ForEach(target.filters, id: \.self) { FilterBadge(filter: $0) }
                    if target.hasMosaic { StatPill(icon: "square.grid.3x3", text: "Mosaic", tint: Theme.warm) }
                    Spacer()
                    if let n = target.lastNight { Text(n).font(.caption).foregroundStyle(Theme.faint) }
                }
            }
            .padding(12)
        }
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(hover ? Theme.accent.opacity(0.6) : Theme.stroke))
        .shadow(color: .black.opacity(hover ? 0.5 : 0.2), radius: hover ? 18 : 8, y: 6)
        .onHover { h in withAnimation(.easeOut(duration: 0.18)) { hover = h } }
    }
}

struct StacksGalleryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("All stacks").font(.largeTitle.weight(.bold))
                if model.stacks.isEmpty {
                    EmptyState(icon: "photo.stack", title: "No stacks yet", message: "Open a target and press Stack to create your first master image.")
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 260, maximum: 380), spacing: 18)], spacing: 18) {
                        ForEach(model.stacks) { s in
                            StackCard(stack: s) { openWindow(id: "studio", value: s.id) }
                        }
                    }
                }
            }.padding(28)
        }
    }
}

struct StackCard: View {
    let stack: StackRecord
    var open: () -> Void
    @Environment(AppModel.self) private var model
    @State private var hover = false
    @State private var confirmDelete = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                AsyncThumb(url: stack.preview ?? stack.fits, maxPixel: 600)
                    .frame(height: 200).clipped()
                    .overlay(alignment: .topTrailing) {
                        if hover {
                            Button { confirmDelete = true } label: {
                                Image(systemName: "trash").font(.callout.weight(.semibold)).padding(7)
                                    .background(Circle().fill(.black.opacity(0.6)))
                            }
                            .buttonStyle(.plain).foregroundStyle(.white).padding(8)
                            .help(stack.kind == .seestar ? "Remove from library (the Seestar file stays)" : "Delete this stack (frames are kept)")
                        }
                    }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(stack.target).font(.headline)
                        Spacer()
                        kindBadge
                    }
                    Text(stack.title).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                    HStack(spacing: 6) {
                        StatPill(icon: "timer", text: Fmt.duration(stack.totalExposure), tint: Theme.accent)
                        StatPill(icon: "square.stack.3d.down.right", text: "\(stack.frameCount)")
                        if let f = stack.fwhm { StatPill(icon: "scope", text: String(format: "%.1f px", f)) }
                    }
                }.padding(12)
            }
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(hover ? Theme.accent.opacity(0.6) : Theme.stroke))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .contextMenu {
            Button("Open in Studio", action: open)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([stack.fits]) }
            Divider()
            Button(stack.kind == .seestar ? "Remove from library" : "Delete stack…", role: .destructive) { confirmDelete = true }
        }
        .confirmationDialog("Delete this stack?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { model.library.deleteStack(stack); model.refresh() }
        } message: { Text(stack.kind == .seestar ? "The Seestar file stays on disk." : "The master image and its edits go to the Trash. Your frames stay.") }
    }

    @ViewBuilder var kindBadge: some View {
        switch stack.kind {
        case .seestar: Text("Seestar").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(Color.white.opacity(0.1)))
        case .mosaic: Text("Mosaic").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(Theme.warm.opacity(0.25))).foregroundStyle(Theme.warm)
        case .stack: Text(stack.drizzle > 1 ? "Drizzle \(stack.drizzle)×" : "Stack").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(Theme.accent.opacity(0.2))).foregroundStyle(Theme.accent)
        }
    }
}
