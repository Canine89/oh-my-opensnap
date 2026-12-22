import AppKit

/// 앱의 모든 떠 있는 HUD(선택 툴바·녹화 표시·썸네일·토스트)가 공유하는 표면.
/// 어둡게 물들인 Liquid Glass 한 장 + 같은 모서리로 결을 맞춘다. 내용은 유리 위에 서브뷰로 얹는다.
final class HUDSurfaceView: NSView {
    /// 배경을 잡고 끌면 창이 따라오게 할지 (녹화 HUD처럼 위치를 옮길 수 있는 경우).
    var movesWindowOnDrag = false
    /// 표면을 클릭했을 때 (드래그가 아닌 짧은 클릭).
    var onClick: (() -> Void)?
    /// 커서가 표면 위에 들어오고 나갈 때.
    var onHoverChanged: ((Bool) -> Void)?

    private let glass = NSGlassEffectView()
    private let scrim = NSView()
    private var mouseDownPoint: CGPoint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // HUD는 시스템 라이트/다크와 무관하게 항상 어두운 표면이다 — 흰 글자가 어떤 배경 위에서도 읽히게.
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true

        glass.style = .regular
        glass.cornerRadius = Brand.cornerRadius
        glass.tintColor = NSColor(srgbRed: 0.07, green: 0.075, blue: 0.09, alpha: 0.72)
        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)

        // HUD 창은 대부분 키 창이 아니라서 유리가 비활성(회색) 톤으로 그려진다 →
        // 밝은 화면 위에서도 흰 글자 대비가 유지되도록 어두운 막을 한 겹 덧댄다.
        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = NSColor(srgbRed: 0.05, green: 0.055, blue: 0.07, alpha: 0.5).cgColor
        scrim.layer?.cornerRadius = Brand.cornerRadius
        scrim.layer?.borderWidth = 1
        scrim.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        scrim.frame = bounds
        scrim.autoresizingMask = [.width, .height]
        addSubview(scrim)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { movesWindowOnDrag }

    /// 유리는 배경일 뿐이다 — 유리에 떨어진 클릭은 표면이 받아야 드래그·클릭 처리가 살아 있다.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === scrim || hit.isDescendant(of: glass) ? self : hit
    }

    override func resetCursorRects() {
        if movesWindowOnDrag {
            addCursorRect(bounds, cursor: .openHand)
        } else if onClick != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        guard onHoverChanged != nil else { return }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        if movesWindowOnDrag { super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil }
        guard let onClick, let down = mouseDownPoint else { return }
        let up = convert(event.locationInWindow, from: nil)
        if bounds.contains(up), hypot(up.x - down.x, up.y - down.y) < 4 {
            onClick()
        }
    }
}
