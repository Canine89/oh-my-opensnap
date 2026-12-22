import AppKit
import ApplicationServices
import ScreenCaptureKit

/// 디밍 + 크로스헤어 + 확대경(루페) + 선택 사각형 + 윈도우 하이라이트를 그리는 뷰.
/// `isFlipped == true`라 좌상단 기준 point 좌표를 쓴다(픽셀 좌표와 동일 방향).
///
/// 인터랙션 분기:
/// - 호버(버튼 안 누름): 커서 아래 윈도우를 자동 감지해 두 구역 중 하나를 하이라이트.
///   헤더(타이틀바·툴바·탭·주소표시줄) 위면 창 전체, 본문 위면 본문만 선택한다.
///   구역 경계는 창 구조로만 정하며 커서가 창에 들어온 위치와 무관하다.
/// - 클릭/드래그로 영역 선택 → 조정 단계로 진입(점선 테두리 + 핸들 8개)
/// - 조정 단계: 핸들 드래그로 크기 조절(루페 표시), 내부 드래그로 이동,
///   방향키로 1px 이동(⇧ 10px, ⌥ 크기 조절), 바깥 드래그로 새 선택, ⏎(Return)/더블클릭으로 캡처 확정
final class OverlayView: NSView {

    /// 창 하나의 헤더/본문 경계. 창 구조 측정이 끝나면 `isPrecise`가 true가 된다.
    private struct HoverCache {
        let windowID: CGWindowID
        let globalFrame: CGRect
        let localFullRect: CGRect
        let localContentRect: CGRect
        let isPrecise: Bool

        /// 본문 위의 헤더 띠. 경계를 못 나눴으면 높이 0.
        var localHeaderRect: CGRect {
            CGRect(x: localFullRect.minX,
                   y: localFullRect.minY,
                   width: localFullRect.width,
                   height: max(0, localContentRect.minY - localFullRect.minY))
        }
    }

    struct WindowSelection {
        let window: SCWindow
        let rect: CGRect
        /// 디스플레이 안으로 잘린 창 전체 영역(화면에 보이는 부분). 구역 판별·표시용.
        let fullRect: CGRect
        /// 디스플레이에 잘리지 않은 창 프레임. 창 단독 캡처 이미지에서 오프셋을 계산할 때 쓴다.
        let windowFrame: CGRect
        let displayID: CGDirectDisplayID
    }

    // OverlayController가 주입
    var scale: CGFloat = 1
    var displayID: CGDirectDisplayID = 0
    var cgOrigin: CGPoint = .zero          // 이 디스플레이의 CG 전역 좌상단 원점(point)
    /// 캡처 모드 진입 순간의 정지 화면. 있으면 루페도 라이브 스트림 대신 여기서 샘플링해
    /// 배경(정지)과 확대경(라이브)이 서로 다른 프레임을 보여 주는 일이 없게 한다.
    var frozenImage: CGImage?
    weak var provider: DisplayStreamProvider?
    weak var hitTester: WindowHitTester?
    var onFinish: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    var onWindowCapture: ((WindowSelection) -> Void)?
    /// 선택이 조정(확정 대기) 단계로 처음 들어갈 때 호출 —
    /// 컨트롤러가 커서를 되살리고 워치독을 해제하는 데 쓴다.
    var onAdjustingStarted: (() -> Void)?
    /// 이 뷰에서 새 선택이 시작될 때 호출 —
    /// 컨트롤러가 다른 디스플레이의 진행 중 선택을 비활성화한다.
    var onSelectionActivity: (() -> Void)?
    /// 조정 단계에서 크기 조절/이동이 끝날 때마다 호출 — 컨트롤러가 선택 HUD 위치를 따라 옮긴다.
    var onSelectionChanged: ((CGRect) -> Void)?
    /// ⏎/더블클릭 확정 허용 여부. 선택 HUD가 결정을 맡는 모드에선 꺼서 이중 확정을 막는다.
    var confirmEnabled = true
    /// 조정 단계 안내 문구. 확정 방식(⏎ vs 선택 HUD)이 모드마다 달라 컨트롤러가 채운다.
    var adjustingHint: [HintItem] = HintItem.adjusting(actions: [HintItem("⏎", loc("capture", "캡처"))])
    private let idleHint: [HintItem] = [
        HintItem(loc("Drag", "드래그"), loc("select an area", "영역 선택")),
        HintItem(loc("Click", "클릭"), loc("capture a window", "창 캡처")),
        HintItem("C", loc("copy color", "색상 복사")),
        HintItem("Esc", loc("cancel", "취소"))
    ]

    /// 화면 안내 한 토막: 키캡(또는 동작) + 설명.
    struct HintItem {
        let key: String
        let label: String

        init(_ key: String, _ label: String) {
            self.key = key
            self.label = label
        }

        static func adjusting(actions: [HintItem]) -> [HintItem] {
            [HintItem("← ↑ ↓ →", loc("move 1px", "1px 이동")), HintItem("⌥", loc("resize", "크기 조절"))]
                + actions + [HintItem("Esc", loc("cancel", "취소"))]
        }
    }

    // MARK: 상태 기계
    /// 크기 조절 핸들 8개. 배열 순서가 히트 테스트 우선순위라 코너가 변 중앙보다 먼저다.
    private enum Handle: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right

        var cursor: NSCursor {
            switch self {
            case .topLeft: return .frameResize(position: .topLeft, directions: .all)
            case .topRight: return .frameResize(position: .topRight, directions: .all)
            case .bottomLeft: return .frameResize(position: .bottomLeft, directions: .all)
            case .bottomRight: return .frameResize(position: .bottomRight, directions: .all)
            case .top: return .frameResize(position: .top, directions: .all)
            case .bottom: return .frameResize(position: .bottom, directions: .all)
            case .left: return .frameResize(position: .left, directions: .all)
            case .right: return .frameResize(position: .right, directions: .all)
            }
        }
    }

    private enum Phase {
        case idle               // 호버 — 윈도우 하이라이트
        case selecting          // 첫 드래그로 사각형 그리는 중
        case adjusting          // 선택 확정 대기 — 점선 + 핸들, ⏎/더블클릭으로 캡처
        case resizing(Handle)   // 핸들 드래그로 크기 조절 중 (루페 표시)
        case moving             // 선택 영역 내부 드래그로 이동 중
    }

    private var phase: Phase = .idle
    /// 조정 단계(핸들 드래그/이동 포함) 여부 — 점선·핸들·짙은 디밍을 그릴지 결정.
    private var selectionLocked: Bool {
        switch phase {
        case .adjusting, .resizing, .moving: return true
        case .idle, .selecting: return false
        }
    }

    private var cursor: CGPoint = .zero
    private var dragStart: CGPoint?
    private var downPoint: CGPoint = .zero
    private var selection: CGRect?
    private var windowSelection: WindowSelection?
    private var previousSelection: CGRect?   // 조정 중 빈 클릭/미세 드래그 시 복원용
    private var previousWindowSelection: WindowSelection?
    private var resizeBase: CGRect = .zero   // 핸들 드래그 시작 시점의 선택(앵커 계산용)
    private var moveOffset: CGPoint = .zero
    private var cursorInside = false
    private var didDrag = false
    private var userAdjustedSelection = false
    private var suppressed = false           // 다른 디스플레이에서 선택 진행 중 → 이 뷰의 표시 억제
    private var dashPhase: CGFloat = 0       // 점선 행진(marching ants) 위상
    private let dragThreshold: CGFloat = 5
    private let handleHitRadius: CGFloat = 12
    private let handleRadius: CGFloat = 4.5

    // 호버 중 감지된 윈도우
    private var hoveredWindow: SCWindow?
    private var hoveredWindowRect: CGRect?     // 클릭 시 선택될 영역. 이 뷰의 로컬 좌표(좌상단 기준)
    private var hoveredFullWindowRect: CGRect? // 실제 윈도우 전체 영역. 헤더/본문 구분 가이드용.
    private var hoveredContentRect: CGRect?    // 헤더 아래 본문 영역. 창 전체 호버 시 경계선 표시용.
    /// 캡처 세션 동안 창별 경계를 기억한다. 창 사이를 오가도 같은 창은 같은 경계를 보여 준다.
    private var hoverCaches: [CGWindowID: HoverCache] = [:]
    private let accessibilityQueue = DispatchQueue(label: "com.goldenrabbit.ohmyopensnap.accessibility-hover", qos: .userInitiated)
    private var pendingAccessibilityWindowIDs: Set<CGWindowID> = []

    // 화면 안내(힌트) 상태 — 단계가 바뀔 때마다 잠깐 보였다가 사라진다.
    private var hintShownAt = Date()
    private var hintRect: CGRect = .zero
    private let hintHold: TimeInterval = 2.6
    private let hintFade: TimeInterval = 0.5
    private var appIconCache: [pid_t: NSImage] = [:]

    // 창 하이라이트가 창 사이를 부드럽게 옮겨 가는 표시 전용 상태.
    // 클릭으로 잡히는 영역은 언제나 `hoveredWindowRect`이고, 이 값은 그리기에만 쓴다.
    private var shownHighlight: CGRect?
    private var highlightOrigin: CGRect = .zero
    private var highlightTarget: CGRect?
    private var highlightStart: CFTimeInterval?
    // 조정 단계에 들어갈 때 핸들이 톡 튀어나오는 표시 상태.
    private var handlesStart: CFTimeInterval?
    private var hoveredHandle: Handle?
    private var animationLink: CADisplayLink?
    private let handlesDuration: CFTimeInterval = 0.24

    // C 키로 복사한 색상 표시
    private var hasColorSample = false
    private var colorCopiedAt: Date?
    private let colorCopiedHold: TimeInterval = 1.2

    // 반복 드로잉 시 폰트·속성 딕셔너리 재할당을 피하기 위한 캐시.
    private lazy var labelSemibold11: [NSAttributedString.Key: Any] = overlayLabelAttributes(weight: .semibold, size: 11)
    private lazy var labelCoord11: [NSAttributedString.Key: Any] = {
        var attrs = overlayLabelAttributes(weight: .medium, size: 11)
        attrs[.foregroundColor] = NSColor.white.withAlphaComponent(0.7)
        return attrs
    }()
    private lazy var hintKeyFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private lazy var hintFont12 = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    /// 세션 종료 시 스냅샷·클로저·캐시 참조를 끊어 윈도우와 비트맵이 즉시 해제되게 한다.
    func resetForTeardown() {
        onFinish = nil
        onCancel = nil
        onWindowCapture = nil
        onAdjustingStarted = nil
        onSelectionActivity = nil
        onSelectionChanged = nil
        onBecomeActiveDisplay = nil
        frozenImage = nil
        provider = nil
        hitTester = nil
        clearHoveredWindow()
        stopAnimations()             // 디스플레이 링크는 뷰를 강하게 잡는다 — 반드시 끊는다
        windowSelection = nil
        previousWindowSelection = nil
        hoverCaches.removeAll()
        pendingAccessibilityWindowIDs.removeAll()
        appIconCache.removeAll()
    }

    // 루페 렌더 상태
    private let loupeRadius = 22                 // 한 변 45px 소스 영역
    private let loupeSize: CGFloat = 184
    private var loupeDirtyFrame: CGRect = .zero
    private var lastColor: (r: UInt8, g: UInt8, b: UInt8) = (0, 0, 0)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// 오버레이가 막 떠서 아직 창이 활성(key)이 아니어도 첫 클릭을 그대로 받는다.
    /// (이게 없으면 첫 클릭이 '창 활성화용'으로 먹혀, 두 번 클릭해야 선택이 시작된다.)
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: 트래킹
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self))
    }

    /// 이 디스플레이의 루페 스트림을 켜 달라고 컨트롤러에 알린다.
    /// (커서가 있는 화면만 스트림해 CPU/GPU를 줄인다.)
    var onBecomeActiveDisplay: (() -> Void)?

    override func mouseExited(with event: NSEvent) { cursorInside = false; needsDisplay = true }

    /// 오버레이가 막 떠서 아직 마우스 이벤트가 오기 전, 현재 커서 위치로 초기화한다.
    /// 커서가 이 디스플레이 위에 있을 때만 표시를 켠다(멀티 디스플레이 대응).
    func primeCursor() {
        guard let window else { return }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(local) else { return }
        cursor = local
        cursorInside = true
        hintShownAt = Date()
        onBecomeActiveDisplay?()
        updateHoveredWindow()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        // 진입 이벤트에도 실제 위치를 반영해야 첫 mouseMoved 전 (0,0) 크로스헤어가 안 보인다.
        cursor = convert(event.locationInWindow, from: nil)
        cursorInside = true
        onBecomeActiveDisplay?()
        if !selectionLocked, !suppressed { updateHoveredWindow() }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let oldCursor = cursor
        let wasInside = cursorInside
        let oldWindowID = hoveredWindow?.windowID
        let oldWindowRect = hoveredWindowRect
        let oldFullRect = hoveredFullWindowRect
        let oldContentRect = hoveredContentRect
        cursor = convert(event.locationInWindow, from: nil)
        cursorInside = true
        onBecomeActiveDisplay?()
        // mouseEntered 없이 밖→안으로 바뀌면 안내 문구·크로스헤어가 새로 나타나므로 전체를 다시 그린다.
        if !wasInside { needsDisplay = true }
        if selectionLocked {
            // 조정 단계에선 크로스헤어 대신 위치별 커서 모양으로 피드백한다.
            updateAdjustCursor(at: cursor)
            return
        }
        if !suppressed { updateHoveredWindow() }
        if !wasInside || oldWindowID != hoveredWindow?.windowID || oldWindowRect != hoveredWindowRect
            || oldFullRect != hoveredFullWindowRect || oldContentRect != hoveredContentRect {
            needsDisplay = true
        } else if !suppressed {
            // 같은 창 위에서는 정적인 배경 대신 조준점이 바뀐 부분만 갱신한다.
            invalidateCursor(at: oldCursor)
            invalidateCursor(at: cursor)
        }
    }

    private func invalidateCursor(at point: CGPoint) {
        // 선의 밑선과 중앙 링까지 포함한다. 띠를 union으로 합치면
        // 다시 화면 전체가 되므로 각각 무효화해 AppKit의 복합 클립을 쓴다.
        switch phase {
        case .idle, .selecting:
            setNeedsDisplay(CGRect(x: point.x - 6, y: bounds.minY, width: 12, height: bounds.height))
            setNeedsDisplay(CGRect(x: bounds.minX, y: point.y - 6, width: bounds.width, height: 12))
            setNeedsDisplay(loupeDamageFrame(at: point))
        case .resizing:
            setNeedsDisplay(loupeDamageFrame(at: point))
        case .adjusting, .moving:
            break
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        cursor = point
        downPoint = point

        if selectionLocked {
            if let handle = handle(at: point) {
                resizeBase = selection ?? .zero
                phase = .resizing(handle)
            } else if let sel = selection, sel.contains(point) {
                moveOffset = CGPoint(x: point.x - sel.minX, y: point.y - sel.minY)
                phase = .moving
                NSCursor.closedHand.set()
            } else {
                // 선택 바깥 → 새 선택 시작. 클릭만 하고 떼면 기존 선택을 복원한다.
                previousSelection = selection
                previousWindowSelection = windowSelection
                beginSelecting(at: point)
            }
        } else {
            beginSelecting(at: point)
        }
        needsDisplay = true
    }

    private func beginSelecting(at point: CGPoint) {
        suppressed = false
        onSelectionActivity?()
        phase = .selecting
        dragStart = point
        didDrag = false
        selection = CGRect(origin: point, size: .zero)
        windowSelection = nil
        NSCursor.crosshair.set()   // 커서가 이미 보이는 상태(조정 후 재선택)일 때를 위해
    }

    override func mouseDragged(with event: NSEvent) {
        let oldCursor = cursor
        let oldSelection = selection
        let point = convert(event.locationInWindow, from: nil)
        cursor = point
        let square = event.modifierFlags.contains(.shift)

        switch phase {
        case .selecting:
            if let start = dragStart {
                if !didDrag, hypot(point.x - start.x, point.y - start.y) >= dragThreshold {
                    didDrag = true
                    needsDisplay = true          // 누르는 동안 남겨 둔 창 하이라이트를 걷어낸다
                }
                selection = makeRect(start, point, square: square)
                if didDrag { windowSelection = nil }
            }
        case .resizing(let handle):
            userAdjustedSelection = true
            // 화면 밖으로 못 나가게 클램프 — 선택이 디스플레이를 벗어나는 걸 막는다.
            let clamped = CGPoint(x: max(0, min(point.x, bounds.width)),
                                  y: max(0, min(point.y, bounds.height)))
            selection = resize(resizeBase, handle: handle, to: clamped, square: square)
            if let sel = selection { onSelectionChanged?(sel) }   // HUD가 실시간으로 따라오게
        case .moving:
            if hypot(point.x - downPoint.x, point.y - downPoint.y) >= dragThreshold {
                userAdjustedSelection = true
            }
            if let sel = selection {
                var origin = CGPoint(x: point.x - moveOffset.x, y: point.y - moveOffset.y)
                origin.x = max(0, min(origin.x, bounds.width - sel.width))
                origin.y = max(0, min(origin.y, bounds.height - sel.height))
                let moved = CGRect(origin: origin, size: sel.size)
                selection = moved
                onSelectionChanged?(moved)                        // HUD가 실시간으로 따라오게
            }
        case .idle, .adjusting:
            break
        }
        if let oldSelection, let selection {
            for rect in SelectionDamage.rectangles(from: oldSelection, to: selection) {
                setNeedsDisplay(rect.insetBy(dx: -2, dy: -2))
            }
            invalidateBorder(oldSelection)
            invalidateBorder(selection)
            setNeedsDisplay(dimensionLabelFrame(for: oldSelection).insetBy(dx: -2, dy: -2))
            setNeedsDisplay(dimensionLabelFrame(for: selection).insetBy(dx: -2, dy: -2))
            invalidateCursor(at: oldCursor)
            invalidateCursor(at: cursor)
        } else {
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        switch phase {
        case .selecting:
            defer { dragStart = nil; didDrag = false; previousSelection = nil; previousWindowSelection = nil }
            guard let start = dragStart else { phase = .idle; needsDisplay = true; return }

            if didDrag {
                let rect = makeRect(start, point, square: event.modifierFlags.contains(.shift))
                if rect.width > 2, rect.height > 2 {
                    userAdjustedSelection = true
                    selection = rect
                    enterAdjusting()
                } else if let previous = previousSelection {
                    selection = previous            // 미세 드래그 → 기존 선택 유지
                    windowSelection = previousWindowSelection
                    enterAdjusting()
                } else {
                    onCancel?()
                    return
                }
            } else if let previous = previousSelection {
                selection = previous                // 조정 중 바깥 빈 클릭 → 기존 선택 유지
                windowSelection = previousWindowSelection
                enterAdjusting()
            } else if let hoveredWindow, let windowRect = hoveredWindowRect {
                // 클릭(드래그 없음) + 감지된 윈도우 → 그 윈도우 영역을 조정 가능한 선택으로 전환.
                selectInitialRegion(windowRect, windowSelection: windowSelection(for: hoveredWindow, rect: windowRect))
            } else {
                onCancel?()
                return
            }
        case .resizing:
            phase = .adjusting
            if let sel = selection { onSelectionChanged?(sel) }
        case .moving:
            let moved = hypot(point.x - downPoint.x, point.y - downPoint.y) >= dragThreshold
            if event.clickCount == 2, !moved, confirmEnabled {
                confirmSelection()                  // 내부 더블클릭 → 캡처 확정
                return
            }
            phase = .adjusting
            if let sel = selection { onSelectionChanged?(sel) }
        case .idle, .adjusting:
            break
        }
        needsDisplay = true
        if selectionLocked { updateAdjustCursor(at: point) }
    }

    private func selectInitialRegion(_ rect: CGRect, windowSelection: WindowSelection?) {
        let clipped = rect.intersection(bounds)
        guard clipped.width > 2, clipped.height > 2 else { return }
        userAdjustedSelection = false
        selection = clipped
        self.windowSelection = windowSelection
        phase = .adjusting
        popHandles()
        hintShownAt = Date()
        onAdjustingStarted?()
        onSelectionChanged?(clipped)
    }

    /// 선택 확정 대기 단계로 진입. 커서 복구/워치독 해제는 컨트롤러 콜백이 맡는다.
    private func enterAdjusting() {
        phase = .adjusting
        popHandles()
        hintShownAt = Date()
        onAdjustingStarted?()
        window?.makeFirstResponder(self)   // ⏎ 키를 받기 위해
        updateAdjustCursor(at: cursor)
        needsDisplay = true
    }

    /// 조정 단계(드래그 중 포함)의 현재 선택. 컨트롤러가 HUD 확정 시점에 읽는다.
    var currentSelection: CGRect? {
        selectionLocked ? selection : nil
    }

    var currentWindowSelection: WindowSelection? {
        guard selectionLocked,
              let selection,
              let windowSelection,
              contains(windowSelection.fullRect, selection)
        else { return nil }
        return WindowSelection(window: windowSelection.window,
                               rect: selection,
                               fullRect: windowSelection.fullRect,
                               windowFrame: windowSelection.windowFrame,
                               displayID: displayID)
    }

    /// 조정 단계라면 현재 선택으로 캡처를 확정한다. (⏎ 모니터/키 입력에서 호출)
    @discardableResult
    func confirmIfAdjusting() -> Bool {
        guard confirmEnabled, case .adjusting = phase else { return false }
        confirmSelection()
        return true
    }

    private func confirmSelection() {
        guard let sel = selection, sel.width > 2, sel.height > 2 else { return }
        if let windowSelection = currentWindowSelection {
            phase = .idle
            onWindowCapture?(windowSelection)
            return
        }
        phase = .idle
        onFinish?(sel)
    }

    /// 컨트롤러의 키 모니터가 넘긴다. 방향키는 선택을 다듬고, C는 조준한 픽셀의 색을 복사한다.
    func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty else { return false }
        if let direction = SelectionNudge.Direction(keyCode: event.keyCode) {
            return nudgeSelection(direction, resizing: event.modifierFlags.contains(.option),
                                  large: event.modifierFlags.contains(.shift))
        }
        if event.shortcutLetter == "c", !event.modifierFlags.contains(.option), !event.isARepeat { return copyColorAtCursor() }
        return false
    }

    private func nudgeSelection(_ direction: SelectionNudge.Direction, resizing: Bool, large: Bool) -> Bool {
        guard case .adjusting = phase, let old = selection else { return false }
        let next = SelectionNudge.apply(old, direction, resizing: resizing, large: large, scale: scale, in: bounds)
        guard next != old else { return true }
        userAdjustedSelection = true
        selection = next
        for rect in SelectionDamage.rectangles(from: old, to: next) { setNeedsDisplay(rect.insetBy(dx: -2, dy: -2)) }
        invalidateBorder(old)
        invalidateBorder(next)
        setNeedsDisplay(dimensionLabelFrame(for: old).insetBy(dx: -2, dy: -2))
        setNeedsDisplay(dimensionLabelFrame(for: next).insetBy(dx: -2, dy: -2))
        onSelectionChanged?(next)
        return true
    }

    /// 확대경이 읽고 있는 가운데 픽셀의 HEX를 클립보드에 복사한다. 캡처 모드는 그대로 유지된다.
    private func copyColorAtCursor() -> Bool {
        guard case .idle = phase, cursorInside, !suppressed, hasColorSample else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(hexText(lastColor), forType: .string)
        setNeedsDisplay(loupeDamageFrame(at: cursor))
        colorCopiedAt = Date()
        setNeedsDisplay(loupeDamageFrame(at: cursor))
        return true
    }

    private func hexText(_ color: (r: UInt8, g: UInt8, b: UInt8)) -> String {
        String(format: "#%02X%02X%02X", color.r, color.g, color.b)
    }

    /// 다른 디스플레이에서 선택이 시작되면 이 뷰의 선택/표시를 비활성화한다.
    func deactivateSelection() {
        suppressed = true
        phase = .idle
        userAdjustedSelection = false
        selection = nil
        windowSelection = nil
        previousSelection = nil
        previousWindowSelection = nil
        dragStart = nil
        didDrag = false
        needsDisplay = true
    }

    private func updateAdjustCursor(at point: CGPoint) {
        guard case .adjusting = phase else { return }
        let hovered = handle(at: point)
        if hovered != hoveredHandle {
            hoveredHandle = hovered
            if let selection { invalidateBorder(selection) }
        }
        if let handle = hovered {
            handle.cursor.set()
        } else if let sel = selection, sel.contains(point) {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    private func updateHoveredWindow() {
        guard let hitTester else { clearHoveredWindow(); return }
        let globalPoint = CGPoint(x: cgOrigin.x + cursor.x, y: cgOrigin.y + cursor.y)
        if let candidate = hitTester.window(at: globalPoint) {
            hoveredWindow = candidate.scWindow
            let cached = cachedHoverRegion(for: candidate)
            hoveredFullWindowRect = cached.localFullRect
            hoveredContentRect = cached.localContentRect

            // 두 구역뿐이다: 헤더 위면 창 전체, 그 외엔 본문.
            let headerRect = cached.localHeaderRect
            if headerRect.height > 0, headerRect.contains(cursor) {
                hoveredWindowRect = cached.localFullRect
            } else {
                hoveredWindowRect = cached.localContentRect
            }
        } else {
            clearHoveredWindow()
        }
        moveHighlight(to: hoveredWindowRect)
    }

    // MARK: 표시 애니메이션

    /// 하이라이트를 새 구역으로 옮긴다. 이동 중에 목표가 또 바뀌면 지금 보이는 자리에서 이어 간다.
    private func moveHighlight(to target: CGRect?) {
        guard target != highlightTarget else { return }
        highlightTarget = target
        guard let target, !Motion.isReduced else {
            shownHighlight = target
            highlightStart = nil
            return
        }
        highlightOrigin = shownHighlight ?? target.insetBy(dx: min(14, target.width * 0.06), dy: min(14, target.height * 0.06))
        shownHighlight = highlightOrigin
        highlightStart = CACurrentMediaTime()
        startAnimationLink()
    }

    private func popHandles() {
        guard !Motion.isReduced else { return }
        handlesStart = CACurrentMediaTime()
        startAnimationLink()
    }

    private func startAnimationLink() {
        guard animationLink == nil, window != nil else { return }
        let link = displayLink(target: self, selector: #selector(stepAnimations))
        link.add(to: .main, forMode: .common)
        animationLink = link
    }

    private func stopAnimations() {
        animationLink?.invalidate()
        animationLink = nil
        highlightStart = nil
        handlesStart = nil
        shownHighlight = nil
        highlightTarget = nil
    }

    /// 화면 주사율에 맞춰 불린다. 바뀐 띠만 다시 그려 5K 화면에서도 가볍게 유지한다.
    @objc private func stepAnimations() {
        let now = CACurrentMediaTime()
        if let start = highlightStart, let target = highlightTarget, let old = shownHighlight {
            let progress = CGFloat((now - start) / Motion.morph)
            let next = progress >= 1 ? target
                : pixelAligned(Motion.interpolate(highlightOrigin, target, Motion.easeOut(progress)))
            shownHighlight = next
            for rect in SelectionDamage.rectangles(from: old, to: next) { setNeedsDisplay(rect.insetBy(dx: -2, dy: -2)) }
            invalidateBorder(old)
            invalidateBorder(next)
            if progress >= 1 { highlightStart = nil }
        }
        if let start = handlesStart {
            if let selection { invalidateBorder(selection) }
            if now - start >= handlesDuration { handlesStart = nil }
        }
        if highlightStart == nil, handlesStart == nil {
            animationLink?.invalidate()
            animationLink = nil
        }
    }

    private func pixelAligned(_ rect: CGRect) -> CGRect {
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let x = snap(rect.minX), y = snap(rect.minY)
        return CGRect(x: x, y: y, width: snap(rect.maxX) - x, height: snap(rect.maxY) - y)
    }

    private var handleRadiusNow: CGFloat {
        guard let handlesStart else { return handleRadius }
        return handleRadius * Motion.easeOutBack(CGFloat((CACurrentMediaTime() - handlesStart) / handlesDuration))
    }

    private func windowSelection(for window: SCWindow, rect: CGRect) -> WindowSelection? {
        guard let full = hoveredFullWindowRect
        else { return nil }
        let clipped = rect.intersection(bounds)
        let clippedFull = full.intersection(bounds)
        guard contains(clippedFull, clipped) else { return nil }
        return WindowSelection(window: window, rect: clipped, fullRect: clippedFull,
                               windowFrame: full, displayID: displayID)
    }

    private func contains(_ outer: CGRect, _ inner: CGRect, tolerance: CGFloat = 1.5) -> Bool {
        inner.minX >= outer.minX - tolerance
            && inner.minY >= outer.minY - tolerance
            && inner.maxX <= outer.maxX + tolerance
            && inner.maxY <= outer.maxY + tolerance
    }

    private func clearHoveredWindow() {
        hoveredWindow = nil
        hoveredWindowRect = nil
        hoveredFullWindowRect = nil
        hoveredContentRect = nil
    }

    private func cachedHoverRegion(for candidate: WindowCandidate) -> HoverCache {
        let windowID = candidate.scWindow.windowID
        if let cache = hoverCaches[windowID], cache.globalFrame == candidate.cgFrame {
            return cache
        }

        let fullRect = localRect(fromGlobal: candidate.cgFrame)
        let content = contentRect(for: candidate.scWindow, localFullRect: fullRect)
        let next = HoverCache(windowID: windowID,
                              globalFrame: candidate.cgFrame,
                              localFullRect: fullRect,
                              localContentRect: content,
                              isPrecise: false)
        hoverCaches[windowID] = next
        scheduleContentRefinement(for: candidate, localFullRect: fullRect)
        return next
    }

    private func localRect(fromGlobal rect: CGRect) -> CGRect {
        CGRect(x: rect.minX - cgOrigin.x,
               y: rect.minY - cgOrigin.y,
               width: rect.width,
               height: rect.height)
    }

    private func contentRect(for window: SCWindow, localFullRect: CGRect) -> CGRect {
        let profile = WindowChromeProfile.forApp(bundleID: window.owningApplication?.bundleIdentifier,
                                                 appName: window.owningApplication?.applicationName,
                                                 windowHeight: localFullRect.height)
        return Self.contentRect(from: localFullRect, topInset: profile.defaultInset)
    }

    private static func contentRect(from fullRect: CGRect, topInset: CGFloat) -> CGRect {
        guard topInset > 0, fullRect.height - topInset >= 40 else { return fullRect }
        return CGRect(x: fullRect.minX,
                      y: fullRect.minY + topInset,
                      width: fullRect.width,
                      height: fullRect.height - topInset)
    }

    /// 창 구조(접근성)와 화면 픽셀 경계를 함께 읽어 헤더와 본문 경계를 확정한다.
    /// 결과는 창 구조·픽셀에만 의존하며 커서 위치와 무관하다.
    private func scheduleContentRefinement(for candidate: WindowCandidate, localFullRect: CGRect) {
        let windowID = candidate.scWindow.windowID
        guard !pendingAccessibilityWindowIDs.contains(windowID),
              let pid = candidate.scWindow.owningApplication?.processID
        else { return }

        pendingAccessibilityWindowIDs.insert(windowID)
        let globalFrame = candidate.cgFrame
        let primaryHeight = ScreenGeometry.primaryHeight
        let bundleID = candidate.scWindow.owningApplication?.bundleIdentifier
        let appName = candidate.scWindow.owningApplication?.applicationName
        let snapshot = frozenImage
        let snapshotScale = self.scale
        let liveBuffer = snapshot == nil ? provider?.latestBuffer() : nil
        let liveScale = provider?.bufferScale ?? self.scale

        accessibilityQueue.async { [weak self] in
            let axMeasurement = AccessibilityPermission.isGranted
                ? WindowChromeDetector.measure(pid: pid,
                                               windowFrame: globalFrame,
                                               primaryHeight: primaryHeight)
                : nil
            let resolved = WindowHeaderResolver.resolve(windowRect: localFullRect,
                                                        bundleID: bundleID,
                                                        appName: appName,
                                                        axMeasurement: axMeasurement,
                                                        snapshot: snapshot,
                                                        snapshotScale: snapshotScale,
                                                        liveBuffer: liveBuffer,
                                                        liveScale: liveScale)
            let content = Self.contentRect(from: localFullRect, topInset: resolved.inset)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingAccessibilityWindowIDs.remove(windowID)
                guard let cache = self.hoverCaches[windowID], cache.globalFrame == globalFrame else { return }

                self.hoverCaches[windowID] = HoverCache(windowID: windowID,
                                                        globalFrame: globalFrame,
                                                        localFullRect: localFullRect,
                                                        localContentRect: content,
                                                        isPrecise: resolved.isPrecise)
                if !self.selectionLocked, !self.suppressed {
                    self.updateHoveredWindow()
                    self.needsDisplay = true
                } else if case .adjusting = self.phase,
                          !self.userAdjustedSelection,
                          let winSel = self.windowSelection,
                          winSel.window.windowID == windowID {
                    // 정밀 측정이 끝나기 직전에 창을 클릭한 경우, 사용자가 직접 크기를 조절하기
                    // 전이라면 클릭 지점(헤더 vs 본문)에 맞춰 정밀 경계로 바로잡는다.
                    let headerHeight = max(0, content.minY - localFullRect.minY)
                    let clickedHeader = headerHeight > 0
                        && CGRect(x: localFullRect.minX, y: localFullRect.minY,
                                  width: localFullRect.width, height: headerHeight).contains(self.downPoint)
                    let target = (clickedHeader ? localFullRect : content).intersection(self.bounds)
                    if target.width > 2, target.height > 2, self.selection != target {
                        self.selection = target
                        self.windowSelection = WindowSelection(window: winSel.window,
                                                               rect: target,
                                                               fullRect: winSel.fullRect,
                                                               windowFrame: winSel.windowFrame,
                                                               displayID: self.displayID)
                        self.onSelectionChanged?(target)
                        self.needsDisplay = true
                    }
                }
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: onCancel?()                       // Esc
        case 36, 76: confirmIfAdjusting()          // Return / 키패드 Enter
        default: break
        }
    }

    // 우클릭(또는 트랙패드 두 손가락 클릭)으로 언제든 취소. 키 입력이 오버레이로
    // 전달되지 않는 상황(앱이 key가 못 된 경우)에도 마우스 이벤트는 항상 도달하므로
    // 가장 확실한 취소 경로다.
    override func rightMouseDown(with event: NSEvent) { onCancel?() }

    /// 타이머(30fps)가 호출 — 루페 픽셀 갱신 + 조정 단계 점선 행진 애니메이션.
    func tick() {
        refreshLoupe()
        if let copiedAt = colorCopiedAt, Date().timeIntervalSince(copiedAt) >= colorCopiedHold {
            setNeedsDisplay(loupeDamageFrame(at: cursor))
            colorCopiedAt = nil
            setNeedsDisplay(loupeDamageFrame(at: cursor))
        }
        let elapsed = Date().timeIntervalSince(hintShownAt)
        if hintRect != .zero, elapsed >= hintHold, elapsed <= hintHold + hintFade + 0.1 {
            setNeedsDisplay(hintRect.insetBy(dx: -2, dy: -2))
        }
        if selectionLocked, let sel = selection {
            dashPhase += 0.6
            if dashPhase >= 10 { dashPhase -= 10 }   // 점선 한 주기(6+4)
            invalidateBorder(sel)
        }
    }

    /// 타이머가 호출 — 커서가 멈춰 있어도 루페 픽셀을 갱신.
    /// 정지 화면에서는 커서가 움직일 때만 픽셀이 바뀌므로(마우스 이벤트가 이미 무효화한다) 건너뛴다.
    func refreshLoupe() {
        guard frozenImage == nil, cursorInside, loupeDirtyFrame != .zero else { return }
        setNeedsDisplay(loupeDirtyFrame)
    }

    /// 점선 애니메이션을 위해 테두리(핸들 포함) 띠 영역만 무효화 — 전체 리드로우를 피한다.
    private func invalidateBorder(_ sel: CGRect) {
        let pad: CGFloat = 8
        let outer = sel.insetBy(dx: -pad, dy: -pad)
        setNeedsDisplay(CGRect(x: outer.minX, y: outer.minY, width: outer.width, height: pad * 2))
        setNeedsDisplay(CGRect(x: outer.minX, y: outer.maxY - pad * 2, width: outer.width, height: pad * 2))
        setNeedsDisplay(CGRect(x: outer.minX, y: outer.minY, width: pad * 2, height: outer.height))
        setNeedsDisplay(CGRect(x: outer.maxX - pad * 2, y: outer.minY, width: pad * 2, height: outer.height))
    }

    private func makeRect(_ a: CGPoint, _ b: CGPoint, square: Bool) -> CGRect {
        var w = b.x - a.x
        var h = b.y - a.y
        if square {
            let side = max(abs(w), abs(h))
            w = side * (w < 0 ? -1 : 1)
            h = side * (h < 0 ? -1 : 1)
        }
        return CGRect(x: min(a.x, a.x + w), y: min(a.y, a.y + h), width: abs(w), height: abs(h))
    }

    /// 핸들 드래그 시작 시점의 선택(base) 기준으로 새 사각형을 계산한다.
    /// 코너는 반대편 코너를 앵커로 자유 변형(Shift로 정사각형), 변 중앙은 해당 축만 움직인다.
    /// min/max로 계산하므로 반대편을 지나치면 자연스럽게 뒤집힌다.
    private func resize(_ base: CGRect, handle: Handle, to p: CGPoint, square: Bool) -> CGRect {
        switch handle {
        case .topLeft: return makeRect(CGPoint(x: base.maxX, y: base.maxY), p, square: square)
        case .topRight: return makeRect(CGPoint(x: base.minX, y: base.maxY), p, square: square)
        case .bottomLeft: return makeRect(CGPoint(x: base.maxX, y: base.minY), p, square: square)
        case .bottomRight: return makeRect(CGPoint(x: base.minX, y: base.minY), p, square: square)
        case .top:
            return CGRect(x: base.minX, y: min(p.y, base.maxY),
                          width: base.width, height: abs(base.maxY - p.y))
        case .bottom:
            return CGRect(x: base.minX, y: min(p.y, base.minY),
                          width: base.width, height: abs(p.y - base.minY))
        case .left:
            return CGRect(x: min(p.x, base.maxX), y: base.minY,
                          width: abs(base.maxX - p.x), height: base.height)
        case .right:
            return CGRect(x: min(p.x, base.minX), y: base.minY,
                          width: abs(p.x - base.minX), height: base.height)
        }
    }

    /// 핸들 8개의 중심 좌표. 코너 4개가 먼저라 작은 선택에서 코너가 변 중앙보다 우선 잡힌다.
    private func handleCenters(_ sel: CGRect) -> [(Handle, CGPoint)] {
        [(.topLeft, CGPoint(x: sel.minX, y: sel.minY)),
         (.topRight, CGPoint(x: sel.maxX, y: sel.minY)),
         (.bottomLeft, CGPoint(x: sel.minX, y: sel.maxY)),
         (.bottomRight, CGPoint(x: sel.maxX, y: sel.maxY)),
         (.top, CGPoint(x: sel.midX, y: sel.minY)),
         (.bottom, CGPoint(x: sel.midX, y: sel.maxY)),
         (.left, CGPoint(x: sel.minX, y: sel.midY)),
         (.right, CGPoint(x: sel.maxX, y: sel.midY))]
    }

    private func handle(at point: CGPoint) -> Handle? {
        guard let sel = selection else { return nil }
        return handleCenters(sel).first {
            hypot(point.x - $0.1.x, point.y - $0.1.y) <= handleHitRadius
        }?.0
    }

    // MARK: 그리기
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // 조준점 띠·테두리 띠·확대경처럼 여러 사각형으로 무효화된다. dirtyRect는 그 합집합이라
        // 그대로 지우거나 칠하면 다시 그리지 않는 요소(확대경 등)까지 지워진다 →
        // 실제로 다시 그릴 사각형으로 먼저 잘라, 아래의 모든 지우기/칠하기가 그 안에서만 일어나게 한다.
        ctx.clip(to: rectsBeingDrawn(fallback: dirtyRect))
        ctx.clear(dirtyRect)

        let showSelection: Bool
        switch phase {
        case .selecting: showSelection = didDrag
        case .adjusting, .resizing, .moving: showSelection = true
        case .idle: showSelection = false
        }

        if showSelection, let sel = selection, sel.width > 0, sel.height > 0 {
            drawDimmedOverlay(excluding: sel)
            if selectionLocked {
                drawAdjustableSelection(sel)
            } else {
                NSColor.white.setStroke()
                let border = NSBezierPath(rect: sel)
                border.lineWidth = 1
                border.stroke()
                drawViewfinderCorners(sel)
            }
            drawDimensionLabel(for: sel)
        } else if showsWindowHighlight, !suppressed, let windowRect = hoveredWindowRect {
            let shown = shownHighlight ?? windowRect
            drawDimmedOverlay(excluding: shown)
            drawWindowSelectionGuide(selectedRect: shown, isFullWindow: windowRect == hoveredFullWindowRect,
                                     fullRect: hoveredFullWindowRect, ctx)
            drawZoneLabel(for: windowRect, isFullWindow: windowRect == hoveredFullWindowRect)
        } else {
            drawDimmedOverlay(excluding: nil)
        }

        if cursorInside, !suppressed { drawHint() }

        // 크로스헤어/루페
        switch phase {
        case .idle, .selecting:
            guard cursorInside, !suppressed else { loupeDirtyFrame = .zero; return }
            drawCrosshair()
            drawLoupe(ctx)                                   // 창 스냅 중에도 항상 — 커서 위치와 픽셀 확인의 기준점
        case .resizing:
            drawLoupe(ctx)                                   // 핸들 조절 중 픽셀 단위 확인용 확대경
        case .adjusting, .moving:
            loupeDirtyFrame = .zero
        }
    }

    /// 호버 중이거나, 창을 누르고 아직 끌지 않은 동안. 누르는 순간 하이라이트가 깜빡 꺼지지 않게 한다.
    private var showsWindowHighlight: Bool {
        switch phase {
        case .idle: return true
        case .selecting: return !didDrag && previousSelection == nil
        case .adjusting, .resizing, .moving: return false
        }
    }

    /// 앱 아이콘과 같은 뷰파인더 꺾쇠. "이만큼 잡힌다"를 네 모서리로 못 박는다.
    private func drawViewfinderCorners(_ rect: CGRect) {
        let length = min(22, rect.width / 3, rect.height / 3)
        guard length >= 5 else { return }
        let box = rect.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath()
        for (corner, dx, dy) in [(CGPoint(x: box.minX, y: box.minY), CGFloat(1), CGFloat(1)),
                                 (CGPoint(x: box.maxX, y: box.minY), -1, 1),
                                 (CGPoint(x: box.minX, y: box.maxY), 1, -1),
                                 (CGPoint(x: box.maxX, y: box.maxY), -1, -1)] {
            path.move(to: CGPoint(x: corner.x + dx * length, y: corner.y))
            path.line(to: corner)
            path.line(to: CGPoint(x: corner.x, y: corner.y + dy * length))
        }
        path.lineWidth = 3
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        Brand.red.setStroke()
        path.stroke()
    }

    private func rectsBeingDrawn(fallback dirtyRect: CGRect) -> [CGRect] {
        var rects: UnsafePointer<NSRect>?
        var count = 0
        getRectsBeingDrawn(&rects, count: &count)
        guard let rects, count > 0 else { return [dirtyRect] }
        return Array(UnsafeBufferPointer(start: rects, count: count))
    }

    private func drawDimmedOverlay(excluding selectedRect: CGRect?) {
        let alpha: CGFloat = selectionLocked ? 0.56 : 0.32
        NSColor(white: 0, alpha: alpha).setFill()

        guard let selected = selectedRect?.intersection(bounds), !selected.isEmpty else {
            bounds.fill()
            return
        }

        let top = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: selected.minY - bounds.minY)
        let left = CGRect(x: bounds.minX, y: selected.minY, width: selected.minX - bounds.minX, height: selected.height)
        let right = CGRect(x: selected.maxX, y: selected.minY, width: bounds.maxX - selected.maxX, height: selected.height)
        let bottom = CGRect(x: bounds.minX, y: selected.maxY, width: bounds.width, height: bounds.maxY - selected.maxY)
        [top, left, right, bottom].forEach { rect in
            if rect.width > 0, rect.height > 0 { rect.fill() }
        }
    }

    /// 조정 단계의 선택 표시: 점선 테두리(행진 애니메이션) + 크기 조절 핸들 8개.
    private func drawAdjustableSelection(_ sel: CGRect) {
        // 점선이 밝은 배경 위에서도 보이도록 어두운 실선을 깔고 흰 점선을 겹친다.
        let underlay = NSBezierPath(rect: sel)
        underlay.lineWidth = 1
        NSColor(white: 0, alpha: 0.7).setStroke()
        underlay.stroke()

        let dashed = NSBezierPath(rect: sel)
        dashed.lineWidth = 1
        dashed.setLineDash([6, 4], count: 2, phase: dashPhase)
        NSColor.white.setStroke()
        dashed.stroke()

        let baseRadius = handleRadiusNow
        for (handle, center) in handleCenters(sel) {
            let radius = handle == hoveredHandle ? baseRadius + 1.5 : baseRadius
            guard radius > 0.5 else { continue }
            let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            let knob = NSBezierPath(ovalIn: rect)
            NSColor.white.setFill()
            knob.fill()
            NSColor(white: 0, alpha: 0.55).setStroke()
            knob.lineWidth = 1
            knob.stroke()
        }
    }

    private func drawWindowHighlight(_ rect: CGRect, _ ctx: CGContext) {
        let clipped = rect.intersection(bounds)
        guard !clipped.isEmpty else { return }
        ctx.clear(clipped)                                   // 실제 윈도우가 비치도록 디밍 제거
        Brand.red.withAlphaComponent(0.10).setFill()
        NSBezierPath(rect: clipped).fill()                   // 클릭 가능 표시(연한 브랜드 레드)
        Brand.red.setStroke()
        let border = NSBezierPath(rect: clipped.insetBy(dx: 0.75, dy: 0.75))
        border.lineWidth = 1.5
        border.stroke()
        drawViewfinderCorners(clipped)
    }

    /// `selectedRect`는 옮겨 가는 중일 수 있으므로, 어느 구역인지는 좌표 비교가 아니라 인자로 받는다.
    private func drawWindowSelectionGuide(selectedRect: CGRect, isFullWindow: Bool, fullRect: CGRect?, _ ctx: CGContext) {
        if let full = fullRect?.intersection(bounds), !full.isEmpty, !isFullWindow {
            Brand.red.withAlphaComponent(0.6).setStroke()
            let fullBorder = NSBezierPath(rect: full.insetBy(dx: 0.75, dy: 0.75))
            fullBorder.lineWidth = 1
            fullBorder.setLineDash([4, 4], count: 2, phase: 0)
            fullBorder.stroke()
        }
        drawWindowHighlight(selectedRect, ctx)

        // 헤더 위에 커서가 있을 때(창 전체 선택)도 헤더와 본문이 갈리는 경계선을 점선으로 표시해
        // 어디서부터 본문 스냅으로 바뀌는지 한눈에 보이게 한다.
        if let full = fullRect?.intersection(bounds),
           isFullWindow,
           let content = hoveredContentRect?.intersection(bounds),
           content.minY > full.minY + 4,
           content.minY < full.maxY - 4 {
            let splitY = floor(content.minY) + 0.5
            let divider = NSBezierPath()
            divider.move(to: CGPoint(x: full.minX + 1.5, y: splitY))
            divider.line(to: CGPoint(x: full.maxX - 1.5, y: splitY))
            divider.lineWidth = 1
            divider.setLineDash([4, 4], count: 2, phase: 0)
            Brand.red.withAlphaComponent(0.55).setStroke()
            divider.stroke()
        }
    }

    /// 크로스헤어: 픽셀에 정렬한 1px 흰 선 + 어두운 밑선(밝은 배경에서도 보임),
    /// 커서 중심은 비워 조준점의 픽셀을 가리지 않고, 작은 링으로 정확한 지점을 표시한다.
    private func drawCrosshair() {
        let x = floor(cursor.x) + 0.5
        let y = floor(cursor.y) + 0.5
        let gap: CGFloat = 7

        let lines = NSBezierPath()
        lines.move(to: CGPoint(x: x, y: 0));               lines.line(to: CGPoint(x: x, y: y - gap))
        lines.move(to: CGPoint(x: x, y: y + gap));         lines.line(to: CGPoint(x: x, y: bounds.height))
        lines.move(to: CGPoint(x: 0, y: y));               lines.line(to: CGPoint(x: x - gap, y: y))
        lines.move(to: CGPoint(x: x + gap, y: y));         lines.line(to: CGPoint(x: bounds.width, y: y))
        NSColor(white: 0, alpha: 0.32).setStroke(); lines.lineWidth = 3; lines.stroke()
        NSColor.white.withAlphaComponent(0.92).setStroke(); lines.lineWidth = 1; lines.stroke()

        let ring = NSBezierPath(ovalIn: CGRect(x: x - 3.5, y: y - 3.5, width: 7, height: 7))
        NSColor(white: 0, alpha: 0.45).setStroke(); ring.lineWidth = 2.5; ring.stroke()
        NSColor.white.setStroke(); ring.lineWidth = 1; ring.stroke()
    }

    /// 확대경이 읽는 소스의 배율. 정지 화면은 풀 해상도 그대로, 라이브 스트림은 축소되어 있다.
    private var sampleScale: CGFloat { frozenImage != nil ? scale : (provider?.bufferScale ?? scale) }

    private func samplePoint(at point: CGPoint) -> (x: Int, y: Int) {
        let sampleScale = self.sampleScale
        return (Int((point.x * sampleScale).rounded()), Int((point.y * sampleScale).rounded()))
    }

    private func coordinatesText(at point: CGPoint) -> String {
        let sample = samplePoint(at: point)
        return "\(sample.x), \(sample.y)"
    }

    /// 판독 알약의 뒷부분: 평소엔 좌표, 색상을 복사한 직후엔 복사 확인.
    private func readoutDetail(at point: CGPoint) -> String {
        colorCopiedAt == nil ? coordinatesText(at: point) : loc("Copied ✓", "복사됨 ✓")
    }

    /// 판독 알약 높이는 글꼴로만 정해진다. 확대경을 위로 뒤집을지 판단할 때 쓴다.
    private lazy var readoutHeight: CGFloat =
        readoutLayout(hex: "#000000", coordinates: "0, 0", below: .zero).pill.height

    /// HEX 글자 폭은 색마다 다르다. 가장 넓은 글자로 채운 값으로 무효화 영역을 잡아 어떤 색이든 덮는다.
    private lazy var widestHex: String = {
        let attributes = overlayLabelAttributes(weight: .semibold)
        func width(_ c: Character) -> CGFloat { (String(c) as NSString).size(withAttributes: attributes).width }
        let widest = "0123456789ABCDEF".max { width($0) < width($1) } ?? "D"
        return "#" + String(repeating: widest, count: 6)
    }()

    private func loupeFrame(at point: CGPoint) -> CGRect {
        LoupeLayout.loupeFrame(at: point, side: loupeSize, readoutHeight: readoutHeight, in: bounds)
    }

    /// 확대경 + 판독 알약 전체. 좌표 자릿수·색에 따라 확대경보다 넓어지는 알약까지 실제 배치로 덮는다.
    private func loupeDamageFrame(at point: CGPoint) -> CGRect {
        let frame = loupeFrame(at: point)
        let readout = readoutLayout(hex: widestHex, coordinates: readoutDetail(at: point), below: frame)
        return LoupeLayout.damageFrame(loupe: frame, readout: readout.pill)
    }

    /// 확대경: 앱의 HUD 표면과 같은 모서리·얇은 테두리, 중심 픽셀은 브랜드 레드,
    /// 아래에 색상·좌표 판독 알약(치수 라벨·구역 이름표와 같은 스타일).
    private func drawLoupe(_ ctx: CGContext) {
        let frame = loupeFrame(at: cursor)
        loupeDirtyFrame = loupeDamageFrame(at: cursor)
        guard needsToDraw(loupeDirtyFrame) else { return }

        // 배경
        let bg = NSBezierPath(roundedRect: frame, xRadius: Brand.cornerRadius, yRadius: Brand.cornerRadius)
        NSColor(white: 0.08, alpha: 0.94).setFill()
        bg.fill()

        // 정지 화면은 풀 해상도 그대로, 라이브 스트림은 축소되어 있으므로 bufferScale로 좌표를 맞춘다.
        let (centerX, centerY) = samplePoint(at: cursor)
        let sampled: SampledRegion?
        if let frozenImage {
            sampled = PixelSampling.sample(frozenImage, centerX: centerX, centerY: centerY, radius: loupeRadius)
        } else if let buffer = provider?.latestBuffer() {
            sampled = PixelSampling.sample(buffer, centerX: centerX, centerY: centerY, radius: loupeRadius)
        } else {
            sampled = nil
        }
        if let region = sampled {
            ctx.saveGState()
            bg.addClip()
            // flipped 뷰에서 CGContext.draw는 상하 반전되므로 대상 사각형만 뒤집어 NSImage 임시 생성을 피한다.
            ctx.interpolationQuality = .none
            ctx.translateBy(x: 0, y: frame.minY + frame.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(region.image, in: frame)
            ctx.restoreGState()
            lastColor = region.centerColor
            hasColorSample = true
        }

        let side = CGFloat(loupeRadius * 2 + 1)
        let pixelSize = loupeSize / side
        let cx = frame.midX, cy = frame.midY
        let pixelGap = pixelSize / 2

        // 중앙 십자선 — 캡처 시작 지점 표시 (중앙 픽셀 둘레는 비워 둠)
        ctx.saveGState()
        bg.addClip()
        let cross = NSBezierPath()
        cross.move(to: CGPoint(x: frame.minX, y: cy)); cross.line(to: CGPoint(x: cx - pixelGap, y: cy))
        cross.move(to: CGPoint(x: cx + pixelGap, y: cy)); cross.line(to: CGPoint(x: frame.maxX, y: cy))
        cross.move(to: CGPoint(x: cx, y: frame.minY)); cross.line(to: CGPoint(x: cx, y: cy - pixelGap))
        cross.move(to: CGPoint(x: cx, y: cy + pixelGap)); cross.line(to: CGPoint(x: cx, y: frame.maxY))
        NSColor(white: 0, alpha: 0.45).setStroke(); cross.lineWidth = 3; cross.stroke()   // 가독성용 밑선
        NSColor.white.withAlphaComponent(0.9).setStroke(); cross.lineWidth = 1; cross.stroke()
        ctx.restoreGState()

        // 중앙 픽셀 하이라이트 — "빨간 프레임 = 잡히는 곳"과 같은 언어
        let highlight = CGRect(x: cx - pixelSize / 2, y: cy - pixelSize / 2,
                               width: pixelSize, height: pixelSize)
        let highlightPath = NSBezierPath(rect: highlight.insetBy(dx: 0.75, dy: 0.75))
        NSColor(white: 0, alpha: 0.5).setStroke(); highlightPath.lineWidth = 3; highlightPath.stroke()
        Brand.red.setStroke(); highlightPath.lineWidth = 1.5; highlightPath.stroke()

        // 테두리 (HUDSurfaceView와 동일)
        NSColor.white.withAlphaComponent(0.14).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        // 좌표/HEX 읽기
        drawReadout(readoutLayout(hex: hexText(lastColor), coordinates: readoutDetail(at: cursor), below: frame),
                    swatch: lastColor)
    }

    private struct ReadoutLayout {
        let pill: CGRect
        let hex: NSString
        let coordinates: NSString
        let hexAttributes: [NSAttributedString.Key: Any]
        let coordinateAttributes: [NSAttributedString.Key: Any]
        let hexSize: CGSize
        let coordinateSize: CGSize
    }

    /// 판독 알약 배치. 그리기와 무효화 영역 계산이 이 한 곳을 쓴다.
    private func readoutLayout(hex: String, coordinates: String, below frame: CGRect) -> ReadoutLayout {
        let hexText = hex as NSString
        let coordText = coordinates as NSString
        let hexAttributes = labelSemibold11
        let coordAttributes = labelCoord11
        let hexSize = hexText.size(withAttributes: hexAttributes)
        let coordSize = coordText.size(withAttributes: coordAttributes)
        let size = LoupeLayout.readoutSize(hexText: hexSize, coordinateText: coordSize)
        return ReadoutLayout(pill: LoupeLayout.readoutFrame(below: frame, size: size),
                             hex: hexText,
                             coordinates: coordText,
                             hexAttributes: hexAttributes,
                             coordinateAttributes: coordAttributes,
                             hexSize: hexSize,
                             coordinateSize: coordSize)
    }

    /// 루페 아래 판독 알약: ● HEX   X, Y
    private func drawReadout(_ layout: ReadoutLayout, swatch: (r: UInt8, g: UInt8, b: UInt8)) {
        let pill = layout.pill
        let swatchSide = LoupeLayout.swatchSide
        NSColor(white: 0, alpha: 0.78).setFill()
        NSBezierPath(roundedRect: pill, xRadius: Brand.innerCornerRadius, yRadius: Brand.innerCornerRadius).fill()

        var x = pill.minX + LoupeLayout.padX
        let swatchRect = CGRect(x: x, y: pill.midY - swatchSide / 2, width: swatchSide, height: swatchSide)
        NSColor(srgbRed: CGFloat(swatch.r) / 255, green: CGFloat(swatch.g) / 255,
                blue: CGFloat(swatch.b) / 255, alpha: 1).setFill()
        NSBezierPath(ovalIn: swatchRect).fill()
        NSColor.white.withAlphaComponent(0.5).setStroke()
        NSBezierPath(ovalIn: swatchRect).stroke()
        x += swatchSide + LoupeLayout.swatchSpacing
        layout.hex.draw(at: CGPoint(x: x, y: pill.midY - layout.hexSize.height / 2), withAttributes: layout.hexAttributes)
        x += layout.hexSize.width + LoupeLayout.textSpacing
        layout.coordinates.draw(at: CGPoint(x: x, y: pill.midY - layout.coordinateSize.height / 2),
                                withAttributes: layout.coordinateAttributes)
    }

    private struct LabelLayout {
        let pill: CGRect
        let text: NSString
        let attributes: [NSAttributedString.Key: Any]
        let textOrigin: CGPoint
    }

    /// 선택 크기 라벨 배치. 그리기와 무효화 영역 계산이 이 한 곳을 쓴다.
    private func dimensionLabelLayout(for sel: CGRect) -> LabelLayout {
        let widthPx = Int((sel.width * scale).rounded())
        let heightPx = Int((sel.height * scale).rounded())
        let text = "\(widthPx) × \(heightPx)" as NSString
        let attributes = labelSemibold11
        let textSize = text.size(withAttributes: attributes)
        let padding: CGFloat = 5
        var pill = CGRect(x: sel.minX,
                          y: sel.minY - textSize.height - padding * 2 - 4,
                          width: textSize.width + padding * 2,
                          height: textSize.height + padding * 2)
        if pill.minY < 4 { pill.origin.y = sel.maxY + 4 }   // 위 공간 없으면 아래로
        return LabelLayout(pill: pill, text: text, attributes: attributes,
                           textOrigin: CGPoint(x: pill.minX + padding, y: pill.minY + padding))
    }

    private func dimensionLabelFrame(for sel: CGRect) -> CGRect {
        dimensionLabelLayout(for: sel).pill
    }

    private func drawDimensionLabel(for sel: CGRect) {
        let layout = dimensionLabelLayout(for: sel)
        let pillPath = NSBezierPath(roundedRect: layout.pill,
                                    xRadius: Brand.innerCornerRadius, yRadius: Brand.innerCornerRadius)
        NSColor(white: 0, alpha: 0.75).setFill()
        pillPath.fill()
        layout.text.draw(at: layout.textOrigin, withAttributes: layout.attributes)
    }

    // MARK: 안내 요소

    /// 호버 중인 창의 앱 이름과 구역(창 전체 / 본문)을 하이라이트 위에 이름표로 보여 준다.
    /// 실선·점선 차이만으로 두 구역을 구분하게 두면 "왜 이만큼만 잡히지?"가 생긴다.
    private func drawZoneLabel(for rect: CGRect, isFullWindow: Bool) {
        let clipped = rect.intersection(bounds)
        guard !clipped.isEmpty else { return }

        let zone = isFullWindow ? loc("Entire window", "창 전체") : loc("Content", "본문")
        let appName = hoveredWindow?.owningApplication?.applicationName ?? ""
        let text = (appName.isEmpty ? zone : "\(appName) · \(zone)") as NSString
        let attributes = labelSemibold11
        let textSize = text.size(withAttributes: attributes)

        let icon = appIcon(for: hoveredWindow)
        let iconSide: CGFloat = icon == nil ? 0 : 14
        let iconGap: CGFloat = icon == nil ? 0 : 5
        let padX: CGFloat = 8, padY: CGFloat = 5
        let pillSize = CGSize(width: padX * 2 + iconSide + iconGap + textSize.width,
                              height: padY * 2 + max(textSize.height, iconSide))

        // 하이라이트 바로 위(디밍 영역)에 두고, 위 공간이 없으면 안쪽 좌상단으로.
        var origin = CGPoint(x: clipped.minX, y: clipped.minY - pillSize.height - 6)
        if origin.y < 4 { origin = CGPoint(x: clipped.minX + 8, y: clipped.minY + 8) }
        origin.x = max(4, min(origin.x, bounds.width - pillSize.width - 4))
        let pill = CGRect(origin: origin, size: pillSize)

        NSColor(white: 0, alpha: 0.78).setFill()
        NSBezierPath(roundedRect: pill, xRadius: Brand.innerCornerRadius, yRadius: Brand.innerCornerRadius).fill()

        var x = pill.minX + padX
        if let icon {
            let iconRect = CGRect(x: x, y: pill.midY - iconSide / 2, width: iconSide, height: iconSide)
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += iconSide + iconGap
        }
        text.draw(at: CGPoint(x: x, y: pill.midY - textSize.height / 2), withAttributes: attributes)
    }

    private func appIcon(for window: SCWindow?) -> NSImage? {
        guard let pid = window?.owningApplication?.processID else { return nil }
        if let cached = appIconCache[pid] { return cached }
        guard let icon = NSRunningApplication(processIdentifier: pid)?.icon else { return nil }
        appIconCache[pid] = icon
        return icon
    }

    /// 단계별 조작 안내. 단계가 바뀐 직후 잠깐 보이고 사라져 눈에 익은 사용자를 방해하지 않는다.
    private func drawHint() {
        let elapsed = Date().timeIntervalSince(hintShownAt)
        let alpha: CGFloat
        if elapsed < hintHold {
            alpha = 1
        } else if elapsed < hintHold + hintFade {
            alpha = CGFloat(1 - (elapsed - hintHold) / hintFade)
        } else {
            hintRect = .zero
            return
        }

        let items = selectionLocked ? adjustingHint : idleHint
        let keyAttributes: [NSAttributedString.Key: Any] = [
            .font: hintKeyFont, .foregroundColor: NSColor.white.withAlphaComponent(alpha)
        ]
        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: hintFont12, .foregroundColor: NSColor.white.withAlphaComponent(0.8 * alpha)
        ]
        let padX: CGFloat = 14, height: CGFloat = 36, chipHeight: CGFloat = 20, chipPad: CGFloat = 7
        let labelGap: CGFloat = 6, itemGap: CGFloat = 16
        let measured = items.map { item -> (item: HintItem, key: CGSize, label: CGSize, chip: CGFloat) in
            let key = (item.key as NSString).size(withAttributes: keyAttributes)
            let label = (item.label as NSString).size(withAttributes: labelAttributes)
            return (item, key, label, max(chipHeight, ceil(key.width) + chipPad * 2))
        }
        let width = measured.reduce(padX * 2 + itemGap * CGFloat(max(0, items.count - 1))) {
            $0 + $1.chip + labelGap + ceil($1.label.width)
        }
        let pill = CGRect(x: ((bounds.width - width) / 2).rounded(), y: 52,   // 메뉴 막대 바로 아래
                          width: width, height: height)
        hintRect = pill

        let shape = NSBezierPath(roundedRect: pill, xRadius: height / 2, yRadius: height / 2)
        NSColor(white: 0.05, alpha: 0.8 * alpha).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.14 * alpha).setStroke()
        shape.lineWidth = 1
        shape.stroke()

        var x = pill.minX + padX
        for entry in measured {
            let chip = CGRect(x: x, y: pill.midY - chipHeight / 2, width: entry.chip, height: chipHeight)
            NSColor.white.withAlphaComponent(0.16 * alpha).setFill()
            NSBezierPath(roundedRect: chip, xRadius: 6, yRadius: 6).fill()
            (entry.item.key as NSString).draw(at: CGPoint(x: chip.midX - entry.key.width / 2, y: chip.midY - entry.key.height / 2),
                                              withAttributes: keyAttributes)
            x = chip.maxX + labelGap
            (entry.item.label as NSString).draw(at: CGPoint(x: x, y: pill.midY - entry.label.height / 2),
                                                withAttributes: labelAttributes)
            x += ceil(entry.label.width) + itemGap
        }
    }

    /// 앱의 다른 HUD와 같은 시스템 서체(숫자 고정폭)를 쓴다.
    /// `monospacedSystemFont`는 일부 macOS에서 CT 속성에 nil 폰트를 남겨 `draw` 중 abort 되므로 피한다.
    private func overlayLabelAttributes(weight: NSFont.Weight, size: CGFloat = 11) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight),
            .foregroundColor: NSColor.white
        ]
    }

    #if DEBUG
    /// 개발용: 창 목록 없이 하이라이트 이동·선택·색상 복사 표시를 차례로 보여 준다 (`-DebugStageTo`).
    func debugScenario(_ shot: (String) async -> Void) async {
        cursorInside = true
        cursor = CGPoint(x: bounds.width * 0.3, y: bounds.height * 0.4)
        hintShownAt = Date()
        func hover(_ full: CGRect, header: CGFloat, whole: Bool) {
            let content = CGRect(x: full.minX, y: full.minY + header, width: full.width, height: full.height - header)
            hoveredFullWindowRect = full
            hoveredContentRect = content
            hoveredWindowRect = whole ? full : content
            moveHighlight(to: hoveredWindowRect)
            needsDisplay = true
        }
        hover(CGRect(x: 200, y: 160, width: 900, height: 700), header: 60, whole: false)
        try? await Task.sleep(for: .milliseconds(350))
        await shot("content")
        hover(CGRect(x: bounds.width - 1100, y: 300, width: 800, height: 600), header: 60, whole: true)
        try? await Task.sleep(for: .milliseconds(40))
        await shot("morphing")
        try? await Task.sleep(for: .milliseconds(300))
        await shot("window")
        colorCopiedAt = Date()
        needsDisplay = true
        try? await Task.sleep(for: .milliseconds(100))
        await shot("color")
        colorCopiedAt = nil
        selectInitialRegion(CGRect(x: 300, y: 240, width: 900, height: 560), windowSelection: nil)
        needsDisplay = true
        try? await Task.sleep(for: .milliseconds(350))
        for _ in 0..<5 { _ = nudgeSelection(.right, resizing: false, large: true) }
        try? await Task.sleep(for: .milliseconds(100))
        await shot("adjusting")
    }
    #endif
}
