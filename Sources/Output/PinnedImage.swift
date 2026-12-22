import AppKit

/// 캡처를 다른 앱 위에 띄워 두는 고정 이미지. 보면서 따라 쓰거나 비교할 때 쓴다.
/// 끌어서 이동 · 스크롤/핀치로 크기 · 더블클릭 또는 Esc로 닫기 · 우클릭 메뉴.
@MainActor
final class PinnedImage: NSObject {
    private static var pins: [PinnedImage] = []
    static var count: Int { pins.count }

    private let panel: PinnedPanel
    private let view: PinnedImageView
    private let baseSize: CGSize
    private let captureScale: CGFloat

    /// `scale`은 캡처의 Retina 배율 — 화면에서 보던 크기 그대로 띄우는 데 쓴다.
    static func pin(_ image: CGImage, scale: CGFloat, near point: CGPoint? = nil) {
        let pin = PinnedImage(image: image, scale: scale, near: point)
        pins.append(pin)
        pin.show()
    }

    static func closeAll() {
        pins.forEach { $0.close() }
    }

    private init(image: CGImage, scale: CGFloat, near point: CGPoint?) {
        let screen = point.flatMap { p in NSScreen.screens.first { $0.frame.contains(p) } } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let natural = CGSize(width: CGFloat(image.width) / max(scale, 1), height: CGFloat(image.height) / max(scale, 1))
        // 화면을 덮지 않도록 가로·세로 60% 안으로만 줄인다(작은 캡처는 원래 크기 그대로).
        let fit = min(1, visible.width * 0.6 / natural.width, visible.height * 0.6 / natural.height)
        baseSize = CGSize(width: max(24, natural.width * fit), height: max(24, natural.height * fit))
        // 여러 장을 고정해도 완전히 겹치지 않게 조금씩 비껴 놓는다.
        let shift = CGFloat(Self.pins.count % 6) * 26
        let frame = CGRect(x: visible.midX - baseSize.width / 2 + shift, y: visible.midY - baseSize.height / 2 - shift,
                           width: baseSize.width, height: baseSize.height)

        captureScale = scale
        view = PinnedImageView(image: image, frame: CGRect(origin: .zero, size: frame.size))
        panel = PinnedPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = view
        panel.onCancel = { [weak self] in self?.close() }
        view.onClose = { [weak self] in self?.close() }
        view.onZoom = { [weak self] factor in self?.zoom(by: factor) }
        view.menu = buildMenu()
    }

    private func show() {
        panel.orderFrontRegardless()
        Motion.popIn(view, scale: 0.86, dy: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.panel.invalidateShadow() }
    }

    private func close() {
        guard Self.pins.contains(where: { $0 === self }) else { return }
        Self.pins.removeAll { $0 === self }
        let panel = panel
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                panel.contentView = nil
                panel.close()
            }
        })
    }

    /// 가운데를 유지한 채 크기를 바꾼다. 비율은 항상 원본 그대로.
    private func zoom(by factor: CGFloat) {
        let old = panel.frame
        let limit = (panel.screen ?? NSScreen.main)?.frame.width ?? 2560
        let minimum = max(0.05, 48 / max(baseSize.width, baseSize.height))
        let maximum = max(minimum, limit * 1.5 / baseSize.width)
        let ratio = min(max(old.width / baseSize.width * factor, minimum), maximum)
        let size = CGSize(width: baseSize.width * ratio, height: baseSize.height * ratio)
        panel.setFrame(CGRect(x: old.midX - size.width / 2, y: old.midY - size.height / 2,
                              width: size.width, height: size.height), display: true)
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, tag: Int = 0) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = tag
            menu.addItem(item)
        }
        add(loc("Copy to Clipboard", "클립보드에 복사"), #selector(copyImage))
        add(loc("Original Size", "원래 크기로"), #selector(resetSize))
        menu.addItem(.separator())
        for percent in [100, 75, 50] {
            add(loc("Opacity \(percent)%", "불투명도 \(percent)%"), #selector(setOpacity(_:)), tag: percent)
        }
        menu.addItem(.separator())
        add(loc("Close", "닫기"), #selector(closeFromMenu))
        add(loc("Close All Pinned Images", "고정한 이미지 모두 닫기"), #selector(closeAllFromMenu))
        return menu
    }

    @objc private func copyImage() {
        guard let png = PNGEncoding.data(from: view.image, scale: captureScale) else { return }
        CaptureOutput.copyToClipboard(pngData: png)
    }
    @objc private func resetSize() { zoom(by: baseSize.width / panel.frame.width) }
    @objc private func setOpacity(_ sender: NSMenuItem) { panel.alphaValue = CGFloat(sender.tag) / 100 }
    @objc private func closeFromMenu() { close() }
    @objc private func closeAllFromMenu() { Self.closeAll() }
}

private final class PinnedPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() } else { super.keyDown(with: event) }
    }
}

private final class PinnedImageView: NSView {
    let image: CGImage
    var onClose: (() -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    private let photo = CALayer()
    private var closeButton: HUDIconButton?

    init(image: CGImage, frame: CGRect) {
        self.image = image
        super.init(frame: frame)
        wantsLayer = true
        photo.contents = image
        photo.contentsGravity = .resize
        photo.minificationFilter = .trilinear
        photo.cornerRadius = Brand.innerCornerRadius
        photo.cornerCurve = .continuous
        photo.masksToBounds = true
        photo.borderWidth = 1
        photo.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        layer?.addSublayer(photo)

        let close = HUDIconButton(symbol: "xmark", tip: loc("Close (Esc · double-click)", "닫기 (Esc · 더블클릭)"),
                                  side: 24, pointSize: 10, filled: true) { [weak self] in self?.onClose?() }
        close.alphaValue = 0
        addSubview(close)
        closeButton = close
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            close.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6)
        ])
        toolTip = loc("Drag to move · scroll to resize · double-click to close", "끌어서 이동 · 스크롤로 크기 조절 · 더블클릭으로 닫기")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 더블클릭을 직접 구분해야 하므로 창 끌기는 mouseDown에서 시작한다.
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        photo.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { closeButton?.animator().alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { closeButton?.animator().alphaValue = 0 }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onClose?(); return }
        window?.makeKey()                 // Esc를 받을 수 있게
        window?.performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.004 : event.scrollingDeltaY * 0.04
        if delta != 0 { onZoom?(exp(delta)) }
    }

    override func magnify(with event: NSEvent) { onZoom?(1 + event.magnification) }
}
