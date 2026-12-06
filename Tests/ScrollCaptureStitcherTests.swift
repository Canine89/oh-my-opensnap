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

    // MARK: - 테스트 페이지 생성 도우미

    /// 행마다 고유한 색상·가로 패턴이 들어간 가상 웹페이지 이미지를 생성한다.
    private func makeDistinctivePage(width: Int, height: Int) throws -> CGImage {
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

    private func pixelColor(_ image: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
        let sample = try XCTUnwrap(PixelSampling.sample(image, centerX: x, centerY: y, radius: 0))
        return (Int(sample.centerColor.r), Int(sample.centerColor.g), Int(sample.centerColor.b))
    }
}
