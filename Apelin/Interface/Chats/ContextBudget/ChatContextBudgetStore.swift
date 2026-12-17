import Foundation

/// App-wide chat context threshold. A nil threshold preserves the existing
/// 75% automatic-compaction behavior; it does not disable compaction.
enum ChatContextBudgetStore {
    static let thresholdDidChangeNotification = Notification.Name("ChatContextBudgetStore.thresholdDidChange")
    static let thresholdTokensUserInfoKey = "thresholdTokens"
    static let isEnabledUserInfoKey = "isEnabled"

    /// One UI unit represents 10,000 tokens.
    static let tokensPerUnit = 10_000
    /// Safe editable range: 10,000 ... 10,000,000 tokens (1 ... 1,000 units).
    static let unitRange = 1...1_000

    private static let enabledKey = "chatContextBudget.enabled"
    private static let unitsKey = "chatContextBudget.thresholdUnits"

    /// Whether the global threshold is active. Defaults to off.
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// Active absolute threshold in tokens; nil means the legacy 75% rule.
    static var thresholdTokens: Int? {
        guard isEnabled,
              let units = UserDefaults.standard.object(forKey: unitsKey) as? Int,
              unitRange.contains(units)
        else { return nil }
        return units * tokensPerUnit
    }

    /// Active threshold in ten-thousands of tokens; nil preserves the legacy threshold.
    static var thresholdTenThousands: Double? {
        thresholdTokens.map { Double($0) / Double(tokensPerUnit) }
    }

    /// Compatibility value in millions of tokens.
    static var thresholdMillions: Double? {
        thresholdTokens.map { Double($0) / 1_000_000 }
    }

    /// Saves an optional absolute threshold. Passing nil restores the legacy
    /// 75% automatic-compaction behavior and clears the stored override.
    /// Invalid, non-10k-aligned, or out-of-range token counts are rejected without mutation.
    @discardableResult
    static func setThresholdTokens(_ tokens: Int?, in defaults: UserDefaults = .standard,
                                  center: NotificationCenter = .default) -> Bool {
        if let tokens {
            guard tokens > 0, tokens % tokensPerUnit == 0 else { return false }
            let units = tokens / tokensPerUnit
            guard unitRange.contains(units) else { return false }
            defaults.set(units, forKey: unitsKey)
            defaults.set(true, forKey: enabledKey)
        } else {
            defaults.set(false, forKey: enabledKey)
            defaults.removeObject(forKey: unitsKey)
        }
        center.post(name: thresholdDidChangeNotification, object: nil, userInfo: [
            isEnabledUserInfoKey: tokens != nil,
            thresholdTokensUserInfoKey: tokens.map { $0 as Any } ?? NSNull(),
        ])
        return true
    }

    /// Test/support accessor for an isolated UserDefaults suite.
    static func thresholdTokens(in defaults: UserDefaults) -> Int? {
        guard defaults.bool(forKey: enabledKey),
              let units = defaults.object(forKey: unitsKey) as? Int,
              unitRange.contains(units)
        else { return nil }
        return units * tokensPerUnit
    }
}

/// Strict integer parsing and bounds shared by UI and tests/wiring.
enum ChatContextBudgetValue {
    enum ValidationError: Error, Equatable {
        case empty, notWholeNumber, outOfRange
    }

    static func units(from text: String) -> Result<Int, ValidationError> {
        guard !text.isEmpty else { return .failure(.empty) }
        var value = 0
        for scalar in text.unicodeScalars {
            guard scalar.value >= 48, scalar.value <= 57 else { return .failure(.notWholeNumber) }
            let digit = Int(scalar.value - 48)
            guard value <= (Int.max - digit) / 10 else { return .failure(.outOfRange) }
            value = value * 10 + digit
        }
        guard ChatContextBudgetStore.unitRange.contains(value) else { return .failure(.outOfRange) }
        return .success(value)
    }
}
