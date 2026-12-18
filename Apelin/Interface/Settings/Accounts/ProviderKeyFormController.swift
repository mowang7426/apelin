import ApelinProtocol
import Then
import UIKit

final class ProviderKeyFormController: FormTableController {
    var onSubmit: (([AgentSignInField: String]) -> Void)?
    var onSwitchMethod: ((AgentSignInMethod) -> Void)?
    var onDelete: (() -> Void)?
    @objc dynamic var isSubmitting = false {
        didSet {
            if isViewLoaded {
                updateSubmit()
            }
        }
    }

    private let keys: [SignInProgress.KeyField]
    private let alternatives: [AgentSignInMethod]
    private let initialValues: [String: String]
    private var fields: [AgentSignInField: UITextField] = [:]
    private var colorIndex = 0

    private var isCustomEndpoint: Bool {
        keys.contains { $0.field == .displayName }
    }

    private var visibleKeys: [SignInProgress.KeyField] {
        isCustomEndpoint ? keys.filter { $0.field != .defaultModel } : keys
    }

    @objc dynamic lazy var submitItem = UIBarButtonItem.text(String(localized: "Fetch Models")) { [weak self] in self?.submit() }.then {
        $0.tintColor = .tintColor
        $0.accessibilityLabel = String(localized: "Fetch Models")
    }

    init(keys: [SignInProgress.KeyField], alternatives: [AgentSignInMethod], initialValues: [String: String] = [:]) {
        self.keys = keys
        self.alternatives = alternatives
        self.initialValues = initialValues
        super.init()
    }

    private var apiFormatControl: UISegmentedControl?
    private var colorControl: UIControl?
    private let colorValues = ["blue", "orange", "green", "purple", "gray"]

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        if isCustomEndpoint {
            submitItem.title = String(localized: "Test Connection", defaultValue: "测试连接")
            submitItem.accessibilityLabel = String(localized: "Test Connection", defaultValue: "测试连接")
        }
        let identityFields: Set<AgentSignInField> = [.displayName, .color, .group]
        var identityRows: [FormRow] = []
        var connectionRows: [FormRow] = []
        var modelRows: [FormRow] = []
        var otherRows: [FormRow] = []

        for (index, key) in visibleKeys.enumerated() {
            if key.field == .apiFormat {
                let control = UISegmentedControl(items: [String(localized: "Chat Completions"), String(localized: "Responses API")])
                control.selectedSegmentIndex = initialValues[key.field.rawValue] == "responses" ? 1 : 0
                control.accessibilityLabel = key.field.title
                apiFormatControl = control
                connectionRows.append(.view("format", cell: ProviderFormatCell(title: key.field.title, control: control)))
                continue
            }
            if key.field == .color {
                let colors: [UIColor] = [.systemBlue, .systemOrange, .systemGreen, .systemPurple, .systemGray]
                colorIndex = colorValues.firstIndex(of: initialValues[key.field.rawValue] ?? key.defaultValue ?? "blue") ?? 0
                let cell = ProviderColorCell(title: key.field.title, selectedIndex: colorIndex, colors: colors) { [weak self] index in
                    self?.colorIndex = index
                    self?.updateSubmit()
                }
                colorControl = cell.control
                identityRows.append(.view("field.color", cell: cell))
                continue
            }
            let field = UITextField.formField(
                placeholder: key.placeholder ?? (key.required ? key.field.title : String(localized: "Optional", defaultValue: "可选")),
                accessibilityLabel: key.field.title, text: initialValues[key.field.rawValue] ?? key.defaultValue,
                secure: key.secure, keyboard: key.field == .baseURL ? .URL : [.apiKey, .userAgent, .headers, .defaultModel].contains(key.field) ? .asciiCapable : .default,
                contentType: key.field == .baseURL ? .URL : nil, returnKey: index == visibleKeys.count - 1 ? .go : .next,
                onChange: { [weak self] in self?.updateSubmit() }, onReturn: { [weak self] in self?.advance(from: key.field) },
            )
            fields[key.field] = field
            let cell = ProviderLabeledFieldCell(title: key.field.title, field: field)
            let row = FormRow.view("field.\(key.field.rawValue)", cell: cell) { [weak field] in field?.becomeFirstResponder() }
            if identityFields.contains(key.field) {
                identityRows.append(row)
            } else if key.field == .defaultModel {
                modelRows.append(row)
            } else if [.apiKey, .baseURL, .userAgent, .headers].contains(key.field) {
                connectionRows.append(row)
            } else {
                otherRows.append(row)
            }
        }

        if isCustomEndpoint {
            connectionRows.insert(.value(
                "platform", title: String(localized: "Platform", defaultValue: "平台"), detail: String(localized: "OpenAI-Compatible API", defaultValue: "OpenAI 兼容 API"),
                style: .value1, detailColor: .secondaryLabel,
            ), at: 0)
        }

        var sections: [FormSection] = []
        if !identityRows.isEmpty {
            sections.append(FormSection("identity", header: String(localized: "Identity", defaultValue: "标识"), footer: String(localized: "Choose a name, color and optional group for this endpoint."), rows: identityRows))
        }
        if !connectionRows.isEmpty {
            sections.append(FormSection("connection", header: String(localized: "Connection", defaultValue: "连接"), footer: String(localized: "Only this endpoint's API key is sent to its configured base URL. Custom headers are optional JSON."), rows: connectionRows))
        }
        if !modelRows.isEmpty {
            sections.append(FormSection("models", header: String(localized: "Models", defaultValue: "模型"), rows: modelRows))
        }
        if isCustomEndpoint {
            let disabledSwitch = UISwitch()
            disabledSwitch.isOn = true
            disabledSwitch.isEnabled = false
            let protocolRow = FormRow.value("balanceProtocol", title: String(localized: "Protocol", defaultValue: "协议"), detail: String(localized: "Automatic Detection", defaultValue: "自动检测"), accessory: .disclosureIndicator, enabled: false)
            let refreshRow = FormRow.value("balanceRefresh", title: String(localized: "Refresh", defaultValue: "刷新"), detail: String(localized: "15 minutes", defaultValue: "15 分钟"), accessory: .disclosureIndicator, enabled: false)
            let thresholdRow = FormRow.value("balanceThreshold", title: String(localized: "Threshold", defaultValue: "预警线"), detail: "1.00", enabled: false)
            sections.append(FormSection(
                "balance", header: String(localized: "Balance", defaultValue: "余额"),
                footer: String(localized: "Custom endpoint balance APIs vary and are not queried. Official balance lookup is available for DeepSeek and OpenRouter only."),
                rows: [
                    .value("balanceEnabled", title: String(localized: "Enabled"), accessoryView: { disabledSwitch }, enabled: false),
                    protocolRow, refreshRow, thresholdRow,
                ],
            ))
            var actions: [FormRow] = [
                .action("test", title: String(localized: "Test Connection", defaultValue: "测试连接")) { [weak self] in self?.submit() },
            ]
            if onDelete != nil {
                actions.append(.action("delete", title: String(localized: "Delete Instance", defaultValue: "删除实例"), destructive: true) { [weak self] in self?.onDelete?() })
            }
            sections.append(FormSection("actions", rows: actions))
        }
        if !otherRows.isEmpty { sections.append(FormSection("other", rows: otherRows)) }
        if !alternatives.isEmpty {
            sections.append(FormSection("methods", rows: alternatives.map { method in
                .action("method.\(method.rawValue)", title: method.switchTitle) { [weak self] in
                    if let self, !isSubmitting { onSwitchMethod?(method) }
                }
            }))
        }
        updateSubmit()
        apply(sections, animatingDifferences: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !isSubmitting, let first = visibleKeys.first {
            fields[first.field]?.becomeFirstResponder()
        }
    }

    private var values: [AgentSignInField: String] {
        // Preserve saved defaultModel while editing key/endpoint fields.
        var result: [AgentSignInField: String] = [:]
        if let defaultModel = initialValues[AgentSignInField.defaultModel.rawValue] {
            result[.defaultModel] = defaultModel
        }
        result.merge(fields.mapValues { $0.text ?? "" }) { _, edited in edited }
        if keys.contains(where: { $0.field == .apiFormat }) {
            result[.apiFormat] = apiFormatControl?.selectedSegmentIndex == 1 ? "responses" : "chat-completions"
        }
        if keys.contains(where: { $0.field == .color }) {
            result[.color] = colorValues[colorIndex]
        }
        return result
    }

    @objc private dynamic var isReady: Bool {
        keys.allSatisfy { key in
            // Custom endpoints fetch their model list after the connection test.
            if isCustomEndpoint, key.field == .defaultModel { return true }
            guard key.required else { return true }
            if key.field == .apiFormat { return apiFormatControl?.selectedSegmentIndex != UISegmentedControl.noSegment }
            if key.field == .color { return colorValues.indices.contains(colorIndex) }
            return !(fields[key.field]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    @objc private dynamic func updateSubmit() {
        submitItem.isEnabled = isReady && !isSubmitting
        fields.values.forEach { $0.isEnabled = !isSubmitting }
        apiFormatControl?.isEnabled = !isSubmitting
        colorControl?.isEnabled = !isSubmitting
    }

    @objc private dynamic func advance(from field: AgentSignInField) {
        guard let index = keys.firstIndex(where: { $0.field == field }),
              let next = keys.dropFirst(index + 1).first(where: { $0.field != .defaultModel }),
              let nextField = fields[next.field] else { submit(); return }
        nextField.becomeFirstResponder()
    }

    @objc private dynamic func submit() {
        guard isReady, !isSubmitting else { return }
        view.endEditing(true)
        onSubmit?(values)
    }
}


/// iOS Settings-style labeled value row used by the custom endpoint editor.
private final class ProviderLabeledFieldCell: UITableViewCell {
    init(title: String, field: UITextField) {
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        let label = UILabel.styled(title, style: .body)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.textAlignment = .right
        let row = UIStackView.make([label, field], axis: .horizontal, spacing: 12, alignment: .center)
        row.distribution = .fill
        contentView.addSubview(row)
        row.snp.makeConstraints { $0.edges.equalTo(contentView.layoutMarginsGuide) }
        field.snp.makeConstraints { $0.width.greaterThanOrEqualTo(150) }
        accessibilityLabel = title
        isAccessibilityElement = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) {
        fatalError("Use init(title:field:)")
    }
}

private final class ProviderColorCell: UITableViewCell {
    let control: ProviderColorChoiceControl

    init(title: String, selectedIndex: Int, colors: [UIColor], onChange: @escaping (Int) -> Void) {
        control = ProviderColorChoiceControl(colors: colors, selectedIndex: selectedIndex, onChange: onChange)
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        let label = UILabel.styled(title, style: .body)
        label.setContentHuggingPriority(.required, for: .horizontal)
        let row = UIStackView.make([label, control], axis: .horizontal, spacing: 12, alignment: .center)
        row.distribution = .fill
        contentView.addSubview(row)
        row.snp.makeConstraints { $0.edges.equalTo(contentView.layoutMarginsGuide) }
        control.snp.makeConstraints { $0.height.equalTo(42); $0.width.equalTo(5 * 42 + 4 * 8) }
        accessibilityLabel = title
        isAccessibilityElement = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) {
        fatalError("Use init(title:selectedIndex:colors:onChange:)")
    }
}

private final class ProviderColorChoiceControl: UIControl {
    private let colors: [UIColor]
    private var buttons: [UIButton] = []
    private(set) var selectedIndex: Int
    private let onChange: (Int) -> Void

    init(colors: [UIColor], selectedIndex: Int, onChange: @escaping (Int) -> Void) {
        self.colors = colors
        self.selectedIndex = min(max(selectedIndex, 0), max(colors.count - 1, 0))
        self.onChange = onChange
        super.init(frame: .zero)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 8
        stack.distribution = .fillEqually
        addSubview(stack)
        stack.snp.makeConstraints { $0.edges.equalToSuperview() }
        for (index, color) in colors.enumerated() {
            let button = UIButton(type: .system)
            button.tag = index
            button.backgroundColor = color
            button.layer.cornerRadius = 21
            button.layer.borderWidth = index == self.selectedIndex ? 3 : 0
            button.layer.borderColor = UIColor.label.cgColor
            button.addAction(UIAction { [weak self] _ in self?.choose(index) }, for: .primaryActionTriggered)
            button.accessibilityLabel = String(localized: "Color \(index + 1)")
            stack.addArrangedSubview(button)
            buttons.append(button)
        }
    }

    override var isEnabled: Bool {
        didSet { buttons.forEach { $0.isEnabled = isEnabled; $0.alpha = isEnabled ? 1 : 0.5 } }
    }

    private func choose(_ index: Int) {
        guard isEnabled, colors.indices.contains(index) else { return }
        selectedIndex = index
        for (buttonIndex, button) in buttons.enumerated() {
            button.layer.borderWidth = buttonIndex == index ? 3 : 0
        }
        sendActions(for: .valueChanged)
        onChange(index)
    }

    @available(*, unavailable) required init?(coder: NSCoder) {
        fatalError("Use init(colors:selectedIndex:onChange:)")
    }
}


private final class ProviderFormatCell: UITableViewCell {
    init(title: String, control: UISegmentedControl) {
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        let label = UILabel.styled(title, style: .body)
        let column = UIStackView.make([label, control], spacing: 10)
        contentView.addSubview(column)
        column.snp.makeConstraints { $0.edges.equalTo(contentView.layoutMarginsGuide) }
        control.snp.makeConstraints { $0.height.greaterThanOrEqualTo(36) }
        accessibilityLabel = title
        isAccessibilityElement = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) {
        fatalError("Use init(title:control:)")
    }
}
