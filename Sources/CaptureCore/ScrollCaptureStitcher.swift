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

    private enum MatchOutcome {
        case matched(Int)
        case ambiguous
        case failed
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
        /// 페이지의 주 배경 밝기(단색 배경이 없으면 nil).
        let background: Float?
    }

    /// 화면 본문 높이 중 아래쪽 몇 %를 '아직 확정하지 않는 구간'으로 둘지.
    static let commitLagFraction: CGFloat = 0.25
    /// 매칭 오차 상한. 내용 있는 줄만 비교하고 가장 나쁜 20%를 버린 평균 루마 차이다.
    /// 같은 화면을 정수 픽셀만큼 옮긴 프레임은 거의 0~2이고, 엉뚱한 위치는 대개 10을 넘는다.
    static let maxAcceptedMAD: Float = 4.5
    /// 내용 있는 줄로 볼 가로 대비 문턱.
    static let texturedRowThreshold: Float = 1.2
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
        let trimmedTopHeader = Self.trimmedHeaderHeight(curr, rawTopStatic: topStatic)
        let trimmedBottomFooter = Self.trimmedFooterHeight(curr, rawBottomStatic: bottomStatic)

        // 매칭 구간: 스티칭 중이라도 실제 UI 구조를 가진 지연 Sticky Header/Footer 는
        // 첫 탐색 구간부터 제외해 오차 오염과 오매칭을 막는다.
        // (단순 빈 여백은 trimmedHeaderHeight/trimmedFooterHeight 가 0으로 걸러 탐색 범위를 유지한다.)
        var ranges: [(top: Int, bottom: Int)] = []
        if hasStitchedScroll {
            let primary = (max(detectedHeaderHeight, trimmedTopHeader),
                           frameHeight - max(detectedFooterHeight, trimmedBottomFooter))
            ranges.append(primary)
            let base = (detectedHeaderHeight, frameHeight - detectedFooterHeight)
            if base != primary { ranges.append(base) }
            let trimmed = (max(detectedHeaderHeight, topStatic),
                           frameHeight - max(detectedFooterHeight, bottomStatic))
            if trimmed != primary && trimmed != base { ranges.append(trimmed) }
        } else {
            ranges.append((topStatic, frameHeight - bottomStatic))
        }
        var found: Int?
        var wasAmbiguous = false
        let minOverlapFraction = isLost ? Self.resyncOverlapFraction : Self.minOverlapFraction
        for range in ranges {
            switch Self.findScrollDelta(prev: prev, curr: curr,
                                        matchTop: range.top, matchBottom: range.bottom,
                                        minOverlapFraction: minOverlapFraction,
                                        preferred: lastDelta) {
            case .matched(let delta):
                found = delta
            case .ambiguous:
                // 반복 카드/목록 때문에 서로 떨어진 두 위치가 비슷하게 매칭되면
                // 더 깨끗한 다음 매칭 구간이 있으면 먼저 시도하고, 끝내 못 찾으면 2D 폴백을 막는다.
                wasAmbiguous = true
            case .failed:
                break
            }
            if found != nil { break }
        }
        if found == nil, !wasAmbiguous {
            for range in ranges {
                found = Self.findScrollDelta2D(prev: prev, curr: curr,
                                               matchTop: range.top, matchBottom: range.bottom,
                                               minOverlapFraction: minOverlapFraction,
                                               strict: isLost)
                if found != nil { break }
            }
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
        // 단순 단색 여백은 고정 헤더/푸터로 오인하지 않고 실제 UI 구조가 있을 때만 분리한다.
        if !hasStitchedScroll {
            let headerH = trimmedTopHeader
            let footerH = trimmedBottomFooter
            guard let firstImage = initialFullImage, startStitching(firstImage: firstImage,
                                                                    headerHeight: headerH,
                                                                    footerHeight: footerH)
            else { return .noMatch }
        }

        // 스크롤 도중 새로 나타나는 지연 Sticky Header(예: GitHub README 바)도
        // 현재 프레임에서 본문으로 복사되지 않도록 상단 보호 구간에 반영한다.
        let activeHeader = max(detectedHeaderHeight, trimmedTopHeader)
        let heightBefore = totalHeight
        let newOffset = offset + delta
        guard commit(image, analysis: curr, prev: prev, delta: delta, newOffset: newOffset, activeHeader: activeHeader) else {
            return .noMatch
        }
        updateTailIfDeepest(image, analysis: curr, prev: prev, delta: delta, newOffset: newOffset, activeHeader: activeHeader)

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

    /// 확정선 위로 올라온 새 줄을 확정한다. 이번 프레임에 안 보이거나 지연 Sticky Header에 가린 틈은 꼬리에서 메운다.
    private func commit(_ image: CGImage, analysis curr: FrameAnalysis, prev: FrameAnalysis,
                        delta: Int, newOffset: Int, activeHeader: Int) -> Bool {
        let target = min(newOffset + commitLine, bodyCap)
        guard target > committedEnd else { return true }

        var cursor = committedEnd
        var pieces: [Strip] = []
        let baseVisibleTop = newOffset + bodyTop
        let desiredVisibleTop = newOffset + max(bodyTop, activeHeader)
        let tailCoverableTop = tail.map { min(desiredVisibleTop, $0.contentBottom) } ?? baseVisibleTop
        let visibleTop = max(baseVisibleTop, tailCoverableTop)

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
                                     delta: Int, newOffset: Int, activeHeader: Int = 0) {
        let frameEnd = newOffset + bodyBottom
        guard frameEnd >= (tail?.contentBottom ?? 0) else { return }
        let start = max(committedEnd, newOffset + max(bodyTop, activeHeader))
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
                             edgeMean: edgeMean, innerMean: innerMean, background: background)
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

    /// 두 행에서 루마가 임계치(12) 이상 달라진 열 개수를 센다.
    /// 넓은 흰 여백 문서에서 가는 글자 한 줄만 움직여도 평균 희석 없이 감지한다.
    private static func rowChangedCols(_ a: FrameAnalysis, rowA: Int, _ b: FrameAnalysis, rowB: Int, threshold: Int = 12) -> Int {
        let cols = a.sampleCols
        let offsetA = rowA * cols
        let offsetB = rowB * cols
        var changed = 0
        a.luma.withUnsafeBufferPointer { bufA in
            b.luma.withUnsafeBufferPointer { bufB in
                guard let pA = bufA.baseAddress, let pB = bufB.baseAddress else { return }
                for c in 0..<cols {
                    if abs(Int(pA[offsetA + c]) - Int(pB[offsetB + c])) >= threshold {
                        changed += 1
                    }
                }
            }
        }
        return changed
    }

    private static func isVirtuallyUnchanged(_ prev: FrameAnalysis, _ curr: FrameAnalysis) -> Bool {
        let height = prev.height
        let step = max(1, height / 180)
        var changedRows = 0
        var y = 0
        while y < height {
            if rowChangedCols(prev, rowA: y, curr, rowB: y) >= 2 {
                changedRows += 1
                if changedRows >= 4 { return false }
            }
            y += step
        }
        return true
    }

    private static func leadingStaticRows(_ prev: FrameAnalysis, _ curr: FrameAnalysis, maxRows: Int) -> Int {
        let limit = min(prev.height, maxRows)
        var y = 0
        while y < limit {
            if rowChangedCols(prev, rowA: y, curr, rowB: y) >= 2 { break }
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
            if rowChangedCols(prev, rowA: y, curr, rowB: y) >= 2 { break }
            count += 1
        }
        return count
    }

    /// 상단 정적 구간에서 헤더 아래에 붙은 단순 본문 여백만 제외하고 실제 헤더 높이만 돌려준다.
    private static func trimmedHeaderHeight(_ frame: FrameAnalysis, rawTopStatic: Int) -> Int {
        let clamped = min(rawTopStatic, frame.height)
        guard clamped >= 4, hasStructure(frame, topY: 0, height: clamped) else { return 0 }
        var end = clamped
        if clamped < frame.height, frame.rowTexture[clamped] < Self.texturedRowThreshold {
            let bodyEdgeMean = frame.rowMean[clamped]
            while end > 0,
                  frame.rowTexture[end - 1] < Self.texturedRowThreshold,
                  abs(frame.rowMean[end - 1] - bodyEdgeMean) <= 3 {
                end -= 1
            }
        }
        guard end >= 4, hasStructure(frame, topY: 0, height: end) else { return 0 }
        return end
    }

    /// 하단 정적 구간에서 푸터 위에 붙은 단순 본문 여백만 제외하고 실제 푸터 높이만 돌려준다.
    private static func trimmedFooterHeight(_ frame: FrameAnalysis, rawBottomStatic: Int) -> Int {
        let clamped = min(rawBottomStatic, frame.height)
        guard clamped >= 4, hasStructure(frame, topY: frame.height - clamped, height: clamped) else { return 0 }
        var start = frame.height - clamped
        if start > 0, frame.rowTexture[start - 1] < Self.texturedRowThreshold {
            let bodyEdgeMean = frame.rowMean[start - 1]
            while start < frame.height,
                  frame.rowTexture[start] < Self.texturedRowThreshold,
                  abs(frame.rowMean[start] - bodyEdgeMean) <= 3 {
                start += 1
            }
        }
        let h = frame.height - start
        guard h >= 4, hasStructure(frame, topY: start, height: h) else { return 0 }
        return h
    }

    /// 해당 구간이 단순 단색 여백이 아니라 텍스트·테두리·배경 차이 등 실제 UI 구조(헤더/푸터)를 갖는지 판정한다.
    private static func hasStructure(_ frame: FrameAnalysis, topY: Int, height: Int) -> Bool {
        guard height >= 4, topY >= 0, topY + height <= frame.height else { return false }
        var texturedRows = 0
        var minMean: Float = 255
        var maxMean: Float = 0
        var meanSum: Float = 0
        for y in topY..<(topY + height) {
            if frame.rowTexture[y] >= Self.texturedRowThreshold { texturedRows += 1 }
            let m = frame.rowMean[y]
            if m < minMean { minMean = m }
            if m > maxMean { maxMean = m }
            meanSum += m
        }
        if texturedRows >= 3 { return true }
        if maxMean - minMean >= 12 { return true }

        let bandMean = meanSum / Float(height)
        let adjacentY = topY > 0 ? max(0, topY - 8) : min(frame.height - 1, topY + height + 8)
        return abs(bandMean - frame.rowMean[adjacentY]) >= 14
    }

    /// 화면에 고정된 사이드바·플로팅 위젯·팝업처럼 같은 화면 좌표에서 위아래 2px까지 불변이면서
    /// 주변에 대비가 있거나 페이지 주 배경과 다른 색의 고정 UI 픽셀을 마스킹해 매칭 감점에서 제외한다.
    private static func buildStaticOverlayMask(prev: FrameAnalysis,
                                               curr: FrameAnalysis,
                                               top: Int,
                                               bottom: Int) -> [UInt8] {
        let cols = prev.sampleCols
        let rows = max(0, bottom - top)
        var mask = [UInt8](repeating: 0, count: rows * cols)
        guard rows >= 5, cols >= 3 else { return mask }
        let bg = curr.background

        prev.luma.withUnsafeBufferPointer { bufP in
            curr.luma.withUnsafeBufferPointer { bufC in
                mask.withUnsafeMutableBufferPointer { dst in
                    guard let pP = bufP.baseAddress, let pC = bufC.baseAddress, let m = dst.baseAddress else { return }
                    for r in 2..<(rows - 2) {
                        let y = top + r
                        let rowOff = y * cols
                        let upOff = (y - 2) * cols
                        let dnOff = (y + 2) * cols
                        let dstOff = r * cols
                        for c in 1..<(cols - 1) {
                            let vc = Int(pC[rowOff + c])
                            if abs(Int(pP[rowOff + c]) - vc) <= 3,
                               abs(Int(pP[upOff + c]) - Int(pC[upOff + c])) <= 3,
                               abs(Int(pP[dnOff + c]) - Int(pC[dnOff + c])) <= 3 {
                                let nonBackground = bg.map { abs(Float(vc) - $0) >= 10 } ?? false
                                if nonBackground {
                                    m[dstOff + c] = 1
                                    continue
                                }
                                let edgeHere = abs(vc - Int(pC[rowOff + c - 1]))
                                let edgeUp = abs(Int(pC[upOff + c]) - Int(pC[upOff + c - 1]))
                                let edgeDn = abs(Int(pC[dnOff + c]) - Int(pC[dnOff + c - 1]))
                                if edgeHere >= 6 || edgeUp >= 6 || edgeDn >= 6 {
                                    m[dstOff + c] = 1
                                }
                            }
                        }
                    }
                }
            }
        }
        return mask
    }

    /// 스크롤 이동량(px, 아래로 +, 위로 −)을 찾는다.
    /// 1) 행 평균 루마 + 가로 대비(texture)의 세로 단면을 1px 단위로 전부 맞춰 보고 서로 떨어진 후보를 고른다.
    /// 2) 후보 주변을 내용 있는 줄 + 정적 오버레이 마스크 제외 2D 비교(나쁜 20% 제외 평균 + 전체 평균)해 확정한다.
    /// 반복 패턴으로 애매하면 `.ambiguous`, 오차가 커서 실패하면 `.failed`.
    private static func findScrollDelta(prev: FrameAnalysis,
                                        curr: FrameAnalysis,
                                        matchTop: Int,
                                        matchBottom: Int,
                                        minOverlapFraction: CGFloat,
                                        preferred: Int) -> MatchOutcome {
        let matchHeight = matchBottom - matchTop
        guard matchHeight >= 48 else { return .failed }

        let minOverlap = max(24, Int(CGFloat(matchHeight) * minOverlapFraction))
        let maxDelta = matchHeight - minOverlap
        guard maxDelta > 0 else { return .failed }

        // 1) 세로 단면 전수 탐색 (행 평균 루마 + 가로 대비 결합 → 흰 문서 텍스트 패턴 구분력 강화)
        var profile: [(delta: Int, score: Float)] = []
        profile.reserveCapacity(2 * maxDelta + 1)
        prev.rowMean.withUnsafeBufferPointer { pm in
            curr.rowMean.withUnsafeBufferPointer { cm in
                prev.rowTexture.withUnsafeBufferPointer { pt in
                    curr.rowTexture.withUnsafeBufferPointer { ct in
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
                                    + abs(pt[pStart + k] - ct[cStart + k]) * 2.0
                                n += 1
                                k += step
                            }
                            profile.append((d, sum / Float(max(1, n))))
                        }
                    }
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

        // 2) 내용 있는 줄 + 정적 오버레이 제외 정밀 비교
        let staticMask = buildStaticOverlayMask(prev: prev, curr: curr, top: matchTop, bottom: matchBottom)
        let textured = (matchTop..<matchBottom).filter { curr.informative[$0] }
        var refined: [(delta: Int, mad: Float, robust: Float, mismatchRate: Float, rank: Float)] = []
        var evaluated = Set<Int>()
        for seed in seeds {
            var best: (delta: Int, mad: Float, robust: Float, mismatchRate: Float) = (
                seed, .greatestFiniteMagnitude, .greatestFiniteMagnitude, 1.0
            )
            for d in max(-maxDelta, seed - 2)...min(maxDelta, seed + 2) where evaluated.insert(d).inserted {
                let m = texturedMAD(prev: prev, curr: curr, delta: d,
                                    matchTop: matchTop, matchHeight: matchHeight,
                                    textured: textured, staticMask: staticMask, maskTop: matchTop)
                let score = m.trimmed + m.robust * 0.65 + m.mismatchRate * 6.0
                let bestScore = best.mad + best.robust * 0.65 + best.mismatchRate * 6.0
                if score < bestScore || (score == bestScore && m.trimmed < best.mad) {
                    best = (d, m.trimmed, m.robust, m.mismatchRate)
                }
            }
            if best.mad < .greatestFiniteMagnitude {
                // 반복 카드 리스트에서는 다른 텍스트 줄(10~20%)이 trimmed 에서 잘려 나갈 수 있고,
                // 지연 Sticky 헤더는 일반 full MAD 에 이상치 폭탄을 주므로,
                // 이상치를 캡핑한 robust + 불일치 줄 비율(mismatchRate)로 진짜 정답을 정확히 가른다.
                let rank = best.mad + best.robust * 0.65 + best.mismatchRate * 6.0
                refined.append((best.delta, best.mad, best.robust, best.mismatchRate, rank))
            }
        }
        refined.sort { $0.rank < $1.rank }
        guard var chosen = refined.first, chosen.mad <= maxAcceptedMAD else { return .failed }

        // 다른 위치도 trimmed 와 robust/mismatchRate 모두 거의 같은 오차라면 반복 레이아웃·빈 화면으로 애매한 매칭이다.
        if let rival = refined.dropFirst().first(where: { abs($0.delta - chosen.delta) > 3 }),
           rival.mad <= maxAcceptedMAD * 1.25,
           rival.mad < max(chosen.mad * 1.8, chosen.mad + 0.55),
           rival.rank < max(chosen.rank * 1.45, chosen.rank + 0.55) {
            let nearlyExact: Float = 0.5
            guard chosen.mad < nearlyExact, chosen.robust < 0.8, chosen.mismatchRate < 0.04,
                  rival.mad < nearlyExact, rival.robust < 0.8, rival.mismatchRate < 0.04,
                  preferred != 0
            else { return .ambiguous }
            let tied = refined.filter { $0.mad < nearlyExact && $0.robust < 0.8 && $0.mismatchRate < 0.04 }
            chosen = tied.min { abs($0.delta - preferred) < abs($1.delta - preferred) } ?? chosen
        }

        // 아래로 정상 스크롤 중 갑자기 음수 이동이 뽑혔다면(반복 카드 뒤로 오매칭 위험),
        // 픽셀 단위 일치가 매우 확실한 진짜 위로 스크롤만 허용한다.
        if preferred > 0, chosen.delta < 0,
           (chosen.mad > 1.2 || chosen.mismatchRate > 0.10) {
            return .ambiguous
        }

        // 겹친 영역이 사실상 단색(수직 변화 없음)이면 가짜 오프셋을 채택하지 않는다.
        let overlap = matchHeight - abs(chosen.delta)
        if !hasSufficientVerticalContrast(curr, start: matchTop + max(-chosen.delta, 0), length: overlap) {
            return .ambiguous
        }

        return .matched(chosen.delta)
    }

    /// 1D 세로 단면이 고정 사이드바·플로팅 위젯·팝업에 가려 실패할 때 쓰는 2D 폴백 탐색.
    /// 정적 오버레이 마스크를 제외한 움직이는 본문 픽셀의 Zero-Mean NCC + 에지 일치율로 이동량을 찾는다.
    private static func findScrollDelta2D(prev: FrameAnalysis,
                                          curr: FrameAnalysis,
                                          matchTop: Int,
                                          matchBottom: Int,
                                          minOverlapFraction: CGFloat,
                                          strict: Bool) -> Int? {
        let matchHeight = matchBottom - matchTop
        guard matchHeight >= 48 else { return nil }

        let minOverlap = max(32, Int(CGFloat(matchHeight) * minOverlapFraction))
        let maxDelta = matchHeight - minOverlap
        guard maxDelta >= 2 else { return nil }

        let staticMask = buildStaticOverlayMask(prev: prev, curr: curr, top: matchTop, bottom: matchBottom)
        let coarseStep = max(1, min(6, matchHeight / 140))
        var candidates: [(delta: Int, score: Float)] = []
        candidates.reserveCapacity((maxDelta / coarseStep) * 2 + 4)

        // 아래로(+)와 위로(-) 양방향 탐색
        var d = -maxDelta
        while d <= maxDelta {
            if abs(d) >= 2 {
                let overlap = matchHeight - abs(d)
                let pStart = matchTop + max(d, 0)
                let cStart = matchTop + max(-d, 0)
                let rowStep = max(1, overlap / 48)
                if let m = evaluateOverlap2D(prev: prev, prevStart: pStart, curr: curr, currStart: cStart,
                                             overlap: overlap, rowStep: rowStep,
                                             staticMask: staticMask, maskTop: matchTop) {
                    let score = (1.0 - m.edgeInlierRatio) * 100.0 + m.activeMAD + (1.0 - m.ncc) * 80.0
                    candidates.append((d, score))
                }
            }
            d += coarseStep
        }

        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.score < $1.score }

        var seeds: [Int] = []
        for candidate in candidates {
            if seeds.allSatisfy({ abs($0 - candidate.delta) >= coarseStep * 2 }) {
                seeds.append(candidate.delta)
                if seeds.count == 5 { break }
            }
        }

        var refined: [(delta: Int, score: Float, metrics: (ncc: Float, activeMAD: Float, fullMAD: Float, edgeInlierRatio: Float))] = []
        var evaluated = Set<Int>()

        for seed in seeds {
            let low = max(-maxDelta, seed - coarseStep)
            let high = min(maxDelta, seed + coarseStep)
            var seedBest: (delta: Int, score: Float, metrics: (ncc: Float, activeMAD: Float, fullMAD: Float, edgeInlierRatio: Float))?
            for cand in low...high where abs(cand) >= 2 && evaluated.insert(cand).inserted {
                let overlap = matchHeight - abs(cand)
                let pStart = matchTop + max(cand, 0)
                let cStart = matchTop + max(-cand, 0)
                let rowStep = max(1, overlap / 120)
                guard let m = evaluateOverlap2D(prev: prev, prevStart: pStart, curr: curr, currStart: cStart,
                                                overlap: overlap, rowStep: rowStep,
                                                staticMask: staticMask, maskTop: matchTop) else { continue }
                let score = (1.0 - m.edgeInlierRatio) * 100.0 + m.activeMAD + (1.0 - m.ncc) * 80.0
                if seedBest == nil || score < seedBest!.score {
                    seedBest = (cand, score, m)
                }
            }
            if let seedBest { refined.append(seedBest) }
        }

        refined.sort { $0.score < $1.score }
        guard let chosen = refined.first else { return nil }
        let m = chosen.metrics

        if strict {
            guard m.ncc >= 0.90 && m.edgeInlierRatio >= 0.86 && m.activeMAD <= 10.0 else { return nil }
        } else {
            let strongEdge = m.ncc >= 0.85 && m.edgeInlierRatio >= 0.78 && m.activeMAD <= 16.0
            let robustOverlay = m.edgeInlierRatio >= 0.84 && m.activeMAD <= 12.0 && m.ncc >= 0.65 && m.fullMAD <= 10.0
            guard strongEdge || robustOverlay else { return nil }
        }

        // 2D 폴백에서도 서로 떨어진 2등 후보와 점수 차가 충분해야 반복 레이아웃 오매칭을 막는다.
        if let rival = refined.dropFirst().first(where: { abs($0.delta - chosen.delta) >= 6 }),
           rival.score < max(chosen.score * 1.5, chosen.score + 8.0) {
            return nil
        }

        let overlap = matchHeight - abs(chosen.delta)
        guard hasSufficientVerticalContrast(curr, start: matchTop + max(-chosen.delta, 0), length: overlap) else {
            return nil
        }

        return chosen.delta
    }

    private static func evaluateOverlap2D(prev: FrameAnalysis,
                                          prevStart: Int,
                                          curr: FrameAnalysis,
                                          currStart: Int,
                                          overlap: Int,
                                          rowStep: Int,
                                          staticMask: [UInt8],
                                          maskTop: Int) -> (ncc: Float, activeMAD: Float, fullMAD: Float, edgeInlierRatio: Float)? {
        let cols = prev.sampleCols
        let maskRows = staticMask.count / max(1, cols)
        var count: Double = 0
        var sumP: Double = 0
        var sumC: Double = 0
        var sumPP: Double = 0
        var sumCC: Double = 0
        var sumPC: Double = 0
        var fullDiffSum = 0
        var activeTruncDiffSum = 0
        var activeCount = 0
        var edgeInliers = 0

        prev.luma.withUnsafeBufferPointer { bufP in
            curr.luma.withUnsafeBufferPointer { bufC in
                staticMask.withUnsafeBufferPointer { mBuf in
                    guard let pP = bufP.baseAddress, let pC = bufC.baseAddress else { return }
                    let mPtr = mBuf.baseAddress
                    var offset = 0
                    while offset < overlap {
                        let yP = prevStart + offset
                        let yC = currStart + offset
                        let rowP = yP * cols
                        let rowC = yC * cols
                        let mRowP = yP - maskTop
                        let mRowC = yC - maskTop
                        let hasMaskP = mPtr != nil && mRowP >= 0 && mRowP < maskRows
                        let hasMaskC = mPtr != nil && mRowC >= 0 && mRowC < maskRows

                        for c in 1..<cols {
                            if (hasMaskP && mPtr![mRowP * cols + c] != 0)
                                || (hasMaskC && mPtr![mRowC * cols + c] != 0) {
                                continue
                            }
                            let vp = Int(pP[rowP + c])
                            let vc = Int(pC[rowC + c])
                            let diff = abs(vp - vc)
                            fullDiffSum += diff

                            let edgeP = abs(vp - Int(pP[rowP + c - 1]))
                            let edgeC = abs(vc - Int(pC[rowC + c - 1]))
                            if edgeP >= 6 || edgeC >= 6 {
                                activeTruncDiffSum += min(diff, 36)
                                activeCount += 1
                                if diff <= 14 { edgeInliers += 1 }
                            }

                            let dp = Double(vp)
                            let dc = Double(vc)
                            sumP += dp; sumC += dc
                            sumPP += dp * dp; sumCC += dc * dc; sumPC += dp * dc
                            count += 1
                        }
                        offset += rowStep
                    }
                }
            }
        }

        guard count >= Double(cols * 4) else { return nil }
        let meanP = sumP / count
        let meanC = sumC / count
        let varP = max(0, sumPP - count * meanP * meanP)
        let varC = max(0, sumCC - count * meanC * meanC)
        let denom = sqrt(varP * varC)
        guard denom >= count * 1.5 else { return nil }

        let cov = sumPC - count * meanP * meanC
        let ncc = Float(max(-1.0, min(1.0, cov / denom)))
        let fullMAD = Float(Double(fullDiffSum) / count)
        let activeMAD = activeCount >= 16 ? Float(activeTruncDiffSum) / Float(activeCount) : fullMAD
        let edgeInlierRatio = activeCount >= 16 ? Float(edgeInliers) / Float(activeCount) : (fullMAD <= 6 ? 0.9 : 0.0)
        return (ncc, activeMAD, fullMAD, edgeInlierRatio)
    }

    /// 겹친 구간에서 현재 프레임의 '내용 있는 줄'만 골라 이전 프레임의 대응 줄과 비교한다.
    /// 정적 오버레이 마스크 픽셀은 제외하고,
    /// - `trimmed`: 가장 나쁜 20%를 버린 평균 루마 차
    /// - `robust`: 행별 오차를 상한 캡핑하고 콘텐츠 열 기준으로 정규화한 평균(지연 Sticky 헤더 이상치와 여백 희석 방지)
    /// - `mismatchRate`: 달라진 열이 3개 이상인 불일치 줄의 비율
    private static func texturedMAD(prev: FrameAnalysis, curr: FrameAnalysis, delta d: Int,
                                    matchTop: Int, matchHeight: Int, textured: [Int],
                                    staticMask: [UInt8], maskTop: Int) -> (trimmed: Float, robust: Float, mismatchRate: Float) {
        let overlap = matchHeight - abs(d)
        let cStart = matchTop + max(-d, 0)
        let cEnd = cStart + overlap
        var lo = 0, hi = textured.count
        while lo < hi { let mid = (lo + hi) / 2; if textured[mid] < cStart { lo = mid + 1 } else { hi = mid } }
        let first = lo
        lo = first; hi = textured.count
        while lo < hi { let mid = (lo + hi) / 2; if textured[mid] < cEnd { lo = mid + 1 } else { hi = mid } }
        let count = lo - first
        guard count >= 6 else { return (.greatestFiniteMagnitude, .greatestFiniteMagnitude, 1.0) }

        let maxSamples = 160
        let stride = max(1, count / maxSamples)
        var diffs: [Float] = []
        diffs.reserveCapacity(min(count, maxSamples) + 1)
        var robustSum: Float = 0
        var mismatchedRows = 0
        var i = first
        while i < first + count {
            let y = textured[i]
            let s = maskedRowStats(prev, rowA: y + d, curr, rowB: y, staticMask: staticMask, maskTop: maskTop)
            diffs.append(s.mad)
            var rowErr = min(s.mad, 10.0)
            if s.changedCols >= 3 {
                mismatchedRows += 1
                let activeRatio = Float(s.changedCols) / Float(max(12, s.activeCols))
                rowErr += min(activeRatio * 12.0, 10.0)
            }
            robustSum += rowErr
            i += stride
        }
        let sampleCount = Float(diffs.count)
        let robust = robustSum / sampleCount
        let mismatchRate = Float(mismatchedRows) / sampleCount
        diffs.sort()
        let keep = max(1, Int((sampleCount * 0.8).rounded(.down)))
        var sum: Float = 0
        for k in 0..<keep { sum += diffs[k] }
        return (sum / Float(keep), robust, mismatchRate)
    }

    private static func maskedRowStats(_ a: FrameAnalysis, rowA: Int, _ b: FrameAnalysis, rowB: Int,
                                       staticMask: [UInt8], maskTop: Int) -> (mad: Float, changedCols: Int, activeCols: Int) {
        let cols = a.sampleCols
        let maskRows = staticMask.count / max(1, cols)
        let offsetA = rowA * cols
        let offsetB = rowB * cols
        let mRowA = rowA - maskTop
        let mRowB = rowB - maskTop
        let hasMaskA = mRowA >= 0 && mRowA < maskRows
        let hasMaskB = mRowB >= 0 && mRowB < maskRows
        let bg = b.background
        var sum = 0
        var used = 0
        var changedCols = 0
        var activeCols = 0
        a.luma.withUnsafeBufferPointer { bufA in
            b.luma.withUnsafeBufferPointer { bufB in
                staticMask.withUnsafeBufferPointer { mBuf in
                    guard let pA = bufA.baseAddress, let pB = bufB.baseAddress else { return }
                    let mPtr = mBuf.baseAddress
                    for c in 0..<cols {
                        if let mPtr,
                           ((hasMaskA && mPtr[mRowA * cols + c] != 0) || (hasMaskB && mPtr[mRowB * cols + c] != 0)) {
                            continue
                        }
                        let va = Int(pA[offsetA + c])
                        let vb = Int(pB[offsetB + c])
                        let diff = abs(va - vb)
                        sum += diff
                        used += 1
                        if diff >= 12 { changedCols += 1 }
                        let isEdge = c > 0 && (abs(va - Int(pA[offsetA + c - 1])) >= 8 || abs(vb - Int(pB[offsetB + c - 1])) >= 8)
                        let nonBg = bg.map { abs(Float(va) - $0) >= 10 || abs(Float(vb) - $0) >= 10 } ?? false
                        if isEdge || nonBg { activeCols += 1 }
                    }
                }
            }
        }
        guard used >= max(8, cols / 4) else {
            return (rowMAD(a, rowA: rowA, b, rowB: rowB),
                    rowChangedCols(a, rowA: rowA, b, rowB: rowB),
                    cols)
        }
        return (Float(sum) / Float(used), changedCols, activeCols)
    }

    /// 겹친 구간 안에 실제로 구분 가능한 세로 콘텐츠가 있는지 확인한다(완전 단색 구간 오탐 방지).
    private static func hasSufficientVerticalContrast(_ frame: FrameAnalysis, start: Int, length: Int) -> Bool {
        guard length >= 8 else { return false }
        let step = max(1, length / 64)
        let cols = frame.sampleCols
        var maxRowDelta: Float = 0
        var maxTexture: Float = 0
        var prevY = start
        var y = start + step
        while y < start + length {
            if frame.rowTexture[y] > maxTexture { maxTexture = frame.rowTexture[y] }
            let meanDiff = abs(frame.rowMean[y] - frame.rowMean[prevY])
            if meanDiff >= 1.5 { return true }
            if rowChangedCols(frame, rowA: prevY, frame, rowB: y) >= 3 { return true }
            let mad = rowMAD(frame, rowA: prevY, frame, rowB: y)
            if mad > maxRowDelta { maxRowDelta = mad }
            if maxRowDelta >= 3.0 { return true }
            prevY = y
            y += step
        }
        if maxTexture >= Self.texturedRowThreshold && maxRowDelta >= 1.0 { return true }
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
