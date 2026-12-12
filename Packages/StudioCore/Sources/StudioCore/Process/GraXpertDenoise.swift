import Foundation
import CoreML
import CryptoKit

/// Where the AI denoise model comes from and where it's kept.
///
/// A CoreML conversion of GraXpert's denoiser 3.0.2, converted from the ONNX published at
/// `jromanghf/graxpert-models` and hosted on this project's GitHub Releases. The source ONNX is
/// CC BY-NC-SA 4.0 (attribution — noncommercial — shareAlike); this conversion is a derivative and is
/// offered under the same terms. **Non-commercial use only.** The weights are never bundled with or
/// redistributed by this project — they're downloaded on first use, pinned to one revision and checked
/// against their SHA-256, exactly like `SkyModel`.
public enum GraXpertDenoiseModel {
    public static let url = URL(string: "https://github.com/kelleno96/SeestarStudio/releases/download/graxpert-denoise-3.0.2-coreml/graxpert-denoise-3.0.2.mlmodel")!
    public static let sha256 = "888e59cec4842a91d94a57a1f03e04f527dce87dbba0cac0385169e8699155e0"
    public static let approximateBytes: Int64 = 478_327_831
    public static let licenseName = "CC BY-NC-SA 4.0 — derived from GraXpert (jromanghf/graxpert-models); non-commercial"
    public static let licenseURL = URL(string: "https://creativecommons.org/licenses/by-nc-sa/4.0/")!
    public static let sourceURL = URL(string: "https://huggingface.co/jromanghf/graxpert-models")!

    public static var localURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SeestarStudio/Models", isDirectory: true)
        return dir.appendingPathComponent("graxpert-denoise-3.0.2.mlmodel")
    }

    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: localURL.path) }

    /// Download, verify and install. `progress` gets the fraction done.
    public static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let (tmp, resp) = try await URLSession.shared.download(from: url, delegate: ProgressDelegate(progress))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw AlpacaError.badResponse("AI denoise model download failed (\((resp as? HTTPURLResponse)?.statusCode ?? -1))")
        }
        try install(from: tmp)
    }

    /// Verify a local copy and install it (checksum, then move into the model cache).
    public static func install(from file: URL) throws {
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw AlpacaError.badResponse("AI denoise model failed its checksum") }
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: localURL)
        try FileManager.default.copyItem(at: file, to: localURL)
    }

    private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: @Sendable (Double) -> Void
        var observation: NSKeyValueObservation?
        init(_ r: @escaping @Sendable (Double) -> Void) { report = r }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.progress.observe(\.fractionCompleted) { [report] p, _ in report(p.fractionCompleted) }
        }
    }
}

/// The GraXpert AI denoise: the upstream tiled algorithm (graxpert/denoising.py) run on the converted
/// CoreML model, plus the cached model handle.
///
/// 256 px tiles on a 128 px stride with wrapped edges; each tile is normalised per channel by
/// `(x - median)/mad * 0.04` and clipped to ±10, the network runs on it, and only the tile's centre
/// 128×128 is written back (so the poorly-conditioned tile borders never reach the output). Bright
/// pixels are kept wherever the unclipped tile hit the clip bound, then the whole frame is blended
/// towards the original by `strength` and clamped to 0…1.
///
/// The axis convention is the upstream trap: rows are indexed with the height-derived count
/// `ith = H/stride + 1` and columns with `itw = W/stride + 1`; `x = stride*i` is the row offset and
/// `y = stride*j` the column offset. Getting those backwards corrupts any non-square frame.
enum GraXpertDenoise {
    static let window = 256
    static let stride = 128
    static let offset = (window - stride) / 2  // 64
    static let modelThreshold: Float = 10.0    // 3.0.2 (1.0 only for the 1.0.0/1.1.0 models)

    private static var cachedModel: MLModel?
    private static let modelLock = NSLock()

    /// The compiled model, loaded once. `.cpuOnly` because `.all` spends ~107 s initialising this
    /// legacy graph per launch (GPU/ANE backend compilation is not cached across processes).
    static func model() throws -> MLModel {
        modelLock.lock(); defer { modelLock.unlock() }
        if let m = cachedModel { return m }
        guard GraXpertDenoiseModel.isInstalled else {
            throw AlpacaError.badResponse("the AI denoise model is not downloaded yet")
        }
        let compiled = try MLModel.compileModel(at: GraXpertDenoiseModel.localURL)
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuOnly
        let m = try MLModel(contentsOf: compiled, configuration: cfg)
        cachedModel = m
        return m
    }

    /// Drop the cached model (e.g. after the weights change on disk).
    static func resetModel() { modelLock.lock(); cachedModel = nil; modelLock.unlock() }

    /// The tiled algorithm with an injectable per-tile predictor, so the tiling / normalisation /
    /// blending can be unit-tested without the 478 MB model. `predict` receives one clipped,
    /// normalised 256×256×3 tile (NHWC, 196 608 floats) and returns the denoised tile in the same
    /// layout. `img` is planar, nominally 0…1, 1 or 3 channels.
    static func denoise(_ img: Image, strength: Float, predict: ([Float]) throws -> [Float]) throws -> Image {
        let mono = img.channels == 1
        let W = img.width, H = img.height
        // Work in three channels; a mono frame is replicated (the network is RGB).
        var work = img.data
        if mono {
            var d = [Float](repeating: 0, count: H * W * 3)
            for c in 0..<3 { for i in 0..<H * W { d[c * H * W + i] = img.data[i] } }
            work = d
        }

        // Per-channel median / MAD on a 1/4 subsample, exactly as upstream computes them.
        var median = [Float](repeating: 0, count: 3), mad = [Float](repeating: 0, count: 3)
        for c in 0..<3 {
            var s = [Float](); s.reserveCapacity((H / 4 + 1) * (W / 4 + 1))
            let base = c * H * W
            work.withUnsafeBufferPointer { p in
                var y = 0
                while y < H { var x = 0; while x < W { s.append(p[base + y * W + x]); x += 4 }; y += 4 }
            }
            let m = Stats.median(s)
            median[c] = m
            mad[c] = max(Stats.median(s.map { abs($0 - m) }), 1e-8)  // guard a degenerate flat frame
        }

        let ith = H / stride + 1, itw = W / stride + 1
        let dh = ith * stride - H, dw = itw * stride - W
        // Inverse of upstream's wrap padding (dh/dw to a stride multiple, then `offset` on each side),
        // so a tile pixel maps straight back to a source pixel without building a padded copy.
        func rowMap(_ r: Int) -> Int {
            let s2 = r < offset ? r : r - offset
            let s1 = s2 < H + dh ? s2 : s2 - offset
            return s1 < H ? s1 : s1 - dh
        }
        func colMap(_ c: Int) -> Int {
            let s2 = c < offset ? c : c - offset
            let s1 = s2 < W + dw ? s2 : s2 - offset
            return s1 < W ? s1 : s1 - dw
        }

        var output = work  // every source pixel is written by exactly one tile centre; `work` is a safe init
        var norm = [Float](repeating: 0, count: window * window * 3)
        var colSrc = [Int](repeating: 0, count: window)
        var tile = [Float](repeating: 0, count: window * window * 3)

        for i in 0..<ith {
            let x = stride * i
            for j in 0..<itw {
                let y = stride * j
                for dx in 0..<window { colSrc[dx] = colMap(y + dx) }
                var k = 0
                for dy in 0..<window {
                    let pr = rowMap(x + dy)
                    let rowBase = pr * W
                    for dx in 0..<window {
                        let base = rowBase + colSrc[dx]
                        for c in 0..<3 {
                            let v = (work[c * H * W + base] - median[c]) / mad[c] * 0.04
                            norm[k] = v
                            tile[k] = min(max(v, -modelThreshold), modelThreshold)
                            k += 1
                        }
                    }
                }
                let src = try predict(tile)
                // Upstream keeps the original wherever the unclipped tile reached the clip bound.
                for dy in offset..<(offset + stride) {
                    let pr = rowMap(x + dy)
                    let rowBase = pr * W
                    for dx in offset..<(offset + stride) {
                        let t = (dy * window + dx) * 3
                        let base = rowBase + colSrc[dx]
                        for c in 0..<3 {
                            let n = norm[t + c]
                            let m = (n < modelThreshold) ? src[t + c] : n
                            output[c * H * W + base] = m / 0.04 * mad[c] + median[c]
                        }
                    }
                }
            }
        }

        // Blend towards the original by strength, keep the original above the per-channel threshold,
        // clamp to 0…1 — upstream's blend_images.
        let thr0 = modelThreshold / 0.04
        var outData = output
        outData.withUnsafeMutableBufferPointer { o in
            work.withUnsafeBufferPointer { w in
                for c in 0..<3 {
                    let thr = thr0 * mad[c] + median[c]
                    let off = c * H * W
                    for p in 0..<(H * W) {
                        let orig = w[off + p]
                        var b = orig < thr ? o[off + p] : orig
                        b = b * strength + orig * (1 - strength)
                        o[off + p] = min(1, max(0, b))
                    }
                }
            }
        }

        if mono {
            var d = [Float](repeating: 0, count: H * W)
            for p in 0..<H * W { d[p] = (outData[p] + outData[H * W + p] + outData[2 * H * W + p]) / 3 }
            return Image(width: W, height: H, channels: 1, data: d)
        }
        return Image(width: W, height: H, channels: 3, data: outData)
    }

    /// Run the tiled AI denoise on `img` (planar, nominally 0…1, 1 or 3 channels).
    static func run(_ img: Image, strength: Float) throws -> Image {
        let model = try model()
        let arr = try MLMultiArray(shape: [1, NSNumber(value: window), NSNumber(value: window), NSNumber(value: 3)], dataType: .float32)
        let dst = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count)
        precondition(arr.count == window * window * 3)
        return try denoise(img, strength: strength) { tile in
            for i in 0..<tile.count { dst[i] = tile[i] }
            let feed = try MLDictionaryFeatureProvider(dictionary: ["gen_input_image": MLFeatureValue(multiArray: arr)])
            let out = try model.prediction(from: feed)
            guard let dict = out as? MLDictionaryFeatureProvider,
                  let y0 = dict.featureValue(for: "output")?.multiArrayValue else {
                throw AlpacaError.badResponse("AI denoise model returned no output")
            }
            let src = y0.dataPointer.bindMemory(to: Float.self, capacity: y0.count)
            var modelOut = [Float](repeating: 0, count: tile.count)
            for i in 0..<tile.count { modelOut[i] = src[i] }
            return modelOut
        }
    }
}