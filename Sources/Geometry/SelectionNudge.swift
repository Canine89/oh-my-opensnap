import CoreGraphics

/// 방향키로 선택 영역을 픽셀 단위로 다듬는다. 좌표는 좌상단 원점(point), 한 걸음은 화면 픽셀 기준이다.
/// - 방향키: 이동 / ⌥방향키: 오른쪽·아래 변을 움직여 크기 조절 / ⇧: 10픽셀씩
enum SelectionNudge {
    enum Direction {
        case left, right, up, down

        init?(keyCode: UInt16) {
            switch keyCode {
            case 123: self = .left
            case 124: self = .right
            case 125: self = .down
            case 126: self = .up
            default: return nil
            }
        }
    }

    static func apply(_ rect: CGRect, _ direction: Direction, resizing: Bool, large: Bool,
                      scale: CGFloat, in bounds: CGRect) -> CGRect {
        let step = (large ? 10 : 1) / max(scale, 1)
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        switch direction {
        case .left: dx = -step
        case .right: dx = step
        case .up: dy = -step
        case .down: dy = step
        }

        var result = rect
        if resizing {
            // 확정할 수 있는 최소 크기(2pt 초과) 아래로는 줄이지 않는다.
            let minimum: CGFloat = 3
            result.size.width = max(min(minimum, rect.width), min(rect.width + dx, bounds.maxX - rect.minX))
            result.size.height = max(min(minimum, rect.height), min(rect.height + dy, bounds.maxY - rect.minY))
        } else {
            result.origin.x = max(bounds.minX, min(rect.minX + dx, bounds.maxX - rect.width))
            result.origin.y = max(bounds.minY, min(rect.minY + dy, bounds.maxY - rect.height))
        }
        return result
    }
}
