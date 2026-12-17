import SnapKit
import UIKit

/// Context values supplied by the chat/runtime layer. Nil deliberately means
/// unknown; the dashboard never fabricates usage.
struct ChatDashboardContext {
    let usedTokens: Int?
    let windowTokens: Int?
    let isEstimated: Bool

    static let unknown = ChatDashboardContext(usedTokens: nil, windowTokens: nil, isEstimated: false)
}

/// Compact chat header. The model menu is injected by ChatController so this
/// view reuses the existing account/model loading path and never handles keys.
final class ChatDashboardView: UIView {
    let modelButton = UIButton(type: .system)
    let balanceButton = UIButton(type: .system)
    let contextButton = UIButton(type: .system)
    let progressView = UIProgressView(progressViewStyle: .default)

    var onModelMenu: ((@escaping ([UIMenuElement]) -> Void) -> Void)? {
        didSet { installModelMenu() }
    }
    var onBalance: (() -> Void)?
    var onContext: (() -> Void)?

    private let contextLabel = UILabel()
    private let modelSubtitle = UILabel()
    private var context = ChatDashboardContext.unknown

    init() {
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init()") }

    private func build() {
        backgroundColor = .clear
        let modelStack = UIStackView(arrangedSubviews: [modelButton, modelSubtitle])
        modelStack.axis = .vertical
        modelStack.alignment = .leading
        modelStack.spacing = 0
        modelButton.setTitle(String(localized: "Select Model"), for: .normal)
        modelButton.setImage(UIImage(systemName: "chevron.down"), for: .normal)
        var modelConfiguration = UIButton.Configuration.plain()
        modelConfiguration.image = UIImage(systemName: "chevron.down")
        modelConfiguration.imagePadding = 6
        modelConfiguration.contentInsets = .zero
        modelButton.configuration = modelConfiguration
        modelButton.accessibilityLabel = String(localized: "Select Model")
        modelSubtitle.font = .preferredFont(forTextStyle: .caption2)
        modelSubtitle.textColor = .secondaryLabel
        modelSubtitle.adjustsFontForContentSizeCategory = true

        balanceButton.setImage(UIImage(systemName: "creditcard"), for: .normal)
        balanceButton.setTitle(String(localized: "Balance"), for: .normal)
        balanceButton.titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        balanceButton.accessibilityLabel = String(localized: "Account balance")
        balanceButton.addAction(UIAction { [weak self] _ in self?.onBalance?() }, for: .touchUpInside)

        contextLabel.font = .preferredFont(forTextStyle: .caption1)
        contextLabel.textColor = .secondaryLabel
        contextLabel.adjustsFontForContentSizeCategory = true
        contextButton.addSubview(contextLabel)
        contextLabel.snp.makeConstraints { $0.edges.equalToSuperview() }
        contextButton.accessibilityLabel = String(localized: "Context usage")
        contextButton.addAction(UIAction { [weak self] _ in self?.onContext?() }, for: .touchUpInside)
        progressView.progressTintColor = .tintColor
        progressView.trackTintColor = .tertiarySystemFill
        progressView.layer.cornerRadius = 2
        progressView.clipsToBounds = true

        addSubview(modelStack)
        addSubview(balanceButton)
        addSubview(progressView)
        addSubview(contextButton)
        modelStack.snp.makeConstraints {
            $0.leading.equalToSuperview().inset(16); $0.top.equalToSuperview().offset(7); $0.trailing.lessThanOrEqualTo(balanceButton.snp.leading).offset(-8)
        }
        balanceButton.snp.makeConstraints {
            $0.trailing.equalToSuperview().inset(16); $0.centerY.equalTo(modelButton.snp.centerY); $0.height.greaterThanOrEqualTo(32)
        }
        progressView.snp.makeConstraints {
            $0.leading.equalToSuperview().inset(16); $0.trailing.equalToSuperview().inset(16); $0.top.equalTo(modelStack.snp.bottom).offset(5); $0.height.equalTo(4)
        }
        contextButton.snp.makeConstraints {
            $0.leading.equalToSuperview().inset(16); $0.top.equalTo(progressView.snp.bottom).offset(3); $0.trailing.equalToSuperview().inset(16); $0.bottom.equalToSuperview().inset(5); $0.height.greaterThanOrEqualTo(18)
        }
        setContext(.unknown)
    }

    private func installModelMenu() {
        guard onModelMenu != nil else { modelButton.menu = nil; return }
        modelButton.showsMenuAsPrimaryAction = true
        modelButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            self?.onModelMenu?(completion) ?? completion([])
        }])
    }

    func setModel(_ selection: ComposerModelSelection?) {
        modelButton.setTitle(selection?.model ?? String(localized: "Select Model"), for: .normal)
        modelSubtitle.text = selection?.provider.displayName
        modelButton.accessibilityValue = selection?.model
    }

    func setContext(_ value: ChatDashboardContext) {
        context = value
        guard let used = value.usedTokens, let window = value.windowTokens, window > 0 else {
            progressView.progress = 0
            contextLabel.text = String(localized: "Context: --")
            contextLabel.accessibilityValue = String(localized: "Unknown")
            return
        }
        let fraction = min(max(Float(Double(used) / Double(window)), 0), 1)
        progressView.progress = fraction
        let marker = value.isEstimated ? "~" : ""
        contextLabel.text = String(localized: "Context \(marker)\(Self.tenThousands(used))/\(Self.tenThousands(window)) 万 Token")
        contextLabel.accessibilityValue = contextLabel.text
    }

    private static func tenThousands(_ tokens: Int) -> String {
        let value = Double(tokens) / 10_000
        return value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}
