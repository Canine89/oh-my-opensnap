import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VideoToolbox

extension Notification.Name {
    static let scrollCaptureStateDidChange = Notification.Name("com.goldenrabbit.ohmyopensnap.scrollCaptureStateDidChange")
}

/// 선택한 영역을 스크롤하며 연속 캡처·이어붙이기(스티칭)를 제어한다.
/// - 기본은 수동 스크롤(추가 권한 없이 화면 녹화 권한만으로 동작).
/// - 사용자가 [자동 스크롤]을 켜면(손쉬운 사용 권한 허용 시) `CGEvent` 휠 이벤트로
///   부드럽게 내려가며 페이지 끝을 감지해 자동으로 멈춘다.
@MainActor
final class ScrollCaptureController: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = ScrollCaptureController()
    private override init() { super.init() }

    private(set) var isActive = false

    private var stream: SCStream?
    private var hud: ScrollCaptureHUD?
    private var regionOverlay: RecordingRegionOverlay?
    private var scale: CGFloat = 1
    private var captureRect: CGRect = .zero
    private var displayBounds: CGRect = .zero
    private var targetAppPID: pid_t?
    private var sessionID = UUID()

    private var isAutoScrolling = false
    private var autoScrollTimer: Timer?
    private var autoStartWork: DispatchWorkItem?
    private var autoScrollUnchangedCycles = 0
    private var lastAutoScrollHeight = 0
    private var didSendFirstAutoScroll = false
    private var didReceiveScroll = false
    private var noMatchStreak = 0
    private var lastPixelWidth = 0
    private var lastPixelHeight = 0

    private var isFinishing = false

    /// 스트림 콜백과 스티칭은 직렬 백그라운드 큐에서 수행해 메인 스레드 버벅임을 없앤다.
    nonisolated private let stitchQueue = DispatchQueue(label: "com.goldenrabbit.ohmyopensnap.scroll-stitch",
                                                        qos: .userInitiated)
    nonisolated private let autoScrollQueue = DispatchQueue(label: "com.goldenrabbit.ohmyopensnap.scroll-events",
                                                            qos: .userInteractive)
    nonisolated(unsafe) private var stitcher = ScrollCaptureStitcher()
    nonisolated(unsafe) private var activeSessionID = UUID()
    nonisolated(unsafe) private var autoScrollGeneration: Int = 0

    func start(display: SCDisplay,
               displayID: CGDirectDisplayID,
               rect: CGRect,
               scale: CGFloat,
               excluding: [SCWindow],
               targetAppPID: pid_t? = nil) async throws {
        guard !isActive, !VideoRecordingController.shared.isRecording else { return }

        let integral = rect.integral
        guard integral.width >= 16, integral.height >= 32 else { return }

        let pixelW = max(16, Int((integral.width * scale).rounded()))
        let pixelH = max(32, Int((integral.height * scale).rounded()))

        let config = SCStreamConfiguration()
        config.sourceRect = integral
        config.width = pixelW
        config.height = pixelH
        // 프레임 사이 이동량이 작을수록 겹침이 넉넉해 빠른 스크롤에도 위치를 놓치지 않는다.
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = false

        let filter = SCContentFilter(display: display, excludingWindows: excluding)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)

        let nextSession = UUID()
        self.sessionID = nextSession
        self.scale = scale
        self.captureRect = integral
        self.displayBounds = CGDisplayBounds(displayID)
        self.targetAppPID = targetAppPID
        self.lastPixelWidth = pixelW
        self.lastPixelHeight = pixelH
        self.noMatchStreak = 0
        self.isFinishing = false
        self.isAutoScrolling = false
        self.didSendFirstAutoScroll = false
        self.didReceiveScroll = false

        // 브라우저 오버레이 스크롤바 폭(약 16pt)만큼 오른쪽 가장자리를 오버레이 검사 구간으로 쓴다.
        let overlayEdgeWidth = Int((16 * scale).rounded())
        stitchQueue.sync {
            self.activeSessionID = nextSession
            self.stitcher = ScrollCaptureStitcher(overlayEdgeWidth: overlayEdgeWidth)
        }

        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: stitchQueue)
            self.stream = stream
            isActive = true
            try await stream.startCapture()
        } catch {
            self.stream = nil
            isActive = false
            stitchQueue.async { self.stitcher.reset() }
            throw error
        }

        // 브라우저가 포커스를 잡고 있어도 언제든 Enter로 끝내고 라이브러리에 저장(Esc로 취소)할 수 있게
        // 스크롤 캡처 동안만 전역 Return / Keypad Enter / Esc 단축키를 등록한다.
        HotkeyManager.shared.registerScrollCaptureHotKeys(
            onFinish: { [weak self] in self?.finish() },
            onCancel: { [weak self] in self?.cancel() }
        )

        // 오버레이가 우리 앱을 활성화해 두었으므로 대상 브라우저를 다시 전면으로 올려
        // 사용자가 바로 휠·트랙패드·키보드로 스크롤할 수 있게 한다.
        activateTargetApp()

        let overlay = RecordingRegionOverlay(displayID: displayID, captureRect: integral)
        self.regionOverlay = overlay
        overlay?.show()

        let anchorScreenRect = Self.appKitScreenRect(for: integral, displayID: displayID)
        let hud = ScrollCaptureHUD(anchorScreenRect: anchorScreenRect,
                                   onToggleAutoScroll: { [weak self] in self?.toggleAutoScroll() },
                                   onFinish: { [weak self] in self?.finish() },
                                   onCancel: { [weak self] in self?.cancel() })
        self.hud = hud
        hud.update(pixelWidth: pixelW,
                   pixelHeight: pixelH,
                   hint: loc("Scroll down · press ⏎ Enter anytime to save", "아래로 스크롤 · 원하는 곳에서 ⏎ Enter를 누르면 저장"),
                   isAutoScrolling: false)
        hud.show()

        // 손쉬운 사용 권한이 이미 있으면 첫 프레임 확보 직후 자동 스크롤을 바로 시작해
        // 원클릭으로 페이지 끝까지 캡처할 수 있게 한다(중간에 [자동 중지]로 수동 전환 가능).
        if AccessibilityPermission.isGranted {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isActive, !self.isFinishing, !self.isAutoScrolling, !self.didReceiveScroll else { return }
                    self.startAutoScroll()
                }
            }
            autoStartWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }

        NotificationCenter.default.post(name: .scrollCaptureStateDidChange, object: nil)
    }

    func finish() {
        guard isActive, !isFinishing else { return }
        isFinishing = true
        HotkeyManager.shared.unregisterScrollCaptureHotKeys()
        stopAutoScroll()
        hud?.setFinishing()

        let currentStream = stream
        stream = nil
        let capturedScale = scale
        let finishedSession = sessionID
        let nextSession = UUID()
        sessionID = nextSession

        Task {
            if let currentStream {
                try? await currentStream.stopCapture()
            }
            let finalImage: CGImage? = await withCheckedContinuation { continuation in
                stitchQueue.async {
                    guard self.activeSessionID == finishedSession else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let rendered = self.stitcher.renderFinalImage()
                    self.stitcher.reset()
                    self.activeSessionID = nextSession
                    continuation.resume(returning: rendered)
                }
            }
            cleanupUI()
            if let finalImage {
                CaptureOutput.deliver(cgImage: finalImage, scale: capturedScale)
            }
            LibraryWindowController.shared.restoreAfterCapture()
        }
    }

    func cancel() {
        guard isActive else { return }
        HotkeyManager.shared.unregisterScrollCaptureHotKeys()
        stopAutoScroll()
        let currentStream = stream
        stream = nil
        let nextSession = UUID()
        sessionID = nextSession

        stitchQueue.async {
            self.activeSessionID = nextSession
            self.stitcher.reset()
        }
        if let currentStream {
            currentStream.stopCapture(completionHandler: { _ in })
        }
        cleanupUI()
        LibraryWindowController.shared.restoreAfterCapture()
    }

    // MARK: - 자동 스크롤

    private func activateTargetApp() {
        guard let pid = targetAppPID, pid != ProcessInfo.processInfo.processIdentifier else { return }
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    private func toggleAutoScroll() {
        guard isActive, !isFinishing else { return }
        autoStartWork?.cancel()
        autoStartWork = nil
        if isAutoScrolling {
            stopAutoScroll()
            hud?.update(pixelWidth: lastPixelWidth,
                        pixelHeight: lastPixelHeight,
                        hint: loc("Auto scroll paused · scroll manually or press Done", "자동 스크롤 중지 · 직접 스크롤하거나 완료를 누르세요"),
                        isAutoScrolling: false)
            return
        }

        guard AccessibilityPermission.isGranted else {
            AccessibilityPermission.request()
            hud?.update(pixelWidth: lastPixelWidth,
                        pixelHeight: lastPixelHeight,
                        hint: loc("Allow Accessibility for auto scroll — manual scrolling works right away",
                                  "자동 스크롤은 손쉬운 사용 권한이 필요합니다 (수동 스크롤은 바로 가능)"),
                        isAutoScrolling: false,
                        isWarning: true)
            return
        }

        startAutoScroll()
    }

    private func startAutoScroll() {
        guard isActive, !isFinishing, !isAutoScrolling else { return }
        activateTargetApp()
        isAutoScrolling = true
        autoScrollUnchangedCycles = 0
        lastAutoScrollHeight = lastPixelHeight
        didSendFirstAutoScroll = false
        hud?.update(pixelWidth: lastPixelWidth,
                    pixelHeight: lastPixelHeight,
                    hint: loc("Auto scrolling… press ⏎ Enter anytime to save", "자동 스크롤 중… 원하는 곳에서 ⏎ Enter를 누르면 저장"),
                    isAutoScrolling: true)

        performAutoScrollCycle()
        autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 0.38, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.performAutoScrollCycle()
            }
        }
    }

    private func stopAutoScroll() {
        autoStartWork?.cancel()
        autoStartWork = nil
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        isAutoScrolling = false
        autoScrollGeneration &+= 1
    }

    private func performAutoScrollCycle() {
        guard isActive, isAutoScrolling, !isFinishing else { stopAutoScroll(); return }

        if didSendFirstAutoScroll {
            if lastPixelHeight > lastAutoScrollHeight {
                lastAutoScrollHeight = lastPixelHeight
                autoScrollUnchangedCycles = 0
            } else {
                autoScrollUnchangedCycles += 1
                // 4사이클(약 1.5초) 연속 높이가 늘지 않으면 페이지 끝으로 판단하고 멈춘다.
                if autoScrollUnchangedCycles >= 4 {
                    stopAutoScroll()
                    hud?.update(pixelWidth: lastPixelWidth,
                                pixelHeight: lastPixelHeight,
                                hint: loc("Reached the end · press ⏎ Enter to save", "페이지 끝에 도달했습니다 · ⏎ Enter를 눌러 저장하세요"),
                                isAutoScrolling: false,
                                isReachedEnd: true)
                    return
                }
            }
        }
        didSendFirstAutoScroll = true

        activateTargetApp()
        let globalRect = CGRect(x: displayBounds.minX + captureRect.minX,
                                y: displayBounds.minY + captureRect.minY,
                                width: captureRect.width,
                                height: captureRect.height)
        let targetPoint = scrollTargetPoint(in: globalRect)
        let currentCursor = CGEvent(source: nil)?.location ?? .zero
        let hudCG = hudCGRect()
        if !globalRect.insetBy(dx: 20, dy: 20).contains(currentCursor) || hudCG.contains(currentCursor) {
            CGWarpMouseCursorPosition(targetPoint)
        }

        // Safari 등 브라우저의 스크롤 가속으로 한 번에 화면 절반 이상 점프하면
        // 반복 카드 오매칭이나 지연 Sticky 헤더 혼입 위험이 커지므로,
        // 1사이클 이동량을 보수적으로 유지해 프레임 겹침(75%+)을 넉넉하게 확보한다.
        let totalStep = max(64, min(132, Int(captureRect.height * 0.14)))
        let pulses = 6
        let perPulse = Int32(max(8, totalStep / pulses))
        let cycleSession = sessionID
        let generation = autoScrollGeneration

        autoScrollQueue.async { [weak self] in
            for i in 0..<pulses {
                if let self, self.activeSessionID != cycleSession || self.autoScrollGeneration != generation { return }
                if let wheel = CGEvent(scrollWheelEvent2Source: nil,
                                       units: .pixel,
                                       wheelCount: 1,
                                       wheel1: -perPulse,
                                       wheel2: 0,
                                       wheel3: 0) {
                    wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    wheel.location = targetPoint
                    wheel.post(tap: .cghidEventTap)
                }
                if i < pulses - 1 {
                    Thread.sleep(forTimeInterval: 0.020)
                }
            }
        }
    }

    /// HUD 패널과 겹치지 않는 캡처 영역 안의 안전한 스크롤 목표 지점을 고른다.
    private func scrollTargetPoint(in globalRect: CGRect) -> CGPoint {
        let hudRect = hudCGRect()
        let candidates = [
            CGPoint(x: globalRect.midX, y: globalRect.midY),
            CGPoint(x: globalRect.minX + globalRect.width * 0.30, y: globalRect.midY),
            CGPoint(x: globalRect.minX + globalRect.width * 0.70, y: globalRect.midY),
            CGPoint(x: globalRect.midX, y: globalRect.minY + globalRect.height * 0.35)
        ]
        return candidates.first { !hudRect.contains($0) } ?? candidates[0]
    }

    private func hudCGRect() -> CGRect {
        guard let appKitRect = hud?.frameInScreen else { return .zero }
        let primaryHeight = ScreenGeometry.primaryHeight
        return CGRect(x: appKitRect.minX,
                      y: primaryHeight - appKitRect.maxY,
                      width: appKitRect.width,
                      height: appKitRect.height)
    }

    private func cleanupUI() {
        HotkeyManager.shared.unregisterScrollCaptureHotKeys()
        stopAutoScroll()
        hud?.dismiss()
        hud = nil
        regionOverlay?.dismiss()
        regionOverlay = nil
        targetAppPID = nil
        isActive = false
        isFinishing = false
        NotificationCenter.default.post(name: .scrollCaptureStateDidChange, object: nil)
    }

    // MARK: - SCStreamOutput / SCStreamDelegate

    nonisolated func stream(_ stream: SCStream,
                            didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        guard status == noErr, let frame = cgImage else { return }

        let currentSession = activeSessionID
        let result = stitcher.append(frame)
        let width = stitcher.width
        let totalHeight = stitcher.totalHeight

        Task { @MainActor [weak self] in
            guard let self, self.isActive, !self.isFinishing, self.sessionID == currentSession else { return }
            self.handleStitchResult(result, width: width, height: totalHeight)
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.isActive, !self.isFinishing else { return }
            self.finish()
        }
    }

    private func handleStitchResult(_ result: ScrollCaptureStitcher.AppendResult,
                                    width: Int,
                                    height: Int) {
        switch result {
        case .initialized(let w, let h):
            lastPixelWidth = w
            lastPixelHeight = h
            noMatchStreak = 0
            hud?.update(pixelWidth: w,
                        pixelHeight: h,
                        hint: loc("Scroll down · press ⏎ Enter anytime to save", "아래로 스크롤 · 원하는 곳에서 ⏎ Enter를 누르면 저장"),
                        isAutoScrolling: isAutoScrolling)
        case .appended(_, let totalHeight):
            didReceiveScroll = true
            lastPixelWidth = width
            lastPixelHeight = totalHeight
            noMatchStreak = 0
            let hint = isAutoScrolling
                ? loc("Auto scrolling… press ⏎ Enter anytime to save", "자동 스크롤 중… 원하는 곳에서 ⏎ Enter를 누르면 저장")
                : loc("Keep scrolling · press ⏎ Enter when finished", "계속 스크롤 · 원하는 곳에서 ⏎ Enter를 누르면 저장")
            hud?.update(pixelWidth: width,
                        pixelHeight: totalHeight,
                        hint: hint,
                        isAutoScrolling: isAutoScrolling)
        case .reachedHeightLimit:
            lastPixelWidth = width
            lastPixelHeight = height
            stopAutoScroll()
            hud?.update(pixelWidth: width,
                        pixelHeight: height,
                        hint: loc("Maximum length reached · press Done to save", "최대 길이에 도달했습니다 · 완료를 눌러 저장하세요"),
                        isAutoScrolling: false,
                        isWarning: true)
        case .noMatch:
            noMatchStreak += 1
            if noMatchStreak >= 2 {
                hud?.update(pixelWidth: lastPixelWidth,
                            pixelHeight: lastPixelHeight,
                            hint: loc("Lost track — scroll up a little, then down more slowly",
                                      "너무 빨라 위치를 놓쳤어요 · 조금 위로 올렸다가 천천히 내려 주세요"),
                            isAutoScrolling: isAutoScrolling,
                            isWarning: true)
            }
        case .unchanged, .sizeMismatch:
            break
        }
    }

    private static func appKitScreenRect(for viewRect: CGRect, displayID: CGDirectDisplayID) -> CGRect {
        guard let screen = ScreenGeometry.screen(for: displayID) else { return viewRect }
        return CGRect(x: screen.frame.minX + viewRect.minX,
                      y: screen.frame.maxY - viewRect.maxY,
                      width: viewRect.width,
                      height: viewRect.height)
    }
}
