import PhotosUI
import SnapKit
import UIKit
import UniformTypeIdentifiers

/// Native settings page for the shared chat wallpaper.
final class ChatWallpaperController: UIViewController, PHPickerViewControllerDelegate {
    private let store: ChatWallpaperStore
    private let preview: ChatWallpaperView
    private let previewCard = UIView()
    private let previewText = UILabel()
    private let chooseButton = UIButton(type: .system)
    private let removeButton = UIButton(type: .system)
    private let opacitySlider = UISlider()
    private let opacityValue = UILabel()
    private let cardOpacitySlider = UISlider()
    private let cardOpacityValue = UILabel()
    private let baseControl = UISegmentedControl(items: [String(localized: "Native", defaultValue: "原生"), String(localized: "Leather", defaultValue: "皮革")])
    private let inputSwitch = UISwitch()
    private let topSwitch = UISwitch()
    private let wholeAppSwitch = UISwitch()
    private let pagePreview: ChatWallpaperView

    init(store: ChatWallpaperStore = .shared) {
        self.store = store
        preview = ChatWallpaperView(store: store, surface: .chat)
        pagePreview = ChatWallpaperView(store: store, surface: .page)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(store:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Chat Wallpaper", defaultValue: "聊天壁纸")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground
        buildLayout()
        syncControls()
        NotificationCenter.default.addObserver(self, selector: #selector(storeChanged), name: ChatWallpaperStore.didChangeNotification, object: store)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func buildLayout() {
        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = true
        let content = UIStackView()
        content.axis = .vertical
        content.spacing = 18
        [scroll, content].forEach { if $0 === scroll { view.addSubview($0) } }
        scroll.addSubview(content)
        scroll.snp.makeConstraints { $0.edges.equalTo(view.safeAreaLayoutGuide) }
        content.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(top: 20, left: 20, bottom: 28, right: 20)); $0.width.equalTo(scroll.frameLayoutGuide).offset(-40) }

        previewCard.layer.cornerRadius = 20
        previewCard.layer.cornerCurve = .continuous
        previewCard.clipsToBounds = true
        previewText.text = String(localized: "A preview of your chat", defaultValue: "聊天壁纸预览")
        previewText.font = .preferredFont(forTextStyle: .headline)
        previewText.textColor = .label
        previewText.textAlignment = .center
        previewCard.addSubview(preview)
        previewCard.addSubview(previewText)
        preview.snp.makeConstraints { $0.edges.equalToSuperview() }
        previewText.snp.makeConstraints { $0.center.equalToSuperview(); $0.leading.trailing.equalToSuperview().inset(18) }
        previewCard.snp.makeConstraints { $0.height.equalTo(190) }
        content.addArrangedSubview(previewCard)

        configureButton(chooseButton, title: String(localized: "Choose Image…", defaultValue: "选择图片…"), symbol: "photo")
        chooseButton.addAction(UIAction { [weak self] _ in self?.chooseImage() }, for: .touchUpInside)
        configureButton(removeButton, title: String(localized: "Restore Defaults", defaultValue: "恢复默认"), symbol: "arrow.counterclockwise")
        removeButton.tintColor = .systemRed
        removeButton.addAction(UIAction { [weak self] _ in self?.confirmReset() }, for: .touchUpInside)
        let imageActions = UIStackView(arrangedSubviews: [chooseButton, removeButton])
        imageActions.axis = .horizontal
        imageActions.spacing = 12
        imageActions.distribution = .fillEqually
        content.addArrangedSubview(imageActions)

        let opacityHeader = UIStackView(arrangedSubviews: [UILabel.styled(String(localized: "Wallpaper Opacity", defaultValue: "壁纸不透明度")), opacityValue])
        opacityValue.font = .preferredFont(forTextStyle: .subheadline)
        opacityValue.textColor = .secondaryLabel
        opacityValue.textAlignment = .right
        content.addArrangedSubview(opacityHeader)
        opacitySlider.minimumValue = 0
        opacitySlider.maximumValue = 1
        opacitySlider.addAction(UIAction { [weak self] action in
            guard let self, let slider = action.sender as? UISlider else { return }
            store.opacity = CGFloat(slider.value)
            updateOpacityLabel()
        }, for: .valueChanged)
        content.addArrangedSubview(opacitySlider)

        let cardHeader = UIStackView(arrangedSubviews: [UILabel.styled(String(localized: "Card Opacity", defaultValue: "卡片不透明度"), lines: 2), cardOpacityValue])
        cardOpacityValue.font = .preferredFont(forTextStyle: .subheadline)
        cardOpacityValue.textColor = .secondaryLabel
        cardOpacityValue.textAlignment = .right
        content.addArrangedSubview(cardHeader)
        cardOpacitySlider.minimumValue = Float(ChatWallpaperStore.minimumCardOpacity)
        cardOpacitySlider.maximumValue = 1
        cardOpacitySlider.addAction(UIAction { [weak self] action in
            guard let self, let slider = action.sender as? UISlider else { return }
            store.cardOpacity = CGFloat(slider.value)
            updateCardOpacityLabel()
        }, for: .valueChanged)
        content.addArrangedSubview(cardOpacitySlider)
        content.addArrangedSubview(UILabel.styled(
            String(localized: "How much the wallpaper shows through the panels in Settings. Lower values let more of the image through.", defaultValue: "设置页的黑色分组框让壁纸透出多少。数值越低，透出的图片越多。"),
            style: .footnote, color: .secondaryLabel,
        ))
        content.addArrangedSubview(sectionLabel(String(localized: "Background Style", defaultValue: "底色")))
        baseControl.selectedSegmentIndex = store.baseStyle == .native ? 0 : 1
        baseControl.addAction(UIAction { [weak self] action in
            guard let self, let control = action.sender as? UISegmentedControl else { return }
            store.baseStyle = control.selectedSegmentIndex == 1 ? .leather : .native
        }, for: .valueChanged)
        content.addArrangedSubview(baseControl)

        configureSwitch(inputSwitch, title: String(localized: "Input Background Follows Wallpaper", defaultValue: "输入区透明，随壁纸显示"), action: #selector(inputChanged))
        configureSwitch(topSwitch, title: String(localized: "Top Background Follows Wallpaper", defaultValue: "顶部透明，随壁纸显示"), action: #selector(topChanged))
        configureSwitch(wholeAppSwitch, title: String(localized: "Apply to the Whole App", defaultValue: "应用到整个应用"), action: #selector(wholeAppChanged))
        content.addArrangedSubview(sectionLabel(String(localized: "Where It Shows", defaultValue: "显示范围")))
        content.addArrangedSubview(switchRow(title: String(localized: "Whole App", defaultValue: "整个应用"), control: wholeAppSwitch))
        content.addArrangedSubview(pagePreviewCard())
        content.addArrangedSubview(switchRow(title: String(localized: "Input Background", defaultValue: "输入区背景"), control: inputSwitch))
        content.addArrangedSubview(switchRow(title: String(localized: "Top Background", defaultValue: "顶部背景"), control: topSwitch))
        content.addArrangedSubview(UILabel.styled(String(localized: "Original image is kept in app storage (up to 40 MB); a separate thumbnail is used for display. Photos access permission is not required.", defaultValue: "原图保存在应用存储中（最多 40 MB），显示时使用独立缩图。无需授予照片图库权限。"), style: .footnote, color: .secondaryLabel))
    }

    private func configureButton(_ button: UIButton, title: String, symbol: String) {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.image = UIImage(systemName: symbol)
        config.imagePadding = 7
        config.cornerStyle = .medium
        button.configuration = config
        button.titleLabel?.adjustsFontForContentSizeCategory = true
    }

    private func sectionLabel(_ text: String) -> UILabel {
        UILabel.styled(text, style: .headline)
    }

    private func switchRow(title: String, control: UISwitch) -> UIView {
        let label = UILabel.styled(title, style: .body, lines: 2)
        let row = UIStackView(arrangedSubviews: [label, control])
        row.axis = .horizontal
        row.spacing = 16
        row.alignment = .center
        return row
    }

    /// A miniature of a settings page floating on the wallpaper, so the whole-app
    /// option can be judged before it is applied.
    private func pagePreviewCard() -> UIView {
        let card = UIView()
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.addSubview(pagePreview)
        pagePreview.snp.makeConstraints { $0.edges.equalToSuperview() }
        let panel = UIStackView(arrangedSubviews: (0 ..< 3).map { _ in
            let row = UIView()
            row.backgroundColor = store.cardColor()
            row.layer.cornerRadius = 9
            row.layer.cornerCurve = .continuous
            row.accessibilityElementsHidden = true
            row.isUserInteractionEnabled = false
            row.snp.makeConstraints { $0.height.equalTo(26) }
            return row
        })
        panel.axis = .vertical
        panel.spacing = 8
        card.addSubview(panel)
        panel.snp.makeConstraints {
            $0.leading.trailing.equalToSuperview().inset(18)
            $0.centerY.equalToSuperview()
        }
        card.snp.makeConstraints { $0.height.equalTo(120) }
        return card
    }

    private func configureSwitch(_ control: UISwitch, title: String, action: Selector) {
        control.accessibilityLabel = title
        control.addTarget(self, action: action, for: .valueChanged)
    }

    private func syncControls() {
        opacitySlider.value = Float(store.opacity)
        cardOpacitySlider.value = Float(store.cardOpacity)
        inputSwitch.isOn = store.inputFollowsWallpaper
        topSwitch.isOn = store.topFollowsWallpaper
        wholeAppSwitch.isOn = store.appliesToWholeApp
        baseControl.selectedSegmentIndex = store.baseStyle == .native ? 0 : 1
        updateOpacityLabel()
        updateCardOpacityLabel()
    }

    private func updateCardOpacityLabel() {
        cardOpacityValue.text = "\(Int((store.cardOpacity * 100).rounded()))%"
        cardOpacityValue.accessibilityLabel = String(localized: "Card Opacity", defaultValue: "卡片不透明度") + " " + (cardOpacityValue.text ?? "")
    }

    private func updateOpacityLabel() {
        opacityValue.text = "\(Int((store.opacity * 100).rounded()))%"
        opacityValue.accessibilityLabel = String(localized: "Opacity", defaultValue: "不透明度") + " " + (opacityValue.text ?? "")
    }

    @objc private dynamic func storeChanged() { syncControls() }

    @objc private dynamic func inputChanged() { store.inputFollowsWallpaper = inputSwitch.isOn }
    @objc private dynamic func topChanged() { store.topFollowsWallpaper = topSwitch.isOn }
    @objc private dynamic func wholeAppChanged() { store.appliesToWholeApp = wholeAppSwitch.isOn }

    private func chooseImage() {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 1
        // File representation preserves the original resource bytes instead
        // of round-tripping through UIImage and changing format/metadata.
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider else { return }
        guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else {
            showError(ChatWallpaperStore.StoreError.unsupportedImage)
            return
        }
        provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] url, error in
            guard let self else { return }
            guard let url, error == nil else {
                DispatchQueue.main.async { self.showError(error ?? ChatWallpaperStore.StoreError.unableToReadImage) }
                return
            }
            self.store.installImage(from: url) { [weak self] result in
                guard let self else { return }
                if case let .failure(error) = result { self.showError(error) }
            }
        }
    }

    private func confirmReset() {
        let alert = UIAlertController(
            title: String(localized: "Restore Defaults?", defaultValue: "恢复默认？"),
            message: String(localized: "This removes only the chat wallpaper and its settings.", defaultValue: "这只会清除聊天壁纸及其设置。"),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel", defaultValue: "取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Restore", defaultValue: "恢复"), style: .destructive) { [weak self] _ in
            self?.store.reset { [weak self] result in
                if case let .failure(error) = result { self?.showError(error) }
            }
        })
        present(alert, animated: true)
    }

    private func showError(_ error: Error) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "Unable to Set Wallpaper", defaultValue: "无法设置壁纸"),
            message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Okay", defaultValue: "好"), style: .default))
        present(alert, animated: true)
    }
}
