import AlertController
import ApelinProtocol
import SPIndicator
import Then
import UIKit

/// Settings ▸ Model Groups: named lists of models from any providers, used as
/// standbys when the one in front stops answering.
final class ModelGroupsController: FormTableController {
    @objc private dynamic var groups: [ModelGroup] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Model Groups")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = .icon(systemName: "plus", label: String(localized: "New Group")) { [weak self] in self?.addGroup() }
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .modelGroupsChanged, object: nil)
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private dynamic func reload() {
        groups = ModelGroupStore.groups
        apply([
            FormSection(
                "switch",
                footer: String(localized: "When a turn fails because the provider is unreachable, out of credit or refuses the request, Apelin asks the next model in the group and keeps the same conversation. Sign-in and request errors still stop and show the reason.", defaultValue: "当某一轮因为服务商连不上、余额不足或拒绝请求而失败时，Apelin 会自动换用分组里的下一个模型，并继续同一个会话。登录和请求本身的错误仍会停止并显示原因。"),
                rows: [.toggle(
                    "automatic", title: String(localized: "Switch Automatically"), isOn: ModelGroupStore.automaticFailover,
                ) { ModelGroupStore.automaticFailover = $0 }],
            ),
            FormSection(
                "groups", header: String(localized: "Groups"),
                footer: groups.isEmpty
                    ? String(localized: "Create a group, then add the models you trust to it. The first one is used first.", defaultValue: "先新建一个分组，再把信得过的模型加进去。排在最前面的会优先使用。")
                    : String(localized: "Drag to reorder, or swipe a model in a group to move it.", defaultValue: "可在分组里拖动排序，或滑动某个模型调整位置。"),
                rows: groups.map { group in
                    .value(
                        group.id.uuidString, title: group.name,
                        detail: Self.summary(group), systemImage: "square.stack.3d.up", tint: .systemCyan,
                        imageMaxSize: 28, reserveImageSize: true, detailLines: 2,
                        accessory: .disclosureIndicator,
                        swipe: { [weak self] in .destructive(String(localized: "Delete")) { done in
                            self?.confirmDelete(group) { done($0) }
                        } },
                        onSelect: { [weak self] in
                            self?.navigationController?.pushViewController(ModelGroupDetailController(groupID: group.id), animated: true)
                        },
                    )
                } + (groups.isEmpty ? [] : [.action("add", title: String(localized: "New Group")) { [weak self] in self?.addGroup() }]),
            ),
        ])
    }

    static func summary(_ group: ModelGroup) -> String {
        group.members.isEmpty
            ? String(localized: "No Models Yet", defaultValue: "还没有模型")
            : group.members.map(\.model).joined(separator: " → ")
    }

    private func addGroup() {
        presentTextInput(
            title: "New Group", message: "Name this group after what its models are for.", placeholder: "Backup Models",
            doneTitle: "Create",
        ) { [weak self] name in
            guard let self else { return }
            let group = ModelGroupStore.addGroup(name: name)
            navigationController?.pushViewController(ModelGroupDetailController(groupID: group.id), animated: true)
        }
    }

    private func confirmDelete(_ group: ModelGroup, completion: @escaping (Bool) -> Void) {
        presentConfirmation(
            title: String(localized: "Delete Group?", defaultValue: "删除分组？"),
            message: String(localized: "Models stay signed in; only this list is removed.", defaultValue: "模型仍保持登录，只删除这个列表。"),
            confirmTitle: "Delete", destructive: true,
        ) { [weak self] in
            ModelGroupStore.remove(group.id)
            completion(true)
            self?.reload()
        }
    }
}

/// One group: the order of its models, the standby rule, and editing.
final class ModelGroupDetailController: FormTableController {
    private let groupID: UUID
    @objc private dynamic var group: ModelGroup?

    init(groupID: UUID) {
        self.groupID = groupID
        super.init()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(groupID:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = .moreMenu([
            UIAction(title: String(localized: "Rename Group"), image: UIImage(systemName: "pencil")) { [weak self] _ in self?.rename() },
            UIAction(title: String(localized: "Delete Group"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.deleteGroup() },
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .modelGroupsChanged, object: nil)
        reload()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private dynamic func reload() {
        guard let group = ModelGroupStore.group(id: groupID) else {
            navigationController?.popViewController(animated: true)
            return
        }
        self.group = group
        title = group.name
        let rows = group.members.enumerated().map { index, member -> FormRow in
            .value(
                "\(member.provider.rawValue)|\(member.model)", title: member.model,
                detail: [index == 0 ? String(localized: "Used First", defaultValue: "首选") : nil, member.provider.displayName]
                    .compactMap(\.self).joined(separator: ", "),
                systemImage: index == 0 ? "star.fill" : "circle", tint: index == 0 ? .systemYellow : .tertiaryLabel,
                imageMaxSize: 26, reserveImageSize: true,
                swipe: { [weak self] in self?.swipeActions(for: member, at: index) },
                menu: { [weak self] in self?.contextMenu(for: member, at: index) },
            )
        }
        apply([
            FormSection(
                "members", header: String(localized: "Models, in Order"),
                footer: group.members.count > 1
                    ? String(localized: "The first model is used first; each one after it is tried in turn.", defaultValue: "排在最前面的模型优先使用，之后的依次尝试。")
                    : String(localized: "Add at least two models so one can stand in for the other.", defaultValue: "至少添加两个模型，才能互相顶替。"),
                rows: rows + [.action(
                    "add", title: String(localized: "Add Model"),
                    enabled: group.members.count < ModelGroupStore.maximumMembers,
                ) { [weak self] in self?.addMember() }],
            ),
        ])
    }

    private func swipeActions(for member: ModelGroupMember, at index: Int) -> UISwipeActionsConfiguration {
        let actions = [
            index > 0 ? UIContextualAction(style: .normal, title: String(localized: "Move Up")) { _, _, done in
                ModelGroupStore.move(member, by: -1, in: self.groupID)
                done(true)
            } : nil,
            UIContextualAction(style: .destructive, title: String(localized: "Remove")) { _, _, done in
                ModelGroupStore.remove(member, from: self.groupID)
                done(true)
            },
        ].compactMap { $0 }
        return UISwipeActionsConfiguration(actions: actions).then { $0.performsFirstActionWithFullSwipe = false }
    }

    private func contextMenu(for member: ModelGroupMember, at index: Int) -> UIMenu {
        let count = group?.members.count ?? 0
        return UIMenu(children: [
            UIAction(title: String(localized: "Move Up"), image: UIImage(systemName: "arrow.up"), attributes: index > 0 ? [] : .disabled) { [weak self] _ in
                ModelGroupStore.move(member, by: -1, in: self?.groupID ?? UUID())
            },
            UIAction(title: String(localized: "Move Down"), image: UIImage(systemName: "arrow.down"), attributes: index < count - 1 ? [] : .disabled) { [weak self] _ in
                ModelGroupStore.move(member, by: 1, in: self?.groupID ?? UUID())
            },
            UIAction(title: String(localized: "Remove"), image: UIImage(systemName: "minus.circle"), attributes: .destructive) { [weak self] _ in
                ModelGroupStore.remove(member, from: self?.groupID ?? UUID())
            },
        ])
    }

    private func addMember() {
        let picker = GroupMemberPickerController { [weak self] member in
            guard let self, !ModelGroupStore.add(member, to: groupID) else { return }
            SPIndicator.present(title: String(localized: "Added"), preset: .done, haptic: .success)
        }
        navigationController?.pushViewController(picker, animated: true)
    }

    private func rename() {
        presentTextInput(
            title: "Rename Group", message: "Choose a name you will recognise later.", placeholder: "Backup Models", doneTitle: "Save",
        ) { [weak self] name in
            guard let self else { return }
            ModelGroupStore.rename(groupID, to: name)
        }
    }

    private func deleteGroup() {
        presentConfirmation(
            title: String(localized: "Delete Group?", defaultValue: "删除分组？"),
            message: String(localized: "Models stay signed in; only this list is removed.", defaultValue: "模型仍保持登录，只删除这个列表。"),
            confirmTitle: "Delete", destructive: true,
        ) { [weak self] in
            guard let self else { return }
            ModelGroupStore.remove(groupID)
            navigationController?.popViewController(animated: true)
        }
    }
}

/// Signed-in providers first, then the models each one has enabled.
final class GroupMemberPickerController: FormTableController, UISearchResultsUpdating {
    private let onPick: (ModelGroupMember) -> Void
    @objc private dynamic var accounts: [AgentAccount] = []
    @objc private dynamic var query = ""
    @objc private dynamic var loading = true
    private var loader: Task<Void, Never>?

    init(onPick: @escaping (ModelGroupMember) -> Void) {
        self.onPick = onPick
        super.init()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(onPick:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Add Model")
        navigationItem.largeTitleDisplayMode = .never
        installSearch(placeholder: String(localized: "Search Models"), updater: self).searchBar.autocapitalizationType = .none
        load()
    }

    deinit { loader?.cancel() }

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
        guard !loading else { apply([FormSection("waiting", rows: [.waiting()])]); return }
        let matching = query.isEmpty ? accounts : accounts.compactMap { account -> AgentAccount? in
            var narrowed = account
            narrowed.models = (account.models ?? []).filter { $0.localizedStandardContains(query) }
            return narrowed.models?.isEmpty == false ? narrowed : nil
        }
        apply(matching.map { account in
            FormSection(
                account.provider.rawValue, header: account.account ?? account.provider.displayName,
                rows: (account.models ?? []).map { model in
                    .value(
                        "\(account.provider.rawValue)|\(model)", title: model, style: .plain,
                        accessory: .none,
                        onSelect: { [weak self] in
                            self?.onPick(ModelGroupMember(provider: account.provider, model: model))
                            self?.navigationController?.popViewController(animated: true)
                        },
                    )
                },
            )
        } + (matching.isEmpty ? [FormSection(
            "empty",
            footer: String(localized: "Enable models for a provider first, in Model Providers.", defaultValue: "请先在「模型服务商」里为某个服务商启用模型。"),
            rows: [],
        )] : []))
    }
}
