import CoreGraphics
import Foundation

/// 연속 캡처 프레임을 세로로 이어 붙여 긴 페이지를 한 장의 이미지로 만든다.
///
/// - 상단 고정 헤더·하단 고정 푸터(Sticky bar)를 자동 감지해 매칭에서 제외하고,
///   헤더는 맨 위에 한 번, 푸터는 맨 아래에 한 번만 남긴다.
/// - 좌우 가장자리 5%를 매칭에서 제외해 macOS 스크롤바 표시 변화에 흔들리지 않게 한다.
/// - `CGImage.cropping(to:)`는 원본 전체 버퍼를 붙잡으므로, 새로 추가된 띠만 작은 독립 비트맵으로 복사해
///   긴 페이지에서도 메모리 사용량이 최종 높이의 1배수 수준으로 유지된다.
final class ScrollCaptureStitcher {
    enum AppendResult: Equatable {
        case initialized(width: Int, height: Int)
        case appended(delta: Int, totalHeight: Int)
        case unchanged
        case noMatch
        case reachedHeightLimit
        case sizeMismatch
    }

    private struct Strip {
        let image: CGImage
        let height: Int
    }

    private struct FrameAnalysis {
        let width: Int
        let height: Int
        let sampleCols: Int
        /// `sampleCols * height` 크기의 행 우선 루마(0...255) 배열.
        let luma: [UInt8]
        /// 행별 평균 루마 (빠른 변화량/고정 영역 판정용).
        let rowMean: [Float]
    }

    let maxPixelHeight: Int
    private(set) var width: Int = 0
    private(set) var frameHeight: Int = 0
    private(set) var detectedHeaderHeight: Int = 0
    private(set) var detectedFooterHeight: Int = 0

    private var strips: [Strip] = []
    private var assembledBodyHeight: Int = 0
    private var tailFooterStrip: Strip?
    private var lastFrame: FrameAnalysis?
    private var initialFullImage: CGImage?
    private var hasStitchedScroll = false

    init(maxPixelHeight: Int = 24_000) {
        self.maxPixelHeight = max(512, maxPixelHeight)
    }

    var totalHeight: Int {
        if hasStitchedScroll {
            return assembledBodyHeight + (tailFooterStrip?.height ?? 0)
        }
        return initialFullImage?.height ?? 0
    }

    var isAtHeightLimit: Bool {
        totalHeight >= maxPixelHeight
    }

    /// 새 프레임을 분석해 이전 프레임 아래로 이어 붙인다.
    @discardableResult
    func append(_ image: CGImage) -> AppendResult {
        guard image.width >= 16, image.height >= 32 else { return .noMatch }

        if lastFrame == nil {
            guard let analysis = Self.analyze(image),
                  let copy = Self.copyBand(from: image, topY: 0, height: image.height)
            else { return .noMatch }
            width = image.width
            frameHeight = image.height
            lastFrame = analysis
            initialFullImage = copy
            return .initialized(width: width, height: frameHeight)
        }

        guard image.width == width, image.height == frameHeight else { return .sizeMismatch }
        guard totalHeight < maxPixelHeight else { return .reachedHeightLimit }
        guard let prev = lastFrame, let curr = Self.analyze(image) else { return .noMatch }

        if Self.isVirtuallyUnchanged(prev, curr) {
            return .unchanged
        }

        let topStatic = Self.leadingStaticRows(prev, curr, maxRows: Int(CGFloat(frameHeight) * 0.35))
        let bottomStatic = Self.trailingStaticRows(prev, curr, maxRows: Int(CGFloat(frameHeight) * 0.25))

        let effectiveHeader = max(detectedHeaderHeight, topStatic)
        let effectiveFooter = hasStitchedScroll ? max(detectedFooterHeight, bottomStatic) : bottomStatic
        let matchTop = effectiveHeader
        let matchBottom = frameHeight - effectiveFooter

        guard let delta = Self.findScrollDelta(prev: prev, curr: curr, matchTop: matchTop, matchBottom: matchBottom) else {
            return .noMatch
        }

        // 첫 스크롤이 확정되는 순간 고정 헤더/푸터 높이를 기록하고 첫 프레임의 본문·푸터를 분리한다.
        if !hasStitchedScroll {
            detectedHeaderHeight = topStatic
            detectedFooterHeight = bottomStatic >= 4 ? bottomStatic : 0
            let initialBodyHeight = frameHeight - detectedFooterHeight
            guard let firstImage = initialFullImage,
                  let bodyStrip = Self.copyBand(from: firstImage, topY: 0, height: initialBodyHeight)
            else { return .noMatch }
            strips = [Strip(image: bodyStrip, height: initialBodyHeight)]
            assembledBodyHeight = initialBodyHeight
            if detectedFooterHeight > 0,
               let footerImg = Self.copyBand(from: firstImage, topY: initialBodyHeight, height: detectedFooterHeight) {
                tailFooterStrip = Strip(image: footerImg, height: detectedFooterHeight)
            }
            initialFullImage = nil
            hasStitchedScroll = true
        }

        let remainingCapacity = max(0, maxPixelHeight - totalHeight)
        let appendHeight = min(delta, remainingCapacity)
        guard appendHeight > 0 else { return .reachedHeightLimit }

        // 고정 푸터 바로 위(frameHeight - detectedFooterHeight)에서 새로 노출된 본문 띠만 복사한다.
        let bodyBottom = frameHeight - detectedFooterHeight
        let stripTop = max(0, bodyBottom - delta)
        let clampedHeight = min(appendHeight, bodyBottom - stripTop)
        guard clampedHeight > 0,
              let newStripImage = Self.copyBand(from: image, topY: stripTop, height: clampedHeight)
        else { return .noMatch }

        strips.append(Strip(image: newStripImage, height: clampedHeight))
        assembledBodyHeight += clampedHeight

        if detectedFooterHeight > 0,
           let updatedFooter = Self.copyBand(from: image, topY: bodyBottom, height: detectedFooterHeight) {
            tailFooterStrip = Strip(image: updatedFooter, height: detectedFooterHeight)
        }

        lastFrame = curr
        return .appended(delta: clampedHeight, totalHeight: totalHeight)
    }

    /// 지금까지 누적된 스트립을 한 장의 최종 `CGImage`로 합성한다.
    func renderFinalImage() -> CGImage? {
        if !hasStitchedScroll {
            return initialFullImage
        }
        let finalHeight = totalHeight
        guard width > 0, finalHeight > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil,
                                  width: width,
                                  height: finalHeight,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }

        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)

        // CGContext는 좌하단 원점이므로 상단 스트립부터 아래로 쌓아 내려간다.
        var cursorY = finalHeight
        for strip in strips {
            cursorY -= strip.height
            ctx.draw(strip.image, in: CGRect(x: 0, y: cursorY, width: width, height: strip.height))
        }
        if let footer = tailFooterStrip {
            ctx.draw(footer.image, in: CGRect(x: 0, y: 0, width: width, height: footer.height))
        }
        return ctx.makeImage()
    }

    /// 진행 중 HUD에 보여 줄 경량 세로 미리보기 이미지.
    func renderPreviewImage(maxWidth: Int = 156, maxHeight: Int = 340) -> CGImage? {
        let finalHeight = totalHeight
        guard width > 0, finalHeight > 0 else { return nil }

        let scaleX = CGFloat(maxWidth) / CGFloat(width)
        let scaleY = CGFloat(maxHeight) / CGFloat(finalHeight)
        let scale = min(1, min(scaleX, scaleY))
        let dstW = max(1, Int((CGFloat(width) * scale).rounded()))
        let dstH = max(1, Int((CGFloat(finalHeight) * scale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil,
                                  width: dstW,
                                  height: dstH,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }

        ctx.interpolationQuality = .medium
        if !hasStitchedScroll, let first = initialFullImage {
            ctx.draw(first, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return ctx.makeImage()
        }

        let exactScaleY = CGFloat(dstH) / CGFloat(finalHeight)
        var cursorSrcY = finalHeight
        for strip in strips {
            cursorSrcY -= strip.height
            let rect = CGRect(x: 0,
                              y: CGFloat(cursorSrcY) * exactScaleY,
                              width: CGFloat(dstW),
                              height: max(1, CGFloat(strip.height) * exactScaleY))
            ctx.draw(strip.image, in: rect)
        }
        if let footer = tailFooterStrip {
            let rect = CGRect(x: 0,
                              y: 0,
                              width: CGFloat(dstW),
                              height: max(1, CGFloat(footer.height) * exactScaleY))
            ctx.draw(footer.image, in: rect)
        }
        return ctx.makeImage()
    }

    /// 메모리를 즉시 비운다.
    func reset() {
        strips.removeAll()
        assembledBodyHeight = 0
        tailFooterStrip = nil
        lastFrame = nil
        initialFullImage = nil
        hasStitchedScroll = false
        detectedHeaderHeight = 0
        detectedFooterHeight = 0
        width = 0
        frameHeight = 0
    }

    // MARK: - 이미지 분석 & 매칭

    /// 좌우 5% 여백(스크롤바 영역)을 제외하고 최대 160열의 행별 루마 버퍼를 추출한다.
    private static func analyze(_ image: CGImage) -> FrameAnalysis? {
        let width = image.width
        let height = image.height
        let marginX = max(0, min(width / 10, Int(CGFloat(width) * 0.05)))
        let activeWidth = width - marginX * 2
        guard activeWidth >= 8, height >= 32 else { return nil }

        let sampleCols = min(activeWidth, 160)
        let bytesPerRow = sampleCols * 4
        var bgra = [UInt8](repeating: 0, count: bytesPerRow * height)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        let cropRect = CGRect(x: marginX, y: 0, width: activeWidth, height: height)
        guard let activeImage = marginX > 0 ? image.cropping(to: cropRect) : image else { return nil }

        let ok = bgra.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base,
                                      width: sampleCols,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo)
            else { return false }
            ctx.interpolationQuality = .low
            ctx.setBlendMode(.copy)
            ctx.draw(activeImage, in: CGRect(x: 0, y: 0, width: sampleCols, height: height))
            return true
        }
        guard ok else { return nil }

        var luma = [UInt8](repeating: 0, count: sampleCols * height)
        var rowMean = [Float](repeating: 0, count: height)
        let invCols = 1.0 / Float(sampleCols)

        bgra.withUnsafeBufferPointer { src in
            luma.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for y in 0..<height {
                    let srcRow = y * bytesPerRow
                    let dstRow = y * sampleCols
                    var sum: Int = 0
                    for x in 0..<sampleCols {
                        let o = srcRow + x * 4
                        // BGRA → Rec.601 근사 루마
                        let yVal = (Int(s[o + 2]) * 77 + Int(s[o + 1]) * 150 + Int(s[o]) * 29) >> 8
                        d[dstRow + x] = UInt8(yVal)
                        sum += yVal
                    }
                    rowMean[y] = Float(sum) * invCols
                }
            }
        }

        return FrameAnalysis(width: width, height: height, sampleCols: sampleCols, luma: luma, rowMean: rowMean)
    }

    private static func rowMAD(_ a: FrameAnalysis, rowA: Int, _ b: FrameAnalysis, rowB: Int) -> Float {
        let cols = a.sampleCols
        let offsetA = rowA * cols
        let offsetB = rowB * cols
        var sum = 0
        a.luma.withUnsafeBufferPointer { bufA in
            b.luma.withUnsafeBufferPointer { bufB in
                guard let pA = bufA.baseAddress, let pB = bufB.baseAddress else { return }
                for c in 0..<cols {
                    sum += abs(Int(pA[offsetA + c]) - Int(pB[offsetB + c]))
                }
            }
        }
        return Float(sum) / Float(cols)
    }

    private static func isVirtuallyUnchanged(_ prev: FrameAnalysis, _ curr: FrameAnalysis) -> Bool {
        let height = prev.height
        let step = max(1, height / 120)
        var totalDiff: Float = 0
        var changedRows = 0
        var sampled = 0
        var y = 0
        while y < height {
            let diff = rowMAD(prev, rowA: y, curr, rowB: y)
            totalDiff += diff
            if diff >= 5.0 { changedRows += 1 }
            sampled += 1
            y += step
        }
        guard sampled > 0 else { return true }
        let avg = totalDiff / Float(sampled)
        return avg < 1.2 && Float(changedRows) / Float(sampled) < 0.015
    }

    private static func leadingStaticRows(_ prev: FrameAnalysis, _ curr: FrameAnalysis, maxRows: Int) -> Int {
        let limit = min(prev.height, maxRows)
        var y = 0
        while y < limit {
            if rowMAD(prev, rowA: y, curr, rowB: y) > 2.4 { break }
            y += 1
        }
        return y
    }

    private static func trailingStaticRows(_ prev: FrameAnalysis, _ curr: FrameAnalysis, maxRows: Int) -> Int {
        let height = prev.height
        let limit = min(height, maxRows)
        var count = 0
        while count < limit {
            let y = height - 1 - count
            if rowMAD(prev, rowA: y, curr, rowB: y) > 2.4 { break }
            count += 1
        }
        return count
    }

    /// 2단계(Coarse → Fine) 탐색으로 아래 방향 스크롤 이동량(px)을 찾는다.
    private static func findScrollDelta(prev: FrameAnalysis,
                                        curr: FrameAnalysis,
                                        matchTop: Int,
                                        matchBottom: Int) -> Int? {
        let matchHeight = matchBottom - matchTop
        guard matchHeight >= 48 else { return nil }

        let minDelta = max(4, min(10, matchHeight / 50))
        let minOverlap = max(24, Int(CGFloat(matchHeight) * 0.15))
        let maxDelta = matchHeight - minOverlap
        guard minDelta <= maxDelta else { return nil }

        let coarseStep = max(1, min(6, matchHeight / 120))
        var candidates: [(delta: Int, mad: Float)] = []
        candidates.reserveCapacity((maxDelta - minDelta) / coarseStep + 2)

        var delta = minDelta
        while delta <= maxDelta {
            let overlap = matchHeight - delta
            let rowStep = max(1, overlap / 36)
            let mad = bandMAD(prev: prev,
                              prevStart: matchTop + delta,
                              curr: curr,
                              currStart: matchTop,
                              overlap: overlap,
                              rowStep: rowStep)
            candidates.append((delta, mad))
            delta += coarseStep
        }

        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.mad < $1.mad }

        // 상위 로컬 최소 후보 최대 4개 주변을 1px 단위로 정밀 보정한다.
        var seeds: [Int] = []
        for candidate in candidates {
            if seeds.allSatisfy({ abs($0 - candidate.delta) >= coarseStep * 2 }) {
                seeds.append(candidate.delta)
                if seeds.count == 4 { break }
            }
        }

        var bestDelta = seeds[0]
        var bestMAD: Float = .greatestFiniteMagnitude
        var evaluated = Set<Int>()

        for seed in seeds {
            let low = max(minDelta, seed - coarseStep)
            let high = min(maxDelta, seed + coarseStep)
            for d in low...high where evaluated.insert(d).inserted {
                let overlap = matchHeight - d
                let rowStep = max(1, overlap / 96)
                let mad = bandMAD(prev: prev,
                                  prevStart: matchTop + d,
                                  curr: curr,
                                  currStart: matchTop,
                                  overlap: overlap,
                                  rowStep: rowStep)
                if mad < bestMAD {
                    bestMAD = mad
                    bestDelta = d
                }
            }
        }

        // 허용 오차 초과 → 과속 스크롤·화면 전환·위로 스크롤 등으로 판단.
        guard bestMAD <= 12.0 else { return nil }

        // 겹친 영역이 사실상 단색(수직 변화 없음)이면 가짜 오프셋을 채택하지 않는다.
        let bestOverlap = matchHeight - bestDelta
        if !hasSufficientVerticalContrast(curr, start: matchTop, length: bestOverlap) {
            return nil
        }

        return bestDelta
    }

    private static func bandMAD(prev: FrameAnalysis,
                                prevStart: Int,
                                curr: FrameAnalysis,
                                currStart: Int,
                                overlap: Int,
                                rowStep: Int) -> Float {
        let cols = prev.sampleCols
        var totalDiff: Int = 0
        var rowsSampled = 0
        prev.luma.withUnsafeBufferPointer { bufP in
            curr.luma.withUnsafeBufferPointer { bufC in
                guard let pP = bufP.baseAddress, let pC = bufC.baseAddress else { return }
                var offset = 0
                while offset < overlap {
                    let rowP = (prevStart + offset) * cols
                    let rowC = (currStart + offset) * cols
                    var rowSum = 0
                    for c in 0..<cols {
                        rowSum += abs(Int(pP[rowP + c]) - Int(pC[rowC + c]))
                    }
                    totalDiff += rowSum
                    rowsSampled += 1
                    offset += rowStep
                }
            }
        }
        guard rowsSampled > 0 else { return .greatestFiniteMagnitude }
        return Float(totalDiff) / Float(rowsSampled * cols)
    }

    /// 겹친 구간 안에 실제로 구분 가능한 세로 콘텐츠가 있는지 확인한다(완전 단색 구간 오탐 방지).
    private static func hasSufficientVerticalContrast(_ frame: FrameAnalysis, start: Int, length: Int) -> Bool {
        guard length >= 8 else { return false }
        let step = max(1, length / 48)
        let cols = frame.sampleCols
        var maxRowDelta: Float = 0
        var prevY = start
        var y = start + step
        while y < start + length {
            let meanDiff = abs(frame.rowMean[y] - frame.rowMean[prevY])
            if meanDiff >= 2.0 { return true }
            let mad = rowMAD(frame, rowA: prevY, frame, rowB: y)
            if mad > maxRowDelta { maxRowDelta = mad }
            if maxRowDelta >= 3.5 { return true }
            prevY = y
            y += step
        }
        // 행 평균은 비슷해도 가로로 대비가 있으면(세로 줄무늬/텍스트) cols 내 편차로 확인한다.
        let midRow = (start + length / 2) * cols
        var minL: UInt8 = 255
        var maxL: UInt8 = 0
        for c in 0..<cols {
            let v = frame.luma[midRow + c]
            if v < minL { minL = v }
            if v > maxL { maxL = v }
        }
        return Int(maxL) - Int(minL) >= 12 && maxRowDelta >= 1.5
    }

    /// 원본 전체 `CGImage` 버퍼 참조를 끊기 위해 대상 띠만 새 독립 비트맵으로 복사한다.
    private static func copyBand(from image: CGImage, topY: Int, height: Int) -> CGImage? {
        guard height > 0, topY >= 0, topY + height <= image.height else { return nil }
        let cropRect = CGRect(x: 0, y: topY, width: image.width, height: height)
        guard let cropped = image.cropping(to: cropRect),
              let colorSpace = image.colorSpace?.model == .rgb ? image.colorSpace : CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil,
                                  width: image.width,
                                  height: height,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: image.width, height: height))
        return ctx.makeImage()
    }
}
