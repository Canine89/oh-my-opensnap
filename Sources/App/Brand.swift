import AppKit

/// Oh-my-opensnap 브랜드 상수.
enum Brand {
    static let name = "Oh-my-opensnap"
    static var tagline: String { loc("Fast, precise screen capture", "빠르고 정밀한 화면 캡처") }

    /// 브랜드 레드. 캡처 프레임과 주요 동작에만 쓰는 단일 강조색이다.
    static let red = NSColor(srgbRed: 0.88, green: 0.20, blue: 0.18, alpha: 1)
    static let darkSurface = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.12, alpha: 1)
    static let darkRaisedSurface = NSColor(srgbRed: 0.17, green: 0.18, blue: 0.20, alpha: 1)

    /// 모서리 규칙은 둘뿐이다: 표면(창·HUD·카드)은 18, 그 안의 요소(버튼·알약·셀)는 9.
    /// 안쪽 여백(약 10pt)만큼 줄어든 동심 모서리라 macOS 26의 둥근 창과 결이 맞는다.
    static let cornerRadius: CGFloat = 18
    static let innerCornerRadius: CGFloat = 9

    /// 저장 폴더 이름 (Application Support 또는 레거시 바탕화면 하위).
    static let folderName = "oh-my-opensnap"
}
