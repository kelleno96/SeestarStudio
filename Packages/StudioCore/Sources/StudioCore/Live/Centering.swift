import Foundation

/// Plate-solve-and-sync centring. The Seestar's pointing model can be several degrees off (after a power
/// cycle it doesn't re-align itself in Alpaca mode), and it reports where it *thinks* it is, so we look at the
/// sky, find out where we really are, sync, and slew again.
public enum Centering {
    public struct Result: Sendable {
        public var offsetDegrees: Double      // error of the last solve before success (or the final error)
        public var attempts: Int
        public var centred: Bool
    }

    /// Where is this telephoto frame actually pointing? Searches widely: the scope can be ~10° off.
    public static func solve(_ e: RigExposure, searchRadius: Double = 15) throws -> SkyCoord {
        let rgb = GPU.shared.debayer(e.cfa, pattern: e.header.bayerPattern ?? SeestarRig.bayerPattern)
        let s = try PlateSolver.solve(rgb, hint: e.header, searchRadius: searchRadius)
        // Every solve measures the camera's real field; framing and planning use it.
        CameraField.record(CameraField(width: rgb.width, height: rgb.height, arcsecPerPixel: s.pixelScale))
        return s.center
    }

    /// Take short frames, solve, sync and re-slew until the target is within `tolerance` degrees.
    public static func center(rig: SeestarRig, on target: SkyCoord, exposure: Double = 4, gain: Int = 80,
                              tolerance: Double = 0.05, maxAttempts: Int = 4,
                              waitForSlew: @Sendable (SeestarRig) async throws -> Void,
                              log: @Sendable (String) -> Void) async throws -> Result {
        var last = Double.infinity
        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            let e = try await rig.expose(.telephoto, seconds: exposure, gain: gain)
            let actual: SkyCoord
            do { actual = try await Task.detached(priority: .userInitiated) { try solve(e) }.value }
            catch {
                log("Plate solve failed (\(error)) — cloud, trees, or too few stars")
                if attempt == maxAttempts { throw error }
                continue
            }
            last = actual.separation(target)
            log(String(format: "Solved: %.2f° from target", last))
            if last <= tolerance { return Result(offsetDegrees: last, attempts: attempt, centred: true) }
            try await rig.sync(to: actual)
            try await rig.slew(to: target)
            try await waitForSlew(rig)
            try await Task.sleep(for: .seconds(2))
        }
        return Result(offsetDegrees: last, attempts: maxAttempts, centred: last <= tolerance * 3)
    }
}
