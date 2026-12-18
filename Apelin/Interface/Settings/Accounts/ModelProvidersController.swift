import ApelinProtocol
import Then
import UIKit

/// Lists every provider: signed-in endpoints grouped by their tag, then sign-in slots.
final class ModelProvidersController: FormTableController, UISearchResultsUpdating {
    private var accounts: [AgentAccount] = []
    private var balanceObserver: NSObjectProtocol?
    private var refreshTask: Task<Void, Never>?
    @objc private dynamic var loaded = false
    @objc private dynamic var failure: Error?
    @objc private dynamic var query = ""
    private var loader: Task<Void, Never>?
    deinit {
        loader?.cancel()
        refreshTask?.cancel()
        if let balanceObserver { NotificationCenter.default.removeObserver(balanceObserver) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Model Providers")
        navigationItem.backButtonDisplayMode = .minimal
        installSearch(placeholder: String(localized: "Search"), updater: self).searchBar.autocapitalizationType = .none
        balanceObserver = NotificationCenter.default.addObserver(forName: .providerBalancesChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.regroup() }
        }
        regroup()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadAccounts()
    }

    @objc private dynamic func reloadAccounts() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let list = try await ApelinService.app.agentAccountList()
                guard !Task.isCancelled, let self else { return }
                accounts = list.accounts
                for account in list.accounts where account.provider.kind == .openAICompatible {
                    let key = "modelProvider.displayName.\(account.provider.rawValue)"
                    if let name = account.displayName, !name.isEmpty { UserDefaults.standard.set(name, forKey: key) }
                    else { UserDefaults.standard.removeObject(forKey: key) }
                }
                failure = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                failure = error
            }
            guard let self else { return }
            loaded = true
            regroup()
            refreshBalances()
        }
    }

    /// Queries each signed-in endpoint that has a balance enabled and is due.
    private func refreshBalances() {
        refreshTask?.cancel()
        let targets = accounts.filter { $0.signedIn && $0.provider.kind == .openAICompatible && $0.balanceEnabled != false }
        guard !targets.isEmpty else { return }
        refreshTask = Task {
            for account in targets {
                guard !Task.isCancelled else { return }
                let minutes = account.refreshMinutes ?? 15
                if let cached = ProviderBalanceStore.shared.snapshot(for: account.provider),
                   !ProviderBalanceStore.shared.isStale(cached, minutes: minutes) { continue }
                await ProviderBalanceStore.shared.refresh(account.provider, minutes: minutes)
            }
        }
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        let text = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespaces)
        guard text != query else { return }
        query = text
        regroup()
    }

    @objc private dynamic func regroup() {
        if !loaded {
            apply([FormSection("status", rows: [.waiting()])]); return
        }
        if let failure, accounts.isEmpty {
            apply([FormSection("status", rows: [.value("unavailable", title: String(localized: "Model Providers Unavailable"), detail: ProviderLoginController.unavailableText(failure), style: .stacked, detailColor: .secondaryLabel)])])
            return
        }
        let shown = query.isEmpty ? accounts : accounts.filter {
            ($0.displayName ?? $0.provider.displayName).localizedStandardContains(query)
                || ($0.account ?? "").localizedStandardContains(query) || ($0.group ?? "").localizedStandardContains(query)
        }
        let customGrouped = shown.filter { $0.signedIn && $0.provider.kind == .openAICompatible && $0.group != nil }
        let customGroups = Dictionary(grouping: customGrouped, by: { $0.group! })
        let customIDs = Set(customGrouped.map { $0.provider.rawValue })
        var groups: [(id: String, title: String, items: [AgentAccount])] = customGroups.keys.sorted().compactMap { name in
            guard let items = customGroups[name] else { return nil }
            return ("custom.\(name)", name, items.sorted { ($0.displayName ?? "") < ($1.displayName ?? "") })
        }
        let standard = shown.filter { !customIDs.contains($0.provider.rawValue) }
        groups += [
            ("signedIn", String(localized: "Signed In"), standard.filter(\.signedIn)),
            ("accounts", String(localized: "Sign In with an Account"), standard.filter { !$0.signedIn && $0.method != .apiKey }),
            ("keys", String(localized: "API Keys"), standard.filter { !$0.signedIn && $0.method == .apiKey }),
        ]
        groups = groups.filter { !$0.items.isEmpty }
        guard !groups.isEmpty else {
            apply([FormSection("status", rows: [.value("empty", title: String(localized: "No Results"), style: .plain, textColor: .secondaryLabel, centered: true)])])
            return
        }
        let footer = LinkedPackage.kwwkVersion.map { String(localized: "Credentials stay in this device’s keychain. Currently using kwwk \($0).") }
            ?? String(localized: "Credentials stay in this device’s keychain.")
        apply(groups.enumerated().map { index, group in
            FormSection(group.id, header: "\(group.title) · \(group.items.count)", footer: index == groups.count - 1 ? footer : nil, rows: group.items.map(row(for:)))
        })
    }

    private func row(for account: AgentAccount) -> FormRow {
        if account.signedIn {
            let cell = ProviderAccountCell(style: .default, reuseIdentifier: nil)
            cell.show(content(for: account))
            // The tag carries the painted values so a changed balance reloads the row.
            let tag = [
                account.provider.rawValue,
                ProviderBalanceStore.shared.summary(for: account.provider) ?? "",
                account.group ?? "",
                account.color ?? "",
            ].joined(separator: "|")
            return .view(account.provider.rawValue, cell: cell, tag: tag)
        }
        return .value(
            account.provider.rawValue, title: account.displayName ?? account.provider.displayName,
            detail: nil, style: .plain,
            image: account.provider.icon.map { .rendered($0, id: account.provider.rawValue) },
            tint: Self.providerColor(account.color), imageMaxSize: 29, reserveImageSize: true,
            accessory: .disclosureIndicator,
            onSelect: { [weak self] in self?.signIn(account) },
        )
    }

    private func content(for account: AgentAccount) -> ProviderAccountCell.Content {
        let snapshot = ProviderBalanceStore.shared.snapshot(for: account.provider)
        let balance = ProviderBalanceStore.shared.summary(for: account.provider)
        return ProviderAccountCell.Content(
            name: account.displayName ?? account.provider.displayName,
            group: account.group,
            color: account.color,
            platform: account.provider.kind == .openAICompatible ? String(localized: "OpenAI-Compatible API") : account.provider.displayName,
            host: account.account,
            balance: balance,
            balanceTint: ProviderAccountCell.balanceTint(
                remaining: snapshot?.remaining,
                threshold: account.warnThreshold,
            ),
            placeholderBalance: balance == nil && account.balanceEnabled != false,
            menu: accountActions(account),
        )
    }

    private static func providerColor(_ value: String?) -> UIColor? {
        switch value {
        case "blue": .systemBlue
        case "orange": .systemOrange
        case "green": .systemGreen
        case "purple": .systemPurple
        case "gray": .systemGray
        default: nil
        }
    }

    private func accountActions(_ account: AgentAccount) -> UIMenu {
        var items: [UIMenuElement] = [
            UIAction(title: String(localized: "Edit"), image: UIImage(systemName: account.isAPIKeyAccount ? "pencil" : "arrow.clockwise")) { [weak self] _ in self?.signIn(account) },
            UIAction(title: String(localized: "Models"), image: UIImage(systemName: "checklist")) { [weak self] _ in self?.presentPageAsFormSheet(ModelActivationController(account: account)) },
        ]
        if account.provider.kind == .openAICompatible {
            items.append(UIAction(title: String(localized: "View Balance"), image: UIImage(systemName: "banknote")) { [weak self] _ in
                self?.viewBalance(account)
            })
            items.append(UIAction(title: String(localized: "Relay"), image: UIImage(systemName: "person.2.badge.key")) { [weak self] _ in self?.signIn(account) })
        }
        items.append(UIMenu(options: .displayInline, children: [
            UIAction(title: String(localized: "Sign Out"), image: UIImage(systemName: "rectangle.portrait.and.arrow.right"), attributes: .destructive) { [weak self] _ in self?.confirmSignOut(account) },
        ]))
        return UIMenu(children: items)
    }

    private func viewBalance(_ account: AgentAccount) {
        Task { [weak self] in
            guard let self else { return }
            let minutes = account.refreshMinutes ?? 15
            guard let snapshot = await ProviderBalanceStore.shared.refresh(account.provider, minutes: minutes, force: true) else {
                presentNotice(title: "Balance Unavailable", message: "The endpoint did not answer. Check the protocol and key.")
                return
            }
            let amount = ProviderBalanceStore.amount(snapshot) ?? String(localized: "No Balance")
            var lines = [amount]
            if let source = snapshot.response.source { lines.append(source) }
            if let checked = snapshot.response.checkedAt { lines.append(checked.formatted(date: .omitted, time: .shortened)) }
            if let message = snapshot.response.message, snapshot.response.status != .available { lines.append(message) }
            presentNotice(title: "Account Balance", message: lines.joined(separator: "\n"))
        }
    }

    private func signIn(_ account: AgentAccount) {
        let page = ProviderLoginController(account: account)
        page.onFinish = { [weak self] in self?.reloadAccounts() }
        page.isModalInPresentation = true
        presentPageAsFormSheet(page)
    }

    private func confirmSignOut(_ account: AgentAccount) {
        let provider = account.provider
        let name = provider.kind == .openAICompatible ? account.displayName ?? account.account ?? provider.displayName : provider.displayName
        presentConfirmation(
            title: provider.kind == .openAICompatible ? "Delete Instance?" : "Sign Out of \(name)?",
            message: provider.kind == .openAICompatible
                ? "This removes the saved API key and endpoint configuration from this device."
                : "Agent sessions that use it stop working until you sign in again.",
            confirmTitle: provider.kind == .openAICompatible ? "Delete" : "Sign Out", destructive: true,
        ) { [weak self] in
            Task { [weak self] in
                do {
                    try await ApelinService.app.agentSignOut(provider: provider)
                    EnabledModels.remove(for: provider)
                    ProviderBalanceStore.shared.forget(provider)
                    if provider.kind == .openAICompatible {
                        UserDefaults.standard.removeObject(forKey: "modelProvider.displayName.\(provider.rawValue)")
                    }
                    self?.reloadAccounts()
                } catch { self?.presentNotice(title: "Unable to Sign Out", message: error.readableMessage) }
            }
        }
    }
}