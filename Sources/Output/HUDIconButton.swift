import AppKit

/// 어두운 표면 위에 얹는 아이콘 단추. 썸네일 위 빠른 동작(복사·고정·삭제 등)에 쓴다.
final class HUDIconButton: NSButton {
    private let baseColor: NSColor
    private let hoverColor: NSColor
    private var onPress: (() -> Void)?
    private var hovering = false {
        didSet { if hovering != oldValue { refresh() } }
    }

    init(symbol: String, tip: String, side: CGFloat = 28, pointSize: CGFloat = 12.5,
         filled: Bool = false, destructive: Bool = false, onPress: @escaping () -> Void) {
        baseColor = filled ? NSColor(white: 0.08, alpha: 0.72) : .clear
        hoverColor = destructive ? Brand.red : NSColor.white.withAlphaComponent(0.22)
        self.onPress = onPress
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        title = ""
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
        imagePosition = .imageOnly
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(config)
        contentTintColor = .white
        toolTip = tip
        setAccessibilityLabel(tip)
        target = self
        action = #selector(pressed)
        wantsLayer = true
        layer?.cornerRadius = side / 2
        layer?.backgroundColor = baseColor.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var allowsVibrancy: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { Motion.setPressed(isHighlighted, on: self, scale: 0.86) } }
    }

    override var isEnabled: Bool {
        didSet { contentTintColor = NSColor.white.withAlphaComponent(isEnabled ? 1 : 0.35) }
    }

    /// 누른 결과를 그 자리에서 알려 준다(복사 → 체크). 잠시 뒤 원래 아이콘으로 돌아온다.
    func confirm(symbol: String = "checkmark") {
        let original = image
        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .bold)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)?.withSymbolConfiguration(config)
        if let layer, !Motion.isReduced {
            layer.add(Motion.spring("transform", from: Motion.centered(scale: 0.7, in: layer), to: CATransform3DIdentity,
                                    duration: 0.3, bounce: 0.45), forKey: "motion.confirm")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in self?.image = original }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    private func refresh() {
        guard let layer else { return }
        Motion.animate(layer, "backgroundColor", to: (hovering && isEnabled ? hoverColor : baseColor).cgColor)
    }

    @objc private func pressed() { onPress?() }
}
