import AppKit

/// 캡처 결과를 클립보드에 복사하고(핵심 기능), 저장 폴더에 보관 + HUD 표시.
@MainActor
enum CaptureOutput {
    private static let encodeQueue = DispatchQueue(label: "com.goldenrabbit.ohmyopensnap.capture-encode",
                                                   qos: .userInitiated)

    /// `sourceRect`는 잡힌 자리(AppKit 화면 좌표). 있으면 그림이 그 자리에서 썸네일 HUD로 날아간다.
    static func deliver(cgImage: CGImage, scale: CGFloat, sourceRect: CGRect? = nil) {
        let playSound = Settings.shared.playSound
        let capturedAt = Date()

        // PNG 인코딩과 HUD 썸네일 축소는 메인 밖에서 — 큰 Retina 캡처의 멈춤과 메모리 피크를 줄인다.
        let openLibrary = Settings.shared.openLibraryAfterCapture
        let flies = sourceRect != nil && !Motion.isReduced
        let hud = HUDHandle()
        encodeQueue.async {
            // 큰 캡처는 PNG 변환에 시간이 걸린다 → 그림은 먼저 띄우고, "복사됨"은 실제로 복사된 뒤에 알린다.
            let thumbnail = HUDThumbnail.make(from: cgImage)
            let flight = flies ? HUDThumbnail.downscaled(cgImage, maxPixel: 1400) : nil
            let pixelSize = CGSize(width: cgImage.width, height: cgImage.height)
            DispatchQueue.main.async {
                hud.value = ThumbnailHUD.show(thumbnail, flight: flight, pixelSize: pixelSize, sourceRect: sourceRect)
            }
            let pngData = pngDataPreservingAlpha(from: cgImage, scale: scale)
            DispatchQueue.main.async {
                guard let pngData else {
                    hud.value?.dismiss()
                    OperationErrorPresenter.show(CocoaError(.fileWriteUnknown), action: loc("Could not encode the capture", "캡처 이미지를 변환하지 못했습니다"))
                    return
                }
                copyToClipboard(pngData: pngData)
                if playSound { NSSound(named: NSSound.Name("Pop"))?.play() }
                hud.value?.markCopied()
                CaptureLibrary.shared.save(pngData: pngData, date: capturedAt) { url, error in
                    let showSaved = {
                        hud.value?.attach(url)
                        if openLibrary { LibraryWindowController.shared.showWindow(selecting: url) }
                    }
                    // 저장 실패 뒤 [다시 시도]로 저장되면 정상 저장과 같이 새 캡처를 보여준다.
                    if let error { SaveRecoveryController.shared.show(error, onSaved: showSaved) } else { showSaved() }
                }
            }
        }
    }

    /// 앞선 인코딩의 메인 큐 전달(저장 예약 포함)까지 기다린다.
    static func flush() async {
        await withCheckedContinuation { continuation in
            encodeQueue.async {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    #if DEBUG
    /// 개발용 점검이 사용자의 클립보드를 덮어쓰지 않도록 바꿔 끼울 수 있다.
    static var pasteboard = NSPasteboard.general
    #else
    private static let pasteboard = NSPasteboard.general
    #endif

    static func copyToClipboard(pngData: Data?) {
        pasteboard.clearContents()

        if let pngData {
            // 클립보드도 저장 파일과 같은 무손실 PNG를 그대로 사용한다.
            // TIFF 폴백은 일부 붙여넣기 대상 앱에서 우선 선택되며, Retina 논리 크기(point)를
            // 거치는 과정에서 축소/리샘플된 것처럼 보일 수 있어 제외한다.
            pasteboard.setData(pngData, forType: .png)
            pasteboard.setData(pngData, forType: NSPasteboard.PasteboardType("com.apple.pboard.type.PNGf"))
        }
    }

    nonisolated private static func pngDataPreservingAlpha(from cgImage: CGImage, scale: CGFloat) -> Data? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil,
                                      width: cgImage.width,
                                      height: cgImage.height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return PNGEncoding.data(from: cgImage, scale: scale) }

        let rect = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        context.clear(rect)
        context.draw(cgImage, in: rect)
        guard let normalized = context.makeImage() else { return nil }
        // 논리 크기(DPI)를 기록한다 — 라이브러리 편집 저장도 같은 헬퍼로 배율을 유지한다.
        return PNGEncoding.data(from: normalized, scale: scale)
    }
}

/// 인코딩 큐를 건너 메인에서만 읽고 쓰는 HUD 참조.
private final class HUDHandle: @unchecked Sendable {
    @MainActor var value: ThumbnailHUD?
    nonisolated init() {}
}
