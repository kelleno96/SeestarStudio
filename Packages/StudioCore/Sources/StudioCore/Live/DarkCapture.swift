import Foundation

/// Shoots a set of dark frames through the Seestar's built-in dark filter (no need to cover the scope or fold
/// the arm) and saves a master dark into the library's dark folder, where stacking and the dark model find it.
public enum DarkCapture {
    public struct Progress: Sendable { public var done: Int; public var total: Int }

    public static func capture(rig: SeestarRig, exposure: Double, gain: Int, frames n: Int = 10, darksDir: URL,
                               progress: @Sendable (Progress) -> Void = { _ in }) async throws -> DarkInfo {
        guard let dark = rig.filterIndex("Dark") else { throw AlpacaError.badResponse("this scope has no dark filter") }
        let restore = await rig.currentFilter()
        try await rig.setFilter(dark)
        // Put the previous filter back whatever happens.
        do {
            var sum = [Float](), lo = [Float](), hi = [Float]()
            var temps = [Double](), header = FITSHeader(), w = 0, h = 0
            for i in 0..<n {
                try Task.checkCancellation()
                let e = try await rig.expose(.telephoto, seconds: exposure, gain: gain, light: false)
                let d = e.cfa.data
                if i == 0 { sum = d; lo = d; hi = d; w = e.cfa.width; h = e.cfa.height }
                else {
                    guard d.count == sum.count else { throw AlpacaError.badResponse("dark frame size changed") }
                    for k in 0..<d.count { let v = d[k]; sum[k] += v; if v < lo[k] { lo[k] = v }; if v > hi[k] { hi[k] = v } }
                }
                if let t = e.header.temperature { temps.append(t) }
                header = e.header
                progress(Progress(done: i + 1, total: n))
            }
            // Mean with the highest and lowest value per pixel thrown out (cosmic rays, noise spikes) — when
            // there are enough frames for that: with one or two long darks it's the plain mean.
            let master = n >= 3 ? (0..<sum.count).map { (sum[$0] - lo[$0] - hi[$0]) / Float(n - 2) }
                                : sum.map { $0 / Float(n) }
            let temp = temps.isEmpty ? 20 : temps.reduce(0, +) / Double(temps.count)
            header.setString("IMAGETYP", "Dark")
            header.setString("FILTER", "dark")
            header.set("STACKCNT", n)
            header.set("CCD-TEMP", (temp * 10).rounded() / 10)
            for key in ["RA", "DEC", "OBJECT"] { header.remove(key) }
            let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyyMMdd-HHmmss"
            let gainTag = gain == DarkInfo.defaultGain ? "" : "_g\(gain)"
            let name = String(format: "MasterDark_%d_%.1fs_%.1fC%@_%@.fit", n, exposure, temp, gainTag, df.string(from: Date()))
            let dir = darksDir.appendingPathComponent("\(Int(exposure.rounded()))s")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try FITS.write(Image(width: w, height: h, channels: 1, data: master), header: header, to: url, depth: .uint16)
            if let r = restore { try? await rig.setFilter(r) }
            return DarkInfo(url: url, exposure: exposure, temperature: temp, date: Date(), gain: gain)
        } catch {
            if let r = restore { try? await rig.setFilter(r) }
            throw error
        }
    }
}
