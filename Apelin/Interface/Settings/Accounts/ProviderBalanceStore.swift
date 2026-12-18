import ApelinProtocol
import SnapKit
import Then
import UIKit

extension Notification.Name {
    static let providerBalancesChanged = Notification.Name("wiki.qaq.apelin.providerBalancesChanged")
}

/// Last known balances per endpoint, refreshed on the account's own interval.
@MainActor
final class ProviderBalanceStore {
    static let shared = ProviderBalanceStore()

    struct Snapshot {
        var response: AgentBalanceResponse
        var fetchedAt: Date
        var remaining: Decimal?
        var currency: String?
    }

    private var snapshots: [AgentProvider: Snapshot] = [:]
    private var inflight: [AgentProvider: Task<Snapshot?, Never>] = [:]
    private let defaultsKey = "provider.balance.cache"

    private init() { load() }

    /// Cached value without touching the network, for first paint.
    func snapshot(for provider: AgentProvider) -> Snapshot? {
        snapshots[provider]
    }

    func summary(for provider: AgentProvider) -> String? {
        guard let snapshot = snapshots[provider] else { return nil }
        return Self.summary(snapshot.response)
    }

    func isStale(_ snapshot: Snapshot, minutes: Int) -> Bool {
        Date().timeIntervalSince(snapshot.fetchedAt) >= Double(max(minutes, 5)) * 60
    }

    /// Queries when due (or when forced) and returns the newest snapshot.
    @discardableResult
    func refresh(_ provider: AgentProvider, minutes: Int, force: Bool = false) async -> Snapshot? {
        if !force, let current = snapshots[provider], !isStale(current, minutes: minutes) {
            return current
        }
        if let running = inflight[provider] { return await running.value }
        let task = Task<Snapshot?, Never> { [weak self] in
            guard let response = try? await ApelinService.app.agentBalance(provider: provider) else { return nil }
            guard let self else { return nil }
            let snapshot = Snapshot(
                response: response, fetchedAt: Date(),
                remaining: response.balances.first.flatMap { Decimal(string: $0.remaining) },
                currency: response.balances.first?.currency,
            )
            snapshots[provider] = snapshot
            save()
            NotificationCenter.default.post(name: .providerBalancesChanged, object: nil)
            return snapshot
        }
        inflight[provider] = task
        let result = await task.value
        inflight[provider] = nil
        return result
    }

    /// Drops a cached value, e.g. after the endpoint is deleted.
    func forget(_ provider: AgentProvider) {
        snapshots[provider] = nil
        inflight[provider] = nil
        save()
        NotificationCenter.default.post(name: .providerBalancesChanged, object: nil)
    }

    static func amount(_ snapshot: Snapshot) -> String? {
        guard let remaining = snapshot.remaining else { return nil }
        let symbol = Self.symbol(for: snapshot.currency)
        let formatter = NumberFormatter().then {
            $0.locale = Locale(identifier: "en_US_POSIX")
            $0.numberStyle = .decimal
            $0.minimumFractionDigits = 2
            $0.maximumFractionDigits = 2
        }
        let text = formatter.string(from: NSDecimalNumber(decimal: remaining))
        return symbol + (text ?? NSDecimalNumber(decimal: remaining).stringValue)
    }

    static func symbol(for currency: String?) -> String {
        switch currency ?? "" {
        case "USD": "US$"
        case "CNY": "CN¥"
        case "EUR": "€"
        case "": ""
        case let other: other + " "
        }
    }

    static func summary(_ response: AgentBalanceResponse) -> String? {
        guard let amount = response.balances.first else {
            return response.status == .available ? String(localized: "No Balance") : nil
        }
        let symbol = Self.symbol(for: amount.currency)
        let value = Decimal(string: amount.remaining) ?? 0
        let formatter = NumberFormatter().then {
            $0.locale = Locale(identifier: "en_US_POSIX")
            $0.numberStyle = .decimal
            $0.minimumFractionDigits = 2
            $0.maximumFractionDigits = 2
        }
        return symbol + (formatter.string(from: NSDecimalNumber(decimal: value)) ?? amount.remaining)
    }

    private struct StoredEntry: Codable {
        var provider: String
        var response: AgentBalanceResponse
        var at: Double
    }

    private func save() {
        let entries: [StoredEntry] = snapshots.compactMap { provider, snapshot in
            StoredEntry(provider: provider.rawValue, response: snapshot.response, at: snapshot.fetchedAt.timeIntervalSince1970)
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let entries = try? JSONDecoder().decode([StoredEntry].self, from: data) else { return }
        for entry in entries {
            guard let provider = AgentProvider(rawValue: entry.provider) else { continue }
            snapshots[provider] = Snapshot(
                response: entry.response, fetchedAt: Date(timeIntervalSince1970: entry.at),
                remaining: entry.response.balances.first.flatMap { Decimal(string: $0.remaining) },
                currency: entry.response.balances.first?.currency,
            )
        }
    }
}

/// One signed-in endpoint: colored mark, name, group chip, platform line and balance pill.
final class ProviderAccountCell: UITableViewCell {
    private let mark = UILabel()
    private let titleLabel = UILabel()
    private let chip = UIView()
    private let chipDot = UIView()
    private let chipLabel = UILabel()
    private let detailLabel = UILabel()
    private let balanceLabel = PaddingLabel()
    private let menuButton = UIButton(type: .system)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear

        mark.do {
            $0.textAlignment = .center
            $0.font = .systemFont(ofSize: 17, weight: .semibold)
            $0.textColor = .white
            $0.layer.cornerRadius = 9
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
        }
        titleLabel.do {
            $0.font = .preferredFont(forTextStyle: .headline)
            $0.adjustsFontForContentSizeCategory = true
            $0.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
        chip.do {
            $0.layer.cornerRadius = 7
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
        }
        chipDot.do {
            $0.layer.cornerRadius = 3
            $0.clipsToBounds = true
        }
        chipLabel.do {
            $0.font = .preferredFont(forTextStyle: .footnote)
            $0.adjustsFontForContentSizeCategory = true
        }
        detailLabel.do {
            $0.font = .preferredFont(forTextStyle: .subheadline)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.numberOfLines = 1
            $0.lineBreakMode = .byTruncatingMiddle
        }
        balanceLabel.do {
            $0.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            $0.adjustsFontForContentSizeCategory = true
            $0.layer.cornerRadius = 7
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
        }
        menuButton.do {
            $0.setImage(UIImage(systemName: "ellipsis"), for: .normal)
            $0.tintColor = .secondaryLabel
            $0.showsMenuAsPrimaryAction = true
            $0.frame = CGRect(x: 0, y: 0, width: 28, height: 44)
        }

        let chipRow = UIStackView.make([chipDot, chipLabel], axis: .horizontal, spacing: 4, alignment: .center)
        chip.addSubview(chipRow)
        chipRow.snp.makeConstraints { $0.edges.equalTo(UIEdgeInsets(top: 2, left: 7, bottom: 2, right: 7)) }
        chipDot.snp.makeConstraints { $0.size.equalTo(CGSize(width: 6, height: 6)) }

        let titleRow = UIStackView.make([titleLabel, chip], axis: .horizontal, spacing: 6, alignment: .center)
        let textColumn = UIStackView.make([titleRow, detailLabel], spacing: 3)
        let trailing = UIStackView.make([balanceLabel, menuButton], axis: .horizontal, spacing: 6, alignment: .center)
        let row = UIStackView.make([mark, textColumn, trailing], axis: .horizontal, spacing: 12, alignment: .center)
        textColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        contentView.addSubview(row)
        row.snp.makeConstraints { $0.edges.equalTo(contentView.layoutMarginsGuide) }
        mark.snp.makeConstraints { $0.size.equalTo(CGSize(width: 38, height: 38)) }
        mark.setContentHuggingPriority(.required, for: .horizontal)
        menuButton.setContentHuggingPriority(.required, for: .horizontal)
        balanceLabel.setContentHuggingPriority(.required, for: .horizontal)
        chipLabel.setContentHuggingPriority(.required, for: .horizontal)
        accessibilityElements = [titleLabel, detailLabel, balanceLabel, menuButton]
    }

    @available(*, unavailable) required init?(coder: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    struct Content {
        var name: String
        var group: String?
        var color: String?
        var platform: String
        var host: String?
        var balance: String?
        var balanceTint: UIColor?
        var placeholderBalance = false
        var menu: UIMenu?
    }

    func show(_ content: Content) {
        let tint = Self.color(content.color)
        mark.backgroundColor = tint.withAlphaComponent(0.85)
        mark.text = Self.initial(content.name)
        titleLabel.text = content.name
        if let group = content.group, !group.isEmpty {
            chip.isHidden = false
            chip.backgroundColor = tint.withAlphaComponent(0.16)
            chipDot.backgroundColor = tint
            chipLabel.text = group
            chipLabel.textColor = tint
        } else {
            chip.isHidden = true
        }
        detailLabel.text = content.host.map { "\(content.platform), \($0)" } ?? content.platform
        if let balance = content.balance, !balance.isEmpty {
            balanceLabel.isHidden = false
            balanceLabel.text = balance
            balanceLabel.textColor = content.balanceTint ?? .secondaryLabel
            balanceLabel.backgroundColor = (content.balanceTint ?? .secondaryLabel).withAlphaComponent(0.15)
        } else {
            balanceLabel.isHidden = true
        }
        if balanceLabel.isHidden, content.placeholderBalance {
            // Not queried yet: keep the pill's footprint so the row does not jump when a value lands.
            balanceLabel.isHidden = false
            balanceLabel.text = "…"
            balanceLabel.textColor = .secondaryLabel
            balanceLabel.backgroundColor = UIColor.secondaryLabel.withAlphaComponent(0.15)
        }
        menuButton.menu = content.menu
        menuButton.isHidden = content.menu == nil
        // The row is read through its labels and menu, so it is not one element itself.
        accessibilityElements = [titleLabel, detailLabel, chipLabel, balanceLabel, menuButton].filter { !$0.isHidden }
    }

    static func color(_ value: String?) -> UIColor {
        switch value {
        case "orange": .systemOrange
        case "green": .systemGreen
        case "purple": .systemPurple
        case "gray": .systemGray
        default: .systemBlue
        }
    }

    static func initial(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        // Chinese names read better as the first character; Latin names as the first letter.
        return first.isASCII ? String(first).uppercased() : String(first)
    }

    static func balanceTint(remaining: Decimal?, threshold: String?) -> UIColor? {
        guard let remaining else { return nil }
        let limit = threshold.flatMap { Decimal(string: $0) }
        if remaining <= 0 { return .systemOrange }
        if let limit, remaining < limit { return .systemOrange }
        return .systemGreen
    }
}

/// Label with symmetric padding, used for the balance pill.
final class PaddingLabel: UILabel {
    var insets = UIEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
    }
}