import Foundation

/// A registered frame stored on disk as planar Float16 so huge stacks never need to fit in RAM.
public final class CachedFrame: @unchecked Sendable {
    public let url: URL
    public let width: Int, height: Int, channels: Int
    private var mapped: Data?

    public init(url: URL, width: Int, height: Int, channels: Int) {
        self.url = url; self.width = width; self.height = height; self.channels = channels
    }

    public static func write(_ img: Image, to url: URL) throws -> CachedFrame {
        var half = [Float16](repeating: 0, count: img.data.count)
        img.data.withUnsafeBufferPointer { s in
            half.withUnsafeMutableBufferPointer { o in
                let n = s.count, chunks = 32
                DispatchQueue.concurrentPerform(iterations: chunks) { k in
                    for i in (n * k / chunks)..<(n * (k + 1) / chunks) { o[i] = Float16(s[i]) }
                }
            }
        }
        try half.withUnsafeBytes { try Data($0).write(to: url) }
        return CachedFrame(url: url, width: img.width, height: img.height, channels: img.channels)
    }

    func open() throws { if mapped == nil { mapped = try Data(contentsOf: url, options: .alwaysMapped) } }
    func close() { mapped = nil }

    /// Copy rows [y0, y1) of channel c into `dst` as Float.
    func readRows(channel c: Int, y0: Int, y1: Int, into dst: UnsafeMutablePointer<Float>) {
        guard let m = mapped else { return }
        m.withUnsafeBytes { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
            let start = c * width * height + y0 * width
            let n = (y1 - y0) * width
            for i in 0..<n { dst[i] = Float(p[start + i]) }
        }
    }

    public func load() throws -> Image {
        let d = try Data(contentsOf: url)
        var out = [Float](repeating: 0, count: width * height * channels)
        d.withUnsafeBytes { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
            for i in 0..<out.count { out[i] = Float(p[i]) }
        }
        return Image(width: width, height: height, channels: channels, data: out)
    }

    public func delete() { close(); try? FileManager.default.removeItem(at: url) }
}

/// Cooperative cancellation shared between the UI and the engine.
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    public func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
    public func check() throws { if isCancelled { throw CancellationError() } }
}
