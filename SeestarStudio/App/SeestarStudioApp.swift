import SwiftUI
import StudioCore

@main
struct SeestarStudioApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("Seestar Studio", id: "main") {
            ContentView()
                .environment(model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1100, minHeight: 720)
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
        .windowStyle(.hiddenTitleBar)

        Settings {
            SettingsView().environment(model).preferredColorScheme(.dark)
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Form {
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
        .frame(width: 560, height: 460)
    }
}
