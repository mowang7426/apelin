import UIKit

/// Standalone settings screen for the app-wide chat context threshold.
/// Present from a navigation controller. Turning it off restores the existing
/// 75% automatic-compaction behavior; it does not disable compaction.
final class ChatContextBudgetController: FormTableController {
    private var enabled = ChatContextBudgetStore.isEnabled
    private lazy var unitsField = UITextField.formField(
        placeholder: "1–1,000", accessibilityLabel: String(localized: "Threshold (10,000-token units)", defaultValue: "阈值（以 1 万 Token 为单位）"),
        text: String((ChatContextBudgetStore.thresholdTokens ?? 100_000) / ChatContextBudgetStore.tokensPerUnit),
        keyboard: .numberPad,
    )

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Chat Context Threshold", defaultValue: "聊天上下文阈值")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = .text(String(localized: "Save", defaultValue: "保存")) { [weak self] in self?.save() }
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        updateForm()
    }

    private func updateForm() {
        unitsField.isEnabled = enabled
        unitsField.alpha = enabled ? 1 : 0.55
        apply([
            FormSection(
                "threshold",
                footer: String(localized: "An optional absolute threshold shared by all chats. Enter whole 10,000-token units (1–1,000), equivalent to 10,000–10,000,000 tokens. When off, Apelin keeps the existing 75% automatic-compaction rule; it does not disable compaction.", defaultValue: "所有会话共享的可选绝对阈值。请输入整数个 1 万 Token 单位（1–1,000），即 1 万–1,000 万 Token。关闭时保留现有 75% 自动压缩规则，不会禁用压缩。"),
                rows: [
                    .toggle("enabled", title: String(localized: "Enable Threshold", defaultValue: "启用绝对阈值"), isOn: enabled) { [weak self] value in
                        self?.enabled = value
                        self?.updateForm()
                    },
                    .view("units", cell: .formField(unitsField)) { [weak self] in
                        guard self?.enabled == true else { return }
                        self?.unitsField.becomeFirstResponder()
                    },
                ],
            ),
        ], animatingDifferences: false)
    }

    private func save() {
        view.endEditing(true)
        if !enabled {
            _ = ChatContextBudgetStore.setThresholdTokens(nil)
            navigationController?.popViewController(animated: true)
            return
        }

        switch ChatContextBudgetValue.units(from: unitsField.text ?? "") {
        case let .success(units):
            let tokens = units * ChatContextBudgetStore.tokensPerUnit
            guard ChatContextBudgetStore.setThresholdTokens(tokens) else {
                showInvalidValue()
                return
            }
            navigationController?.popViewController(animated: true)
        case .failure:
            showInvalidValue()
        }
    }

    private func showInvalidValue() {
        presentNotice(
            title: "Invalid Context Threshold",
            message: "Enter a whole number from 1 to 1,000. Each unit represents 10,000 tokens (10,000 to 10,000,000 tokens).",
        )
        unitsField.becomeFirstResponder()
    }
}
