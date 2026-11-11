import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum ExportFormat: String, CaseIterable, Codable, Sendable, Identifiable {
    case tiff16 = "TIFF (16-bit)", png16 = "PNG (16-bit)", jpeg = "JPEG", fits32 = "FITS (32-bit float)"
    public var id: String { rawValue }
    public var fileExtension: String {
        switch self { case .tiff16: "tif"; case .png16: "png"; case .jpeg: "jpg"; case .fits32: "fits" }
    }
}

public enum ImageExport {
    /// Convert a display-ready (already stretched, 0...1) image into a CGImage.
    /// `flipForDisplay`: FITS stores row 0 at the bottom; flip so north-up images look right.
    public static func cgImage(_ img: Image, bits16: Bool = false, flipForDisplay: Bool = true) -> CGImage? {
        let w = img.width, h = img.height, n = img.planeSize
        let comps = img.channels == 3 ? 3 : 1
        let cs = comps == 3 ? CGColorSpace(name: CGColorSpace.sRGB)! : CGColorSpaceCreateDeviceGray()
        let src = img.data
        if bits16 {
            var buf = [UInt16](repeating: 0, count: w * h * comps)
            buf.withUnsafeMutableBufferPointer { o in
                src.withUnsafeBufferPointer { s in
                    parallelRows(h) { y in
                        let sy = flipForDisplay ? h - 1 - y : y
                        for x in 0..<w {
                            for c in 0..<comps {
                                let v = s[c * n + sy * w + x]
                                o[(y * w + x) * comps + c] = UInt16(max(0, min(65535, v * 65535 + 0.5)))
                            }
                        }
                    }
                }
            }
            let data = buf.withUnsafeBufferPointer { Data(buffer: $0) } as CFData
            guard let prov = CGDataProvider(data: data) else { return nil }
            return CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 16 * comps, bytesPerRow: w * comps * 2,
                           space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                           provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        } else {
            let bpp = comps == 3 ? 4 : 1
            var buf = [UInt8](repeating: 255, count: w * h * bpp)
            buf.withUnsafeMutableBufferPointer { o in
                src.withUnsafeBufferPointer { s in
                    parallelRows(h) { y in
                        let sy = flipForDisplay ? h - 1 - y : y
                        for x in 0..<w {
                            for c in 0..<comps {
                                let v = s[c * n + sy * w + x]
                                o[(y * w + x) * bpp + c] = UInt8(max(0, min(255, v * 255 + 0.5)))
                            }
                        }
                    }
                }
            }
            let data = Data(buf) as CFData
            guard let prov = CGDataProvider(data: data) else { return nil }
            let info: UInt32 = comps == 3 ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.none.rawValue
            return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: bpp * 8, bytesPerRow: w * bpp,
                           space: cs, bitmapInfo: CGBitmapInfo(rawValue: info), provider: prov, decode: nil,
                           shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    public static func write(_ cg: CGImage, to url: URL, type: UTType, quality: Double = 0.92) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Export a display-ready image (stretched) or linear data (FITS).
    public static func export(_ img: Image, header: FITSHeader = FITSHeader(), format: ExportFormat, to url: URL) throws {
        switch format {
        case .fits32: try FITS.write(img, header: header, to: url)
        case .tiff16: try write(cgImage(img, bits16: true)!, to: url, type: .tiff)
        case .png16: try write(cgImage(img, bits16: true)!, to: url, type: .png)
        case .jpeg: try write(cgImage(img, bits16: false)!, to: url, type: .jpeg, quality: 0.95)
        }
    }

    public static func jpegData(_ cg: CGImage, quality: Double = 0.85) -> Data? {
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return d as Data
    }

    /// Load a JPEG/PNG (e.g. Seestar thumbnails) as a CGImage.
    public static func loadCGImage(_ url: URL, maxPixel: Int? = nil) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if let m = maxPixel {
            return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                              kCGImageSourceThumbnailMaxPixelSize: m] as CFDictionary)
        }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}
