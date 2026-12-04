import CoreGraphics
import Foundation
import ImageIO

/// Fits a source inside the UHD envelope without stretching. Video encoders require even dimensions.
func footageTarget(_ size: CGSize, video: Bool) -> CGSize? {
    guard size.width > 0, size.height > 0 else { return nil }
    let scale = min(3840 / max(size.width, size.height), 2160 / min(size.width, size.height))
    guard scale > 1 else { return nil }
    let unit: CGFloat = video ? 2 : 1
    func scaled(_ value: CGFloat) -> CGFloat { max(unit, (value * scale / unit).rounded() * unit) }
    return CGSize(width: scaled(size.width), height: scaled(size.height))
}

extension FootageNetwork {
    func render(_ image: CGImage, target: CGSize) throws -> CGImage {
        let colors = CGColorSpace(name: CGColorSpace.sRGB)!
        let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let canvas = CGContext(data: nil, width: Int(target.width), height: Int(target.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: colors, bitmapInfo: format) else {
            throw MotionVideoError.rendering("Cannot allocate the enhanced footage canvas.")
        }
        canvas.interpolationQuality = .high
        canvas.setBlendMode(.copy)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let sx = target.width / bounds.width, sy = target.height / bounds.height
        // Image cropping uses top-left coordinates. Quartz places the finished tiles from the bottom.
        func destination(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX * sx, y: (bounds.height - rect.maxY) * sy, width: rect.width * sx, height: rect.height * sy)
        }
        for y in stride(from: 0, to: image.height, by: 256) {
            for x in stride(from: 0, to: image.width, by: 256) {
                try Task.checkCancellation()
                try autoreleasepool {
                    let core = CGRect(x: x, y: y, width: 256, height: 256).intersection(bounds)
                    let padded = core.insetBy(dx: -CGFloat(halo), dy: -CGFloat(halo)).intersection(bounds)
                    guard let tile = image.cropping(to: padded),
                          let ctx = CGContext(data: nil, width: tile.width, height: tile.height, bitsPerComponent: 8,
                                              bytesPerRow: tile.width * 4, space: colors, bitmapInfo: format),
                          let address = ctx.data else { throw MotionVideoError.rendering("Cannot read a footage tile.") }
                    ctx.draw(tile, in: CGRect(origin: .zero, size: padded.size))
                    let rgb = try upscale(Data(bytes: address, count: ctx.bytesPerRow * tile.height),
                                      width: tile.width, height: tile.height)
                    guard let provider = CGDataProvider(data: rgb as CFData),
                          let enhanced = CGImage(width: tile.width * 4, height: tile.height * 4, bitsPerComponent: 8,
                                                 bitsPerPixel: 24, bytesPerRow: tile.width * 12, space: colors,
                                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                    else { throw MotionVideoError.rendering("Cannot assemble enhanced footage.") }
                    let rect = destination(core)
                    canvas.saveGState()
                    canvas.clip(to: CGRect(x: rect.minX.rounded(), y: rect.minY.rounded(),
                                           width: rect.maxX.rounded() - rect.minX.rounded(),
                                           height: rect.maxY.rounded() - rect.minY.rounded()))
                    canvas.draw(enhanced, in: destination(padded))
                    canvas.restoreGState()
                }
            }
        }
        canvas.setBlendMode(.destinationIn)
        canvas.draw(image, in: CGRect(origin: .zero, size: target))
        guard let result = canvas.makeImage() else { throw MotionVideoError.rendering("Cannot finish the enhanced frame.") }
        return result
    }
}
