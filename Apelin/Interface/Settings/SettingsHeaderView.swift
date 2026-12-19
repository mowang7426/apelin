import SnapKit
import Then
import UIKit

/// The card at the top of Settings: the app icon, its version, and the two
/// shortcuts that change how the app looks.
final class SettingsHeaderView {
    let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
    private let card = UIView()
    private let iconView = UIImageView()
    private let nameLabel = UILabel()
    private let versionLabel = UILabel()
    private let wallpaperTitle = UILabel()
    private let wallpaperDetail = UILabel()
    private let wallpaperSwatch = UIView()
    private let wallpaperButton = UIButton(type: .system)

    var onWallpaper: (() -> Void)?

    init() {
        cell.backgroundColor = .clear
        cell.selectionStyle = .none
        cell.contentView.addSubview(card)
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(top: 4, left: 16, bottom: 12, right: 16)) }

        iconView.image = UIImage(named: "AppIconMark")
        iconView.contentMode = .scaleAspectFill
        iconView.layer.cornerRadius = 13
        iconView.layer.cornerCurve = .continuous
        iconView.clipsToBounds = true
        nameLabel.text = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Apelin"
        nameLabel.font = .preferredFont(forTextStyle: .title2).withWeight(.semibold)
        nameLabel.adjustsFontForContentSizeCategory = true
        versionLabel.text = "\(Bundle.main.apelinVersion) · \(UIDevice.current.model)"
        versionLabel.font = .preferredFont(forTextStyle: .footnote)
        versionLabel.textColor = .secondaryLabel
        versionLabel.adjustsFontForContentSizeCategory = true

        let identity = UIStackView(arrangedSubviews: [nameLabel, versionLabel])
        identity.axis = .vertical
        identity.spacing = 2

        let top = UIStackView(arrangedSubviews: [iconView, identity])
        top.axis = .horizontal
        top.alignment = .center
        top.spacing = 14
        iconView.snp.makeConstraints { $0.size.equalTo(52) }

        wallpaperTitle.text = String(localized: "Wallpaper", defaultValue: "壁纸")
        wallpaperTitle.font = .preferredFont(forTextStyle: .body)
        wallpaperDetail.font = .preferredFont(forTextStyle: .footnote)
        wallpaperDetail.textColor = .secondaryLabel
        wallpaperDetail.adjustsFontForContentSizeCategory = true
        let wallpaperLabels = UIStackView(arrangedSubviews: [wallpaperTitle, wallpaperDetail])
        wallpaperLabels.axis = .vertical
        wallpaperLabels.spacing = 1

        wallpaperSwatch.layer.cornerRadius = 9
        wallpaperSwatch.layer.cornerCurve = .continuous
        wallpaperSwatch.clipsToBounds = true
        wallpaperSwatch.layer.borderWidth = 1 / max(cell.traitCollection.displayScale, 1)
        wallpaperSwatch.layer.borderColor = UIColor.separator.cgColor
        wallpaperSwatch.isUserInteractionEnabled = false
        wallpaperSwatch.snp.makeConstraints { $0.size.equalTo(36) }

        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "chevron.right")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        configuration.baseForegroundColor = .tertiaryLabel
        configuration.contentInsets = .zero
        wallpaperButton.configuration = configuration
        wallpaperButton.addAction(UIAction { [weak self] _ in self?.onWallpaper?() }, for: .touchUpInside)
        wallpaperButton.accessibilityLabel = String(localized: "Wallpaper", defaultValue: "壁纸")
        wallpaperButton.snp.makeConstraints { $0.size.equalTo(32) }

        let shortcut = UIStackView(arrangedSubviews: [wallpaperSwatch, wallpaperLabels, wallpaperButton])
        shortcut.axis = .horizontal
        shortcut.alignment = .center
        shortcut.spacing = 12
        shortcut.isLayoutMarginsRelativeArrangement = true
        shortcut.layoutMargins = UIEdgeInsets(top: 12, left: 0, bottom: 0, right: 0)

        let separator = UIView()
        separator.backgroundColor = .separator
        separator.snp.makeConstraints { $0.height.equalTo(1 / max(cell.traitCollection.displayScale, 1)) }

        let column = UIStackView(arrangedSubviews: [top, separator, shortcut])
        column.axis = .vertical
        column.spacing = 12
        card.addSubview(column)
        column.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(top: 16, left: 16, bottom: 8, right: 12)) }
        update()
    }

    /// Paints the card and its wallpaper shortcut from the current settings.
    func update() {
        let store = ChatWallpaperStore.shared
        let image = store.hasWallpaper && store.appliesToWholeApp
        card.backgroundColor = image
            ? UIColor.secondarySystemGroupedBackground.withAlphaComponent(0.72)
            : .secondarySystemGroupedBackground
        wallpaperDetail.text = !store.hasWallpaper
            ? String(localized: "Not Set", defaultValue: "未设置")
            : (store.appliesToWholeApp
                ? String(localized: "Whole App · Tap to Change", defaultValue: "全局 · 点按更换")
                : String(localized: "Chat Only · Tap to Change", defaultValue: "仅聊天 · 点按更换"))
        wallpaperSwatch.subviews.forEach { $0.removeFromSuperview() }
        guard store.hasWallpaper else {
            wallpaperSwatch.backgroundColor = .tertiarySystemFill
            let empty = UIImageView(image: UIImage(systemName: "photo")).then {
                $0.tintColor = .tertiaryLabel
                $0.contentMode = .scaleAspectFit
            }
            wallpaperSwatch.addSubview(empty)
            empty.snp.makeConstraints { $0.center.equalToSuperview(); $0.size.equalTo(18) }
            return
        }
        let thumbnail = UIImageView().then {
            $0.contentMode = .scaleAspectFill
            $0.clipsToBounds = true
        }
        wallpaperSwatch.addSubview(thumbnail)
        thumbnail.snp.makeConstraints { $0.edges.equalToSuperview() }
        store.loadThumbnail { [weak thumbnail] image in thumbnail?.image = image }
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
