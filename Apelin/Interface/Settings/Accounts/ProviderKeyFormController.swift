import ApelinProtocol
import Then
import UIKit

final class ProviderKeyFormController: FormTableController {
    var onSubmit: (([AgentSignInField: String]) -> Void)?
    var onSwitchMethod: ((AgentSignInMethod) -> Void)?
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
    private var colorControl: UISegmentedControl?
    private let colorValues = ["blue", "orange", "green", "purple", "gray"]

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        let visibleKeys = keys.filter { $0.field != .defaultModel }
        let identityFields: Set<AgentSignInField> = [.displayName, .color, .group]
        var identityRows: [FormRow] = []
        var connectionRows: [FormRow] = []
        var modelRows: [FormRow] = []
        for (index, key) in visibleKeys.enumerated() {
            if key.field == .apiFormat {
                let control = UISegmentedControl(items: [String(localized: "Chat Completions"), String(localized: "Responses API")])
                control.selectedSegmentIndex = initialValues[key.field.rawValue] == "responses" ? 1 : 0
                control.accessibilityLabel = key.field.title
                apiFormatControl = control
                let row = FormRow.value("format", title: key.field.title, accessoryView: { control })
                connectionRows.append(row)
                continue
            }
            if key.field == .color {
                let control = UISegmentedControl(items: ["🔵", "🟠", "🟢", "🟣", "⚪️"])
                control.selectedSegmentIndex = max(0, colorValues.firstIndex(of: initialValues[key.field.rawValue] ?? key.defaultValue ?? "blue") ?? 0)
                control.accessibilityLabel = key.field.title
                control.addAction(UIAction { [weak self] _ in self?.updateSelectedColor() }, for: .valueChanged)
                colorControl = control
                updateSelectedColor()
                let row = FormRow.value("color", title: key.field.title, accessoryView: { control })
                identityRows.append(row)
                continue
            }
            let field = UITextField.formField(
                placeholder: key.placeholder ?? (key.required ? key.field.title : String(localized: "\(key.field.title) (Optional)")),
                accessibilityLabel: key.field.title, text: initialValues[key.field.rawValue] ?? key.defaultValue,
                secure: key.secure, keyboard: key.field == .baseURL ? .URL : [.apiKey, .userAgent, .headers, .defaultModel].contains(key.field) ? .asciiCapable : .default,
                contentType: key.field == .baseURL ? .URL : nil, returnKey: index == visibleKeys.count - 1 ? .go : .next,
                onChange: { [weak self] in self?.updateSubmit() }, onReturn: { [weak self] in self?.advance(from: key.field) },
            )
            fields[key.field] = field
            let row = FormRow.view("field.\(key.field.rawValue)", cell: .formField(field)) { [weak field] in field?.becomeFirstResponder() }
            if identityFields.contains(key.field) { identityRows.append(row) }
            else if key.field == .defaultModel { modelRows.append(row) }
            else if [.apiKey, .baseURL, .userAgent, .headers].contains(key.field) { connectionRows.append(row) }
            else { otherRows.append(row) }
        }
        var sections: [FormSection] = []
        if !identityRows.isEmpty {
            sections.append(FormSection("identity", header: String(localized: "Identity"), footer: String(localized: "Choose a name, color and optional group for this endpoint."), rows: identityRows))
        }
        if !connectionRows.isEmpty {
            sections.append(FormSection("connection", header: String(localized: "Connection"), footer: String(localized: "Only this endpoint's API key is sent to its configured base URL. Custom headers are optional JSON."), rows: connectionRows))
        }
        if !modelRows.isEmpty {
            sections.append(FormSection("models", header: String(localized: "Models"), rows: modelRows))
        }
        if keys.contains(where: { $0.field == .apiFormat }) {
            sections.append(FormSection(
                "balance", header: String(localized: "Balance"),
                footer: String(localized: "Verified official balance lookup is available for DeepSeek and OpenRouter only. Custom relay balance APIs vary and are not queried."),
                rows: [.value("balanceUnavailable", title: String(localized: "Custom endpoint balance is unavailable"), style: .plain, textColor: .secondaryLabel, enabled: false)],
            ))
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

    private func updateSelectedColor() {
        let colors: [UIColor] = [.systemBlue, .systemOrange, .systemGreen, .systemPurple, .systemGray]
        colorControl?.selectedSegmentTintColor = colors[colorControl?.selectedSegmentIndex ?? 0]
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !isSubmitting, let first = keys.first {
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
            result[.color] = colorValues[colorControl?.selectedSegmentIndex ?? 0]
        }
        return result
    }

    @objc private dynamic var isReady: Bool {
        keys.allSatisfy { key in
            guard key.required else { return true }
            if key.field == .apiFormat { return apiFormatControl?.selectedSegmentIndex != UISegmentedControl.noSegment }
            if key.field == .color { return colorControl?.selectedSegmentIndex != UISegmentedControl.noSegment }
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
