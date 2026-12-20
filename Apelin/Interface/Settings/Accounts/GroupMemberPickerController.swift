import ApelinProtocol
import SPIndicator
import UIKit

/// Signed-in providers first, then the models each one has enabled. Several
/// models can be picked at once, so a group is filled in one trip.
final class GroupMemberPickerController: FormTableController, UISearchResultsUpdating {
    private let groupID: UUID
    private let onAdd: ([ModelGroupMember]) -> Void
    private dynamic var accounts: [AgentAccount] = []
    @objc private dynamic var query = ""
    private dynamic var loading = true
    private var loader: Task<Void, Never>?
    /// Picked in tap order, so the first model added is the one used first.
    private var picked: [ModelGroupMember] = []

    init(groupID: UUID, onAdd: @escaping ([ModelGroupMember]) -> Void) {
        self.groupID = groupID
        self.onAdd = onAdd
        super.init()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(groupID:onAdd:)")
    }

    private var members: [ModelGroupMember] {
        ModelGroupStore.group(id: groupID)?.members ?? []
    }

    private var slots: Int {
        max(0, ModelGroupStore.maximumMembers - members.count - picked.count)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Add Model")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = .text(String(localized: "Add"), style: .done) { [weak self] in self?.addPicked() }
        navigationItem.rightBarButtonItem?.isEnabled = false
        installSearch(placeholder: String(localized: "Search Models"), updater: self).searchBar.autocapitalizationType = .none
        NotificationCenter.default.addObserver(self, selector: #selector(updateRows), name: .modelGroupsChanged, object: nil)
        load()
    }

    deinit {
        loader?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    private func load() {
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            let listed = (try? await ApelinService.app.agentAccountList().accounts) ?? []
            guard !Task.isCancelled, let self else { return }
            accounts = EnabledModels.accounts(from: listed)
            loading = false
            updateRows()
        }
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        query = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        updateRows()
    }

    @objc private dynamic func updateRows() {
        navigationItem.rightBarButtonItem?.isEnabled = !picked.isEmpty
        navigationItem.rightBarButtonItem?.accessibilityValue = picked.isEmpty ? nil : picked.map(\.model).joined(separator: ", ")
        guard !loading else { apply([FormSection("loading", rows: [.waiting()])]); return }
        let already = members
        let matching = query.isEmpty ? accounts : accounts.compactMap { account -> AgentAccount? in
            var narrowed = account
            narrowed.models = (account.models ?? []).filter { $0.localizedStandardContains(query) }
            return narrowed.models?.isEmpty == false ? narrowed : nil
        }
        let sections = matching.enumerated().map { index, account in
            FormSection(
                "\(index)|\(account.provider.rawValue)", header: account.account ?? account.provider.displayName,
                rows: (account.models ?? []).map { model -> FormRow in
                    let member = ModelGroupMember(provider: account.provider, model: model)
                    let isPicked = picked.contains(member)
                    let isInGroup = already.contains(member)
                    // Once the group is full, only what is already picked can be unpicked.
                    let isFull = slots == 0 && !isPicked
                    return .value(
                        "\(account.provider.rawValue)|\(model)", title: model,
                        detail: isInGroup ? String(localized: "In Group") : nil, style: .plain,
                        image: .symbol(systemName: "checkmark", .semibold), tint: isPicked ? .tintColor : .clear,
                        imageMaxSize: 22, reserveImageSize: true,
                        detailColor: .secondaryLabel, textLines: 0,
                        enabled: !isInGroup && !isFull,
                        a11y: FormAccessibility(traits: isPicked ? [.button, .selected] : [.button]),
                        onSelect: { [weak self] in self?.toggle(member) },
                    )
                },
            )
        }
        let footer: String = if !matching.isEmpty {
            String(localized: "Pick every model this group should use, then tap Add. They join in the order you pick them; drag to reorder afterwards.")
        } else if query.isEmpty {
            String(localized: "Enable models for a provider first, in Model Providers.", defaultValue: "请先在「模型服务商」里为某个服务商启用模型。")
        } else {
            String(localized: "No Models Found")
        }
        apply(sections + [FormSection("footer", footer: footer, rows: [])])
    }

    private func toggle(_ member: ModelGroupMember) {
        if let index = picked.firstIndex(of: member) {
            picked.remove(at: index)
        } else {
            guard slots > 0 else {
                SPIndicator.present(title: String(localized: "Group Is Full"), preset: .error, haptic: .error)
                return
            }
            picked.append(member)
        }
        updateRows()
    }

    private func addPicked() {
        guard !picked.isEmpty else { return }
        onAdd(picked)
        picked.removeAll()
        navigationController?.popViewController(animated: true)
    }
}
