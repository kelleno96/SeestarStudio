import SwiftUI
import StudioCore

@main
struct SeestarStudioApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("Seestar Studio", id: "main") {
            ThemeHost {
                ContentView()
                    .environment(model)
                    .preferredColorScheme(.dark)
                    .frame(minWidth: 1100, minHeight: 720)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Library") {
                Button("Import from Seestar…") { model.showImportSheet = true }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Refresh") { model.refresh(); model.detectDevice() }
                    .keyboardShortcut("r", modifiers: [.command])
            }
        }

        WindowGroup("Studio", id: "studio", for: String.self) { $stackID in
            ThemeHost {
                if let id = stackID, let stack = model.stacks.first(where: { $0.id == id }) {
                    StudioView(stack: stack)
                        .environment(model)
                        .preferredColorScheme(.dark)
                        .frame(minWidth: 1100, minHeight: 700)
                } else {
                    EmptyState(icon: "photo", title: "Stack not found", message: "It may have been deleted.")
                        .preferredColorScheme(.dark)
                }
            }
        }
        .windowStyle(.hiddenTitleBar)

        Settings {
            ThemeHost {
                SettingsView().environment(model).preferredColorScheme(.dark)
            }
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var store = ThemeStore.shared
    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: Binding(get: { store.palette }, set: { store.select($0) })) {
                    ForEach(ThemePalette.all, id: \.id) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(store.palette.id == "night"
                     ? "Pure black and red — easy on eyes adapted to the dark."
                     : "The usual look.")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
            LocationSettings()
            AgentSettings()
            Section("Library") {
                LabeledContent("Location") {
                    Text(model.library.root.path).textSelection(.enabled).foregroundStyle(Theme.muted)
                }
                Button("Choose Another Library Folder…") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                    if p.runModal() == .OK, let u = p.url { model.changeLibrary(to: u) }
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.library.root]) }
            }
            Section("Engine") {
                LabeledContent("GPU", value: GPU.shared.name)
                LabeledContent("Star catalogue", value: Catalogs.shared.hasStarCatalog ? "Tycho-2 installed" : "Missing")
                LabeledContent("Deep-sky catalogue", value: "\(Catalogs.shared.deepSky.count) objects (OpenNGC)")
            }
            Section("Credits") {
                Text("Star positions & colours: Tycho-2 catalogue (Høg et al. 2000, ESA/CDS). Deep-sky objects: OpenNGC by Mattia Verga (CC BY-SA 4.0). Constellation lines & star names: d3-celestial by Olaf Frohn (BSD-3).")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 760)
    }
}

/// Settings › Agents: the MCP server an AI agent connects to, and whether it may drive the scope.
struct AgentSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("agentEnabled") private var enabled = true
    @AppStorage("agentControl") private var control = false

    var body: some View {
        Section("Agents") {
            Toggle("Let AI agents talk to Seestar Studio", isOn: $enabled)
                .onChange(of: enabled) { if enabled { model.agentServer?.start() } else { model.agentServer?.stop() } }
            if enabled, let s = model.agentServer {
                LabeledContent("MCP server") {
                    HStack(spacing: 8) {
                        Circle().fill(s.running ? Theme.good : Theme.warm).frame(width: 7, height: 7)
                        Text(AgentServer.url).textSelection(.enabled).foregroundStyle(Theme.muted)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(AgentServer.url, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless).help("Copy")
                    }
                }
                if let e = s.error { Text(e).font(.caption).foregroundStyle(Theme.warm) }
                if let c = s.lastCall {
                    Text("Last used by \(s.clientName ?? "an agent"): \(c.tool) at \(Fmt.time(c.at))").font(.caption).foregroundStyle(Theme.muted)
                }
            }
            Toggle("Allow agents to control the scope", isOn: $control).disabled(!enabled)
            Text(control
                 ? "Agents can point the scope and start or stop a plan run. You'll be asked to confirm each time."
                 : "Agents can look at tonight, your plan and your library, and edit the plan. They can't move the scope.")
                .font(.caption).foregroundStyle(Theme.muted)
        }
    }
}

/// Settings › Location: where you observe from. The Seestar reports its own location (its phone app sets it);
/// typing one here lets you plan before the scope has ever connected.
struct LocationSettings: View {
    @Environment(AppModel.self) private var model
    @State private var lat = ""
    @State private var lon = ""

    var body: some View {
        @Bindable var live = model.live
        Section("Location") {
            Picker("Plan for", selection: $live.useManualSite) {
                Text("The Seestar's location").tag(false)
                Text("A location I set").tag(true)
            }
            HStack {
                TextField("Latitude", text: $lat, prompt: Text("Latitude, e.g. 51.48"))
                TextField("Longitude", text: $lon, prompt: Text("Longitude, e.g. -0.01"))
                Button("Set") { commit() }.disabled(parsed == nil)
                if live.manualSite != nil {
                    Button("Clear") { live.manualSite = nil; lat = ""; lon = "" }
                }
            }
            .onSubmit(commit)
            Text(status).font(.caption).foregroundStyle(Theme.muted)
            Text("North and east are positive (west is negative). Two decimals (about 1 km) is plenty. Your location stays on this Mac: sky pictures are fetched by object position only, and agents you connect see it rounded to about 10 km.")
                .font(.caption).foregroundStyle(Theme.faint)
        }
        .onAppear {
            if let s = live.manualSite { lat = String(format: "%.4f", s.latitude); lon = String(format: "%.4f", s.longitude) }
        }
    }

    var parsed: Site? {
        guard let a = Double(lat.trimmingCharacters(in: .whitespaces)), let b = Double(lon.trimmingCharacters(in: .whitespaces)),
              abs(a) <= 90, abs(b) <= 180 else { return nil }
        return Site(latitude: a, longitude: b)
    }

    func commit() { if let p = parsed { model.live.manualSite = p } }

    var status: String {
        let live = model.live
        func fmt(_ s: Site) -> String {
            String(format: "%.2f° %@, %.2f° %@", abs(s.latitude), s.latitude >= 0 ? "N" : "S", abs(s.longitude), s.longitude >= 0 ? "E" : "W")
        }
        guard let s = live.site else { return "No location yet: connect to the Seestar once, or set one above." }
        let fromScope = live.scopeSite != nil && (!live.useManualSite || live.manualSite == nil)
        return "Planning for \(fmt(s)), " + (fromScope ? "from the Seestar." : "as you set it.")
    }
}
