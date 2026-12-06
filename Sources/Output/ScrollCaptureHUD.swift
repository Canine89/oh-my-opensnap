import AppKit

/// 스크롤 캡처 진행 중 떠 있는 제어 + 실시간 미리보기 HUD.
/// 캡처 영역 옆에 배치되어 사용자가 아래로 스크롤할 때 이어 붙는 결과를 바로 확인하고
/// 자동 스크롤 전환 · 완료 · 취소를 제어할 수 있다.
@MainActor
final class ScrollCaptureHUD {
    private let panel: ScrollCapturePanel
    private let container: HUDSurfaceView
    private let titleLabel = NSTextField(labelWithString: loc("Scroll Capture", "스크롤 캡처"))
    private let sizeLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let previewFrame = NSView()
    private let previewImageView = NSImageView()
    private let autoScrollButton: HUDButton
    private let finishButton: HUDButton
    private let cancelButton: HUDButton

    private var onToggleAutoScroll: (() -> Void)?
    private var onFinish: (() -> Void)?
    private var onCancel: (() -> Void)?

    /// 자동 스크롤 커서 배치가 HUD 위를 피할 수 있도록 현재 패널의 AppKit 화면 프레임을 노출한다.
    var frameInScreen: CGRect { panel.frame }

    private static let panelWidth: CGFloat = 292
    private static let previewHeight: CGFloat = 216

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

        container = HUDSurfaceView(frame: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 360))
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
                preview: CGImage?,
                hint: String,
                isAutoScrolling: Bool,
                isWarning: Bool = false) {
        sizeLabel.stringValue = "\(pixelWidth) × \(pixelHeight) px"
        statusLabel.stringValue = hint
        statusLabel.textColor = isWarning ? .systemOrange : NSColor.white.withAlphaComponent(0.75)
        if let preview {
            previewImageView.image = NSImage(cgImage: preview,
                                             size: NSSize(width: preview.width, height: preview.height))
        }
        autoScrollButton.title = isAutoScrolling ? loc("Stop Auto", "자동 중지") : loc("Auto Scroll", "자동 스크롤")
    }

    func updatePreview(_ preview: CGImage) {
        previewImageView.image = NSImage(cgImage: preview,
                                         size: NSSize(width: preview.width, height: preview.height))
    }

    func setFinishing() {
        finishButton.isEnabled = false
        autoScrollButton.isEnabled = false
        cancelButton.isEnabled = false
        statusLabel.stringValue = loc("Stitching image…", "이미지 합성 중…")
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.75)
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
        let icon = NSImageView()
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        icon.image = NSImage(systemSymbolName: "arrow.up.and.down.text.horizontal", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        icon.contentTintColor = Brand.red
        icon.setContentHuggingPriority(.required, for: .horizontal)

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        sizeLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        sizeLabel.alignment = .right

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let header = NSStackView(views: [icon, titleLabel, spacer, sizeLabel])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false

        previewFrame.wantsLayer = true
        previewFrame.layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.82).cgColor
        previewFrame.layer?.cornerRadius = Brand.innerCornerRadius
        previewFrame.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        previewFrame.layer?.borderWidth = 1
        previewFrame.translatesAutoresizingMaskIntoConstraints = false

        previewImageView.imageScaling = .scaleProportionallyUpOrDown
        previewImageView.imageAlignment = .alignCenter
        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        previewFrame.addSubview(previewImageView)

        statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        statusLabel.alignment = .center
        statusLabel.maximumNumberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        autoScrollButton.target = self
        autoScrollButton.action = #selector(toggleAutoScrollAction)
        autoScrollButton.toolTip = loc("Automatically scroll down until the page ends (A)", "페이지 끝까지 자동으로 스크롤 (A)")

        finishButton.target = self
        finishButton.action = #selector(finishAction)
        finishButton.toolTip = loc("Finish and save the stitched image (⏎)", "이어 붙인 이미지 저장 및 복사 (⏎)")

        cancelButton.target = self
        cancelButton.action = #selector(cancelAction)
        cancelButton.toolTip = loc("Cancel scroll capture (Esc)", "스크롤 캡처 취소 (Esc)")

        let topActions = NSStackView(views: [autoScrollButton, finishButton])
        topActions.orientation = .horizontal
        topActions.distribution = .fillEqually
        topActions.spacing = 8
        topActions.translatesAutoresizingMaskIntoConstraints = false

        let cancelRow = NSStackView(views: [cancelButton])
        cancelRow.orientation = .horizontal
        cancelRow.alignment = .centerY
        cancelRow.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(header)
        container.addSubview(previewFrame)
        container.addSubview(statusLabel)
        container.addSubview(topActions)
        container.addSubview(cancelRow)

        let pad: CGFloat = 12
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -pad),

            previewFrame.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            previewFrame.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            previewFrame.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -pad),
            previewFrame.heightAnchor.constraint(equalToConstant: Self.previewHeight),

            previewImageView.topAnchor.constraint(equalTo: previewFrame.topAnchor, constant: 6),
            previewImageView.bottomAnchor.constraint(equalTo: previewFrame.bottomAnchor, constant: -6),
            previewImageView.leadingAnchor.constraint(equalTo: previewFrame.leadingAnchor, constant: 6),
            previewImageView.trailingAnchor.constraint(equalTo: previewFrame.trailingAnchor, constant: -6),

            statusLabel.topAnchor.constraint(equalTo: previewFrame.bottomAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            statusLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -pad),

            topActions.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 10),
            topActions.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            topActions.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -pad),

            cancelRow.topAnchor.constraint(equalTo: topActions.bottomAnchor, constant: 4),
            cancelRow.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            cancelRow.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),

            container.widthAnchor.constraint(equalToConstant: Self.panelWidth)
        ])

        panel.contentView = container
        container.layoutSubtreeIfNeeded()
        let size = container.fittingSize
        panel.setContentSize(NSSize(width: max(Self.panelWidth, ceil(size.width)), height: ceil(size.height)))
    }

    private func place(near anchor: CGRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = panel.frame.size
        let gap: CGFloat = 14

        // 캡처 영역의 오른쪽 → 왼쪽 → 우하단 안쪽 순서로 본문을 덜 가리는 자리를 고른다.
        let x: CGFloat
        if anchor.maxX + gap + size.width <= visible.maxX - gap {
            x = anchor.maxX + gap
        } else if anchor.minX - gap - size.width >= visible.minX + gap {
            x = anchor.minX - gap - size.width
        } else {
            x = visible.maxX - size.width - gap
        }
        var y = anchor.midY - size.height / 2
        y = min(max(y, visible.minY + gap), visible.maxY - size.height - gap)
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
