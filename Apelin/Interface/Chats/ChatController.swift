import ApelinProtocol
import ListViewKit
import SnapKit
import SPIndicator
import UIKit

/// Single conversation detail page reused across chat switches (`use(_:)`).
final class ChatController: UIViewController, ComposerView.Delegate, UIScrollViewDelegate {
    private(set) var chat: ChatSummary?
    var runtime: ChatRuntime!
    @objc dynamic var onDelete: ((UUID) -> Void)?

    private let titleView = ChatTitleView()
    private var messageList = ListView<ChatMessage>()
    private let composer = ComposerView()
    private let composerBackground = UIView()
    private let topBlur = ChatTopBlurView()
    private let wallpaper = ChatWallpaperView(surface: .chat)
    private let dashboard = ChatDashboardView()
    private let speechReader = ChatSpeechReader.shared
    private let latestMessageButton = UIButton(type: .system)
    @objc dynamic var onBalanceRequested: (() -> Void)?
    @objc private dynamic weak var tracePage: TraceController?
    private var quietWork: DispatchWorkItem?

    private var messages: [ChatMessage] = []
    @objc private dynamic var turnMessage: UUID?
    @objc private dynamic var followedTurn: UUID?
    private var turnPace = TurnFollowing.Pace()
    private var shownApproval: ChatMessage?
    @objc private dynamic var checkingOwner: UUID?
    @objc private dynamic var stoppableChat: UUID?
    @objc private dynamic var isSwitchingChat = false
    @objc private dynamic var typesOnAppear = false
    private var unsent: [UUID: (messages: Int, attachmentsLeftOut: Int)] = [:]
    @objc private dynamic var needsInitialScroll = false
    @objc private dynamic var holdsLatestMessage = false
    private var readingPlace: (row: ChatMessage.ID, fraction: CGFloat)?
    @objc private dynamic var lastLayoutWidth: CGFloat = 0
    private var modelLoader: Task<Void, Never>?
    private var selectionCheck: Task<Void, Never>?
    @objc private dynamic var attachmentImport: ComposerAttachmentImport?
    private var savedNavigationStandardAppearance: UINavigationBarAppearance?
    private var savedNavigationScrollAppearance: UINavigationBarAppearance?
    private var navigationAppearanceIsTransparent = false

    @objc private dynamic var distanceFromLatestMessage: CGFloat {
        max(0, messageList.maximumContentOffset.y - messageList.contentOffset.y)
    }

    private var rowMetrics: (height: CGFloat, scale: CGFloat) {
        ((view.window?.bounds.height ?? view.bounds.height) * 0.3, (view.window ?? view).traitCollection.displayScale)
    }

    init() {
        super.init(nibName: nil, bundle: nil)
        navigationItem.titleView = titleView
        navigationItem.largeTitleDisplayMode = .never
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: nil)
        more.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self, weak more] completion in
            guard let self, let more, let chat else { completion([]); return }
            ChatActions.menu(
                for: chat, runtime: runtime, from: self, anchor: more,
                onPrepareDistribution: { [weak self] in self?.sendPrompt($0) },
                onDelete: { [weak self] in self?.onDelete?($0) },
                completion: completion,
            )
        }])
        more.accessibilityLabel = String(localized: "More")
        navigationItem.rightBarButtonItem = more
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .pageBackground
        view.addSubview(wallpaper)
        view.addSubview(dashboard)
        replaceMessageList()
        [topBlur, composerBackground, composer, latestMessageButton].forEach(view.addSubview)
        wallpaper.snp.makeConstraints { $0.edges.equalToSuperview() }
        dashboard.snp.makeConstraints {
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
            $0.top.equalTo(view.safeAreaLayoutGuide.snp.top)
            $0.height.equalTo(78)
        }
        dashboard.onModelMenu = { [weak self] completion in self?.loadModelMenu(completion: completion) ?? completion([]) }
        dashboard.onContext = { [weak self] in
            guard let self else { return }
            self.presentPageAsFormSheet(ChatContextBudgetController())
        }
        dashboard.onBalance = { [weak self] in self?.showProviderBalance() }
        dashboard.setModel(ComposerModelSelection.current)
        dashboard.setContext(.unknown)

        composerBackground.backgroundColor = ChatWallpaperStore.shared.backgroundColor(for: .composer)
        let separator = UIView()
        separator.backgroundColor = .separator
        composerBackground.addSubview(separator)
        separator.snp.makeConstraints { make in
            make.leading.top.trailing.equalToSuperview()
            make.height.equalTo(1 / max(traitCollection.displayScale, 1))
        }

        composer.delegate = self
        composer.approvalSection.onDecision = { [weak self] request, decision in
            guard let self, let chat else { return }
            Task { await self.decide(request, decision, in: chat.id) }
        }
        composer.modelBar.onEffortChanged = { ComposerModelPreferences.effort = $0 }
        composer.modelBar.onTierChanged = { ComposerModelPreferences.tier = $0 }
        composer.modelBar.button.showsMenuAsPrimaryAction = true
        composer.modelBar.button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            loadModelMenu(completion: completion)
        }])

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(updateModelSelection), name: .composerModelSelectionChanged, object: nil)
        center.addObserver(self, selector: #selector(ensureModelSelection), name: .enabledModelsChanged, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(wallpaperChanged), name: ChatWallpaperStore.didChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(contextBudgetChanged), name: ChatContextBudgetStore.thresholdDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(voiceReadingChanged), name: .chatVoiceReadingChanged, object: nil)
        speechReader.onUnavailable = { [weak self] reason in
            self?.presentNotice(
                title: "Replies Could Not Be Read Aloud",
                message: String(localized: "Speech synthesis did not answer. Check the connection, then turn reading on again.", defaultValue: "语音合成没有响应，请检查网络后重新开启自动朗读。") + (reason.isEmpty ? "" : " (\(reason))"),
            )
        }
        updateModelSelection()
        dashboard.setModel(ComposerModelSelection.current)
        updateWallpaperSurface()

        let safe = view.safeAreaLayoutGuide
        composer.snp.makeConstraints { make in
            if #available(iOS 17.0, *) {
                view.keyboardLayoutGuide.usesBottomSafeArea = false
                make.bottom.lessThanOrEqualTo(view.keyboardLayoutGuide.snp.top).offset(-composer.spacing)
                make.bottom.lessThanOrEqualTo(safe)
                make.bottom.equalTo(safe).priority(.high)
            } else {
                make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
            }
            make.centerX.equalTo(safe)
            make.width.lessThanOrEqualTo(750)
            make.leading.greaterThanOrEqualTo(safe)
            make.trailing.lessThanOrEqualTo(safe)
            make.width.equalTo(safe).priority(.low)
        }
        composerBackground.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
            make.bottom.equalToSuperview().offset(128) // covers keyboard bounce
            make.top.equalTo(composer.snp.top).offset(-4)
        }

        var config: UIButton.Configuration = .plain()
        if #available(iOS 26, *) {
            config = .glass()
        } else {
            config.background.customView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        }
        config.image = UIImage(systemName: "chevron.down")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        config.baseForegroundColor = .label
        config.cornerStyle = .capsule
        latestMessageButton.configuration = config
        latestMessageButton.accessibilityLabel = String(localized: "Scroll to latest message")
        latestMessageButton.isHidden = true
        latestMessageButton.alpha = 0
        latestMessageButton.addAction(UIAction { [weak self] _ in self?.revealLatestMessage() }, for: .touchUpInside)
        latestMessageButton.snp.makeConstraints { make in
            make.centerX.equalTo(safe)
            make.bottom.equalTo(composerBackground.snp.top).offset(-8)
            make.size.equalTo(44)
        }
    }

    @objc private dynamic func replaceMessageList() {
        let (contentInset, indicatorInset) = (messageList.contentInset, messageList.verticalScrollIndicatorInsets)
        messageList.delegate = nil
        messageList.layer.mask = nil
        messageList.removeFromSuperview()
        messageList = ListView<ChatMessage>()
        let insets = view.safeAreaInsets
        messageList.frame = view.bounds.inset(by: UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right))
        messageList.contentInset = contentInset
        messageList.verticalScrollIndicatorInsets = indicatorInset
        messageList.backgroundColor = .clear
        messageList.keyboardDismissMode = .interactive
        messageList.delegate = self
        messageList.rows {
            ListRow(ChatActivityRow.self).when(\.role.isActivity).height { ChatActivityRow.height(for: $0, width: $1.width) }.configure { [weak self] row, message, _ in
                row.show(message)
                row.onToggle = { [weak self] in
                    guard let self, case .thinking = message.role else { return }
                    let page = TraceController(message: message)
                    tracePage = page
                    presentPageAsFormSheet(page)
                }
            }
            ListRow(ChatCompactionRow.self).when { $0.role == .compaction }.height { ChatCompactionRow.height(for: $0, width: $1.width) }.configure { [weak self] row, message, _ in
                row.show(message)
                row.onOpen = { [weak self] in self?.presentPageAsFormSheet(ChatCompactionController(summary: message.text)) }
            }
            ListRow(ChatFailureRow.self).when { $0.failure != nil }.height { ChatFailureRow.height(for: $0, width: $1.width) }.configure { row, message, _ in row.show(message) }
            ListRow(ChatMessageRow.self).height { [weak self] message, context in
                let (heightLimit, scale) = self?.rowMetrics ?? (0, 0)
                return ChatMessageRow.height(for: message, width: context.width, maximumAttachmentHeight: heightLimit, displayScale: scale)
            }.configure { [weak self] row, message, _ in
                let chatID = self?.chat?.id
                (row.attachmentHeightLimit, row.displayScale) = self?.rowMetrics ?? (0, 0)
                row.show(message, isStreaming: self?.chat?.isWorking == true)
                row.onAttachmentLayoutChanged = { [weak self] in
                    guard let self, chat?.id == chatID else { return }
                    messageList.reconfigureRow(with: message.id)
                    messageList.invalidateLayout(forRowWith: message.id)
                }
                row.onPreview = { [weak self] in self?.onComposerPreviewAttachment($0) }
                row.onPreviewImages = { [weak self] in self?.previewAttachments($0, selectedID: $1) }
            }
        }
        if wallpaper.superview === view {
            view.insertSubview(messageList, aboveSubview: wallpaper)
        } else {
            view.insertSubview(messageList, at: 0)
        }
        setContentScrollView(messageList, for: .top)
        if #available(iOS 26, *) {
            messageList.topEdgeEffect.isHidden = true
        }
        messageList.snp.makeConstraints { make in
            make.top.equalTo(dashboard.snp.bottom)
            make.bottom.equalToSuperview()
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateWallpaperSurface()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        restoreNavigationAppearance()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        sayUnsent()
        guard typesOnAppear else { return }
        typesOnAppear = false
        composer.beginEditing()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let width = view.bounds.width - view.safeAreaInsets.left - view.safeAreaInsets.right
        guard width != lastLayoutWidth else { return }
        if lastLayoutWidth > 0, !needsInitialScroll {
            if distanceFromLatestMessage <= 2 {
                holdsLatestMessage = true
            } else if !holdsLatestMessage, readingPlace == nil {
                let line = messageList.contentOffset.y + messageList.adjustedContentInset.top
                readingPlace = messageList.indicesForVisibleRows.sorted().lazy.compactMap { [messageList] index -> (ChatMessage.ID, CGFloat)? in
                    let frame = messageList.rectForRow(at: index)
                    guard frame.height > 0, frame.maxY > line else { return nil }
                    return (messageList.content[index].id, min(max((line - frame.minY) / frame.height, 0), 1))
                }.first
            }
        }
        lastLayoutWidth = width
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bottom = max(max(view.bounds.height - composerBackground.frame.minY, 0) - view.safeAreaInsets.bottom, 0)
        if messageList.contentInset.bottom != bottom + 16 {
            let keepsLatest = followedTurn != nil || distanceFromLatestMessage <= 2
            messageList.contentInset.bottom = bottom + 16
            if keepsLatest {
                scrollToLatest()
            }
        }
        if messageList.verticalScrollIndicatorInsets.bottom != bottom {
            messageList.verticalScrollIndicatorInsets.bottom = bottom
        }
        // Wait until `use(_:)` finishes swapping rows before settling initial bottom scroll.
        if needsInitialScroll, !isSwitchingChat, view.window != nil, messageList.bounds.width > 0, messageList.bounds.height > 0 {
            needsInitialScroll = false
            for _ in 0 ... messageList.content.count {
                let prev = (messageList.contentOffset.y, messageList.maximumContentOffset.y)
                messageList.scrollToBottom(animated: false)
                messageList.layoutIfNeeded()
                let curr = (messageList.contentOffset.y, messageList.maximumContentOffset.y)
                if abs(curr.0 - curr.1) <= 0.5 || (abs(curr.0 - prev.0) <= 0.5 && abs(curr.1 - prev.1) <= 0.5) {
                    break
                }
            }
            needsInitialScroll = abs(messageList.contentOffset.y - messageList.maximumContentOffset.y) > 0.5
        }
        if holdsLatestMessage {
            messageList.layoutIfNeeded()
            if distanceFromLatestMessage > 0.5 {
                scrollToLatest()
            }
        } else if let place = readingPlace {
            readingPlace = nil
            if !messageList.isTracking, !messageList.isDecelerating {
                messageList.layoutIfNeeded()
                let frame = messageList.rectForRow(with: place.row)
                let target = min(max(frame.minY + place.fraction * frame.height - messageList.adjustedContentInset.top, messageList.minimumContentOffset.y), messageList.maximumContentOffset.y)
                if frame.height > 0, abs(target - messageList.contentOffset.y) > 0.5 {
                    messageList.contentOffset = CGPoint(x: messageList.contentOffset.x, y: target)
                }
            }
        }
        updateLatestMessageButton()
        topBlur.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: min(view.bounds.height, view.safeAreaInsets.top + 20))
    }

    func use(_ chat: ChatSummary) {
        loadViewIfNeeded()
        let previous = self.chat
        if previous?.id != chat.id { speechReader.stop() }
        self.chat = chat
        ConversationNotices.shared.withdraw(session: runtime.records[chat.id]?.sessionID)
        updateModelSelection()
        ensureModelSelection()
        title = chat.displayTitle
        titleView.setTitle(chat.displayTitle, animated: previous != nil && view.window != nil)
        guard previous?.id != chat.id else { return }
        (isSwitchingChat, needsInitialScroll, holdsLatestMessage, readingPlace) = (true, true, false, nil)
        defer { isSwitchingChat = false }
        replaceMessageList()
        if let previous {
            runtime.saveDraft(composer.draft, for: previous.id)
        }
        composer.restore(draft: runtime.records[chat.id]?.draft ?? ComposerDraft())
        messages = runtime.transcript(chat.id).messages
        turnMessage = TurnFollowing.turnMessage(in: messages)
        followedTurn = runtime.records[chat.id]?.summary.isWorking == true ? turnMessage : nil
        turnPace = TurnFollowing.Pace()
        showTranscript(messages)
        refreshRuntime()
        messageList.scrollToBottom(animated: false)
        updateLatestMessageButton()
        view.setNeedsLayout()
        sayUnsent()
    }

    @objc private dynamic func appDidBecomeActive() {
        if let chat, view.window != nil {
            ConversationNotices.shared.withdraw(session: runtime.records[chat.id]?.sessionID)
        }
        sayUnsent()
    }

    @objc dynamic func refreshRuntime() {
        guard let chat, let summary = runtime.records[chat.id]?.summary else { return }
        self.chat = summary
        if title != summary.displayTitle {
            title = summary.displayTitle
        }
        titleView.setTitle(summary.displayTitle, animated: view.window != nil)
        let transcript = runtime.transcript(chat.id)
        dashboard.setContext(ChatDashboardContext(usedTokens: transcript.contextTokens, windowTokens: transcript.contextWindow, isEstimated: true))
        speechReader.observe(chatID: chat.id, messages: transcript.messages, isWorking: summary.isWorking)
        if messages != transcript.messages {
            let items = transcript.messages
            let revealsCompaction = followedTurn == nil && distanceFromLatestMessage <= 2
                && items.last?.role == .compaction && items.last?.id != messages.last?.id
            messages = items
            let message = TurnFollowing.turnMessage(in: items)
            if message != turnMessage {
                (turnMessage, followedTurn, turnPace) = (message, message, TurnFollowing.Pace())
            }
            if let followedTurn {
                turnPace.observe(tokens: TurnFollowing.replyTokens(in: items, after: followedTurn), at: CACurrentMediaTime())
            }
            showTranscript(items)
            if let followed = followedTurn, !messageList.isTracking, !messageList.isDecelerating {
                let animated = !isSwitchingChat && !needsInitialScroll && !UIAccessibility.isReduceMotionEnabled
                let move = TurnFollowing.move(
                    pace: turnPace, offset: messageList.contentOffset.y, latest: messageList.maximumContentOffset.y,
                    messageTop: messageList.rectForRow(with: followed).minY, topInset: max(messageList.adjustedContentInset.top, topBlur.frame.maxY),
                )
                switch move {
                case .latest: messageList.scrollToBottom(animated: animated)
                case let .stop(offset):
                    followedTurn = nil
                    messageList.setContentOffset(CGPoint(x: messageList.contentOffset.x, y: offset), animated: animated)
                }
            }
            if revealsCompaction {
                revealLatestMessage()
            }
            updateLatestMessageButton()
        }
        quietWork?.cancel()
        quietWork = transcript.quietDeadline.map { deadline in
            let item = DispatchWorkItem { [weak self] in
                self?.quietWork = nil
                self?.refreshRuntime()
            }
            // Margin past deadline so rebuilt rows cross `quietDeadline`.
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow) + 0.05, execute: item)
            return item
        }
        syncApproval(in: messages)
        let stoppable = summary.isWorking ? chat.id : nil
        guard stoppable != stoppableChat else { return }
        stoppableChat = stoppable
        composer.modelBar.setOutputCancellation(summary.isWorking ? { [weak self] in
            guard let self else { return }
            Task {
                do { try await self.runtime.stop(chat.id) }
                catch { self.presentNotice(title: "Unable to Stop", message: error.readableMessage) }
            }
        } : nil)
    }

    private func decide(_ request: ChatMessage, _ decision: ApprovalDecision, in chatID: UUID) async {
        var ownerVerified: Bool?
        if decision == .approve, request.runsAsRoot {
            guard checkingOwner == nil else { return }
            checkingOwner = request.id
            let confirmed = await DeviceOwnerCheck.confirm(reason: String(localized: "Approve a command that runs as root on this device."))
            checkingOwner = nil
            guard confirmed else {
                presentErrorIndicator(title: String(localized: "Not Approved"), message: String(localized: "The request is still waiting."), haptic: .error, announce: false)
                return
            }
            ownerVerified = true
        }
        do { try await runtime.approve(request.id, in: chatID, decision: decision, ownerVerified: ownerVerified) }
        catch { presentNotice(title: "Unable to Send Decision", message: error.readableMessage) }
    }

    private func syncApproval(in items: [ChatMessage]) {
        let request = chat.flatMap { runtime.runsTurn($0.id) ? items.first { $0.role.needsApproval } : nil }
        guard request != shownApproval else { return }
        shownApproval = request
        composer.showApproval(request)
    }

    @objc private dynamic func revealLatestMessage() {
        messageList.scrollToBottom(animated: !UIAccessibility.isReduceMotionEnabled)
        updateLatestMessageButton()
    }

    private func showTranscript(_ items: [ChatMessage]) {
        if let page = tracePage, let message = items.first(where: { $0.id == page.messageID }) {
            page.show(message)
        }
        messageList.apply(items.filter { !$0.role.isApproval }, animated: !isSwitchingChat && !UIAccessibility.isReduceMotionEnabled)
        syncApproval(in: items)
    }

    @objc private dynamic func updateModelSelection() {
        let selection = ComposerModelSelection.current
        composer.modelBar.setModelName(selection?.model)
        composer.modelBar.setEfforts(selection?.supportedEfforts ?? [], selected: selection?.effort)
        composer.modelBar.setTiers(selection?.supportedTiers ?? [], selected: selection?.tier)
        dashboard.setModel(selection)
    }

    @objc private dynamic func scrollToLatest() {
        guard !messageList.isTracking, !messageList.isDecelerating else { return }
        // Direct `contentOffset` rides inherited composer/sidebar animations; `scrollToBottom` skips them.
        if UIView.inheritedAnimationDuration > 0 {
            messageList.contentOffset = messageList.maximumContentOffset
        } else {
            messageList.scrollToBottom(animated: false)
        }
    }

    @objc private dynamic func loadModelMenu(completion: @escaping ([UIMenuElement]) -> Void) {
        guard let chat else { completion([]); return }
        modelLoader?.cancel()
        modelLoader = Task { [weak self] in
            guard let self else { completion([]); return }
            do {
                let accounts = try await EnabledModels.accounts(from: ApelinService.app.agentAccountList().accounts)
                guard !Task.isCancelled, self.chat?.id == chat.id else { completion([]); return }
                guard !accounts.isEmpty else {
                    completion([])
                    DispatchQueue.main.async { [weak self] in
                        guard let self, presentedViewController == nil else { return }
                        presentPageAsFormSheet(ModelProvidersController())
                    }
                    return
                }
                let selected = ComposerModelSelection.current
                // A relay's own name lives on the account. The provider-wide cache
                // is shared by every relay on the same provider, so reading it here
                // named them all after whichever was opened last in Settings.
                func title(_ account: AgentAccount) -> String {
                    let named = [account.displayName, account.account]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty }
                    return named ?? account.provider.displayName
                }
                var elements: [UIMenuElement] = []
                // Only groups with a standby can keep a chat going.
                let groups = ModelGroupStore.readyGroups()
                if !groups.isEmpty {
                    elements.append(UIMenu(
                        title: String(localized: "Model Groups"), options: .displayInline,
                        children: groups.map { group in
                            UIMenu(title: group.name, children: group.members.map { member in
                                UIAction(
                                    title: "\(member.model), \(accounts.first { $0.provider == member.provider }.map(title) ?? member.provider.displayName)",
                                    state: selected?.provider == member.provider && selected?.model == member.model ? .on : .off,
                                ) { _ in self.selectGroupMember(member) }
                            })
                        },
                    ))
                }
                // Each provider stays a submenu, so a long list of models does not
                // push the other providers out of reach.
                elements += accounts.map { account in
                    UIMenu(title: title(account), children: (account.models ?? []).map { model in
                        UIAction(title: model, state: account.provider == selected?.provider && model == selected?.model ? .on : .off) { _ in
                            ComposerModelSelection.current = Self.selection(of: model, in: account)
                        }
                    })
                }
                completion(elements)
            } catch {
                completion([])
                guard !Task.isCancelled, self.chat?.id == chat.id else { return }
                presentNotice(title: "Models Unavailable", message: error.readableMessage)
            }
        }
    }

    /// Switches the composer, and the running conversation, to a group member.
    /// The session stays open, so the next turn continues the same chat.
    func selectGroupMember(_ member: ModelGroupMember) {
        Task {
            let accounts = (try? await ApelinService.app.agentAccountList().accounts) ?? []
            guard let account = EnabledModels.accounts(from: accounts).first(where: { $0.provider == member.provider }) else {
                SPIndicator.present(title: String(localized: "Provider Not Signed In"), preset: .error, haptic: .error)
                return
            }
            ComposerModelSelection.current = Self.selection(of: member.model, in: account)
        }
    }

    private func previewAttachments(_ attachments: [ComposerAttachment], selectedID: UUID) {
        do { try present(ComposerAttachmentPreview(attachments: attachments, selectedID: selectedID), animated: true) }
        catch { presentNotice(title: "Unable to Preview Attachment", message: error.readableMessage) }
    }

    private func presentErrorIndicator(title: String, message: String, haptic: SPIndicatorHaptic, announce: Bool = true) {
        SPIndicator.present(title: title, message: message, preset: .error, haptic: haptic)
        if announce {
            UIAccessibility.post(notification: .announcement, argument: [title, message].joined(separator: ", "))
        }
    }

    static func selection(of model: String, in account: AgentAccount) -> ComposerModelSelection {
        ComposerModelSelection(
            provider: account.provider, model: model,
            supportedEfforts: (account.reasoningEfforts?[model] ?? []).filter { [.low, .high, .max].contains($0) },
            supportedTiers: account.serviceTiers?[model] ?? [],
        )
    }

    /// Runtime/backend integration point. Pass nil fields when usage is not
    /// available; the dashboard then shows `--` instead of invented values.
    @MainActor
    func updateContext(_ context: ChatDashboardContext) {
        dashboard.setContext(context)
    }

    private func showProviderBalance() {
        guard let selection = ComposerModelSelection.current else {
            presentBalanceMessage(String(localized: "Select a model provider first."))
            return
        }
        let provider = selection.provider
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await ApelinService.app.agentBalance(provider: provider)
                let message: String
                switch result.status {
                case .available:
                    let lines = result.balances.map { amount in
                        var line = "\(amount.currency): \(amount.remaining)"
                        if let total = amount.totalCredits, let usage = amount.totalUsage {
                            line += " (\(String(localized: "credits")): \(total), \(String(localized: "used")): \(usage))"
                        }
                        if let granted = amount.granted, let toppedUp = amount.toppedUp {
                            line += " (\(String(localized: "granted")): \(granted), \(String(localized: "topped up")): \(toppedUp))"
                        }
                        return line
                    }
                    message = lines.isEmpty ? String(localized: "No balance details were returned.") : lines.joined(separator: "\n")
                case .unsupported: message = String(localized: "Balance lookup needs a saved DeepSeek or OpenRouter API key, or an OpenAI-compatible endpoint that reports a balance.")
                case .notSignedIn: message = String(localized: "Sign in to this provider first.")
                case .permissionDenied: message = result.message ?? String(localized: "The provider denied access to balance information.")
                case .rateLimited: message = String(localized: "The provider is rate limiting balance requests. Try again later.")
                case .timedOut: message = String(localized: "The balance request timed out.")
                case .unavailable, .invalidResponse: message = String(localized: "Balance information is temporarily unavailable.")
                }
                self.presentBalanceMessage(message, title: provider.displayName)
            } catch {
                self.presentBalanceMessage(String(localized: "Balance information is temporarily unavailable."), title: provider.displayName)
            }
        }
    }

    private func presentBalanceMessage(_ message: String, title: String = String(localized: "Account Balance")) {
        guard viewIfLoaded?.window != nil else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Okay", defaultValue: "好"), style: .default))
        present(alert, animated: true)
    }

    @objc dynamic func ensureModelSelection() {
        selectionCheck = Task {
            guard let listed = try? await ApelinService.app.agentAccountList().accounts, !Task.isCancelled else { return }
            let accounts = EnabledModels.accounts(from: listed)
            if let current = ComposerModelSelection.current {
                if let account = accounts.first(where: { $0.provider == current.provider && ($0.models ?? []).contains(current.model) }) {
                    let refreshed = Self.selection(of: current.model, in: account)
                    if refreshed != current {
                        ComposerModelSelection.current = refreshed
                    }
                    return
                }
                guard !listed.contains(where: { $0.provider == current.provider && $0.signedIn && $0.models == nil }) else { return }
            }
            guard let account = accounts.first, let model = account.models?.first else { return }
            ComposerModelSelection.current = Self.selection(of: model, in: account)
        }
    }

    @objc dynamic func restoreDraft(for id: UUID) {
        guard chat?.id == id, let draft = runtime.records[id]?.draft else { return }
        composer.restore(draft: draft)
    }

    func unsentReturned(_ returned: DroppedMessages.Returned, to id: UUID) {
        let earlier = unsent[id] ?? (0, 0)
        unsent[id] = (earlier.messages + returned.messages, earlier.attachmentsLeftOut + returned.attachmentsLeftOut)
        sayUnsent()
    }

    @objc private dynamic func sayUnsent() {
        guard let chat, view.window != nil, UIApplication.shared.applicationState == .active,
              let returned = unsent.removeValue(forKey: chat.id) else { return }
        let title = String(localized: "\(returned.messages) Messages Not Sent")
        let message = returned.attachmentsLeftOut > 0
            ? String(localized: "\(returned.attachmentsLeftOut) attachments could not be put back")
            : String(localized: "Back in the input box")
        presentErrorIndicator(title: title, message: message, haptic: .warning)
    }

    @objc dynamic func beginTyping() {
        guard view.window != nil else { typesOnAppear = true; return }
        composer.beginEditing()
    }

    @objc dynamic func sendPrompt(_ text: String) {
        guard chat != nil else { return }
        onComposerSubmit(draft: ComposerDraft(text: text)) {}
    }

    @objc private dynamic func updateLatestMessageButton() {
        let alpha: CGFloat = followedTurn == nil && distanceFromLatestMessage > 2 ? 1 : 0
        guard latestMessageButton.alpha != alpha else { return }
        latestMessageButton.isHidden = false
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.latestMessageButton.alpha = alpha
        } completion: { _ in
            self.latestMessageButton.isHidden = self.latestMessageButton.alpha == 0
        }
    }

    // MARK: - ComposerView.Delegate

    func onComposerSubmit(draft: ComposerDraft, completion: @escaping @MainActor () -> Void) {
        guard let chat else { completion(); return }
        ConversationNotices.shared.requestAuthorizationIfNeeded()
        let sending = runtime.submit(draft, to: chat.id)
        if let row = messages.last, row.id == draft.id, row.isQueued {
            revealLatestMessage()
        }
        Task {
            defer { completion() }
            do { try await sending.value }
            catch is CancellationError {}
            catch {
                if let reason = (error as? ApelinError)?.reason, let cause = ChatFailure.title(for: reason) {
                    presentErrorIndicator(title: String(localized: "Message Not Sent"), message: cause, haptic: .error)
                } else {
                    presentNotice(title: "Unable to Send Message", message: error.readableMessage)
                }
            }
        }
    }

    /// A model group moved this conversation to another provider's model.
    func groupSwitched(to model: String) {
        guard viewIfLoaded?.window != nil else { return }
        SPIndicator.present(title: String(localized: "Switched Model"), message: model, preset: .done, haptic: .warning)
        UIAccessibility.post(notification: .announcement, argument: "\(String(localized: "Switched Model")), \(model)")
    }

    @objc dynamic func onComposerBeginEditing() {
        ensureModelSelection()
    }

    func onComposerUpdateDraft(_ draft: ComposerDraft) {
        guard let chat else { return }
        runtime.saveDraft(draft, for: chat.id)
    }

    func onComposerImport(_ action: ComposerImportAction) {
        guard let chat, presentedViewController == nil else { return }
        let draftID = composer.draft.id
        let importer = ComposerAttachmentImport(presenter: self) { [weak self] item in
            guard let self else { return }
            if self.chat?.id == chat.id, composer.draft.id == draftID {
                composer.insertAttachment(item)
            } else if var draft = runtime.records[chat.id]?.draft, draft.id == draftID {
                draft.attachments.append(item)
                runtime.saveDraft(draft, for: chat.id)
            }
        }
        attachmentImport = importer
        importer.perform(action)
    }

    func onComposerPreviewAttachment(_ attachment: ComposerAttachment) {
        previewAttachments([attachment], selectedID: attachment.id)
    }

    // MARK: - UIScrollViewDelegate

    @objc dynamic func scrollViewWillBeginDragging(_: UIScrollView) {
        (holdsLatestMessage, readingPlace, followedTurn) = (false, nil, nil)
    }

    @objc dynamic func scrollViewDidScroll(_: UIScrollView) {
        if holdsLatestMessage, distanceFromLatestMessage > 0.5 {
            scrollToLatest()
        }
        updateLatestMessageButton()
    }
}


private extension ChatController {
    @objc dynamic func wallpaperChanged() { updateWallpaperSurface() }

    @objc dynamic func contextBudgetChanged() {
        // Threshold changes affect compaction policy, not the last usage event.
        // Keep the current dashboard value untouched.
    }

    @objc dynamic func voiceReadingChanged() {
        if !ChatVoiceReadingStore.isEnabled { speechReader.stop() }
    }

    func updateWallpaperSurface() {
        let store = ChatWallpaperStore.shared
        composerBackground.backgroundColor = store.backgroundColor(for: .composer)
        // ChatTopBlurView owns a frost gradient; hide it when the top is set to
        // follow the one continuous backdrop, otherwise keep the existing frost.
        topBlur.isHidden = store.imageEnabled(for: .top)
        applyNavigationAppearance(transparent: store.imageEnabled(for: .top))
    }

    func applyNavigationAppearance(transparent: Bool) {
        guard let navigationController else { return }
        if transparent {
            if !navigationAppearanceIsTransparent {
                savedNavigationStandardAppearance = navigationController.navigationBar.standardAppearance.copy() as? UINavigationBarAppearance
                savedNavigationScrollAppearance = navigationController.navigationBar.scrollEdgeAppearance?.copy() as? UINavigationBarAppearance
                navigationAppearanceIsTransparent = true
            }
            let appearance = (navigationController.navigationBar.standardAppearance.copy() as? UINavigationBarAppearance) ?? UINavigationBarAppearance()
            appearance.configureWithTransparentBackground()
            appearance.backgroundColor = .clear
            navigationController.navigationBar.standardAppearance = appearance
            navigationController.navigationBar.scrollEdgeAppearance = appearance
        } else {
            restoreNavigationAppearance()
        }
    }

    func restoreNavigationAppearance() {
        guard navigationAppearanceIsTransparent, let navigationController else { return }
        if let savedNavigationStandardAppearance {
            navigationController.navigationBar.standardAppearance = savedNavigationStandardAppearance
        }
        navigationController.navigationBar.scrollEdgeAppearance = savedNavigationScrollAppearance
        navigationAppearanceIsTransparent = false
    }
}
