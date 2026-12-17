#if CHAT_CONTEXT_BUDGET_TESTS
import Foundation
import XCTest

final class ChatContextBudgetStoreTests: XCTestCase {
    private func isolatedDefaults() -> UserDefaults {
        let suite = "ChatContextBudgetStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testUnitsRequireWholeASCIIIntegerWithinSafeRange() {
        XCTAssertEqual(tryValue("1"), 1)
        XCTAssertEqual(tryValue("1000"), 1_000)
        XCTAssertEqual(ChatContextBudgetValue.units(from: "0"), .failure(.outOfRange))
        XCTAssertEqual(ChatContextBudgetValue.units(from: "1001"), .failure(.outOfRange))
        XCTAssertEqual(ChatContextBudgetValue.units(from: "1.5"), .failure(.notWholeNumber))
        XCTAssertEqual(ChatContextBudgetValue.units(from: "-1"), .failure(.notWholeNumber))
        XCTAssertEqual(ChatContextBudgetValue.units(from: ""), .failure(.empty))
        XCTAssertEqual(ChatContextBudgetValue.units(from: "999999999999999999999999"), .failure(.outOfRange))
        XCTAssertEqual(ChatContextBudgetValue.units(from: "１２"), .failure(.notWholeNumber))
    }

    func testSaveAndClearArePersistentAndClearRemovesValue() {
        let defaults = isolatedDefaults()
        XCTAssertTrue(ChatContextBudgetStore.setThresholdTokens(500_000, in: defaults, center: NotificationCenter()))
        XCTAssertTrue(defaults.bool(forKey: "chatContextBudget.enabled"))
        XCTAssertEqual(ChatContextBudgetStore.thresholdTokens(in: defaults), 500_000)
        XCTAssertTrue(ChatContextBudgetStore.setThresholdTokens(nil, in: defaults, center: NotificationCenter()))
        XCTAssertFalse(defaults.bool(forKey: "chatContextBudget.enabled"))
        XCTAssertNil(defaults.object(forKey: "chatContextBudget.thresholdUnits"))
        XCTAssertNil(ChatContextBudgetStore.thresholdTokens(in: defaults))
    }

    func testInvalidWriteDoesNotMutateAndDoesNotNotify() {
        let defaults = isolatedDefaults()
        let center = NotificationCenter()
        var notifications = 0
        let token = center.addObserver(forName: ChatContextBudgetStore.thresholdDidChangeNotification, object: nil, queue: nil) { _ in
            notifications += 1
        }
        defer { center.removeObserver(token) }
        XCTAssertFalse(ChatContextBudgetStore.setThresholdTokens(10_001, in: defaults, center: center))
        XCTAssertFalse(ChatContextBudgetStore.setThresholdTokens(0, in: defaults, center: center))
        XCTAssertNil(defaults.object(forKey: "chatContextBudget.enabled"))
        XCTAssertEqual(notifications, 0)
    }

    func testNotificationCarriesEnabledAndThreshold() {
        let defaults = isolatedDefaults()
        let center = NotificationCenter()
        var received: [String: Any]?
        let token = center.addObserver(forName: ChatContextBudgetStore.thresholdDidChangeNotification, object: nil, queue: nil) { note in
            received = note.userInfo
        }
        defer { center.removeObserver(token) }
        XCTAssertTrue(ChatContextBudgetStore.setThresholdTokens(10_000, in: defaults, center: center))
        XCTAssertEqual(received?[ChatContextBudgetStore.isEnabledUserInfoKey] as? Bool, true)
        XCTAssertEqual(received?[ChatContextBudgetStore.thresholdTokensUserInfoKey] as? Int, 10_000)
        XCTAssertTrue(ChatContextBudgetStore.setThresholdTokens(nil, in: defaults, center: center))
        XCTAssertEqual(received?[ChatContextBudgetStore.isEnabledUserInfoKey] as? Bool, false)
        XCTAssertTrue(received?[ChatContextBudgetStore.thresholdTokensUserInfoKey] is NSNull)
    }

    private func tryValue(_ text: String) -> Int? {
        guard case let .success(value) = ChatContextBudgetValue.units(from: text) else { return nil }
        return value
    }
}
#endif
