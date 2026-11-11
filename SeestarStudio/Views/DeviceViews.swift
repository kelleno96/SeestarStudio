import SwiftUI
import StudioCore

struct DeviceView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Seestar").font(.largeTitle.weight(.bold))
                if let root = model.mountedDevice {
                    HStack(spacing: 16) {
                        Image(systemName: "scope").font(.system(size: 40)).foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Connected: \(root.lastPathComponent)").font(.title3.weight(.semibold))
                            Text(root.path).font(.caption).foregroundStyle(Theme.muted)
                            if model.scanning { ProgressView().controlSize(.small) }
                            else if let s = model.deviceScan {
                                Text("\(s.newFrameCount) new frames in \(s.sessions.count) sessions (\(Fmt.bytes(s.newBytes))) · \(s.seestarStacks.count) new Seestar stacks · \(s.darks.count) new master darks")
                                    .foregroundStyle(Theme.muted)
                            }
                        }
                        Spacer()
                        Button("Rescan") { model.scan(root) }
                        Button { model.showImportSheet = true } label: { Label("Import…", systemImage: "square.and.arrow.down") }
                            .buttonStyle(.borderedProminent)
                            .disabled((model.deviceScan?.newFrameCount ?? 0) == 0 && (model.deviceScan?.seestarStacks.isEmpty ?? true) && (model.deviceScan?.darks.isEmpty ?? true))
                    }.card()
                } else {
                    EmptyState(icon: "cable.connector", title: "No Seestar connected",
                               message: "Plug the Seestar into your Mac with USB (or mount its storage in Finder). Seestar Studio watches for it and offers to import new captures automatically — it never sends commands to the telescope.")
                }
                if let msg = model.importer.finishedMessage {
                    Label(msg, systemImage: "checkmark.circle").foregroundStyle(Theme.good)
                }
                tips
            }.padding(28)
        }
    }

    var tips: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Capture tips for better stacks").font(.headline)
            Label("Turn on \"Save every frame\" in the Seestar app so the raw subs are kept — that's what Seestar Studio stacks.", systemImage: "square.stack.3d.down.right")
            Label("The Seestar's dark library is imported automatically; each night is calibrated with the dark nearest its sensor temperature.", systemImage: "moon.dust")
            Label("Use the LP (dual-band) filter for emission nebulae under light pollution, IR-cut for galaxies and clusters. Stack them separately.", systemImage: "camera.filters")
            Label("Several nights on one target add up: pick them all on the target page and they're aligned and combined together.", systemImage: "calendar.badge.plus")
        }
        .font(.callout).foregroundStyle(Theme.muted)
        .card()
    }
}

struct ImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "square.and.arrow.down.on.square").font(.title).foregroundStyle(Theme.accent)
                VStack(alignment: .leading) {
                    Text("Import captures").font(.title2.weight(.bold))
                    Text(model.deviceScan.map { "From \($0.deviceName)" } ?? "Scanning…").foregroundStyle(Theme.muted)
                }
                Spacer()
            }
            if model.scanning || model.deviceScan == nil {
                HStack { ProgressView(); Text("Looking for new captures…") }.frame(maxWidth: .infinity, minHeight: 200)
            } else if let s = model.deviceScan {
                if s.sessions.isEmpty {
                    Text(s.seestarStacks.isEmpty && s.darks.isEmpty ? "Everything on the device is already in your library. 🎉" :
                            "No new sub-frames, but \(s.seestarStacks.count) Seestar stacks and \(s.darks.count) darks will be imported.")
                        .foregroundStyle(Theme.muted).frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    HStack {
                        Button("Select all") { selected = Set(s.sessions.map { $0.id }) }
                        Button("Select none") { selected = [] }
                        Spacer()
                        let chosen = s.sessions.filter { selected.contains($0.id) }
                        Text("\(chosen.reduce(0) { $0 + $1.newFiles.count }) frames · \(Fmt.bytes(chosen.reduce(0) { $0 + $1.bytes }))").foregroundStyle(Theme.muted)
                    }
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(s.sessions) { p in
                                HStack(spacing: 12) {
                                    Image(systemName: selected.contains(p.id) ? "checkmark.square.fill" : "square")
                                        .foregroundStyle(selected.contains(p.id) ? Theme.accent : Theme.faint).font(.title3)
                                    AsyncThumb(url: p.thumbnail, maxPixel: 160).frame(width: 40, height: 60).clipShape(RoundedRectangle(cornerRadius: 5))
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(p.target).font(.headline)
                                            FilterBadge(filter: p.filter)
                                            if p.isMosaic { StatPill(icon: "square.grid.3x3", text: "Mosaic", tint: Theme.warm) }
                                        }
                                        Text("\(Fmt.night(p.night)) · \(p.newFiles.count) new × \(p.exposure.formatted())s = \(Fmt.duration(Double(p.newFiles.count) * p.exposure))")
                                            .font(.caption).foregroundStyle(Theme.muted)
                                    }
                                    Spacer()
                                    Text(Fmt.bytes(p.bytes)).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                                }
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 10).fill(selected.contains(p.id) ? Theme.accent.opacity(0.08) : Theme.card))
                                .contentShape(Rectangle())
                                .onTapGesture { if selected.contains(p.id) { selected.remove(p.id) } else { selected.insert(p.id) } }
                            }
                        }
                    }.frame(minHeight: 260, maxHeight: 420)
                }
                if !s.darks.isEmpty || !s.seestarStacks.isEmpty {
                    Label("Also importing \(s.darks.count) master darks and \(s.seestarStacks.count) Seestar stacks (for comparison and the atlas).", systemImage: "plus.circle")
                        .font(.caption).foregroundStyle(Theme.muted)
                }
            }
            if model.importer.running {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: model.importer.progress.fraction)
                    HStack {
                        Text(model.importer.progress.message).font(.caption).lineLimit(1)
                        Spacer()
                        Text("\(Fmt.bytes(Int64(model.importer.progress.bytesPerSecond)))/s").font(.caption.monospacedDigit())
                    }.foregroundStyle(Theme.muted)
                }
            }
            HStack {
                Text("Files are copied to your Mac; nothing is deleted from the Seestar.").font(.caption).foregroundStyle(Theme.faint)
                Spacer()
                if model.importer.running {
                    Button("Stop") { model.importer.cancel.cancel() }
                    Button("Hide") { dismiss() }
                } else {
                    Button("Not now") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button {
                        model.startImport(selected)
                    } label: { Label("Import", systemImage: "arrow.down.circle.fill").padding(.horizontal, 6) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.deviceScan == nil || (selected.isEmpty && (model.deviceScan?.darks.isEmpty ?? true) && (model.deviceScan?.seestarStacks.isEmpty ?? true)))
                }
            }
        }
        .padding(24)
        .frame(width: 720)
        .background(Theme.panel)
        .onAppear { selected = Set(model.deviceScan?.sessions.map { $0.id } ?? []) }
        .onChange(of: model.deviceScan?.sessions.count) { selected = Set(model.deviceScan?.sessions.map { $0.id } ?? []) }
        .onChange(of: model.importer.running) { _, running in if !running && model.importer.finishedMessage?.hasPrefix("Imported") == true { dismiss() } }
    }
}

struct ActivityView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Activity").font(.largeTitle.weight(.bold))
                if model.jobs.isEmpty {
                    EmptyState(icon: "gauge.with.dots.needle.33percent", title: "Nothing running", message: "Stacks you start appear here with a live preview of the image building up.")
                }
                ForEach(model.jobs) { job in JobCard(job: job) }
            }.padding(28)
        }
    }
}

struct JobCard: View {
    let job: StackJob
    @Environment(\.openWindow) private var openWindow
    @State private var showFrames = false

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            ZStack {
                Rectangle().fill(Color.black)
                if let p = job.preview {
                    Image(nsImage: p).resizable().aspectRatio(contentMode: .fit)
                } else {
                    ProgressView().controlSize(.large)
                }
            }
            .frame(width: 220, height: 320)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(job.title).font(.title3.weight(.semibold))
                    Spacer()
                    stateBadge
                }
                Text("\(job.target) · \(job.frameCount) frames · started \(Fmt.time(job.started))").foregroundStyle(Theme.muted)
                if job.state == .running {
                    ProgressView(value: job.overallFraction) { Text(job.phase.rawValue).font(.callout.weight(.medium)) }
                    Text(job.message).font(.caption).foregroundStyle(Theme.muted)
                    Button("Cancel", role: .destructive) { job.cancel() }
                } else {
                    Text(job.message).font(.callout).foregroundStyle(job.state == .failed ? Theme.bad : Theme.muted)
                }
                if !job.reports.isEmpty {
                    let acc = job.reports.filter { $0.accepted }.count
                    HStack {
                        StatPill(icon: "checkmark.circle", text: "\(acc) accepted", tint: Theme.good)
                        StatPill(icon: "xmark.circle", text: "\(job.reports.count - acc) rejected", tint: job.reports.count - acc > 0 ? Theme.warm : Theme.muted)
                        Button("Frame report…") { showFrames = true }
                    }
                }
                if let n = job.note { Label(n, systemImage: "info.circle").font(.caption).foregroundStyle(Theme.warm) }
                if job.allResults.count > 1 {
                    HStack {
                        Text("Also made:").font(.caption).foregroundStyle(Theme.muted)
                        ForEach(job.allResults.filter { $0.id != job.result?.id }) { r in
                            Button(r.title.components(separatedBy: " · ").last ?? r.title) { openWindow(id: "studio", value: r.id) }
                                .controlSize(.small)
                        }
                    }
                }
                if let rec = job.result {
                    HStack {
                        Button { openWindow(id: "studio", value: rec.id) } label: { Label("Open in Studio", systemImage: "wand.and.stars") }
                            .buttonStyle(.borderedProminent)
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([rec.fits]) }
                        if FileManager.default.fileExists(atPath: rec.folder.appendingPathComponent("rejection.jpg").path) {
                            Button("Rejection map…") { NSWorkspace.shared.open(rec.folder.appendingPathComponent("rejection.jpg")) }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .card()
        .sheet(isPresented: $showFrames) { FrameReportView(reports: job.reports) }
    }

    @ViewBuilder var stateBadge: some View {
        switch job.state {
        case .running: ProgressView().controlSize(.small)
        case .done: Label("Done", systemImage: "checkmark.seal.fill").foregroundStyle(Theme.good)
        case .failed: Label("Failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.bad)
        case .cancelled: Label("Cancelled", systemImage: "stop.circle").foregroundStyle(Theme.muted)
        }
    }
}

struct FrameReportView: View {
    let reports: [FrameReport]
    @Environment(\.dismiss) private var dismiss
    @State private var sort = [KeyPathComparator(\FrameReport.name)]

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Frame report").font(.title2.weight(.bold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Table(reports.sorted(using: sort), sortOrder: $sort) {
                TableColumn("") { r in Image(systemName: r.accepted ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(r.accepted ? Theme.good : Theme.bad) }.width(22)
                TableColumn("Frame", value: \.name)
                TableColumn("FWHM") { r in Text(r.metrics.map { String(format: "%.2f", $0.fwhm) } ?? "—").monospacedDigit() }.width(60)
                TableColumn("Stars") { r in Text(r.metrics.map { "\($0.starCount)" } ?? "—").monospacedDigit() }.width(55)
                TableColumn("Rotation") { r in Text(r.rotation.map { String(format: "%.2f°", $0) } ?? "—").monospacedDigit() }.width(70)
                TableColumn("Weight") { r in Text(r.weight.map { String(format: "%.2f", $0) } ?? "—").monospacedDigit() }.width(60)
                TableColumn("Dark") { r in Text(r.dark.map { _ in String(format: "×%.2f", r.darkScale ?? 1) } ?? "—").monospacedDigit() }.width(60)
                TableColumn("Note") { r in Text(r.reason ?? "").foregroundStyle(Theme.warm) }
            }
        }
        .padding(20).frame(width: 980, height: 640).background(Theme.panel)
    }
}
