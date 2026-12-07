import XCTest
import CoreGraphics

final class ScrollCaptureStitcherTests: XCTestCase {

    func testStitchesMultipleFramesAccuratelyWithoutSeamErrors() throws {
        let width = 320
        let totalPageHeight = 1200
        let viewportHeight = 400
        let fullPage = try makeDistinctivePage(width: width, height: totalPageHeight)

        let stitcher = ScrollCaptureStitcher()
        let offsets = [0, 140, 290, 480, 650, 800]

        for (index, y) in offsets.enumerated() {
            let frame = try XCTUnwrap(fullPage.cropping(to: CGRect(x: 0, y: y, width: width, height: viewportHeight)))
            let result = stitcher.append(frame)
            if index == 0 {
                XCTAssertEqual(result, .initialized(width: width, height: viewportHeight))
            } else {
                let expectedDelta = y - offsets[index - 1]
                guard case .appended(let delta, let totalHeight) = result else {
                    XCTFail("프레임 \(index) 이어붙이기 실패: \(result)")
                    return
                }
                XCTAssertEqual(delta, expectedDelta, accuracy: 1, "프레임 \(index) 스크롤 오프셋 불일치")
                XCTAssertEqual(totalHeight, y + viewportHeight, accuracy: 2)
            }
        }

        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        XCTAssertEqual(stitched.width, width)
        XCTAssertEqual(stitched.height, totalPageHeight, accuracy: 2)

        // 상단, 각 이음새 근처, 하단의 픽셀이 원본 긴 페이지와 일치하는지 확인.
        for sampleY in [20, 395, 535, 685, 875, 1045, 1180] {
            let expected = try pixelColor(fullPage, x: 160, y: sampleY)
            let actual = try pixelColor(stitched, x: 160, y: sampleY)
            XCTAssertEqual(actual.r, expected.r, accuracy: 2, "y=\(sampleY) R 불일치")
            XCTAssertEqual(actual.g, expected.g, accuracy: 2, "y=\(sampleY) G 불일치")
            XCTAssertEqual(actual.b, expected.b, accuracy: 2, "y=\(sampleY) B 불일치")
        }
    }

    func testDetectsStickyHeaderAndFooterWithoutDuplication() throws {
        let width = 320
        let viewportHeight = 400
        let headerHeight = 60
        let footerHeight = 40
        let bodyViewportHeight = viewportHeight - headerHeight - footerHeight   // 300
        let totalBodyHeight = 720
        let body = try makeDistinctivePage(width: width, height: totalBodyHeight)

        let stitcher = ScrollCaptureStitcher()
        let scrollOffsets = [0, 140, 280, 420]

        for (index, scrollY) in scrollOffsets.enumerated() {
            let frame = try makeStickyFrame(width: width,
                                            viewportHeight: viewportHeight,
                                            headerHeight: headerHeight,
                                            footerHeight: footerHeight,
                                            body: body,
                                            scrollY: scrollY,
                                            bodyViewportHeight: bodyViewportHeight)
            let result = stitcher.append(frame)
            if index == 0 {
                XCTAssertEqual(result, .initialized(width: width, height: viewportHeight))
            } else {
                guard case .appended(let delta, _) = result else {
                    XCTFail("고정 헤더/푸터 프레임 \(index) 매칭 실패: \(result)")
                    return
                }
                XCTAssertEqual(delta, 140, accuracy: 1)
            }
        }

        XCTAssertGreaterThanOrEqual(stitcher.detectedHeaderHeight, headerHeight - 2)
        XCTAssertGreaterThanOrEqual(stitcher.detectedFooterHeight, footerHeight - 2)

        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        let expectedTotal = headerHeight + totalBodyHeight + footerHeight
        XCTAssertEqual(stitched.height, expectedTotal, accuracy: 4)

        // 맨 위는 고정 헤더(진한 남색)
        let topHeader = try pixelColor(stitched, x: 160, y: 20)
        XCTAssertLessThan(topHeader.r, 40)
        XCTAssertGreaterThan(topHeader.b, 120)

        // 맨 아래는 고정 푸터(짙은 초록)
        let bottomFooter = try pixelColor(stitched, x: 160, y: stitched.height - 15)
        XCTAssertLessThan(bottomFooter.r, 40)
        XCTAssertGreaterThan(bottomFooter.g, 120)

        // 본문 이음새 구간(y = headerHeight + 310)에 헤더가 중복되지 않고 본문 픽셀이 이어져야 한다.
        let expectedBodyMid = try pixelColor(body, x: 160, y: 310)
        let actualBodyMid = try pixelColor(stitched, x: 160, y: headerHeight + 310)
        XCTAssertEqual(actualBodyMid.r, expectedBodyMid.r, accuracy: 3)
        XCTAssertEqual(actualBodyMid.g, expectedBodyMid.g, accuracy: 3)
        XCTAssertEqual(actualBodyMid.b, expectedBodyMid.b, accuracy: 3)
    }

    func testIgnoresScrollbarMovementAtRightEdge() throws {
        let width = 320
        let viewportHeight = 400
        let page = try makeDistinctivePage(width: width, height: 800)

        let stitcher = ScrollCaptureStitcher()
        let frame1 = try makeFrameWithScrollbar(from: page, scrollY: 0, viewportHeight: viewportHeight, thumbY: 30)
        let frame2 = try makeFrameWithScrollbar(from: page, scrollY: 160, viewportHeight: viewportHeight, thumbY: 180)

        XCTAssertEqual(stitcher.append(frame1), .initialized(width: width, height: viewportHeight))
        guard case .appended(let delta, _) = stitcher.append(frame2) else {
            XCTFail("스크롤바가 움직여도 매칭에 성공해야 한다")
            return
        }
        XCTAssertEqual(delta, 160, accuracy: 1)
    }

    func testDetectsUnchangedFrameAndRejectsDisjointJump() throws {
        let width = 300
        let viewportHeight = 360
        let page = try makeDistinctivePage(width: width, height: 1100)
        let frame1 = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 0, width: width, height: viewportHeight)))
        let jumped = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 700, width: width, height: viewportHeight)))

        let stitcher = ScrollCaptureStitcher()
        XCTAssertEqual(stitcher.append(frame1), .initialized(width: width, height: viewportHeight))
        XCTAssertEqual(stitcher.append(frame1), .unchanged)
        XCTAssertEqual(stitcher.append(jumped), .noMatch)
        XCTAssertEqual(stitcher.totalHeight, viewportHeight)
    }

    func testRespectsMaxPixelHeightLimitAndGeneratesBoundedPreview() throws {
        let width = 280
        let viewportHeight = 320
        let page = try makeDistinctivePage(width: width, height: 1000)

        let stitcher = ScrollCaptureStitcher(maxPixelHeight: 540)
        let f1 = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 0, width: width, height: viewportHeight)))
        let f2 = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 150, width: width, height: viewportHeight)))
        let f3 = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 300, width: width, height: viewportHeight)))
        let f4 = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 450, width: width, height: viewportHeight)))

        XCTAssertEqual(stitcher.append(f1), .initialized(width: width, height: viewportHeight))
        if case .appended(_, let h2) = stitcher.append(f2) {
            XCTAssertEqual(h2, 470, accuracy: 2)
        } else {
            XCTFail("f2 이어붙이기 실패")
        }
        if case .appended(_, let h3) = stitcher.append(f3) {
            XCTAssertEqual(h3, 540)
        } else {
            XCTFail("f3 이어붙이기 실패")
        }
        XCTAssertEqual(stitcher.append(f4), .reachedHeightLimit)
        XCTAssertTrue(stitcher.isAtHeightLimit)

        let preview = try XCTUnwrap(stitcher.renderPreviewImage(maxWidth: 156, maxHeight: 340))
        XCTAssertLessThanOrEqual(preview.width, 156)
        XCTAssertLessThanOrEqual(preview.height, 340)
    }

    /// 브라우저가 화면 아래에 겹쳐 그리는 링크 주소 말풍선이 이음새마다 찍히면 안 된다.
    func testBottomOverlayIsNotStampedAtEverySeam() throws {
        let width = 320
        let viewportHeight = 400
        let page = try makeDistinctivePage(width: width, height: 1400)
        let offsets = Array(stride(from: 0, through: 900, by: 60))

        let stitcher = ScrollCaptureStitcher()
        for y in offsets {
            let frame = try makeFrame(from: page, scrollY: y, viewportHeight: viewportHeight) { ctx in
                // 왼쪽 아래 120×30 말풍선(CGContext 좌하단 원점)
                ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 30))
            }
            stitcher.append(frame)
        }

        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        XCTAssertEqual(stitched.height, 900 + viewportHeight, accuracy: 1)
        // 마지막 화면 맨 아래(실제로 말풍선이 떠 있던 자리)를 뺀 모든 줄이 원본과 같아야 한다.
        let bad = try mismatchedRows(stitched, page, x: 60, rows: 0..<(stitched.height - 30))
        XCTAssertEqual(bad, [], "말풍선이 중간에 찍힌 줄")
    }

    /// 위로 되돌아갔다 다시 내려와도 같은 내용이 두 번 붙지 않는다.
    func testScrollingBackUpDoesNotDuplicateContent() throws {
        let width = 320
        let viewportHeight = 400
        let page = try makeDistinctivePage(width: width, height: 1400)
        let offsets = [0, 150, 300, 220, 120, 200, 340, 480, 600]

        let stitcher = ScrollCaptureStitcher()
        for y in offsets {
            stitcher.append(try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: y, width: width, height: viewportHeight))))
        }

        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        XCTAssertEqual(stitched.height, 600 + viewportHeight)
        let bad = try mismatchedRows(stitched, page, x: 160, rows: 0..<stitched.height)
        XCTAssertEqual(bad, [])
    }

    /// 스크롤하는 동안만 보이는 오버레이 스크롤바 손잡이가 결과에 남지 않는다.
    func testRemovesOverlayScrollbarThumb() throws {
        // 멈춘 뒤 손잡이가 사라진 같은 화면이 한 번 더 들어오는 경우
        let rows = try thumbRowsAfterScrolling(finalThumbAlphas: [0])
        XCTAssertEqual(rows, [], "스크롤바 손잡이가 남은 줄")
    }

    /// 손잡이가 서서히 사라지는 도중(같은 자리 프레임)에 완료해도 남지 않는다.
    func testRemovesFadingScrollbarThumbWhenFinishingEarly() throws {
        let rows = try thumbRowsAfterScrolling(finalThumbAlphas: [0.6, 0.3])
        XCTAssertEqual(rows, [], "흐려지던 스크롤바 손잡이가 남은 줄")
    }

    private func thumbRowsAfterScrolling(finalThumbAlphas: [CGFloat]) throws -> [Int] {
        let width = 320
        let viewportHeight = 400
        let page = try makeTextLikePage(width: width, height: 1600)
        let stitcher = ScrollCaptureStitcher(overlayEdgeWidth: 24)

        func frame(_ y: Int, thumbAlpha: CGFloat) throws -> CGImage {
            try makeFrame(from: page, scrollY: y, viewportHeight: viewportHeight) { ctx in
                guard thumbAlpha > 0 else { return }
                let thumbTop = 10 + y * (viewportHeight - 120) / 1200
                ctx.setFillColor(CGColor(srgbRed: 0.45, green: 0.45, blue: 0.45, alpha: thumbAlpha))
                ctx.fill(CGRect(x: width - 16, y: viewportHeight - thumbTop - 100, width: 10, height: 100))
            }
        }

        let offsets = Array(stride(from: 0, through: 1100, by: 100))
        for (index, y) in offsets.enumerated() {
            stitcher.append(try frame(y, thumbAlpha: index > 0 ? 1 : 0))   // 스크롤 전엔 숨어 있다
        }
        for alpha in finalThumbAlphas {
            stitcher.append(try frame(1100, thumbAlpha: alpha))
        }

        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        XCTAssertEqual(stitched.height, 1100 + viewportHeight)
        var thumbRows: [Int] = []
        for y in 0..<stitched.height {
            let c = try pixelColor(stitched, x: width - 11, y: y)
            if c.r < 235 { thumbRows.append(y) }
        }
        return thumbRows
    }

    /// 겹침이 아주 좁은데 그 안이 페이지 다른 곳과 똑같은 블록뿐이면 엉뚱한 위치에 붙이지 않는다.
    func testDoesNotLatchOntoRepeatedBlockWithTinyOverlap() throws {
        let width = 320
        let viewportHeight = 400
        let block = 330..<400
        let copyTo = 1500
        let page = try makeDistinctivePage(width: width, height: 2000) { pixels in
            let rowBytes = width * 4
            for (i, y) in block.enumerated() {
                let src = y * rowBytes
                let dst = (copyTo + i) * rowBytes
                pixels.replaceSubrange(dst..<(dst + rowBytes), with: pixels[src..<(src + rowBytes)])
            }
        }
        let stitcher = ScrollCaptureStitcher()
        XCTAssertEqual(stitcher.append(try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 0, width: width, height: viewportHeight)))),
                       .initialized(width: width, height: viewportHeight))
        // 이 프레임 맨 위 70줄 = 첫 화면 330~400줄과 똑같은 블록(겹침 70줄 = 17.5%)
        let jumped = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: copyTo, width: width, height: viewportHeight)))
        XCTAssertEqual(stitcher.append(jumped), .noMatch)
        XCTAssertEqual(stitcher.totalHeight, viewportHeight)
    }

    /// 좌우 65%가 순백색 여백인 넓은 문서 페이지에서도 여백을 고정 헤더/푸터로 오인하지 않고 정확히 이어 붙인다.
    func testStitchesWideWhiteMarginDocumentWithoutDroppingText() throws {
        let width = 800
        let viewportHeight = 420
        let totalHeight = 1260
        let centerColumn = try makeTextLikePage(width: 280, height: totalHeight)
        let ctx = try XCTUnwrap(CGContext(data: nil,
                                          width: width,
                                          height: totalHeight,
                                          bitsPerComponent: 8,
                                          bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalHeight))
        ctx.draw(centerColumn, in: CGRect(x: (width - 280) / 2, y: 0, width: 280, height: totalHeight))
        let page = try XCTUnwrap(ctx.makeImage())

        let stitcher = ScrollCaptureStitcher()
        let offsets = [0, 140, 280, 420, 560, 700, 840]
        for (idx, y) in offsets.enumerated() {
            let frame = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: y, width: width, height: viewportHeight)))
            let result = stitcher.append(frame)
            if idx == 0 {
                XCTAssertEqual(result, .initialized(width: width, height: viewportHeight))
            } else {
                guard case .appended(let delta, _) = result else {
                    XCTFail("넓은 흰 여백 문서 프레임 \(idx) 이어붙이기 실패: \(result)")
                    return
                }
                XCTAssertEqual(delta, 140, accuracy: 1)
            }
        }
        XCTAssertEqual(stitcher.detectedHeaderHeight, 0, "단순 흰 여백을 고정 헤더로 오인하면 안 된다")
        XCTAssertEqual(stitcher.detectedFooterHeight, 0, "단순 흰 여백을 고정 푸터로 오인하면 안 된다")
        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        XCTAssertEqual(stitched.height, totalHeight, accuracy: 2)
        let bad = try mismatchedRows(stitched, page, x: width / 2, rows: 0..<stitched.height)
        XCTAssertEqual(bad, [])
    }

    /// 본문 위에 고정 플로팅 위젯·사이드바가 떠 있어도 2D 정적 마스크 매칭으로 정확히 이어 붙인다.
    func testStitchesPageWithFloatingStaticWidgetOverlay() throws {
        let width = 480
        let viewportHeight = 420
        let totalHeight = 1120
        let page = try makeTextLikePage(width: width, height: totalHeight)

        let stitcher = ScrollCaptureStitcher()
        let offsets = [0, 140, 280, 420, 560, 700]
        for (idx, y) in offsets.enumerated() {
            let frame = try makeFrame(from: page, scrollY: y, viewportHeight: viewportHeight) { ctx in
                // 우측 중앙 고정 플로팅 카드(CGContext 좌하단 원점)
                ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.18, blue: 0.22, alpha: 1))
                ctx.fill(CGRect(x: width - 170, y: 120, width: 140, height: 180))
                ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.94, blue: 0.96, alpha: 1))
                ctx.fill(CGRect(x: width - 154, y: 240, width: 108, height: 24))
            }
            let result = stitcher.append(frame)
            if idx == 0 {
                XCTAssertEqual(result, .initialized(width: width, height: viewportHeight))
            } else {
                guard case .appended(let delta, _) = result else {
                    XCTFail("플로팅 위젯 포함 프레임 \(idx) 매칭 실패: \(result)")
                    return
                }
                XCTAssertEqual(delta, 140, accuracy: 1)
            }
        }
        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        XCTAssertEqual(stitched.height, totalHeight, accuracy: 2)
        // 플로팅 위젯이 없는 왼쪽 본문 열은 전 구간 원본과 일치해야 한다.
        let bad = try mismatchedRows(stitched, page, x: 100, rows: 0..<stitched.height)
        XCTAssertEqual(bad, [])
    }

    /// 스크롤 도중 새로 나타나는 지연 Sticky Header(예: GitHub README 바)가 본문 중간에 이중으로 찍히면 안 된다.
    func testDoesNotDuplicateDelayedStickyHeaderAppearingMidScroll() throws {
        let width = 360
        let viewportHeight = 400
        let totalHeight = 1520
        let delayedHeaderHeight = 64
        let page = try makeDistinctivePage(width: width, height: totalHeight)

        let stitcher = ScrollCaptureStitcher()
        // 초반(0, 120)은 헤더 없음 → 240 이후부터 상단에 지연 Sticky Header 출현 + 큰 점프(280px) 포함
        let offsets = [0, 120, 240, 380, 660, 800, 940, 1120]
        for (idx, y) in offsets.enumerated() {
            let showDelayedHeader = y >= 240
            let frame = try makeFrame(from: page, scrollY: y, viewportHeight: viewportHeight) { ctx in
                guard showDelayedHeader else { return }
                // CGContext 좌하단 원점 → 상단 64px에 짙은 보라색 지연 Sticky Header
                ctx.setFillColor(CGColor(srgbRed: 0.42, green: 0.10, blue: 0.58, alpha: 1))
                ctx.fill(CGRect(x: 0, y: viewportHeight - delayedHeaderHeight, width: width, height: delayedHeaderHeight))
                ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.98, alpha: 1))
                ctx.fill(CGRect(x: 20, y: viewportHeight - delayedHeaderHeight + 22, width: 140, height: 18))
            }
            let result = stitcher.append(frame)
            if idx == 0 {
                XCTAssertEqual(result, .initialized(width: width, height: viewportHeight))
            } else {
                guard case .appended(let delta, _) = result else {
                    XCTFail("지연 Sticky Header 프레임 \(idx) (y=\(y)) 매칭 실패: \(result)")
                    return
                }
                XCTAssertEqual(delta, y - offsets[idx - 1], accuracy: 1)
            }
        }

        XCTAssertEqual(stitcher.detectedHeaderHeight, 0, "초반에 헤더가 없었으므로 초기 헤더 높이는 0이어야 한다")
        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        XCTAssertEqual(stitched.height, totalHeight, accuracy: 2)
        // 전 구간에서 보라색 지연 Sticky Header가 본문에 섞이지 않고 원본 페이지와 일치해야 한다.
        let bad = try mismatchedRows(stitched, page, x: 180, rows: 0..<stitched.height)
        XCTAssertEqual(bad, [], "지연 Sticky Header가 본문에 이중으로 찍힌 줄")
    }

    /// 85% 레이아웃이 동일한 반복 카드 리스트에서도 1칸 어긋난 오매칭으로 이중 캡처되지 않는다.
    func testDoesNotDuplicateContentOnRepeatingCardList() throws {
        let width = 420
        let cardHeight = 160
        let cardCount = 12
        let totalHeight = cardHeight * cardCount
        let viewportHeight = 460
        let page = try makeRepeatingCardPage(width: width, cardHeight: cardHeight, cardCount: cardCount)

        let stitcher = ScrollCaptureStitcher()
        // 카드 높이(160px)와 비슷한 보폭을 섞어도 정확한 카드 위치에 맞춰 이어 붙어야 한다.
        let offsets = [0, 120, 275, 435, 595, 760, 920, 1080, 1240, 1460]
        for (idx, y) in offsets.enumerated() {
            let frame = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: y, width: width, height: viewportHeight)))
            let result = stitcher.append(frame)
            if idx == 0 {
                XCTAssertEqual(result, .initialized(width: width, height: viewportHeight))
            } else {
                guard case .appended(let delta, _) = result else {
                    XCTFail("반복 카드 프레임 \(idx) (y=\(y)) 매칭 실패: \(result)")
                    return
                }
                XCTAssertEqual(delta, y - offsets[idx - 1], accuracy: 1, "반복 카드 오매칭(이중 캡처 위험)")
            }
        }

        let stitched = try XCTUnwrap(stitcher.renderFinalImage())
        XCTAssertEqual(stitched.height, totalHeight, accuracy: 2)
        let bad = try mismatchedRows(stitched, page, x: 140, rows: 0..<stitched.height)
        XCTAssertEqual(bad, [], "반복 카드 리스트에서 이중 캡처 또는 누락된 줄")
    }

    // MARK: - 테스트 페이지 생성 도우미

    /// 외곽선·아바타·하단 버튼 바(약 85%)가 모두 동일하고 카드 제목 영역(약 15%)만 다른 반복 카드 페이지.
    private func makeRepeatingCardPage(width: Int, cardHeight: Int, cardCount: Int) throws -> CGImage {
        let totalHeight = cardHeight * cardCount
        var pixels = [UInt8](repeating: 245, count: width * totalHeight * 4)
        for i in 0..<(width * totalHeight) { pixels[i * 4 + 3] = 255 }

        func fillRect(x: Int, y: Int, w: Int, h: Int, r: UInt8, g: UInt8, b: UInt8) {
            for yy in max(0, y)..<min(totalHeight, y + h) {
                for xx in max(0, x)..<min(width, x + w) {
                    let o = (yy * width + xx) * 4
                    pixels[o] = r; pixels[o + 1] = g; pixels[o + 2] = b; pixels[o + 3] = 255
                }
            }
        }

        for card in 0..<cardCount {
            let top = card * cardHeight
            // 동일한 흰 카드 박스 + 회색 테두리
            fillRect(x: 24, y: top + 10, w: width - 48, h: cardHeight - 20, r: 255, g: 255, b: 255)
            fillRect(x: 24, y: top + 10, w: width - 48, h: 2, r: 210, g: 214, b: 220)
            fillRect(x: 24, y: top + cardHeight - 12, w: width - 48, h: 2, r: 210, g: 214, b: 220)
            // 동일한 아바타 + 하단 메타/버튼 바 (카드의 대부분을 차지)
            fillRect(x: 42, y: top + 24, w: 36, h: 36, r: 190, g: 200, b: 215)
            fillRect(x: 42, y: top + 76, w: width - 104, h: 12, r: 226, g: 230, b: 236)
            fillRect(x: 42, y: top + 98, w: width - 134, h: 12, r: 226, g: 230, b: 236)
            fillRect(x: 42, y: top + 122, w: 72, h: 16, r: 215, g: 222, b: 232)
            fillRect(x: 126, y: top + 122, w: 72, h: 16, r: 215, g: 222, b: 232)
            // 카드마다 고유한 제목 바 (카드 높이의 ~12%만 차지)
            let titleWidth = 60 + ((card * 47 + 23) % 180)
            let titleX = 92 + ((card * 29) % 70)
            let shade = UInt8(35 + (card * 13) % 90)
            fillRect(x: titleX, y: top + 30, w: min(titleWidth, width - titleX - 42), h: 16, r: shade, g: shade, b: shade)
        }
        return try makeImage(width: width, height: totalHeight, pixels: pixels)
    }

    /// 행마다 고유한 색상·가로 패턴이 들어간 가상 웹페이지 이미지를 생성한다.
    private func makeDistinctivePage(width: Int, height: Int,
                                     modify: ((inout [UInt8]) -> Void)? = nil) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let band = y / 24
            let localY = y % 24
            // 행마다 비주기적인 색상/패턴을 만들어 어느 지점에서도 오프셋이 유일하게 결정되도록 한다.
            let baseR = UInt8((band * 53 + localY * 3 + 40) % 215 + 20)
            let baseG = UInt8((band * 97 + (band * band) % 89 + 30) % 215 + 20)
            let baseB = UInt8((band * 131 + localY * 5 + 50) % 215 + 20)
            let barStart = 20 + (band * 37) % max(1, width - 120)
            let barWidth = 40 + (band * 19) % 60
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let inBlock = localY >= 4 && localY <= 18 && x >= barStart && x < barStart + barWidth
                pixels[offset + 0] = inBlock ? 255 &- baseR : baseR
                pixels[offset + 1] = inBlock ? 255 &- baseG : baseG
                pixels[offset + 2] = inBlock ? 255 &- baseB : baseB
                pixels[offset + 3] = 255
            }
        }
        modify?(&pixels)
        return try makeImage(width: width, height: height, pixels: pixels)
    }

    /// 흰 바탕에 글자 줄처럼 짙은 가로 조각이 흩어진 페이지. 오른쪽 40px 은 비워 둔다(스크롤바 자리).
    private func makeTextLikePage(width: Int, height: Int) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var seed: UInt64 = 7
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        var y = 12
        while y < height - 20 {
            let lineHeight = 8 + next(6)
            var x = 16 + next(20)
            while x < width - 60 {
                let w = 6 + next(22)
                let shade = UInt8(30 + next(90))
                for yy in y..<min(height, y + lineHeight) {
                    for xx in x..<min(width - 40, x + w) {
                        let o = (yy * width + xx) * 4
                        pixels[o] = shade; pixels[o + 1] = shade; pixels[o + 2] = shade
                    }
                }
                x += w + 4 + next(10)
            }
            y += lineHeight + 6 + next(14)
        }
        return try makeImage(width: width, height: height, pixels: pixels)
    }

    private func makeImage(width: Int, height: Int, pixels: [UInt8]) throws -> CGImage {
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        return try XCTUnwrap(CGImage(width: width,
                                     height: height,
                                     bitsPerComponent: 8,
                                     bitsPerPixel: 32,
                                     bytesPerRow: width * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                     provider: provider,
                                     decode: nil,
                                     shouldInterpolate: false,
                                     intent: .defaultIntent))
    }

    private func makeStickyFrame(width: Int,
                                 viewportHeight: Int,
                                 headerHeight: Int,
                                 footerHeight: Int,
                                 body: CGImage,
                                 scrollY: Int,
                                 bodyViewportHeight: Int) throws -> CGImage {
        let bodyCrop = try XCTUnwrap(body.cropping(to: CGRect(x: 0, y: scrollY, width: width, height: bodyViewportHeight)))
        let ctx = try XCTUnwrap(CGContext(data: nil,
                                          width: width,
                                          height: viewportHeight,
                                          bitsPerComponent: 8,
                                          bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // CGContext는 좌하단 원점: 맨 아래 푸터, 중간 본문, 맨 위 헤더
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.65, blue: 0.25, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: footerHeight))

        ctx.draw(bodyCrop, in: CGRect(x: 0, y: footerHeight, width: width, height: bodyViewportHeight))

        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.15, blue: 0.65, alpha: 1))
        ctx.fill(CGRect(x: 0, y: viewportHeight - headerHeight, width: width, height: headerHeight))

        return try XCTUnwrap(ctx.makeImage())
    }

    private func makeFrameWithScrollbar(from page: CGImage,
                                        scrollY: Int,
                                        viewportHeight: Int,
                                        thumbY: Int) throws -> CGImage {
        let width = page.width
        let cropped = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: scrollY, width: width, height: viewportHeight)))
        let ctx = try XCTUnwrap(CGContext(data: nil,
                                          width: width,
                                          height: viewportHeight,
                                          bitsPerComponent: 8,
                                          bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: viewportHeight))
        // 오른쪽 끝 8px 스크롤바 thumb
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: width - 9, y: viewportHeight - thumbY - 80, width: 7, height: 80))
        return try XCTUnwrap(ctx.makeImage())
    }

    /// 페이지를 잘라 프레임을 만들고, 그 위에 오버레이를 그린다(CGContext 좌하단 원점).
    private func makeFrame(from page: CGImage, scrollY: Int, viewportHeight: Int,
                           overlay: (CGContext) -> Void) throws -> CGImage {
        let width = page.width
        let cropped = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: scrollY, width: width, height: viewportHeight)))
        let ctx = try XCTUnwrap(CGContext(data: nil,
                                          width: width,
                                          height: viewportHeight,
                                          bitsPerComponent: 8,
                                          bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: viewportHeight))
        overlay(ctx)
        return try XCTUnwrap(ctx.makeImage())
    }

    /// 결과와 원본 페이지에서 x 열의 색이 다른 줄 목록(연속 구간은 첫 줄만).
    private func mismatchedRows(_ stitched: CGImage, _ page: CGImage, x: Int, rows: Range<Int>) throws -> [Int] {
        var bad: [Int] = []
        var previousBad = false
        for y in rows {
            let a = try pixelColor(stitched, x: x, y: y)
            let b = try pixelColor(page, x: x, y: y)
            let isBad = abs(a.r - b.r) > 3 || abs(a.g - b.g) > 3 || abs(a.b - b.b) > 3
            if isBad && !previousBad { bad.append(y) }
            previousBad = isBad
        }
        return bad
    }

    private func pixelColor(_ image: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
        let sample = try XCTUnwrap(PixelSampling.sample(image, centerX: x, centerY: y, radius: 0))
        return (Int(sample.centerColor.r), Int(sample.centerColor.g), Int(sample.centerColor.b))
    }
}
