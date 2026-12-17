# Chat context threshold — wiring and behavior

The settings screen is integrated into `SettingsViewController`; the chat dashboard opens it from the context progress row. The app target uses a filesystem-synchronized `Apelin` source group, so the Swift sources are picked up automatically. Deployment target remains iOS 16.

## Consume the global threshold

Read `ChatContextBudgetStore.thresholdTokens` (optional `Int`) where chat compaction policy is resolved. A `nil` value preserves the existing 75% automatic-compaction behavior; it does not disable compaction. `thresholdTenThousands` gives the active value in 10,000-token units. `thresholdMillions` remains as a compatibility helper. Listen for `thresholdDidChangeNotification` if a live policy needs refreshing; `userInfo` includes `isEnabled` and `thresholdTokens` (an `Int`, or `NSNull` when off).

## Persistence and validation

Defaults keys are `chatContextBudget.enabled` and `chatContextBudget.thresholdUnits`. Default is off, meaning legacy 75% behavior. Values use whole units of 10,000 tokens, inclusive safe range 1–1,000 (10,000–10,000,000 tokens). Invalid, overflowed, fractional, signed, empty, or out-of-range input is rejected without changing stored settings. Saving while off clears the optional absolute threshold.

## Optional focused unit tests

`ChatContextBudgetStoreTests.swift` contains XCTest cases guarded by `CHAT_CONTEXT_BUDGET_TESTS` and covers parser bounds/overflow, persistence, invalid-write nonmutation, and notification payload.
