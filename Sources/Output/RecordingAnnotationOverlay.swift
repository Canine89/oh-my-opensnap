import AppKit

/// 동영상 녹화 중 녹화 영역 위에 빨간펜으로 직접 판서(자유 그리기)할 수 있는 투명 오버레이.
/// - `sharingType = .readOnly`로 두어 화면에 그린 빨간펜 선이 녹화 영상에 실시간으로 함께 담긴다.
/// - 그리기 ON(`isDrawingEnabled = true`): 녹화 영역에서 마우스 드래그로 자유롭게 빨간펜을 그린다.
/// - 그리기 OFF(`isDrawingEnabled = false`): `ignoresMouseEvents = true`로 마우스 클릭·스크롤을 아래 앱에 통과시키되,
///   이미 그려 둔 빨간펜 표시는 지우기 전까지 화면과 영상에 그대로 유지한다.
@MainActor
final class RecordingAnnotationOverlay {
    /// macOS WindowServer는 완전 투명(alpha == 0) 창 픽셀에서 마우스 이벤트를 아래 창으로 통과시킨다.
    /// 그리기 ON 동안 1/255 이상(~0.005)의 극미세 알파로 채워 시각적 변화 없이 클릭·드래그를 확실히 받는다.
    static let activeHitAlpha: CGFloat = 0.005

    private let panel: RecordingAnnotationPanel
    private let canvas: RecordingAnnotationCanvasView

    var onStrokesChanged: ((Bool) -> Void)? {
        didSet { canvas.onStrokesChanged = onStrokesChanged }
    }
    var onRequestDisableDrawing: (() -> Void)?

    var isDrawingEnabled: Bool = false {
        didSet {
            guard oldValue != isDrawingEnabled else { return }
            canvas.isDrawingEnabled = isDrawingEnabled
            panel.ignoresMouseEvents = !isDrawingEnabled
            panel.backgroundColor = isDrawingEnabled
                ? NSColor(white: 0, alpha: Self.activeHitAlpha)
                : .clear
            canvas.needsDisplay = true
            if isDrawingEnabled {
                panel.orderFrontRegardless()
            }
            panel.invalidateCursorRects(for: canvas)
        }
    }

    var hasStrokes: Bool { canvas.hasStrokes }
    var strokeCount: Int { canvas.strokeCount }

    init?(displayID: CGDirectDisplayID, captureRect: CGRect, initialDrawingEnabled: Bool = false) {
        guard let screen = ScreenGeometry.screen(for: displayID) else { return nil }
        let clamped = captureRect.integral.intersection(CGRect(origin: .zero, size: screen.frame.size))
        guard clamped.width >= 2, clamped.height >= 2 else { return nil }

        let appKitRect = NSRect(x: screen.frame.minX + clamped.minX,
                                y: screen.frame.maxY - clamped.maxY,
                                width: clamped.width,
                                height: clamped.height)

        panel = RecordingAnnotationPanel(contentRect: appKitRect,
                                         styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered,
                                         defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // RecordingRegionOverlay(.screenSaver) 위, RecordingHUD(.screenSaver + 2) 아래에 배치.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // 영상에 빨간펜 판서가 실시간으로 녹화되도록 공유를 허용한다.
        panel.sharingType = .readOnly

        canvas = RecordingAnnotationCanvasView(frame: NSRect(origin: .zero, size: appKitRect.size))
        panel.contentView = canvas

        self.isDrawingEnabled = initialDrawingEnabled
        canvas.isDrawingEnabled = initialDrawingEnabled
        panel.ignoresMouseEvents = !initialDrawingEnabled
        panel.backgroundColor = initialDrawingEnabled
            ? NSColor(white: 0, alpha: Self.activeHitAlpha)
            : .clear

        panel.onKey = { [weak self] event in
            self?.handleKey(event) ?? false
        }
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func undoLastStroke() {
        canvas.undoLastStroke()
    }

    func clearAllStrokes() {
        canvas.clearAllStrokes()
    }

    func dismiss() {
        onStrokesChanged = nil
        onRequestDisableDrawing = nil
        panel.onKey = nil
        canvas.clearAllStrokes()
        panel.contentView = nil
        panel.close()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard isDrawingEnabled else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
            undoLastStroke()
            return true
        }
        guard mods.isEmpty else { return false }
        switch event.keyCode {
        case 53: // Esc → 그리기 모드만 끄고 아래 앱 조작으로 복귀
            onRequestDisableDrawing?()
            return true
        case 51, 117: // Backspace / Forward Delete → 전체 지우기
            clearAllStrokes()
            return true
        default:
            return false
        }
    }
}

final class RecordingAnnotationCanvasView: NSView {
    struct Stroke {
        var points: [CGPoint]
        var color: NSColor
        var width: CGFloat
    }

    var strokeColor: NSColor = Brand.red
    var strokeWidth: CGFloat = 4.0
    var isDrawingEnabled: Bool = false {
        didSet {
            if !isDrawingEnabled { commitActiveStroke() }
            window?.invalidateCursorRects(for: self)
        }
    }
    var onStrokesChanged: ((Bool) -> Void)?

    private(set) var strokes: [Stroke] = []
    private var activePoints: [CGPoint] = []

    var hasStrokes: Bool { !strokes.isEmpty }
    var strokeCount: Int { strokes.count }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isDrawingEnabled
    }

    override func resetCursorRects() {
        if isDrawingEnabled {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    func undoLastStroke() {
        guard !strokes.isEmpty else { return }
        strokes.removeLast()
        onStrokesChanged?(hasStrokes)
        needsDisplay = true
    }

    func clearAllStrokes() {
        guard !strokes.isEmpty || !activePoints.isEmpty else { return }
        strokes.removeAll()
        activePoints.removeAll()
        onStrokesChanged?(false)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isDrawingEnabled else { return }
        window?.makeKey()
        window?.makeFirstResponder(self)
        let point = clamp(convert(event.locationInWindow, from: nil))
        activePoints = [point]
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDrawingEnabled, let last = activePoints.last else { return }
        let point = clamp(convert(event.locationInWindow, from: nil))
        if hypot(point.x - last.x, point.y - last.y) >= 1.5 {
            activePoints.append(point)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDrawingEnabled, !activePoints.isEmpty else { return }
        let endPoint = clamp(convert(event.locationInWindow, from: nil))
        if let last = activePoints.last, hypot(endPoint.x - last.x, endPoint.y - last.y) >= 1.0 {
            activePoints.append(endPoint)
        }
        commitActiveStroke()
    }

    private func commitActiveStroke() {
        guard !activePoints.isEmpty else { return }
        strokes.append(Stroke(points: activePoints, color: strokeColor, width: strokeWidth))
        activePoints.removeAll()
        onStrokesChanged?(true)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // .copy 블렌드로 채워야 반복 리드로우 시 미세 알파가 누적되지 않는다.
        let bg = isDrawingEnabled
            ? NSColor(white: 0, alpha: RecordingAnnotationOverlay.activeHitAlpha)
            : NSColor.clear
        bg.setFill()
        dirtyRect.fill(using: .copy)

        for stroke in strokes {
            Self.drawStroke(stroke.points, color: stroke.color, width: stroke.width)
        }
        if !activePoints.isEmpty {
            Self.drawStroke(activePoints, color: strokeColor, width: strokeWidth)
        }
    }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, point.x), bounds.width),
                y: min(max(0, point.y), bounds.height))
    }

    /// 2차 베지에 중간점 보간으로 부드러운 빨간펜 획을 그린다.
    private static func drawStroke(_ points: [CGPoint], color: NSColor, width: CGFloat) {
        guard let first = points.first else { return }
        let strokeW = max(1.5, width)
        color.setStroke()
        color.setFill()
        if points.count == 1 {
            let r = max(2, strokeW / 2)
            NSBezierPath(ovalIn: CGRect(x: first.x - r, y: first.y - r, width: r * 2, height: r * 2)).fill()
            return
        }
        let path = NSBezierPath()
        path.lineWidth = strokeW
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.move(to: first)
        if points.count == 2 {
            path.line(to: points[1])
        } else {
            var current = first
            for i in 1..<(points.count - 1) {
                let p = points[i]
                let next = points[i + 1]
                let mid = CGPoint(x: (p.x + next.x) * 0.5, y: (p.y + next.y) * 0.5)
                let cp1 = CGPoint(x: current.x + (p.x - current.x) * (2.0 / 3.0),
                                  y: current.y + (p.y - current.y) * (2.0 / 3.0))
                let cp2 = CGPoint(x: mid.x + (p.x - mid.x) * (2.0 / 3.0),
                                  y: mid.y + (p.y - mid.y) * (2.0 / 3.0))
                path.curve(to: mid, controlPoint1: cp1, controlPoint2: cp2)
                current = mid
            }
            path.line(to: points[points.count - 1])
        }
        path.stroke()
    }
}

private final class RecordingAnnotationPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true {
            super.keyDown(with: event)
        }
    }
}
