import AppKit
import ScreenCaptureKit

/// 캡처 세션의 수명주기를 관리한다:
/// 디스플레이별 오버레이 윈도우 + 루페 스트림 시작 → 선택 확정 시 캡처/출력 → 정리.
@MainActor
final class OverlayController {
    static let shared = OverlayController()
    private init() {}

    enum Mode {
        case stillImage
        case video
        case askAfterSelection
    }

    private var windows: [OverlayWindow] = []
    private var choiceHUD: CaptureChoiceHUD?
    /// 캡처 모드에 들어간 순간의 디스플레이별 정지 화면. 오버레이 배경 + 확정 시 잘라낼 원본이다.
    private var snapshots: [CGDirectDisplayID: DisplaySnapshot] = [:]
    private var providers: [CGDirectDisplayID: DisplayStreamProvider] = [:]
    private var providerDisplays: [CGDirectDisplayID: SCDisplay] = [:]
    private var activeLoupeDisplayID: CGDirectDisplayID?
    // 우리 오버레이 윈도우들의 SCWindow 매핑. 루페/스틸 캡처에서 이것만 제외해
    // 자기참조(자기 자신이 캡처에 찍힘)를 막는다. OBS 등 외부 녹화엔 그대로 보인다.
    private var overlayWindows: [SCWindow] = []
    /// `overlayWindows` 매핑이 끝났는지. 그 전에 루페 스트림을 켜면 제외 목록이 비어
    /// 확대경에 오버레이 자신이 비치므로, 끝날 때까지 스트림 시작을 미룬다.
    private var overlayWindowsResolved = false
    private var hitTester: WindowHitTester?
    private var refreshTimer: Timer?
    private var active = false
    private var setupTask: Task<Void, Never>?
    private var pendingCaptures: [UUID: Task<Void, Never>] = [:]
    private var generation = 0
    private var cursorHidden = false

    // 안전장치: first-responder 라우팅이 실패해도 Esc로 항상 빠져나올 수 있게 하고,
    // 무언가 막혀 오버레이가 떠 있는 채로 굳어도 워치독이 자동으로 해제한다.
    private var escMonitors: [Any] = []
    private var watchdog: Timer?
    private let watchdogTimeout: TimeInterval = 30

    func begin(mode: Mode = .stillImage) {
        guard !active, choiceHUD == nil, !ScrollCaptureController.shared.isActive else { return }
        active = true
        // 스냅샷을 확보하기 전에는 앱 활성화나 창 숨김으로 포커스를 바꾸지 않는다.
        // 여기서 활성화하면 Excel 등의 드롭다운이 닫힌 뒤의 화면이 저장된다.
        generation += 1
        let current = generation
        let freezeScreen = Settings.shared.freezeScreenDuringCapture
        var requests: [CGDirectDisplayID: DisplaySnapshotRequest] = [:]
        if freezeScreen {
            // 외부 앱만 보이는 디스플레이는 창 목록을 조회하기 전에 바로 요청한다.
            // 우리 창이 보이면 제외 필터가 필요하므로 기존 필터 캡처를 사용한다.
            // 메뉴 막대 상태 항목 창(NSStatusBarWindow)은 항상 주 디스플레이 위에 떠 있으므로 빼야
            // 주 디스플레이에서도 즉시 경로를 탄다. 그 창은 원래 화면의 일부라 찍혀도 된다.
            let ownFrames = NSApp.windows
                .filter { $0.isVisible && $0.alphaValue > 0 && !$0.className.contains("NSStatusBarWindow") }
                .map(\.frame)
            for screen in NSScreen.screens where !ownFrames.contains(where: { $0.intersects(screen.frame) }) {
                requests[screen.displayID] = StillImageCapturer.requestSnapshot(
                    in: CGDisplayBounds(screen.displayID), scale: screen.backingScaleFactor)
            }
        }
        setupTask = Task { await setup(mode: mode, generation: current,
                                       freezeScreen: freezeScreen, requests: requests) }
    }

    private func setup(mode: Mode, generation current: Int, freezeScreen: Bool,
                       requests: [CGDirectDisplayID: DisplaySnapshotRequest]) async {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.current
        } catch {
            guard generation == current else { return }
            NSLog("SCShareableContent failed: \(error)")
            active = false
            LibraryWindowController.shared.restoreAfterCapture()
            return
        }

        guard active, generation == current, !CaptureCoordinator.shared.isSuspended else { return }
        let tester = WindowHitTester(content: content)
        hitTester = tester

        var targets: [(screen: NSScreen, display: SCDisplay, scale: CGFloat)] = []
        for screen in NSScreen.screens {
            guard let scDisplay = content.displays.first(where: { $0.displayID == screen.displayID }) else { continue }
            targets.append((screen, scDisplay, screen.backingScaleFactor))
        }

        // 오버레이가 올라오기 전에 정지 화면을 먼저 찍는다. 이 순서라야 오버레이 자신이 스냅샷에 찍히지 않는다.
        // 라이브러리를 먼저 숨기지 않아도 캡처에 찍히지 않도록
        // 우리 프로세스의 창(라이브러리·HUD·설정)은 전부 제외 목록에 넣는다.
        if freezeScreen {
            let own = Self.ownWindows(in: content)
            var captured: [CGDirectDisplayID: DisplaySnapshot] = [:]
            for (displayID, request) in requests {
                do {
                    captured[displayID] = try await request.value()
                } catch {
                    NSLog("Immediate snapshot failed for display \(displayID): \(error)")
                }
            }
            let remaining = targets.filter { captured[$0.display.displayID] == nil }
            let filtered = await Self.captureSnapshots(remaining.map { (display: $0.display, scale: $0.scale) }, excluding: own)
            captured.merge(filtered) { first, _ in first }
            guard active, generation == current, !CaptureCoordinator.shared.isSuspended else { return }
            snapshots = captured
        }

        guard active, generation == current, !CaptureCoordinator.shared.isSuspended else { return }
        // 열린 메뉴까지 스냅샷에 확보한 뒤에만 창 상태를 변경한다.
        LibraryWindowController.shared.hideForCapture()
        for target in targets {
            let screen = target.screen
            let scDisplay = target.display
            let scale = target.scale
            let displayID = scDisplay.displayID
            let snapshot = snapshots[displayID]

            let window = OverlayWindow(screen: screen, frozenImage: snapshot?.image)
            let view = window.captureView
            view.frozenImage = snapshot?.image
            view.scale = scale
            view.displayID = displayID
            view.cgOrigin = CGDisplayBounds(displayID).origin   // CG 전역 좌상단 원점(point)
            view.hitTester = tester
            view.confirmEnabled = mode != .askAfterSelection
            view.adjustingHint = mode == .askAfterSelection
                ? OverlayView.HintItem.adjusting(actions: [.init("⏎", loc("image", "이미지")), .init("S", loc("scroll", "스크롤")),
                                                           .init("R", loc("video", "영상"))])
                : OverlayView.HintItem.adjusting(actions: [.init("⏎", loc("capture", "캡처"))])
            view.onFinish = { [weak self, weak window] rect in
                switch mode {
                case .stillImage:
                    self?.finishStillImage(viewRect: rect, scale: scale, display: scDisplay)
                case .video:
                    self?.finishVideo(viewRect: rect, scale: scale, display: scDisplay, displayID: displayID)
                case .askAfterSelection:
                    guard let window else { self?.cancel(); return }
                    self?.finishAreaWithChoice(viewRect: rect,
                                               scale: scale,
                                               display: scDisplay,
                                               displayID: displayID,
                                               overlayWindow: window)
                }
            }
            view.onWindowCapture = { [weak self, weak window] windowSelection in
                switch mode {
                case .stillImage:
                    self?.finishWindowSelection(windowSelection)
                case .video:
                    self?.finishVideo(viewRect: windowSelection.rect, scale: scale, display: scDisplay, displayID: displayID)
                case .askAfterSelection:
                    guard let window else { self?.cancel(); return }
                    self?.finishWindowWithChoice(windowSelection,
                                                 scale: scale,
                                                 display: scDisplay,
                                                 displayID: displayID,
                                                 overlayWindow: window)
                }
            }
            view.onCancel = { [weak self] in self?.cancelByUser() }
            view.onAdjustingStarted = { [weak self, weak window, weak view] in
                guard let self else { return }
                // 선택이 조정(확정 대기) 단계로 들어가면:
                // 핸들을 잡을 수 있게 커서를 되살리고, 조정하는 동안 워치독이
                // 오버레이를 닫아 버리지 않도록 해제한다(Esc 모니터는 그대로 살아 있다).
                self.watchdog?.invalidate()
                self.watchdog = nil
                if self.cursorHidden {
                    NSCursor.unhide()
                    self.cursorHidden = false
                }
                if let window {
                    window.makeKeyAndOrderFront(nil)   // ⏎ 확정 키를 받도록 선택이 일어난 창을 key로
                    window.makeFirstResponder(window.captureView)
                }
                if mode == .askAfterSelection, let view, let window {
                    self.presentAdjustingChoice(for: view,
                                                in: window,
                                                scale: scale,
                                                display: scDisplay,
                                                displayID: displayID)
                }
            }
            view.onSelectionActivity = { [weak self, weak view] in
                // 새 선택이 시작되면 다른 디스플레이의 선택과 떠 있던 선택 HUD를 정리한다.
                guard let self else { return }
                self.choiceHUD?.dismiss()
                self.choiceHUD = nil
                for other in self.windows where other.captureView !== view {
                    other.captureView.deactivateSelection()
                }
            }
            view.onSelectionChanged = { [weak self, weak window, weak view] rect in
                // 선택 HUD가 떠 있는 경우(윈도우 선택 등) 위치와 크기 표시를 새 선택에 맞춘다.
                guard let self, let window, let view, let hud = self.choiceHUD else { return }
                hud.update(anchor: self.screenRect(for: rect, in: window),
                           context: Self.choiceContext(for: view, rect: rect, scale: scale))
            }
            view.onBecomeActiveDisplay = { [weak self] in
                self?.activateLoupe(for: displayID)
            }

            // 정지 화면이 있으면 루페도 그 스냅샷에서 읽으므로 라이브 스트림을 아예 켜지 않는다.
            if snapshot == nil {
                let provider = DisplayStreamProvider(displayID: displayID, scale: scale)
                view.provider = provider
                providers[displayID] = provider
                providerDisplays[displayID] = scDisplay
            }
            windows.append(window)
        }

        guard !windows.isEmpty else {
            teardown()
            LibraryWindowController.shared.restoreAfterCapture()
            return
        }

        // 디밍이 팍 켜지지 않도록 짧게 페이드인. (정지 화면은 실제 화면과 같아 디밍만 차오른다)
        for window in windows {
            window.alphaValue = 0
            window.orderFrontRegardless()
        }
        fadeIn(windows)

        // 오버레이가 화면에 올라온 뒤 SCWindow로 매핑한다.
        // 루페 스트림은 커서가 있는 디스플레이에서만 켠다(아래 primeCursor → activateLoupe).
        let resolved = await Self.resolveOverlayWindows(windows)
        guard active, generation == current else { return }
        overlayWindows = resolved
        overlayWindowsResolved = true

        if let keyWindow = windows.first {
            // 전역 단축키로 떴을 때 앱이 활성/key가 못 돼 ESC가 안 먹는 경우가 있어,
            // 스냅샷 확보와 오버레이 표시가 끝난 뒤 처음 활성화하고 key로 만든다.
            NSApp.activate(ignoringOtherApps: true)
            keyWindow.makeKeyAndOrderFront(nil)
            keyWindow.makeFirstResponder(keyWindow.captureView)   // Esc 등 키 입력을 받기 위해
        }
        // 이벤트가 오기 전이라도 현재 커서 위치로 크로스헤어를 맞춰 둔다(좌상단 0,0 깜빡임 방지).
        for window in windows { window.captureView.primeCursor() }
        NSCursor.hide()
        cursorHidden = true

        installEscapeHatch()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.windows.forEach { $0.captureView.tick() }
            }
        }
    }

    /// 동기 헬퍼 — async 문맥에서 애니메이션 그룹을 직접 부르면 격리 검사에 걸린다.
    private func fadeIn(_ windows: [OverlayWindow]) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            windows.forEach { $0.animator().alphaValue = 1 }
        }
    }

    /// 각 디스플레이의 정지 화면을 병렬로 찍는다. 실패한 디스플레이는 빠지고 라이브 동작으로 폴백한다.
    private static func captureSnapshots(_ targets: [(display: SCDisplay, scale: CGFloat)],
                                         excluding: [SCWindow]) async
        -> [CGDirectDisplayID: DisplaySnapshot] {
        await withTaskGroup(of: (CGDirectDisplayID, DisplaySnapshot)?.self) { group in
            for target in targets {
                group.addTask {
                    do {
                        let image = try await StillImageCapturer.capture(display: target.display, scale: target.scale,
                                                                         excluding: excluding)
                        return (target.display.displayID,
                                DisplaySnapshot(image: DisplaySnapshot.preparedImage(image), scale: target.scale))
                    } catch {
                        NSLog("Freeze snapshot failed for display \(target.display.displayID): \(error)")
                        return nil
                    }
                }
            }
            var result: [CGDirectDisplayID: DisplaySnapshot] = [:]
            for await entry in group {
                guard let entry else { continue }
                result[entry.0] = entry.1
            }
            return result
        }
    }

    /// 캡처 제외 목록: 화면에 올라온 오버레이 NSWindow들(NSWindow.windowNumber ↔ SCWindow.windowID)에
    /// 더해 우리 프로세스의 다른 창(가려 둔 라이브러리, HUD, 설정)도 전부 뺀다.
    /// 라이브러리를 숨긴 뒤에도 윈도우 서버의 제거가 늦어 결과물에 겹칠 수 있다.
    private static func resolveOverlayWindows(_ windows: [OverlayWindow]) async -> [SCWindow] {
        let ids = Set(windows.compactMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
        guard let content = try? await SCShareableContent.current else { return [] }
        let pid = ProcessInfo.processInfo.processIdentifier
        return content.windows.filter { ids.contains($0.windowID) || $0.owningApplication?.processID == pid }
    }

    /// 우리 프로세스가 소유한 모든 SCWindow (스냅샷/캡처 제외용).
    private static func ownWindows(in content: SCShareableContent) -> [SCWindow] {
        let pid = ProcessInfo.processInfo.processIdentifier
        return content.windows.filter { $0.owningApplication?.processID == pid }
    }

    /// 커서가 있는 디스플레이의 루페 스트림만 켠다. 다른 디스플레이 스트림은 끈다.
    /// 제외 목록이 준비되기 전의 요청은 무시한다 — 준비 직후 primeCursor가 커서 아래 디스플레이로 다시 부른다.
    private func activateLoupe(for displayID: CGDirectDisplayID) {
        guard active, overlayWindowsResolved, activeLoupeDisplayID != displayID else { return }
        activeLoupeDisplayID = displayID
        let excluded = overlayWindows
        for (id, provider) in providers {
            if id == displayID {
                if !provider.isRunning, let scDisplay = providerDisplays[id] {
                    Task { await provider.start(display: scDisplay, excluding: excluded) }
                }
            } else if provider.isRunning {
                provider.stop()
            }
        }
    }

    /// 어떤 상황에서도 오버레이를 닫을 수 있도록 보장하는 안전장치.
    /// - 전역/로컬 Esc 모니터: first-responder 라우팅이 깨져도 Esc가 항상 취소시킨다.
    /// - 워치독: 선택 없이 일정 시간이 지나면 자동으로 해제해 락아웃을 방지한다.
    private func installEscapeHatch() {
        // 로컬 모니터만 사용한다. 전역(global) keyDown 모니터는 입력 모니터링 권한을
        // 요구해 새 권한 prompt를 유발할 수 있어 피한다. 오버레이 중 앱은 활성/key라 충분하다.
        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // 선택 HUD가 떠 있으면 ⏎/R/Esc는 HUD가 먼저 결정한다 — 오버레이를 클릭해
            // HUD가 key를 잃은 뒤에도 키보드만으로 확정할 수 있게.
            if let hud = self?.choiceHUD, hud.handleKey(event) { return nil }
            if event.keyCode == 53 { self?.cancelByUser(); return nil }   // Esc
            // 방향키(선택 다듬기)·C(색상 복사)는 HUD가 key여도 오버레이가 받는다.
            if self?.choiceHUD?.isDecided != true,
               self?.windows.contains(where: { $0.captureView.handleKey(event) }) == true { return nil }
            if event.keyCode == 36 || event.keyCode == 76,          // Return / 키패드 Enter
               self?.windows.contains(where: { $0.captureView.confirmIfAdjusting() }) == true {
                // first-responder 라우팅과 무관하게 ⏎ 확정이 항상 동작하게 한다
                // (멀티 디스플레이에서 key 윈도우가 다른 디스플레이일 수 있다).
                return nil
            }
            return event
        }
        escMonitors = [local].compactMap { $0 }

        watchdog = Timer.scheduledTimer(withTimeInterval: watchdogTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                NSLog("Overlay watchdog fired — auto-dismissing to avoid lockout")
                self?.cancel()
            }
        }
    }

    private func finishStillImage(viewRect: CGRect, scale: CGFloat, display: SCDisplay) {
        // 너무 작은 선택은 취소로 간주
        guard viewRect.width > 2, viewRect.height > 2 else { cancel(); return }
        let excluded = overlayWindows                    // teardown 전에 제외 목록/정지 화면을 확보
        let snapshot = snapshots[display.displayID]
        teardown()
        captureStillImage(viewRect: viewRect,
                          scale: scale,
                          display: display,
                          excluding: excluded,
                          snapshot: snapshot)
    }

    private func finishVideo(viewRect: CGRect, scale: CGFloat, display: SCDisplay, displayID: CGDirectDisplayID) {
        guard viewRect.width > 2, viewRect.height > 2 else { cancel(); return }
        let excluded = overlayWindows
        teardown()

        performCapture {
            do {
                try await VideoRecordingController.shared.start(display: display,
                                                               displayID: displayID,
                                                               rect: viewRect,
                                                               scale: scale,
                                                               excluding: excluded)
            } catch {
                OperationErrorPresenter.show(error, action: loc("Could not start recording", "녹화를 시작하지 못했습니다"))
                await MainActor.run { LibraryWindowController.shared.restoreAfterCapture() }
            }
        }
    }

    private func finishAreaWithChoice(viewRect: CGRect,
                                      scale: CGFloat,
                                      display: SCDisplay,
                                      displayID: CGDirectDisplayID,
                                      overlayWindow: OverlayWindow) {
        let excluded = overlayWindows
        let snapshot = snapshots[displayID]
        let anchor = screenRect(for: viewRect, in: overlayWindow)
        let targetPID = targetApplicationPID(for: viewRect, displayID: displayID)
        teardown()
        presentChoice(anchor: anchor,
                      context: .area(viewRect, scale: scale),
                      imageAction: { [weak self] in
                          self?.captureStillImage(viewRect: viewRect,
                                                  scale: scale,
                                                  display: display,
                                                  excluding: excluded,
                                                  snapshot: snapshot)
                      },
                      scrollAction: { [weak self] in
                          self?.startScrollCapture(viewRect: viewRect,
                                                   scale: scale,
                                                   display: display,
                                                   displayID: displayID,
                                                   excluding: excluded,
                                                   targetAppPID: targetPID)
                      },
                      videoAction: { [weak self] in
                          self?.startVideo(viewRect: viewRect,
                                           scale: scale,
                                           display: display,
                                           displayID: displayID,
                                           excluding: excluded)
                      })
    }

    private func presentAdjustingChoice(for view: OverlayView,
                                        in window: OverlayWindow,
                                        scale: CGFloat,
                                        display: SCDisplay,
                                        displayID: CGDirectDisplayID) {
        guard let rect = view.currentSelection else { return }
        let anchor = screenRect(for: rect, in: window)
        let context = Self.choiceContext(for: view, rect: rect, scale: scale)
        if let hud = choiceHUD {
            hud.update(anchor: anchor, context: context)
            return
        }
        // HUD는 결정 후 잠깐 뒤(페이드 대기)에 콜백한다. 그 사이 세션이 정리되었으면
        // (앱 종료 등) 이미 내려간 오버레이로 캡처/녹화를 시작하지 않는다.
        let session = generation
        let hud = CaptureChoiceHUD(anchor: anchor,
                                   context: context,
                                   onImage: { [weak self, weak view] in
                                       guard let self, self.active, self.generation == session else { return }
                                       self.choiceHUD = nil
                                       let snapshot = self.snapshots[displayID]
                                       if let windowSelection = view?.currentWindowSelection {
                                           self.teardown()
                                           self.captureWindowSelection(windowSelection, snapshot: snapshot)
                                           return
                                       }
                                       guard let rect = view?.currentSelection else { self.cancel(); return }
                                       let excluded = self.overlayWindows
                                       self.teardown()
                                       self.captureStillImage(viewRect: rect,
                                                              scale: scale,
                                                              display: display,
                                                              excluding: excluded,
                                                              snapshot: snapshot)
                                   },
                                   onScroll: { [weak self, weak view] in
                                       guard let self, self.active, self.generation == session else { return }
                                       self.choiceHUD = nil
                                       guard let rect = view?.currentSelection else { self.cancel(); return }
                                       let targetPID = view?.currentWindowSelection?.window.owningApplication?.processID
                                           ?? self.targetApplicationPID(for: rect, displayID: displayID)
                                       let excluded = self.overlayWindows
                                       self.teardown()
                                       self.startScrollCapture(viewRect: rect,
                                                               scale: scale,
                                                               display: display,
                                                               displayID: displayID,
                                                               excluding: excluded,
                                                               targetAppPID: targetPID)
                                   },
                                   onVideo: { [weak self, weak view] in
                                       guard let self, self.active, self.generation == session else { return }
                                       self.choiceHUD = nil
                                       guard let rect = view?.currentSelection else { self.cancel(); return }
                                       let excluded = self.overlayWindows
                                       self.teardown()
                                       self.startVideo(viewRect: rect,
                                                       scale: scale,
                                                       display: display,
                                                       displayID: displayID,
                                                       excluding: excluded)
                                   },
                                   onCancel: { [weak self] in
                                       self?.choiceHUD = nil
                                       self?.cancel()
                                   })
        choiceHUD = hud
        hud.show()
    }

    private func finishWindowWithChoice(_ windowSelection: OverlayView.WindowSelection,
                                        scale: CGFloat,
                                        display: SCDisplay,
                                        displayID: CGDirectDisplayID,
                                        overlayWindow: OverlayWindow) {
        let excluded = overlayWindows
        let snapshot = snapshots[windowSelection.displayID]
        let anchor = screenRect(for: windowSelection.rect, in: overlayWindow)
        let targetPID = windowSelection.window.owningApplication?.processID
        teardown()
        presentChoice(anchor: anchor,
                      context: .window(windowSelection, scale: scale),
                      imageAction: { [weak self] in
                          self?.captureWindowSelection(windowSelection, snapshot: snapshot)
                      },
                      scrollAction: { [weak self] in
                          self?.startScrollCapture(viewRect: windowSelection.rect,
                                                   scale: scale,
                                                   display: display,
                                                   displayID: displayID,
                                                   excluding: excluded,
                                                   targetAppPID: targetPID)
                      },
                      videoAction: { [weak self] in
                          self?.startVideo(viewRect: windowSelection.rect,
                                           scale: scale,
                                           display: display,
                                           displayID: displayID,
                                           excluding: excluded)
                      })
    }

    private func presentChoice(anchor: CGRect,
                               context: CaptureChoiceHUD.Context,
                               imageAction: @escaping () -> Void,
                               scrollAction: @escaping () -> Void,
                               videoAction: @escaping () -> Void) {
        // 결정과 콜백 사이에 종료 등으로 취소되었으면 캡처/녹화를 시작하지 않는다.
        let session = generation
        let hud = CaptureChoiceHUD(anchor: anchor,
                                   context: context,
                                   onImage: { [weak self] in
                                       guard let self, self.generation == session else { return }
                                       self.choiceHUD = nil
                                       imageAction()
                                   },
                                   onScroll: { [weak self] in
                                       guard let self, self.generation == session else { return }
                                       self.choiceHUD = nil
                                       scrollAction()
                                   },
                                   onVideo: { [weak self] in
                                       guard let self, self.generation == session else { return }
                                       self.choiceHUD = nil
                                       videoAction()
                                   },
                                   onCancel: { [weak self] in
                                       self?.choiceHUD = nil
                                       LibraryWindowController.shared.restoreAfterCapture()
                                   })
        choiceHUD = hud
        hud.show()
    }

    private func captureStillImage(viewRect: CGRect,
                                   scale: CGFloat,
                                   display: SCDisplay,
                                   excluding excluded: [SCWindow],
                                   snapshot: DisplaySnapshot?) {
        // 정지 화면이 있으면 진입 순간의 픽셀을 그대로 잘라 쓴다 — 화면에서 조준한 프레임이 저장된다.
        if let snapshot, let crop = snapshot.crop(viewRect: viewRect) {
            defer { LibraryWindowController.shared.restoreAfterCapture() }
            CaptureOutput.deliver(cgImage: crop, scale: snapshot.scale,
                                  sourceRect: ScreenGeometry.screenRect(viewRect, displayID: display.displayID))
            return
        }

        performCapture {
            do {
                let image = try await StillImageCapturer.capture(display: display,
                                                                 scale: scale,
                                                                 sourceRect: viewRect,
                                                                 excluding: excluded)
                await MainActor.run {
                    defer { LibraryWindowController.shared.restoreAfterCapture() }
                    CaptureOutput.deliver(cgImage: image, scale: scale,
                                          sourceRect: ScreenGeometry.screenRect(viewRect, displayID: display.displayID))
                }
            } catch {
                NSLog("Still capture failed: \(error)")
                await MainActor.run { LibraryWindowController.shared.restoreAfterCapture() }
            }
        }
    }

    private func targetApplicationPID(for viewRect: CGRect, displayID: CGDirectDisplayID) -> pid_t? {
        let bounds = CGDisplayBounds(displayID)
        let center = CGPoint(x: bounds.minX + viewRect.midX, y: bounds.minY + viewRect.midY)
        return hitTester?.window(at: center)?.scWindow.owningApplication?.processID
    }

    private func startScrollCapture(viewRect: CGRect,
                                    scale: CGFloat,
                                    display: SCDisplay,
                                    displayID: CGDirectDisplayID,
                                    excluding excluded: [SCWindow],
                                    targetAppPID: pid_t?) {
        performCapture {
            do {
                try await ScrollCaptureController.shared.start(display: display,
                                                               displayID: displayID,
                                                               rect: viewRect,
                                                               scale: scale,
                                                               excluding: excluded,
                                                               targetAppPID: targetAppPID)
            } catch {
                OperationErrorPresenter.show(error, action: loc("Could not start scroll capture", "스크롤 캡처를 시작하지 못했습니다"))
                await MainActor.run { LibraryWindowController.shared.restoreAfterCapture() }
            }
        }
    }

    private func startVideo(viewRect: CGRect,
                            scale: CGFloat,
                            display: SCDisplay,
                            displayID: CGDirectDisplayID,
                            excluding excluded: [SCWindow]) {
        performCapture {
            do {
                try await VideoRecordingController.shared.start(display: display,
                                                               displayID: displayID,
                                                               rect: viewRect,
                                                               scale: scale,
                                                               excluding: excluded)
            } catch {
                OperationErrorPresenter.show(error, action: loc("Could not start recording", "녹화를 시작하지 못했습니다"))
                await MainActor.run { LibraryWindowController.shared.restoreAfterCapture() }
            }
        }
    }

    private func captureWindowSelection(_ selection: OverlayView.WindowSelection, snapshot: DisplaySnapshot?) {
        // 정지 화면이 있으면 오버레이에서 하이라이트로 보여 준 픽셀을 그대로 잘라낸다.
        if let snapshot, let crop = snapshot.crop(viewRect: selection.rect) {
            defer { LibraryWindowController.shared.restoreAfterCapture() }
            CaptureOutput.deliver(cgImage: crop, scale: snapshot.scale,
                                  sourceRect: ScreenGeometry.screenRect(selection.rect, displayID: selection.displayID))
            return
        }

        performCapture {
            do {
                let result = try await StillImageCapturer.captureWindow(selection.window)
                await MainActor.run {
                    defer { LibraryWindowController.shared.restoreAfterCapture() }
                    // 창 이미지는 화면 밖 부분까지 담으므로 잘리지 않은 창 프레임을 원점으로 삼는다.
                    guard let pxRect = WindowCrop.pixelRect(selection: selection.rect,
                                                            windowFrame: selection.windowFrame,
                                                            scale: result.scale,
                                                            imageSize: CGSize(width: result.image.width,
                                                                              height: result.image.height)),
                          let crop = result.image.cropping(to: pxRect) else { return }
                    CaptureOutput.deliver(cgImage: crop, scale: result.scale,
                                          sourceRect: ScreenGeometry.screenRect(selection.rect, displayID: selection.displayID))
                }
            } catch {
                NSLog("Window selection capture failed: \(error)")
                await MainActor.run { LibraryWindowController.shared.restoreAfterCapture() }
            }
        }
    }

    /// 선택 HUD 위 행에 보여 줄 대상 정보: 창 스냅이면 앱·구역, 아니면 선택 영역 크기만.
    private static func choiceContext(for view: OverlayView, rect: CGRect, scale: CGFloat) -> CaptureChoiceHUD.Context {
        if let windowSelection = view.currentWindowSelection {
            return .window(windowSelection, scale: scale)
        }
        return .area(rect, scale: scale)
    }

    private func screenRect(for viewRect: CGRect, in window: OverlayWindow) -> CGRect {
        CGRect(x: window.frame.minX + viewRect.minX,
               y: window.frame.maxY - viewRect.maxY,
               width: viewRect.width,
               height: viewRect.height)
    }

    private func finishWindowSelection(_ selection: OverlayView.WindowSelection) {
        let snapshot = snapshots[selection.displayID]
        teardown()
        captureWindowSelection(selection, snapshot: snapshot)
    }

    func cancelForTermination() {
        generation += 1
        cancel()
    }

    func finishPendingCaptures() async {
        await setupTask?.value
        for task in Array(pendingCaptures.values) { await task.value }
    }

    private func performCapture(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        pendingCaptures[id] = Task {
            defer { pendingCaptures[id] = nil }
            await operation()
        }
    }

    /// 사용자 취소(Esc·우클릭). 선택 HUD에서 이미 ⏎/R로 결정했다면 캡처가 곧 시작되므로 무시한다 —
    /// 결정과 실행 사이에 취소가 끼면 오버레이가 사라진 뒤 녹화가 시작되는 등 상태가 어긋난다.
    private func cancelByUser() {
        if choiceHUD?.isDecided == true { return }
        cancel()
    }

    private func cancel() {
        choiceHUD?.dismiss()
        choiceHUD = nil
        teardown(fade: true)
        LibraryWindowController.shared.restoreAfterCapture()
    }

    /// 세션 정리. 캡처 확정 시엔 즉시 내리고(캡처에 찍히면 안 됨), 취소 시엔 짧게 페이드아웃한다.
    private func teardown(fade: Bool = false) {
        setupTask?.cancel()
        setupTask = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        watchdog?.invalidate()
        watchdog = nil
        for monitor in escMonitors { NSEvent.removeMonitor(monitor) }
        escMonitors.removeAll()
        for provider in providers.values { provider.stop() }
        providers.removeAll()
        snapshots.removeAll()        // 풀 해상도 스냅샷을 세션 밖으로 들고 있지 않는다
        providerDisplays.removeAll()
        activeLoupeDisplayID = nil
        overlayWindows.removeAll()
        overlayWindowsResolved = false
        hitTester = nil
        let closing = windows
        windows.removeAll()
        if fade {
            closing.forEach { $0.ignoresMouseEvents = true }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.14
                closing.forEach { $0.animator().alphaValue = 0 }
            }, completionHandler: {
                MainActor.assumeIsolated {
                    closing.forEach { $0.tearDown() }
                }
            })
        } else {
            closing.forEach { $0.tearDown() }
        }
        if cursorHidden {            // 숨긴 적 있을 때만 복구(unhide 카운터 불균형 방지)
            NSCursor.unhide()
            cursorHidden = false
        }
        active = false
    }
}
