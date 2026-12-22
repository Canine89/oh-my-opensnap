import AppKit

/// 글자 하나짜리 단축키(R·S·V…)를 입력 소스와 무관하게 읽는다.
/// 한글 입력 상태에서는 R 키가 "ㄱ"으로 들어와 글자 비교만으로는 단축키가 먹지 않는다 →
/// 라틴 글자가 아니면 키의 물리적 위치(ANSI)로 판단한다. Dvorak 같은 라틴 배열은 입력된 글자를 그대로 존중한다.
enum ShortcutLetter {
    private static let ansiLetters: [UInt16: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
        11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 31: "o", 32: "u",
        34: "i", 35: "p", 37: "l", 38: "j", 40: "k", 45: "n", 46: "m"
    ]

    static func resolve(characters: String?, keyCode: UInt16) -> String? {
        let typed = characters?.lowercased()
        if let typed, !typed.isEmpty, typed.unicodeScalars.allSatisfy(\.isASCII) { return typed }
        return ansiLetters[keyCode] ?? typed
    }
}

extension NSEvent {
    /// keyDown/keyUp 이벤트에만 쓴다.
    var shortcutLetter: String? {
        ShortcutLetter.resolve(characters: charactersIgnoringModifiers, keyCode: keyCode)
    }
}
