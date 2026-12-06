import SwiftUI
import StudioCore

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar()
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
                Label("Targets", systemImage: "square.grid.2x2").tag(SidebarItem.targets)
                Label("All stacks", systemImage: "photo.stack").tag(SidebarItem.stacks)
                Label("Sky atlas", systemImage: "globe.americas").tag(SidebarItem.atlas)
                Label("Sky survey", systemImage: "sparkles").tag(SidebarItem.survey)
            }
            Section("Telescope") {
                HStack {
                    Label("Seestar", systemImage: "scope")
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
                }.tag(SidebarItem.device)
                HStack {
                    Label("Live control", systemImage: "dot.radiowaves.left.and.right")
                    Spacer()
                    if model.live.isConnected {
                        Circle().fill(model.live.status?.slewing == true ? Theme.warm : Theme.good).frame(width: 7, height: 7)
                    }
                }.tag(SidebarItem.live)
                Label("Sky map & plan", systemImage: "binoculars").tag(SidebarItem.skyplan)
                HStack {
                    Label("Activity", systemImage: "gauge.with.dots.needle.67percent")
                    Spacer()
                    if model.runningJobs > 0 { ProgressView().controlSize(.mini) }
                }.tag(SidebarItem.activity)
            }
            if !model.targets.isEmpty {
                Section("Targets") {
                    ForEach(model.targets) { t in
                        HStack {
                            Text(t.name)
                            Spacer()
                            if t.totalExposure > 0 {
                                Text(Fmt.duration(t.totalExposure)).font(.caption).foregroundStyle(Theme.faint)
                            }
                        }.tag(SidebarItem.target(t.name))
                    }
                }
            }
        }
        .listStyle(.sidebar)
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
