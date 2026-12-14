import AppKit
import StudioCore

/// What an agent can do with Seestar Studio. Three kinds of tool:
/// - looking (tonight, targets, one object, the plan, the library, the scope): always allowed;
/// - editing the plan (add, remove, frame, options, show in the app): changes show on the plan page;
/// - driving the scope (go to, start/stop a run): only when Settings › Agents allows it, and the app asks
///   you to confirm each one.
@MainActor
final class AgentTools {
    unowned let model: AppModel
    init(model: AppModel) { self.model = model }

    var plan: PlanModel { model.planner }
    var live: LiveModel { model.live }

    /// One frame's field, as text: "81′ × 144′".
    static var fieldText: String { "\(Int(Framing.fieldShort.rounded()))′ × \(Int(Framing.fieldLong.rounded()))′" }

    static var instructions: String { """
    Seestar Studio plans and runs deep-sky imaging nights for a Seestar smart telescope (a small refractor; \
    one frame covers \(fieldText); built-in LP dual-band and IR-cut filters) from the user's own yard. \
    The user has mapped which parts of their sky are blocked by trees and roofs, so "clear" here means \
    above 25° and in open sky from their spot, not just above the horizon.

    Start with get_tonight for the night's shape (darkness, Moon, the plan so far). Use find_targets to \
    suggest things (by type, by word, or what's clear at a given time) and object_details before \
    recommending a specific object: it gives the clear windows and altitude through the night. \
    get_library tells you what they've already imaged and for how long.

    Plan edits (add_to_plan, update_plan_target, remove_from_plan, set_plan_options) change the plan the \
    user sees in the app straight away; say what you changed. show_in_app opens an object on the plan page \
    so the user can see it. Times are local, 24-hour "HH:MM"; a time after midnight belongs to the same night.

    Scope control (goto_target, start_plan_run, stop_run) only works when the user has allowed it in the \
    app's Settings, and the app asks them to confirm each one. Don't call these unless the user asks you to.
    """ }

    // MARK: Registry

    struct ToolError: Error { let message: String; init(_ m: String) { message = m } }

    struct Tool {
        let name: String
        let title: String
        let description: String
        let properties: [String: Any]
        let required: [String]
        var readOnly = true
        var destructive = false
        let run: @MainActor ([String: Any]) async throws -> Any
    }

    lazy var tools: [Tool] = makeTools()

    func has(_ name: String) -> Bool { tools.contains { $0.name == name } }

    func list() -> [[String: Any]] {
        tools.map { t in
            var schema: [String: Any] = ["type": "object", "properties": t.properties, "additionalProperties": false]
            if !t.required.isEmpty { schema["required"] = t.required }
            return [
                "name": t.name, "title": t.title, "description": t.description, "inputSchema": schema,
                "annotations": ["title": t.title, "readOnlyHint": t.readOnly, "destructiveHint": t.destructive,
                                "idempotentHint": t.readOnly, "openWorldHint": false],
            ]
        }
    }

    func call(_ name: String, _ args: [String: Any]) async -> [String: Any] {
        guard let t = tools.first(where: { $0.name == name }) else { return Self.failure("Unknown tool \(name)") }
        do {
            let r = try await t.run(args)
            let data = try JSONSerialization.data(withJSONObject: Self.clean(r), options: [.sortedKeys, .withoutEscapingSlashes])
            return ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]], "isError": false]
        } catch let e as ToolError {
            return Self.failure(e.message)
        } catch {
            return Self.failure(error.localizedDescription)
        }
    }

    static func failure(_ m: String) -> [String: Any] { ["content": [["type": "text", "text": m]], "isError": true] }

    /// JSON can't hold NaN or infinity; round doubles so results stay short.
    static func clean(_ v: Any) -> Any {
        switch v {
        case let d as Double: return d.isFinite ? NSDecimalNumber(string: String(format: "%.2f", d)) : NSNull()
        case let a as [Any]: return a.map(clean)
        case let o as [String: Any]: return o.mapValues(clean)
        default: return v
        }
    }

    // MARK: Small helpers

    static let hhmm: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
    func t(_ d: Date) -> String { Self.hhmm.string(from: d) }

    func string(_ a: [String: Any], _ k: String) -> String? {
        (a[k] as? String).map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
    }
    func number(_ a: [String: Any], _ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue ?? (a[k] as? String).flatMap(Double.init) }
    func bool(_ a: [String: Any], _ k: String) -> Bool? { (a[k] as? Bool) ?? (a[k] as? NSNumber)?.boolValue }

    /// Plan and catalogue for tonight, or an explanation of why there aren't any.
    func night() async throws -> (Site, Tonight) {
        await plan.refreshIfNeeded()
        guard let site = plan.site else {
            throw ToolError("Seestar Studio doesn't know where the scope is yet. Ask the user to connect to the Seestar once (Live control), or to map their sky.")
        }
        guard let t = plan.tonight else { throw ToolError("Tonight's sky isn't computed yet; try again in a moment.") }
        return (site, t)
    }

    /// "23:40", "01:15" (after midnight = same night) or ISO 8601.
    func parseTime(_ s: String, _ n: Tonight) throws -> Date {
        if let d = ISO8601DateFormatter().date(from: s) { return d }
        let parts = s.lowercased().replacingOccurrences(of: " ", with: "").split(separator: ":")
        guard parts.count == 2, var h = Int(parts[0].prefix(2)), let m = Int(parts[1].prefix(2)) else {
            throw ToolError("Couldn't read the time “\(s)”. Use HH:MM (24-hour), for example 23:30 or 01:15.")
        }
        if parts[1].hasSuffix("pm"), h < 12 { h += 12 }
        if parts[1].hasSuffix("am"), h == 12 { h = 0 }
        let cal = Calendar.current
        let day = cal.startOfDay(for: n.start)
        for offset in [0, 1] {
            if let d = cal.date(byAdding: .day, value: offset, to: day).flatMap({ cal.date(bySettingHour: h, minute: m, second: 0, of: $0) }),
               d >= n.start.addingTimeInterval(-3 * 3600), d <= n.end.addingTimeInterval(3 * 3600) { return d }
        }
        throw ToolError("\(s) isn't during tonight's darkness (\(t(n.start))–\(t(n.end))).")
    }

    func windows(_ flags: [Bool], _ n: Tonight) -> [String] {
        var out = [String](), open: Int? = nil
        for (i, f) in (flags + [false]).enumerated() {
            if f { if open == nil { open = i } } else if let o = open {
                out.append("\(t(n.date(ofStep: o)))–\(t(n.date(ofStep: i))) (\(Int(Double(i - o) * n.grid.step / 60)) min)")
                open = nil
            }
        }
        return out
    }

    func clearWindows(_ o: TonightObject, _ n: Tonight) -> [String] { windows(o.clear.map { $0 >= Float(n.minClear) }, n) }

    /// What the library holds for an object (by name, or anything within the same field).
    func history(name: String, coord: SkyCoord?) -> [String: Any]? {
        let squash = { (s: String) in s.replacingOccurrences(of: " ", with: "").lowercased() }
        let hits = model.targets.filter { lt in
            squash(lt.name) == squash(name) || (coord != nil && lt.ra != nil && lt.dec != nil
                && SkyCoord(ra: lt.ra!, dec: lt.dec!).separation(coord!) < 0.6)
        }
        guard !hits.isEmpty else { return nil }
        return [
            "names_in_library": hits.map(\.name),
            "sessions": hits.reduce(0) { $0 + $1.sessionCount },
            "hours": hits.reduce(0.0) { $0 + $1.totalExposure } / 3600,
            "last_night": hits.compactMap(\.lastNight).max() ?? "",
            "filters": Array(Set(hits.flatMap(\.filters))).sorted(),
            "stacks": hits.reduce(0) { $0 + $1.stackCount },
        ]
    }

    func filterLabel(_ f: String?) -> String {
        switch f { case "LP": "LP (dual-band: emission nebulae)"; case "IR": "IR-cut (broadband)"; default: "not set" }
    }

    func row(_ o: TonightObject, _ n: Tonight, at step: Int? = nil) -> [String: Any] {
        var r: [String: Any] = [
            "name": o.name, "type": o.kind, "filter": filterLabel(o.filter), "quality": o.quality, "why": o.why,
            "clear_minutes_tonight": Int(o.clearMinutes), "clear_windows": clearWindows(o, n),
            "peak_altitude": Int(o.peakAltitude.rounded()), "in_plan": plan.plannedTarget(for: o) != nil,
        ]
        if let c = o.common { r["common_name"] = c }
        if let s = o.size {
            r["size_arcmin"] = s.rounded()
            if s > Framing.fieldLong * 0.9 { r["framing_note"] = "Bigger than one \(Self.fieldText) frame: worth a 1.5× or 2× mosaic" }
        }
        if !o.alsoInField.isEmpty { r["also_in_field"] = o.alsoInField }
        if let h = history(name: o.name, coord: o.coord) { r["imaged_before"] = h }
        if let i = step {
            r["altitude_then"] = Int(o.alt[i].rounded())
            r["clear_until"] = t(n.date(ofStep: i + o.clearRun(from: i, minClear: n.minClear)))
        }
        return r
    }

    /// A plan target as the agent sees it.
    func entry(_ pt: PlanTarget, site: Site, n: Tonight?) -> [String: Any] {
        let blocks = plan.plan?.blocks.filter { $0.target == pt.name } ?? []
        let pick = plan.picks.first { $0.target.name == pt.name }
        let info = n?.object(named: pt.name) ?? n?.objects.first { $0.coord.separation(pt.coord) < 0.6 }
        var r: [String: Any] = [
            "name": pt.name,
            "your_pick": !plan.autoFill || plan.targets.contains { $0.name == pt.name },
            "wanted_minutes": Int(pt.wantedMinutes),
            "scheduled_minutes": Int(blocks.reduce(0) { $0 + $1.minutes }),
            "scheduled": blocks.map { "\(t($0.start))–\(t($0.end))" },
            "filter": pt.splitsFilters ? "LP for \(Int(pt.lpMinutes ?? 0)) min, then IR-cut" : filterLabel(pt.filter),
            "timing": pt.hasSetTimes ? "set by the user: imaged only at these times" : "chosen by the planner",
        ]
        if pt.hasSetTimes, let noon = plan.noon {
            r["set_times"] = (pt.slots ?? []).map { s in let (a, b) = s.dates(noon: noon); return "\(t(a))–\(t(b))" }
        }
        let segs = pt.exposureSegments ?? []
        if segs.isEmpty {
            r["sub_lengths"] = "the run's Sub length all night (no per-target schedule)"
        } else if let noon = plan.noon {
            r["sub_lengths"] = segs.map { s in
                let (a, b) = s.slot.dates(noon: noon)
                return "\(t(a))–\(t(b)): \(Int(s.seconds.rounded())) s"
            }
            r["sub_lengths_elsewhere"] = "the run's Sub length in the Run the plan card"
        } else {
            r["sub_lengths"] = segs.map { "\(Int($0.from))–\(Int($0.to)) min after noon: \(Int($0.seconds)) s" }
        }
        if let c = info?.common ?? pick?.title { r["title"] = c }
        if let k = pick?.kind ?? info?.kind { r["type"] = k }
        if let why = pick?.why ?? info?.why { r["why"] = why }
        if blocks.isEmpty {
            r["not_scheduled_because"] = (info?.clearMinutes ?? 0) < 20
                ? "it has little or no clear sky from this spot tonight"
                : "the night is already full; lower other targets' wanted time or remove one"
        }
        r["framing"] = framingInfo(pt, site: site, at: blocks.first?.start ?? Date())
        return r
    }

    func framingInfo(_ pt: PlanTarget, site: Site, at: Date) -> [String: Any] {
        let fa = Framing.frameAngle(pt.aim, site: site, date: at, equatorial: live.equatorialMount)
        let f = pt.framing ?? Framing(angle: fa)
        let (w, h) = f.size
        return [
            "custom": pt.framing != nil,
            "width_panels": f.width, "height_panels": f.height,
            "size_arcmin": "\(Int(w.rounded()))′ × \(Int(h.rounded()))′",
            "rotation_deg": f.angle,
            "camera_angle_deg": fa,
            "offset_east_arcmin": f.offsetEast, "offset_north_arcmin": f.offsetNorth,
            "panels": f.layout(frameAngle: fa).count,
        ]
    }

    /// A name from the agent → the plan's own name for it.
    func planName(_ name: String) -> String? {
        let squash = { (s: String) in s.replacingOccurrences(of: " ", with: "").lowercased() }
        if let t = plan.activeTargets.first(where: { squash($0.name) == squash(name) }) { return t.name }
        if let o = plan.tonightObject(named: name), let t = plan.plannedTarget(for: o) { return t.name }
        if let r = plan.resolveCoord(name), let t = plan.activeTargets.first(where: { $0.coord.separation(r.coord) < 0.6 }) { return t.name }
        return nil
    }

    func requireControl(_ what: String, _ detail: String) throws {
        guard UserDefaults.standard.bool(forKey: "agentControl") else {
            throw ToolError("Scope control is turned off. The user can allow it in Seestar Studio › Settings › Agents (the app will still ask them to confirm each action).")
        }
        NSApp.activate()
        let a = NSAlert()
        a.messageText = "An AI agent wants to \(what)"
        a.informativeText = detail
        a.addButton(withTitle: "Allow")
        a.addButton(withTitle: "Don't Allow")
        guard a.runModal() == .alertFirstButtonReturn else { throw ToolError("The user declined: \(what).") }
    }

    // MARK: The tools

    func makeTools() -> [Tool] {
        let nameProp: [String: Any] = ["type": "string", "description": "Object name: catalogue (M31, NGC 7000, IC 1805, C 49), common name (Andromeda Galaxy), or a name in the plan."]
        let timeProp: [String: Any] = ["type": "string", "description": "Local time tonight, 24-hour HH:MM (01:30 = after midnight), or ISO 8601."]
        return [
            Tool(name: "get_tonight", title: "Tonight at a glance",
                 description: "Tonight from the user's spot: darkness, Moon, how much of the sky is open past their trees and roofs, the mount mode, the scope, the plan so far, and the best objects tonight. Start here.",
                 properties: [:], required: []) { [unowned self] _ in try await tonight() },

            Tool(name: "find_targets", title: "Find targets",
                 description: "Search tonight's catalogue, best first (how good it looks on a Seestar × how long it's in clear sky). Filter by words, type, or what's in clear sky at a time. Each result has clear windows, peak altitude, filter, size, whether it's planned and whether the user has imaged it before.",
                 properties: [
                    "query": ["type": "string", "description": "Words to match in names, types and descriptions: “Veil”, “globular”, “Cassiopeia”, “supernova remnant”."],
                    "type": ["type": "string", "enum": ["nebula", "galaxy", "cluster", "planetary"]],
                    "clear_at": timeProp,
                    "min_clear_minutes": ["type": "number", "description": "Only objects with at least this much clear time tonight."],
                    "not_imaged_before": ["type": "boolean", "description": "Leave out objects already in the user's library."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 50, "description": "Default 12."],
                 ], required: []) { [unowned self] a in try await find(a) },

            Tool(name: "object_details", title: "Object details",
                 description: "One object tonight: altitude and whether it's clear, blocked by trees/roofs or too low, every 30 minutes; clear windows; Moon distance; size and suggested framing; whether it's planned; the user's past imaging of it.",
                 properties: ["name": nameProp], required: ["name"]) { [unowned self] a in try await details(a) },

            Tool(name: "get_plan", title: "Tonight's plan",
                 description: "The plan: schedule blocks, each target (the user's own picks and the app's suggestions) with wanted and scheduled time, filter, sub lengths and framing, plus the plan options and skipped suggestions.",
                 properties: [:], required: []) { [unowned self] _ in try await getPlan() },

            Tool(name: "get_library", title: "Imaging history",
                 description: "What the user has imaged: per target, sessions, total exposure hours, first and last night, filters, mosaics, stacks.",
                 properties: [
                    "query": ["type": "string", "description": "Only targets whose name contains this."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 200, "description": "Default 40, most recent first."],
                 ], required: []) { [unowned self] a in library(a) },

            Tool(name: "get_scope_status", title: "Scope status",
                 description: "Whether the Seestar is connected and what it's doing: pointing, tracking, parked, sensor temperature, mount mode, and any plan run in progress.",
                 properties: [:], required: []) { [unowned self] _ in scopeStatus() },

            Tool(name: "add_to_plan", title: "Add to plan",
                 description: "Add an object to the user's picks for tonight (they stay in the plan; with fill-the-night on, the app plans the rest of the night around them). Returns how it was scheduled.",
                 properties: [
                    "name": nameProp,
                    "wanted_minutes": ["type": "number", "description": "Integration wanted tonight. Default 120."],
                    "filter": ["type": "string", "enum": ["LP", "IR"], "description": "LP dual-band for emission/planetary nebulae, IR-cut for galaxies, clusters, reflection nebulae. Default: chosen for the object."],
                 ], required: ["name"], readOnly: false) { [unowned self] a in try await add(a) },

            Tool(name: "remove_from_plan", title: "Remove from plan",
                 description: "Take a target off tonight's plan. An app suggestion is skipped so it isn't suggested again tonight (undo with set_plan_options unskip).",
                 properties: ["name": nameProp], required: ["name"], readOnly: false, destructive: true) { [unowned self] a in try await remove(a) },

            Tool(name: "update_plan_target", title: "Change a plan target",
                 description: """
                 Change a target's wanted time, filter, when it's imaged, its sub lengths, or framing (adds it to the user's picks if it was an app suggestion). \
                 lp_minutes splits the filters: LP for that many minutes of its imaging time, then IR-cut for the rest; with ir_minutes too \
                 (and no set times) the wanted time becomes LP + IR-cut. filter sets one filter all night and ends a split. \
                 times = the exact times to image it, replacing any set before (e.g. ["22:30-23:45", "02:00-03:00"] to come back to it later); \
                 with times set it's imaged only then, any other target's set times there give way, and the planner fills the rest of \
                 the night around them. planner_chooses_times hands timing back to the planner (wanted_minutes then applies). \
                 sub_lengths = stretches of the night each shot at their own sub length, so "10 s for the first hour, then 60 s" is part of the plan \
                 instead of a change mid-run; whatever no stretch covers uses the run's Sub length. \
                 Framing: width/height in panels (1, 1.5 or 2 each way; above 1 makes a mosaic, panels overlap 12%), \
                 rotation_deg = position angle of the picture's long side, east of north (default: the camera's own angle, \
                 which tiles a mosaic exactly; on the equatorial wedge that's 0 = long side north–south), offsets move the \
                 centre in arcminutes. One frame is \(Self.fieldText) (measured from the user's own camera).
                 """,
                 properties: [
                    "name": nameProp,
                    "wanted_minutes": ["type": "number"],
                    "filter": ["type": "string", "enum": ["LP", "IR"]],
                    "lp_minutes": ["type": "number", "minimum": 5, "description": "LP first for this many minutes, then IR-cut."],
                    "ir_minutes": ["type": "number", "minimum": 0, "description": "With lp_minutes: IR-cut minutes after the LP (sets wanted time = LP + IR-cut unless it has set times)."],
                    "times": ["type": "array", "items": ["type": "string", "description": "HH:MM-HH:MM, local 24-hour"],
                              "description": "Exact times to image it tonight."],
                    "planner_chooses_times": ["type": "boolean"],
                    "sub_lengths": ["type": "array",
                                    "description": "Stretches of the night with their own sub length, replacing any set before. e.g. [{from: \"22:30\", to: \"23:30\", seconds: 10}, {from: \"23:30\", to: \"05:00\", seconds: 60}]. Times no stretch covers use the run's sub length.",
                                    "items": ["type": "object",
                                              "properties": [
                                                  "from": ["type": "string", "description": "Start of the stretch, local 24-hour HH:MM."],
                                                  "to": ["type": "string", "description": "End of the stretch, HH:MM (after midnight = 01:30)."],
                                                  "seconds": ["type": "number", "minimum": 1, "maximum": 300, "description": "Sub length in seconds (up to 5 minutes)."],
                                              ],
                                              "required": ["from", "to", "seconds"]]],
                    "clear_sub_lengths": ["type": "boolean", "description": "Back to the run's sub length all night."],
                    "width_panels": ["type": "number", "minimum": 1, "maximum": 2],
                    "height_panels": ["type": "number", "minimum": 1, "maximum": 2],
                    "rotation_deg": ["type": "number", "minimum": 0, "maximum": 180],
                    "offset_east_arcmin": ["type": "number"],
                    "offset_north_arcmin": ["type": "number"],
                    "reset_framing": ["type": "boolean", "description": "Back to one frame centred on the object."],
                 ], required: ["name"], readOnly: false) { [unowned self] a in try await update(a) },

            Tool(name: "set_plan_options", title: "Plan options",
                 description: "Fill the night automatically (the app adds good targets around the user's picks) or plan only their picks; variety (deep = few targets, long integrations; balanced; many = more, shorter); avoid the Moon; mount mode for framing; bring back skipped suggestions.",
                 properties: [
                    "fill_the_night": ["type": "boolean"],
                    "variety": ["type": "string", "enum": ["deep", "balanced", "many"]],
                    "avoid_moon": ["type": "boolean"],
                    "mount": ["type": "string", "enum": ["equatorial", "altaz"], "description": "How the scope is set up; changes how frames lie on the sky."],
                    "unskip": ["type": "array", "items": ["type": "string"], "description": "Skipped suggestions to allow again."],
                    "clear_skipped": ["type": "boolean"],
                 ], required: [], readOnly: false) { [unowned self] a in try await options(a) },

            Tool(name: "show_in_app", title: "Show in the app",
                 description: "Bring Seestar Studio forward on the plan page, optionally opening an object (its framing and altitude chart) and moving the night slider to a time.",
                 properties: ["name": nameProp, "time": timeProp], required: [], readOnly: false) { [unowned self] a in try await show(a) },

            Tool(name: "goto_target", title: "Point the scope",
                 description: "Slew the Seestar to an object now. Needs scope control allowed in Settings; the user confirms in the app. Only when the user asks.",
                 properties: ["name": nameProp], required: ["name"], readOnly: false) { [unowned self] a in try await goto(a) },

            Tool(name: "start_plan_run", title: "Start the plan",
                 description: "Start running tonight's plan on the scope (slews, focuses and images each target in its slot, then closes the arm at dawn). Needs scope control allowed in Settings; the user confirms in the app. Only when the user asks.",
                 properties: [:], required: [], readOnly: false) { [unowned self] _ in try await startRun() },

            Tool(name: "stop_run", title: "Stop the run",
                 description: "Stop a plan run in progress. Needs scope control allowed in Settings; the user confirms in the app.",
                 properties: ["close_arm": ["type": "boolean", "description": "Fold the arm when stopped. Default true."]],
                 required: [], readOnly: false, destructive: true) { [unowned self] a in try await stopRun(a) },
        ]
    }

    // MARK: Looking

    func tonight() async throws -> Any {
        let (site, n) = try await night()
        let g = n.grid
        let mid = n.start.addingTimeInterval(n.end.timeIntervalSince(n.start) / 2)
        let moonUp = (0..<g.n).map { Astro.altAz(g.moon[$0].coord, site: site, date: g.mid($0)).alt > 0 }
        var r: [String: Any] = [
            "date": Fmt.dayTitle(n.start),
            "now": t(Date()),
            "time_zone": TimeZone.current.identifier,
            "location": ["latitude": (site.latitude * 10).rounded() / 10, "longitude": (site.longitude * 10).rounded() / 10],   // ~10 km: enough to talk about the sky
            "darkness": ["from": t(n.start), "to": t(n.end), "hours": n.end.timeIntervalSince(n.start) / 3600],
            "moon": ["illumination_percent": Int((Astro.moonIllumination(mid) * 100).rounded()),
                     "up": moonUp.contains(true) ? windows(moonUp, n) : ["down all night"]],
            "mount": live.equatorialMount ? "equatorial wedge" : "alt-az",
            "scope": live.isConnected ? "connected (\(live.rigName))" : "offline",
            "frame_field": Self.fieldText,
        ]
        if let map = live.horizon {
            var open = 0, seen = 0
            for ia in 0..<map.nAlt where (Double(ia) + 0.5) * map.resolution >= 25 {
                for iz in 0..<map.nAz {
                    let v = map.cells[ia * map.nAz + iz]
                    if v != HorizonMap.unknown { seen += 1; if v >= 127 { open += 1 } }
                }
            }
            r["sky_map"] = ["mapped_percent": Int((map.coverage * 100).rounded()),
                            "open_percent_above_25deg": seen > 0 ? Int((Double(open) / Double(seen) * 100).rounded()) : 0]
        } else {
            r["sky_map"] = "not mapped yet: clear times assume open sky above 25°"
        }
        if let p = plan.plan {
            r["plan"] = [
                "fill_the_night": plan.autoFill,
                "planned_hours": p.blocks.reduce(0) { $0 + $1.minutes } / 60,
                "schedule": p.blocks.map { "\(t($0.start))–\(t($0.end)) \($0.target)" },
            ]
        }
        r["best_tonight"] = n.objects.prefix(8).map { o in
            ["name": o.name, "common_name": o.common ?? "", "type": o.kind,
             "clear_windows": clearWindows(o, n), "in_plan": plan.plannedTarget(for: o) != nil] as [String: Any]
        }
        return r
    }

    func find(_ a: [String: Any]) async throws -> Any {
        let (_, n) = try await night()
        let limit = max(1, min(50, Int(number(a, "limit") ?? 12)))
        var step: Int?
        var list = n.objects
        if let s = string(a, "clear_at") {
            let d = try parseTime(s, n)
            guard let i = n.step(at: d) else { throw ToolError("\(s) isn't during tonight's darkness (\(t(n.start))–\(t(n.end))).") }
            step = i
            list = n.clear(at: d)
        }
        if let ty = string(a, "type"), let g = TonightObject.Group(rawValue: ty.lowercased()) { list = list.filter { $0.group == g } }
        if let m = number(a, "min_clear_minutes") { list = list.filter { $0.clearMinutes >= m } }
        if let q = string(a, "query")?.lowercased() {
            let sq = q.replacingOccurrences(of: " ", with: "")
            let near = plan.resolveCoord(q)?.coord
            list = list.filter { o in
                let hay = ([o.name, o.common ?? "", o.kind, o.why, o.object.typeName] + o.alsoInField).joined(separator: " ").lowercased()
                return hay.contains(q) || o.name.replacingOccurrences(of: " ", with: "").lowercased() == sq
                    || (near.map { o.coord.separation($0) < 0.6 } ?? false)
            }
        }
        if bool(a, "not_imaged_before") == true { list = list.filter { history(name: $0.name, coord: $0.coord) == nil } }
        var r: [String: Any] = [
            "count": list.count,
            "results": list.prefix(limit).map { row($0, n, at: step) },
        ]
        if list.isEmpty { r["note"] = "Nothing matched tonight. Objects that never get above 25° from here are left out." }
        return r
    }

    func details(_ a: [String: Any]) async throws -> Any {
        let (site, n) = try await night()
        guard let name = string(a, "name") else { throw ToolError("Give a name.") }
        let o = plan.tonightObject(named: name)
        guard let target = o.map({ ($0.name, $0.coord) }) ?? plan.resolveCoord(name).map({ ($0.name, $0.coord) }) else {
            throw ToolError("Couldn't find “\(name)” in the catalogue or the plan.")
        }
        let coord = plan.activeTargets.first { $0.name == target.0 }?.aim ?? target.1
        var opts = NightPlanner.Options(); opts.minAltitude = n.minAltitude
        let v = NightPlanner.visibility(coord, site: site, horizon: live.horizon, grid: n.grid, options: opts)
        let every = max(1, Int(1800 / n.grid.step))
        let timeline = stride(from: 0, to: n.grid.n, by: every).map { i -> [String: Any] in
            let h = Astro.altAz(coord, site: site, date: n.grid.mid(i))
            let state = h.alt < n.minAltitude ? (h.alt < 0 ? "below horizon" : "too low (under 25°)")
                : v.clear[i] >= n.minClear ? "clear" : "blocked by trees/roofs"
            return ["time": t(n.date(ofStep: i)), "altitude": Int(h.alt.rounded()), "azimuth": Int(h.az.rounded()), "sky": state]
        }
        let clearFlags = v.clear.map { $0 >= n.minClear }
        let moonSep = n.grid.moon.map { $0.coord.separation(coord) }
        var r: [String: Any] = [
            "name": target.0,
            "ra_hours": coord.ra / 15, "dec_deg": coord.dec,
            "clear_windows": windows(clearFlags, n),
            "clear_minutes_tonight": Int(Double(clearFlags.filter { $0 }.count) * n.grid.step / 60),
            "peak_altitude": Int((v.alt.max() ?? 0).rounded()),
            "moon": ["closest_deg": Int((moonSep.min() ?? 180).rounded()),
                     "illumination_percent": Int((Astro.moonIllumination(n.start) * 100).rounded())],
            "every_30_minutes": timeline,
        ]
        let dso = o?.object ?? Catalogs.shared.resolve(name)
        if let o {
            r["common_name"] = o.common ?? ""; r["type"] = o.kind; r["why"] = o.why; r["quality"] = o.quality
            r["filter"] = filterLabel(o.filter)
            if !o.alsoInField.isEmpty { r["also_in_field"] = o.alsoInField }
        } else if let d = dso {
            r["type"] = d.typeName; r["filter"] = filterLabel(AutoPlanner.preferredFilter(for: d))
        }
        if let d = dso, let major = d.a {
            let minor = d.b ?? major
            r["size_arcmin"] = "\(Int(major.rounded()))′ × \(Int(minor.rounded()))′"
            // Panels so the object fits with ~10% to spare: long side along its major axis.
            func panels(_ need: Double, _ frame: Double) -> Double {
                let p = 1 + max(0, need * 1.1 / frame - 1) / 0.88
                return min(2, (p * 2).rounded(.up) / 2)
            }
            let w = panels(minor, Framing.fieldShort), h = panels(major, Framing.fieldLong)
            r["suggested_framing"] = w == 1 && h == 1
                ? "fits in one \(Self.fieldText) frame"
                : "\(w) × \(h) panels\(major * 1.1 > Framing.fieldLong * 1.88 ? " (still bigger than the largest 2 × 2 mosaic; frame the brightest part)" : "")"
        }
        if let pt = plan.activeTargets.first(where: { $0.name == target.0 }) {
            r["in_plan"] = entry(pt, site: site, n: n)
        } else {
            r["in_plan"] = false
        }
        if let h = history(name: target.0, coord: target.1) { r["imaged_before"] = h }
        return r
    }

    func getPlan() async throws -> Any {
        let (site, n) = try await night()
        guard let p = plan.plan else { throw ToolError("No plan yet.") }
        return [
            "options": [
                "fill_the_night": plan.autoFill, "variety": plan.variety.rawValue, "avoid_moon": plan.avoidMoon,
                "mount": live.equatorialMount ? "equatorial" : "altaz",
            ],
            "night": "\(t(p.start))–\(t(p.end))",
            "schedule": p.blocks.map { ["target": $0.target, "from": t($0.start), "to": t($0.end), "minutes": Int($0.minutes)] as [String: Any] },
            "targets": plan.activeTargets.map { entry($0, site: site, n: n) },
            "skipped_suggestions": plan.skipped.sorted(),
        ] as [String: Any]
    }

    func library(_ a: [String: Any]) -> Any {
        var list = model.targets
        if let q = string(a, "query")?.lowercased() { list = list.filter { $0.name.lowercased().contains(q) } }
        list.sort { ($0.lastNight ?? "") > ($1.lastNight ?? "") }
        let limit = max(1, min(200, Int(number(a, "limit") ?? 40)))
        return [
            "targets_total": list.count,
            "hours_total": list.reduce(0.0) { $0 + $1.totalExposure } / 3600,
            "targets": list.prefix(limit).map { lt in
                ["name": lt.name, "sessions": lt.sessionCount, "frames": lt.frameCount, "hours": lt.totalExposure / 3600,
                 "first_night": lt.firstNight ?? "", "last_night": lt.lastNight ?? "", "filters": lt.filters,
                 "has_mosaic": lt.hasMosaic, "stacks": lt.stackCount] as [String: Any]
            },
        ] as [String: Any]
    }

    func scopeStatus() -> Any {
        var r: [String: Any] = [
            "connected": live.isConnected,
            "mount": live.equatorialMount ? "equatorial wedge" : "alt-az",
            "agent_scope_control_allowed": UserDefaults.standard.bool(forKey: "agentControl"),
        ]
        if live.isConnected {
            r["name"] = live.rigName
            if let b = live.busy { r["busy_with"] = b }
            if let s = live.status {
                var st: [String: Any] = [:]
                if let v = s.altitude { st["altitude"] = v }
                if let v = s.azimuth { st["azimuth"] = v }
                if let v = s.ra { st["ra_hours"] = v / 15 }
                if let v = s.dec { st["dec_deg"] = v }
                if let v = s.tracking { st["tracking"] = v }
                if let v = s.slewing { st["slewing"] = v }
                st["arm_closed"] = s.armClosed
                if let v = s.sensorTemperature { st["sensor_temperature_c"] = v }
                if let v = s.dewHeater { st["dew_heater"] = v }
                r["status"] = st
            }
        }
        let run = model.runner!
        switch run.state {
        case .idle: r["plan_run"] = "not running"
        case .running, .closing:
            var rr: [String: Any] = ["state": run.state == .closing ? "closing" : "running", "doing": run.activity,
                                     "frames_saved": run.framesSaved, "frames_by_target": run.framesByTarget]
            if let c = run.currentTarget { rr["current_target"] = c }
            if let s = run.started { rr["started"] = t(s) }
            r["plan_run"] = rr
        case .finished(let why): r["plan_run"] = "finished: \(why)"
        }
        return r
    }

    // MARK: Editing the plan

    func add(_ a: [String: Any]) async throws -> Any {
        let (site, n) = try await night()
        guard let name = string(a, "name") else { throw ToolError("Give a name.") }
        let wanted = number(a, "wanted_minutes")
        guard let added = plan.addName(name, library: model.targets, wantedMinutes: wanted ?? 120) else {
            throw ToolError("Couldn't find “\(name)” in the catalogue or the library.")
        }
        if let w = wanted { plan.setWanted(added, minutes: w) }
        if let f = string(a, "filter") { plan.setFilter(added, filter: f.uppercased()) }
        await plan.refreshIfNeeded()
        guard let pt = plan.activeTargets.first(where: { $0.name == added }) else { return ["added": added] }
        return ["added": entry(pt, site: site, n: n), "plan": plan.plan?.blocks.map { "\(t($0.start))–\(t($0.end)) \($0.target)" } ?? []] as [String: Any]
    }

    func remove(_ a: [String: Any]) async throws -> Any {
        _ = try await night()
        guard let name = string(a, "name") else { throw ToolError("Give a name.") }
        guard let pn = planName(name) else { throw ToolError("“\(name)” isn't in tonight's plan.") }
        let wasSuggestion = plan.autoFill && !plan.targets.contains { $0.name == pn }
        plan.remove(pn)
        await plan.refreshIfNeeded()
        return ["removed": pn, "skipped_as_suggestion": wasSuggestion,
                "plan": plan.plan?.blocks.map { "\(t($0.start))–\(t($0.end)) \($0.target)" } ?? []] as [String: Any]
    }

    func update(_ a: [String: Any]) async throws -> Any {
        let (site, n) = try await night()
        guard let name = string(a, "name") else { throw ToolError("Give a name.") }
        var pn = planName(name)
        if pn == nil { pn = plan.addName(name, library: model.targets) }
        guard let pn, let pt = plan.activeTargets.first(where: { $0.name == pn }) ?? plan.targets.first(where: { $0.name == pn }) else {
            throw ToolError("Couldn't find “\(name)”.")
        }
        plan.keep(pn)
        if let w = number(a, "wanted_minutes") { plan.setWanted(pn, minutes: max(10, w)) }
        if let f = string(a, "filter") { plan.setFilter(pn, filter: f.uppercased()) }
        if let lp = number(a, "lp_minutes") { plan.setFilterSplit(pn, lpMinutes: lp, irMinutes: number(a, "ir_minutes")) }
        else if number(a, "ir_minutes") != nil { throw ToolError("ir_minutes goes with lp_minutes.") }
        if bool(a, "planner_chooses_times") == true { plan.clearSlots(pn) }
        if let times = a["times"] as? [String] {
            guard let noon = plan.noon else { throw ToolError("No plan yet.") }
            let slots = try times.map { s -> TimeSlot in
                let parts = s.split(whereSeparator: { "-–—".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2 else { throw ToolError("Couldn't read the time range “\(s)”. Use HH:MM-HH:MM.") }
                let from = try parseTime(parts[0], n), to = try parseTime(parts[1], n)
                guard to > from.addingTimeInterval(5 * 60) else { throw ToolError("“\(s)” ends before it starts (or is under 5 minutes).") }
                return TimeSlot(from: from, to: to, noon: noon)
            }
            plan.setSlots(pn, slots)
        }
        if bool(a, "clear_sub_lengths") == true { plan.setExposureSegments(pn, []) }
        if let segs = a["sub_lengths"] as? [[String: Any]] {
            guard let noon = plan.noon else { throw ToolError("No plan yet.") }
            let parsed = try segs.enumerated().map { (i, s) -> ExposureSegment in
                let from = string(s, "from") ?? "", to = string(s, "to") ?? ""
                let f: Date, e: Date
                do { f = try parseTime(from, n); e = try parseTime(to, n) } catch {
                    throw ToolError("sub_lengths[\(i)]: \(error.localizedDescription)")
                }
                guard let sec = number(s, "seconds"), (1...SubLength.maxSeconds).contains(sec) else {
                    throw ToolError("sub_lengths[\(i)]: “seconds” must be between 1 and \(Int(SubLength.maxSeconds)).")
                }
                let slot = TimeSlot(from: f, to: e, noon: noon)
                guard slot.minutes >= 1 else { throw ToolError("sub_lengths[\(i)]: “to” isn't after “from”.") }
                return ExposureSegment(slot: slot, seconds: sec)
            }
            plan.setExposureSegments(pn, parsed)
        }
        let framingKeys = ["width_panels", "height_panels", "rotation_deg", "offset_east_arcmin", "offset_north_arcmin"]
        if bool(a, "reset_framing") == true {
            plan.setFraming(name: pn, coord: pt.coord, filter: pt.filter, nil)
        } else if framingKeys.contains(where: { a[$0] != nil }) {
            let when = plan.plan?.blocks.first { $0.target == pn }?.start ?? Date()
            var f = pt.framing ?? Framing(angle: Framing.frameAngle(pt.coord, site: site, date: when, equatorial: live.equatorialMount))
            let snap = { (v: Double) in min(2, max(1, (v * 2).rounded() / 2)) }
            if let v = number(a, "width_panels") { f.width = snap(v) }
            if let v = number(a, "height_panels") { f.height = snap(v) }
            if let v = number(a, "rotation_deg") { f.angle = (v.truncatingRemainder(dividingBy: 180) + 180).truncatingRemainder(dividingBy: 180) }
            if let v = number(a, "offset_east_arcmin") { f.offsetEast = max(-90, min(90, v)) }
            if let v = number(a, "offset_north_arcmin") { f.offsetNorth = max(-90, min(90, v)) }
            plan.setFraming(name: pn, coord: pt.coord, filter: pt.filter, f)
        }
        await plan.refreshIfNeeded()
        guard let now = plan.activeTargets.first(where: { $0.name == pn }) else { return ["updated": pn] }
        var r: [String: Any] = ["updated": entry(now, site: site, n: n)]
        if let f = now.framing {
            let fa = Framing.frameAngle(now.aim, site: site, date: Date(), equatorial: live.equatorialMount)
            if f.misalignment(frameAngle: fa) > 12 {
                r["warning"] = "The picture is turned \(Int(f.misalignment(frameAngle: fa).rounded()))° from the camera, so the panels won't fill its corners. rotation_deg \(Int(fa.rounded())) tiles it exactly."
            }
        }
        return r
    }

    func options(_ a: [String: Any]) async throws -> Any {
        if let v = bool(a, "fill_the_night") { plan.autoFill = v }
        if let v = string(a, "variety") {
            guard let vv = AutoPlanner.Variety(rawValue: v.lowercased()) else { throw ToolError("variety is deep, balanced or many.") }
            plan.variety = vv
        }
        if let v = bool(a, "avoid_moon") { plan.avoidMoon = v }
        if let m = string(a, "mount")?.lowercased() { live.equatorialMount = m.hasPrefix("eq") || m.contains("wedge") }
        if bool(a, "clear_skipped") == true { plan.skipped = [] }
        if let un = a["unskip"] as? [String] {
            let squash = { (s: String) in s.replacingOccurrences(of: " ", with: "").lowercased() }
            plan.skipped = plan.skipped.filter { s in !un.contains { squash($0) == squash(s) } }
        }
        return try await getPlan()
    }

    func show(_ a: [String: Any]) async throws -> Any {
        let (_, n) = try await night()
        model.selection = .skyplan
        var shown: [String: Any] = [:]
        if let name = string(a, "name") {
            let resolved = planName(name) ?? plan.tonightObject(named: name)?.name ?? plan.resolveCoord(name)?.name
            guard let r = resolved else { throw ToolError("Couldn't find “\(name)”.") }
            plan.selected = r
            shown["object"] = r
        }
        if let s = string(a, "time") {
            plan.time = try parseTime(s, n)
            shown["time"] = t(plan.time)
        }
        NSApp.activate()
        return ["shown": shown.isEmpty ? "plan page" as Any : shown as Any]
    }

    // MARK: Driving the scope

    func goto(_ a: [String: Any]) async throws -> Any {
        guard let name = string(a, "name") else { throw ToolError("Give a name.") }
        guard live.isConnected else { throw ToolError("The Seestar isn't connected.") }
        guard model.runner.isActive == false else { throw ToolError("A plan run is in progress; stop it first.") }
        guard live.busy == nil else { throw ToolError("The scope is busy: \(live.busy!).") }
        let pn = planName(name)
        let pt = pn.flatMap { n in plan.activeTargets.first { $0.name == n } }
        guard let coord = pt?.aim ?? plan.resolveCoord(name)?.coord else { throw ToolError("Couldn't find “\(name)”.") }
        let label = pt?.name ?? plan.resolveCoord(name)?.name ?? name
        if let site = plan.site {
            let h = Astro.altAz(coord, site: site, date: Date())
            if h.alt < 10 { throw ToolError("\(label) is at \(Int(h.alt.rounded()))° altitude right now, too low to point at.") }
        }
        try requireControl("point the Seestar at \(label)", "The scope will slew to \(label) now.")
        live.goTo(coord, name: label)
        return ["slewing_to": label]
    }

    func startRun() async throws -> Any {
        _ = try await night()
        guard live.isConnected else { throw ToolError("The Seestar isn't connected.") }
        guard !model.runner.isActive else { throw ToolError("A plan run is already in progress.") }
        guard live.busy == nil, !live.surveying else { throw ToolError("The scope is busy.") }
        guard let p = plan.plan, !p.blocks.isEmpty else { throw ToolError("Tonight's plan has nothing scheduled.") }
        let summary = p.blocks.map { "\(t($0.start))–\(t($0.end)) \($0.target)" }.joined(separator: "\n")
        try requireControl("start tonight's plan", "The Seestar will image:\n\(summary)\n\nIt closes the arm at dawn.")
        model.runner.start(p, targets: plan.activeTargets)
        return ["started": true, "schedule": p.blocks.map { "\(t($0.start))–\(t($0.end)) \($0.target)" }] as [String: Any]
    }

    func stopRun(_ a: [String: Any]) async throws -> Any {
        guard model.runner.isActive else { throw ToolError("No plan run is in progress.") }
        let close = bool(a, "close_arm") ?? true
        try requireControl("stop the plan run", close ? "The run stops and the arm folds." : "The run stops; the arm stays open.")
        if close { model.runner.stopAndClose() } else { model.runner.stopLeaveOpen() }
        return ["stopped": true, "arm": close ? "closing" : "left open"] as [String: Any]
    }
}
