import AppKit

/// 스크롤 캡처 진행 중 떠 있는 컴팩트 제어 HUD.
/// 캡처 영역을 가리지 않도록 작고 안정적인 컨트롤 바 형태로 현재 픽셀 크기·진행 상태와
/// 자동 스크롤 전환 · 완료 · 취소를 제공한다.
@MainActor
final class ScrollCaptureHUD {
    private let panel: ScrollCapturePanel
    private let container: HUDSurfaceView
    private let statusDot = NSView()
    private let titleLabel = NSTextField(labelWithString: loc("Scroll Capture", "스크롤 캡처"))
    private let sizeLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let autoScrollButton: HUDButton
    private let finishButton: HUDButton
    private let cancelButton: HUDButton

    private var onToggleAutoScroll: (() -> Void)?
    private var onFinish: (() -> Void)?
    private var onCancel: (() -> Void)?

    /// 자동 스크롤 커서 배치가 HUD 위를 피할 수 있도록 현재 패널의 AppKit 화면 프레임을 노출한다.
    var frameInScreen: CGRect { panel.frame }

    private static let minimumWidth: CGFloat = 356

    init(anchorScreenRect: CGRect,
         onToggleAutoScroll: @escaping () -> Void,
         onFinish: @escaping () -> Void,
         onCancel: @escaping () -> Void) {
        self.onToggleAutoScroll = onToggleAutoScroll
        self.onFinish = onFinish
        self.onCancel = onCancel

        autoScrollButton = HUDButton(title: loc("Auto Scroll", "자동 스크롤"),
                                     role: .secondary,
                                     symbol: "arrow.down.circle",
                                     keyHint: "A")
        finishButton = HUDButton(title: loc("Done", "완료"),
                                 role: .primary,
                                 symbol: "checkmark",
                                 keyHint: "⏎")
        cancelButton = HUDButton(title: loc("Cancel", "취소"),
                                 role: .tertiary,
                                 symbol: nil,
                                 keyHint: "Esc")

        container = HUDSurfaceView(frame: NSRect(x: 0, y: 0, width: Self.minimumWidth, height: 112))
        panel = ScrollCapturePanel(contentRect: container.frame,
                                   styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered,
                                   defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.sharingType = .none
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        container.movesWindowOnDrag = true

        buildContent()
        place(near: anchorScreenRect)
    }

    func show() {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            panel.animator().alphaValue = 1
        }
    }

    func update(pixelWidth: Int,
                pixelHeight: Int,
                hint: String,
                isAutoScrolling: Bool,
                isReachedEnd: Bool = false,
                isWarning: Bool = false) {
        titleLabel.stringValue = isAutoScrolling
            ? loc("Auto Scrolling", "자동 스크롤 중")
            : (isReachedEnd ? loc("Ready to Save", "캡처 완료 대기") : loc("Scroll Capture", "스크롤 캡처"))
        sizeLabel.stringValue = "\(pixelWidth) × \(pixelHeight) px"
        statusLabel.stringValue = hint
        statusLabel.textColor = isWarning ? .systemOrange : NSColor.white.withAlphaComponent(0.76)

        if isWarning {
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        } else if isReachedEnd {
            statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        } else if isAutoScrolling {
            statusDot.layer?.backgroundColor = Brand.red.cgColor
        } else {
            statusDot.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.65).cgColor
        }

        autoScrollButton.title = isAutoScrolling ? loc("Stop Auto", "자동 중지") : loc("Auto Scroll", "자동 스크롤")
    }

    func setFinishing() {
        finishButton.isEnabled = false
        autoScrollButton.isEnabled = false
        cancelButton.isEnabled = false
        titleLabel.stringValue = loc("Saving…", "저장 중…")
        statusLabel.stringValue = loc("Stitching final image…", "최종 이미지 합성 중…")
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.76)
    }

    func dismiss() {
        onToggleAutoScroll = nil
        onFinish = nil
        onCancel = nil
        panel.onKey = nil
        panel.contentView = nil
        panel.close()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        guard mods.isEmpty else { return false }
        switch event.keyCode {
        case 53: onCancel?(); return true            // Esc
        case 36, 76: onFinish?(); return true        // Return / Enter
        default: break
        }
        if event.charactersIgnoringModifiers?.lowercased() == "a" {
            onToggleAutoScroll?()
            return true
        }
        return false
    }

    private func buildContent() {
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.layer?.backgroundColor = Brand.red.cgColor

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        sizeLabel.textColor = NSColor.white.withAlphaComponent(0.88)
        sizeLabel.alignment = .right
        sizeLabel.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let header = NSStackView(views: [statusDot, titleLabel, spacer, sizeLabel])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 7
        header.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.76)
        statusLabel.alignment = .left
        statusLabel.maximumNumberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor

        autoScrollButton.target = self
        autoScrollButton.action = #selector(toggleAutoScrollAction)
        autoScrollButton.toolTip = loc("Automatically scroll down until the page ends (A)", "페이지 끝까지 자동으로 스크롤 (A)")

        finishButton.target = self
        finishButton.action = #selector(finishAction)
        finishButton.toolTip = loc("Finish and save the stitched image (⏎)", "이어 붙인 이미지 저장 및 복사 (⏎)")

        cancelButton.target = self
        cancelButton.action = #selector(cancelAction)
        cancelButton.toolTip = loc("Cancel scroll capture (Esc)", "스크롤 캡처 취소 (Esc)")
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)

        let actions = NSStackView(views: [autoScrollButton, finishButton, cancelButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8
        actions.setCustomSpacing(6, after: finishButton)
        actions.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(header)
        container.addSubview(statusLabel)
        container.addSubview(divider)
        container.addSubview(actions)

        let pad: CGFloat = 12
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9),

            header.topAnchor.constraint(equalTo: container.topAnchor, constant: 11),
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad + 2),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -(pad + 2)),

            statusLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 5),
            statusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad + 2),
            statusLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -(pad + 2)),

            divider.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 9),
            divider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            divider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -pad),
            divider.heightAnchor.constraint(equalToConstant: 1),

            actions.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 10),
            actions.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            actions.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -pad),
            actions.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -11),

            container.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumWidth)
        ])

        panel.contentView = container
        container.layoutSubtreeIfNeeded()
        let size = container.fittingSize
        panel.setContentSize(NSSize(width: max(Self.minimumWidth, ceil(size.width)), height: ceil(size.height)))
    }

    private func place(near anchor: CGRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = panel.frame.size
        let gap: CGFloat = 16

        // 캡처 영역 아래 중앙 → 위 중앙 → 안쪽 하단 중앙 순서로 녹화 HUD와 같은 익숙한 자리에 둔다.
        var x = anchor.midX - size.width / 2
        let y: CGFloat
        if anchor.minY - gap - size.height >= visible.minY + gap {
            y = anchor.minY - gap - size.height
        } else if anchor.maxY + gap + size.height <= visible.maxY - gap {
            y = anchor.maxY + gap
        } else {
            y = visible.minY + 22
        }
        x = min(max(x, visible.minX + gap), visible.maxX - size.width - gap)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: false)
    }

    @objc private func toggleAutoScrollAction() { onToggleAutoScroll?() }
    @objc private func finishAction() { onFinish?() }
    @objc private func cancelAction() { onCancel?() }
}

private final class ScrollCapturePanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true {
            super.keyDown(with: event)
        }
    }
}
