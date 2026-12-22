#if DEBUG
import AppKit

/// 개발용: `-DebugStageTo /dir` 로 실행하면 가짜 배경 창 위에 HUD·오버레이·비행 연출을 차례로 띄우고
/// **우리 앱 창만** 합성해 PNG로 저장한 뒤 종료한다. 유리 재질과 모션은 뷰 렌더만으로는 볼 수 없어서 필요하다.
@MainActor
enum DebugStage {
    private static let size = CGSize(width: 1100, height: 720)

    static func run(to directory: String) async {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        guard let screen = NSScreen.main else { return }
        let frame = CGRect(x: screen.visibleFrame.maxX - size.width, y: screen.visibleFrame.minY,
                           width: size.width, height: size.height)
        let backdrop = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        backdrop.isReleasedWhenClosed = false
        let art = StageArt(frame: CGRect(origin: .zero, size: size))
        backdrop.contentView = art
        backdrop.level = .floating
        backdrop.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(300))

        // 1. 선택 HUD (밝은 배경 / 어두운 배경에 걸치게)
        let anchor = CGRect(x: frame.minX + 200, y: frame.minY + 330, width: 700, height: 300)
        var context = CaptureChoiceHUD.Context.area(anchor, scale: 2)
        context.appName = "Safari"
        context.appIcon = NSWorkspace.shared.icon(forFile: "/Applications/Safari.app")
        context.zone = loc("Entire window", "창 전체")
        let choice = CaptureChoiceHUD(anchor: anchor, context: context, onImage: {}, onVideo: {}, onCancel: {})
        choice.show()
        allowCapture()
        await burst("choice", in: frame, screen: screen, to: dir, count: 3, every: 90)
        try? await Task.sleep(for: .milliseconds(500))
        await shot("choice-rest", in: frame, screen: screen, to: dir)
        choice.dismiss()

        // 2. 녹화 HUD
        let recording = RecordingHUD(initialRedPenEnabled: true, onToggleRedPen: {}, onUndoAnnotation: {},
                                     onClearAnnotations: {}, onPauseToggle: {}, onStop: {})
        recording.show()
        recording.setHasAnnotations(true)
        for window in NSApp.windows where window.className.contains("RecordingPanel") {
            window.setFrameOrigin(CGPoint(x: frame.midX - window.frame.width / 2, y: frame.minY + 60))
        }
        allowCapture()
        try? await Task.sleep(for: .milliseconds(700))
        await shot("recording", in: frame, screen: screen, to: dir)
        recording.dismiss()

        // 3. 캡처 비행 → 썸네일 HUD, 연속 캡처, 호버
        if let cg = art.snapshot() {
            for index in 0..<2 {
                let source = CGRect(x: frame.minX + 80 + CGFloat(index) * 60, y: frame.minY + 260, width: 620, height: 400)
                let hud = ThumbnailHUD.show(HUDThumbnail.make(from: cg), flight: HUDThumbnail.downscaled(cg, maxPixel: 1400),
                                            pixelSize: CGSize(width: cg.width, height: cg.height), sourceRect: source)
                if index == 0 {
                    await burst("flight", in: frame, screen: screen, to: dir, count: 7, every: 45)
                }
                try? await Task.sleep(for: .milliseconds(500))
                hud.markCopied()
                hud.attach(URL(fileURLWithPath: "/dev/null"))
                if index == 1 {
                    try? await Task.sleep(for: .milliseconds(300))
                    hud.debugSetHovering(true)
                    try? await Task.sleep(for: .milliseconds(400))
                    await shot("stack-hover", in: frame, screen: screen, to: dir)
                }
            }
            // 아래(첫 번째) HUD가 시간이 지나 사라지면 위의 것이 내려와야 한다.
            try? await Task.sleep(for: .milliseconds(4200))
            await shot("stack-reflow", in: frame, screen: screen, to: dir)
            print("live HUDs after first dismissed: \(ThumbnailHUD.debugLiveCount)")

            PinnedImage.pin(cg, scale: 4, near: CGPoint(x: frame.midX, y: frame.midY))
            try? await Task.sleep(for: .milliseconds(600))
            await shot("pin", in: frame, screen: screen, to: dir)
            PinnedImage.closeAll()
        }
        backdrop.close()

        // 4. 오버레이: 하이라이트 모핑 / 선택 / 색상 복사 표시
        if let cg = art.snapshot() {
            let window = OverlayWindow(screen: screen, frozenImage: cg)
            window.captureView.frozenImage = cg
            window.captureView.scale = screen.backingScaleFactor
            window.ignoresMouseEvents = true      // 촬영 중 실제 커서가 움직여도 장면이 흐트러지지 않게
            window.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(150))
            await window.captureView.debugScenario { name in
                await shot("overlay-" + name, in: screen.frame, screen: screen, to: dir)
            }
            window.tearDown()
        }
        if let cg = art.snapshot() { await checkDelivery(cg, on: screen) }
        print("stage done")
    }

    private static func libraryURLs() async -> [URL] {
        await withCheckedContinuation { continuation in
            CaptureLibrary.shared.loadItems { continuation.resume(returning: ((try? $0.get()) ?? []).map(\.url)) }
        }
    }

    /// 실제 전달 경로(HUD → 복사 → 저장)와 파일 동작을 임시 라이브러리·전용 클립보드로 끝까지 돌려 본다.
    private static func checkDelivery(_ image: CGImage, on screen: NSScreen) async {
        guard UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["libraryDirectoryPath"] != nil else {
            print("delivery skipped: -libraryDirectoryPath 필요"); return
        }
        let board = NSPasteboard(name: NSPasteboard.Name("omos-debug-stage"))
        CaptureOutput.pasteboard = board
        board.clearContents()
        var saved: URL?
        let before = Set(await libraryURLs())
        CaptureOutput.deliver(cgImage: image, scale: 2, sourceRect: CGRect(x: screen.frame.midX, y: screen.frame.midY, width: 400, height: 260))
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(50))
            saved = await libraryURLs().first { !before.contains($0) }
            if saved != nil, board.data(forType: .png) != nil { break }
        }
        let copied = board.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) }
        print("delivery: hud=\(ThumbnailHUD.debugLiveCount) copied=\(copied?.pixelsWide ?? 0)x\(copied?.pixelsHigh ?? 0) source=\(image.width)x\(image.height) saved=\(saved != nil)")
        guard let saved else { return }
        board.clearContents()
        let again = LibraryWindowController.shared.copyImageFile(at: saved)
        LibraryWindowController.shared.pinImageFile(at: saved)
        print("file actions: copyAgain=\(again && board.data(forType: .png) != nil) shareable=\(LibraryWindowController.shared.shareableFileURL(for: saved) != nil) pins=\(PinnedImage.count)")
        PinnedImage.closeAll()
        print("pins after closeAll=\(PinnedImage.count)")
        try? await Task.sleep(for: .milliseconds(5200))
        print("HUDs after idle=\(ThumbnailHUD.debugLiveCount)")
        board.releaseGlobally()
    }

    /// 평소 캡처에서 빠지는 HUD도 검토하는 동안만 찍히게 한다.
    private static func allowCapture() {
        NSApp.windows.forEach { $0.sharingType = .readOnly }
    }

    private static func burst(_ name: String, in rect: CGRect, screen: NSScreen, to dir: URL, count: Int, every ms: Int) async {
        for index in 0..<count {
            await shot("\(name)-\(index)", in: rect, screen: screen, to: dir)
            try? await Task.sleep(for: .milliseconds(ms))
        }
    }

    private typealias CreateImage = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?

    /// 자기 프로세스의 창만 합성한다 — 다른 앱 화면은 담지 않으므로 화면 녹화 권한이 필요 없다.
    private static let createImage: CreateImage? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray")
        .map { unsafeBitCast($0, to: CreateImage.self) }

    static func ownWindowImage(_ window: NSWindow) -> CGImage? {
        var ids = [UnsafeRawPointer(bitPattern: UInt(window.windowNumber))]
        guard let array = CFArrayCreate(nil, &ids, 1, nil) else { return nil }
        return createImage?(.null, array, 1 /* boundsIgnoreFraming */)?.takeRetainedValue()
    }

    private static func shot(_ name: String, in rect: CGRect, screen: NSScreen, to dir: URL) async {
        guard let createImage else { print("CGWindowList unavailable"); return }
        // 앞→뒤 순서의 우리 창들.
        var ids = (NSWindow.windowNumbers(options: []) ?? []).map { UnsafeRawPointer(bitPattern: $0.uintValue) }
        guard let array = CFArrayCreate(nil, &ids, ids.count, nil) else { return }
        let cgRect = CGRect(x: rect.minX, y: ScreenGeometry.primaryHeight - rect.maxY, width: rect.width, height: rect.height)
        guard let image = createImage(cgRect, array, 0)?.takeRetainedValue() else { print("no image for \(name)"); return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
            .write(to: dir.appendingPathComponent(name + ".png"))
    }
}

/// 유리와 글자가 어떤 배경에서도 읽히는지 보려고 밝고 어두운 면·글줄을 섞은 그림.
private final class StageArt: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSGradient(colors: [.white, NSColor(srgbRed: 0.75, green: 0.86, blue: 1, alpha: 1)])?.draw(in: bounds, angle: 90)
        NSColor(srgbRed: 0.09, green: 0.1, blue: 0.16, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: bounds.width / 2, height: bounds.height).fill()
        NSColor.systemOrange.setFill()
        NSBezierPath(ovalIn: CGRect(x: bounds.midX - 90, y: 120, width: 180, height: 180)).fill()
        for row in 0..<22 {
            let y = CGFloat(row) * 32 + 14
            ("The quick brown fox jumps over 다람쥐 헌 쳇바퀴에 타고파" as NSString).draw(at: CGPoint(x: 24, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.white.withAlphaComponent(0.85)])
            ("The quick brown fox jumps over 다람쥐 헌 쳇바퀴에 타고파" as NSString).draw(at: CGPoint(x: bounds.midX + 24, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black.withAlphaComponent(0.8)])
        }
    }

    func snapshot() -> CGImage? {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        return rep.cgImage
    }
}
#endif
