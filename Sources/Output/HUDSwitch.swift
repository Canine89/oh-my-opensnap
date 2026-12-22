import AppKit

/// HUD 안에서 쓰는 켬/끔 스위치: [스위치] [아이콘] 제목 [키캡]. 줄 전체가 눌린다.
/// 어두운 유리 위에서 시스템 체크박스는 꺼진 상태가 거의 보이지 않아 직접 그린다.
final class HUDSwitch: NSControl {
    private(set) var isOn: Bool
    private let title: String
    private let icon: NSImage?
    private let keyHint: String?
    private let onToggle: (Bool) -> Void

    private let track = CALayer()
    private let knob = CALayer()
    private var hovering = false { didSet { needsDisplay = true } }

    private static let trackSize = CGSize(width: 28, height: 16)
    private let titleFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private let keycapFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)

    init(title: String, symbol: String, keyHint: String?, isOn: Bool, onToggle: @escaping (Bool) -> Void) {
        self.title = title
        self.isOn = isOn
        self.keyHint = keyHint
        self.onToggle = onToggle
        let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [Brand.red.blended(withFraction: 0.25, of: .white) ?? Brand.red]))
        icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        super.init(frame: .zero)
        wantsLayer = true
        track.cornerRadius = Self.trackSize.height / 2
        track.borderWidth = 1
        track.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        knob.backgroundColor = NSColor.white.cgColor
        knob.cornerRadius = 6
        knob.shadowOpacity = 0.35
        knob.shadowRadius = 1.5
        knob.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(track)
        track.addSublayer(knob)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(title)
        applyState(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var allowsVibrancy: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        var width = Self.trackSize.width + 8 + titleSize.width
        if icon != nil { width += 18 }
        if let keycap = keycapSize { width += 7 + keycap.width }
        return NSSize(width: ceil(width), height: 20)
    }

    func toggle() {
        isOn.toggle()
        applyState(animated: true)
        onToggle(isOn)
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { toggle() }
    }

    override func accessibilityValue() -> Any? { isOn ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool { toggle(); return true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func layout() {
        super.layout()
        applyState(animated: false)
    }

    private func applyState(animated: Bool) {
        let size = Self.trackSize
        let trackFrame = CGRect(x: 0, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        let knobX = isOn ? size.width - 6 - 2 : 6 + 2
        let position = CGPoint(x: knobX, y: size.height / 2)
        let color = isOn ? Brand.red.cgColor : NSColor.white.withAlphaComponent(0.16).cgColor
        if animated {
            if !Motion.isReduced {
                knob.add(Motion.spring("position", from: knob.presentation()?.position ?? knob.position, to: position,
                                       duration: 0.28, bounce: 0.3), forKey: "motion.knob")
            }
            Motion.animate(track, "backgroundColor", to: color)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = trackFrame
        track.backgroundColor = color
        knob.bounds = CGRect(x: 0, y: 0, width: 12, height: 12)
        knob.position = position
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        var x = Self.trackSize.width + 8
        if let icon {
            let side = icon.size
            icon.draw(in: CGRect(x: x + (13 - side.width) / 2, y: (bounds.height - side.height) / 2,
                                 width: side.width, height: side.height))
            x += 18
        }
        let color = NSColor.white.withAlphaComponent(hovering ? 1 : 0.84)
        (title as NSString).draw(at: CGPoint(x: x, y: (bounds.height - titleSize.height) / 2),
                                 withAttributes: [.font: titleFont, .foregroundColor: color])
        x += titleSize.width + 7
        if let keyHint, let keycap = keycapSize {
            let chip = CGRect(x: x, y: (bounds.height - keycap.height) / 2, width: keycap.width, height: keycap.height)
            NSColor.white.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: chip, xRadius: 4.5, yRadius: 4.5).fill()
            let attributes: [NSAttributedString.Key: Any] = [.font: keycapFont, .foregroundColor: color]
            let size = (keyHint as NSString).size(withAttributes: attributes)
            (keyHint as NSString).draw(at: CGPoint(x: chip.midX - size.width / 2, y: chip.midY - size.height / 2),
                                       withAttributes: attributes)
        }
    }

    private var titleSize: NSSize { (title as NSString).size(withAttributes: [.font: titleFont]) }
    private var keycapSize: NSSize? {
        guard let keyHint else { return nil }
        let width = (keyHint as NSString).size(withAttributes: [.font: keycapFont]).width
        return NSSize(width: max(16, ceil(width) + 9), height: 16)
    }
}
