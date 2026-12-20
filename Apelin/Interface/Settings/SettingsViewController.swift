import ApelinCore
import SPIndicator
import UIKit

final class SettingsViewController: FormTableController {
    @objc private dynamic var memorySummary: String?
    @objc private dynamic var wallpaperDetail: String?
    private var loader: Task<Void, Never>?
    private let header = SettingsHeaderView()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Settings")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = .moreMenu([
            UIAction(title: String(localized: "Open Onboarding"), image: UIImage(systemName: "hand.wave")) { [weak self] _ in self?.openOnboarding() },
            UIAction(title: String(localized: "Report a Problem"), image: UIImage(systemName: "exclamationmark.bubble")) { _ in Self.reportProblem() },
        ])
        header.update()
        header.onWallpaper = { [weak self] in self?.openWallpaper() }
        NotificationCenter.default.addObserver(self, selector: #selector(wallpaperChanged), name: ChatWallpaperStore.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateRows), name: .modelGroupsChanged, object: nil)
        updateRows()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        formDataSource.beginLoad()
        header.update()
        updateRows()
        loadMemorySummary()
    }

    @objc private dynamic func wallpaperChanged() {
        header.update()
        updateRows()
    }

    private func openWallpaper() {
        navigationController?.pushViewController(ChatWallpaperController(), animated: true)
    }

    /// Says whether reading aloud works at all, and why not when it does not.
    @objc private dynamic func testReading() {
        SPIndicator.present(title: String(localized: "Speaking…", defaultValue: "正在试听"), preset: .done, haptic: .success)
        ChatSpeechReader.shared.trySpeaking(String(localized: "This is Apelin reading a reply aloud.")) { [weak self] failure in
            guard let self else { return }
            guard let failure else {
                SPIndicator.present(title: String(localized: "Read Aloud Works", defaultValue: "朗读正常"), preset: .done, haptic: .success)
                return
            }
            presentNotice(
                title: "Replies Could Not Be Read Aloud",
                message: String(localized: "Speech synthesis did not answer. Check the connection, then turn reading on again.", defaultValue: "语音合成没有响应，请检查网络后重新开启自动朗读。") + " (\(failure))",
            )
        }
    }

    @objc private dynamic func updateRows() {
        func link(
            _ id: String, _ title: String, symbol: String, tint: UIColor, detail: String? = nil,
            _ make: @escaping () -> UIViewController,
        ) -> FormRow {
            .value(
                id, title: title, detail: detail, systemImage: symbol, tint: tint,
                imageMaxSize: 28, reserveImageSize: true,
                accessory: .disclosureIndicator, onSelect: { [weak self] in
                    self?.navigationController?.pushViewController(make(), animated: true)
                },
            )
        }
        let store = ChatWallpaperStore.shared
        let wallpaperState = !store.hasWallpaper
            ? String(localized: "Not Set", defaultValue: "未设置")
            : (store.appliesToWholeApp
                ? String(localized: "Whole App", defaultValue: "全局")
                : String(localized: "Chat Only", defaultValue: "仅聊天"))
        apply([
            FormSection("overview", rows: [.view("overview.header", cell: header.cell)]),
            FormSection("agent", header: String(localized: "Agent"), rows: [
                link("modelProviders", String(localized: "Model Providers"), symbol: "cpu", tint: .systemBlue) { ModelProvidersController() },
                link("modelGroups", String(localized: "Model Groups"), symbol: "square.stack.3d.up", tint: .systemCyan, detail: modelGroupSummary()) { ModelGroupsController() },
                link("permissionMode", String(localized: "Permission Mode"), symbol: "lock.shield", tint: .systemGreen, detail: AgentPermissions.title(for: AgentPermissions.mode)) { PermissionModeController() },
                link("devicePasscode", String(localized: "Device Passcode"), symbol: "key", tint: .systemOrange) { DevicePasscodeController() },
                link("instructions", String(localized: "Custom Instructions"), symbol: "text.alignleft", tint: .systemIndigo) { InstructionsEditorController(scope: .allChats) },
                link("memories", String(localized: "Memories"), symbol: "brain", tint: .systemPurple, detail: memorySummary) { MemoriesController() },
                link("skills", String(localized: "Skills"), symbol: "wand.and.stars", tint: .systemPink) { SkillsController() },
            ]),
            FormSection(
                "chat", header: String(localized: "Chat"),
                footer: String(localized: "Assistant replies are read aloud with the Edge Xiaoxiao Chinese voice. Reply text is sent to Microsoft for speech synthesis; an internet connection is required."),
                rows: [
                    link("wallpaper", String(localized: "Wallpaper"), symbol: "photo.on.rectangle.angled", tint: .systemTeal, detail: wallpaperState) { ChatWallpaperController() },
                    link("contextBudget", String(localized: "Chat Context Threshold"), symbol: "gauge.with.dots.needle.67percent", tint: .systemYellow, detail: ChatContextBudgetStore.thresholdTokens.map { "\($0 / 10_000) 万 Token" } ?? String(localized: "Default 75%", defaultValue: "默认 75%")) { ChatContextBudgetController() },
                    .toggle("chatVoiceReading", title: String(localized: "Automatically Read Replies"), isOn: ChatVoiceReadingStore.isEnabled) { ChatVoiceReadingStore.setEnabled($0) },
                    .action("chatVoiceReadingTest", title: String(localized: "Test Read Aloud", defaultValue: "试听朗读")) { [weak self] in self?.testReading() },
                ],
            ),
            FormSection("environment", header: String(localized: "Environment"), rows: [
                link("toolchain", String(localized: "Toolchains"), symbol: "hammer", tint: .systemBrown) { ToolchainController() },
                link("sdks", String(localized: "SDKs"), symbol: "shippingbox", tint: .systemBlue) { SDKListController() },
                link("templates", String(localized: "Templates"), symbol: "square.grid.2x2", tint: .systemGray) { TemplatesController() },
            ]),
            FormSection(
                "git",
                footer: String(localized: "The author of your commits, your GitHub account, and the package repository your releases are published to."),
                rows: [link("git", String(localized: "Git"), symbol: "point.3.connected.trianglepath.dotted", tint: .systemOrange) { GitSettingsController() }],
            ),
            FormSection("about", header: String(localized: "About"), rows: [
                .value("version", title: String(localized: "Version"), detail: Bundle.main.apelinVersion, systemImage: "info.circle", tint: .systemGray, imageMaxSize: 28, reserveImageSize: true),
                link("licenses", String(localized: "Open Source Licenses"), symbol: "doc.text", tint: .systemGray) { LicensesViewController() },
                link("logs", String(localized: "Logs"), symbol: "list.bullet.rectangle", tint: .systemGray) { LogsController() },
            ]),
        ])
    }

    private func modelGroupSummary() -> String? {
        let count = ModelGroupStore.groups.count
        return count == 0 ? String(localized: "Not Set", defaultValue: "未设置") : "\(count)"
    }

    @objc private dynamic func loadMemorySummary() {
        loader?.cancel()
        let store = MemoryStore(root: DataFolder.app.root)
        loader = Task { [weak self] in
            let count = await Task.detached { try? store.read().records.count }.value
            guard !Task.isCancelled, let self else { return }
            memorySummary = count?.formatted()
            updateRows()
        }
    }

    @objc dynamic static func presentGit(from presenter: UIViewController) {
        let settings = SettingsViewController()
        // Git's Back button uses the title and backButtonDisplayMode configured during load.
        settings.loadViewIfNeeded()
        presenter.presentPageAsFormSheet(settings, openedAt: GitSettingsController())
    }

    @objc private dynamic func openOnboarding() {
        guard let root = view.window?.rootViewController as? RootInterfaceController else { return }
        navigationController?.dismiss(animated: true) { [weak root] in root?.presentWelcome() }
    }

    @objc private dynamic static func reportProblem() {
        guard let url = URL(string: "https://github.com/owngoal-dev/Apelin/issues/new") else { return }
        UIApplication.shared.open(url)
    }
}
