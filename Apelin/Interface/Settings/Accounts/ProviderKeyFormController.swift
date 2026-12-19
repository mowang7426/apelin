import ApelinProtocol
import SnapKit
import Then
import UIKit

/// Editor for one OpenAI-compatible endpoint: identity, connection, relay keys and balance.
final class ProviderKeyFormController: FormTableController {
    /// Second argument asks the host to save without asking the provider to verify a model.
    var onSubmit: (([AgentSignInField: String], Bool) -> Void)?
    var onSwitchMethod: ((AgentSignInMethod) -> Void)?
    var onDelete: (() -> Void)?
    /// Second argument asks the host to save the values once the probe succeeds.
    var onTestConnection: (([AgentSignInField: String], Bool) -> Void)?

    @objc dynamic var isSubmitting = false {
        didSet { if isViewLoaded { updateSubmit(); refreshActionRows() } }
    }
    @objc dynamic var isTesting = false {
        didSet { if isViewLoaded { updateSubmit(); refreshActionRows() } }
    }

    /// The rows the background service asks for, plus the ones the editor adds itself.
    private var keys: [SignInProgress.KeyField]
    private let alternatives: [AgentSignInMethod]
    private let initialValues: [String: String]
    private var fields: [AgentSignInField: UITextField] = [:]
    private var rowCells: [AgentSignInField: UITableViewCell] = [:]
    private var identityRows: [FormRow] = []
    private var connectionRows: [FormRow] = []
    private var modelRows: [FormRow] = []
    private var otherRows: [FormRow] = []
    private var apiFormatControl: UISegmentedControl?
    private var colorControl: UIControl?
    private var relayRows: [AgentRelayAccount] = []
    private var groupValue: String = ""
    private var knownGroups: [String] = []
    private var colorIndex = 0
    private var apiFormatIndex = 0
    private var balanceEnabled = true
    private var balanceProtocol = "auto"
    private var refreshMinutes = 15
    private var warnThreshold = "1.00"
    private let colorValues = ["blue", "orange", "green", "purple", "gray"]

    private(set) var provider: AgentProvider = .openAICompatible

    var isCustomEndpoint: Bool {
        keys.contains { $0.field == .displayName }
    }

    private var visibleKeys: [SignInProgress.KeyField] {
        keys.filter { $0.field != .relayAccounts }
    }

    @objc dynamic lazy var submitItem = UIBarButtonItem(
        title: String(localized: "Fetch Models"),
        primaryAction: UIAction { [weak self] _ in self?.submit() },
    ).then { $0.tintColor = .tintColor }

    @objc private dynamic var discovering = false {
        didSet { if isViewLoaded { refreshActionRows(); updateSubmit() } }
    }

    init(keys: [SignInProgress.KeyField], alternatives: [AgentSignInMethod], initialValues: [String: String] = [:]) {
        self.keys = keys
        self.alternatives = alternatives
        self.initialValues = initialValues
        super.init()
        relayRows = Self.decodeRelay(initialValues[AgentSignInField.relayAccounts.rawValue])
        groupValue = initialValues[AgentSignInField.group.rawValue] ?? ""
        balanceEnabled = initialValues[AgentSignInField.balanceEnabled.rawValue] != "0"
        balanceProtocol = initialValues[AgentSignInField.balanceProtocol.rawValue] ?? "auto"
        refreshMinutes = initialValues[AgentSignInField.refreshMinutes.rawValue].flatMap(Int.init) ?? 15
        warnThreshold = initialValues[AgentSignInField.warnThreshold.rawValue] ?? "1.00"
        apiFormatIndex = initialValues[AgentSignInField.apiFormat.rawValue] == "responses" ? 1 : 0
        colorIndex = colorValues.firstIndex(of: initialValues[AgentSignInField.color.rawValue] ?? "blue") ?? 0
    }

    func configure(provider: AgentProvider) {
        self.provider = provider
        // An older background service lists a custom endpoint without its name row, and
        // without it the save fails a check the editor cannot satisfy. Add it here.
        if provider.kind == .openAICompatible, keys.contains(where: { $0.field == .apiKey }),
           !keys.contains(where: { $0.field == .displayName }) {
            keys.insert(
                SignInProgress.KeyField(field: .displayName, required: false, secure: false, defaultValue: nil, placeholder: String(localized: "Name")),
                at: 0,
            )
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52

        // Cells are built once so a refresh never discards what the user typed.
        buildRows()
        apply(sections(), animatingDifferences: false)
        updateSubmit()
        if isCustomEndpoint { loadGroups() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !isSubmitting, let first = visibleKeys.first(where: { fields[$0.field] != nil }) {
            fields[first.field]?.becomeFirstResponder()
        }
    }

    // MARK: - Rows

    private func buildRows() {
        let identityFields: Set<AgentSignInField> = [.displayName, .color, .group]
        for (index, key) in visibleKeys.enumerated() {
            if key.field == .apiFormat {
                let control = UISegmentedControl(items: [String(localized: "Chat Completions"), String(localized: "Responses API")])
                control.selectedSegmentIndex = apiFormatIndex
                control.accessibilityLabel = key.field.title
                control.addAction(UIAction { [weak self] _ in self?.updateSubmit() }, for: .valueChanged)
                apiFormatControl = control
                connectionRows.append(.view("format", cell: ProviderFormatCell(title: key.field.title, control: control)))
                continue
            }
            if key.field == .group {
                identityRows.append(.value(
                    "field.group", title: key.field.title,
                    detail: groupValue.isEmpty ? String(localized: "None") : groupValue,
                    detailColor: groupValue.isEmpty ? .secondaryLabel : nil,
                    accessory: .disclosureIndicator,
                    menu: { [weak self] in self?.groupMenu() },
                    onSelect: { [weak self] in self?.chooseGroup() },
                ))
                continue
            }
            if key.field == .color {
                let colors: [UIColor] = [.systemBlue, .systemOrange, .systemGreen, .systemPurple, .systemGray]
                let cell = ProviderColorCell(title: key.field.title, selectedIndex: colorIndex, colors: colors) { [weak self] index in
                    self?.colorIndex = index
                    self?.updateSubmit()
                }
                colorControl = cell.control
                identityRows.append(.view("field.color", cell: cell))
                continue
            }
            let field = UITextField.formField(
                placeholder: key.placeholder ?? (key.field == .defaultModel ? String(localized: "Model ID") : key.required ? key.field.title : String(localized: "Optional", defaultValue: "可选")),
                accessibilityLabel: key.field.title, text: initialValues[key.field.rawValue] ?? key.defaultValue,
                secure: key.secure,
                keyboard: key.field == .baseURL ? .URL : [.apiKey, .userAgent, .headers].contains(key.field) ? .asciiCapable : .default,
                contentType: key.field == .baseURL ? .URL : nil,
                returnKey: index == visibleKeys.count - 1 ? .go : .next,
                onChange: { [weak self] in self?.updateSubmit() },
                onReturn: { [weak self] in self?.advance(from: key.field) },
            )
            fields[key.field] = field
            let cell = ProviderLabeledFieldCell(title: key.field.title, field: field)
            rowCells[key.field] = cell
            let row = FormRow.view("field.\(key.field.rawValue)", cell: cell) { [weak field] in field?.becomeFirstResponder() }
            if identityFields.contains(key.field) {
                identityRows.append(row)
            } else if [.apiKey, .baseURL, .userAgent, .headers].contains(key.field) {
                connectionRows.append(row)
            } else if key.field == .defaultModel {
                modelRows.append(row)
            } else {
                otherRows.append(row)
            }
        }
        if isCustomEndpoint {
            connectionRows.insert(.value(
                "platform", title: String(localized: "Platform"), detail: String(localized: "OpenAI-Compatible API"),
                style: .value1, detailColor: .secondaryLabel,
            ), at: 0)
        }
    }

    private func sections() -> [FormSection] {
        var sections: [FormSection] = []
        var identity = identityRows
        if isCustomEndpoint {
            identity.append(.value(
                "relay.open", title: String(localized: "Accounts & API Groups"),
                detail: relaySummary(), accessory: .disclosureIndicator,
                onSelect: { [weak self] in self?.openRelayPage() },
            ))
        }
        if !identity.isEmpty {
            sections.append(FormSection(
                "identity", header: String(localized: "Identity"),
                footer: String(localized: "The name replaces the platform in the list, the conversation header and the model picker."),
                rows: identity,
            ))
        }
        if !connectionRows.isEmpty {
            sections.append(FormSection(
                "connection", header: String(localized: "Connection"),
                footer: String(localized: "Only this endpoint's API key is sent to its configured base URL. Custom headers are optional JSON."),
                rows: connectionRows,
            ))
        }
        if !modelRows.isEmpty {
            sections.append(FormSection("models", header: String(localized: "Models"), rows: modelRows))
        }
        if isCustomEndpoint {
            sections.append(balanceSection())
            // Centered button-style rows, matching the reference editor.
            var actions: [FormRow] = [
                .value(
                    "test", title: isTesting ? String(localized: "Checking…") : String(localized: "Test Connection"),
                    style: .plain,
                    textColor: isSubmitting || isTesting || (fields[.baseURL]?.text ?? "").isEmpty ? .tertiaryLabel : .tintColor,
                    centered: true,
                    enabled: !isSubmitting && !isTesting && !(fields[.baseURL]?.text ?? "").isEmpty,
                    onSelect: { [weak self] in self?.testConnection(savingOnSuccess: false) },
                ),
            ]
            actions.append(.value(
                "save.unverified", title: String(localized: "Save Without Verification"), style: .plain,
                textColor: isSubmitting || isTesting || !isReady ? .tertiaryLabel : .tintColor,
                centered: true, enabled: !isSubmitting && !isTesting && isReady,
                onSelect: { [weak self] in self?.saveWithoutVerification() },
            ))
            if onDelete != nil {
                actions.append(.value(
                    "delete", title: String(localized: "Delete Instance"), style: .plain,
                    textColor: .systemRed, centered: true,
                    onSelect: { [weak self] in self?.onDelete?() },
                ))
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
        return sections
    }

    private func balanceSection() -> FormSection {
        FormSection(
            "balance", header: String(localized: "Balance"),
            footer: String(localized: "Detects New-API, One-API, OpenRouter and DeepSeek automatically."),
            rows: [
                .toggle("balanceEnabled", title: String(localized: "Enabled"), isOn: balanceEnabled) { [weak self] isOn in
                    self?.balanceEnabled = isOn
                },
                .value(
                    "balanceProtocol", title: String(localized: "Protocol"),
                    detail: Self.protocolTitle(balanceProtocol), accessory: .disclosureIndicator,
                    menu: { [weak self] in self?.protocolMenu() },
                    onSelect: { [weak self] in self?.chooseProtocol() },
                ),
                .value(
                    "balanceRefresh", title: String(localized: "Refresh"),
                    detail: Self.refreshTitle(refreshMinutes), accessory: .disclosureIndicator,
                    menu: { [weak self] in self?.refreshMenu() },
                    onSelect: { [weak self] in self?.chooseRefresh() },
                ),
                .value(
                    "balanceThreshold", title: String(localized: "Warning Threshold"), detail: warnThreshold,
                    accessory: .disclosureIndicator,
                    onSelect: { [weak self] in self?.editThreshold() },
                ),
            ],
        )
    }

    private func relaySummary() -> String {
        guard !relayRows.isEmpty else { return String(localized: "None") }
        let enabled = relayRows.filter(\.enabled).count
        return "\(enabled) / \(relayRows.count)"
    }

    private func openRelayPage() {
        let page = RelayConfigurationController(accounts: relayRows)
        page.onSave = { [weak self] rows in
            guard let self else { return }
            relayRows = rows
            refreshIdentityRows()
        }
        if let navigation = navigationController {
            navigation.pushViewController(page, animated: true)
        } else {
            presentPageAsFormSheet(page)
        }
    }

    // MARK: - Values

    var values: [AgentSignInField: String] {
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
        if keys.contains(where: { $0.field == .group }) {
            result[.group] = groupValue
        }
        if isCustomEndpoint {
            // A name the editor could not show must not block the save: use the host.
            if (result[.displayName] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let host = result[.baseURL].flatMap({ URLComponents(string: $0)?.host }), !host.isEmpty {
                result[.displayName] = String(host.prefix(64))
            }
            result[.balanceEnabled] = balanceEnabled ? "1" : "0"
            result[.balanceProtocol] = balanceProtocol
            result[.refreshMinutes] = String(refreshMinutes)
            result[.warnThreshold] = warnThreshold
            if let data = try? JSONEncoder().encode(relayRows), let text = String(data: data, encoding: .utf8) {
                result[.relayAccounts] = text
            }
        }
        return result
    }

    @objc dynamic var isReady: Bool {
        keys.allSatisfy { key in
            // The model and the name can both be filled in by Apelin itself.
            if isCustomEndpoint, key.field == .defaultModel || key.field == .displayName { return true }
            guard key.required else { return true }
            if key.field == .apiFormat { return apiFormatControl?.selectedSegmentIndex != UISegmentedControl.noSegment }
            if key.field == .color { return colorValues.indices.contains(colorIndex) }
            return !(fields[key.field]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    @objc dynamic func updateSubmit() {
        submitItem.isEnabled = isReady && !isSubmitting && !discovering
        fields.values.forEach { $0.isEnabled = !isSubmitting && !discovering }
        apiFormatControl?.isEnabled = !isSubmitting && !discovering
        colorControl?.isEnabled = !isSubmitting && !discovering
    }

    private func advance(from field: AgentSignInField) {
        guard let index = visibleKeys.firstIndex(where: { $0.field == field }),
              // Skip rows without a text field (colour, format, group) so Return never submits early.
              let next = visibleKeys.dropFirst(index + 1).first(where: { fields[$0.field] != nil }),
              let nextField = fields[next.field] else { submit(); return }
        nextField.becomeFirstResponder()
    }

    @objc dynamic func submit() {
        guard isReady, !isSubmitting, !discovering else { return }
        if isCustomEndpoint {
            // Fetch the provider's own model list; saving is a separate step.
            fetchModels()
        } else {
            view.endEditing(true)
            onSubmit?(values, false)
        }
    }

    /// Asks the worker for the model list that this endpoint's unsaved values expose.
    private func fetchModels() {
        guard !isSubmitting, !isTesting else { return }
        view.endEditing(true)
        discovering = true
        let submitted = values
        Task { [weak self] in
            guard let self else { return }
            defer { discovering = false }
            do {
                let fetched = try await TaskRunner.runProviderProgress(title: "Fetching Models", from: self) {
                    try await ApelinService.app.agentModelList(provider: self.provider, candidateValues: submitted)
                }
                let available = fetched.models.filter { !$0.isEmpty }
                guard !available.isEmpty else {
                    presentNotice(
                        title: "No Models Found",
                        message: "The provider did not return a model list. Check the base URL and API key, or enter the model ID manually.",
                        dismissTitle: "OK",
                    ) { [weak self] in self?.promptForModelID() }
                    return
                }
                chooseFetchedModel(from: available)
            } catch {
                presentNotice(title: "Unable to Fetch Models", message: error.readableMessage)
            }
        }
    }

    private func chooseFetchedModel(from models: [String]) {
        let page = ModelChoiceController(models: models)
        page.onSelect = { [weak self] model in self?.applyFetchedModel(model) }
        page.onManual = { [weak self] in self?.promptForModelID() }
        if let navigation = navigationController {
            navigation.pushViewController(page, animated: true)
        } else {
            presentPageAsFormSheet(page)
        }
    }

    private func applyFetchedModel(_ model: String) {
        if let field = fields[.defaultModel] {
            field.text = model
            updateSubmit()
        }
        if let navigation = navigationController {
            navigation.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
        // Some endpoints serve only one of the two OpenAI routes (Responses-only relays
        // are common). Probe with the chosen model so the saved format is the one that
        // actually answers, then save and continue to model selection.
        let submitted = values
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.confirmFormatThenSave(submitted)
        }
    }

    private func confirmFormatThenSave(_ submitted: [AgentSignInField: String]) {
        guard !isSubmitting, !discovering else { return }
        discovering = true
        Task { [weak self] in
            guard let self else { return }
            defer { discovering = false }
            var accepted = submitted
            do {
                let probe = try await TaskRunner.runProviderProgress(title: "Checking Format", from: self) {
                    try await ApelinService.app.agentConnectionTest(provider: self.provider, fields: submitted)
                }
                if let detected = probe.format, detected != submitted[.apiFormat] {
                    applyDetectedFormat(detected)
                    accepted[.apiFormat] = detected
                }
            } catch {
                // A failed probe is not fatal here: the model list already answered.
            }
            saveWithoutVerification(with: accepted)
        }
    }

    /// Saves the values supplied rather than re-reading the fields mid-request.
    func saveWithoutVerification(with accepted: [AgentSignInField: String]) {
        guard isReady, !isSubmitting else { return }
        view.endEditing(true)
        onSubmit?(accepted, true)
    }

    private func promptForModelID() {
        presentTextInput(
            title: "Add Custom Model", message: "Enter the model ID accepted by this provider.",
            placeholder: "Model ID", doneTitle: "Add",
        ) { [weak self] text in
            guard let self else { return }
            let model = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty, model.count <= 256, !model.contains(where: \.isWhitespace) else {
                presentNotice(title: "Invalid Model ID", message: "Enter a model ID without spaces or line breaks.")
                return
            }
            applyFetchedModel(model)
        }
    }

    /// Applies the API format the endpoint actually answered on.
    @objc dynamic func applyDetectedFormat(_ format: String) {
        guard format == "responses" || format == "chat-completions" else { return }
        let index = format == "responses" ? 1 : 0
        guard apiFormatControl?.selectedSegmentIndex != index else { return }
        apiFormatIndex = index
        apiFormatControl?.selectedSegmentIndex = index
        updateSubmit()
    }

    @objc dynamic func saveWithoutVerification() {
        guard isReady, !isSubmitting, !discovering else { return }
        view.endEditing(true)
        onSubmit?(values, true)
    }

    private func testConnection(savingOnSuccess: Bool) {
        guard !isSubmitting, !isTesting, !discovering else { return }
        view.endEditing(true)
        isTesting = true
        onTestConnection?(values, savingOnSuccess)
    }

    // MARK: - Balance editing

    static func protocolTitle(_ value: String) -> String {
        switch value {
        case "new-api": String(localized: "New-API Standard")
        case "one-api": String(localized: "One-API Standard")
        case "openrouter": String(localized: "OpenRouter Credits")
        case "deepseek": String(localized: "DeepSeek Balance")
        default: String(localized: "Automatic Detection")
        }
    }

    static func refreshTitle(_ minutes: Int) -> String {
        switch minutes {
        case 5: String(localized: "5 minutes")
        case 30: String(localized: "30 minutes")
        case 60: String(localized: "1 hour")
        default: String(localized: "15 minutes")
        }
    }

    private var protocolOptions: [(String, String)] {
        [
            ("auto", String(localized: "Automatic Detection")),
            ("new-api", String(localized: "New-API Standard")),
            ("one-api", String(localized: "One-API Standard")),
            ("openrouter", String(localized: "OpenRouter Credits")),
            ("deepseek", String(localized: "DeepSeek Balance")),
        ]
    }

    private func protocolMenu() -> UIMenu {
        UIMenu(children: protocolOptions.map { value, title in
            UIAction(title: title, state: value == balanceProtocol ? .on : .off) { [weak self] _ in
                self?.setProtocol(value)
            }
        })
    }

    private func setProtocol(_ value: String) {
        balanceProtocol = value
        balanceEnabled = true
        refreshBalanceRows()
    }

    private func chooseProtocol() {
        let sheet = UIAlertController(
            title: String(localized: "Protocol"),
            message: String(localized: "Detects New-API, One-API, OpenRouter and DeepSeek automatically."),
            preferredStyle: .actionSheet,
        )
        for (value, title) in protocolOptions {
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in self?.setProtocol(value) })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        anchor(sheet)
        present(sheet, animated: true)
    }

    private func refreshMenu() -> UIMenu {
        UIMenu(children: [5, 15, 30, 60].map { minutes in
            UIAction(title: Self.refreshTitle(minutes), state: minutes == refreshMinutes ? .on : .off) { [weak self] _ in
                self?.setRefresh(minutes)
            }
        })
    }

    private func setRefresh(_ minutes: Int) {
        refreshMinutes = minutes
        refreshBalanceRows()
    }

    private func chooseRefresh() {
        let sheet = UIAlertController(title: String(localized: "Refresh"), message: nil, preferredStyle: .actionSheet)
        for minutes in [5, 15, 30, 60] {
            sheet.addAction(UIAlertAction(title: Self.refreshTitle(minutes), style: .default) { [weak self] _ in self?.setRefresh(minutes) })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        anchor(sheet)
        present(sheet, animated: true)
    }

    private func editThreshold() {
        let alert = UIAlertController(
            title: String(localized: "Warning Threshold"),
            message: String(localized: "Warns when the balance falls below this amount."),
            preferredStyle: .alert,
        )
        alert.addTextField { [warnThreshold] field in
            field.placeholder = "1.00"
            field.text = warnThreshold
            field.keyboardType = .decimalPad
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let text = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                warnThreshold = ""
            } else if let value = Double(text), value >= 0 {
                warnThreshold = String(format: "%.2f", value)
            } else {
                presentNotice(title: "Enter a Number", message: "Enter a warning threshold as a number.")
                return
            }
            refreshBalanceRows()
        })
        present(alert, animated: true)
    }

    private func anchor(_ sheet: UIAlertController) {
        guard let popover = sheet.popoverPresentationController else { return }
        popover.sourceView = view
        popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
    }

    // MARK: - Targeted refresh

    private func refreshBalanceRows() {
        updateSubmit()
        guard isViewLoaded else { return }
        apply(sections(), changedIDs: ["balance"], animatingDifferences: false)
    }

    private func refreshIdentityRows() {
        updateSubmit()
        guard isViewLoaded else { return }
        apply(sections(), changedIDs: ["relay.open", "field.group"], animatingDifferences: false)
    }

    // MARK: - Group

    private var selectableGroups: [String] {
        var values = Set(knownGroups.filter { !$0.isEmpty })
        let current = groupValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty { values.insert(current) }
        return values.sorted()
    }

    /// Groups already used by other endpoints, plus the in-progress selection.
    private func loadGroups() {
        Task { [weak self] in
            guard let list = try? await ApelinService.app.agentAccountList() else { return }
            guard let self else { return }
            let current = groupValue.trimmingCharacters(in: .whitespacesAndNewlines)
            var groups = Set(list.accounts.compactMap(\.group).filter { !$0.isEmpty })
            if !current.isEmpty { groups.insert(current) }
            let merged = Array(groups).sorted()
            guard merged != knownGroups else { return }
            knownGroups = merged
            if isViewLoaded { refreshIdentityRows() }
        }
    }

    private func groupMenu() -> UIMenu {
        let current = groupValue
        let groups = selectableGroups
        var children: [UIMenuElement] = groups.map { name in
            UIAction(title: name, state: name == current ? .on : .off) { [weak self] _ in self?.setGroup(name) }
        }
        if !current.isEmpty, !groups.contains(current) {
            children.insert(UIAction(title: current, state: .on) { [weak self] _ in self?.setGroup(current) }, at: 0)
        }
        children.append(UIAction(title: String(localized: "New"), image: UIImage(systemName: "plus")) { [weak self] _ in
            self?.deferGroupNamePrompt()
        })
        if !groupValue.isEmpty {
            children.append(UIAction(title: String(localized: "None"), attributes: .destructive) { [weak self] _ in self?.setGroup("") })
        }
        return UIMenu(children: children)
    }

    private func chooseGroup() {
        let sheet = UIAlertController(
            title: String(localized: "Group"),
            message: String(localized: "Endpoints with the same group are listed together."),
            preferredStyle: .actionSheet,
        )
        for name in selectableGroups {
            sheet.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in self?.setGroup(name) })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "New"), style: .default) { [weak self] _ in
            self?.deferGroupNamePrompt()
        })
        if !groupValue.isEmpty {
            sheet.addAction(UIAlertAction(title: String(localized: "None"), style: .destructive) { [weak self] _ in self?.setGroup("") })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        anchor(sheet)
        present(sheet, animated: true)
    }

    private func deferGroupNamePrompt() {
        // Menu/action-sheet selections dismiss their presenter asynchronously.
        // Wait one main-loop turn before presenting the text-entry alert.
        DispatchQueue.main.async { [weak self] in self?.askGroupName() }
    }

    private func askGroupName() {
        let alert = UIAlertController(
            title: String(localized: "New"), message: String(localized: "Enter a group name."), preferredStyle: .alert,
        )
        alert.addTextField { [groupValue] field in
            field.placeholder = String(localized: "Group")
            field.text = groupValue
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let name = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            if !knownGroups.contains(name) { knownGroups = (knownGroups + [name]).sorted() }
            setGroup(name)
        })
        present(alert, animated: true)
    }

    private func setGroup(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        groupValue = name
        if !name.isEmpty, !knownGroups.contains(name) {
            knownGroups = (knownGroups + [name]).sorted()
        }
        refreshIdentityRows()
    }

    /// Keeps both centred action rows in step with the busy flags.
    private func refreshActionRows() {
        guard isViewLoaded else { return }
        apply(sections(), changedIDs: ["test", "save.unverified"], animatingDifferences: false)
    }

    private static func decodeRelay(_ raw: String?) -> [AgentRelayAccount] {
        // persisted-read: the submitted form's own JSON; an unreadable list just means no rows yet
        guard let raw, let data = raw.data(using: .utf8),
              let rows = try? JSONDecoder().decode([AgentRelayAccount].self, from: data) else { return [] }
        return rows
    }
}

/// iOS Settings-style labeled value row used by the custom endpoint editor.
private final class ProviderLabeledFieldCell: UITableViewCell {
    init(title: String, field: UITextField) {
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        let label = UILabel.styled(title, style: .body)
        label.numberOfLines = 0
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.textAlignment = .left
        let row = UIStackView.make([label, field], axis: .horizontal, spacing: 12, alignment: .center)
        row.distribution = .fill
        contentView.addSubview(row)
        row.snp.makeConstraints { $0.edges.equalTo(contentView.layoutMarginsGuide) }
        field.snp.makeConstraints { $0.width.greaterThanOrEqualTo(120) }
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
