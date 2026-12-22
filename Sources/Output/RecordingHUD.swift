import AppKit

@MainActor
final class RecordingHUD {
    private let panel: RecordingPanel
    private let container: HUDSurfaceView
    private let dot = NSView()
    private let halo = CALayer()
    private let timeLabel = NSTextField(labelWithString: "00:00")
    private let statusLabel = NSTextField(labelWithString: loc("Recording", "촬영 중"))
    private let redPenButton: HUDButton
    private let undoButton: HUDButton
    private let clearButton: HUDButton
    private let pauseButton = HUDButton(title: loc("Pause", "일시정지"))
    private let stopButton = HUDButton(title: loc("Stop", "중지"), role: .destructive)
    private let onToggleRedPen: () -> Void
    private let onUndoAnnotation: () -> Void
    private let onClearAnnotations: () -> Void
    private let onPauseToggle: () -> Void
    private let onStop: () -> Void

    private var timer: Timer?
    private var startedAt = Date()
    private var pausedAt: Date?
    private var pausedDuration: TimeInterval = 0
    private var isPaused = false

    init(initialRedPenEnabled: Bool = false,
         onToggleRedPen: @escaping () -> Void,
         onUndoAnnotation: @escaping () -> Void,
         onClearAnnotations: @escaping () -> Void,
         onPauseToggle: @escaping () -> Void,
         onStop: @escaping () -> Void) {
        self.onToggleRedPen = onToggleRedPen
        self.onUndoAnnotation = onUndoAnnotation
        self.onClearAnnotations = onClearAnnotations
        self.onPauseToggle = onPauseToggle
        self.onStop = onStop

        redPenButton = HUDButton(title: initialRedPenEnabled ? loc("Red Pen ON", "빨간펜 ON") : loc("Red Pen", "빨간펜"),
                                 role: initialRedPenEnabled ? .primary : .secondary,
                                 symbol: "pencil.tip")
        undoButton = HUDButton(title: loc("Undo", "되돌리기"),
                               role: .tertiary,
                               symbol: "arrow.uturn.backward")
        undoButton.isEnabled = false
        clearButton = HUDButton(title: loc("Clear", "지우기"),
                                role: .tertiary,
                                symbol: "eraser")
        clearButton.isEnabled = false

        container = HUDSurfaceView(frame: NSRect(x: 0, y: 0, width: 520, height: 58))
        panel = RecordingPanel(contentRect: container.frame,
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered,
                               defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // RecordingAnnotationOverlay(.screenSaver + 1) 위에 떠서 그리기 모드에서도 항상 클릭 가능하게 한다.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.sharingType = .none

        buildContent()
        setRedPenEnabled(initialRedPenEnabled)
        placeAtBottomCenter()
    }

    func show() {
        startedAt = Date()
        pausedAt = nil
        pausedDuration = 0
        updateTime()
        panel.orderFrontRegardless()
        Motion.popIn(container)
        setPulsing(true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateTime()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            pausedAt = Date()
            statusLabel.stringValue = loc("Paused", "일시정지")
            pauseButton.title = loc("Resume", "재개")
        } else {
            if let pausedAt { pausedDuration += Date().timeIntervalSince(pausedAt) }
            pausedAt = nil
            statusLabel.stringValue = loc("Recording", "촬영 중")
            pauseButton.title = loc("Pause", "일시정지")
        }
        setPulsing(!paused)
        updateTime()
        resizeToFitKeepingCenter()
    }

    /// 녹화 중에는 빨간 점에서 물결이 퍼지고, 일시정지하면 점이 회색으로 멈춘다.
    private func setPulsing(_ pulsing: Bool) {
        if let layer = dot.layer {
            Motion.animate(layer, "backgroundColor", to: (pulsing ? Brand.red : NSColor.white.withAlphaComponent(0.45)).cgColor)
        }
        halo.removeAnimation(forKey: "pulse")
        guard pulsing, !Motion.isReduced else { return }
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 1
        grow.toValue = 2.3
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.55
        fade.toValue = 0
        let pulse = CAAnimationGroup()
        pulse.animations = [grow, fade]
        pulse.duration = 1.4
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        halo.add(pulse, forKey: "pulse")
    }

    func setRedPenEnabled(_ enabled: Bool) {
        redPenButton.role = enabled ? .primary : .secondary
        redPenButton.title = enabled ? loc("Red Pen ON", "빨간펜 ON") : loc("Red Pen", "빨간펜")
        redPenButton.toolTip = enabled
            ? loc("Drawing with Red Pen — ⌘Z to undo, Esc to return to mouse control", "빨간펜 그리기 중 — ⌘Z 되돌리기 · Esc로 마우스 조작 복귀")
            : loc("Draw directly on the recording area with the red freehand pen", "녹화 영역 위에 빨간 자유 펜으로 바로 그리기")
        resizeToFitKeepingCenter()
    }

    func setHasAnnotations(_ hasAnnotations: Bool) {
        undoButton.isEnabled = hasAnnotations
        clearButton.isEnabled = hasAnnotations
    }

    func dismiss() {
        timer?.invalidate()
        timer = nil
        panel.contentView = nil
        panel.close()
    }

    private func buildContent() {
        container.movesWindowOnDrag = true

        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.backgroundColor = Brand.red.cgColor
        dot.layer?.cornerRadius = 5
        halo.backgroundColor = Brand.red.cgColor
        halo.cornerRadius = 5
        halo.frame = CGRect(x: 0, y: 0, width: 10, height: 10)
        halo.opacity = 0
        dot.layer?.addSublayer(halo)

        statusLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        statusLabel.textColor = .white
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timeLabel.textColor = .white
        timeLabel.alignment = .right
        timeLabel.widthAnchor.constraint(equalToConstant: 48).isActive = true

        let sep1 = makeDivider()
        let sep2 = makeDivider()

        redPenButton.target = self
        redPenButton.action = #selector(toggleRedPen)

        undoButton.target = self
        undoButton.action = #selector(undoAnnotation)
        undoButton.toolTip = loc("Undo last red pen stroke (⌘Z)", "마지막 빨간펜 획 되돌리기 (⌘Z)")

        clearButton.target = self
        clearButton.action = #selector(clearAnnotations)
        clearButton.toolTip = loc("Clear all red pen strokes on screen", "화면에 그린 빨간펜 표시 모두 지우기")

        pauseButton.target = self
        pauseButton.action = #selector(togglePause)

        stopButton.target = self
        stopButton.action = #selector(stop)

        let stack = NSStackView(views: [dot, statusLabel, timeLabel, sep1, redPenButton, undoButton, clearButton, sep2, pauseButton, stopButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.setCustomSpacing(6, after: dot)
        stack.setCustomSpacing(4, after: redPenButton)
        stack.setCustomSpacing(2, after: undoButton)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 15),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -11)
        ])

        panel.contentView = container
        container.layoutSubtreeIfNeeded()
        let size = container.fittingSize
        panel.setContentSize(NSSize(width: ceil(size.width), height: max(58, ceil(size.height))))
    }

    private func makeDivider() -> NSView {
        let divider = NSView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 22)
        ])
        return divider
    }

    private func placeAtBottomCenter() {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = panel.frame.size
        let frame = NSRect(x: visible.midX - size.width / 2,
                           y: visible.minY + 22,
                           width: size.width,
                           height: size.height)
        panel.setFrame(frame, display: false)
    }

    private func resizeToFitKeepingCenter() {
        container.layoutSubtreeIfNeeded()
        let size = container.fittingSize
        let newWidth = ceil(size.width)
        let newHeight = max(58, ceil(size.height))
        let old = panel.frame
        guard abs(old.width - newWidth) > 0.5 || abs(old.height - newHeight) > 0.5 else { return }
        let updated = NSRect(x: old.midX - newWidth / 2, y: old.minY, width: newWidth, height: newHeight)
        panel.setFrame(updated, display: true)
    }

    private func updateTime() {
        let reference = pausedAt ?? Date()
        let elapsed = max(0, reference.timeIntervalSince(startedAt) - pausedDuration)
        let totalSeconds = Int(elapsed.rounded(.down))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        timeLabel.stringValue = String(format: "%02d:%02d", minutes, seconds)
    }

    @objc private func toggleRedPen() {
        onToggleRedPen()
    }

    @objc private func undoAnnotation() {
        onUndoAnnotation()
    }

    @objc private func clearAnnotations() {
        onClearAnnotations()
    }

    @objc private func togglePause() {
        onPauseToggle()
    }

    @objc private func stop() {
        onStop()
    }
}

private final class RecordingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
