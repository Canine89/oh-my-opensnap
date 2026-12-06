import XCTest
import AppKit

/// 캡처 오버레이 윈도우와 HUD 썸네일의 메모리 해제 회귀 테스트.
final class OverlayMemoryTests: XCTestCase {
    @MainActor
    func testOverlayWindowAndViewDeallocateAfterTeardown() throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("테스트 환경에 디스플레이가 없습니다")
        }

        let snapshot = try makeSolidImage(width: 64, height: 64)
        weak var weakWindow: OverlayWindow?
        weak var weakView: OverlayView?

        autoreleasepool {
            let window = OverlayWindow(screen: screen, frozenImage: snapshot)
            let view = window.captureView
            weakWindow = window
            weakView = view

            view.frozenImage = snapshot
            // 과거 누수 원인처럼 강한 참조가 걸려 있더라도 tearDown()이 모든 클로저·스냅샷 참조를 끊어야 한다.
            view.onFinish = { _ in _ = window.windowNumber }
            view.onWindowCapture = { _ in _ = window.windowNumber }
            view.onCancel = { _ = window.windowNumber }
            view.onAdjustingStarted = { _ = window.windowNumber }
            view.onSelectionActivity = { _ = window.windowNumber }
            view.onSelectionChanged = { _ in _ = window.windowNumber }
            view.onBecomeActiveDisplay = { _ = window.windowNumber }

            window.tearDown()

            XCTAssertNil(view.frozenImage)
            XCTAssertNil(view.onFinish)
            XCTAssertNil(view.onWindowCapture)
            XCTAssertNil(view.onCancel)
            XCTAssertNil(view.onAdjustingStarted)
            XCTAssertNil(view.onSelectionActivity)
            XCTAssertNil(view.onSelectionChanged)
            XCTAssertNil(view.onBecomeActiveDisplay)
            XCTAssertNil(window.contentView)
        }

        XCTAssertNil(weakWindow, "tearDown 이후 OverlayWindow가 메모리에서 즉시 해제되어야 한다")
        XCTAssertNil(weakView, "tearDown 이후 OverlayView가 메모리에서 즉시 해제되어야 한다")
    }

    func testHUDThumbnailDownscalesLargeCaptureAndPreservesSmallCapture() throws {
        let large = try makeSolidImage(width: 3840, height: 2160)
        let scaled = HUDThumbnail.make(from: large, maxPixel: 464)
        let scaledCG = try XCTUnwrap(scaled.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(scaledCG.width, 464)
        XCTAssertEqual(scaledCG.height, 261)

        let small = try makeSolidImage(width: 200, height: 120)
        let kept = HUDThumbnail.make(from: small, maxPixel: 464)
        let keptCG = try XCTUnwrap(kept.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(keptCG.width, 200)
        XCTAssertEqual(keptCG.height, 120)
    }

    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}
