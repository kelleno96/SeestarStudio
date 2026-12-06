import SwiftUI
import WebKit
import StudioCore

/// A real, zoomable photograph of the sky (DSS colour survey) with deep-sky objects marked by what they mean to
/// you: already imaged, on tonight's plan, clear from your yard tonight, or just there. Tiles come from the copy
/// in the library ("Sky survey/DSSColor") and fall back to ESA's server — caching what they fetch — so it works
/// offline for everything that was pre-downloaded.
struct SkySurveyView: View {
    @Environment(AppModel.self) private var model
    @State private var web = SkyWebModel()
    @State private var objects: [SurveyObject] = []
    @State private var clearMinutes: [String: Double] = [:]
    @State private var selected: SurveyObject?
    @State private var search = ""
    @State private var showGalaxies = true
    @State private var allGalaxies = false
    @State private var onlyClear = false
    @State private var showFov = true
    @State private var planNames: Set<String> = Set(PlanStore.load().map { $0.name })

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                toolbar
                ZStack(alignment: .bottomLeading) {
                    SkyWebView(model: web)
                    legend.padding(10)
                    if let v = web.view {
                        Text(String(format: "%@  %@  ·  %.1f° across", Astro.formatRA(v.ra), Astro.formatDec(v.dec), v.fov))
                            .font(.caption.monospacedDigit()).padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
                            .frame(maxWidth: .infinity, alignment: .trailing).padding(10)
                    }
                }
            }
            if let s = selected {
                Divider()
                SurveyInfoPanel(object: s, clearMinutes: clearMinutes[s.id], onPlan: planNames.contains(s.planName),
                                addToPlan: { addToPlan(s) }, frame: { web.goTo(s.ra, s.dec, fov: s.frameFov) },
                                close: { selected = nil; web.select(nil) })
                    .frame(width: 320)
            }
        }
        .task { await rebuild() }
        .onChange(of: web.ready) {
            push()
            // Start looking straight up (what's overhead now), or at a target given by the testing hook.
            if let q = UserDefaults.standard.string(forKey: "surveyFind") { search = q; find(); return }
            if let site = model.live.status?.site ?? model.live.horizon?.site {
                web.goTo(Astro.lst(Date(), longitude: site.longitude), site.latitude, fov: 90)
            }
        }
        .onChange(of: showGalaxies) { push() }
        .onChange(of: allGalaxies) { push() }
        .onChange(of: onlyClear) { push() }
        .onChange(of: showFov) { web.setFov(showFov) }
        .onChange(of: web.picked) {
            guard let id = web.picked else { return }
            selected = objects.first { $0.id == id }
            web.select(id)
        }
    }

    var toolbar: some View {
        HStack(spacing: 14) {
            TextField("Find: M 33, NGC 7635, Bubble…", text: $search).textFieldStyle(.roundedBorder).frame(minWidth: 140, maxWidth: 240)
                .onSubmit(find)
            Group {
                Toggle("Galaxies", isOn: $showGalaxies)
                Toggle("Small ones", isOn: $allGalaxies).disabled(!showGalaxies).help("Include small, faint galaxies")
                Toggle("Clear tonight", isOn: $onlyClear).disabled(clearMinutes.isEmpty)
                    .help("Hide objects that aren't in clear sky from your yard for at least an hour tonight")
                Toggle("Frame", isOn: $showFov).help("Show the Seestar's field of view at the centre")
            }
            .lineLimit(1).fixedSize()
            Spacer()
            Menu("Zoom") {
                Button("Whole sky") { web.setFoV(120) }
                Button("Constellation (30°)") { web.setFoV(30) }
                Button("Seestar field (2°)") { web.setFoV(2) }
            }.fixedSize()
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    var legend: some View {
        HStack(spacing: 12) {
            dot("#f2c14e", "Imaged"); dot("#5ab0ff", "On the plan"); dot("#6fdc8c", "Clear tonight"); dot("#c9d1dc", "Other")
        }
        .font(.caption).padding(.horizontal, 8).padding(.vertical, 5)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
    }

    func dot(_ hex: String, _ t: String) -> some View {
        HStack(spacing: 4) { Circle().stroke(Color(hex: hex), lineWidth: 1.5).frame(width: 9, height: 9); Text(t) }
    }

    // MARK: Data

    /// Build the object list and work out what's clear tonight from this yard.
    func rebuild() async {
        let imaged = Set(model.targets.compactMap { Catalogs.shared.resolve($0.name)?.id })
        let planned = Set(PlanStore.load().compactMap { Catalogs.shared.resolve($0.name)?.id })
        planNames = Set(PlanStore.load().map { $0.name })
        objects = SurveyObject.all(imaged: imaged, planned: planned)
        push()
        guard let site = model.live.status?.site ?? model.live.horizon?.site else { return }
        let map = model.live.horizon, objs = objects
        clearMinutes = await Task.detached(priority: .userInitiated) { SurveyObject.clearTonight(objs, site: site, horizon: map) }.value
        push()
    }

    /// Send the filtered, coloured object list to the viewer.
    func push() {
        guard web.ready else { return }
        let list = objects.filter { o in
            if o.isGalaxy && !showGalaxies { return false }
            if o.isGalaxy && !o.showcase && !allGalaxies { return false }
            if !o.isGalaxy && !o.showcase { return false }
            if onlyClear && (clearMinutes[o.id] ?? 0) < 60 && o.status == .other { return false }
            return true
        }.map { o -> [String: Any] in
            var status = o.status
            if status == .other, (clearMinutes[o.id] ?? 0) >= 60 { status = .clear }
            let major = o.status == .imaged || o.status == .plan || o.common != nil || o.name.hasPrefix("M ")
            return ["id": o.id, "name": o.name, "ra": o.ra, "dec": o.dec, "size": o.size, "status": status.rawValue, "major": major]
        }
        web.setObjects(list)
        web.setFov(showFov)
    }

    func find() {
        guard let d = Catalogs.shared.resolve(search.trimmingCharacters(in: .whitespaces)) else {
            model.errorMessage = "Couldn't find “\(search)” in the catalogue."; return
        }
        let o = objects.first { $0.id == d.id } ?? SurveyObject(d, status: .other)
        selected = o
        web.goTo(o.ra, o.dec, fov: o.frameFov)
        web.select(o.id)
    }

    func addToPlan(_ o: SurveyObject) {
        var t = PlanStore.load()
        guard !t.contains(where: { $0.name == o.planName }) else { return }
        t.append(PlanTarget(name: o.planName, coord: SkyCoord(ra: o.ra, dec: o.dec)))
        PlanStore.save(t)
        planNames.insert(o.planName)
        if let i = objects.firstIndex(where: { $0.id == o.id }), objects[i].status != .imaged { objects[i].status = .plan }
        push()
    }
}

// MARK: - Objects

struct SurveyObject: Identifiable, Hashable, Sendable {
    enum Status: String, Sendable { case imaged, plan, clear, other }
    let id: String
    let name: String           // short label: "M 31", "NGC 7000"
    let common: String?
    let type: String
    let ra: Double, dec: Double
    let size: Double           // arcmin (major axis)
    let minor: Double?
    let mag: Double?
    let isGalaxy: Bool
    let showcase: Bool         // shown by default: Messier, named, every nebula / cluster, big or bright galaxies
    var status: Status

    var planName: String { name }
    /// A zoom that shows the whole object with the Seestar frame for scale.
    var frameFov: Double { max(1.8, size / 60 * 2.5) }

    init(_ d: DeepSkyObject, status: Status) {
        id = d.id
        name = d.M.map { "M \($0)" } ?? d.n
        common = d.c
        type = d.t
        ra = d.ra; dec = d.de
        size = d.a ?? 0; minor = d.b; mag = d.m
        isGalaxy = ["G", "GPair", "GTrpl", "GGroup"].contains(d.t)
        showcase = d.M != nil || d.c != nil
            || (!isGalaxy && !["*", "**", "Dup", "NonEx", "Other", "Nova"].contains(d.t))
            || (isGalaxy && ((d.a ?? 0) >= 4 || (d.m ?? 99) <= 11))
        self.status = status
    }

    static func all(imaged: Set<String>, planned: Set<String>) -> [SurveyObject] {
        Catalogs.shared.deepSky.map { d in
            SurveyObject(d, status: imaged.contains(d.id) ? .imaged : planned.contains(d.id) ? .plan : .other)
        }
    }

    /// Minutes tonight each object spends above 15° in clear sky from this yard (10-minute steps).
    static func clearTonight(_ objs: [SurveyObject], site: Site, horizon: HorizonMap?) -> [String: Double] {
        let (start, end) = NightPlanner.nightBounds(site: site, now: Date(), sunAltitude: -12)
        let step: TimeInterval = 600
        let times = stride(from: start.timeIntervalSince1970, to: end.timeIntervalSince1970, by: step).map { Date(timeIntervalSince1970: $0) }
        var out = [String: Double]()
        for o in objs where o.showcase || o.isGalaxy {
            let c = SkyCoord(ra: o.ra, dec: o.dec)
            var n = 0
            for t in times {
                let h = Astro.altAz(c, site: site, date: t)
                if h.alt >= 15, (horizon?.visibility(h, radius: 0.8) ?? 1) >= NightPlanner.Options().minClear { n += 1 }
            }
            if n > 0 { out[o.id] = Double(n) * step / 60 }
        }
        return out
    }

    var typeLabel: String {
        switch type {
        case "G": "Galaxy"
        case "GPair": "Galaxy pair"
        case "GTrpl": "Galaxy triplet"
        case "GGroup": "Galaxy group"
        case "OCl": "Open cluster"
        case "GCl": "Globular cluster"
        case "PN": "Planetary nebula"
        case "Neb": "Nebula"
        case "HII": "Emission nebula (H II)"
        case "EmN": "Emission nebula"
        case "RfN": "Reflection nebula"
        case "SNR": "Supernova remnant"
        case "Cl+N": "Cluster with nebula"
        case "*Ass": "Stellar association"
        default: type
        }
    }

    /// Hydrogen-glow targets: the LP filter helps a lot.
    var wantsLP: Bool { ["HII", "EmN", "SNR", "PN", "Cl+N", "Neb"].contains(type) }
}

// MARK: - Info panel

private struct SurveyInfoPanel: View {
    @Environment(AppModel.self) private var model
    let object: SurveyObject
    let clearMinutes: Double?
    let onPlan: Bool
    var addToPlan: () -> Void
    var frame: () -> Void
    var close: () -> Void
    @State private var plan: NightPlan?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(object.name).font(.title2.weight(.bold))
                        if let c = object.common { Text(c).font(.headline).foregroundStyle(Theme.muted) }
                    }
                    Spacer()
                    Button(action: close) { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(Theme.faint)
                }
                Text(object.typeLabel + (object.status == .imaged ? " · in your library" : "")).font(.callout)
                Group {
                    if object.size > 0 {
                        let fits = object.size / 60 <= 1.15
                        Text(String(format: "Size %.0f′%@ — %@", object.size, object.minor.map { String(format: " × %.0f′", $0) } ?? "",
                                    fits ? "fits the Seestar frame" : String(format: "%.1f× the frame; a mosaic would cover it", object.size / 60 / 1.15)))
                    }
                    if let m = object.mag { Text(String(format: "Magnitude %.1f", m)) }
                    Text(Astro.formatRA(object.ra) + "   " + Astro.formatDec(object.dec)).monospacedDigit()
                    if object.wantsLP { Text("Glows in hydrogen light: use the LP filter.") }
                }
                .font(.caption).foregroundStyle(Theme.muted)

                Divider()
                Text("Tonight from your yard").font(.subheadline.weight(.semibold))
                if let plan {
                    let w = plan.windows(object.planName)
                    let peak = plan.times.map { ($0, Astro.altAz(SkyCoord(ra: object.ra, dec: object.dec), site: plan.site, date: $0).alt) }.max { $0.1 < $1.1 }
                    Text(w.isEmpty ? "Never in clear sky tonight." :
                            "Clear " + Fmt.duration((clearMinutes ?? 0) * 60) + ": " + w.map { "\(Fmt.time($0.0))–\(Fmt.time($0.1))" }.joined(separator: ", "))
                        .font(.callout).foregroundStyle(w.isEmpty ? Theme.bad : Color.primary)
                    if let peak { Text(String(format: "Highest %.0f° at %@", peak.1, Fmt.time(peak.0))).font(.caption).foregroundStyle(Theme.muted) }
                } else {
                    Text("Needs your location — connect once, or map your sky.").font(.caption).foregroundStyle(Theme.muted)
                }

                HStack {
                    Button(onPlan ? "On the plan ✓" : "Add to plan", action: addToPlan).buttonStyle(.borderedProminent).disabled(onPlan)
                    Button("Frame it", action: frame)
                }
                if model.live.isConnected {
                    Button { model.live.goTo(SkyCoord(ra: object.ra, dec: object.dec), name: object.name) } label: {
                        Label("Go to now", systemImage: "scope")
                    }.disabled(model.live.busy != nil || model.runner.isActive)
                }
            }
            .padding(16)
        }
        .task(id: object.id) {
            guard let site = model.live.status?.site ?? model.live.horizon?.site else { plan = nil; return }
            let t = PlanTarget(name: object.planName, coord: SkyCoord(ra: object.ra, dec: object.dec), wantedMinutes: 0)
            let map = model.live.horizon
            plan = await Task.detached { NightPlanner.plan(targets: [t], site: site, horizon: map) }.value
        }
    }
}

// MARK: - Web view + bridge

@MainActor @Observable
final class SkyWebModel {
    struct ViewState: Equatable { var ra: Double; var dec: Double; var fov: Double }
    var ready = false
    var picked: String?
    var view: ViewState?
    @ObservationIgnored weak var webView: WKWebView?

    func js(_ s: String) { webView?.evaluateJavaScript(s, completionHandler: nil) }
    private func json(_ v: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: v)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }
    func setObjects(_ list: [[String: Any]]) { js("studio.setObjects(\(json(list)))") }
    func goTo(_ ra: Double, _ dec: Double, fov: Double?) { js("studio.goTo(\(ra), \(dec), \(fov.map { "\($0)" } ?? "null"))") }
    func select(_ id: String?) { js("studio.select(\(json([id ?? ""]))[0])") }
    func setFov(_ on: Bool) { js("studio.setFov(\(on))") }
    func setFoV(_ deg: Double) { js("studio.setFoV(\(deg))") }

    func receive(_ body: Any) {
        guard let m = body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "ready": ready = true
        case "log": SkyLog.write("\((m["level"] as? String) ?? ""): \((m["msg"] as? String) ?? "")")
        case "pick": picked = nil; picked = m["id"] as? String
        case "view":
            if let ra = m["ra"] as? Double, let dec = m["dec"] as? Double, let fov = m["fov"] as? Double {
                view = ViewState(ra: ra, dec: dec, fov: fov)
            }
        default: break
        }
    }
}

struct SkyWebView: NSViewRepresentable {
    let model: SkyWebModel
    @Environment(AppModel.self) private var app

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()      // tiles are cached on disk by SkyTileHandler; no stale web cache
        cfg.setURLSchemeHandler(SkyTileHandler(surveyRoot: app.library.root.appendingPathComponent("Sky survey")), forURLScheme: "studio")
        cfg.userContentController.add(MessageProxy(model), name: "studio")
        // Forward the page's console and errors to the app log (handy when the viewer misbehaves).
        let hook = """
        (function(){ const send = (lvl, a) => { try { window.webkit.messageHandlers.studio.postMessage({type:'log', level:lvl, msg:Array.from(a).map(String).join(' ')}); } catch(e){} };
          for (const l of ['log','warn','error']) { const o = console[l]; console[l] = function(){ send(l, arguments); o.apply(console, arguments); }; }
          window.addEventListener('error', e => send('error', [e.message + ' @' + e.filename + ':' + e.lineno]));
          window.addEventListener('unhandledrejection', e => send('error', ['unhandled: ' + (e.reason && (e.reason.stack || e.reason))]));
        })();
        """
        cfg.userContentController.addUserScript(WKUserScript(source: hook, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.setValue(false, forKey: "drawsBackground")
        model.webView = w
        w.load(URLRequest(url: URL(string: "studio://app/viewer.html")!))
        return w
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    /// Avoids a retain cycle between the content controller and the model.
    final class MessageProxy: NSObject, WKScriptMessageHandler {
        weak var model: SkyWebModel?
        init(_ m: SkyWebModel) { model = m }
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            let body = message.body
            MainActor.assumeIsolated { model?.receive(body) }
        }
    }
}

/// Serves the viewer page and survey tiles. Tiles come from disk; anything missing is fetched from ESA's
/// server and saved, so browsing fills the local copy in.
final class SkyTileHandler: NSObject, WKURLSchemeHandler {
    static let remote = URL(string: "https://skies.esac.esa.int")!
    let surveyRoot: URL
    private var stopped = Set<ObjectIdentifier>()
    private let lock = NSLock()

    init(surveyRoot: URL) { self.surveyRoot = surveyRoot }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let path = url.path
        if !url.path.hasSuffix(".jpg") { SkyLog.write("request \(url.absoluteString)") }
        if path.hasPrefix("/hips/") {
            let rel = String(path.dropFirst("/hips/".count))          // "DSSColor/Norder6/Dir0/Npix123.jpg"
            let local = surveyRoot.appendingPathComponent(rel)
            if rel.hasSuffix("/properties") {
                // Serve the survey as *ours*: a known survey ID makes the viewer go looking for "official" mirrors,
                // and it takes its tile address from hips_service_url.
                let survey = (rel as NSString).deletingLastPathComponent
                var lines = (try? String(contentsOf: local, encoding: .utf8))?.components(separatedBy: "\n") ?? []
                lines.removeAll { $0.hasPrefix("creator_did") || $0.hasPrefix("hips_service_url") || $0.hasPrefix("hips_status") }
                if lines.isEmpty { return respond(task, url, nil) }
                lines += ["creator_did          = ivo://seestarstudio/local/\(survey)", "hips_status          = private",
                          "hips_service_url     = studio://app/hips/\(survey)"]
                return respond(task, url, Data(lines.joined(separator: "\n").utf8))
            }
            if let d = try? Data(contentsOf: local) { return respond(task, url, d) }
            let remote = Self.remote.appendingPathComponent(rel)
            var req = URLRequest(url: remote, timeoutInterval: 20)
            req.setValue("SeestarStudio-tilecache/1.0", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
                guard let self else { return }
                if let data, (resp as? HTTPURLResponse)?.statusCode == 200 {
                    try? FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data.write(to: local, options: .atomic)
                    DispatchQueue.main.async { self.respond(task, url, data) }
                } else {
                    DispatchQueue.main.async { self.respond(task, url, nil) }
                }
            }.resume()
            return
        }
        let name = (path as NSString).lastPathComponent
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        respond(task, url, Bundle.main.url(forResource: base, withExtension: ext).flatMap { try? Data(contentsOf: $0) })
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock(); stopped.insert(ObjectIdentifier(task)); lock.unlock()
    }

    private func respond(_ task: WKURLSchemeTask, _ url: URL, _ data: Data?) {
        lock.lock(); let gone = stopped.remove(ObjectIdentifier(task)) != nil; lock.unlock()
        if gone { return }
        let types = ["html": "text/html", "js": "text/javascript", "jpg": "image/jpeg", "png": "image/png", "json": "application/json"]
        let mime = types[url.pathExtension.lowercased()] ?? "text/plain"
        let status = data == nil ? 404 : 200
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": mime, "Access-Control-Allow-Origin": "*", "Cache-Control": url.pathExtension == "jpg" ? "max-age=86400" : "no-store"])!
        task.didReceive(resp)
        task.didReceive(data ?? Data())
        task.didFinish()
    }
}

extension Color {
    init(hex: String) {
        let v = UInt32(hex.dropFirst(), radix: 16) ?? 0xffffff
        self.init(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
    }
}

/// Viewer diagnostics, in ~/Library/Logs/SeestarStudio/sky-viewer.log.
enum SkyLog {
    static let url: URL = {
        let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SeestarStudio")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("sky-viewer.log")
    }()
    static func write(_ s: String) {
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: url) }
    }
}
