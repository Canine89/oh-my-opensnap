import XCTest
import AppKit

/// 키보드로 다듬는 선택 영역·입력 소스와 무관한 단축키·화면 좌표 변환·표시 애니메이션 정리 회귀 테스트.
final class InteractionTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)

    func testNudgeMovesByOneScreenPixel() {
        let rect = CGRect(x: 100, y: 100, width: 50, height: 40)
        XCTAssertEqual(SelectionNudge.apply(rect, .right, resizing: false, large: false, scale: 2, in: bounds),
                       CGRect(x: 100.5, y: 100, width: 50, height: 40))
        XCTAssertEqual(SelectionNudge.apply(rect, .up, resizing: false, large: true, scale: 1, in: bounds),
                       CGRect(x: 100, y: 90, width: 50, height: 40))
    }

    func testNudgeStaysInsideTheDisplay() {
        let corner = CGRect(x: 352, y: 262, width: 48, height: 38)
        XCTAssertEqual(SelectionNudge.apply(corner, .right, resizing: false, large: true, scale: 1, in: bounds), corner)
        XCTAssertEqual(SelectionNudge.apply(corner, .down, resizing: true, large: true, scale: 1, in: bounds), corner)
        let origin = CGRect(x: 2, y: 3, width: 48, height: 38)
        XCTAssertEqual(SelectionNudge.apply(origin, .left, resizing: false, large: true, scale: 1, in: bounds).minX, 0)
        XCTAssertEqual(SelectionNudge.apply(origin, .up, resizing: false, large: true, scale: 1, in: bounds).minY, 0)
    }

    func testNudgeResizeKeepsOriginAndMinimumSize() {
        let rect = CGRect(x: 10, y: 10, width: 6, height: 20)
        let wider = SelectionNudge.apply(rect, .right, resizing: true, large: false, scale: 1, in: bounds)
        XCTAssertEqual(wider, CGRect(x: 10, y: 10, width: 7, height: 20))
        let narrower = SelectionNudge.apply(rect, .left, resizing: true, large: true, scale: 1, in: bounds)
        XCTAssertEqual(narrower, CGRect(x: 10, y: 10, width: 3, height: 20))
    }

    func testShortcutLetterIgnoresKoreanInputSource() {
        XCTAssertEqual(ShortcutLetter.resolve(characters: "ㄱ", keyCode: 15), "r")
        XCTAssertEqual(ShortcutLetter.resolve(characters: "ㄴ", keyCode: 1), "s")
        XCTAssertEqual(ShortcutLetter.resolve(characters: "R", keyCode: 15), "r")
        // Dvorak처럼 라틴 글자가 들어오면 키 위치가 아니라 글자를 따른다.
        XCTAssertEqual(ShortcutLetter.resolve(characters: "p", keyCode: 15), "p")
        XCTAssertEqual(ShortcutLetter.resolve(characters: "=", keyCode: 24), "=")
        XCTAssertNil(ShortcutLetter.resolve(characters: nil, keyCode: 200))
    }

    func testViewRectConvertsToScreenCoordinatesOnSecondaryDisplay() {
        let screen = CGRect(x: 2560, y: -200, width: 1920, height: 1080)
        XCTAssertEqual(ScreenGeometry.screenRect(CGRect(x: 10, y: 20, width: 300, height: 100), screenFrame: screen),
                       CGRect(x: 2570, y: 760, width: 300, height: 100))
    }

    /// 드래그로 고른 영역이 방향키로 움직이고, 핸들 애니메이션이 도는 중에 닫아도 오버레이가 남지 않아야 한다.
    /// (CADisplayLink는 대상 뷰를 강하게 잡으므로 끊지 않으면 정지 화면 비트맵째 샌다.)
    @MainActor
    func testArrowKeyNudgesSelectionAndOverlayDeallocatesMidAnimation() throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("테스트 환경에 디스플레이가 없습니다")
        }
        weak var weakView: OverlayView?
        var selections: [CGRect] = []

        try autoreleasepool {
            let window = OverlayWindow(screen: screen, frozenImage: nil)
            let view = window.captureView
            weakView = view
            view.scale = 2
            view.onSelectionChanged = { selections.append($0) }

            view.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 100, y: 300), in: window))
            view.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: 300, y: 200), in: window))
            view.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 300, y: 200), in: window))

            XCTAssertTrue(view.handleKey(try key(124, in: window)))
            let first = try XCTUnwrap(selections.last)
            XCTAssertTrue(view.handleKey(try key(124, in: window)))
            let second = try XCTUnwrap(selections.last)
            XCTAssertEqual(second.minX - first.minX, 0.5, accuracy: 0.001)
            XCTAssertEqual(second.size, first.size)

            XCTAssertTrue(view.handleKey(try key(125, flags: [.option, .shift], in: window)))
            let third = try XCTUnwrap(selections.last)
            XCTAssertEqual(third.height - second.height, 5, accuracy: 0.001)
            XCTAssertEqual(third.origin, second.origin)

            XCTAssertFalse(view.handleKey(try key(124, flags: .command, in: window)), "⌘ 조합은 오버레이가 먹지 않는다")
            window.tearDown()
        }
        XCTAssertNil(weakView, "애니메이션 도중 닫아도 OverlayView가 즉시 해제되어야 한다")
    }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                         clickCount: 1, pressure: 1))
    }

    @MainActor
    private func key(_ code: UInt16, flags: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, characters: "",
                                       charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
    }
}
