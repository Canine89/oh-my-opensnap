import AppKit

/// 썸네일 HUD(256×196pt)에 풀 해상도 5K 이미지를 통째로 올리지 않도록 표시 크기에 맞춰 축소한다.
enum HUDThumbnail {
    static let defaultMaxPixel: CGFloat = 512

    static func make(from cgImage: CGImage, maxPixel: CGFloat = defaultMaxPixel) -> NSImage {
        let scaled = downscaled(cgImage, maxPixel: maxPixel)
        return NSImage(cgImage: scaled, size: NSSize(width: scaled.width, height: scaled.height))
    }

    /// 긴 변이 `maxPixel`을 넘으면 줄인 사본, 아니면 원본 그대로.
    static func downscaled(_ cgImage: CGImage, maxPixel: CGFloat) -> CGImage {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let longest = max(width, height)
        guard longest > maxPixel else { return cgImage }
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
        else { return cgImage }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return ctx.makeImage() ?? cgImage
    }
}
