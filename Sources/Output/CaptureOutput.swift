import AppKit

/// 캡처 결과를 클립보드에 복사하고(핵심 기능), 저장 폴더에 보관 + HUD 표시.
@MainActor
enum CaptureOutput {
    private static let encodeQueue = DispatchQueue(label: "com.goldenrabbit.ohmyopensnap.capture-encode",
                                                   qos: .userInitiated)

    static func deliver(cgImage: CGImage, scale: CGFloat) {
        let playSound = Settings.shared.playSound
        let capturedAt = Date()

        // PNG 인코딩과 HUD 썸네일 축소는 메인 밖에서 — 큰 Retina 캡처의 멈춤과 메모리 피크를 줄인다.
        let instantRedPen = Settings.shared.instantRedPenMode
        let openLibrary = Settings.shared.openLibraryAfterCapture || instantRedPen
        encodeQueue.async {
            let pngData = pngDataPreservingAlpha(from: cgImage, scale: scale)
            let thumbnail = HUDThumbnail.make(from: cgImage)
            DispatchQueue.main.async {
                guard let pngData else {
                    OperationErrorPresenter.show(CocoaError(.fileWriteUnknown), action: loc("Could not encode the capture", "캡처 이미지를 변환하지 못했습니다"))
                    return
                }
                copyToClipboard(pngData: pngData)
                if playSound { NSSound(named: NSSound.Name("Pop"))?.play() }
                ThumbnailHUD.show(thumbnail)
                CaptureLibrary.shared.save(pngData: pngData, date: capturedAt) { url, error in
                    let showSaved = {
                        if openLibrary {
                            LibraryWindowController.shared.showWindow(selecting: url, activateRedPen: instantRedPen)
                        }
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

    private static func copyToClipboard(pngData: Data?) {
        let pasteboard = NSPasteboard.general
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
