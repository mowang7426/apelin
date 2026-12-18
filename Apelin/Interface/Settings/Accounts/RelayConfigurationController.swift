import ApelinProtocol
import SnapKit
import Then
import UIKit

/// Accounts and API groups for one endpoint, in request order.
final class RelayConfigurationController: FormTableController {
    var onSave: (([AgentRelayAccount]) -> Void)?

    private var rows: [AgentRelayAccount]
    private let existingIDs: Set<String>
    private var saved = false

    init(accounts: [AgentRelayAccount]) {
        rows = accounts
        existingIDs = Set(accounts.map(\.id))
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Accounts & API Groups")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = .icon(systemName: "plus", label: String(localized: "Add Account")) { [weak self] in self?.add() }
        apply(animatingDifferences: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Persist on the way back so the key form always carries the newest list.
        if isMovingFromParent || isBeingDismissed, !saved {
            commit()
        }
    }

    @objc private dynamic func apply(animatingDifferences: Bool) {
        var items: [FormRow] = rows.enumerated().map { index, account in
            .value(
                account.id, title: account.name,
                detail: account.enabled ? String(localized: "Enabled") : String(localized: "Disabled"),
                detailColor: account.enabled ? .secondaryLabel : .tertiaryLabel,
                accessory: .disclosureIndicator,
                swipe: { [weak self] in self?.swipe(index) },
                onSelect: { [weak self] in self?.edit(index) },
            )
        }
        if items.isEmpty {
            items = [.value("empty", title: String(localized: "No Accounts"), detail: String(localized: "Add an enabled account to this API group first."), style: .stacked, detailColor: .secondaryLabel)]
        }
        items.append(.action("add", title: String(localized: "Add Account")) { [weak self] in self?.add() })
        apply([
            FormSection(
                "accounts",
                footer: String(localized: "Requests use these keys in order. A rejected key is skipped for the next request."),
                rows: items,
            ),
        ], animatingDifferences: animatingDifferences)
    }

    private func swipe(_ index: Int) -> UISwipeActionsConfiguration {
        .destructive(String(localized: "Delete"), symbol: "trash") { [weak self] done in
            guard let self, rows.indices.contains(index) else { return done(true) }
            rows.remove(at: index)
            apply(animatingDifferences: true)
            commit()
            done(true)
        }
    }

    private func add() {
        edit(nil)
    }

    private func edit(_ index: Int?) {
        let account = index.flatMap { rows.indices.contains($0) ? rows[$0] : nil }
        let editor = RelayAccountEditorController(account: account)
        editor.onSave = { [weak self] saved in
            guard let self else { return }
            if let index, rows.indices.contains(index) {
                rows[index] = saved
            } else {
                rows.append(saved)
            }
            apply(animatingDifferences: true)
            commit()
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    private func commit() {
        saved = true
        onSave?(rows)
    }
}

/// Name, key and enabled state for one relay account.
final class RelayAccountEditorController: FormTableController {
    var onSave: ((AgentRelayAccount) -> Void)?

    private let account: AgentRelayAccount?
    private let nameField = UITextField.formField(placeholder: "Name", accessibilityLabel: "Name", autocapitalization: .words)
    private let keyField = UITextField.formField(placeholder: "API Key", accessibilityLabel: "API Key", secure: true, keyboard: .asciiCapable)
    private var enabled: Bool

    init(account: AgentRelayAccount?) {
        self.account = account
        enabled = account?.enabled ?? true
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = account == nil ? String(localized: "Add Account") : String(localized: "Edit")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = .text(String(localized: "Save")) { [weak self] in self?.save() }
        nameField.text = account?.name
        keyField.text = account?.apiKey
        nameField.addAction(UIAction { [weak self] _ in self?.updateSave() }, for: .editingChanged)
        keyField.addAction(UIAction { [weak self] _ in self?.updateSave() }, for: .editingChanged)
        apply([
            FormSection("identity", footer: String(localized: "Enter an account name and a valid API key."), rows: [
                .view("name", cell: ProviderFieldRow(title: String(localized: "Name"), field: nameField) { [weak self] in self?.updateSave() },
                      selectable: true, onSelect: { [weak self] in self?.nameField.becomeFirstResponder() }),
                .view("key", cell: ProviderFieldRow(title: String(localized: "API Key"), field: keyField) { [weak self] in self?.updateSave() },
                      selectable: true, onSelect: { [weak self] in self?.keyField.becomeFirstResponder() }),
            ]),
            FormSection("state", rows: [
                .toggle("enabled", title: String(localized: "Enabled"), isOn: enabled) { [weak self] isOn in
                    self?.enabled = isOn
                },
            ]),
        ], animatingDifferences: false)
        updateSave()
    }

    @objc private dynamic func updateSave() {
        let name = (nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (keyField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        navigationItem.rightBarButtonItem?.isEnabled = !name.isEmpty && (!key.isEmpty || !(account?.apiKey ?? "").isEmpty)
    }

    @objc private dynamic func save() {
        let name = (nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (keyField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            presentNotice(title: "Enter a Name", message: "Every account needs a name.")
            return
        }
        guard !key.isEmpty || !(account?.apiKey ?? "").isEmpty else {
            presentNotice(title: "Enter an API Key", message: "Enter an account name and a valid API key.")
            return
        }
        view.endEditing(true)
        onSave?(
            AgentRelayAccount(
                id: account?.id ?? UUID().uuidString.lowercased(),
                name: name, enabled: enabled,
                apiKey: key.isEmpty ? account?.apiKey : key,
            ),
        )
        navigationController?.popViewController(animated: true)
    }
}

/// Label + right-aligned text field, matching the endpoint editor's rows.
final class ProviderFieldRow: UITableViewCell {
    init(title: String, field: UITextField, onChange: @escaping () -> Void) {
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .default
        field.textAlignment = .right
        field.addAction(UIAction { _ in onChange() }, for: .editingChanged)
        let label = UILabel.styled(title, style: .body)
        label.setContentHuggingPriority(.required, for: .horizontal)
        let row = UIStackView.make([label, field], axis: .horizontal, spacing: 12, alignment: .center)
        row.distribution = .fill
        contentView.addSubview(row)
        row.snp.makeConstraints { $0.edges.equalTo(contentView.layoutMarginsGuide) }
        field.snp.makeConstraints { $0.width.greaterThanOrEqualTo(150) }
        accessibilityLabel = title
        isAccessibilityElement = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) {
        fatalError("Use init(title:field:onChange:)")
    }
}
