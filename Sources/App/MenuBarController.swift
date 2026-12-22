import AppKit

@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private var prefs: PreferencesWindowController?
    private var welcome: WelcomePopover?
    private var captureItem: NSMenuItem?
    private var pauseVideoItem: NSMenuItem?
    private var stopVideoItem: NSMenuItem?
    private var recordingRedPenItem: NSMenuItem?
    private var clearRecordingRedPenItem: NSMenuItem?
    private var finishScrollItem: NSMenuItem?
    private var cancelScrollItem: NSMenuItem?
    private var redPenModeItem: NSMenuItem?
    private var closePinsItem: NSMenuItem?

    // 녹화 경과 시간을 상태 아이콘 옆에 표시하기 위한 상태
    private var recordingTimer: Timer?
    private var recordingStartedAt: Date?
    private var pausedAt: Date?
    private var pausedTotal: TimeInterval = 0

    private static let idleImage: NSImage? = {
        let image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: loc("\(Brand.name) screen capture", "\(Brand.name) 화면 캡처"))
        image?.isTemplate = true
        return image
    }()

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = Self.idleImage
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        }

        rebuildMenu()

        NotificationCenter.default.addObserver(self, selector: #selector(refreshShortcut),
                                               name: .hotkeyChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshVideoState),
                                               name: .videoRecordingStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshScrollState),
                                               name: .scrollCaptureStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(showWelcome),
                                               name: .showWelcomeRequested, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged),
                                               name: .appLanguageDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshRedPenModeState),
                                               name: .instantRedPenModeDidChange, object: nil)

        // 첫 실행: Dock 아이콘이 없어 "실행됐는지"조차 알기 어렵다 → 아이콘에서 안내를 뻗어 보여 준다.
        if !WelcomePopover.wasShown {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.showWelcome()
            }
        }
    }

    /// 메뉴는 언어가 바뀌면 통째로 다시 만든다 — 항목별 title 갱신보다 단순하고 빠짐이 없다.
    private func rebuildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(NSMenuItem.sectionHeader(title: Brand.name))
        captureItem = addItem(to: menu, title: loc("Capture", "캡처"), action: #selector(captureArea))
        pauseVideoItem = addItem(to: menu, title: pauseVideoTitle(), action: #selector(toggleVideoPause))
        recordingRedPenItem = addItem(to: menu, title: loc("Red Pen Drawing", "빨간펜 그리기"), action: #selector(toggleRecordingRedPen))
        clearRecordingRedPenItem = addItem(to: menu, title: loc("Clear Red Pen", "빨간펜 지우기"), action: #selector(clearRecordingRedPen))
        stopVideoItem = addItem(to: menu, title: loc("Stop Recording", "촬영 중지"), action: #selector(stopVideo))
        finishScrollItem = addItem(to: menu, title: loc("Finish Scroll Capture", "스크롤 캡처 완료"), action: #selector(finishScrollCapture))
        cancelScrollItem = addItem(to: menu, title: loc("Cancel Scroll Capture", "스크롤 캡처 취소"), action: #selector(cancelScrollCapture))
        addItem(to: menu, title: loc("Library…", "라이브러리…"), action: #selector(openLibrary), key: "l")
        redPenModeItem = addItem(to: menu,
                                 title: loc("Start Video with Red Pen", "영상 촬영 시 바로 빨간펜"),
                                 action: #selector(toggleInstantRedPenMode))
        closePinsItem = addItem(to: menu, title: loc("Close Pinned Images", "고정한 이미지 모두 닫기"), action: #selector(closePins))
        menu.addItem(.separator())
        addItem(to: menu, title: loc("Settings…", "설정…"), action: #selector(openPreferences), key: ",")
        // Sparkle 업데이트 확인 (타깃은 UpdaterController).
        let updateItem = NSMenuItem(title: loc("Check for Updates…", "업데이트 확인…"),
                                    action: #selector(UpdaterController.checkForUpdates(_:)),
                                    keyEquivalent: "")
        updateItem.target = UpdaterController.shared
        menu.addItem(updateItem)
        addItem(to: menu, title: loc("Welcome Guide…", "시작 안내…"), action: #selector(showWelcome))
        menu.addItem(.separator())
        addItem(to: menu, title: loc("Quit \(Brand.name)", "\(Brand.name) 종료"), action: #selector(quit), key: "q")
        statusItem.menu = menu
        refreshShortcut()
        refreshVideoState()
        refreshScrollState()
        refreshRedPenModeState()
        closePinsItem?.isHidden = PinnedImage.count == 0
    }

    @objc private func languageChanged() {
        rebuildMenu()   // 팝오버는 스스로 알림을 받아 내용을 다시 그린다
    }

    private func pauseVideoTitle() -> String {
        VideoRecordingController.shared.isPaused
            ? loc("Resume Recording", "촬영 재개")
            : loc("Pause Recording", "촬영 일시정지")
    }

    /// 단축키를 공백으로 흉내내지 않고 메뉴가 원래 그리는 자리(오른쪽 정렬)에 표시한다.
    @objc private func refreshShortcut() {
        guard let captureItem else { return }
        let code = Settings.shared.hotKeyCode
        let mods = Settings.shared.hotKeyModifiers
        captureItem.toolTip = nil
        // 등록에 실패한 단축키를 그대로 보여 주면 "눌러도 안 되는" 단축키가 된다 → 사용 불가로 표시.
        if HotkeyManager.shared.registrationFailed {
            let shortcut = HotkeyFormatter.displayString(keyCode: code, carbonModifiers: mods)
            captureItem.title = loc("Capture", "캡처") + "   " + loc("(\(shortcut) unavailable)", "(\(shortcut) 사용 불가)")
            captureItem.keyEquivalent = ""
            captureItem.keyEquivalentModifierMask = []
            captureItem.toolTip = loc("Another app or macOS already uses this shortcut. Choose a different one in Settings.",
                                      "다른 앱이나 macOS가 이미 이 단축키를 쓰고 있습니다. 설정에서 다른 조합을 고르세요.")
        } else if let equivalent = HotkeyFormatter.menuKeyEquivalent(keyCode: code, carbonModifiers: mods) {
            captureItem.title = loc("Capture", "캡처")
            captureItem.keyEquivalent = equivalent.key
            captureItem.keyEquivalentModifierMask = equivalent.modifiers
        } else {
            captureItem.title = loc("Capture", "캡처") + "   \(HotkeyFormatter.displayString(keyCode: code, carbonModifiers: mods))"
            captureItem.keyEquivalent = ""
        }
    }

    @objc private func refreshVideoState() {
        let controller = VideoRecordingController.shared
        let isRecording = controller.isRecording
        pauseVideoItem?.title = pauseVideoTitle()
        pauseVideoItem?.isEnabled = isRecording
        pauseVideoItem?.isHidden = !isRecording
        recordingRedPenItem?.isEnabled = isRecording
        recordingRedPenItem?.isHidden = !isRecording
        recordingRedPenItem?.state = controller.isRedPenDrawing ? .on : .off
        clearRecordingRedPenItem?.isEnabled = isRecording && controller.hasAnnotations
        clearRecordingRedPenItem?.isHidden = !isRecording
        stopVideoItem?.isEnabled = isRecording
        stopVideoItem?.isHidden = !isRecording

        if isRecording {
            if recordingStartedAt == nil {
                recordingStartedAt = Date()
                pausedTotal = 0
                pausedAt = nil
                recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateRecordingBadge() }
                }
            }
            if controller.isPaused, pausedAt == nil {
                pausedAt = Date()
            } else if !controller.isPaused, let paused = pausedAt {
                pausedTotal += Date().timeIntervalSince(paused)
                pausedAt = nil
            }
            updateRecordingBadge()
        } else {
            recordingTimer?.invalidate()
            recordingTimer = nil
            recordingStartedAt = nil
            pausedAt = nil
            pausedTotal = 0
            statusItem.button?.image = Self.idleImage
            statusItem.button?.title = ""
        }
    }

    /// 녹화 중: 빨간 점(일시정지면 ⏸) + 경과 시간. 바닥 HUD를 놓쳐도 메뉴 막대에서 상태가 보인다.
    private func updateRecordingBadge() {
        guard let button = statusItem.button, let startedAt = recordingStartedAt else { return }
        let paused = VideoRecordingController.shared.isPaused
        let reference = pausedAt ?? Date()
        let elapsed = max(0, reference.timeIntervalSince(startedAt) - pausedTotal)
        let total = Int(elapsed)
        button.title = String(format: " %02d:%02d", total / 60, total % 60)
        let symbol = paused ? "pause.circle.fill" : "record.circle.fill"
        let config = NSImage.SymbolConfiguration(paletteColors: [paused ? .secondaryLabelColor : Brand.red])
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: paused ? loc("Recording paused", "촬영 일시정지") : loc("Recording", "촬영 중"))?
            .withSymbolConfiguration(config)
        image?.isTemplate = false
        button.image = image
    }

    @discardableResult
    private func addItem(to menu: NSMenu, title: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func refreshScrollState() {
        let active = ScrollCaptureController.shared.isActive
        finishScrollItem?.isEnabled = active
        finishScrollItem?.isHidden = !active
        cancelScrollItem?.isEnabled = active
        cancelScrollItem?.isHidden = !active
    }

    @objc private func finishScrollCapture() {
        ScrollCaptureController.shared.finish()
    }

    @objc private func cancelScrollCapture() {
        ScrollCaptureController.shared.cancel()
    }

    @objc private func captureArea() {
        CaptureCoordinator.shared.startAreaCapture()
    }

    @objc private func toggleVideoPause() {
        VideoRecordingController.shared.togglePause()
    }

    @objc private func toggleRecordingRedPen() {
        VideoRecordingController.shared.toggleRedPenDrawing()
    }

    @objc private func clearRecordingRedPen() {
        VideoRecordingController.shared.clearAnnotations()
    }

    @objc private func stopVideo() {
        VideoRecordingController.shared.stop()
    }

    @objc private func openPreferences() {
        if prefs == nil { prefs = PreferencesWindowController() }
        prefs?.showWindow()
    }

    @objc private func openLibrary() {
        LibraryWindowController.shared.showWindow()
    }

    @objc private func toggleInstantRedPenMode() {
        Settings.shared.instantRedPenMode.toggle()
    }

    @objc private func refreshRedPenModeState() {
        redPenModeItem?.state = Settings.shared.instantRedPenMode ? .on : .off
    }

    @objc private func closePins() { PinnedImage.closeAll() }

    @objc private func showWelcome() {
        guard let button = statusItem.button else { return }
        if welcome == nil { welcome = WelcomePopover() }
        welcome?.show(relativeTo: button)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

extension MenuBarController: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        refreshShortcut()   // 앱 시작 시 등록 결과는 메뉴 구성 뒤에 나온다
        refreshVideoState()
        refreshScrollState()
        refreshRedPenModeState()
        closePinsItem?.isHidden = PinnedImage.count == 0
    }
}
