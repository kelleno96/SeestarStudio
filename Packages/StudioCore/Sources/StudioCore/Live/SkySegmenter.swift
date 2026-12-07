import Foundation
import Metal
import MetalPerformanceShadersGraph
import CryptoKit

/// Reads F32 tensors out of a `.safetensors` file (8-byte header length, JSON header, raw little-endian data).
struct SafeTensors {
    let data: Data
    let entries: [String: (shape: [Int], start: Int, end: Int)]
    let base: Int

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count > 8 else { throw AlpacaError.badResponse("model file is empty") }
        let n = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        base = 8 + Int(n)
        guard base <= data.count,
              let json = try JSONSerialization.jsonObject(with: data.subdata(in: 8..<base)) as? [String: Any]
        else { throw AlpacaError.badResponse("model file header is unreadable") }
        var e = [String: (shape: [Int], start: Int, end: Int)]()
        for (k, v) in json {
            guard let d = v as? [String: Any], let dt = d["dtype"] as? String, dt == "F32",
                  let shape = d["shape"] as? [Int], let off = d["data_offsets"] as? [Int], off.count == 2 else { continue }
            e[k] = (shape, off[0], off[1])
        }
        entries = e
    }

    func floats(_ name: String) throws -> (shape: [Int], values: [Float]) {
        guard let t = entries[name] else { throw AlpacaError.badResponse("model is missing \(name)") }
        let values = data.withUnsafeBytes { raw -> [Float] in
            let p = raw.baseAddress!.advanced(by: base + t.start)
            return Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: Float.self), count: (t.end - t.start) / 4))
        }
        return (t.shape, values)
    }
}

/// SegFormer-B2 (ADE20K, 150 classes) run on the GPU with MPSGraph, straight from NVIDIA's published weights.
///
/// The weights are not part of this project: they're NVIDIA's, under the NVIDIA Source Code License
/// (non-commercial use only), and are downloaded from Hugging Face on first use (`SkyModel`).
public final class SkySegmenter: @unchecked Sendable {
    // MiT-B2 encoder + all-MLP decoder.
    static let hidden = [64, 128, 320, 512], depths = [3, 4, 6, 3], heads = [1, 2, 5, 8]
    static let srRatios = [8, 4, 2, 1], patch = [7, 3, 3, 3], strides = [4, 2, 2, 2]
    static let decoderHidden = 768, classes = 150
    /// ADE20K class ids (SegFormer's 0-based labels): what an outdoor sky looks like to the net. "Ceiling" is the
    /// net's mistake for a featureless glowing sky over a lit wall; the scope is always outdoors, so it counts as sky.
    public static let skyClasses = [2 /* sky */, 5 /* ceiling */]

    let weights: SafeTensors
    let device: MTLDevice
    let queue: MTLCommandQueue
    private var graphs: [String: (MPSGraph, MPSGraphTensor, MPSGraphTensor, MPSGraphTensor)] = [:]
    private let lock = NSLock()

    public init(weightsURL: URL) throws {
        weights = try SafeTensors(url: weightsURL)
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else {
            throw AlpacaError.badResponse("Metal is not available")
        }
        device = d; queue = q
    }

    /// Per-pixel probability of open sky for an RGB image (8-bit, row-major, 3 bytes per pixel), at the image's
    /// own resolution, plus the raw class logits at 1/4 resolution (for testing).
    public func skyProbability(rgb: [UInt8], width W: Int, height H: Int) throws -> (sky: [Float], logits: [Float], lw: Int, lh: Int) {
        let (graph, input, sky, logits) = try graph(width: W, height: H)
        let mean: [Float] = [0.485, 0.456, 0.406], std: [Float] = [0.229, 0.224, 0.225]
        var x = [Float](repeating: 0, count: W * H * 3)
        for i in 0..<(W * H) { for c in 0..<3 { x[i * 3 + c] = (Float(rgb[i * 3 + c]) / 255 - mean[c]) / std[c] } }
        let gdev = MPSGraphDevice(mtlDevice: device)
        let feed = MPSGraphTensorData(device: gdev, data: x.withUnsafeBufferPointer { Data(buffer: $0) },
                                      shape: [1, H as NSNumber, W as NSNumber, 3], dataType: .float32)
        let out = graph.run(with: queue, feeds: [input: feed], targetTensors: [sky, logits], targetOperations: nil)
        var s = [Float](repeating: 0, count: W * H)
        out[sky]!.mpsndarray().readBytes(&s, strideBytes: nil)
        let lh = Self.outSize(H), lw = Self.outSize(W)
        var l = [Float](repeating: 0, count: lw * lh * Self.classes)
        out[logits]!.mpsndarray().readBytes(&l, strideBytes: nil)
        return (s, l, lw, lh)
    }

    /// Spatial size after the first patch embedding (7×7, stride 4, pad 3).
    static func outSize(_ n: Int) -> Int { (n + 2 * 3 - 7) / 4 + 1 }

    private func graph(width W: Int, height H: Int) throws -> (MPSGraph, MPSGraphTensor, MPSGraphTensor, MPSGraphTensor) {
        lock.lock(); defer { lock.unlock() }
        let key = "\(W)x\(H)"
        if let g = graphs[key] { return g }
        let g = try build(width: W, height: H)
        graphs[key] = g
        return g
    }

    // MARK: Graph

    private func build(width W: Int, height H: Int) throws -> (MPSGraph, MPSGraphTensor, MPSGraphTensor, MPSGraphTensor) {
        let g = MPSGraph()
        let input = g.placeholder(shape: [1, H as NSNumber, W as NSNumber, 3], dataType: .float32, name: "image")

        func const(_ v: [Float], _ shape: [Int]) -> MPSGraphTensor {
            g.constant(v.withUnsafeBufferPointer { Data(buffer: $0) }, shape: shape.map { $0 as NSNumber }, dataType: .float32)
        }
        func reshape(_ x: MPSGraphTensor, _ s: [Int]) -> MPSGraphTensor { g.reshape(x, shape: s.map { $0 as NSNumber }, name: nil) }
        /// x [N, Cin] · Wᵀ + b, with the PyTorch weight [Cout, Cin] transposed on the CPU.
        func linear(_ x: MPSGraphTensor, _ name: String, bias: Bool = true) throws -> MPSGraphTensor {
            let (shape, w) = try weights.floats(name + ".weight")
            let o = shape[0], i = shape.dropFirst().reduce(1, *)
            var t = [Float](repeating: 0, count: w.count)
            for r in 0..<o { for c in 0..<i { t[c * o + r] = w[r * i + c] } }
            var y = g.matrixMultiplication(primary: x, secondary: const(t, [i, o]), name: nil)
            if bias { y = g.addition(y, const(try weights.floats(name + ".bias").values, [o]), name: nil) }
            return y
        }
        func layerNorm(_ x: MPSGraphTensor, _ name: String, eps: Float = 1e-5) throws -> MPSGraphTensor {
            let gamma = try weights.floats(name + ".weight").values, beta = try weights.floats(name + ".bias").values
            let mean = g.mean(of: x, axes: [1], name: nil)
            let d = g.subtraction(x, mean, name: nil)
            let v = g.mean(of: g.multiplication(d, d, name: nil), axes: [1], name: nil)
            let inv = g.reciprocalSquareRoot(g.addition(v, g.constant(Double(eps), dataType: .float32), name: nil), name: nil)
            let n = g.multiplication(d, inv, name: nil)
            return g.addition(g.multiplication(n, const(gamma, [gamma.count]), name: nil), const(beta, [beta.count]), name: nil)
        }
        /// NHWC convolution with a PyTorch OIHW weight.
        func conv(_ x: MPSGraphTensor, _ name: String, stride: Int, pad: Int, groups: Int = 1) throws -> MPSGraphTensor {
            let (shape, w) = try weights.floats(name + ".weight")
            let d = MPSGraphConvolution2DOpDescriptor(strideInX: stride, strideInY: stride, dilationRateInX: 1, dilationRateInY: 1,
                                                      groups: groups, paddingLeft: pad, paddingRight: pad, paddingTop: pad, paddingBottom: pad,
                                                      paddingStyle: .explicit, dataLayout: .NHWC, weightsLayout: .OIHW)!
            let y = g.convolution2D(x, weights: const(w, shape), descriptor: d, name: nil)
            let b = try weights.floats(name + ".bias").values
            return g.addition(y, const(b, [1, 1, 1, b.count]), name: nil)
        }
        func gelu(_ x: MPSGraphTensor) -> MPSGraphTensor {
            let e = g.erf(with: g.multiplication(x, g.constant(1 / 2.0.squareRoot(), dataType: .float32), name: nil), name: nil)
            return g.multiplication(g.multiplication(x, g.constant(0.5, dataType: .float32), name: nil),
                                    g.addition(e, g.constant(1, dataType: .float32), name: nil), name: nil)
        }

        // Encoder
        var x = input
        var h = H, w = W
        var features: [(MPSGraphTensor, Int, Int, Int)] = []
        for s in 0..<4 {
            let C = Self.hidden[s], k = Self.patch[s], st = Self.strides[s]
            x = try conv(x, "segformer.encoder.patch_embeddings.\(s).proj", stride: st, pad: k / 2)
            h = (h + 2 * (k / 2) - k) / st + 1; w = (w + 2 * (k / 2) - k) / st + 1
            let N = h * w
            var t = try layerNorm(reshape(x, [N, C]), "segformer.encoder.patch_embeddings.\(s).layer_norm")
            let nh = Self.heads[s], dh = C / nh, sr = Self.srRatios[s]
            for b in 0..<Self.depths[s] {
                let p = "segformer.encoder.block.\(s).\(b)."
                let y = try layerNorm(t, p + "layer_norm_1")
                let q = try linear(y, p + "attention.self.query")
                var kv = y, M = N
                if sr > 1 {
                    let r = try conv(reshape(y, [1, h, w, C]), p + "attention.self.sr", stride: sr, pad: 0)
                    M = ((h - sr) / sr + 1) * ((w - sr) / sr + 1)
                    kv = try layerNorm(reshape(r, [M, C]), p + "attention.self.layer_norm")
                }
                let kk = try linear(kv, p + "attention.self.key"), vv = try linear(kv, p + "attention.self.value")
                let qh = g.transposeTensor(reshape(q, [N, nh, dh]), dimension: 0, withDimension: 1, name: nil)       // [nh, N, dh]
                let kh = g.transposeTensor(g.transposeTensor(reshape(kk, [M, nh, dh]), dimension: 0, withDimension: 1, name: nil),
                                           dimension: 1, withDimension: 2, name: nil)                                // [nh, dh, M]
                let vh = g.transposeTensor(reshape(vv, [M, nh, dh]), dimension: 0, withDimension: 1, name: nil)      // [nh, M, dh]
                var sc = g.matrixMultiplication(primary: qh, secondary: kh, name: nil)
                sc = g.multiplication(sc, g.constant(1 / Double(dh).squareRoot(), dataType: .float32), name: nil)
                sc = g.softMax(with: sc, axis: 2, name: nil)
                let ctx = reshape(g.transposeTensor(g.matrixMultiplication(primary: sc, secondary: vh, name: nil),
                                                    dimension: 0, withDimension: 1, name: nil), [N, C])
                t = g.addition(t, try linear(ctx, p + "attention.output.dense"), name: nil)
                let y2 = try layerNorm(t, p + "layer_norm_2")
                var m = try linear(y2, p + "mlp.dense1")
                m = try conv(reshape(m, [1, h, w, 4 * C]), p + "mlp.dwconv.dwconv", stride: 1, pad: 1, groups: 4 * C)
                m = gelu(reshape(m, [N, 4 * C]))
                t = g.addition(t, try linear(m, p + "mlp.dense2"), name: nil)
            }
            t = try layerNorm(t, "segformer.encoder.layer_norm.\(s)")
            x = reshape(t, [1, h, w, C])
            features.append((t, h, w, C))
        }

        // Decoder: project every stage to 768, upsample to stage-0 size, concatenate deepest first, fuse.
        let (h0, w0) = (features[0].1, features[0].2), D = Self.decoderHidden
        var ups = [MPSGraphTensor]()
        for (i, f) in features.enumerated().reversed() {
            let pr = reshape(try linear(f.0, "decode_head.linear_c.\(i).proj"), [1, f.1, f.2, D])
            ups.append(i == 0 ? pr : g.resize(pr, size: [h0 as NSNumber, w0 as NSNumber], mode: .bilinear,
                                              centerResult: true, alignCorners: false, layout: .NHWC, name: nil))
        }
        let cat = reshape(g.concatTensors(ups, dimension: 3, name: nil), [h0 * w0, 4 * D])
        // linear_fuse (1×1, no bias) with eval-mode batch norm folded in, then ReLU.
        let (_, fw) = try weights.floats("decode_head.linear_fuse.weight")
        let gam = try weights.floats("decode_head.batch_norm.weight").values, bet = try weights.floats("decode_head.batch_norm.bias").values
        let mu = try weights.floats("decode_head.batch_norm.running_mean").values, va = try weights.floats("decode_head.batch_norm.running_var").values
        var wt = [Float](repeating: 0, count: 4 * D * D), bias = [Float](repeating: 0, count: D)
        for o in 0..<D {
            let sc = gam[o] / (va[o] + 1e-5).squareRoot()
            bias[o] = bet[o] - mu[o] * sc
            for i in 0..<(4 * D) { wt[i * D + o] = fw[o * 4 * D + i] * sc }
        }
        var fz = g.addition(g.matrixMultiplication(primary: cat, secondary: const(wt, [4 * D, D]), name: nil), const(bias, [D]), name: nil)
        fz = g.reLU(with: fz, name: nil)
        let logits = try linear(fz, "decode_head.classifier")                                          // [h0·w0, 150]
        let prob = g.softMax(with: logits, axis: 1, name: nil)
        var sky: MPSGraphTensor?
        for c in Self.skyClasses {
            let s = g.sliceTensor(prob, dimension: 1, start: c, length: 1, name: nil)
            sky = sky.map { g.addition($0, s, name: nil) } ?? s
        }
        let skyFull = g.resize(reshape(sky!, [1, h0, w0, 1]), size: [H as NSNumber, W as NSNumber], mode: .bilinear,
                               centerResult: true, alignCorners: false, layout: .NHWC, name: nil)
        return (g, input, skyFull, logits)
    }
}

/// Where the segmentation weights come from and where they're kept. They are NVIDIA's SegFormer-B2 (ADE20K)
/// weights — NVIDIA Source Code License, non-commercial use only — fetched from Hugging Face on first use,
/// pinned to one revision and checked against its SHA-256. They are never bundled with or redistributed by
/// this project.
public enum SkyModel {
    public static let url = URL(string: "https://huggingface.co/nvidia/segformer-b2-finetuned-ade-512-512/resolve/4585665b1bf59b90b831d5145d3e25d6e0743d03/model.safetensors")!
    public static let sha256 = "4a7ab8f05afe62dfdd75338b7fc2eb10ad1347bf5ade78ca2109951f5c717b86"
    public static let approximateBytes: Int64 = 109_899_280
    public static let licenseName = "NVIDIA Source Code License for SegFormer (non-commercial use only)"
    public static let licenseURL = URL(string: "https://github.com/NVlabs/SegFormer/blob/master/LICENSE")!

    public static var localURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SeestarStudio/Models", isDirectory: true)
        return dir.appendingPathComponent("segformer-b2-ade-512.safetensors")
    }

    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: localURL.path) }

    /// Download, verify and install. `progress` gets the fraction done.
    public static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let (tmp, resp) = try await URLSession.shared.download(from: url, delegate: ProgressDelegate(progress))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw AlpacaError.badResponse("model download failed (\((resp as? HTTPURLResponse)?.statusCode ?? -1))") }
        try install(from: tmp)
    }

    /// Verify a local copy (e.g. one Hugging Face's own tools already downloaded) and install it.
    public static func install(from file: URL) throws {
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw AlpacaError.badResponse("model file failed its checksum") }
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
