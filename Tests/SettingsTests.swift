import XCTest

final class SettingsTests: XCTestCase {
    func testInvalidFolderDoesNotReplacePreviousSelection() throws {
        let suite = "com.goldenrabbit.settings-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("/previous-selection", forKey: "libraryDirectoryPath")
        let settings = Settings(defaults: defaults)
        XCTAssertThrowsError(try settings.setLibraryDirectory(URL(string: "https://example.invalid/folder")!))
        XCTAssertEqual(defaults.string(forKey: "libraryDirectoryPath"), "/previous-selection")
    }

    func testInstantRedPenModeDefaultsFalsePersistsAndPostsNotification() throws {
        let suite = "com.goldenrabbit.settings-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults)
        XCTAssertFalse(settings.instantRedPenMode)

        var notified = 0
        let token = NotificationCenter.default.addObserver(forName: .instantRedPenModeDidChange, object: nil, queue: nil) { _ in
            notified += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        settings.instantRedPenMode = true
        XCTAssertTrue(settings.instantRedPenMode)
        XCTAssertEqual(notified, 1)

        // 같은 값 재설정 시 중복 알림 방지
        settings.instantRedPenMode = true
        XCTAssertEqual(notified, 1)

        settings.instantRedPenMode = false
        XCTAssertFalse(settings.instantRedPenMode)
        XCTAssertEqual(notified, 2)
    }

}
