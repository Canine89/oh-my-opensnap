import CoreGraphics
import Foundation

/// 연속 캡처 프레임을 세로로 이어 붙여 긴 페이지를 한 장의 이미지로 만든다.
///
/// 페이지 위의 각 줄을 **콘텐츠 좌표**(첫 프레임 맨 위 = 0)로 추적한다.
/// - 새로 드러난 줄을 화면 맨 아래에서 바로 떼지 않고, 화면 아래쪽 일정 구간(`commitLagFraction`)
///   위로 올라왔을 때 확정한다. 브라우저가 화면 아래에 겹쳐 그리는 링크 주소 말풍선이나,
///   빠르게 스크롤할 때 아직 덜 그려진 영역이 매 이음새마다 찍히지 않게 하기 위해서다.
///   아직 확정되지 않은 맨 아래 부분은 가장 아래까지 내려간 프레임에서 끝에 한 번만 붙인다.
/// - 위로 되돌아가기·끝 튕김(음수 이동)도 추적하고, 이미 확정한 줄은 다시 붙이지 않는다.
/// - 오른쪽 가장자리에 화면 기준으로 고정된 오버레이(스크롤바)가 확정할 띠에 걸리면
///   바로 위 깨끗한 줄로 채운다.
/// - 상단 고정 헤더·하단 고정 푸터(Sticky bar)를 자동 감지해 매칭에서 제외하고,
///   헤더는 맨 위에 한 번, 푸터는 맨 아래에 한 번만 남긴다.
/// - 좌우 가장자리 5%를 매칭에서 제외해 스크롤바 표시 변화에 흔들리지 않게 한다.
/// - `CGImage.cropping(to:)`는 원본 전체 버퍼를 붙잡으므로, 확정한 띠만 작은 독립 비트맵으로 복사한다.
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

    /// 가장 아래까지 내려간 프레임에서 아직 확정하지 않은 아래쪽 띠. 콘텐츠 좌표 `[contentTop, contentBottom)`.
    private struct Tail {
        let image: CGImage
        let contentTop: Int
        let contentBottom: Int
        /// 이 줄(콘텐츠 좌표)부터 꼬리 끝까지가 내용 없는 빈 줄이다(끝 튕김 여백 판정용).
        let blankFrom: Int
        /// 오른쪽 가장자리 오버레이로 판정해 메운 줄(꼬리 행 기준). 같은 자리 새로 고침 때 이어 쓴다.
        let dirtyEdgeRows: [Bool]?
    }

    private struct FrameAnalysis {
        let width: Int
        let height: Int
        let sampleCols: Int
        /// `sampleCols * height` 크기의 행 우선 루마(0...255) 배열.
        let luma: [UInt8]
        /// 행별 평균 루마 (빠른 변화량/고정 영역 판정, 세로 단면 탐색용).
        let rowMean: [Float]
        /// 행별 가로 대비(이웃 열 루마 차이 평균).
        let rowTexture: [Float]
        /// 매칭에 쓸 '내용 있는 줄' 여부. 페이지 배경색 그대로인 단색 줄만 뺀다
        /// (흰 바탕 줄끼리는 어느 위치에서나 서로 일치해 버려 가짜 매칭을 만든다).
        let informative: [Bool]
        /// 오른쪽 가장자리(스크롤바 자리) 행별 평균 루마.
        let edgeMean: [Float]
        /// 그 바로 왼쪽 같은 폭 구간의 행별 평균 루마(배경 비교용).
        let innerMean: [Float]
    }

    /// 화면 본문 높이 중 아래쪽 몇 %를 '아직 확정하지 않는 구간'으로 둘지.
    static let commitLagFraction: CGFloat = 0.25
    /// 매칭 오차 상한. 내용 있는 줄만 비교하고 가장 나쁜 20%를 버린 평균 루마 차이다.
    /// 같은 화면을 정수 픽셀만큼 옮긴 프레임은 거의 0이고, 엉뚱한 위치는 대개 10을 넘는다.
    static let maxAcceptedMAD: Float = 3.0
    /// 내용 있는 줄로 볼 가로 대비 문턱.
    static let texturedRowThreshold: Float = 1.5
    /// 매칭에 필요한 최소 겹침(본문 높이 대비). 한 번 놓친 뒤엔 더 넓게 겹쳐야 다시 잇는다.
    static let minOverlapFraction: CGFloat = 0.2
    static let resyncOverlapFraction: CGFloat = 0.4
    /// 가장자리 오버레이 판정 문턱(루마).
    static let edgeTolerance: Float = 6.0

    let maxPixelHeight: Int
    /// 오른쪽 가장자리 오버레이(스크롤바)를 찾을 구간 폭(px). 0이면 끈다.
    let overlayEdgeWidth: Int
    private(set) var width: Int = 0
    private(set) var frameHeight: Int = 0
    private(set) var detectedHeaderHeight: Int = 0
    private(set) var detectedFooterHeight: Int = 0

    private var strips: [Strip] = []
    /// 확정된 본문 끝(콘텐츠 좌표, 배타).
    private var committedEnd: Int = 0
    /// `lastFrame` 맨 위 행의 콘텐츠 좌표.
    private var offset: Int = 0
    private var lastDelta: Int = 0
    /// 직전 매칭에 실패해 위치를 놓친 상태.
    private var isLost = false
    private var tail: Tail?
    private var footerStrip: Strip?
    private var lastFrame: FrameAnalysis?
    private var initialFullImage: CGImage?
    private var hasStitchedScroll = false
    /// 마지막으로 확정한 줄의 오른쪽 가장자리 픽셀(BGRA). 오버레이를 메울 때 이어 쓴다.
    private var lastCommittedEdgeRow: [UInt8]?

    init(maxPixelHeight: Int = 24_000, overlayEdgeWidth: Int = 32) {
        self.maxPixelHeight = max(512, maxPixelHeight)
        self.overlayEdgeWidth = max(0, overlayEdgeWidth)
    }

    // MARK: - 기하

    private var bodyTop: Int { detectedHeaderHeight }
    private var bodyBottom: Int { frameHeight - detectedFooterHeight }
    /// 이 줄(프레임 좌표)보다 위로 올라온 콘텐츠만 확정한다.
    private var commitLine: Int {
        let bodyHeight = bodyBottom - bodyTop
        let lag = Int(CGFloat(bodyHeight) * Self.commitLagFraction)
        return max(bodyTop + 1, bodyBottom - lag)
    }
    private var footerHeight: Int { footerStrip?.height ?? 0 }
    /// 최대 높이 안에서 본문이 쓸 수 있는 끝(콘텐츠 좌표).
    private var bodyCap: Int { max(0, maxPixelHeight - footerHeight) }
    /// 최종 이미지 본문 끝(콘텐츠 좌표): 확정분 + 꼬리.
    /// 끝에서 튕겼다 돌아온 경우처럼 꼬리가 지금 화면보다 아래로 빈 줄만 더 가지고 있으면 그 여백은 버린다.
    private var bodyEnd: Int {
        var end = committedEnd
        if let tail {
            let currentEnd = offset + bodyBottom
            if tail.contentBottom > currentEnd, tail.blankFrom <= currentEnd {
                end = max(end, currentEnd)
            } else {
                end = max(end, tail.contentBottom)
            }
        }
        return min(end, bodyCap)
    }

    var totalHeight: Int {
        if hasStitchedScroll {
            return bodyEnd + footerHeight
        }
        return initialFullImage?.height ?? 0
    }

    var isAtHeightLimit: Bool {
        totalHeight >= maxPixelHeight
    }

    private var edgeWidth: Int {
        guard overlayEdgeWidth > 0, width > 0 else { return 0 }
        return min(overlayEdgeWidth, width / 8)
    }

    // MARK: - 프레임 추가

    /// 새 프레임을 분석해 이전 프레임과의 이동량을 찾고, 확정 가능한 줄을 이어 붙인다.
    @discardableResult
    func append(_ image: CGImage) -> AppendResult {
        guard image.width >= 16, image.height >= 32 else { return .noMatch }

        if lastFrame == nil {
            width = image.width
            frameHeight = image.height
            guard let analysis = analyze(image),
                  let copy = Self.copyBand(from: image, topY: 0, height: image.height)
            else { return .noMatch }
            lastFrame = analysis
            initialFullImage = copy
            offset = 0
            return .initialized(width: width, height: frameHeight)
        }

        guard image.width == width, image.height == frameHeight else { return .sizeMismatch }
        guard totalHeight < maxPixelHeight else { return .reachedHeightLimit }
        guard let prev = lastFrame, let curr = analyze(image) else { return .noMatch }

        if Self.isVirtuallyUnchanged(prev, curr) {
            refreshInPlace(image, analysis: curr)
            return .unchanged
        }

        let topStatic = Self.leadingStaticRows(prev, curr, maxRows: Int(CGFloat(frameHeight) * 0.35))
        let bottomStatic = Self.trailingStaticRows(prev, curr, maxRows: Int(CGFloat(frameHeight) * 0.25))

        // 매칭 구간: 스티칭이 시작된 뒤엔 확정된 헤더/푸터만 빼고 본문 전체를 먼저 쓴다.
        // (두 프레임 모두 아래쪽이 비어 있으면 그 빈 줄이 '고정'처럼 보여 탐색 범위를 깎아 먹기 때문)
        // 실패하면 이번 프레임 쌍에서 고정으로 보인 줄까지 빼고 한 번 더 찾는다.
        var ranges: [(top: Int, bottom: Int)] = []
        if hasStitchedScroll {
            ranges.append((detectedHeaderHeight, frameHeight - detectedFooterHeight))
            let trimmed = (max(detectedHeaderHeight, topStatic), frameHeight - max(detectedFooterHeight, bottomStatic))
            if trimmed != ranges[0] { ranges.append(trimmed) }
        } else {
            ranges.append((topStatic, frameHeight - bottomStatic))
        }
        var found: Int?
        for range in ranges {
            found = Self.findScrollDelta(prev: prev, curr: curr,
                                         matchTop: range.top, matchBottom: range.bottom,
                                         minOverlapFraction: isLost ? Self.resyncOverlapFraction : Self.minOverlapFraction,
                                         preferred: lastDelta)
            if found != nil { break }
        }
        guard let delta = found else {
            isLost = true
            return .noMatch
        }
        isLost = false

        if delta == 0 {
            // 위치는 그대로인데 일부만 바뀜(덜 그려졌던 영역이 채워짐 등) → 꼬리만 새로 고친다.
            refreshInPlace(image, analysis: curr)
            return .unchanged
        }

        // 첫 스크롤이 확정되는 순간 고정 헤더/푸터 높이를 기록하고 첫 프레임을 확정분·꼬리·푸터로 나눈다.
        if !hasStitchedScroll {
            guard let firstImage = initialFullImage, startStitching(firstImage: firstImage,
                                                                    headerHeight: topStatic,
                                                                    footerHeight: bottomStatic >= 4 ? bottomStatic : 0)
            else { return .noMatch }
        }

        let heightBefore = totalHeight
        let newOffset = offset + delta
        guard commit(image, analysis: curr, prev: prev, delta: delta, newOffset: newOffset) else {
            return .noMatch
        }
        updateTailIfDeepest(image, analysis: curr, prev: prev, delta: delta, newOffset: newOffset)

        offset = newOffset
        lastFrame = curr
        lastDelta = delta

        let heightAfter = totalHeight
        guard heightAfter > heightBefore else { return .unchanged }
        return .appended(delta: heightAfter - heightBefore, totalHeight: heightAfter)
    }

    private func startStitching(firstImage: CGImage, headerHeight: Int, footerHeight: Int) -> Bool {
        detectedHeaderHeight = headerHeight
        detectedFooterHeight = footerHeight
        let line = commitLine
        guard let committed = Self.copyBand(from: firstImage, topY: 0, height: line),
              let tailImage = Self.copyBand(from: firstImage, topY: line, height: bodyBottom - line)
        else { return false }
        strips = [Strip(image: committed, height: line)]
        committedEnd = line
        lastCommittedEdgeRow = edgeRowBytes(of: committed, row: line - 1)
        tail = Tail(image: tailImage, contentTop: line, contentBottom: bodyBottom, blankFrom: bodyBottom,
                    dirtyEdgeRows: nil)
        if detectedFooterHeight > 0,
           let footer = Self.copyBand(from: firstImage, topY: bodyBottom, height: detectedFooterHeight) {
            footerStrip = Strip(image: footer, height: detectedFooterHeight)
        } else {
            footerStrip = nil
        }
        initialFullImage = nil
        hasStitchedScroll = true
        return true
    }

    /// 확정선 위로 올라온 새 줄을 확정한다. 이번 프레임에 안 보이는 틈은 꼬리에서 메운다.
    private func commit(_ image: CGImage, analysis curr: FrameAnalysis, prev: FrameAnalysis,
                        delta: Int, newOffset: Int) -> Bool {
        let target = min(newOffset + commitLine, bodyCap)
        guard target > committedEnd else { return true }

        var cursor = committedEnd
        var pieces: [Strip] = []
        let visibleTop = newOffset + bodyTop

        if cursor < visibleTop {
            // 한 프레임 사이에 확정선보다 많이 내려감 → 이전 꼬리에 남아 있는 줄로 메운다.
            guard let tail, tail.contentTop <= cursor else { return false }
            let end = min(visibleTop, tail.contentBottom, target)
            guard end > cursor,
                  let band = Self.cropRows(tail.image, top: cursor - tail.contentTop, height: end - cursor),
                  let copy = Self.copyBand(from: band, topY: 0, height: band.height)
            else { return false }
            pieces.append(Strip(image: copy, height: end - cursor))
            cursor = end
            guard cursor >= visibleTop || cursor >= target else { return false }
        }

        if cursor < target {
            let topY = cursor - newOffset
            let height = target - cursor
            let dirty = edgeDirtyFlags(curr: curr, prev: prev, delta: delta, rows: topY..<(topY + height))
            guard let band = makeBand(from: image, topY: topY, height: height,
                                      dirtyEdgeRows: dirty, carry: lastCommittedEdgeRow)
            else { return false }
            pieces.append(Strip(image: band, height: height))
            cursor = target
        }

        for piece in pieces {
            strips.append(piece)
        }
        if let last = pieces.last {
            lastCommittedEdgeRow = edgeRowBytes(of: last.image, row: last.height - 1)
        }
        committedEnd = target
        return true
    }

    /// 지금까지 가장 아래까지 보여 준 프레임이면 꼬리(아직 확정하지 않은 아래쪽)와 푸터를 이 프레임으로 바꾼다.
    private func updateTailIfDeepest(_ image: CGImage, analysis curr: FrameAnalysis, prev: FrameAnalysis?,
                                     delta: Int, newOffset: Int) {
        let frameEnd = newOffset + bodyBottom
        guard frameEnd >= (tail?.contentBottom ?? 0) else { return }
        let start = max(committedEnd, newOffset + bodyTop)
        let topY = start - newOffset
        let height = bodyBottom - topY
        if height > 0 {
            let dirty: [Bool]?
            if let prev {
                dirty = edgeDirtyFlags(curr: curr, prev: prev, delta: delta, rows: topY..<(topY + height))
            } else {
                // 같은 자리 새로 고침: 움직임이 없어 오버레이를 가려낼 단서가 없다.
                // 스크롤바가 서서히 사라지는 중일 수 있으니, 직전 꼬리에서 오버레이였던 줄이
                // 아직 배경과 다르면 계속 오버레이로 본다.
                dirty = carriedDirtyFlags(curr: curr, frameTopY: topY, contentTop: start, count: height)
            }
            if let band = makeBand(from: image, topY: topY, height: height,
                                   dirtyEdgeRows: dirty, carry: lastCommittedEdgeRow) {
                var blankTop = bodyBottom
                while blankTop > topY, Self.isBlankForTrim(curr, row: blankTop - 1) {
                    blankTop -= 1
                }
                tail = Tail(image: band, contentTop: start, contentBottom: frameEnd,
                            blankFrom: newOffset + blankTop, dirtyEdgeRows: dirty)
            }
        } else {
            tail = nil
        }
        if detectedFooterHeight > 0,
           let footer = Self.copyBand(from: image, topY: bodyBottom, height: detectedFooterHeight) {
            footerStrip = Strip(image: footer, height: detectedFooterHeight)
        }
    }

    /// 같은 위치의 새 프레임: 첫 프레임이거나 꼬리를 쥔 프레임이면 최신 화면으로 바꾼다.
    private func refreshInPlace(_ image: CGImage, analysis: FrameAnalysis) {
        if !hasStitchedScroll {
            if let copy = Self.copyBand(from: image, topY: 0, height: image.height) {
                initialFullImage = copy
                lastFrame = analysis
            }
            return
        }
        lastFrame = analysis
        updateTailIfDeepest(image, analysis: analysis, prev: nil, delta: 0, newOffset: offset)
    }

    // MARK: - 렌더

    /// 지금까지 누적된 줄을 한 장의 최종 `CGImage`로 합성한다.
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
        compose(into: ctx, scaleX: 1, scaleY: 1, outputHeight: CGFloat(finalHeight))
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
        compose(into: ctx,
                scaleX: CGFloat(dstW) / CGFloat(width),
                scaleY: CGFloat(dstH) / CGFloat(finalHeight),
                outputHeight: CGFloat(dstH))
        return ctx.makeImage()
    }

    /// 확정분 → 꼬리 → 푸터 순서로 위에서 아래로 그린다(CGContext는 좌하단 원점).
    private func compose(into ctx: CGContext, scaleX: CGFloat, scaleY: CGFloat, outputHeight: CGFloat) {
        let outW = CGFloat(width) * scaleX
        var cursor = 0   // 콘텐츠 좌표
        let end = bodyEnd

        func draw(_ image: CGImage, at contentTop: Int, height: Int) {
            let rect = CGRect(x: 0,
                              y: outputHeight - CGFloat(contentTop + height) * scaleY,
                              width: outW,
                              height: CGFloat(height) * scaleY)
            ctx.draw(image, in: rect)
        }

        for strip in strips {
            guard cursor < end else { break }
            let h = min(strip.height, end - cursor)
            if h == strip.height {
                draw(strip.image, at: cursor, height: h)
            } else if let part = Self.cropRows(strip.image, top: 0, height: h) {
                draw(part, at: cursor, height: h)
            }
            cursor += strip.height
        }
        cursor = min(cursor, end)
        if let tail, cursor < end, tail.contentTop <= cursor,
           let part = Self.cropRows(tail.image, top: cursor - tail.contentTop, height: end - cursor) {
            draw(part, at: cursor, height: end - cursor)
        }
        if let footer = footerStrip {
            draw(footer.image, at: end, height: footer.height)
        }
    }

    /// 메모리를 즉시 비운다.
    func reset() {
        strips.removeAll()
        committedEnd = 0
        offset = 0
        lastDelta = 0
        isLost = false
        tail = nil
        footerStrip = nil
        lastFrame = nil
        initialFullImage = nil
        hasStitchedScroll = false
        lastCommittedEdgeRow = nil
        detectedHeaderHeight = 0
        detectedFooterHeight = 0
        width = 0
        frameHeight = 0
    }

    // MARK: - 가장자리 오버레이(스크롤바)

    /// 확정할 프레임 행들 중 오른쪽 가장자리에 화면 고정 오버레이(스크롤바)가 걸린 행을 찾는다.
    /// 가장자리가 바로 왼쪽 배경과 다른 줄이 이어진 덩어리마다, 한 줄이라도 오버레이 증거가 있으면
    /// 덩어리 전체를 오버레이로 본다. 증거: 화면 같은 자리에 머물렀거나(정지), 콘텐츠와 함께 움직이지 않았다.
    /// 스크롤바 손잡이는 콘텐츠보다 훨씬 느리게 움직이므로 크게 내려가도 일부 줄은 정지 증거를 남긴다.
    private func edgeDirtyFlags(curr: FrameAnalysis, prev: FrameAnalysis, delta: Int, rows: Range<Int>) -> [Bool]? {
        guard edgeWidth > 0, !curr.edgeMean.isEmpty, !prev.edgeMean.isEmpty, delta != 0 else { return nil }
        let tol = Self.edgeTolerance
        let h = curr.height
        var dirtyRow = [Bool](repeating: false, count: h)
        var y = 0
        while y < h {
            guard abs(curr.edgeMean[y] - curr.innerMean[y]) > tol else { y += 1; continue }
            // 배경과 다른 가장자리 덩어리 [y, end)
            var end = y
            var evidence = false
            while end < h, abs(curr.edgeMean[end] - curr.innerMean[end]) > tol {
                let c = curr.edgeMean[end]
                if !evidence {
                    if abs(c - prev.edgeMean[end]) <= tol {
                        evidence = true
                    } else {
                        let py = end + delta
                        if py >= 0, py < prev.height, abs(c - prev.edgeMean[py]) > tol { evidence = true }
                    }
                }
                end += 1
            }
            if evidence {
                for k in y..<end { dirtyRow[k] = true }
            }
            y = end
        }
        let lower = max(0, rows.lowerBound), upper = min(h, rows.upperBound)
        guard lower < upper else { return nil }
        var flags = [Bool](repeating: false, count: rows.count)
        var any = false
        for row in lower..<upper where dirtyRow[row] {
            flags[row - rows.lowerBound] = true
            any = true
        }
        return any ? flags : nil
    }

    private func carriedDirtyFlags(curr: FrameAnalysis, frameTopY: Int, contentTop: Int, count: Int) -> [Bool]? {
        guard let tail, let previous = tail.dirtyEdgeRows, !curr.edgeMean.isEmpty else { return nil }
        var flags = [Bool](repeating: false, count: count)
        var any = false
        for i in 0..<count {
            let tailRow = contentTop + i - tail.contentTop
            let frameRow = frameTopY + i
            guard tailRow >= 0, tailRow < previous.count, previous[tailRow],
                  frameRow >= 0, frameRow < curr.height,
                  abs(curr.edgeMean[frameRow] - curr.innerMean[frameRow]) > Self.edgeTolerance
            else { continue }
            flags[i] = true
            any = true
        }
        return any ? flags : nil
    }

    /// 띠를 독립 비트맵으로 복사하면서, 오버레이 행의 오른쪽 가장자리를 가장 가까운 깨끗한 윗줄로 채운다.
    private func makeBand(from image: CGImage, topY: Int, height: Int,
                          dirtyEdgeRows: [Bool]?, carry: [UInt8]?) -> CGImage? {
        guard let dirty = dirtyEdgeRows, edgeWidth > 0 else {
            return Self.copyBand(from: image, topY: topY, height: height)
        }
        guard height > 0, topY >= 0, topY + height <= image.height,
              let cropped = Self.cropRows(image, top: topY, height: height),
              let ctx = Self.makeBGRAContext(width: image.width, height: height, colorSpace: image.colorSpace)
        else { return nil }
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: image.width, height: height))

        if let base = ctx.data?.assumingMemoryBound(to: UInt8.self) {
            let bpr = ctx.bytesPerRow
            let byteX = (image.width - edgeWidth) * 4
            let byteCount = edgeWidth * 4
            var source: [UInt8]? = carry?.count == byteCount ? carry : nil
            var pendingWithoutSource: [Int] = []
            for row in 0..<height {
                let ptr = base + row * bpr + byteX
                if row < dirty.count, dirty[row] {
                    if let source {
                        source.withUnsafeBufferPointer { ptr.update(from: $0.baseAddress!, count: byteCount) }
                    } else {
                        pendingWithoutSource.append(row)
                    }
                } else {
                    source = Array(UnsafeBufferPointer(start: ptr, count: byteCount))
                    if !pendingWithoutSource.isEmpty, let fill = source {
                        for pending in pendingWithoutSource {
                            let dst = base + pending * bpr + byteX
                            fill.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: byteCount) }
                        }
                        pendingWithoutSource.removeAll()
                    }
                }
            }
        }
        return ctx.makeImage()
    }

    private func edgeRowBytes(of image: CGImage, row: Int) -> [UInt8]? {
        let e = edgeWidth
        guard e > 0, row >= 0, row < image.height,
              let band = Self.cropRows(image, top: row, height: 1),
              let piece = band.cropping(to: CGRect(x: image.width - e, y: 0, width: e, height: 1)),
              let ctx = Self.makeBGRAContext(width: e, height: 1, colorSpace: image.colorSpace)
        else { return nil }
        ctx.setBlendMode(.copy)
        ctx.draw(piece, in: CGRect(x: 0, y: 0, width: e, height: 1))
        guard let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return Array(UnsafeBufferPointer(start: data, count: e * 4))
    }

    // MARK: - 이미지 분석 & 매칭

    /// 좌우 5% 여백(스크롤바 영역)을 제외하고 최대 160열의 행별 루마 버퍼를 추출한다.
    /// 오른쪽 가장자리 오버레이 판정용 열 평균도 함께 구한다.
    private func analyze(_ image: CGImage) -> FrameAnalysis? {
        let width = image.width
        let height = image.height
        let marginX = max(0, min(width / 10, Int(CGFloat(width) * 0.05)))
        let activeWidth = width - marginX * 2
        guard activeWidth >= 8, height >= 32 else { return nil }

        let sampleCols = min(activeWidth, 160)
        let cropRect = CGRect(x: marginX, y: 0, width: activeWidth, height: height)
        guard let activeImage = marginX > 0 ? image.cropping(to: cropRect) : image,
              let active = Self.lumaRows(of: activeImage, columns: sampleCols, interpolation: .low)
        else { return nil }
        let (luma, rowMean) = active
        var rowTexture = [Float](repeating: 0, count: height)
        if sampleCols > 1 {
            let inv = 1.0 / Float(sampleCols - 1)
            luma.withUnsafeBufferPointer { buf in
                guard let p = buf.baseAddress else { return }
                for y in 0..<height {
                    let row = y * sampleCols
                    var sum = 0
                    for x in 1..<sampleCols { sum += abs(Int(p[row + x]) - Int(p[row + x - 1])) }
                    rowTexture[y] = Float(sum) * inv
                }
            }
        }

        var edgeMean: [Float] = []
        var innerMean: [Float] = []
        let e = edgeWidth
        if e > 0,
           let edgeImage = image.cropping(to: CGRect(x: width - e * 2, y: 0, width: e * 2, height: height)),
           let edgeLuma = Self.lumaRows(of: edgeImage, columns: e * 2, interpolation: .none)?.0 {
            edgeMean = [Float](repeating: 0, count: height)
            innerMean = [Float](repeating: 0, count: height)
            let cols = e * 2
            let inv = 1.0 / Float(e)
            for y in 0..<height {
                var inner = 0, edge = 0
                let row = y * cols
                for x in 0..<e { inner += Int(edgeLuma[row + x]) }
                for x in e..<cols { edge += Int(edgeLuma[row + x]) }
                innerMean[y] = Float(inner) * inv
                edgeMean[y] = Float(edge) * inv
            }
        }

        // 단색 줄 가운데 가장 흔한 밝기를 페이지 배경으로 본다. 단색 줄이 드물면 배경 없음.
        var histogram = [Int](repeating: 0, count: 256)
        var flatRows = 0
        for y in 0..<height where rowTexture[y] < Self.texturedRowThreshold {
            histogram[min(255, max(0, Int(rowMean[y].rounded())))] += 1
            flatRows += 1
        }
        var background: Float?
        if flatRows * 10 >= height, let mode = histogram.indices.max(by: { histogram[$0] < histogram[$1] }) {
            background = Float(mode)
        }
        var informative = [Bool](repeating: true, count: height)
        if let background {
            for y in 0..<height where rowTexture[y] < Self.texturedRowThreshold && abs(rowMean[y] - background) <= 3 {
                informative[y] = false
            }
        }

        return FrameAnalysis(width: width, height: height, sampleCols: sampleCols, luma: luma,
                             rowMean: rowMean, rowTexture: rowTexture, informative: informative,
                             edgeMean: edgeMean, innerMean: innerMean)
    }

    private static func lumaRows(of image: CGImage, columns: Int,
                                 interpolation: CGInterpolationQuality) -> ([UInt8], [Float])? {
        let height = image.height
        let bytesPerRow = columns * 4
        var bgra = [UInt8](repeating: 0, count: bytesPerRow * height)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        let ok = bgra.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base,
                                      width: columns,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo)
            else { return false }
            ctx.interpolationQuality = interpolation
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: height))
            return true
        }
        guard ok else { return nil }

        var luma = [UInt8](repeating: 0, count: columns * height)
        var rowMean = [Float](repeating: 0, count: height)
        let invCols = 1.0 / Float(columns)

        bgra.withUnsafeBufferPointer { src in
            luma.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for y in 0..<height {
                    let srcRow = y * bytesPerRow
                    let dstRow = y * columns
                    var sum: Int = 0
                    for x in 0..<columns {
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
        return (luma, rowMean)
    }

    /// 끝 튕김 여백 판정용 빈 줄. 브라우저가 왼쪽 아래에 띄우는 링크 주소 말풍선을 무시하려고
    /// 행의 오른쪽 70%만 본다.
    private static func isBlankForTrim(_ frame: FrameAnalysis, row y: Int) -> Bool {
        let cols = frame.sampleCols
        let start = max(1, Int(Float(cols) * 0.3))
        guard start < cols else { return frame.rowTexture[y] < texturedRowThreshold }
        let base = y * cols
        var sum = 0
        for x in start..<cols { sum += abs(Int(frame.luma[base + x]) - Int(frame.luma[base + x - 1])) }
        return Float(sum) / Float(cols - start) < texturedRowThreshold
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

    /// 스크롤 이동량(px, 아래로 +, 위로 −)을 찾는다.
    /// 1) 행 평균 루마의 세로 단면을 1px 단위로 전부 맞춰 보고 서로 떨어진 후보를 고른다.
    /// 2) 후보 주변을 내용 있는 줄만으로 2D 비교(나쁜 20% 제외 평균)해 확정한다.
    /// 오차가 크거나, 거의 같은 오차의 다른 위치가 있으면(애매) `nil`.
    private static func findScrollDelta(prev: FrameAnalysis,
                                        curr: FrameAnalysis,
                                        matchTop: Int,
                                        matchBottom: Int,
                                        minOverlapFraction: CGFloat,
                                        preferred: Int) -> Int? {
        let matchHeight = matchBottom - matchTop
        guard matchHeight >= 48 else { return nil }

        let minOverlap = max(24, Int(CGFloat(matchHeight) * minOverlapFraction))
        let maxDelta = matchHeight - minOverlap
        guard maxDelta > 0 else { return nil }

        // 1) 세로 단면 전수 탐색
        var profile: [(delta: Int, score: Float)] = []
        profile.reserveCapacity(2 * maxDelta + 1)
        prev.rowMean.withUnsafeBufferPointer { pm in
            curr.rowMean.withUnsafeBufferPointer { cm in
                for d in -maxDelta...maxDelta {
                    let overlap = matchHeight - abs(d)
                    let pStart = matchTop + max(d, 0)
                    let cStart = matchTop + max(-d, 0)
                    let step = max(1, overlap / 256)
                    var sum: Float = 0
                    var n = 0
                    var k = 0
                    while k < overlap {
                        sum += abs(pm[pStart + k] - cm[cStart + k])
                        n += 1
                        k += step
                    }
                    profile.append((d, sum / Float(max(1, n))))
                }
            }
        }
        profile.sort { $0.score < $1.score }

        var seeds: [Int] = []
        for candidate in profile {
            if seeds.allSatisfy({ abs($0 - candidate.delta) >= 4 }) {
                seeds.append(candidate.delta)
                if seeds.count == 8 { break }
            }
        }

        // 2) 내용 있는 줄만으로 정밀 비교
        let textured = (matchTop..<matchBottom).filter { curr.informative[$0] }
        // 후보 주변 ±2px 중 정확한 위치는 줄을 버리지 않은 전체 평균으로 고른다
        // (나쁜 줄을 버린 평균은 1~2px 어긋남의 경계 줄까지 버려 위치를 흐린다).
        // 믿을지 말지는 나쁜 20%를 버린 평균으로 판단한다.
        var refined: [(delta: Int, mad: Float)] = []
        var evaluated = Set<Int>()
        for seed in seeds {
            var best: (delta: Int, mad: Float, full: Float) = (seed, .greatestFiniteMagnitude, .greatestFiniteMagnitude)
            for d in max(-maxDelta, seed - 2)...min(maxDelta, seed + 2) where evaluated.insert(d).inserted {
                let m = texturedMAD(prev: prev, curr: curr, delta: d,
                                    matchTop: matchTop, matchHeight: matchHeight, textured: textured)
                if m.full < best.full || (m.full == best.full && m.trimmed < best.mad) {
                    best = (d, m.trimmed, m.full)
                }
            }
            if best.mad < .greatestFiniteMagnitude { refined.append((best.delta, best.mad)) }
        }
        refined.sort { $0.mad < $1.mad }
        guard var chosen = refined.first, chosen.mad <= maxAcceptedMAD else { return nil }

        // 다른 위치도 비슷한 오차라면 애매한 매칭이다(반복 레이아웃·빈 화면).
        if let rival = refined.dropFirst().first(where: { abs($0.delta - chosen.delta) > 3 }),
           rival.mad < max(chosen.mad * 3, chosen.mad + 3) {
            let nearlyExact: Float = 0.5
            guard chosen.mad < nearlyExact, rival.mad < nearlyExact else { return nil }
            // 둘 다 사실상 완전 일치 → 직전 이동량에 가까운 쪽을 고른다.
            let tied = refined.filter { $0.mad < nearlyExact }
            chosen = tied.min { abs($0.delta - preferred) < abs($1.delta - preferred) } ?? chosen
        }

        // 겹친 영역이 사실상 단색(수직 변화 없음)이면 가짜 오프셋을 채택하지 않는다.
        let overlap = matchHeight - abs(chosen.delta)
        if !hasSufficientVerticalContrast(curr, start: matchTop + max(-chosen.delta, 0), length: overlap) {
            return nil
        }

        return chosen.delta
    }

    /// 겹친 구간에서 현재 프레임의 '내용 있는 줄'만 골라 이전 프레임의 대응 줄과 비교한다.
    /// 오버레이·애니메이션이 일부 줄을 가려도 흔들리지 않도록 가장 나쁜 20%를 버린 평균을 쓴다.
    /// 비교할 줄이 너무 적으면 판단 불가(무한대). `full` 은 줄을 버리지 않은 평균.
    private static func texturedMAD(prev: FrameAnalysis, curr: FrameAnalysis, delta d: Int,
                                    matchTop: Int, matchHeight: Int, textured: [Int]) -> (trimmed: Float, full: Float) {
        let overlap = matchHeight - abs(d)
        let cStart = matchTop + max(-d, 0)
        let cEnd = cStart + overlap
        // textured 는 정렬돼 있으므로 범위를 이분 탐색으로 자른다.
        var lo = 0, hi = textured.count
        while lo < hi { let mid = (lo + hi) / 2; if textured[mid] < cStart { lo = mid + 1 } else { hi = mid } }
        let first = lo
        lo = first; hi = textured.count
        while lo < hi { let mid = (lo + hi) / 2; if textured[mid] < cEnd { lo = mid + 1 } else { hi = mid } }
        let count = lo - first
        guard count >= 6 else { return (.greatestFiniteMagnitude, .greatestFiniteMagnitude) }

        let maxSamples = 160
        let stride = max(1, count / maxSamples)
        var diffs: [Float] = []
        diffs.reserveCapacity(min(count, maxSamples) + 1)
        var i = first
        while i < first + count {
            let y = textured[i]
            diffs.append(rowMAD(prev, rowA: y + d, curr, rowB: y))
            i += stride
        }
        let full = diffs.reduce(0, +) / Float(diffs.count)
        diffs.sort()
        let keep = max(1, Int((Float(diffs.count) * 0.8).rounded(.down)))
        var sum: Float = 0
        for k in 0..<keep { sum += diffs[k] }
        return (sum / Float(keep), full)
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

    // MARK: - 비트맵 도우미

    private static func makeBGRAContext(width: Int, height: Int, colorSpace: CGColorSpace?) -> CGContext? {
        let space = colorSpace?.model == .rgb ? colorSpace! : (CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB())
        return CGContext(data: nil,
                         width: width,
                         height: height,
                         bitsPerComponent: 8,
                         bytesPerRow: 0,
                         space: space,
                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// 위에서부터 `top` 행부터 `height` 행을 잘라 낸다(원본 버퍼를 참조).
    private static func cropRows(_ image: CGImage, top: Int, height: Int) -> CGImage? {
        guard height > 0, top >= 0, top + height <= image.height else { return nil }
        return image.cropping(to: CGRect(x: 0, y: top, width: image.width, height: height))
    }

    /// 원본 전체 `CGImage` 버퍼 참조를 끊기 위해 대상 띠만 새 독립 비트맵으로 복사한다.
    private static func copyBand(from image: CGImage, topY: Int, height: Int) -> CGImage? {
        guard let cropped = cropRows(image, top: topY, height: height),
              let ctx = makeBGRAContext(width: image.width, height: height, colorSpace: image.colorSpace)
        else { return nil }
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: image.width, height: height))
        return ctx.makeImage()
    }
}
