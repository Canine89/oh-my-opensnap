import AppKit

/// 썸네일 HUD(232×176pt)에 풀 해상도 5K 이미지를 통째로 올리지 않도록 표시 크기에 맞춰 축소한다.
enum HUDThumbnail {
    static let defaultMaxPixel: CGFloat = 464

    static func make(from cgImage: CGImage, maxPixel: CGFloat = defaultMaxPixel) -> NSImage {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let longest = max(width, height)
        if longest <= maxPixel || longest <= 0 {
            return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
        }
        let ratio = maxPixel / longest
        let targetWidth = max(1, Int((width * ratio).rounded()))
        let targetHeight = max(1, Int((height * ratio).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil,
                                  width: targetWidth,
                                  height: targetHeight,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else {
            return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = ctx.makeImage() else {
            return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
        }
        return NSImage(cgImage: scaled, size: NSSize(width: targetWidth, height: targetHeight))
    }
}
