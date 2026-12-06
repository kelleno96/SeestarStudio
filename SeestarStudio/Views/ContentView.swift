import SwiftUI
import StudioCore

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar()
                .modifier(NightSkin())
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
        } detail: {
            ZStack {
                Theme.bg.ignoresSafeArea()
                switch model.selection ?? .targets {
                case .targets: TargetsView()
                case .stacks: StacksGalleryView()
                case .atlas: AtlasView()
                case .survey: SkySurveyView()
                case .device: DeviceView()
                case .live: LiveView()
                case .skyplan: SkyPlanView()
                case .activity: ActivityView()
                case .target(let name): TargetDetailView(targetName: name)
                }
            }
        }
        .tint(Theme.accent)
        .modifier(NightSkin())
        .onAppear {
            // Testing hook: `-studio <target>` opens the newest stack of that target.
            if let t = UserDefaults.standard.string(forKey: "studio"), let s = model.stacks.first(where: { $0.target == t && $0.kind != .seestar }) {
                openWindow(id: "studio", value: s.id)
            }
        }
        .sheet(isPresented: $model.showImportSheet) { ImportSheet().environment(model) }
        .alert("Something went wrong", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model

    private var night: Bool { Theme.palette.id == "night" }

    /// Night vision draws everything itself: the system selection highlight and the multicolour
    /// sidebar icons both ignore `.tint`, so selected rows get a solid accent block with black
    /// text and icons are plain red.
    @ViewBuilder private func row<Content: View>(for tag: SidebarItem, @ViewBuilder _ content: () -> Content) -> some View {
        let sel = night && model.selection == tag
        content()
            .foregroundStyle(sel ? Color.black : (night ? Theme.fg : Color.primary))
            .listRowBackground(RoundedRectangle(cornerRadius: 6)
                .fill(sel ? Theme.accent : Color.clear)
                .padding(.horizontal, 5))
    }

    @ViewBuilder private func iconLabel(_ title: String, _ system: String) -> some View {
        if night {
            HStack(spacing: 6) { Image(systemName: system).frame(width: 16); Text(title) }
        } else {
            Label(title, systemImage: system)
        }
    }

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "sparkle").foregroundStyle(Theme.accent)
                    Text("Seestar Studio").font(.headline)
                }
                .padding(.vertical, 6)
                .selectionDisabled()
            }
            Section("Library") {
                row(for: .targets) { iconLabel("Targets", "square.grid.2x2") }.tag(SidebarItem.targets)
                row(for: .stacks) { iconLabel("All stacks", "photo.stack") }.tag(SidebarItem.stacks)
                row(for: .atlas) { iconLabel("Sky atlas", "globe.americas") }.tag(SidebarItem.atlas)
                row(for: .survey) { iconLabel("Sky survey", "sparkles") }.tag(SidebarItem.survey)
            }
            Section("Telescope") {
                row(for: .device) {
                    HStack {
                        iconLabel("Seestar", "scope")
                        Spacer()
                        if model.mountedDevice != nil {
                            let n = model.deviceScan?.newFrameCount ?? 0
                            if n > 0 {
                                Text("\(n) new").font(.caption2.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Theme.accent)).foregroundStyle(.black)
                            } else {
                                Circle().fill(Theme.good).frame(width: 7, height: 7)
                            }
                        }
                    }
                }.tag(SidebarItem.device)
                row(for: .live) {
                    HStack {
                        iconLabel("Live control", "dot.radiowaves.left.and.right")
                        Spacer()
                        if model.live.isConnected {
                            Circle().fill(model.live.status?.slewing == true ? Theme.warm : Theme.good).frame(width: 7, height: 7)
                        }
                    }
                }.tag(SidebarItem.live)
                row(for: .skyplan) { iconLabel("Sky map & plan", "binoculars") }.tag(SidebarItem.skyplan)
                row(for: .activity) {
                    HStack {
                        iconLabel("Activity", "gauge.with.dots.needle.67percent")
                        Spacer()
                        if model.runningJobs > 0 { ProgressView().controlSize(.mini) }
                    }
                }.tag(SidebarItem.activity)
            }
            if !model.targets.isEmpty {
                Section("Targets") {
                    ForEach(model.targets) { t in
                        row(for: .target(t.name)) {
                            HStack {
                                Text(t.name)
                                Spacer()
                                if t.totalExposure > 0 {
                                    Text(Fmt.duration(t.totalExposure)).font(.caption).foregroundStyle(Theme.faint)
                                }
                            }
                        }.tag(SidebarItem.target(t.name))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .background(SuppressListSelectionHighlight(active: night))
        .safeAreaInset(edge: .bottom) {
            if model.importer.running {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Importing…").font(.caption.weight(.semibold))
                    ProgressView(value: model.importer.progress.fraction)
                    Text(Fmt.bytes(Int64(model.importer.progress.bytesPerSecond)) + "/s").font(.caption2).foregroundStyle(Theme.muted)
                }
                .padding(12)
            }
        }
    }
}

/// macOS paints the sidebar selection with the system accent colour and ignores `.tint`. In night
/// vision the rows draw their own highlight, so switch the table's own highlight off.
struct SuppressListSelectionHighlight: NSViewRepresentable {
    let active: Bool

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard active else { return }
        DispatchQueue.main.async {
            var v: NSView? = nsView
            while let cur = v {
                if let table = cur as? NSTableView {
                    table.selectionHighlightStyle = .none
                    return
                }
                v = cur.superview
            }
        }
    }
}
