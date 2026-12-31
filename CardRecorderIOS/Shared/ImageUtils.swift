import CoreGraphics
import Foundation

/// Lightweight grayscale floating-point buffer used for OpenCV-free template matching.
public struct GrayscaleImage: Sendable {
    public let width: Int
    public let height: Int
    /// Row-major luminance values normalized to `[0, 1]`.
    public let pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) {
        precondition(width > 0 && height > 0 && pixels.count == width * height)
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Converts a `CGImage` into grayscale floats (`0...1`).
    public static func from(cgImage: CGImage) -> GrayscaleImage? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var gray = [Float](repeating: 0, count: width * height)
        let inv255: Float = 1.0 / 255.0
        for i in 0..<(width * height) {
            let offset = i * 4
            let r = Float(rgba[offset])
            let g = Float(rgba[offset + 1])
            let b = Float(rgba[offset + 2])
            gray[i] = (0.299 * r + 0.587 * g + 0.114 * b) * inv255
        }
        return GrayscaleImage(width: width, height: height, pixels: gray)
    }

    /// Resizes a `CGImage` proportionally to `targetWidth` (equivalent to `ImageUtils.setImgSize`).
    public static func resize(_ cgImage: CGImage, targetWidth: CGFloat) -> CGImage? {
        let srcW = CGFloat(cgImage.width)
        let srcH = CGFloat(cgImage.height)
        guard srcW > 0, srcH > 0, targetWidth >= 2 else { return nil }

        let scale = targetWidth / srcW
        let dstW = max(2, Int((srcW * scale).rounded()))
        let dstH = max(2, Int((srcH * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: dstW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return context.makeImage()
    }

    /// Crops a `CGImage` using a normalized top-left-origin region.
    public static func crop(_ cgImage: CGImage, region: NormalizedRegion) -> CGImage? {
        let rect = region.pixelRect(inWidth: cgImage.width, height: cgImage.height)
        return cgImage.cropping(to: rect)
    }

    /// 2x box-filtered downsample matching OpenCV's `Imgproc.pyrDown` speed optimization.
    public func downsampledBy2() -> GrayscaleImage {
        let dstW = width / 2
        let dstH = height / 2
        guard dstW > 0, dstH > 0 else { return self }

        var out = [Float](repeating: 0, count: dstW * dstH)
        for y in 0..<dstH {
            let srcRow0 = (y * 2) * width
            let srcRow1 = srcRow0 + width
            let dstRow = y * dstW
            for x in 0..<dstW {
                let sx = x * 2
                out[dstRow + x] = 0.25 * (
                    pixels[srcRow0 + sx] +
                    pixels[srcRow0 + sx + 1] +
                    pixels[srcRow1 + sx] +
                    pixels[srcRow1 + sx + 1]
                )
            }
        }
        return GrayscaleImage(width: dstW, height: dstH, pixels: out)
    }
}
