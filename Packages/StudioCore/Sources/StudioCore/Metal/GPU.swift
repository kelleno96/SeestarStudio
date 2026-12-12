import Foundation
import Metal

/// Shared Metal context. Kernels are compiled from source at first use (no metallib build step).
public final class GPU: @unchecked Sendable {
    public static let shared = GPU()

    public let device: MTLDevice
    let queue: MTLCommandQueue
    private let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private let lock = NSLock()

    private init() {
        guard let d = MTLCreateSystemDefaultDevice() else { fatalError("Metal is not available on this Mac") }
        device = d
        queue = d.makeCommandQueue()!
        do { library = try d.makeLibrary(source: GPU.source, options: nil) }
        catch { fatalError("Metal kernel compile failed: \(error)") }
    }

    public var name: String { device.name }

    func pipeline(_ name: String) -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        if let p = pipelines[name] { return p }
        let f = library.makeFunction(name: name)!
        let p = try! device.makeComputePipelineState(function: f)
        pipelines[name] = p
        return p
    }

    func buffer(_ a: [Float]) -> MTLBuffer {
        a.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: max(4, $0.count), options: .storageModeShared)! }
    }
    func buffer(count: Int) -> MTLBuffer {
        device.makeBuffer(length: max(4, count * 4), options: .storageModeShared)!
    }
    static func read(_ b: MTLBuffer, count: Int) -> [Float] {
        let p = b.contents().assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: p, count: count))
    }

    func run(_ name: String, width: Int, height: Int, _ encode: (MTLComputeCommandEncoder) -> Void) {
        let cb = queue.makeCommandBuffer()!
        let enc = cb.makeComputeCommandEncoder()!
        let p = pipeline(name)
        enc.setComputePipelineState(p)
        encode(enc)
        let tw = p.threadExecutionWidth, th = max(1, p.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }

    // MARK: - Public kernels

    /// Bayer CFA → RGB using Malvar–He–Cutler gradient-corrected interpolation.
    /// `pattern` like "GRBG" describes the 2×2 tile in file row order.
    // Every public kernel wraps its body in an autorelease pool: the stacking pipeline calls these
    // thousands of times inside one GCD block, and without a per-call drain the autoreleased
    // buffers and their shared-memory pages pile up until the system kills the process.
    public func debayer(_ cfa: Image, pattern: String) -> Image {
        precondition(cfa.channels == 1)
        return autoreleasepool {
            let codes = BayerPattern(pattern).codes.map { Int32($0) }
            let w = cfa.width, h = cfa.height
            let inB = buffer(cfa.data), outB = buffer(count: w * h * 3)
            var dims = SIMD2<Int32>(Int32(w), Int32(h))
            var pat = SIMD4<Int32>(codes[0], codes[1], codes[2], codes[3])
            self.run("debayer_mhc", width: w, height: h) { e in
                e.setBuffer(inB, offset: 0, index: 0); e.setBuffer(outB, offset: 0, index: 1)
                e.setBytes(&dims, length: 8, index: 2); e.setBytes(&pat, length: 16, index: 3)
            }
            return Image(width: w, height: h, channels: 3, data: GPU.read(outB, count: w * h * 3))
        }
    }

    /// Resample `src` into a new image of size outW×outH. `inverse` maps output pixel → source pixel
    /// (affine, row-major 2×3: sx = a*x + b*y + c, sy = d*x + e*y + f). Pixels without data are NaN.
    public func warpLanczos(_ src: Image, inverse m: Affine, outWidth: Int, outHeight: Int) -> Image {
        autoreleasepool {
            let w = src.width, h = src.height
            let inB = buffer(src.data), outB = buffer(count: outWidth * outHeight * src.channels)
            var dims = SIMD4<Int32>(Int32(w), Int32(h), Int32(outWidth), Int32(outHeight))
            var ch = Int32(src.channels)
            var mat = [Float(m.a), Float(m.b), Float(m.c), Float(m.d), Float(m.e), Float(m.f)]
            self.run("warp_lanczos3", width: outWidth, height: outHeight) { e in
                e.setBuffer(inB, offset: 0, index: 0); e.setBuffer(outB, offset: 0, index: 1)
                e.setBytes(&dims, length: 16, index: 2); e.setBytes(&mat, length: 24, index: 3)
                e.setBytes(&ch, length: 4, index: 4)
            }
            return Image(width: outWidth, height: outHeight, channels: src.channels,
                         data: GPU.read(outB, count: outWidth * outHeight * src.channels))
        }
    }

    /// Separable Gaussian blur of every channel.
    public func gaussianBlur(_ src: Image, sigma: Float) -> Image {
        if sigma < 0.3 { return src }
        let radius = Int(ceil(sigma * 3))
        var k = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * Double(sigma * sigma)))) }
        let s = k.reduce(0, +); k = k.map { $0 / s }
        return separable(src, kernel: k)
    }

    /// Separable convolution with a symmetric 1-D kernel (applied along x then y), edge-clamped.
    public func separable(_ src: Image, kernel: [Float]) -> Image {
        autoreleasepool {
            let w = src.width, h = src.height, n = src.data.count
            let a = buffer(src.data), tmp = buffer(count: n), out = buffer(count: n)
            let kb = buffer(kernel)
            var dims = SIMD4<Int32>(Int32(w), Int32(h), Int32(src.channels), Int32(kernel.count / 2))
            for (inp, outp, dir) in [(a, tmp, Int32(0)), (tmp, out, Int32(1))] {
                var d = dir
                self.run("conv1d", width: w, height: h * src.channels) { e in
                    e.setBuffer(inp, offset: 0, index: 0); e.setBuffer(outp, offset: 0, index: 1)
                    e.setBuffer(kb, offset: 0, index: 2); e.setBytes(&dims, length: 16, index: 3)
                    e.setBytes(&d, length: 4, index: 4)
                }
            }
            return Image(width: w, height: h, channels: src.channels, data: GPU.read(out, count: n))
        }
    }

    /// Direct 2-D convolution with an arbitrary kernel of odd side `2*radius+1`, row-major and already
    /// normalised. Used where the kernel is not separable in the image axes — the anisotropic PSF of a
    /// deconvolution, whose principal axes are tilted with respect to the frame.
    public func convolve2d(_ src: Image, kernel: [Float], radius: Int) -> Image {
        autoreleasepool {
            let w = src.width, h = src.height, n = src.data.count
            let a = buffer(src.data), out = buffer(count: n), kb = buffer(kernel)
            var dims = SIMD4<Int32>(Int32(w), Int32(h), Int32(src.channels), Int32(radius))
            self.run("conv2d", width: w, height: h * src.channels) { e in
                e.setBuffer(a, offset: 0, index: 0); e.setBuffer(out, offset: 0, index: 1)
                e.setBuffer(kb, offset: 0, index: 2); e.setBytes(&dims, length: 16, index: 3)
            }
            return Image(width: w, height: h, channels: src.channels, data: GPU.read(out, count: n))
        }
    }

    /// À trous (B3-spline, holes) smoothing at a given scale — used by wavelet transforms.
    public func atrous(_ src: Image, scale: Int) -> Image {
        autoreleasepool {
            let w = src.width, h = src.height, n = src.data.count
            let a = buffer(src.data), tmp = buffer(count: n), out = buffer(count: n)
            var dims = SIMD4<Int32>(Int32(w), Int32(h), Int32(src.channels), Int32(1 << scale))
            for (inp, outp, dir) in [(a, tmp, Int32(0)), (tmp, out, Int32(1))] {
                var d = dir
                self.run("atrous_b3", width: w, height: h * src.channels) { e in
                    e.setBuffer(inp, offset: 0, index: 0); e.setBuffer(outp, offset: 0, index: 1)
                    e.setBytes(&dims, length: 16, index: 2); e.setBytes(&d, length: 4, index: 3)
                }
            }
            return Image(width: w, height: h, channels: src.channels, data: GPU.read(out, count: n))
        }
    }

    // MARK: - Kernel source

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    inline float px(device const float* s, int x, int y, int w, int h) {
        x = clamp(x, 0, w - 1); y = clamp(y, 0, h - 1);
        return s[y * w + x];
    }

    // codes: 0=R 1=G 2=B for tile positions (0,0),(1,0),(0,1),(1,1)
    kernel void debayer_mhc(device const float* s [[buffer(0)]], device float* o [[buffer(1)]],
                            constant int2& dims [[buffer(2)]], constant int4& pat [[buffer(3)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int w = dims.x, h = dims.y, x = gid.x, y = gid.y;
        if (x >= w || y >= h) return;
        int idx = (y & 1) * 2 + (x & 1);
        int c = pat[idx];
        float C = px(s,x,y,w,h);
        float n1 = px(s,x,y-1,w,h), s1 = px(s,x,y+1,w,h), e1 = px(s,x+1,y,w,h), w1 = px(s,x-1,y,w,h);
        float n2 = px(s,x,y-2,w,h), s2 = px(s,x,y+2,w,h), e2 = px(s,x+2,y,w,h), w2 = px(s,x-2,y,w,h);
        float ne = px(s,x+1,y-1,w,h), nw = px(s,x-1,y-1,w,h), se = px(s,x+1,y+1,w,h), sw = px(s,x-1,y+1,w,h);
        float r, g, b;
        if (c == 1) {
            g = C;
            // which colour shares this row?
            int rowMate = pat[(y & 1) * 2 + ((x + 1) & 1)];
            // MHC: horizontal-neighbour colour
            float hcol = (5*C + 4*(e1 + w1) - (ne+nw+se+sw) - (e2 + w2) + 0.5f*(n2 + s2)) / 8.0f;
            float vcol = (5*C + 4*(n1 + s1) - (ne+nw+se+sw) - (n2 + s2) + 0.5f*(e2 + w2)) / 8.0f;
            if (rowMate == 0) { r = hcol; b = vcol; } else { b = hcol; r = vcol; }
        } else {
            float gv = (4*C + 2*(n1 + s1 + e1 + w1) - (n2 + s2 + e2 + w2)) / 8.0f;
            float opp = (6*C + 2*(ne+nw+se+sw) - 1.5f*(n2 + s2 + e2 + w2)) / 8.0f;
            g = gv;
            if (c == 0) { r = C; b = opp; } else { b = C; r = opp; }
        }
        int n = w * h, i = y * w + x;
        o[i] = max(r, 0.0f); o[n + i] = max(g, 0.0f); o[2*n + i] = max(b, 0.0f);
    }

    inline float lanczos3(float x) {
        x = fabs(x);
        if (x < 1e-5f) return 1.0f;
        if (x >= 3.0f) return 0.0f;
        float px1 = M_PI_F * x;
        return 3.0f * sin(px1) * sin(px1 / 3.0f) / (px1 * px1);
    }

    kernel void warp_lanczos3(device const float* s [[buffer(0)]], device float* o [[buffer(1)]],
                              constant int4& dims [[buffer(2)]], constant float* m [[buffer(3)]],
                              constant int& ch [[buffer(4)]], uint2 gid [[thread_position_in_grid]]) {
        int w = dims.x, h = dims.y, ow = dims.z, oh = dims.w;
        int x = gid.x, y = gid.y;
        if (x >= ow || y >= oh) return;
        float sx = m[0]*x + m[1]*y + m[2];
        float sy = m[3]*x + m[4]*y + m[5];
        int on = ow * oh, sn = w * h, oi = y * ow + x;
        if (sx < -0.5f || sy < -0.5f || sx > w - 0.5f || sy > h - 0.5f) {
            for (int c = 0; c < ch; c++) o[c*on + oi] = NAN;
            return;
        }
        int ix = int(floor(sx)), iy = int(floor(sy));
        float fx = sx - ix, fy = sy - iy;
        float wx[6], wy[6], sw = 0, swy = 0;
        for (int k = 0; k < 6; k++) { wx[k] = lanczos3(fx - (k - 2)); sw += wx[k]; wy[k] = lanczos3(fy - (k - 2)); swy += wy[k]; }
        for (int k = 0; k < 6; k++) { wx[k] /= sw; wy[k] /= swy; }
        for (int c = 0; c < ch; c++) {
            device const float* p = s + c * sn;
            float acc = 0;
            for (int j = 0; j < 6; j++) {
                int yy = clamp(iy + j - 2, 0, h - 1);
                float row = 0;
                for (int k = 0; k < 6; k++) { int xx = clamp(ix + k - 2, 0, w - 1); row += wx[k] * p[yy * w + xx]; }
                acc += wy[j] * row;
            }
            // Clamp ringing to the local 2x2 range (deringing).
            int x0 = clamp(ix, 0, w-1), x1 = clamp(ix+1, 0, w-1), y0 = clamp(iy, 0, h-1), y1 = clamp(iy+1, 0, h-1);
            float a = p[y0*w+x0], b = p[y0*w+x1], cc = p[y1*w+x0], d = p[y1*w+x1];
            float mn = min(min(a,b),min(cc,d)), mx = max(max(a,b),max(cc,d));
            float span = mx - mn;
            o[c*on + oi] = clamp(acc, mn - 0.3f*span, mx + 0.3f*span);
        }
    }

    kernel void conv1d(device const float* s [[buffer(0)]], device float* o [[buffer(1)]],
                       device const float* k [[buffer(2)]], constant int4& dims [[buffer(3)]],
                       constant int& dir [[buffer(4)]], uint2 gid [[thread_position_in_grid]]) {
        int w = dims.x, h = dims.y, r = dims.w;
        int x = gid.x, yy = gid.y;
        if (x >= w || yy >= h * dims.z) return;
        int c = yy / h, y = yy - c * h;
        device const float* p = s + c * w * h;
        float acc = 0;
        if (dir == 0) { for (int i = -r; i <= r; i++) acc += k[i + r] * p[y * w + clamp(x + i, 0, w - 1)]; }
        else { for (int i = -r; i <= r; i++) acc += k[i + r] * p[clamp(y + i, 0, h - 1) * w + x]; }
        o[c * w * h + y * w + x] = acc;
    }

    kernel void conv2d(device const float* s [[buffer(0)]], device float* o [[buffer(1)]],
                       device const float* k [[buffer(2)]], constant int4& dims [[buffer(3)]],
                       uint2 gid [[thread_position_in_grid]]) {
        int w = dims.x, h = dims.y, r = dims.w;
        int x = gid.x, yy = gid.y;
        if (x >= w || yy >= h * dims.z) return;
        int c = yy / h, y = yy - c * h;
        device const float* p = s + c * w * h;
        int side = 2 * r + 1;
        float acc = 0;
        for (int j = -r; j <= r; j++) {
            device const float* row = p + clamp(y + j, 0, h - 1) * w;
            device const float* kr = k + (j + r) * side;
            for (int i = -r; i <= r; i++) acc += kr[i + r] * row[clamp(x + i, 0, w - 1)];
        }
        o[c * w * h + y * w + x] = acc;
    }

    inline int mirror(int i, int n) { if (i < 0) i = -i; if (i >= n) i = 2*n - 2 - i; return clamp(i, 0, n - 1); }

    kernel void atrous_b3(device const float* s [[buffer(0)]], device float* o [[buffer(1)]],
                          constant int4& dims [[buffer(2)]], constant int& dir [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int w = dims.x, h = dims.y, step = dims.w;
        int x = gid.x, yy = gid.y;
        if (x >= w || yy >= h * dims.z) return;
        int c = yy / h, y = yy - c * h;
        const float k[5] = {1.0f/16, 4.0f/16, 6.0f/16, 4.0f/16, 1.0f/16};
        device const float* p = s + c * w * h;
        float acc = 0;
        if (dir == 0) { for (int i = -2; i <= 2; i++) acc += k[i+2] * p[y * w + mirror(x + i*step, w)]; }
        else { for (int i = -2; i <= 2; i++) acc += k[i+2] * p[mirror(y + i*step, h) * w + x]; }
        o[c * w * h + y * w + x] = acc;
    }
    """
}

/// 2×3 affine transform: (x', y') = (a x + b y + c, d x + e y + f).
public struct Affine: Codable, Hashable, Sendable {
    public var a, b, c, d, e, f: Double
    public init(a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.e = e; self.f = f
    }
    public static let identity = Affine(a: 1, b: 0, c: 0, d: 0, e: 1, f: 0)

    public func apply(_ x: Double, _ y: Double) -> (Double, Double) { (a * x + b * y + c, d * x + e * y + f) }

    public var inverse: Affine {
        let det = a * e - b * d
        let ia = e / det, ib = -b / det, id = -d / det, ie = a / det
        return Affine(a: ia, b: ib, c: -(ia * c + ib * f), d: id, e: ie, f: -(id * c + ie * f))
    }
    /// self ∘ other (apply other first).
    public func compose(_ o: Affine) -> Affine {
        Affine(a: a * o.a + b * o.d, b: a * o.b + b * o.e, c: a * o.c + b * o.f + c,
               d: d * o.a + e * o.d, e: d * o.b + e * o.e, f: d * o.c + e * o.f + f)
    }
    public var rotationDegrees: Double { atan2(d, a) * 180 / .pi }
    public var scale: Double { sqrt(abs(a * e - b * d)) }
    public static func scaling(_ s: Double) -> Affine { Affine(a: s, b: 0, c: 0, d: 0, e: s, f: 0) }
}

public struct BayerPattern: Sendable {
    /// Colour code (0=R,1=G,2=B) for tile positions (0,0),(1,0),(0,1),(1,1).
    public let codes: [Int]
    public init(_ s: String) {
        let map: [Character: Int] = ["R": 0, "G": 1, "B": 2]
        let c = s.uppercased().compactMap { map[$0] }
        codes = c.count == 4 ? c : [1, 0, 2, 1]
    }
    @inline(__always) public func color(_ x: Int, _ y: Int) -> Int { codes[(y & 1) * 2 + (x & 1)] }
}
